import AppleKit
import CryptoKit
import Foundation

/// The user selects a saved text bubble visible in the current conversation.
/// Never navigate, infer a chat from a title, or publish the text in a request.
struct MessagesTypingTarget {
    let identity: MessagesUndoSendIdentity.Snapshot
    let text: String
    let latest: Bool

    var fingerprint: Data {
        var hash = SHA256()
        func add(_ data: Data) {
            hash.update(data: Data(String(data.count).utf8))
            hash.update(data: Data([0]))
            hash.update(data: data)
        }
        func route(_ field: MessagesUndoSendIdentity.RouteField) {
            switch field {
            case .missing: add(Data([0]))
            case .null: add(Data([1]))
            case .text(let bytes): add(Data([2]) + bytes)
            }
        }
        let id = identity
        for item in [id.chatGUID, id.messageGUID, String(id.chatStyle), String(id.sentDateRaw), text] {
            add(Data(item.utf8))
        }
        for item in [id.chatIdentifier, id.chatService, id.account, id.accountGUID] { route(item) }
        for handle in id.participantHandles { add(Data(handle.utf8)) }
        return Data(hash.finalize())
    }

    func authorize(_ gate: MessagesWriteGuard.Gate, operation: String = "Typing") throws {
        if gate.sandboxActive {
            guard identity.chatStyle == 45, identity.participantHandles.count == 1,
                  let address = identity.participantHandles.first,
                  Send.isAllowlisted(address, among: gate.allowedRecipients),
                  !gate.sandboxPrefix.isEmpty, text.utf8.starts(with: gate.sandboxPrefix.utf8) else {
                throw AppleError.safetyViolation("\(operation) requires a labeled message and one allowed direct recipient.", sandbox: true)
            }
        }
    }

    static func read(path: String, chat: Int64, message: Int64, deadline: WorkerDeadline,
                     checkUniqueText: Bool = false,
                     validate: (SQLiteReadTransaction, MessagesUndoSendIdentity.Snapshot) throws -> Void = { _, _ in }) throws -> Self {
        try checkMessagesAXDeadline(deadline)
        return try SQLiteReader.withBoundedReadTransaction(path: path,
            limits: .init(timeout: min(8, Double(deadline.remainingNanoseconds) / 1e9),
                          rows: 250_000, bytes: 384 << 20, valueBytes: 2 << 20),
            isCancelled: { Task.isCancelled || deadline.expired }) { scope in
            let obs = try MessagesUndoSendObservation.read(in: scope, chat: .rowid(chat), message: .rowid(message))
            let id = obs.identity
            let service = Data("iMessage".utf8)
            guard id.chatService == .text(service), obs.serviceUTF8 == .value(service),
                  obs.hasExclusiveChatMembership, obs.dateRetracted == .value(0),
                  id.chatStyle == 45 ? id.participantHandles.count == 1 : id.participantHandles.count > 1 else {
                throw MessagesAXNavigationError.targetDrift
            }
            let part = try MessagesUndoSendPart.resolve(obs, partIndex: 0, deadline: deadline)
            let text = part.fullText
            guard part.nativeParts.count == 1, part.selectedPart.attachmentGUID == nil,
                  (12...2048).contains(text.utf8.count), !text.contains("\u{FFFC}"),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MessagesAXNavigationError.targetDrift
            }
            let row = try MessagesNativeTargetLookup.one(scope, """
                SELECT m._rowid_ AS newest, \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS encoding
                FROM chat_message_join j JOIN message m ON m._rowid_=j.message_id
                WHERE j.chat_id=CAST(?1 AS INTEGER) ORDER BY m.date DESC,m._rowid_ DESC LIMIT 1
                """, [String(chat)])
            if checkUniqueText {
                let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["encoding"])
                try MessagesReplyWorkerTarget(databasePath: path).checkUniqueBubble(
                    in: scope, excluding: message, literal: Data(text.utf8), encoding: encoding, deadline: deadline)
            }
            try validate(scope, id)
            return Self(identity: id, text: text, latest: row.values["newest"] == .integer(message))
        }
    }
}
