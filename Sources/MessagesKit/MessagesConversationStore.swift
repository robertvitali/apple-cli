import AppleKit
import Foundation

/// Shared persisted identity rules for creation's before/after readers. Every
/// helper uses the caller's bounded transaction; none opens a second snapshot.
enum MessagesConversationStore {
    enum Failure: Error { case invalidRequest, unsupportedSchema, invalidObservation, limitExceeded }
    struct Schema {
        let indexableGUIDTables: Set<WatermarkTable>
        let hasStoredHandleCountry: Bool
        let initialMessageContextColumns: [String]
        let encoding: MessagesNativeTargetLookup.StoredTextEncoding

        // Compare identities and enforce protocol limits in UTF-8 after strict storage decoding.
        func text(_ bytes: Data, limit: Int? = nil) -> String? {
            if let limit, bytes.count > limit * (encoding == .utf8 ? 1 : 2) { return nil }
            let decoded: String
            if encoding == .utf8 {
                // Identity data may start with U+FEFF. Preserve it even in UTF-8.
                decoded = String(decoding: bytes, as: UTF8.self)
                guard decoded.utf8.elementsEqual(bytes) else { return nil }
            } else {
                guard let value = try? encoding.exactText(.blob(bytes)) else { return nil }
                decoded = value
            }
            if let limit, decoded.utf8.count > limit { return nil }
            return decoded
        }
    }

    enum WatermarkTable: String { case chat, message }

    struct Header {
        let rowid: Int64
        let style: Int64
        let guidBytes: Data?
    }

    struct Conversation: Sendable {
        let rowid: Int64
        let guid: String
        let style: Int64
        let recipients: [MessagesConversationAddress]

        func hasSameIdentity(as other: Conversation) -> Bool {
            rowid == other.rowid && style == other.style && guid.utf8.elementsEqual(other.guid.utf8)
                && recipients == other.recipients
        }
    }

    /// Validate both baseline and known post-send field prerequisites before any
    /// handoff. Additional verifier-specific requirements must also be preflighted.
    @discardableResult
    static func validateSchema(in scope: SQLiteReadTransaction) throws -> Schema {
        var indexableGUIDTables = Set<WatermarkTable>()
        var hasStoredHandleCountry = false
        var initialMessageContextColumns: [String] = []
        let requirements: [(String, Set<String>)] = [
            ("chat", ["guid", "style", "service_name"]),
            ("message", ["guid", "text", "attributedbody", "is_from_me", "is_sent", "error", "service"]),
            ("handle", ["id"]),
            ("chat_handle_join", ["chat_id", "handle_id"]),
            ("chat_message_join", ["chat_id", "message_id"]),
            ("message_attachment_join", ["message_id", "attachment_id"]),
        ]
        for (table, required) in requirements {
            var objects = 0
            try scope.forEachRow("SELECT type,rootpage FROM sqlite_schema WHERE name=?1 COLLATE NOCASE", [table]) { row in
                guard objects == 0, case .text("table")? = row.values["type"],
                      case .integer(let root)? = row.values["rootpage"], root > 0 else {
                    throw Failure.unsupportedSchema
                }
                objects += 1
            }
            guard objects == 1 else { throw Failure.unsupportedSchema }
            var columns = Set<String>()
            try scope.forEachTableColumn(table) { row in
                guard case .text(let rawName)? = row.values["column_name"],
                      case .integer(let hidden)? = row.values["hidden_kind"] else {
                    throw Failure.unsupportedSchema
                }
                let name = rawName.lowercased()
                guard name != "_rowid_", !required.contains(name) || hidden == 0 else {
                    throw Failure.unsupportedSchema
                }
                if name == "guid", let owner = WatermarkTable(rawValue: table),
                   case .text(let type)? = row.values["declared_type"],
                   ["TEXT", "BLOB", ""].contains(type.uppercased()) {
                    indexableGUIDTables.insert(owner)
                }
                if table == "message", [
                    "subject", "thread_originator_guid", "thread_originator_part",
                    "associated_message_guid", "associated_message_type", "associated_message_emoji",
                ].contains(name) {
                    guard hidden == 0 else { throw Failure.unsupportedSchema }
                    initialMessageContextColumns.append(name)
                }
                if table == "handle", name == "country", hidden == 0 { hasStoredHandleCountry = true }
                columns.insert(name)
            }
            guard required.isSubset(of: columns) else { throw Failure.unsupportedSchema }
        }
        let probe = try scope.observationRows("SELECT \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS encoding", [])
        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: probe.first?.values["encoding"])
        return Schema(indexableGUIDTables: indexableGUIDTables, hasStoredHandleCountry: hasStoredHandleCountry,
                      initialMessageContextColumns: initialMessageContextColumns, encoding: encoding)
    }

    static func greatestRowid(in table: WatermarkTable, scope: SQLiteReadTransaction) throws -> Int64 {
        var maximum: Int64?
        // The table name comes exclusively from the fixed enum, never caller text.
        try scope.forEachRow("SELECT _rowid_ AS id FROM \(table.rawValue) ORDER BY _rowid_ DESC LIMIT 1") { row in
            guard maximum == nil, case .integer(let id)? = row.values["id"], id > 0 else {
                throw Failure.invalidObservation
            }
            maximum = id
        }
        return maximum ?? 0
    }

    static func headers(group: Bool, in scope: SQLiteReadTransaction) throws -> [Header] {
        var headers: [Header] = []
        try scope.forEachRow("""
            SELECT _rowid_ AS id,style,service_name,
                   CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS guid
            FROM chat WHERE CAST(service_name AS BLOB)=CAST('iMessage' AS BLOB)
            ORDER BY _rowid_
            """) { row in
            guard case .integer(let id)? = row.values["id"], id > 0,
                  case .integer(let style)? = row.values["style"], [43, 45].contains(style),
                  case .text("iMessage")? = row.values["service_name"] else {
                throw Failure.invalidObservation
            }
            guard style == (group ? 43 : 45) else { return }
            guard headers.count < 4096 else { throw Failure.limitExceeded }
            let guid: Data?
            if case .blob(let bytes)? = row.values["guid"] { guid = bytes } else { guid = nil }
            headers.append(Header(rowid: id, style: style, guidBytes: guid))
        }
        return headers
    }

    private struct StoredMember {
        let raw: String
        let hasUSCountry: Bool

        /// Negative evidence only for a complete one-member DM. A local number
        /// never identifies a recipient, even when its seven digits match.
        func excludes(_ recipient: MessagesConversationAddress) -> Bool {
            if raw.hasPrefix("urn:biz:") {
                let suffix = raw.dropFirst(8)
                guard suffix.utf8.count == 36, suffix.utf8.allSatisfy({ $0 < 128 }),
                      let id = UUID(uuidString: String(suffix)) else { return false }
                return id.uuidString.lowercased().utf8.elementsEqual(suffix.lowercased().utf8)
            }
            let local = Array(raw.utf8)
            guard hasUSCountry, local.count == 7, (50...57).contains(local[0]),
                  local.allSatisfy({ (48...57).contains($0) }) else { return false }
            if recipient.kind == .email { return true }
            let phone = Array(recipient.canonical.utf8)
            guard phone.count == 12, phone.starts(with: "+1".utf8),
                  (50...57).contains(phone[2]), (50...57).contains(phone[5]) else { return false }
            return !phone.suffix(7).elementsEqual(local)
        }
    }

    private static func storedMembers(chatRowid: Int64, schema: Schema, hasStoredHandleCountry: Bool,
                                      in scope: SQLiteReadTransaction) throws -> [StoredMember] {
        guard chatRowid > 0 else { throw Failure.invalidRequest }
        var members: [StoredMember] = []
        // Select only a boolean from an ordinary optional column. Byte equality
        // prevents SQLite affinity, collation or a generated column supplying it.
        let usCountry = hasStoredHandleCountry
            ? "CASE WHEN typeof(h.country)='text' AND CAST(h.country AS BLOB) IN (CAST('US' AS BLOB),CAST('us' AS BLOB)) THEN 1 ELSE 0 END"
            : "0"
        // A row-ID join treats numeric text such as '.3e1' as 3. An INTEGER cast alone
        // truncates it to 0. Inspect both sets of candidates before checking storage types.
        let membership = MessagesNativeTargetLookup.membershipPredicate(column: "j.chat_id", id: chatRowid)
        try scope.forEachRow("""
            SELECT j.chat_id,j.handle_id,h._rowid_ AS actual_handle,\(usCountry) AS us_country,
                   CASE WHEN typeof(h.id)='text' THEN CAST(h.id AS BLOB) END AS address
            FROM chat_handle_join j LEFT JOIN handle h ON h._rowid_=CAST(j.handle_id AS INTEGER)
            WHERE \(membership) LIMIT 33
            """, [String(chatRowid)]) { row in
            guard members.count < 32 else { throw Failure.limitExceeded }
            guard case .integer(let chat)? = row.values["chat_id"], chat == chatRowid,
                  case .integer(let joined)? = row.values["handle_id"], joined > 0,
                  case .integer(let actual)? = row.values["actual_handle"], actual == joined,
                  case .integer(let usCountry)? = row.values["us_country"],
                  case .blob(let bytes)? = row.values["address"],
                  let raw = schema.text(bytes, limit: 512) else { throw Failure.invalidObservation }
            members.append(.init(raw: raw, hasUSCountry: usCountry == 1))
        }
        return members
    }

    private static func addresses(_ stored: [StoredMember]) throws -> [MessagesConversationAddress] {
        var seen = Set<MessagesConversationAddress>()
        for member in stored {
            guard let address = try? MessagesConversationAddress.parse(member.raw),
                  seen.insert(address).inserted else { throw Failure.invalidObservation }
        }
        return seen.sorted { $0.canonical < $1.canonical }
    }

    static func members(chatRowid: Int64, schema: Schema, in scope: SQLiteReadTransaction) throws -> [MessagesConversationAddress] {
        try addresses(storedMembers(chatRowid: chatRowid, schema: schema, hasStoredHandleCountry: false, in: scope))
    }

    static func matches(header: Header, requested: [MessagesConversationAddress], schema: Schema,
                        in scope: SQLiteReadTransaction) throws -> Bool {
        let dm = header.style == 45 && requested.count == 1
        let stored = try storedMembers(chatRowid: header.rowid, schema: schema, hasStoredHandleCountry: dm && schema.hasStoredHandleCountry,
                                       in: scope)
        if dm, stored.count == 1, stored[0].excludes(requested[0]) { return false }
        return try addresses(stored) == requested
    }

    static func hasUniqueOwner(_ guid: String, in table: WatermarkTable, rowid: Int64,
                               schema: Schema, scope: SQLiteReadTransaction) throws -> Bool {
        // The stored TEXT bytes depend on the database encoding. Also check BLOB
        // owners that carry the external UTF-8 spelling of the same identifier.
        let exact = "(CAST(guid AS BLOB) = CAST(?1 AS BLOB) OR guid = ?2)"
        // Numeric keys can share a textual spelling. For those GUIDs and
        // non-text affinities, avoid narrowing by an affinity-dependent seek.
        let indexed = schema.indexableGUIDTables.contains(table) && Double(guid) == nil
        let predicate = indexed
            ? "guid COLLATE BINARY IN (?1, CAST(?1 AS BLOB), ?2) AND \(exact)"
            : exact
        let rows = try scope.observationRows("""
            SELECT _rowid_ AS id FROM \(table.rawValue)
            WHERE \(predicate)
            LIMIT 2
            """, [guid], trailingBlob: Data(guid.utf8))
        return rows.count == 1 && rows[0].values["id"] == .integer(rowid)
    }

    static func verifiedConversation(header: Header, members: [MessagesConversationAddress], schema: Schema,
                                     in scope: SQLiteReadTransaction) throws -> Conversation {
        guard !members.isEmpty, let bytes = header.guidBytes, !bytes.isEmpty,
              let guid = schema.text(bytes, limit: 512),
              !guid.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw Failure.invalidObservation
        }
        guard try hasUniqueOwner(guid, in: .chat, rowid: header.rowid, schema: schema, scope: scope) else {
            throw Failure.invalidObservation
        }
        return Conversation(rowid: header.rowid, guid: guid, style: header.style, recipients: members)
    }
}
