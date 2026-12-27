import AppleKit
import Foundation

/// Reads attachment membership inside the caller's pinned transaction. The
/// caller must verify exact conversation/message identity in that same scope.
enum MessagesAttachmentSnapshot {
    enum Failure: Error, Equatable {
        case invalidTarget, unsupportedSchema, incompleteIdentity, duplicateIdentity, tooManyAttachments
    }

    struct Item: Sendable {
        let identity: MessagesAttachmentRetrievalState.Identity
        let filename: String?
        let transfer: ChatDB.NativeAttachmentTransfer
    }

    static func read(in scope: SQLiteReadTransaction, messageRowid: Int64, forUndoSend: Bool = false) throws -> [Item] {
        guard messageRowid > 0 else { throw Failure.invalidTarget }
        let attachmentColumns = try storedColumns(in: scope, table: "attachment", required: ["guid"],
            optional: ["filename", "transfer_state"], unsupported: Failure.unsupportedSchema)
        _ = try storedColumns(in: scope, table: "message_attachment_join", required: ["message_id", "attachment_id"],
            usesRowid: false, unsupported: Failure.unsupportedSchema)
        let probe = MessagesNativeTargetLookup.StoredTextEncoding.probe
        // Allow up to two UTF-16 bytes per UTF-8 byte before checking decoded
        // length. Keep Undo Send's existing on-disk limit for its own contract.
        let maximumStoredBytes = forUndoSend ? "4096" : "4096 * length(\(probe))"
        let filename = attachmentColumns.contains("filename")
            ? "CASE WHEN typeof(a.filename)='text' AND length(CAST(a.filename AS BLOB)) BETWEEN 1 AND \(maximumStoredBytes) THEN CAST(a.filename AS BLOB) END"
            : "NULL"
        // LEFT JOIN preserves dangling membership. The integer guard prevents
        // SQLite numeric coercion from manufacturing an attachment identity.
        let predicate = forUndoSend
            ? MessagesNativeTargetLookup.undoSendMembership(column: "maj.message_id", id: messageRowid)
            : try membership(in: scope, table: "message_attachment_join", column: "maj.message_id", id: messageRowid)
        let sql = """
            SELECT \(probe) AS text_encoding, typeof(maj.message_id) AS message_type,
                   typeof(maj.attachment_id) AS edge_type,
                   CASE WHEN typeof(maj.attachment_id)='integer' THEN maj.attachment_id END AS edge_id,
                   a._rowid_ AS attachment_rowid,
                   CASE WHEN typeof(a.guid)='text' AND length(CAST(a.guid AS BLOB)) BETWEEN 1 AND \(maximumStoredBytes)
                        THEN CAST(a.guid AS BLOB) END AS attachment_guid,
                   \(filename) AS filename,
                   \(NativeAttachmentTransferDecoder.projection(columns: attachmentColumns))
            FROM message_attachment_join AS maj
            LEFT JOIN attachment AS a ON typeof(maj.attachment_id)='integer' AND a._rowid_=maj.attachment_id
            WHERE \(predicate)
            LIMIT 1025
            """
        var items: [Item] = []
        var rowids = Set<Int64>()
        var guids = Set<Data>()
        try scope.forEachRow(sql, [String(messageRowid)]) { row in
            let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["text_encoding"])
            guard items.count < MessagesAttachmentRetrievalState.maximumAttachments else { throw Failure.tooManyAttachments }
            guard case .text("integer")? = row.values["message_type"],
                  case .text("integer")? = row.values["edge_type"],
                  case .integer(let edge)? = row.values["edge_id"],
                  case .integer(let rowid)? = row.values["attachment_rowid"], rowid == edge,
                  let guid = try encoding.exactText(row.values["attachment_guid"]),
                  let identity = MessagesAttachmentRetrievalState.Identity(rowid: rowid, guid: guid)
            else { throw Failure.incompleteIdentity }
            guard rowids.insert(rowid).inserted, guids.insert(identity.guid).inserted else { throw Failure.duplicateIdentity }
            let filename = try encoding.exactText(row.values["filename"])
            let path = forUndoSend ? filename : filename.flatMap { $0.utf8.count <= 4096 ? $0 : nil }
            items.append(Item(identity: identity, filename: path, transfer: NativeAttachmentTransferDecoder.decode(row)))
        }
        return items
    }

    // A stored value can predate its column declaration. SQLite applies the
    // current affinity to index bounds, which can hide a legacy value. Use
    // the index only for known compatible types. Fallbacks retain the same
    // snapshot, result limits, cancellation checks and transaction deadline.
    private static func declaredType(in scope: SQLiteReadTransaction, table: String, column: String) throws -> String? {
        var result: String?
        try scope.forEachTableColumn(table) { row in
            if case .text(let name)? = row.values["column_name"], name.lowercased() == column,
               case .text(let type)? = row.values["declared_type"] {
                result = type.uppercased()
            }
        }
        return result
    }

    static func ownerQuery(in scope: SQLiteReadTransaction, table: MessagesNativeTargetLookup.GUIDTable,
                           guid: String) throws -> String {
        switch try declaredType(in: scope, table: table.rawValue, column: "guid") {
        case "TEXT", "BLOB", "":
            return MessagesNativeTargetLookup.guidOwnerQuery(for: guid, in: table,
                physicalRowID: true, includeNumericPrefix: true)
        default:
            return """
                SELECT _rowid_ AS rowid, typeof(guid) AS kind FROM \(table.rawValue)
                WHERE CAST(guid AS BLOB) = CAST(?1 AS BLOB) OR (typeof(guid)='blob' AND guid=?2)
                LIMIT 2
                """
        }
    }

    static func membership(in scope: SQLiteReadTransaction, table: String, column: String, id: Int64) throws -> String {
        let name = String(column.split(separator: ".").last ?? "")
        let type = try declaredType(in: scope, table: table, column: name)
        let useRange = type == "INTEGER" || type == "INT" || type == "BLOB" || type == ""
        return MessagesNativeTargetLookup.undoSendMembership(column: column, id: id, useRange: useRange)
    }

    /// Callers project TEXT as BLOB after a storage-class check, retaining bytes
    /// that Foundation may otherwise remove during display-oriented decoding.
    static func exactText(_ value: SQLiteReader.Row.Value?) throws -> String? {
        guard case .blob(let bytes)? = value else { return nil }
        guard let text = String(data: bytes, encoding: .utf8), text.utf8.elementsEqual(bytes) else {
            throw SQLiteReadTransaction.Failure.invalidText
        }
        return text
    }

    /// Require physical columns for every observation used by this reader.
    /// Table metadata and values come from the same pinned snapshot.
    static func storedColumns(in scope: SQLiteReadTransaction, table: String,
                              required: Set<String>, optional: Set<String> = [],
                              usesRowid: Bool = true, unsupported: any Error) throws -> Set<String> {
        var ordinary = false
        try scope.forEachRow("SELECT type, rootpage FROM main.sqlite_schema WHERE type IN ('table','view') AND name=?1 COLLATE NOCASE", [table]) { row in
            guard !ordinary, case .text("table")? = row.values["type"],
                  case .integer(let root)? = row.values["rootpage"], root > 0 else { throw unsupported }
            ordinary = true
        }
        guard ordinary else { throw unsupported }
        let used = required.union(optional)
        var stored = Set<String>()
        try scope.forEachTableColumn(table) { row in
            guard case .text(let name)? = row.values["column_name"],
                  case .integer(let hidden)? = row.values["hidden_kind"] else { throw unsupported }
            let key = name.lowercased()
            guard !(usesRowid && key == "_rowid_"), hidden == 0 || !used.contains(key) else { throw unsupported }
            if hidden == 0 { stored.insert(key) }
        }
        guard required.isSubset(of: stored) else { throw unsupported }
        return stored
    }
}
