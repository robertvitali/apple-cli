import AppleKit
import Foundation

/// Read-only target and test-policy resolution. Eligibility remains provisional:
/// this value grants no native action and must be resolved again before execution.
enum MessagesUndoSendPreview {
    enum Failure: Error, Equatable {
        case sandboxViolation
        case rejected(MessagesUndoSendPreconditions.Assessment, sandboxDenied: Bool)
    }

    static func read(databasePath: String, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector, partIndex: Int,
                     gate: MessagesWriteGuard.Gate, deadline: WorkerDeadline,
                     now: () -> Date = Date.init,
                     isCancelled: @escaping () -> Bool = { false }) throws -> MessagesUndoSendTargetSnapshot.Snapshot {
        func checkpoint() throws {
            if isCancelled() { throw WorkerProtocolError.cancelled }
            try checkMessagesAXDeadline(deadline)
        }
        try checkpoint()
        return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
            limits: .init(timeout: min(5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
                          rows: 4096, bytes: 16_777_216, valueBytes: 1_048_576),
            isCancelled: { isCancelled() || deadline.expired }) { scope in
            let snapshot = try MessagesUndoSendTargetSnapshot.capture(in: scope, chat: chat,
                message: message, partIndex: partIndex, deadline: deadline,
                isCancelled: isCancelled, checkpoint: checkpoint)
            let initial = MessagesUndoSendPreconditions.assess(snapshot.part.observation, now: now())
            do {
                try checkTarget(snapshot, in: scope, gate: gate, partIndex: partIndex)
            } catch Failure.sandboxViolation where initial != .satisfied {
                throw Failure.rejected(initial, sandboxDenied: true)
            }
            guard initial == .satisfied else { throw Failure.rejected(initial, sandboxDenied: false) }
            try checkpoint()
            // Policy reads consume eligibility time. Recheck after the last read.
            let finalTime = now()
            let final = MessagesUndoSendPreconditions.assess(snapshot.part.observation, now: finalTime)
            guard final == .satisfied else { throw Failure.rejected(final, sandboxDenied: false) }
            guard snapshot.satisfiesStoredPreconditions(at: finalTime) else {
                throw MessagesUndoSendTargetSnapshot.Failure.ineligible
            }
            try checkpoint()
            return snapshot
        }
    }

    private static func checkTarget(_ snapshot: MessagesUndoSendTargetSnapshot.Snapshot,
                                    in scope: SQLiteReadTransaction, gate: MessagesWriteGuard.Gate,
                                    partIndex: Int) throws {
        // Messages can expose each disjoint range as a separate action target
        // with the same part GUID. Unindexed runs can also take index zero.
        let part = snapshot.part
        guard part.selectedPart.utf16Ranges.count == 1 else {
            throw MessagesUndoSendPart.Failure.invalidMapping
        }
        if partIndex == 0 {
            var mappedUnits = 0
            for nativePart in part.nativeParts {
                for range in nativePart.utf16Ranges { mappedUnits += range.length }
            }
            guard mappedUnits == part.fullText.utf16.count else {
                throw MessagesUndoSendPart.Failure.invalidMapping
            }
        }
        guard snapshot.part.observation.hasExclusiveChatMembership else {
            if gate.sandboxActive { throw Failure.sandboxViolation }
            throw MessagesUndoSendTargetSnapshot.Failure.ineligible
        }
        if gate.sandboxActive {
            let identity = snapshot.part.observation.identity
            guard !gate.sandboxPrefix.isEmpty, gate.sandboxPrefix.utf8.count <= 512,
                  !gate.sandboxPrefix.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
                  identity.chatStyle == 45, identity.participantHandles.count == 1,
                  let participant = identity.participantHandles.first,
                  Send.isAllowlisted(participant, among: gate.allowedRecipients) else { throw Failure.sandboxViolation }
            let label: String
            if let selected = snapshot.selectedAttachment {
                // Read the selected file label in the same pinned transaction;
                // neither a sibling's label nor a directory label authorizes it.
                let items = try MessagesAttachmentSnapshot.read(in: scope,
                    messageRowid: identity.messageRowid, forUndoSend: true)
                guard let item = items.first(where: { $0.identity == selected }),
                      let filename = item.filename else { throw Failure.sandboxViolation }
                // A POSIX path cannot contain NUL. Keep an empty final
                // component visible so a directory cannot supply the label.
                let components = filename.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
                guard !filename.utf8.contains(0), let leaf = components.last, !leaf.isEmpty else {
                    throw Failure.sandboxViolation
                }
                label = String(leaf)
                guard label != ".", label != ".." else { throw Failure.sandboxViolation }
            } else {
                guard let fragment = part.selectedTextFragments.first else {
                    throw MessagesUndoSendPart.Failure.invalidMapping
                }
                label = fragment
            }
            guard label.utf8.starts(with: gate.sandboxPrefix.utf8) else {
                throw Failure.sandboxViolation
            }
        }
    }
}
