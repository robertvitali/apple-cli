import AppleKit
import Foundation

/// Binds the selected chat/message and its attachments in one caller-owned read
/// transaction. UI eligibility, participants and native-part checks are separate.
enum MessagesAttachmentTargetSnapshot {
    enum Failure: Error, Equatable { case invalidTarget, unsupportedSchema, targetDrift }

    static func read(in scope: SQLiteReadTransaction, chatRowid: Int64, chatGUID: String,
                     messageRowid: Int64, messageGUID: String) throws -> [MessagesAttachmentSnapshot.Item] {
        guard chatRowid > 0, messageRowid > 0,
              validGUID(chatGUID), validGUID(messageGUID) else { throw Failure.invalidTarget }
        for (table, required) in [("chat", Set(["guid"])), ("message", Set(["guid"])),
                                  ("chat_message_join", Set(["chat_id", "message_id"]))] {
            _ = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: table, required: required,
                unsupported: Failure.unsupportedSchema)
        }
        // A row-ID selector still has to resolve to a uniquely owned native GUID.
        try verifyOwner(scope, table: .chat, guid: chatGUID, rowid: chatRowid)
        try verifyOwner(scope, table: .message, guid: messageGUID, rowid: messageRowid)
        var memberships = 0
        try scope.forEachRow("""
            SELECT chat_id, message_id FROM chat_message_join
            WHERE \(try MessagesAttachmentSnapshot.membership(in: scope, table: "chat_message_join", column: "message_id", id: messageRowid))
            LIMIT 2
            """, [String(messageRowid)]) { row in
            guard case .integer(let chat)? = row.values["chat_id"], chat == chatRowid,
                  case .integer(let message)? = row.values["message_id"], message == messageRowid else { throw Failure.targetDrift }
            memberships += 1
        }
        guard memberships == 1 else { throw Failure.targetDrift }
        var matches = 0
        try scope.forEachRow("""
            SELECT \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding,
                   CASE WHEN typeof(c.guid)='text' THEN CAST(c.guid AS BLOB) END AS chat_guid,
                   CASE WHEN typeof(m.guid)='text' THEN CAST(m.guid AS BLOB) END AS message_guid
            FROM chat AS c CROSS JOIN message AS m
            WHERE c._rowid_=CAST(?1 AS INTEGER) AND m._rowid_=CAST(?2 AS INTEGER)
            LIMIT 2
            """, [String(chatRowid), String(messageRowid)]) { row in
            let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["text_encoding"])
            guard let actualChat = try encoding.exactText(row.values["chat_guid"]),
                  let actualMessage = try encoding.exactText(row.values["message_guid"]),
                  actualChat.utf8.elementsEqual(chatGUID.utf8),
                  actualMessage.utf8.elementsEqual(messageGUID.utf8) else { throw Failure.targetDrift }
            matches += 1
        }
        guard matches == 1 else { throw Failure.targetDrift }
        return try MessagesAttachmentSnapshot.read(in: scope, messageRowid: messageRowid)
    }

    private static func verifyOwner(_ scope: SQLiteReadTransaction, table: MessagesNativeTargetLookup.GUIDTable,
                                    guid: String, rowid: Int64) throws {
        let query = try MessagesAttachmentSnapshot.ownerQuery(in: scope, table: table, guid: guid)
        var found = false
        try scope.forEachRow(query, [guid], trailingBlob: Data(guid.utf8)) { row in
            guard !found, case .integer(rowid)? = row.values["rowid"],
                  case .text("text")? = row.values["kind"] else { throw Failure.targetDrift }
            found = true
        }
        guard found else { throw Failure.targetDrift }
    }

    private static func validGUID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 &&
            !value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}
