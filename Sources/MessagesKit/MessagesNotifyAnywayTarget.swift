import AppleKit
import Foundation

struct MessagesNotifyAnywayTarget {
    let target: MessagesTypingTarget
    let observation: MessagesNotifyAnywayObservation

    static func read(path: String, chat: Int64, message: Int64,
                     deadline: WorkerDeadline, notified: Bool = false) throws -> Self {
        var observation: MessagesNotifyAnywayObservation?
        let target = try MessagesTypingTarget.read(
            path: path, chat: chat, message: message, deadline: deadline,
            checkUniqueText: true
        ) { scope, identity in
            let marker = try MessagesNotifyAnywayObservation.observe(
                in: scope, chat: .rowid(chat), message: .rowid(message),
                checkpoint: { try checkMessagesAXDeadline(deadline) }
            )
            guard identity.matches(marker.identity),
                  marker.deliveredQuietly, marker.notifiedRecipient == notified else {
                throw MessagesAXNavigationError.targetDrift
            }

            try validateRoute(scope, identity: identity, deadline: deadline)
            try validateNewestOutgoing(scope, identity: identity)
            try checkMessagesAXDeadline(deadline)
            observation = marker
        }

        guard let observation else {
            throw MessagesAXNavigationError.targetDrift
        }
        return Self(target: target, observation: observation)
    }

    private static func validateRoute(
        _ scope: SQLiteReadTransaction,
        identity: MessagesUndoSendIdentity.Snapshot,
        deadline: WorkerDeadline
    ) throws {
        guard identity.chatStyle == 45,
              identity.participantHandles.count == 1,
              let address = identity.participantHandles.first,
              isDirectAddress(address),
              identity.chatIdentifier == .text(Data(address.utf8)),
              identity.chatGUID.utf8.elementsEqual("iMessage;-;\(address)".utf8),
              identity.chatService == .text(Data("iMessage".utf8)) else {
            throw MessagesAXNavigationError.targetDrift
        }

        let hasAccount = try nonblankAccount(identity.account)
        let hasAccountGUID = try nonblankAccount(identity.accountGUID)
        guard hasAccount || hasAccountGUID else {
            throw MessagesAXNavigationError.targetDrift
        }

        // Verify both conversation membership and native routing aliases.
        try MessagesStateScope.validate(scope, identity: identity, action: .read, deadline: deadline)
        try MessagesStateScope.validate(scope, identity: identity, action: .mute, deadline: deadline)
    }

    private static func isDirectAddress(_ value: String) -> Bool {
        let phone = #"\A\+[1-9][0-9]{6,14}\z"#
        let email = #"\A[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)+\z"#
        return value.range(of: phone, options: .regularExpression) != nil ||
            value.range(of: email, options: .regularExpression) != nil
    }

    private static func nonblankAccount(
        _ field: MessagesUndoSendIdentity.RouteField
    ) throws -> Bool {
        guard case .text(let bytes) = field else { return false }
        guard let value = String(data: bytes, encoding: .utf8),
              value.utf8.elementsEqual(bytes),
              value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw MessagesAXNavigationError.targetDrift
        }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func validateNewestOutgoing(
        _ scope: SQLiteReadTransaction,
        identity: MessagesUndoSendIdentity.Snapshot
    ) throws {
        let selected = try MessagesNativeTargetLookup.one(scope, """
            SELECT schedule_type, schedule_state
            FROM message WHERE _rowid_=CAST(?1 AS INTEGER)
            """, [String(identity.messageRowid)])

        guard selected.values["schedule_type"] == .integer(0),
              selected.values["schedule_state"] == .integer(0) else {
            throw MessagesAXNavigationError.targetDrift
        }

        // Membership has already been validated in this transaction.
        // The native conversation action skips incoming and scheduled items.
        // Every other outgoing candidate must precede the target by both
        // insertion order and date, regardless of its delivery flags.
        try scope.forEachRow("""
            SELECT 1 AS conflict
            FROM chat_message_join j
            JOIN message m ON m._rowid_=j.message_id
            WHERE j.chat_id=CAST(?1 AS INTEGER)
              AND CASE
                  WHEN typeof(m.is_from_me)<>'integer' THEN 1
                  WHEN m.is_from_me=0 THEN 0
                  WHEN m.is_from_me<>1 THEN 1
                  WHEN typeof(m.schedule_type)<>'integer'
                    OR typeof(m.schedule_state)<>'integer'
                    OR m.schedule_type NOT BETWEEN 0 AND 3
                    OR m.schedule_state NOT BETWEEN 0 AND 3 THEN 1
                  WHEN m.schedule_type=2 AND m.schedule_state=2 THEN 0
                  WHEN typeof(m.date)<>'integer' OR m.date<=0 THEN 1
                  WHEN m._rowid_=CAST(?2 AS INTEGER) THEN 0
                  ELSE m._rowid_>=CAST(?2 AS INTEGER)
                    OR m.date>=CAST(?3 AS INTEGER)
                    OR (
                        m.date<=9999999999 AND CAST(?3 AS INTEGER)>9999999999
                        AND (
                            m.date>CAST(?3 AS INTEGER)/1000000000
                            OR (
                                m.date=CAST(?3 AS INTEGER)/1000000000
                                AND CAST(?3 AS INTEGER)%1000000000=0
                            )
                        )
                    )
                  END
            LIMIT 1
            """, [String(identity.chatRowid), String(identity.messageRowid),
                  String(identity.sentDateRaw)]) { _ in
            throw MessagesAXNavigationError.targetDrift
        }
    }
}
