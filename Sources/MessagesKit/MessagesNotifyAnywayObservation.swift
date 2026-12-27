import AppleKit
import Foundation

/// Persisted delivery evidence for one outgoing iMessage. Neither flag describes
/// the recipient's current Focus setting or confirms a notification was shown.
struct MessagesNotifyAnywayObservation {
    enum Failure: Error { case unobservable }
    enum Change: Equatable { case ineligible, inconsistent, unchanged, recorded }

    let identity: MessagesUndoSendIdentity.Snapshot
    let deliveredQuietly: Bool
    let notifiedRecipient: Bool

    static func read(databasePath: String, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector, deadline: WorkerDeadline,
                     isCancelled: @escaping () -> Bool = { false }) throws -> Self {
        func checkpoint() throws {
            if isCancelled() { throw WorkerProtocolError.cancelled }
            try checkMessagesAXDeadline(deadline)
        }
        try checkpoint()
        let remaining = deadline.remainingNanoseconds
        guard remaining > 0 else { throw MessagesAXNavigationError.deadlineExpired }
        var interruptedByDeadline = false
        do {
            return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
                limits: .init(timeout: min(2, Double(remaining) / 1_000_000_000),
                              rows: 4096, bytes: 1_048_576, valueBytes: 4096),
                isCancelled: {
                    if isCancelled() { return true }
                    interruptedByDeadline = deadline.expired
                    return interruptedByDeadline
                }) { scope in
                return try observe(in: scope, chat: chat, message: message, checkpoint: checkpoint)
            }
        } catch SQLiteReadTransaction.Failure.cancelled where interruptedByDeadline {
            throw MessagesAXNavigationError.deadlineExpired
        }
    }

    static func observe(in scope: SQLiteReadTransaction, chat: ChatDB.ExactChatSelector,
                                message: ChatDB.ExactMessageSelector, checkpoint: () throws -> Void) throws -> Self {
        let identity = try MessagesUndoSendIdentity.read(in: scope, chat: chat, message: message)
        _ = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: "message",
            required: ["service", "is_from_me", "is_sent", "error", "was_delivered_quietly", "did_notify_recipient"],
            unsupported: Failure.unobservable)
        let byMessage = MessagesNativeTargetLookup.membershipPredicate(column: "message_id", id: identity.messageRowid)
        var result: Self?
        // The identity reader established the chosen membership. Check for
        // a second candidate, including malformed numeric keys, before
        // accepting either delivery flag.
        try scope.forEachRow("""
            SELECT m.was_delivered_quietly, m.did_notify_recipient FROM message AS m
            WHERE m._rowid_=CAST(?1 AS INTEGER)
              AND NOT EXISTS (
                SELECT 1 FROM chat_message_join
                WHERE \(byMessage)
                LIMIT 1 OFFSET 1
              )
              AND typeof(m.service)='text' AND CAST(m.service AS BLOB)=CAST('iMessage' AS BLOB)
              AND typeof(m.is_from_me)='integer' AND m.is_from_me=1
              AND typeof(m.is_sent)='integer' AND m.is_sent=1
              AND typeof(m.error)='integer' AND m.error=0
              AND typeof(m.was_delivered_quietly)='integer' AND m.was_delivered_quietly IN (0,1)
              AND typeof(m.did_notify_recipient)='integer' AND m.did_notify_recipient IN (0,1)
            """, [String(identity.messageRowid)]) { row in
            guard case .integer(let quiet)? = row.values["was_delivered_quietly"],
                  case .integer(let notified)? = row.values["did_notify_recipient"] else {
                throw Failure.unobservable
            }
            result = Self(identity: identity, deliveredQuietly: quiet == 1, notifiedRecipient: notified == 1)
        }
        try checkpoint()
        guard let result else { throw Failure.unobservable }
        return result
    }

    func change(to after: Self) -> Change {
        guard deliveredQuietly, !notifiedRecipient else { return .ineligible }
        guard identity.matches(after.identity), after.deliveredQuietly else { return .inconsistent }
        return after.notifiedRecipient ? .recorded : .unchanged
    }
}
