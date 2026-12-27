import AppleKit
import Foundation

/// Execution supports one whole, unedited text bubble. Inspection also supports
/// other stored shapes for which there is no qualified UI action.
enum MessagesUndoSendRestrictions {
    // A new text can already carry transport metadata in a summary plist.
    // Keep those bytes in the binding and require their preservation after Undo Send.
    private static func pristine(_ field: MessagesUndoSendObservation.Field<Data>) throws -> Bool {
        if field == .null { return true }
        guard case .value(let data) = field else { return false }
        var budget = MessageSummaryPlist.Budget()
        guard case .dictionary(let fields) = try MessageSummaryPlist.decode(data, budget: &budget,
            checkCancellation: { try Task.checkCancellation() }) else { return false }
        return fields.keys.allSatisfy { !["ec", "ep", "rp", "otr"].contains($0) }
    }

    static func check(_ snapshot: MessagesUndoSendTargetSnapshot.Snapshot) throws {
        let part = snapshot.part, row = part.observation
        guard snapshot.canVerifyBaseline, row.hasExclusiveChatMembership,
              row.baselineEditDate == 0, try pristine(row.summaryInfo),
              row.subjectUTF8 == .null || row.subjectUTF8 == .value(Data()),
              row.balloonBundleUTF8 == .null || row.balloonBundleUTF8 == .value(Data()),
              row.schedule.type == .value(0), row.schedule.state == .value(0),
              snapshot.attachments.isEmpty, snapshot.selectedAttachment == nil,
              part.nativeParts.count == 1, part.selectedPart.index == 0,
              part.selectedPart.attachmentGUID == nil, part.fullText.utf8.count <= 2048,
              !part.fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !part.fullText.utf8.contains(0), !part.fullText.contains("\u{fffc}"),
              let span = NativeMessageParts.singleActionRange(for: part.selectedPart,
                  among: part.nativeParts, text: part.fullText),
              span.location == 0, span.length == part.fullText.utf16.count,
              (try? NativeMessagesURL.message(messageGUID: row.identity.messageGUID,
                  nativePartIndex: 0, nativePartGUID: nil)) != nil else {
            throw AppleError.validation("Undo Send requires a single unedited plain text message at native part zero.")
        }
    }
}

/// Only stable row selectors and evidence digests cross the worker boundary.
struct MessagesUndoSendRequest: Codable, Sendable {
    let version: Int
    let chatRowID: Int64
    let messageRowID: Int64
    let partIndex: Int
    let baselineDigest: Data

    let neighbors: Data

    init(_ snapshot: MessagesUndoSendTargetSnapshot.Snapshot, neighbors: Data) throws {
        try MessagesUndoSendRestrictions.check(snapshot)
        guard neighbors.count == 32 else { throw Failure.invalidBinding }
        self.neighbors = neighbors
        let identity = snapshot.part.observation.identity
        version = 1
        chatRowID = identity.chatRowid
        messageRowID = identity.messageRowid
        partIndex = snapshot.part.selectedPart.index
        baselineDigest = MessagesUndoSendBaselineDigest.digest(snapshot)
    }

    func matches(_ snapshot: MessagesUndoSendTargetSnapshot.Snapshot) throws -> Bool {
        try Self(snapshot, neighbors: neighbors).encoded() == encoded()
    }

    enum Failure: Error { case invalidBinding }

    func encoded() throws -> Data {
        guard version == 1, chatRowID > 0, messageRowID > 0,
              partIndex == 0, neighbors.count == 32, baselineDigest.count == 32 else {
            throw Failure.invalidBinding
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    static func decode(_ bytes: Data?) throws -> Self {
        guard let bytes, bytes.count <= 512 else { throw Failure.invalidBinding }
        let result = try JSONDecoder().decode(Self.self, from: bytes)
        // Each request comes from the local encoder. Requiring its precise form
        // also rejects duplicate or unknown fields and trailing data.
        guard try result.encoded() == bytes else { throw Failure.invalidBinding }
        return result
    }
}

struct MessagesUndoSendBinding {
    let command: WorkerCommand
    let target: WorkerObservedTargetBinding

    init(_ request: MessagesUndoSendRequest) throws {
        let payload = try request.encoded()
        func digest(_ value: String) throws -> AppleAutomationJournal.TargetDigest {
            try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: value)
        }
        let key = request.baselineDigest.base64EncodedString()
        command = try WorkerCommand(name: "messages.undo-send", payload: payload)
        target = WorkerObservedTargetBinding(
            operationType: .undoSend,
            conversationDigest: try digest("undo-chat-v1:\(request.chatRowID):\(key)"),
            messageDigest: try digest("undo-message-v1:\(request.messageRowID):\(key)"),
            partDigest: try digest("undo-part-v1:\(request.partIndex):\(key)"),
            minimumEvidence: .init(
                targetHash: try digest(String(decoding: payload, as: UTF8.self)),
                targetLength: payload.count))
    }

    func resolvedAction() throws -> WorkerResolvedAction {
        try WorkerResolvedAction(target: target) { _ in command }
    }
}
