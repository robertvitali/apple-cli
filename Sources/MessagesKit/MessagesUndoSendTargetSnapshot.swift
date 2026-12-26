import AppleKit
import Foundation

/// Captures necessary pre-action evidence in one pinned, bounded transaction.
/// Native retraction semantics, UI target correlation, sandbox policy and action
/// availability remain separate requirements; this snapshot permits no action.
enum MessagesUndoSendTargetSnapshot {
    enum Failure: Error { case ineligible }

    struct Snapshot: Sendable {
        let part: MessagesUndoSendPart.Snapshot
        let attachments: [MessagesAttachmentRetrievalState.Identity]
        let selectedAttachment: MessagesAttachmentRetrievalState.Identity?
        let canVerifyBaseline: Bool

        /// Stored evidence only. Recheck the clock after navigation and target
        /// comparison, immediately before a separately qualified native action.
        func satisfiesStoredPreconditions(at time: Date) -> Bool {
            let observation = part.observation
            guard canVerifyBaseline, observation.hasExclusiveChatMembership,
                  MessagesUndoSendPreconditions.assess(observation, now: time) == .satisfied,
                  let edited = observation.baselineEditDate else { return false }
            return edited == 0 || MessagesUndoSendTimeWindow.assess(sentDateRaw: edited, now: time) == .withinWindow
        }
    }

    private static func bodyCanVerifyRetraction(_ part: MessagesUndoSendPart.Snapshot) -> Bool {
        guard let removal = NativeMessageParts.singleActionRange(for: part.selectedPart, among: part.nativeParts,
                                                                 text: part.fullText) else { return false }
        guard let range = Range(NSRange(location: removal.location, length: removal.length), in: part.fullText) else {
            return false
        }
        var projection = part.fullText
        projection.removeSubrange(range)
        // Use the same Foundation UTF-8 decoding as the native body reader.
        // Removing a prefix can expose a BOM that was previously an interior scalar.
        guard let decoded = String(bytes: projection.utf8, encoding: .utf8),
              decoded.utf8.elementsEqual(projection.utf8) else { return false }
        let end = removal.location + removal.length
        for survivor in part.nativeParts where survivor.index != part.selectedPart.index {
            for (left, right) in zip(survivor.utf16Ranges, survivor.utf16Ranges.dropFirst()) {
                if left.location + left.length == removal.location && right.location == end { return false }
            }
        }
        return part.nativeParts.count > 1 || removal.length == part.fullText.utf16.count
    }

    static func read(databasePath: String, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector, partIndex: Int,
                     deadline: WorkerDeadline, now: () -> Date = { Date() },
                     isCancelled: @escaping () -> Bool = { false }) throws -> Snapshot {
        if isCancelled() { throw WorkerProtocolError.cancelled }
        try checkMessagesAXDeadline(deadline)
        return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
            limits: .init(timeout: min(5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
                          rows: 4096, bytes: 16_777_216, valueBytes: 1_048_576),
            isCancelled: { isCancelled() || deadline.expired }) { scope in
            try read(in: scope, chat: chat, message: message, partIndex: partIndex,
                     deadline: deadline, now: now, isCancelled: isCancelled)
        }
    }

    static func read(in scope: SQLiteReadTransaction, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector, partIndex: Int,
                     deadline: WorkerDeadline, now: () -> Date = { Date() },
                     isCancelled: () -> Bool = { false }) throws -> Snapshot {
        func checkpoint() throws {
            if isCancelled() { throw WorkerProtocolError.cancelled }
            try checkMessagesAXDeadline(deadline)
        }
        try checkpoint()
        let snapshot = try capture(in: scope, chat: chat, message: message,
                                   partIndex: partIndex, deadline: deadline,
                                   isCancelled: isCancelled, checkpoint: checkpoint)
        guard MessagesUndoSendPreconditions.assess(snapshot.part.observation, now: now()) == .satisfied else {
            throw Failure.ineligible
        }
        try checkpoint()
        return snapshot
    }

    /// Evidence only. Callers must check eligibility and their own policy.
    static func capture(in scope: SQLiteReadTransaction, chat: ChatDB.ExactChatSelector,
                        message: ChatDB.ExactMessageSelector, partIndex: Int, deadline: WorkerDeadline,
                        isCancelled: () -> Bool, checkpoint: () throws -> Void) throws -> Snapshot {
        let observation = try MessagesUndoSendObservation.read(in: scope, chat: chat, message: message)
        let part = try MessagesUndoSendPart.resolve(observation, partIndex: partIndex,
                                                  deadline: deadline, isCancelled: isCancelled)
        var metadataBudget = NativeEditContextDecoder.Budget()
        let summaryQualifies = try MessagesUndoSendSummaryTransition.canVerifyRetraction(part, budget: &metadataBudget, checkpoint: checkpoint)
        let canVerifyBaseline: Bool
        do {
            if summaryQualifies, bodyCanVerifyRetraction(part),
               let runs = try MessagesUndoSendAttributeTransition.projectedRuns(before: part, checkpoint: checkpoint) {
                canVerifyBaseline = try runs.allSatisfy { run in
                    let fields = MessagesUndoSendAttributeComparison.Value.dictionary(run.values)
                    return try MessagesUndoSendAttributeComparison.equal(fields, fields,
                        budget: &metadataBudget.plist, checkpoint: checkpoint)
                }
            } else {
                canVerifyBaseline = false
            }
        } catch MessageSummaryPlist.Failure.requestLimit, MessageSummaryPlist.Failure.resourceLimit {
            canVerifyBaseline = false
        }
        let members = try MessagesAttachmentSnapshot.read(in: scope,
            messageRowid: observation.identity.messageRowid, forUndoSend: true).map(\.identity).sorted { $0.rowid < $1.rowid }
        let selected = try MessagesUndoSendAttachmentBinding.bind(nativeParts: part.nativeParts,
            selectedIndex: partIndex, members: members)
        try checkpoint()
        if let selected {
            let guid = String(decoding: selected.guid, as: UTF8.self)
            guard try MessagesUndoSendIdentity.owner(scope, guid: guid, table: .attachment) == selected.rowid else {
                throw Failure.ineligible
            }
        }
        try checkpoint()
        return Snapshot(part: part, attachments: members, selectedAttachment: selected,
                        canVerifyBaseline: canVerifyBaseline)
    }
}
