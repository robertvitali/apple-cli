import AppleKit
import Foundation

/// Qualifies the scope of a conversation-wide native state change inside
/// the same pinned transaction as its exact identity.
enum MessagesStateScope {
    enum Failure: Error, Equatable {
        case unsupportedSchema
        case invalidMembership
        case duplicateGUID
        case sharedAlias
        case ambiguousRoster
    }

    static func validate(_ scope: SQLiteReadTransaction,
                         identity: MessagesUndoSendIdentity.Snapshot,
                         action: MessagesStateAction,
                         deadline: WorkerDeadline) throws {
        try checkMessagesAXDeadline(deadline)
        try rowidTable(scope, "chat", required: ["guid"])
        try requireTypes(scope, "chat", columns: ["guid"], allowed: ["TEXT", "BLOB", ""])

        try reject(scope, """
            SELECT 1 AS conflict FROM chat
            WHERE guid=?1 AND _rowid_<>CAST(?2 AS INTEGER) LIMIT 1
            """, [identity.chatGUID, String(identity.chatRowid)], .duplicateGUID)

        if action.isMute {
            try validateMute(scope, identity: identity)
        } else {
            try validateRead(scope, identity: identity)
        }
        try checkMessagesAXDeadline(deadline)
    }

    private static func reject(_ scope: SQLiteReadTransaction, _ sql: String,
                               _ bindings: [String], _ failure: Failure,
                               trailingBlob: Data? = nil) throws {
        try scope.forEachRow(sql, bindings, trailingBlob: trailingBlob) { _ in
            throw failure
        }
    }

    private static func requireTypes(_ scope: SQLiteReadTransaction, _ table: String,
                                     columns: Set<String>, allowed: Set<String>) throws {
        var found = Set<String>()
        try scope.forEachTableColumn(table) { row in
            guard case .text(let name)? = row.values["column_name"],
                  case .text(let type)? = row.values["declared_type"] else {
                throw Failure.unsupportedSchema
            }
            let key = name.lowercased()
            if columns.contains(key) {
                guard allowed.contains(type.uppercased()) else {
                    throw Failure.unsupportedSchema
                }
                found.insert(key)
            }
        }
        guard found == columns else { throw Failure.unsupportedSchema }
    }

    private static func joinTable(_ scope: SQLiteReadTransaction, _ table: String,
                                  keys: Set<String>, additional: Set<String> = []) throws {
        _ = try MessagesAttachmentSnapshot.storedColumns(
            in: scope, table: table, required: keys.union(additional),
            usesRowid: false, unsupported: Failure.unsupportedSchema)
        try requireTypes(scope, table, columns: keys, allowed: ["INTEGER", "INT", "BLOB", ""])
    }

    // Native queries use ROWID. Require it to denote the physical rowid,
    // including when the schema explicitly declares an INTEGER PRIMARY KEY.
    private static func rowidTable(_ scope: SQLiteReadTransaction, _ table: String,
                                   required: Set<String>) throws {
        let columns = try MessagesAttachmentSnapshot.storedColumns(
            in: scope, table: table, required: required, optional: ["rowid"],
            unsupported: Failure.unsupportedSchema)
        guard columns.contains("rowid") else { return }

        try scope.forEachTableColumn(table) { row in
            guard case .text(let name)? = row.values["column_name"] else {
                throw Failure.unsupportedSchema
            }
            if name.lowercased() == "rowid" {
                guard case .text(let type)? = row.values["declared_type"],
                      type.uppercased() == "INTEGER",
                      row.values["primary_key_order"] == .integer(1) else {
                    throw Failure.unsupportedSchema
                }
            }
        }

        for index in try scope.schemaRows(.indexes, table: table) {
            guard case .text(let origin)? = index.values["origin"],
                  origin != "pk" else {
                throw Failure.unsupportedSchema
            }
        }
    }

    // Keep native numeric comparison and both casts. A malformed BLOB,
    // fractional REAL or exponential TEXT spelling can otherwise hide an edge.
    private static func reference(_ column: String, parameter: Int = 1) -> String {
        let key = "CAST(?\(parameter) AS INTEGER)"
        return """
            (\(column)=\(key) OR
             (typeof(\(column))<>'integer' AND
              (CAST(\(column) AS INTEGER)=\(key) OR CAST(\(column) AS NUMERIC)=\(key))))
            """
    }

    private static func malformedReference(_ column: String, to set: String) -> String {
        """
        (typeof(\(column))<>'integer' AND
         (\(column) IN (\(set)) OR CAST(\(column) AS INTEGER) IN (\(set))
          OR CAST(\(column) AS NUMERIC) IN (\(set))))
        """
    }

    private static let selectedMessages = """
        WITH selected(id) AS MATERIALIZED (
            SELECT CAST(message_id AS INTEGER)
            FROM chat_message_join
            WHERE chat_id=CAST(?1 AS INTEGER)
              AND typeof(chat_id)='integer' AND typeof(message_id)='integer'
        )
        """

    private static func validateRead(_ scope: SQLiteReadTransaction,
                                     identity: MessagesUndoSendIdentity.Snapshot) throws {
        try rowidTable(scope, "message", required: ["guid"])
        try requireTypes(scope, "message", columns: ["guid"], allowed: ["TEXT", "BLOB", ""])
        try joinTable(scope, "chat_message_join", keys: ["chat_id", "message_id"])

        let chat = [String(identity.chatRowid)]

        // Validate every direct edge in the selected conversation, including
        // malformed and dangling edges that an ordinary inner join would drop.
        try reject(scope, """
            SELECT 1 AS conflict FROM chat_message_join j
            WHERE \(reference("j.chat_id"))
              AND (typeof(j.chat_id)<>'integer'
                   OR typeof(j.message_id)<>'integer' OR j.message_id<=0
                   OR NOT EXISTS (
                       SELECT 1 FROM message m WHERE m._rowid_=j.message_id
                   ))
            LIMIT 1
            """, chat, .invalidMembership)

        try reject(scope, """
            \(selectedMessages)
            SELECT 1 AS conflict FROM selected GROUP BY id
            HAVING count(*)<>1 LIMIT 1
            """, chat, .invalidMembership)

        try reject(scope, """
            \(selectedMessages)
            SELECT 1 AS conflict WHERE NOT EXISTS (
                SELECT 1 FROM selected WHERE id=CAST(?2 AS INTEGER)
            )
            """, chat + [String(identity.messageRowid)], .invalidMembership)

        // Canonical edges can use the message_id index. Inspect malformed
        // edges separately, once for the entire conversation.
        try reject(scope, """
            \(selectedMessages)
            SELECT 1 AS conflict FROM chat_message_join j
            WHERE typeof(j.message_id)='integer'
              AND j.message_id IN (SELECT id FROM selected)
              AND (typeof(j.chat_id)<>'integer' OR j.chat_id<>CAST(?1 AS INTEGER))
            LIMIT 1
            """, chat, .invalidMembership)

        try reject(scope, """
            \(selectedMessages)
            SELECT 1 AS conflict FROM chat_message_join j
            WHERE \(malformedReference("j.message_id", to: "SELECT id FROM selected"))
            LIMIT 1
            """, chat, .invalidMembership)

        try validateParts(scope, chat: chat)

        let target = """
            \(selectedMessages),
            target(id, guid) AS MATERIALIZED (
                SELECT m._rowid_, m.guid FROM selected s
                JOIN message m ON m._rowid_=s.id
            )
            """

        try reject(scope, """
            \(target)
            SELECT 1 AS conflict FROM target
            WHERE typeof(guid)<>'text' OR length(guid)=0
               OR length(CAST(guid AS BLOB))>1024
            LIMIT 1
            """, chat, .duplicateGUID)

        // Preserve the native GUID collation for the indexed owner lookup.
        try reject(scope, """
            \(target)
            SELECT 1 AS conflict FROM target t CROSS JOIN message m
            WHERE m.guid=t.guid AND m._rowid_<>t.id LIMIT 1
            """, chat, .duplicateGUID)

        // A second owner may have physically stored the GUID as a BLOB,
        // INTEGER or REAL, despite the usual TEXT affinity.
        try reject(scope, """
            \(target)
            SELECT 1 AS conflict FROM message m
            WHERE typeof(m.guid) IN ('blob','integer','real')
              AND CAST(m.guid AS BLOB) IN (
                  SELECT CAST(guid AS BLOB) FROM target
              )
            LIMIT 1
            """, chat, .duplicateGUID)

        // In a UTF-16 database, legacy BLOBs may also contain UTF-8 bytes.
        // Inspect those exceptional keys in bounded batches.
        if try encoding(scope) != .utf8 {
            var keys: [String] = []
            try scope.forEachRow("""
                SELECT guid FROM message
                WHERE typeof(guid)='blob' AND length(guid) BETWEEN 1 AND 1024
                """) { row in
                guard case .blob(let bytes)? = row.values["guid"] else {
                    throw Failure.duplicateGUID
                }
                let text = String(decoding: bytes, as: UTF8.self)
                if text.utf8.elementsEqual(bytes) { keys.append(text) }
            }

            for start in stride(from: 0, to: keys.count, by: 128) {
                let batch = Array(keys[start..<min(start + 128, keys.count)])
                let parameters = batch.indices.map { "?\($0 + 2)" }.joined(separator: ",")
                try reject(scope, """
                    \(selectedMessages)
                    SELECT 1 AS conflict FROM message m
                    WHERE m.guid IN (\(parameters))
                      AND m._rowid_ IN (SELECT id FROM selected) LIMIT 1
                    """, chat + batch, .duplicateGUID)
            }
        }
    }

    private static func validateParts(_ scope: SQLiteReadTransaction,
                                      chat: [String]) throws {
        var tables = 0
        try scope.forEachRow("""
            SELECT name FROM main.sqlite_schema
            WHERE type IN ('table','view')
              AND name COLLATE NOCASE IN ('chat_part','chat_part_message_join')
            """) { _ in
            tables += 1
        }
        guard tables != 0 else { return }
        guard tables == 2 else { throw Failure.unsupportedSchema }

        try rowidTable(scope, "chat_part", required: ["chat_id"])
        try requireTypes(scope, "chat_part", columns: ["chat_id"],
                         allowed: ["INTEGER", "INT", "BLOB", ""])
        try joinTable(scope, "chat_part_message_join", keys: ["chat_part_id", "message_id"])

        try reject(scope, """
            SELECT 1 AS conflict FROM chat_part p
            WHERE \(reference("p.chat_id"))
              AND (typeof(p.chat_id)<>'integer' OR p._rowid_<=0)
            LIMIT 1
            """, chat, .invalidMembership)

        let parts = """
            \(selectedMessages),
            parts(id) AS MATERIALIZED (
                SELECT _rowid_ FROM chat_part
                WHERE chat_id=CAST(?1 AS INTEGER) AND typeof(chat_id)='integer'
            )
            """

        // Every edge from a selected part must name a canonical message
        // already in the validated direct membership.
        try reject(scope, """
            \(parts)
            SELECT 1 AS conflict FROM chat_part_message_join j
            WHERE j.chat_part_id IN (SELECT id FROM parts)
              AND (typeof(j.chat_part_id)<>'integer'
                   OR typeof(j.message_id)<>'integer'
                   OR j.message_id NOT IN (SELECT id FROM selected))
            LIMIT 1
            """, chat, .invalidMembership)

        try reject(scope, """
            \(parts)
            SELECT 1 AS conflict FROM chat_part_message_join j
            WHERE \(malformedReference("j.chat_part_id", to: "SELECT id FROM parts"))
            LIMIT 1
            """, chat, .invalidMembership)

        // Check the reverse direction, including missing or foreign parts.
        try reject(scope, """
            \(parts)
            SELECT 1 AS conflict FROM chat_part_message_join j
            WHERE typeof(j.message_id)='integer'
              AND j.message_id IN (SELECT id FROM selected)
              AND (typeof(j.chat_part_id)<>'integer'
                   OR j.chat_part_id NOT IN (SELECT id FROM parts))
            LIMIT 1
            """, chat, .invalidMembership)

        try reject(scope, """
            \(parts)
            SELECT 1 AS conflict FROM chat_part_message_join j
            WHERE \(malformedReference("j.message_id", to: "SELECT id FROM selected"))
            LIMIT 1
            """, chat, .invalidMembership)

        try reject(scope, """
            \(parts)
            SELECT 1 AS conflict FROM chat_part_message_join j
            WHERE j.chat_part_id IN (SELECT id FROM parts)
            GROUP BY j.chat_part_id,j.message_id HAVING count(*)<>1 LIMIT 1
            """, chat, .invalidMembership)

        // Once the part representation exists, require membership evidence
        // through both native count paths for every selected message.
        try reject(scope, """
            \(parts)
            SELECT 1 AS conflict FROM selected
            WHERE id NOT IN (
                SELECT message_id FROM chat_part_message_join
                WHERE chat_part_id IN (SELECT id FROM parts)
            )
            LIMIT 1
            """, chat, .invalidMembership)
    }

    private static func encoding(_ scope: SQLiteReadTransaction) throws
        -> MessagesNativeTargetLookup.StoredTextEncoding {
        let row = try MessagesNativeTargetLookup.one(scope, """
            SELECT \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS encoding
            """, [])
        return try .init(probe: row.values["encoding"])
    }

    private static func safeAlias(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 4096 &&
            !text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    private static func aliasMatch(_ column: String, keys: String) -> String {
        """
        (\(column) IN (\(keys))
         OR CAST(\(column) AS TEXT) COLLATE NOCASE IN (\(keys))
         OR CAST(\(column) AS TEXT) COLLATE RTRIM IN (\(keys))
         OR CAST(\(column) AS BLOB) IN (
             SELECT CAST(value AS BLOB) FROM (\(keys))
         ))
        """
    }

    private static func validateMute(_ scope: SQLiteReadTransaction,
                                     identity: MessagesUndoSendIdentity.Snapshot) throws {
        _ = try MessagesAttachmentSnapshot.storedColumns(
            in: scope, table: "chat",
            required: ["chat_identifier", "group_id", "original_group_id"],
            unsupported: Failure.unsupportedSchema)
        try joinTable(scope, "chat_lookup", keys: ["chat"], additional: ["identifier"])

        let chat = [String(identity.chatRowid)]
        let textEncoding = try encoding(scope)

        try reject(scope, """
            SELECT 1 AS conflict FROM chat_lookup
            WHERE \(reference("chat")) AND typeof(chat)<>'integer' LIMIT 1
            """, chat, .sharedAlias)

        var rowCount = 0
        var aliases: [String] = []
        var seen = Set<Data>()
        try scope.forEachRow("""
            WITH own(value, required) AS (
                SELECT chat_identifier,1 FROM chat WHERE _rowid_=CAST(?1 AS INTEGER)
                UNION ALL
                SELECT group_id,0 FROM chat WHERE _rowid_=CAST(?1 AS INTEGER)
                UNION ALL
                SELECT original_group_id,0 FROM chat WHERE _rowid_=CAST(?1 AS INTEGER)
                UNION ALL
                SELECT identifier,1 FROM chat_lookup WHERE chat=CAST(?1 AS INTEGER)
            )
            SELECT typeof(value) AS kind, CAST(value AS BLOB) AS bytes, required
            FROM own LIMIT 65
            """, chat) { row in
            // Count NULL and empty identifiers too. LIMIT must never hide
            // another owner because optional fields used up result slots.
            rowCount += 1
            guard rowCount <= 64 else { throw Failure.sharedAlias }

            let required = row.values["required"] == .integer(1)
            if row.values["kind"] == .text("null"), !required { return }
            guard row.values["kind"] == .text("text"),
                  let value = try textEncoding.exactText(row.values["bytes"]) else {
                throw Failure.sharedAlias
            }
            if value.isEmpty, !required { return }
            guard safeAlias(value) else { throw Failure.sharedAlias }
            aliases.append(value)
            seen.insert(Data(value.utf8))
        }

        guard !aliases.isEmpty else { throw Failure.sharedAlias }
        if identity.chatStyle == 45 {
            guard identity.participantHandles.count == 1,
                  let address = identity.participantHandles.first,
                  safeAlias(address) else {
                throw Failure.ambiguousRoster
            }
            if seen.insert(Data(address.utf8)).inserted { aliases.append(address) }
        }

        let values = aliases.indices.map { "(?\($0 + 2))" }.joined(separator: ",")
        let keys = "SELECT value FROM aliases"
        let fields = ["chat_identifier", "group_id", "original_group_id"]
        let comparisons = fields.map { aliasMatch($0, keys: keys) }.joined(separator: " OR ")

        try reject(scope, """
            WITH aliases(value) AS (VALUES \(values))
            SELECT 1 AS conflict FROM chat
            WHERE _rowid_<>CAST(?1 AS INTEGER) AND (\(comparisons))
            LIMIT 1
            """, chat + aliases, .sharedAlias)

        try reject(scope, """
            WITH aliases(value) AS (VALUES \(values))
            SELECT 1 AS conflict FROM chat_lookup
            WHERE (typeof(chat)<>'integer' OR chat<>CAST(?1 AS INTEGER))
              AND \(aliasMatch("identifier", keys: keys))
            LIMIT 1
            """, chat + aliases, .sharedAlias)

        if textEncoding != .utf8 {
            for alias in aliases {
                let rawMatches = fields.map {
                    "(typeof(\($0))='blob' AND \($0)=?2)"
                }.joined(separator: " OR ")
                try reject(scope, """
                    SELECT 1 AS conflict FROM chat
                    WHERE _rowid_<>CAST(?1 AS INTEGER) AND (\(rawMatches)) LIMIT 1
                    """, chat, .sharedAlias, trailingBlob: Data(alias.utf8))
                try reject(scope, """
                    SELECT 1 AS conflict FROM chat_lookup
                    WHERE (typeof(chat)<>'integer' OR chat<>CAST(?1 AS INTEGER))
                      AND typeof(identifier)='blob' AND identifier=?2 LIMIT 1
                    """, chat, .sharedAlias, trailingBlob: Data(alias.utf8))
            }
        }

        try validateRoster(scope, identity: identity, encoding: textEncoding)
    }

    private static func validateRoster(_ scope: SQLiteReadTransaction,
                                       identity: MessagesUndoSendIdentity.Snapshot,
                                       encoding: MessagesNativeTargetLookup.StoredTextEncoding) throws {
        try rowidTable(scope, "handle", required: ["id"])
        try joinTable(scope, "chat_handle_join", keys: ["chat_id", "handle_id"])

        let chat = [String(identity.chatRowid)]
        let expected = identity.participantHandles.map { Data($0.utf8) }
        guard (1...32).contains(expected.count),
              identity.chatStyle == 45 ? expected.count == 1 : expected.count > 1 else {
            throw Failure.ambiguousRoster
        }

        var actual = Set<Data>()
        try scope.forEachRow("""
            SELECT j.chat_id,j.handle_id,h._rowid_ AS actual,
                   CASE WHEN typeof(h.id)='text' THEN CAST(h.id AS BLOB) END AS address
            FROM chat_handle_join j
            LEFT JOIN handle h ON h._rowid_=j.handle_id
            WHERE \(reference("j.chat_id")) LIMIT 33
            """, chat) { row in
            guard row.values["chat_id"] == .integer(identity.chatRowid),
                  case .integer(let handle)? = row.values["handle_id"], handle > 0,
                  row.values["actual"] == .integer(handle),
                  let address = try encoding.exactText(row.values["address"]),
                  safeAlias(address), actual.count < 32,
                  actual.insert(Data(address.utf8)).inserted else {
                throw Failure.ambiguousRoster
            }
        }
        guard actual == Set(expected), actual.count == expected.count else {
            throw Failure.ambiguousRoster
        }

        if encoding != .utf8 {
            for address in expected {
                try reject(scope, """
                    SELECT 1 AS conflict FROM handle
                    WHERE typeof(id)='blob' AND id=?1 LIMIT 1
                    """, [], .ambiguousRoster, trailingBlob: address)
            }
        }

        let wanted = expected.indices.map { "(\($0),?\($0 + 2))" }.joined(separator: ",")

        // Compare addresses across handle rowids. Expand malformed membership
        // keys only once, since either numeric conversion may conceal an owner.
        // An extra malformed edge cannot establish a distinct roster.
        var rows = 0
        var candidates = Set<Int64>()
        var distinct = Set<Int64>()
        try scope.forEachRow("""
            WITH wanted(ordinal, address) AS (VALUES \(wanted)),
            matching(id, ordinal) AS MATERIALIZED (
                SELECT h._rowid_,w.ordinal FROM handle h CROSS JOIN wanted w
                WHERE h.id=w.address
                   OR CAST(h.id AS TEXT) COLLATE NOCASE=w.address
                   OR CAST(h.id AS TEXT) COLLATE RTRIM=w.address
                   OR CAST(h.id AS BLOB)=CAST(w.address AS BLOB)
            ),
            variants(kind) AS (VALUES (0),(1)),
            edges(chat_id,handle_id) AS MATERIALIZED (
                SELECT chat_id,handle_id FROM chat_handle_join
                WHERE typeof(chat_id)='integer' AND typeof(handle_id)='integer'
                UNION ALL
                SELECT
                    CASE c.kind WHEN 0 THEN CAST(j.chat_id AS INTEGER)
                         ELSE CAST(CAST(j.chat_id AS NUMERIC) AS INTEGER) END,
                    CASE h.kind WHEN 0 THEN CAST(j.handle_id AS INTEGER)
                         ELSE CAST(CAST(j.handle_id AS NUMERIC) AS INTEGER) END
                FROM chat_handle_join j CROSS JOIN variants c CROSS JOIN variants h
                WHERE typeof(j.chat_id)<>'integer' OR typeof(j.handle_id)<>'integer'
            ),
            candidates(chat_id) AS MATERIALIZED (
                SELECT e.chat_id FROM edges e
                JOIN matching m ON m.id=e.handle_id
                JOIN chat c ON c._rowid_=e.chat_id
                WHERE e.chat_id<>CAST(?1 AS INTEGER)
                GROUP BY e.chat_id
                HAVING count(DISTINCT m.ordinal)=(SELECT count(*) FROM wanted)
            )
            SELECT c.chat_id AS candidate,
                   CASE WHEN typeof(h.id)='text' AND length(CAST(h.id AS BLOB))<=8192
                        THEN CAST(h.id AS BLOB) END AS address
            FROM candidates c
            LEFT JOIN chat_handle_join j ON j.chat_id=c.chat_id
                 AND typeof(j.chat_id)='integer' AND typeof(j.handle_id)='integer' AND j.handle_id>0
            LEFT JOIN handle h ON h._rowid_=j.handle_id
                 AND h._rowid_ NOT IN (SELECT id FROM matching)
            LIMIT 8193
            """, chat + identity.participantHandles) { row in
            rows += 1
            guard rows <= 8192, case .integer(let candidate)? = row.values["candidate"] else {
                throw Failure.ambiguousRoster
            }
            candidates.insert(candidate)
            if let address = try encoding.exactText(row.values["address"]), safeAlias(address) {
                distinct.insert(candidate)
            }
        }
        guard candidates == distinct else { throw Failure.ambiguousRoster }
    }
}
