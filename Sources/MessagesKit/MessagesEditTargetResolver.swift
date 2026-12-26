import AppleKit
import Foundation

/// A bounded, transaction-consistent edit observation. Runtime action availability,
/// time eligibility, sandbox recipient authorization and worker acknowledgement
/// remain separate gates; this snapshot alone never authorizes an edit.
enum MessagesEditTargetResolver {
    enum Failure: Error { case invalidTarget, targetNotFound, unsupportedSchema, sandboxViolation }
    struct Snapshot: Encodable, Sendable {
        let chatRowid: Int64
        let chatGUID: String
        let messageRowid: Int64
        let messageGUID: String
        let sentDateRaw: Int64
        let chatStyle: Int64
        let partIndex: Int
        let partText: String
        let fullText: String
        let nativeParts: [NativeMessageParts.NativePart]
        let participantHandles: [String]
        let editContext: ChatDB.ExactNativeEditContext
    }

    static func read(databasePath: String, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector, partIndex: Int,
                     sandboxPrefix: String?, deadline: WorkerDeadline,
                     isCancelled: @escaping () -> Bool = { false }) throws -> Snapshot {
        func checkpoint() throws {
            if isCancelled() { throw WorkerProtocolError.cancelled }
            try checkMessagesAXDeadline(deadline)
        }
        try checkpoint()
        guard (0...Int(Int32.max)).contains(partIndex) else { throw Failure.invalidTarget }
        return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
            limits: .init(timeout: min(5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
                          rows: 4096, bytes: 16 * 1024 * 1024, valueBytes: 1_048_576),
            isCancelled: { isCancelled() || deadline.expired }) { scope in
            var columnTypes: [String: [String: ColumnType]] = [:]
            for (table, columns) in [
                ("chat", Set(["guid", "style"])),
                ("message", Set(["guid", "text", "attributedbody", "is_from_me", "is_sent", "service", "date", "error",
                                  "date_edited", "date_retracted", "message_summary_info"])),
                ("chat_message_join", Set(["chat_id", "message_id"])),
                ("handle", Set(["id"])), ("chat_handle_join", Set(["chat_id", "handle_id"]))
            ] {
                columnTypes[table] = try checkedColumnTypes(table, required: columns, scope: scope)
            }
            func guidPredicate(_ guid: String, in table: MessagesNativeTargetLookup.GUIDTable) -> String {
                let useIndex = columnTypes[table.rawValue]?["guid"]?.supportsGUIDIndex == true
                return MessagesNativeTargetLookup.guidBytesPredicate(for: guid, useIndex: useIndex)
            }
            let chatPredicate: String, chatValue: String, chatBytes: Data?
            switch chat {
            case .rowid(let id):
                guard id > 0 else { throw Failure.invalidTarget }
                chatPredicate = "_rowid_=CAST(?1 AS INTEGER)"
                chatValue = String(id)
                chatBytes = nil
            case .guid(let guid):
                guard safe(guid) else { throw Failure.invalidTarget }
                chatPredicate = guidPredicate(guid, in: .chat)
                chatValue = guid
                chatBytes = Data(guid.utf8)
            }
            let chatRow = try single(scope, """
                SELECT _rowid_ AS id, CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS guid,
                       style, \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS encoding
                FROM chat WHERE \(chatPredicate) LIMIT 2
                """, [chatValue], trailingBlob: chatBytes)
            let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: chatRow.values["encoding"])
            guard case .integer(let chatID)? = chatRow.values["id"], chatID > 0,
                  let chatGUID = try encoding.exactText(chatRow.values["guid"]), safe(chatGUID),
                  case .integer(let style)? = chatRow.values["style"], [43, 45].contains(style) else { throw Failure.invalidTarget }
            let messagePredicate: String, messageValue: String, messageBytes: Data?
            switch message {
            case .rowid(let id):
                guard id > 0 else { throw Failure.invalidTarget }
                messagePredicate = "_rowid_=CAST(?1 AS INTEGER)"
                messageValue = String(id)
                messageBytes = nil
            case .guid(let guid):
                guard safe(guid) else { throw Failure.invalidTarget }
                messagePredicate = guidPredicate(guid, in: .message)
                messageValue = guid
                messageBytes = Data(guid.utf8)
            }
            let row = try single(scope, """
                SELECT _rowid_ AS id, CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS guid,
                       typeof(text) AS text_type, CASE WHEN typeof(text)='text' THEN CAST(text AS BLOB) END AS text,
                       attributedBody, is_from_me, is_sent, CASE WHEN typeof(service)='text' THEN CAST(service AS BLOB) END AS service,
                       date, error, date_edited, date_retracted, message_summary_info
                FROM message WHERE \(messagePredicate) LIMIT 2
                """, [messageValue], trailingBlob: messageBytes)
            guard case .integer(let messageID)? = row.values["id"], messageID > 0,
                  let messageGUID = try encoding.exactText(row.values["guid"]), safe(messageGUID),
                  case .integer(1)? = row.values["is_from_me"], case .integer(1)? = row.values["is_sent"],
                  try encoding.exactText(row.values["service"])?.utf8.elementsEqual("iMessage".utf8) == true, case .integer(0)? = row.values["error"],
                  case .integer(let date)? = row.values["date"], date > 0,
                  case .integer(let edited)? = row.values["date_edited"], edited >= 0,
                  case .integer(0)? = row.values["date_retracted"],
                  case .blob(let blob)? = row.values["attributedBody"],
                  case .blob(let summaryBlob)? = row.values["message_summary_info"] else { throw Failure.invalidTarget }
            // Validate GUID ownership even when the caller selected a row ID.
            let owners: [(MessagesNativeTargetLookup.GUIDTable, String, Int64)] = [
                (.chat, chatGUID, chatID), (.message, messageGUID, messageID)
            ]
            for (table, guid, id) in owners {
                let predicate = guidPredicate(guid, in: table)
                let owner = try single(scope, "SELECT _rowid_ AS id FROM \(table.rawValue) WHERE \(predicate) LIMIT 2",
                                       [guid], trailingBlob: Data(guid.utf8))
                guard case .integer(let actual)? = owner.values["id"], actual == id else { throw Failure.invalidTarget }
            }
            let messageEdge = MessagesNativeTargetLookup.castMembershipPredicate(column: "message_id", id: messageID,
                useRange: columnTypes["chat_message_join"]?["message_id"]?.supportsIntegerRange == true)
            let membership = try single(scope, """
                SELECT chat_id,message_id FROM chat_message_join
                WHERE \(messageEdge)
                  AND CAST(chat_id AS INTEGER)=CAST(?2 AS INTEGER) LIMIT 2
                """, [String(messageID), String(chatID)])
            guard case .integer(let joinedChat)? = membership.values["chat_id"], joinedChat == chatID,
                  case .integer(let joinedMessage)? = membership.values["message_id"], joinedMessage == messageID else { throw Failure.invalidTarget }
            try checkpoint()
            let decoded = NativeMessageParts.decode(blob, requireExactText: true)
            guard decoded.nativePartsAvailable, let parts = decoded.nativeParts, let fullText = decoded.text,
                  let part = parts.first(where: { $0.index == partIndex }), part.attachmentGUID == nil,
                  let nativeRange = NativeMessageParts.singleActionRange(for: part, among: parts, text: fullText),
                  let range = Range(NSRange(location: nativeRange.location, length: nativeRange.length), in: fullText) else { throw Failure.invalidTarget }
            switch row.values["text_type"] {
            case .text("null"): break
            case .text("text"):
                guard let text = try encoding.exactText(row.values["text"]), text.utf8.elementsEqual(fullText.utf8) else { throw Failure.invalidTarget }
            default: throw Failure.invalidTarget
            }
            var budget = NativeEditContextDecoder.Budget()
            let summary = try NativeEditContextDecoder.decode(summaryBlob, budget: &budget,
                requireExactHistoryText: true, checkCancellation: checkpoint)
            guard summary.status == "available" else { throw Failure.invalidTarget }
            let participantEdge = MessagesNativeTargetLookup.castMembershipPredicate(column: "j.chat_id", id: chatID,
                useRange: columnTypes["chat_handle_join"]?["chat_id"]?.supportsIntegerRange == true)
            var participants: [String] = []
            try scope.forEachRow("""
                SELECT j.chat_id,j.handle_id,h._rowid_ AS actual_handle,
                       CASE WHEN typeof(h.id)='text' THEN CAST(h.id AS BLOB) END AS address
                FROM chat_handle_join j LEFT JOIN handle h ON h._rowid_=j.handle_id
                WHERE \(participantEdge) LIMIT 33
                """, [String(chatID)]) { member in
                guard case .integer(let joined)? = member.values["chat_id"], joined == chatID,
                      case .integer(let handle)? = member.values["handle_id"], handle > 0,
                      case .integer(let actual)? = member.values["actual_handle"], actual == handle,
                      let address = try encoding.exactText(member.values["address"]), safe(address), participants.count < 32,
                      !participants.contains(where: { $0.utf8.elementsEqual(address.utf8) }) else { throw Failure.invalidTarget }
                participants.append(address)
            }
            guard !participants.isEmpty else { throw Failure.invalidTarget }
            participants.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            if let sandboxPrefix {
                guard !sandboxPrefix.isEmpty, style == 45, participants.count == 1,
                      fullText.utf8.starts(with: sandboxPrefix.utf8) else { throw Failure.sandboxViolation }
            }
            try checkpoint()
            return Snapshot(chatRowid: chatID, chatGUID: chatGUID, messageRowid: messageID, messageGUID: messageGUID,
                sentDateRaw: date, chatStyle: style, partIndex: partIndex, partText: String(fullText[range]), fullText: fullText,
                nativeParts: parts, participantHandles: participants,
                editContext: .init(date_edited: NativeMessageStatusDecoder.timestamp(raw: edited),
                                   date_retracted: NativeMessageStatusDecoder.timestamp(raw: 0), summary_info: summary))
        }
    }

    private static func safe(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512 && !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    private static func single(_ scope: SQLiteReadTransaction, _ sql: String, _ bindings: [String],
                               trailingBlob: Data? = nil) throws -> SQLiteReader.Row {
        var found: SQLiteReader.Row?
        try scope.forEachRow(sql, bindings, trailingBlob: trailingBlob) { row in
            guard found == nil else { throw Failure.invalidTarget }
            found = row
        }
        guard let found else { throw Failure.targetNotFound }
        return found
    }

    private enum ColumnType {
        case text, integer, untyped, other

        init(_ value: SQLiteReader.Row.Value?) {
            guard case .text(let type)? = value else { self = .other; return }
            switch type.uppercased() {
            case "TEXT": self = .text
            case "INTEGER", "INT": self = .integer
            case "", "BLOB": self = .untyped
            default: self = .other
            }
        }

        var supportsIntegerRange: Bool { self == .integer || self == .untyped }
        var supportsGUIDIndex: Bool { self == .text || self == .untyped }
    }

    private static func checkedColumnTypes(_ table: String, required: Set<String>,
                                           scope: SQLiteReadTransaction) throws -> [String: ColumnType] {
        let schema = try single(scope, "SELECT type,rootpage FROM sqlite_schema WHERE name=?1 COLLATE NOCASE", [table])
        guard case .text("table")? = schema.values["type"], case .integer(let root)? = schema.values["rootpage"], root > 0 else { throw Failure.unsupportedSchema }
        var columns: [String: ColumnType] = [:]
        try scope.forEachTableColumn(table) { row in
            guard case .text(let name)? = row.values["column_name"],
                  case .integer(let hidden)? = row.values["hidden_kind"] else { throw Failure.unsupportedSchema }
            let column = name.lowercased()
            guard column != "_rowid_" else { throw Failure.unsupportedSchema }
            if hidden == 0 && required.contains(column) {
                columns[column] = ColumnType(row.values["declared_type"])
            }
        }
        guard required.isSubset(of: columns.keys) else { throw Failure.unsupportedSchema }
        return columns
    }
}
