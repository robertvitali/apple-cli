import AppleKit
import Foundation

/// Stable identity only: not ownership, native-part eligibility or retraction
/// evidence. Before/after readers must read their additional fields in the same
/// transaction as this envelope, and separately qualify native marker semantics.
enum MessagesUndoSendIdentity {
    enum Failure: Error { case invalidTarget, targetNotFound, unsupportedSchema, candidateLimit }

    enum RouteField: Equatable, Sendable {
        case missing, null, text(Data)

        init(_ value: SQLiteReader.Row.Value?, encoding: MessagesNativeTargetLookup.StoredTextEncoding) throws {
            switch value {
            case nil: self = .missing
            case .null: self = .null
            case .blob:
                guard let text = try encoding.exactText(value), text.utf8.count <= 4096 else { throw Failure.invalidTarget }
                self = .text(Data(text.utf8))
            default: throw Failure.invalidTarget
            }
        }
    }

    struct Snapshot: Sendable {
        let chatRowid: Int64
        let chatGUID: String
        let chatStyle: Int64
        let messageRowid: Int64
        let messageGUID: String
        let sentDateRaw: Int64
        let participantHandles: [String]
        private(set) var chatIdentifier: RouteField = .missing
        private(set) var chatService: RouteField = .missing
        private(set) var account: RouteField = .missing
        private(set) var accountGUID: RouteField = .missing

        func matches(_ other: Snapshot) -> Bool {
            chatRowid == other.chatRowid && chatStyle == other.chatStyle &&
                chatIdentifier == other.chatIdentifier && chatService == other.chatService &&
                account == other.account && accountGUID == other.accountGUID &&
                messageRowid == other.messageRowid && sentDateRaw == other.sentDateRaw &&
                chatGUID.utf8.elementsEqual(other.chatGUID.utf8) &&
                messageGUID.utf8.elementsEqual(other.messageGUID.utf8) &&
                participantHandles.count == other.participantHandles.count &&
                zip(participantHandles, other.participantHandles).allSatisfy {
                    $0.utf8.elementsEqual($1.utf8)
                }
        }
    }

    static func read(databasePath: String, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector, deadline: WorkerDeadline,
                     isCancelled: @escaping () -> Bool = { false }) throws -> Snapshot {
        if isCancelled() { throw WorkerProtocolError.cancelled }
        try checkMessagesAXDeadline(deadline)
        return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
            limits: .init(timeout: min(5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
                          rows: 4096, bytes: 1_048_576, valueBytes: 4096),
            isCancelled: { isCancelled() || deadline.expired }) { scope in
            try read(in: scope, chat: chat, message: message)
        }
    }

    static func read(in scope: SQLiteReadTransaction, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector) throws -> Snapshot {
        let chatColumns = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: "chat",
            required: ["guid", "style"], optional: ["chat_identifier", "service_name"], unsupported: Failure.unsupportedSchema)
        let messageColumns = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: "message",
            required: ["guid", "date"], optional: ["account", "account_guid"], unsupported: Failure.unsupportedSchema)
        for (table, columns) in [
            ("chat_message_join", Set(["chat_id", "message_id"])),
            ("handle", Set(["id"])), ("chat_handle_join", Set(["chat_id", "handle_id"]))
        ] {
            _ = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: table,
                required: columns, unsupported: Failure.unsupportedSchema)
        }
        let chatKey: Int64
        switch chat {
        case .rowid(let id):
            guard id > 0 else { throw Failure.invalidTarget }
            chatKey = id
        case .guid(let guid):
            guard safe(guid) else { throw Failure.invalidTarget }
            chatKey = try owner(scope, guid: guid, table: .chat)
        }
        let chatRow = try single(scope, """
            SELECT _rowid_ AS id, style, \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding,
                   CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS guid
                   \(routeProjection("chat_identifier", in: chatColumns)) \(routeProjection("service_name", in: chatColumns))
            FROM chat WHERE _rowid_=CAST(?1 AS INTEGER) LIMIT 2
            """, [String(chatKey)])
        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: chatRow.values["text_encoding"])
        guard case .integer(let chatID)? = chatRow.values["id"], chatID > 0,
              let chatGUID = try encoding.exactText(chatRow.values["guid"]), safe(chatGUID),
              case .integer(let style)? = chatRow.values["style"], [43, 45].contains(style) else {
            throw Failure.invalidTarget
        }
        let messageKey: Int64
        switch message {
        case .rowid(let id):
            guard id > 0 else { throw Failure.invalidTarget }
            messageKey = id
        case .guid(let guid):
            guard safe(guid) else { throw Failure.invalidTarget }
            messageKey = try owner(scope, guid: guid, table: .message)
        }
        let row = try single(scope, """
            SELECT _rowid_ AS id, date,
                   CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS guid
                   \(routeProjection("account", in: messageColumns)) \(routeProjection("account_guid", in: messageColumns))
            FROM message WHERE _rowid_=CAST(?1 AS INTEGER) LIMIT 2
            """, [String(messageKey)])
        guard case .integer(let messageID)? = row.values["id"], messageID > 0,
              let messageGUID = try encoding.exactText(row.values["guid"]), safe(messageGUID),
              case .integer(let date)? = row.values["date"], date > 0 else { throw Failure.invalidTarget }
        // ROWID selectors still require a unique GUID. GUID selectors have
        // already proved uniqueness and must round-trip byte for byte.
        switch chat {
        case .rowid:
            guard try owner(scope, guid: chatGUID, table: .chat) == chatID else { throw Failure.invalidTarget }
        case .guid(let guid):
            guard guid.utf8.elementsEqual(chatGUID.utf8) else { throw Failure.invalidTarget }
        }
        switch message {
        case .rowid:
            guard try owner(scope, guid: messageGUID, table: .message) == messageID else { throw Failure.invalidTarget }
        case .guid(let guid):
            guard guid.utf8.elementsEqual(messageGUID.utf8) else { throw Failure.invalidTarget }
        }
        let byMessage = MessagesNativeTargetLookup.undoSendMembership(column: "message_id", id: messageID)
        let membership = try single(scope, """
            SELECT chat_id,message_id FROM chat_message_join
            WHERE (\(byMessage))
              AND (chat_id=CAST(?2 AS INTEGER) OR CAST(chat_id AS INTEGER)=CAST(?2 AS INTEGER)
                   OR CAST(chat_id AS NUMERIC)=CAST(?2 AS INTEGER)) LIMIT 2
            """, [String(messageID), String(chatID)])
        guard case .integer(let joinedChat)? = membership.values["chat_id"], joinedChat == chatID,
              case .integer(let joinedMessage)? = membership.values["message_id"], joinedMessage == messageID else {
            throw Failure.invalidTarget
        }
        let byChat = MessagesNativeTargetLookup.undoSendMembership(column: "j.chat_id", id: chatID)
        var participants: [String] = []
        try scope.forEachRow("""
            SELECT j.chat_id,j.handle_id,h._rowid_ AS actual_handle,
                   CASE WHEN typeof(h.id)='text' THEN CAST(h.id AS BLOB) END AS address
            FROM chat_handle_join j LEFT JOIN handle h ON h._rowid_=j.handle_id
            WHERE \(byChat) LIMIT 33
            """, [String(chatID)]) { member in
            guard case .integer(let joined)? = member.values["chat_id"], joined == chatID,
                  case .integer(let handle)? = member.values["handle_id"], handle > 0,
                  case .integer(let actual)? = member.values["actual_handle"], actual == handle,
                  let address = try encoding.exactText(member.values["address"]), safe(address), participants.count < 32,
                  !participants.contains(where: { $0.utf8.elementsEqual(address.utf8) }) else {
                throw Failure.invalidTarget
            }
            participants.append(address)
        }
        guard !participants.isEmpty else { throw Failure.invalidTarget }
        participants.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return Snapshot(chatRowid: chatID, chatGUID: chatGUID, chatStyle: style,
                        messageRowid: messageID, messageGUID: messageGUID, sentDateRaw: date,
                        participantHandles: participants,
                        chatIdentifier: try RouteField(chatRow.values["chat_identifier"], encoding: encoding),
                        chatService: try RouteField(chatRow.values["service_name"], encoding: encoding),
                        account: try RouteField(row.values["account"], encoding: encoding), accountGUID: try RouteField(row.values["account_guid"], encoding: encoding))
    }

    static func owner(_ scope: SQLiteReadTransaction, guid: String,
                      table: MessagesNativeTargetLookup.GUIDTable) throws -> Int64 {
        let query = MessagesNativeTargetLookup.guidOwnerQuery(for: guid, in: table, physicalRowID: true)
        let row = try single(scope, query, [guid], trailingBlob: Data(guid.utf8))
        if case .text("limit")? = row.values["kind"] { throw Failure.candidateLimit }
        guard case .integer(let id)? = row.values["rowid"], id > 0,
              case .text("text")? = row.values["kind"] else { throw Failure.invalidTarget }
        return id
    }

    // Only fixed column names are supplied. Preserve omission, SQL NULL and exact UTF-8 independently.
    private static func routeProjection(_ name: String, in columns: Set<String>) -> String {
        guard columns.contains(name) else { return "" }
        return """
            , CASE WHEN typeof(\(name))='null' THEN NULL
                   WHEN typeof(\(name))='text' AND length(CAST(\(name) AS BLOB))<=4096 THEN CAST(\(name) AS BLOB)
                   ELSE -1 END AS \(name)
            """
    }

    private static func safe(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 &&
            !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    private static func single(_ scope: SQLiteReadTransaction, _ sql: String,
                               _ bindings: [String], trailingBlob: Data? = nil) throws -> SQLiteReader.Row {
        var found: SQLiteReader.Row?
        try scope.forEachRow(sql, bindings, trailingBlob: trailingBlob) { row in
            guard found == nil else { throw Failure.invalidTarget }
            found = row
        }
        guard let found else { throw Failure.targetNotFound }
        return found
    }
}
