import Foundation
import AppleKit
import Darwin
import CryptoKit
import os

private protocol ChatRows {
    func rows(_ sql: String, _ binds: [String]) throws -> [SQLiteReader.Row]
    func rows(_ sql: String, _ binds: [String], trailingBlob: Data?) throws -> [SQLiteReader.Row]
    func schemaRows(_ kind: SQLiteReadTransaction.SchemaRead, table: String) throws -> [SQLiteReader.Row]
}

private extension ChatRows {
    func rows(_ sql: String) throws -> [SQLiteReader.Row] { try rows(sql, []) }
}

extension SQLiteReader: ChatRows {
    fileprivate func schemaRows(_ kind: SQLiteReadTransaction.SchemaRead, table: String) throws -> [Row] {
        try rows("PRAGMA main.\(kind.rawValue)(\(table))")
    }
}

extension SQLiteReadTransaction: ChatRows {
    fileprivate func rows(_ sql: String, _ binds: [String]) throws -> [SQLiteReader.Row] {
        try observationRows(sql, binds)
    }
    fileprivate func rows(_ sql: String, _ binds: [String], trailingBlob: Data?) throws -> [SQLiteReader.Row] {
        try observationRows(sql, binds, trailingBlob: trailingBlob)
    }
}

struct ReplyDatabaseLocation: Sendable {
    let path: String
    let home: String
}

/// Read layer over `~/Library/Messages/chat.db` (WAL-aware, via the shared
/// `SQLiteReader` with `copyToTemp` for hot/locked data reads). Ports the SQL +
/// row-shaping of the Messages oracle's `get_recent_messages`, `fuzzy_search_messages`,
/// `get_chats`, `_check_imessage_availability`, `find_handles_by_phone`,
/// `get_contact_name` (chat-fallback half), and `check_messages_db_access`.
public struct ChatDB {
    public static func defaultPath() -> String {
        path(inHome: FileManager.default.homeDirectoryForCurrentUser.path)
    }

    static func path(inHome home: String) -> String {
        home + "/Library/Messages/chat.db"
    }

    // Only the transaction-backed initializer enables this cache. Each fresh observation
    // must see new malformed join keys, including keys inserted between UI actions.
    private let snapshotBlobIDs: OSAllocatedUnfairLock<[String: Set<Int64>]>?
    private let reader: any ChatRows
    // A reply root and its child can share schema and chat metadata only
    // inside the same pinned read. Never cache message or roster evidence.
    private var replyReadContext: (chat: ResolvedExactChat, schema: ExactReadSchema)?
    let replyLocation: ReplyDatabaseLocation
    // Internal synthetic-test seam; no command or environment control.
    var beforeNativeEditSummaryRead: (() throws -> Void)?
    var beforeAttachmentPathProbe: (() -> Void)?
    private let book: AddressBook
    private let homeDirectoryForTilde: String
    // Caches for per-invocation sender resolution.
    private var chatDisplayNameCache: [String: String?] = [:]
    /// Memoized `chatIdentityAvailable()`. The probe is two `PRAGMA table_info` round-trips and
    /// its answer cannot change under a read-only reader, but `shape` ran it on every call —
    /// so a `recent` and its `search` sibling each paid it again after the filter had already
    /// resolved the same fact. One probe per instance now backs both.
    private var chatIdentityAvailableCache: Bool?

    /// Open a reader for a data command. `copyToTemp` snapshots chat.db (+wal/shm)
    /// so a concurrently-writing Messages.app can't corrupt the read.
    ///
    /// PERF NOTE: `copyToTemp: true` copies the whole store (~hundreds of MB) on every
    /// invocation — the CLI pays per call what the long-running oracle paid once. It is a
    /// deliberate WAL-safety tradeoff and is correct; the diagnostic-only commands
    /// (`chats`, `check-availability`) touch tiny tables yet still copy. A future
    /// shared-core optimization (an `immutable=1` URI open, or `copyToTemp:false` for
    /// the light commands) would remove the copy — but that is a cross-domain
    /// `SQLiteReader` decision, tracked separately, not made here.
    public init(path: String = ChatDB.defaultPath(), book: AddressBook, copyToTemp: Bool = true,
                homeDirectoryForTilde: String = FileManager.default.homeDirectoryForCurrentUser.path) throws {
        replyLocation = ReplyDatabaseLocation(path: path, home: homeDirectoryForTilde)
        snapshotBlobIDs = nil
        self.reader = try SQLiteReader(path: path, copyToTemp: copyToTemp)
        self.book = book
        self.homeDirectoryForTilde = homeDirectoryForTilde
    }

    init(replyRead: SQLiteReadTransaction, location: ReplyDatabaseLocation, book: AddressBook) {
        snapshotBlobIDs = .init(initialState: [:])
        reader = replyRead
        replyLocation = location
        homeDirectoryForTilde = location.home
        self.book = book
    }

    // MARK: - Phone/handle resolution (oracle `_get_phone_formats` / `find_handles_by_phone`)

    /// US-number format variants tried against `handle.id`.
    public static func phoneFormats(_ normalized: String) -> [String] {
        var formats = [normalized]
        if normalized.hasPrefix("1") && normalized.count > 10 {
            formats.append(String(normalized.dropFirst()))
            formats.append("+" + normalized)
        } else if normalized.count == 10 {
            formats.append("1" + normalized)
            formats.append("+1" + normalized)
        }
        return formats
    }

    /// All handle ROWIDs for a phone number (multi-protocol: iMessage/SMS/RCS).
    public func handleRowIds(forPhone phone: String) -> [Int64] {
        let normalized = Fuzzy.normalizePhone(phone)
        if normalized.isEmpty { return [] }
        let formats = ChatDB.phoneFormats(normalized)
        let placeholders = formats.enumerated().map { "?\($0.offset + 1)" }.joined(separator: ", ")
        let sql = "SELECT ROWID FROM handle WHERE id IN (\(placeholders))"
        let rows = (try? reader.rows(sql, formats)) ?? []
        return rows.compactMap { $0.int("ROWID") }
    }

    public func handleRowIds(forEmail email: String) -> [Int64] {
        let rows = (try? reader.rows("SELECT ROWID FROM handle WHERE id = ?1", [email])) ?? []
        return rows.compactMap { $0.int("ROWID") }
    }

    // MARK: - Group-chat name mapping (oracle `get_chat_mapping`)

    /// room_name → display_name, for annotating group messages.
    public func chatMapping() -> [String: String] {
        var map: [String: String] = [:]
        let rows = (try? reader.rows("SELECT room_name, display_name FROM chat")) ?? []
        for row in rows {
            guard let room = row.text("room_name"), let display = row.text("display_name") else { continue }
            map[room] = display
        }
        return map
    }

    // MARK: - Sender resolution (oracle `get_contact_name`)

    /// Chat-table display-name fallback (second stage of `get_contact_name`).
    private mutating func chatDisplayName(forAddress address: String) -> String? {
        if let cached = chatDisplayNameCache[address] { return cached }
        let sql = """
            SELECT c.display_name AS display_name
            FROM handle h
            JOIN chat_handle_join chj ON h.ROWID = chj.handle_id
            JOIN chat c ON chj.chat_id = c.ROWID
            WHERE h.id = ?1 LIMIT 1
            """
        let rows = (try? reader.rows(sql, [address])) ?? []
        let name = rows.first?.text("display_name")
        let resolved: String? = (name?.isEmpty == false) ? name : nil
        chatDisplayNameCache[address] = resolved
        return resolved
    }

    /// Full sender resolution: AddressBook → chat display name → raw address.
    private mutating func senderName(isFromMe: Bool, address: String?) -> String {
        if isFromMe { return "You" }
        guard let address, !address.isEmpty else { return "Unknown" }
        if let abName = book.nameForHandle(address) { return abName }
        if let chatName = chatDisplayName(forAddress: address) { return chatName }
        return address
    }

    // MARK: - Recent (oracle `get_recent_messages`)

    /// One received/sent attachment, joined from `message_attachment_join` + `attachment`.
    ///
    /// `has_attachments` alone only tells a caller that something is there; it gives no way
    /// to identify or open it. Everything here is what an agent needs to actually reach the
    /// file: the stored `filename` is often `~`-prefixed and not directly openable, so
    /// `path` carries an absolute, standardized form when one can be derived. `exists` is a
    /// conservative local filesystem probe: `nil` means the path was not probed, while true/false
    /// says only whether a symlink-aware local-root check can see an item at that path right now.
    public struct Attachment: Encodable {
        public let rowid: Int64
        public let guid: String?
        public let filename: String?       // as stored, typically ~-relative
        public let path: String?           // tilde-expanded absolute path
        public let exists: Bool?           // nil when the path was not safe to probe
        public let mime_type: String?
        public let uti: String?
        public let transfer_name: String?  // original name as sent
        public let total_bytes: Int64?
        public let is_sticker: Bool?
        public let hide_attachment: Bool?
        public let native_flags: NativeAttachmentFlags?
        public let native_transfer: NativeAttachmentTransfer?

        init(rowid: Int64, guid: String?, filename: String?, path: String?, exists: Bool?,
             mime_type: String?, uti: String?, transfer_name: String?, total_bytes: Int64?,
             is_sticker: Bool?, hide_attachment: Bool?, native_flags: NativeAttachmentFlags? = nil,
             native_transfer: NativeAttachmentTransfer? = nil) {
            self.rowid = rowid
            self.guid = guid
            self.filename = filename
            self.path = path
            self.exists = exists
            self.mime_type = mime_type
            self.uti = uti
            self.transfer_name = transfer_name
            self.total_bytes = total_bytes
            self.is_sticker = is_sticker
            self.hide_attachment = hide_attachment
            self.native_flags = native_flags
            self.native_transfer = native_transfer
        }

        enum CodingKeys: String, CodingKey {
            case rowid, guid, filename, path, exists, mime_type, uti, transfer_name, total_bytes
            case is_sticker, hide_attachment, native_flags, native_transfer
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(rowid, forKey: .rowid)
            if let guid { try container.encode(guid, forKey: .guid) } else { try container.encodeNil(forKey: .guid) }
            if let filename { try container.encode(filename, forKey: .filename) } else { try container.encodeNil(forKey: .filename) }
            if let path { try container.encode(path, forKey: .path) } else { try container.encodeNil(forKey: .path) }
            if let exists {
                try container.encode(exists, forKey: .exists)
            } else {
                try container.encodeNil(forKey: .exists)
            }
            if let mime_type { try container.encode(mime_type, forKey: .mime_type) } else { try container.encodeNil(forKey: .mime_type) }
            if let uti { try container.encode(uti, forKey: .uti) } else { try container.encodeNil(forKey: .uti) }
            if let transfer_name {
                try container.encode(transfer_name, forKey: .transfer_name)
            } else {
                try container.encodeNil(forKey: .transfer_name)
            }
            if let total_bytes {
                try container.encode(total_bytes, forKey: .total_bytes)
            } else {
                try container.encodeNil(forKey: .total_bytes)
            }
            if let is_sticker {
                try container.encode(is_sticker, forKey: .is_sticker)
            } else {
                try container.encodeNil(forKey: .is_sticker)
            }
            if let hide_attachment {
                try container.encode(hide_attachment, forKey: .hide_attachment)
            } else {
                try container.encodeNil(forKey: .hide_attachment)
            }
            try encodeOrNull(&container, native_flags, .native_flags)
            try encodeOrNull(&container, native_transfer, .native_transfer)
        }
    }

    public struct Message: Encodable {
        public let rowid: Int64
        public let date: Date          // ISO-8601 in JSON
        public let date_local: String  // oracle-format local string, for parity
        public let timestamp: Int64     // raw Apple ns
        public let is_from_me: Bool
        public let sender: String
        public let handle: String?      // phone/email address
        public let service: String?
        public let body: String
        public let group_name: String?
        public let chat_identifier: String?  // ALWAYS present (null when no chat row)
        public let chat_guid: String?        // ALWAYS present (null when no chat row)
        public let is_group: Bool            // chat.style == 43
        public let has_attachments: Bool
        public let attachments: [Attachment]

        enum CodingKeys: String, CodingKey {
            case rowid, date, date_local, timestamp, is_from_me, sender, handle, service, body
            case group_name, chat_identifier, chat_guid, is_group, has_attachments, attachments
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(rowid, forKey: .rowid)
            try c.encode(date, forKey: .date)
            try c.encode(date_local, forKey: .date_local)
            try c.encode(timestamp, forKey: .timestamp)
            try c.encode(is_from_me, forKey: .is_from_me)
            try c.encode(sender, forKey: .sender)
            // `handle`, `service` and `group_name` keep the OMIT-WHEN-NIL shape the synthesized
            // encoder gave them before this struct grew a hand-written one. `group_name` in
            // particular is the oracle's two-state absent-or-name field (see `shape`), and turning
            // its absence into an explicit null would hand consumers a third state to misread.
            try c.encodeIfPresent(handle, forKey: .handle)
            try c.encodeIfPresent(service, forKey: .service)
            try c.encode(body, forKey: .body)
            try c.encodeIfPresent(group_name, forKey: .group_name)
            // The chat-identity keys are contract-documented as `string|null` and are ALWAYS
            // present, so that "this message is in no chat" is distinguishable from an older
            // binary that never emitted the key at all.
            try encodeOrNull(&c, chat_identifier, .chat_identifier)
            try encodeOrNull(&c, chat_guid, .chat_guid)
            try c.encode(is_group, forKey: .is_group)
            try c.encode(has_attachments, forKey: .has_attachments)
            try c.encode(attachments, forKey: .attachments)
        }
    }

    private static let messageSelect = """
        SELECT m.ROWID AS rowid, m.date AS date, m.text AS text, m.attributedBody AS attributedBody,
               m.is_from_me AS is_from_me, m.handle_id AS handle_rowid, m.cache_roomnames AS cache_roomnames,
               m.service AS service, m.cache_has_attachments AS cache_has_attachments, h.id AS address
        FROM message m
        LEFT JOIN handle h ON m.handle_id = h.ROWID
        """

    // MARK: - Chat identity (`chat_message_join` → `chat`)

    /// `chat.style` for a group chat. Apple's other value (45) is a 1:1 conversation.
    ///
    /// POLICY: any style other than 43 — including an absent or unrecognized one — is reported
    /// and filtered as non-group. So `is_group: false` covers four states: a real 1:1 chat, a
    /// message joined to no chat row, a store that cannot classify chats at all, and a chat row
    /// whose style is NULL or a value Apple does not ship today. The filter uses the same rule,
    /// so it KEEPS rows in all four. Two of the four are separately visible to a caller —
    /// `chat_identifier: null` for the no-chat case, and `direct_only_applied: false` for the
    /// cannot-classify case WHEN `--direct-only` was requested (without the flag that key is
    /// `false` on every store, so a plain read cannot tell the no-chat and cannot-classify
    /// cases apart).
    public static let groupChatStyle: Int64 = 43
    private static let directChatStyle: Int64 = 45

    /// Which chat a message belongs to. `identifier`/`guid` are nil when the chat row
    /// carries none; the whole record is absent when the message maps to no chat at all.
    struct ChatIdentity {
        let identifier: String?
        let guid: String?
        let isGroup: Bool
    }

    /// SQL predicate excluding messages whose chat is a group.
    ///
    /// It picks the FIRST chat by chat ROWID — the same row `chat_identifier`, `chat_guid` and
    /// `is_group` are taken from — so the flag can never disagree with the fields it filters on.
    /// That promise is why both are gated on the SAME `chatIdentityAvailable()` check rather
    /// than on whatever each one minimally needs: a schema that could answer the filter but not
    /// the fields would drop rows while reporting every survivor as `is_group: false`.
    /// Applied in SQL rather than after shaping so `--limit N` still returns up to N direct
    /// messages instead of N-minus-the-groups. `COALESCE(..., 0)` keeps a message with no chat
    /// row: it has no style, and a message in no chat is not in a group chat.
    private static let directOnlyPredicate = """
        COALESCE((SELECT c.style FROM chat_message_join cmj JOIN chat c ON c.ROWID = cmj.chat_id \
        WHERE cmj.message_id = m.ROWID ORDER BY c.ROWID LIMIT 1), 0) != \(groupChatStyle)
        """

    /// Split ids into batches small enough for any SQLite build's host-parameter ceiling —
    /// the same defensive bound `attachmentsByMessage` applies, shared by the three id-keyed
    /// lookups below.
    private static func idChunks(_ ids: [Int64]) -> [[Int64]] {
        stride(from: 0, to: ids.count, by: 500).map { Array(ids[$0 ..< min($0 + 500, ids.count)]) }
    }

    private func chatMessageJoinAvailable() -> Bool {
        tableColumns("chat_message_join").isSuperset(of: ["message_id", "chat_id"])
    }

    /// Whether this store can answer "which chat is this message in?". A chat.db old or
    /// pruned enough to lack the join (or the `chat` columns) yields nulls and `is_group:false`
    /// rather than failing the whole read — the same posture the attachment join takes.
    private mutating func chatIdentityAvailable() -> Bool {
        if let cached = chatIdentityAvailableCache { return cached }
        let available = chatMessageJoinAvailable()
            && tableColumns("chat").isSuperset(of: ["chat_identifier", "guid", "style"])
        chatIdentityAvailableCache = available
        return available
    }

    /// Whether this store can honor `directOnly` and populate the chat-identity fields.
    public mutating func canIdentifyChats() -> Bool { chatIdentityAvailable() }

    /// The resolved `--direct-only` posture for ONE invocation: what the caller asked for, and
    /// whether this store can actually deliver it.
    ///
    /// Bound ONCE at the top of `run()` and threaded from there — the same discipline
    /// `MessagesWriteGuard.Gate` applies to the write posture, and for the same reason. The
    /// capability used to be re-probed independently by the filter and by the warning, so the
    /// two could disagree; now the filter, the stderr warning, and the `direct_only_applied`
    /// field are all reading one value decided at one moment.
    public struct DirectOnlyFilter: Sendable, Equatable {
        /// What `--direct-only` was set to.
        public let requested: Bool
        /// Whether the filter was actually applied. False when requested against a store that
        /// cannot say which chat a message belongs to — the fail-open case a machine consumer
        /// has to be able to SEE, because stdout JSON is the only channel it is told to trust.
        public let applied: Bool

        public static let off = DirectOnlyFilter(requested: false, applied: false)

        public init(requested: Bool, available: Bool) {
            self.requested = requested
            self.applied = requested && available
        }

        private init(requested: Bool, applied: Bool) {
            self.requested = requested
            self.applied = applied
        }
    }

    /// Probe the store ONCE and resolve the posture. Call at the top of `run()`.
    public mutating func resolveDirectOnly(requested: Bool) -> DirectOnlyFilter {
        // Short-circuit: an unrequested filter must not pay for two PRAGMA round-trips.
        guard requested else { return .off }
        return DirectOnlyFilter(requested: true, available: chatIdentityAvailable())
    }

    /// Chat identity for a batch of message rowids, keyed by message rowid.
    private mutating func chatIdentities(ids: [Int64]) -> [Int64: ChatIdentity] {
        guard !ids.isEmpty, chatIdentityAvailable() else { return [:] }
        var out: [Int64: ChatIdentity] = [:]
        for chunk in ChatDB.idChunks(ids) {
            let placeholders = chunk.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
            let sql = """
                SELECT cmj.message_id AS message_id, c.chat_identifier AS chat_identifier,
                       c.guid AS chat_guid, c.style AS style
                FROM chat_message_join cmj
                JOIN chat c ON c.ROWID = cmj.chat_id
                WHERE cmj.message_id IN (\(placeholders))
                ORDER BY cmj.message_id, c.ROWID
                """
            for row in (try? reader.rows(sql, chunk.map(String.init))) ?? [] {
                // `ORDER BY … c.ROWID` + first-wins: a message joined to several chats reports
                // the lowest-ROWID one, matching `directOnlyPredicate`'s LIMIT 1.
                guard let mid = row.int("message_id"), out[mid] == nil else { continue }
                out[mid] = ChatIdentity(identifier: row.text("chat_identifier"),
                                        guid: row.text("chat_guid"),
                                        isGroup: row.int("style") == ChatDB.groupChatStyle)
            }
        }
        return out
    }

    /// Fetch recent messages across all chats (optionally filtered to handle rowids),
    /// newest-first, limited. Decodes body from `text` or `attributedBody`; body-less
    /// rows survive only when authoritative attachment rows exist. `directOnly` drops
    /// group-chat messages.
    public mutating func recent(hours: Int, handleRowIds: [Int64]?, limit: Int,
                                directOnly: DirectOnlyFilter = .off) -> [Message] {
        // Filter semantics are load-bearing for privacy: `nil` = NO filter requested
        // (return all recent messages), but a non-nil EMPTY array = a filter WAS
        // requested and matched zero handles → return NOTHING. Without this guard the
        // empty-array case would skip the `handle_id IN (...)` clause below and leak
        // every recent conversation for a never-messaged contact/handle.
        if let ids = handleRowIds, ids.isEmpty { return [] }
        let threshold = MessageTime.thresholdNanos(hoursAgo: hours)
        var sql = ChatDB.messageSelect + "\nWHERE m.date > ?1 "
        var binds = [String(threshold)]
        if let ids = handleRowIds, !ids.isEmpty {
            let placeholders = ids.enumerated().map { "?\($0.offset + 2)" }.joined(separator: ", ")
            sql += "AND m.handle_id IN (\(placeholders)) "
            binds.append(contentsOf: ids.map(String.init))
        }
        if directOnly.applied {
            sql += "AND \(ChatDB.directOnlyPredicate) "
        }
        sql += "ORDER BY m.date DESC LIMIT \(max(0, limit))"
        let rows = (try? reader.rows(sql, binds)) ?? []
        return shape(rows: rows, mapping: chatMapping())
    }

    /// Attachment metadata for a batch of message rowids, keyed by message rowid.
    ///
    /// Chunked defensively: SQLite builds vary in their host-parameter ceiling, and the
    /// search path can hand us far more rows than conservative limits allow.
    private func attachmentsByMessage(ids: [Int64]) -> [Int64: [Attachment]] {
        guard !ids.isEmpty else { return [:] }
        let columns = attachmentColumnNames()
        guard attachmentSchemaSupportsJoins(attachmentColumns: columns) else { return [:] }
        let selectedColumns = [
            "guid", "filename", "mime_type", "uti", "transfer_name", "total_bytes",
            "is_sticker", "hide_attachment"
        ].map { attachmentSelect(column: $0, available: columns) }.joined(separator: ",\n                       ")
        var out: [Int64: [Attachment]] = [:]
        for chunk in stride(from: 0, to: ids.count, by: 500).map({
            Array(ids[$0 ..< min($0 + 500, ids.count)])
        }) {
            let placeholders = chunk.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
            let sql = """
                SELECT maj.message_id AS message_id, a.ROWID AS rowid,
                       \(selectedColumns)
                FROM message_attachment_join maj
                JOIN attachment a ON a.ROWID = maj.attachment_id
                WHERE maj.message_id IN (\(placeholders))
                ORDER BY maj.message_id, a.ROWID
                """
            for row in (try? reader.rows(sql, chunk.map(String.init))) ?? [] {
                guard let mid = row.int("message_id"), let attachmentID = row.int("rowid") else { continue }
                let raw = row.text("filename")
                let resolved = attachmentPath(from: raw)
                out[mid, default: []].append(Attachment(
                    rowid: attachmentID,
                    guid: row.text("guid"),
                    filename: raw,
                    path: resolved.path,
                    exists: resolved.exists,
                    mime_type: row.text("mime_type"),
                    uti: row.text("uti"),
                    transfer_name: row.text("transfer_name"),
                    total_bytes: row.int("total_bytes"),
                    is_sticker: row.int("is_sticker").map { $0 != 0 },
                    hide_attachment: row.int("hide_attachment").map { $0 != 0 }
                ))
            }
        }
        return out
    }

    private func attachmentSelect(column: String, available columns: Set<String>) -> String {
        columns.contains(column) ? "a.\(column) AS \(column)" : "NULL AS \(column)"
    }

    private func attachmentColumnNames() -> Set<String> {
        tableColumns("attachment")
    }

    private func attachmentSchemaSupportsJoins(attachmentColumns: Set<String>) -> Bool {
        guard !attachmentColumns.isEmpty else { return false }
        let joinColumns = tableColumns("message_attachment_join")
        return joinColumns.isSuperset(of: ["message_id", "attachment_id"])
    }

    private func tableColumns(_ table: String) -> Set<String> {
        let rows = (try? reader.schemaRows(.ordinaryColumns, table: table)) ?? []
        return Set(rows.compactMap { $0.text("name") })
    }

    private func attachmentPath(from raw: String?) -> (path: String?, exists: Bool?) {
        guard let raw, !raw.isEmpty, !raw.utf8.contains(0) else { return (nil, nil) }
        return MessagesAttachmentFileAccess.withoutMaterialization(unavailable: (nil, nil)) {
            localAttachmentPath(from: raw)
        }
    }

    private func localAttachmentPath(from raw: String) -> (path: String?, exists: Bool?) {
        let expanded: String
        if raw == "~" {
            expanded = homeDirectoryForTilde
        } else if raw.utf8.starts(with: "~/".utf8) {
            let suffix = String(decoding: raw.utf8.dropFirst(2), as: UTF8.self)
            expanded = URL(fileURLWithPath: homeDirectoryForTilde, isDirectory: true)
                .appendingPathComponent(suffix)
                .path
        } else {
            expanded = NSString(string: raw).expandingTildeInPath
        }
        guard expanded.utf8.first == 0x2f else { return (nil, nil) }
        let standardized = URL(fileURLWithPath: expanded).standardizedFileURL.path
        guard shouldProbeAttachmentPath(standardized) else {
            return (standardized, nil)
        }
        beforeAttachmentPathProbe?()
        return (standardized, safeLocalExists(atPath: probePath(for: standardized)))
    }

    private func shouldProbeAttachmentPath(_ standardized: String) -> Bool {
        let skippedRoots = ["/net", "/home", "/Network/Servers", "/Volumes"]
        if skippedRoots.contains(where: { root in
            standardized.utf8.elementsEqual(root.utf8) || standardized.utf8.starts(with: (root + "/").utf8)
        }) {
            return false
        }
        let safeRoots = [homeDirectoryForTilde, NSTemporaryDirectory()].flatMap { raw in
            let url = URL(fileURLWithPath: raw, isDirectory: true)
            return [url.standardizedFileURL.path, url.resolvingSymlinksInPath().standardizedFileURL.path]
        }
        return safeRoots.contains { root in
            standardized.utf8.elementsEqual(root.utf8) || standardized.utf8.starts(with: (root + "/").utf8)
        }
    }

    private func safeLocalExists(atPath path: String) -> Bool? {
        let components = path.unicodeScalars.split(separator: "/")
        guard let leaf = components.last else { return path == "/" ? true : nil }
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        for component in components.dropLast() {
            let next = openat(directory, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return nil }
            close(directory)
            directory = next
        }
        var info = stat()
        guard fstatat(directory, String(leaf), &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? false : nil
        }
        return (info.st_mode & S_IFMT) == S_IFLNK ? nil : true
    }

    private func probePath(for standardized: String) -> String {
        if standardized == "/var" || standardized.utf8.starts(with: "/var/".utf8)
            || standardized == "/tmp" || standardized.utf8.starts(with: "/tmp/".utf8) {
            return "/private" + standardized
        }
        return standardized
    }

    private mutating func shape(rows: [SQLiteReader.Row], mapping: [String: String]) -> [Message] {
        let ids = rows.compactMap { $0.int("rowid") }
        let byMessage = attachmentsByMessage(ids: ids)
        let identities = chatIdentities(ids: ids)
        var out: [Message] = []
        for row in rows {
            guard let rowid = row.int("rowid") else { continue }
            let joined = byMessage[rowid] ?? []
            let hasAttachments = (row.int("cache_has_attachments") ?? 0) != 0 || !joined.isEmpty
            // An attachment-only row can have no `text` AND no decodable `attributedBody`.
            // Skipping it on a nil body drops exactly the messages this feature exists to
            // surface. A U+FFFC object-replacement placeholder is not a contract to depend on.
            // Body-less rows WITHOUT joined attachment evidence are still skipped, as before.
            guard let body = messageBody(row) ?? (joined.isEmpty ? nil : "") else { continue }
            let rawDate = row.int("date") ?? 0
            let date = MessageTime.date(fromRaw: rawDate)
            let isFromMe = (row.int("is_from_me") ?? 0) != 0
            let address = row.text("address")
            let sender = senderName(isFromMe: isFromMe, address: address)
            var group: String? = nil
            // Python truthiness, deliberately: the oracle keeps '' in chat_mapping and filters
            // at USE (`if group_chat_name:`), so an empty display_name yields NO annotation.
            // Binding the Optional("") straight through gave the wire a THREE-state group_name
            // (absent / "" / "Name") against the oracle's two, so a consumer testing
            // `group_name is not None` misclassified 1:1 messages as group messages — and
            // `--text` printed a bare "[] ". Measured: 4 of 52 messages in a 6-hour window.
            if let room = row.text("cache_roomnames"), let name = mapping[room], !name.isEmpty {
                group = name
            }
            let identity = identities[rowid]
            out.append(Message(
                rowid: rowid,
                date: date,
                date_local: MessageTime.localString(from: date),
                timestamp: rawDate,
                is_from_me: isFromMe,
                sender: sender,
                handle: address,
                service: row.text("service"),
                body: body,
                group_name: group,
                chat_identifier: identity?.identifier,
                chat_guid: identity?.guid,
                is_group: identity?.isGroup ?? false,
                has_attachments: hasAttachments,
                attachments: joined
            ))
        }
        return out
    }

    /// Body from `text`, else decoded `attributedBody`, else nil (skip).
    private func messageBody(_ row: SQLiteReader.Row) -> String? {
        if let text = row.text("text"), !text.isEmpty { return text }
        if let blob = row.data("attributedBody"), let decoded = AttributedBody.decode(blob),
           !decoded.isEmpty { return decoded }
        return nil
    }

    // MARK: - Fuzzy search (oracle `fuzzy_search_messages`)

    public struct ScoredMessage: Encodable {
        public let rowid: Int64
        public let date: Date
        public let date_local: String
        public let timestamp: Int64
        public let is_from_me: Bool
        public let sender: String
        public let handle: String?
        public let service: String?
        public let body: String
        public let group_name: String?
        // Carried on both message shapes deliberately. A caller that finds a message by
        // search and one that reads it from `recent` should not have to know that only
        // one of the two paths can tell it there is a file attached — or which chat it
        // came from.
        public let chat_identifier: String?
        public let chat_guid: String?
        public let is_group: Bool
        public let has_attachments: Bool
        public let attachments: [Attachment]
        public let score: Double

        enum CodingKeys: String, CodingKey {
            case rowid, date, date_local, timestamp, is_from_me, sender, handle, service, body
            case group_name, chat_identifier, chat_guid, is_group, has_attachments, attachments
            case score
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(rowid, forKey: .rowid)
            try c.encode(date, forKey: .date)
            try c.encode(date_local, forKey: .date_local)
            try c.encode(timestamp, forKey: .timestamp)
            try c.encode(is_from_me, forKey: .is_from_me)
            try c.encode(sender, forKey: .sender)
            // Same omit-when-nil preservation as `Message` — see the note there.
            try c.encodeIfPresent(handle, forKey: .handle)
            try c.encodeIfPresent(service, forKey: .service)
            try c.encode(body, forKey: .body)
            try c.encodeIfPresent(group_name, forKey: .group_name)
            try encodeOrNull(&c, chat_identifier, .chat_identifier)
            try encodeOrNull(&c, chat_guid, .chat_guid)
            try c.encode(is_group, forKey: .is_group)
            try c.encode(has_attachments, forKey: .has_attachments)
            try c.encode(attachments, forKey: .attachments)
            try c.encode(score, forKey: .score)
        }
    }

    public struct SearchResult { public let matches: [ScoredMessage]; public let scanned: Int; public let truncated: Bool }

    static let fuzzySoftCap = 10_000

    /// Two-pass search: SQL LIKE pre-filter (+ all attributedBody-only rows) →
    /// exact-substring (score 1.0) or WRatio ≥ threshold. `hours == 0` = all time.
    /// `match`: `.fuzzy` (default, WRatio), `.contains` (substring), `.exact`.
    /// `directOnly` drops group-chat messages, exactly as on the `recent` path.
    public mutating func search(term: String, hours: Int, threshold: Double, match: SearchMatch,
                                directOnly: DirectOnlyFilter = .off) -> SearchResult {
        let likeParam = "%" + escapeLike(term) + "%"
        var where_ = "(m.text LIKE ?1 ESCAPE '\\' OR (m.text IS NULL AND m.attributedBody IS NOT NULL))"
        var binds = [likeParam]
        if hours != 0 {
            // NOT `threshold` — that is this function's Double score parameter, and shadowing it
            // here made the `binds.append` below read like a bug.
            let dateThreshold = MessageTime.thresholdNanos(hoursAgo: hours)
            where_ = "m.date > ?2 AND " + where_
            binds.append(String(dateThreshold))
        }
        // APPENDED, not prepended. SQLite codes non-indexable WHERE terms in source order, so
        // putting this correlated subquery first ran it on every row the scan visited, ahead of
        // the cheap LIKE and date tests: measured 0.905s prepended vs 0.557s appended on a
        // synthetic 600k-message store with Apple's indexes at `--hours 0` (0.394s with no
        // filter at all). Bind numbering is not what decides this — the placeholders above are
        // explicitly numbered ?1/?2, so either position is safe, and `recent` already appends.
        if directOnly.applied {
            where_ += " AND \(ChatDB.directOnlyPredicate)"
        }
        let sql = ChatDB.messageSelect + "\nWHERE \(where_)\nORDER BY m.date DESC LIMIT \(ChatDB.fuzzySoftCap)"
        let rows = (try? reader.rows(sql, binds)) ?? []
        let mapping = chatMapping()

        let cleanedTerm = Fuzzy.cleanText(term).lowercased()
        let scaledThreshold = threshold * 100.0
        var scored: [(SQLiteReader.Row, String, Double)] = []
        for row in rows {
            guard let body = messageBody(row) else { continue }
            let candidate = Fuzzy.cleanText(body).lowercased()
            let score: Double
            switch match {
            case .exact:
                score = (candidate == cleanedTerm) ? 1.0 : 0.0
                if score == 0 { continue }
            case .contains:
                score = candidate.contains(cleanedTerm) ? 1.0 : 0.0
                if score == 0 { continue }
            case .fuzzy:
                if candidate.contains(cleanedTerm) {
                    score = 1.0
                } else {
                    let w = Fuzzy.wRatio(cleanedTerm, candidate)
                    if w < scaledThreshold { continue }
                    score = w / 100.0
                }
            }
            scored.append((row, body, score))
        }
        // Score desc; deterministic tiebreak by timestamp desc (newest first).
        scored.sort { $0.2 != $1.2 ? $0.2 > $1.2 : (($0.0.int("date") ?? 0) > ($1.0.int("date") ?? 0)) }

        // Fetch for the SCORED rows only, not the whole LIKE pre-filter: that set is capped
        // at `fuzzySoftCap` (10,000) and is mostly discarded a few lines above.
        let scoredIds = scored.compactMap { $0.0.int("rowid") }
        let byMessage = attachmentsByMessage(ids: scoredIds)
        let identities = chatIdentities(ids: scoredIds)

        var matches: [ScoredMessage] = []
        for (row, body, score) in scored {
            guard let rowid = row.int("rowid") else { continue }
            let joined = byMessage[rowid] ?? []
            let hasAttachments = (row.int("cache_has_attachments") ?? 0) != 0 || !joined.isEmpty
            let rawDate = row.int("date") ?? 0
            let date = MessageTime.date(fromRaw: rawDate)
            let isFromMe = (row.int("is_from_me") ?? 0) != 0
            let address = row.text("address")
            let sender = senderName(isFromMe: isFromMe, address: address)
            var group: String? = nil
            // Python truthiness, deliberately: the oracle keeps '' in chat_mapping and filters
            // at USE (`if group_chat_name:`), so an empty display_name yields NO annotation.
            // Binding the Optional("") straight through gave the wire a THREE-state group_name
            // (absent / "" / "Name") against the oracle's two, so a consumer testing
            // `group_name is not None` misclassified 1:1 messages as group messages — and
            // `--text` printed a bare "[] ". Measured: 4 of 52 messages in a 6-hour window.
            if let room = row.text("cache_roomnames"), let name = mapping[room], !name.isEmpty {
                group = name
            }
            let identity = identities[rowid]
            matches.append(ScoredMessage(
                rowid: rowid, date: date, date_local: MessageTime.localString(from: date),
                timestamp: rawDate, is_from_me: isFromMe, sender: sender, handle: address,
                service: row.text("service"), body: body, group_name: group,
                chat_identifier: identity?.identifier, chat_guid: identity?.guid,
                is_group: identity?.isGroup ?? false,
                has_attachments: hasAttachments,
                attachments: joined, score: score))
        }
        return SearchResult(matches: matches, scanned: rows.count, truncated: rows.count >= ChatDB.fuzzySoftCap)
    }

    public enum SearchMatch: String { case fuzzy, contains, exact }

    private func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    // MARK: - Named group chats (oracle `get_chats`)

    public struct Chat: Encodable {
        public let chat_identifier: String
        public let display_name: String
        public let guid: String?
        public let room_name: String?
        public let service_name: String?
        public let group_id: String?
        public let style: Int64?
        /// Newest message in this chat — ISO-8601 in JSON. ALWAYS present (null when the
        /// chat holds no messages, or the store cannot answer).
        public let last_activity: Date?
        /// The RAW `message.date` value chat.db stores for that message — NOT a fixed unit:
        /// nanoseconds since the Apple epoch on modern rows, SECONDS on legacy ones (the same
        /// greater-than-10-digit heuristic `MessageTime.date(fromRaw:)` applies to a message
        /// `timestamp`). Bigger still means more recent, within a chat and across chats, because
        /// ns values always exceed seconds values and ns rows are always the newer ones — so it
        /// is safe to SORT on. It is not safe to divide by 1e9, subtract, or otherwise treat as
        /// one unit; `last_activity` is the normalized form for that.
        public let last_activity_timestamp: Int64?
        /// Handle ids from `chat_handle_join` → `handle.id`; possibly empty.
        public let participants: [String]

        enum CodingKeys: String, CodingKey {
            case chat_identifier, display_name, guid, room_name, service_name, group_id, style
            case last_activity, last_activity_timestamp, participants
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(chat_identifier, forKey: .chat_identifier)
            try c.encode(display_name, forKey: .display_name)
            // The pre-existing optionals keep their omit-when-nil shape (see `Message`).
            try c.encodeIfPresent(guid, forKey: .guid)
            try c.encodeIfPresent(room_name, forKey: .room_name)
            try c.encodeIfPresent(service_name, forKey: .service_name)
            try c.encodeIfPresent(group_id, forKey: .group_id)
            try c.encodeIfPresent(style, forKey: .style)
            try encodeOrNull(&c, last_activity, .last_activity)
            try encodeOrNull(&c, last_activity_timestamp, .last_activity_timestamp)
            try c.encode(participants, forKey: .participants)
        }
    }

    /// Named chats, oldest chat ROWID first. `nameFilter` keeps only chats whose `display_name`
    /// contains it, case-insensitively; `limit` caps the result. Both default to "no filter",
    /// so the historical call `namedChats()` behaves exactly as it did.
    public func namedChats(nameFilter: String? = nil, limit: Int? = nil) -> [Chat] {
        if let limit, limit <= 0 { return [] }
        // ORDER BY ROWID is stated in SQL, not merely relied upon. A bare SELECT happens to
        // come back in rowid order today, but `--limit` turned the ordering from cosmetic into
        // the thing that decides WHICH chats a caller receives, and the doc, the manual and the
        // port spec all promise it.
        let sql = """
            SELECT ROWID AS rowid, chat_identifier, display_name, guid, room_name, service_name,
                   group_id, style
            FROM chat WHERE display_name IS NOT NULL AND display_name != ''
            ORDER BY ROWID
            """
        let rows = (try? reader.rows(sql)) ?? []

        // TWO PASSES, deliberately: choose the rows FIRST, then look up activity and
        // participants for only those chats. Doing it the other way round made every
        // invocation — `chats --name x --limit 1` included — pay for a GROUP BY across every
        // message row in the store. Measured on a large store, the whole-store grouping was
        // ~28x slower than the same lookup restricted to the named chats, and slower still than
        // a `--limit 5` call.
        //
        // This is a reduction in cost, not a constant: what remains scales with the number of
        // messages held by the chats actually RETURNED, so a selection covering many busy chats
        // is still substantial work. `--limit` is the lever on a large store.
        var selected: [SQLiteReader.Row] = []
        for row in rows {
            guard row.text("chat_identifier") != nil, let name = row.text("display_name") else { continue }
            if let nameFilter, !nameFilter.isEmpty,
               name.range(of: nameFilter, options: .caseInsensitive) == nil { continue }
            if let limit, selected.count >= limit { break }
            selected.append(row)
        }

        let chatIds = selected.compactMap { $0.int("rowid") }
        let activity = chatLastActivity(chatIds: chatIds)
        let participants = chatParticipants(chatIds: chatIds)
        return selected.compactMap { row in
            guard let id = row.text("chat_identifier"), let name = row.text("display_name") else { return nil }
            let last = row.int("rowid").flatMap { activity[$0] }
            return Chat(chat_identifier: id, display_name: name, guid: row.text("guid"),
                        room_name: row.text("room_name"), service_name: row.text("service_name"),
                        group_id: row.text("group_id"), style: row.int("style"),
                        last_activity: last.map(MessageTime.date(fromRaw:)),
                        last_activity_timestamp: last,
                        participants: row.int("rowid").flatMap { participants[$0] } ?? [])
        }
    }

    /// chat ROWID → raw date of its newest message, for the given chats. Chats with no messages
    /// are absent.
    ///
    /// MAX runs on the RAW column, which is bi-modal — seconds since 2001 on legacy rows,
    /// nanoseconds on modern ones. That is exactly why `MessageTime.date(fromRaw:)` exists, and
    /// exactly why taking MAX of it looks wrong at first glance. It is sound, and the reasoning
    /// is worth not re-deriving: a nanosecond value (~7.8e17) always exceeds a seconds value
    /// (~7.8e8), and the ns rows are always the newer ones, so the numeric maximum IS the
    /// chronological maximum. Converting per row before comparing would give the same answer at
    /// much greater cost. The same premise is what makes the emitted
    /// `last_activity_timestamp` safe to ORDER on across chats while remaining unsafe to read
    /// as a fixed unit.
    ///
    /// Like `chatParticipants`, this leans on `try?` to absorb a store that has no
    /// `chat_message_join` at all, rather than pre-checking the schema: one posture for both.
    private func chatLastActivity(chatIds: [Int64]) -> [Int64: Int64] {
        guard !chatIds.isEmpty else { return [:] }
        var out: [Int64: Int64] = [:]
        for chunk in ChatDB.idChunks(chatIds) {
            let placeholders = chunk.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
            let sql = """
                SELECT cmj.chat_id AS chat_id, MAX(m.date) AS last_date
                FROM chat_message_join cmj
                JOIN message m ON m.ROWID = cmj.message_id
                WHERE cmj.chat_id IN (\(placeholders))
                GROUP BY cmj.chat_id
                """
            for row in (try? reader.rows(sql, chunk.map(String.init))) ?? [] {
                guard let chatId = row.int("chat_id"), let last = row.int("last_date") else { continue }
                out[chatId] = last
            }
        }
        return out
    }

    /// chat ROWID → participant handle ids, in handle-ROWID order so the array is stable
    /// across invocations rather than following SQLite's scan order.
    private func chatParticipants(chatIds: [Int64]) -> [Int64: [String]] {
        guard !chatIds.isEmpty else { return [:] }
        var out: [Int64: [String]] = [:]
        for chunk in ChatDB.idChunks(chatIds) {
            let placeholders = chunk.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
            let sql = """
                SELECT chj.chat_id AS chat_id, h.id AS handle
                FROM chat_handle_join chj
                JOIN handle h ON h.ROWID = chj.handle_id
                WHERE chj.chat_id IN (\(placeholders))
                ORDER BY chj.chat_id, h.ROWID
                """
            for row in (try? reader.rows(sql, chunk.map(String.init))) ?? [] {
                guard let chatId = row.int("chat_id"), let handle = row.text("handle") else { continue }
                out[chatId, default: []].append(handle)
            }
        }
        return out
    }

    // MARK: - Exact read APIs

    public enum ExactOrder: String, Sendable { case asc, desc }

    public enum ExactChatSelector: Sendable, Equatable {
        case rowid(Int64)
        case guid(String)
    }

    public enum ExactMessageSelector: Sendable, Equatable {
        case rowid(Int64)
        case guid(String)
    }

    public struct ExactBodyAvailability: Encodable, Equatable, Sendable {
        public let status: String
        public let reason: String?

        enum CodingKeys: String, CodingKey { case status, reason }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(status, forKey: .status)
            try encodeOrNull(&c, reason, .reason)
        }
    }

    public struct ExactNativePart: Encodable, Equatable, Sendable {
        public let index: Int
        public let utf16_ranges: [UTF16Range]
        public let attachment_guid: String?

        public struct UTF16Range: Encodable, Equatable, Sendable {
            public let location: Int
            public let length: Int
        }

        enum CodingKeys: String, CodingKey { case index, utf16_ranges, attachment_guid }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(index, forKey: .index)
            try c.encode(utf16_ranges, forKey: .utf16_ranges)
            try encodeOrNull(&c, attachment_guid, .attachment_guid)
        }
    }

    public struct ExactThreadOriginator: Encodable, Equatable, Sendable {
        public let available: Bool
        public let reason: String
        public let message_guid: String?
        public let raw_part: String?
        public let native_part: Int?

        enum CodingKeys: String, CodingKey { case available, reason, message_guid, raw_part, native_part }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(available, forKey: .available)
            try c.encode(reason, forKey: .reason)
            try encodeOrNull(&c, message_guid, .message_guid)
            try encodeOrNull(&c, raw_part, .raw_part)
            try encodeOrNull(&c, native_part, .native_part)
        }
    }

    public struct ExactMessage: Encodable {
        public let rowid: Int64
        public let message_guid: String?
        public let selected_chat_rowid: Int64
        public let chat_guid: String?
        public let chat_identifier: String?
        public let date: Date?
        public let date_local: String?
        public let timestamp: Int64?
        public let normalized_seconds: Int64?
        public let normalized_nanoseconds: Int64?
        public let is_from_me: Bool
        public let sender: String
        public let handle: String?
        public let service: String?
        public let body: String?
        public let body_availability: ExactBodyAvailability
        public let group_name: String?
        let hasDirectChatStyle: Bool
        public let is_group: Bool
        public let has_attachments: Bool
        public let attachments: [Attachment]
        public let native_parts_available: Bool
        public let native_parts_reason: String
        public let native_parts: [ExactNativePart]?
        // Only action lookups retain the strict decode from the selected row.
        fileprivate let actionBody: NativeMessageParts.Decoded?

        func hasReplyTargetLabel(_ prefix: String) -> Bool {
            actionBody?.hasLabel(prefix, displayed: body) == true
        }

        func wholeWitnessRootText(part: Int) -> String? {
            guard let decoded = actionBody, decoded.uniqueActionPart(requested: nil)?.index == part,
                  let archived = decoded.text, body?.utf8.elementsEqual(archived.utf8) == true else { return nil }
            return archived
        }
        func textForActionPart(_ index: Int) -> String? {
            actionBody?.textForActionPart(index)
        }

        func uniqueNativeActionPart(requested: Int?) -> NativeMessageParts.NativePart? {
            actionBody?.uniqueActionPart(requested: requested)
        }
        public let thread_originator: ExactThreadOriginator
        public let native_status: ExactNativeStatus
        public let native_edit_context: ExactNativeEditContext
        public let native_mentions: ExactNativeMentions

        enum CodingKeys: String, CodingKey {
            case rowid, message_guid, selected_chat_rowid, chat_guid, chat_identifier
            case date, date_local, timestamp, normalized_seconds, normalized_nanoseconds, is_from_me, sender, handle
            case service, body, body_availability, group_name, is_group, has_attachments
            case attachments, native_parts_available, native_parts_reason, native_parts, thread_originator, native_status
            case native_edit_context, native_mentions
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(rowid, forKey: .rowid)
            try encodeOrNull(&c, message_guid, .message_guid)
            try c.encode(selected_chat_rowid, forKey: .selected_chat_rowid)
            try encodeOrNull(&c, chat_guid, .chat_guid)
            try encodeOrNull(&c, chat_identifier, .chat_identifier)
            try encodeOrNull(&c, date, .date)
            try encodeOrNull(&c, date_local, .date_local)
            try encodeOrNull(&c, timestamp, .timestamp)
            try encodeOrNull(&c, normalized_seconds, .normalized_seconds)
            try encodeOrNull(&c, normalized_nanoseconds, .normalized_nanoseconds)
            try c.encode(is_from_me, forKey: .is_from_me)
            try c.encode(sender, forKey: .sender)
            try c.encodeIfPresent(handle, forKey: .handle)
            try c.encodeIfPresent(service, forKey: .service)
            try encodeOrNull(&c, body, .body)
            try c.encode(body_availability, forKey: .body_availability)
            try c.encodeIfPresent(group_name, forKey: .group_name)
            try c.encode(is_group, forKey: .is_group)
            try c.encode(has_attachments, forKey: .has_attachments)
            try c.encode(attachments, forKey: .attachments)
            try c.encode(native_parts_available, forKey: .native_parts_available)
            try c.encode(native_parts_reason, forKey: .native_parts_reason)
            try encodeOrNull(&c, native_parts, .native_parts)
            try c.encode(thread_originator, forKey: .thread_originator)
            try c.encode(native_status, forKey: .native_status)
            try c.encode(native_edit_context, forKey: .native_edit_context)
            try c.encode(native_mentions, forKey: .native_mentions)
        }
    }

    struct NestedReplyRootPart: Encodable {
        let range: NativeMessageParts.UTF16Range
        let digest: String

        init?(part: NativeMessageParts.NativePart, text: String?, body: String?) {
            guard part.utf16Ranges.count == 1, let range = part.utf16Ranges.first, let text, let body,
                  text.utf8.elementsEqual(body.utf8) else { return nil }
            self.range = range
            self.digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct ExactReplyThreadRoot {
        let message_rowid: Int64
        let message_guid: String
        let native_part: Int
        let part_guid: String?
        let is_from_me: Bool
        let nestedPart: NestedReplyRootPart?
    }

    struct ExactReplyTarget {
        let chat_rowid: Int64
        let chat_guid: String?
        let message_rowid: Int64
        let message_guid: String
        let native_part: Int
        let part_guid: String?
        let participants: [String]
        let isGroup: Bool
        let is_from_me: Bool
        let thread_root: ExactReplyThreadRoot
        let thread_originator: ExactThreadOriginator

        func matchesConversation(_ other: Self) -> Bool {
            chat_rowid == other.chat_rowid && chat_guid.map { Data($0.utf8) } == other.chat_guid.map { Data($0.utf8) } &&
                isGroup == other.isGroup && participants.map { Data($0.utf8) } == other.participants.map { Data($0.utf8) }
        }

        var root_is_from_me: Bool { thread_root.is_from_me }
    }

    struct ExactReplyRow {
        let rowid: Int64
        let message_guid: String?
        let messageGUIDMalformed: Bool
        let selected_chat_rowid: Int64
        let ownershipKnown: Bool
        let is_from_me: Bool
        let bodyKnown: Bool
        let body: String?
        let thread_originator: ExactThreadOriginator
        let sendState: ReplySendState
    }

    struct ExactReplyRowScan {
        static let rowLimit = 129

        let chat_rowid: Int64
        let after_highwater: Int64
        let row_limit: Int
        let rows_examined: Int
        let overflow: Bool
        let rows: [ExactReplyRow]
    }

    struct ExactReplyCorrespondence: Encodable, Equatable, Sendable {
        let status: String
        let reason: String?
        let message_rowid: Int64?
        let message_guid: String?
        let parent_message_guid: String?
        let parent_native_part: Int?

        enum CodingKeys: String, CodingKey {
            case status, reason, message_rowid, message_guid, parent_message_guid, parent_native_part
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(status, forKey: .status)
            try encodeOrNull(&c, reason, .reason)
            try encodeOrNull(&c, message_rowid, .message_rowid)
            try encodeOrNull(&c, message_guid, .message_guid)
            try encodeOrNull(&c, parent_message_guid, .parent_message_guid)
            try encodeOrNull(&c, parent_native_part, .parent_native_part)
        }
    }


    struct ExactReplyAttachmentCorrespondence: Encodable, Equatable, Sendable {
        let status: String
        let reason: String?
        let message_rowid: Int64?
        let message_guid: String?
        let parent_message_guid: String?
        let parent_native_part: Int?
        let attachment_rowid: Int64?
        let attachment_guid: String?
        let attachment_filename: String?
        let attachment_sha256: String?
        let attachment_size: Int?
    }

    public struct ExactConversation: Encodable {
        public let chat_rowid: Int64
        public let chat_guid: String?
        public let chat_identifier: String?
        public let display_name: String?
        public let room_name: String?
        public let service_name: String?
        public let group_id: String?
        public let style: Int64?
        public let is_group: Bool
        public let last_activity: Date?
        public let last_activity_timestamp: Int64?
        public let last_activity_normalized_seconds: Int64?
        public let last_activity_normalized_nanoseconds: Int64?
        public let participants: [String]

        enum CodingKeys: String, CodingKey {
            case chat_rowid, chat_guid, chat_identifier, display_name, room_name, service_name
            case group_id, style, is_group, last_activity, last_activity_timestamp
            case last_activity_normalized_seconds, last_activity_normalized_nanoseconds, participants
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(chat_rowid, forKey: .chat_rowid)
            try encodeOrNull(&c, chat_guid, .chat_guid)
            try encodeOrNull(&c, chat_identifier, .chat_identifier)
            try encodeOrNull(&c, display_name, .display_name)
            try encodeOrNull(&c, room_name, .room_name)
            try encodeOrNull(&c, service_name, .service_name)
            try encodeOrNull(&c, group_id, .group_id)
            try encodeOrNull(&c, style, .style)
            try c.encode(is_group, forKey: .is_group)
            try encodeOrNull(&c, last_activity, .last_activity)
            try encodeOrNull(&c, last_activity_timestamp, .last_activity_timestamp)
            try encodeOrNull(&c, last_activity_normalized_seconds, .last_activity_normalized_seconds)
            try encodeOrNull(&c, last_activity_normalized_nanoseconds, .last_activity_normalized_nanoseconds)
            try c.encode(participants, forKey: .participants)
        }
    }

    public struct ExactPage<T: Encodable>: Encodable {
        public let items: [T]
        public let nextCursor: String?
        public let chat: ResolvedExactChat?
    }

    public struct ResolvedExactChat: Encodable, Sendable, Equatable {
        public let rowid: Int64
        public let guid: String?
        public let identifier: String?
        public let displayName: String?
        public let style: Int64?

        enum CodingKeys: String, CodingKey {
            case rowid, guid, identifier, displayName, style
        }
    }

    private struct ExactCursor: Codable {
        let v: Int
        let op: String
        let chatRowid: Int64?
        let chatGuid: String?
        let order: String
        let maxMessageRowid: Int64
        let maxChatRowid: Int64?
        let lastSeconds: Int64?
        let lastNanoseconds: Int64?
        let lastMessageRowid: Int64?
        let lastChatRowid: Int64?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case v, op, chatRowid, chatGuid, order, maxMessageRowid, maxChatRowid
            case lastSeconds, lastNanoseconds, lastMessageRowid, lastChatRowid
        }
    }

    private static let exactCursorVersion = 1
    private static let exactCursorMaxBytes = 4096
    // The first equality can use the column's native index. The second requires
    // the stored text to match the requested bytes even on NOCASE/RTRIM schemas.
    private static let exactSelectorGUIDPredicate =
        "guid = ?1 AND typeof(guid) = 'text' AND CAST(guid AS BLOB) = CAST(?1 AS BLOB)"
    private static let normalizedSecondsSQL = """
        CASE
          WHEN typeof(m.date) != 'integer' THEN NULL
          WHEN m.date BETWEEN -9999999999 AND 9999999999 THEN m.date
          WHEN m.date < 0 AND (m.date % 1000000000) != 0 THEN (m.date / 1000000000) - 1
          ELSE m.date / 1000000000
        END
        """

    private static let normalizedNanosecondsSQL = """
        CASE
          WHEN typeof(m.date) != 'integer' THEN NULL
          WHEN m.date BETWEEN -9999999999 AND 9999999999 THEN 0
          ELSE ((m.date % 1000000000) + 1000000000) % 1000000000
        END
        """

    private struct ExactReadSchema {
        let attachmentColumns: Set<String>
        let messageColumns: Set<String>
        let threadOriginatorColumnsAvailable: Bool
    }

    // SQLite may replace malformed UTF-16 while converting a TEXT result
    // to UTF-8. Preserve the on-disk bytes and the original storage class.
    private static func replyTextColumn(_ column: String, as name: String) -> String {
        """
        typeof(m.\(column))='text' AS \(name)_stored_text,
        CASE WHEN typeof(m.\(column))='text' THEN CAST(m.\(column) AS BLOB)
             ELSE m.\(column) END AS \(name)
        """
    }

    private static func exactMessageSelect(seconds: String = ChatDB.normalizedSecondsSQL,
                                           nanos: String = ChatDB.normalizedNanosecondsSQL,
                                           membershipJoin: String, schema: ExactReadSchema, replyProof: Bool = false) -> String {
        func column(_ name: String, as alias: String) -> String {
            replyProof ? replyTextColumn(name, as: alias) : "m.\(name) AS \(alias)"
        }
        let encoding = replyProof ? "\(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding," : ""
        let originatorSelect = schema.threadOriginatorColumnsAvailable
            ? [column("thread_originator_guid", as: "thread_originator_guid"),
               column("thread_originator_part", as: "thread_originator_part")].joined(separator: ", ")
            : "NULL AS thread_originator_guid, NULL AS thread_originator_part"
        return """
        SELECT m.ROWID AS rowid, \(encoding) \(column("guid", as: "message_guid")),
               CASE WHEN typeof(m.date) = 'integer' THEN m.date END AS date,
               \(seconds) AS normalized_seconds,
               \(nanos) AS normalized_nanoseconds,
               \(column("text", as: "text")), m.attributedBody AS attributedBody,
               typeof(m.attributedBody) AS native_mentions_storage_type,
               m.is_from_me AS is_from_me, m.handle_id AS handle_rowid,
               m.service AS service,
               m.cache_has_attachments AS cache_has_attachments,
               \(originatorSelect),
               \(NativeMessageStatusDecoder.projection(columns: schema.messageColumns)),
               \(NativeEditContextRead.projection(columns: schema.messageColumns)),
               h.id AS address,
               c.ROWID AS selected_chat_rowid, c.chat_identifier AS chat_identifier,
               c.guid AS chat_guid, c.display_name AS selected_display_name,
               c.style AS selected_style
        FROM chat c
        \(membershipJoin)
        LEFT JOIN handle h ON m.handle_id = h.ROWID
        """
    }

    public mutating func exactConversations(limit: Int, order: ExactOrder, cursor: String?) throws -> ExactPage<ExactConversation> {
        try validateExactLimit(limit)
        _ = try requireExactReadSchema()
        let decoded = try decodeCursor(cursor, op: "conversations", chat: nil, order: order)
        let maxMessage = try decoded?.maxMessageRowid ?? maxRowid(table: "message")
        let maxChat = try decoded?.maxChatRowid ?? maxRowid(table: "chat")
        let direction = order == .asc ? "ASC" : "DESC"
        let ordering = "normalized_seconds \(direction), normalized_nanoseconds \(direction), chat_rowid \(direction)"
        var binds = [String(maxMessage), String(maxChat)]
        var continuation = ""
        if let decoded, let lastChat = decoded.lastChatRowid {
            // SQLite sorts NULL before integers. Match that order in the row-value comparison.
            let comparison = order == .asc ? ">" : "<"
            continuation = """
                WHERE (normalized_seconds IS NOT NULL, COALESCE(normalized_seconds, 0),
                       COALESCE(normalized_nanoseconds, 0), chat_rowid)
                      \(comparison) (CAST(?3 AS INTEGER), CAST(?4 AS INTEGER), CAST(?5 AS INTEGER), CAST(?6 AS INTEGER))
                """
            binds += [decoded.lastSeconds == nil ? "0" : "1", String(decoded.lastSeconds ?? 0),
                      String(decoded.lastNanoseconds ?? 0), String(lastChat)]
        }
        let sql = """
            WITH membership AS (
                SELECT c.ROWID AS chat_rowid, m.ROWID AS message_rowid,
                       CASE WHEN typeof(m.date) = 'integer' THEN m.date END AS date,
                       \(ChatDB.normalizedSecondsSQL) AS normalized_seconds,
                       \(ChatDB.normalizedNanosecondsSQL) AS normalized_nanoseconds
                FROM chat c
                JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
                JOIN message m ON m.ROWID = cmj.message_id
                WHERE m.ROWID <= ?1 AND c.ROWID <= ?2
            ), ranked AS (
                SELECT *, ROW_NUMBER() OVER (
                    PARTITION BY chat_rowid ORDER BY normalized_seconds DESC,
                    normalized_nanoseconds DESC, message_rowid DESC
                ) AS activity_rank FROM membership
            ), chat_keys AS (
                SELECT c.ROWID AS chat_rowid, r.date, r.normalized_seconds, r.normalized_nanoseconds
                FROM chat c LEFT JOIN ranked r ON r.chat_rowid = c.ROWID AND r.activity_rank = 1
                WHERE c.ROWID <= ?2
            ), page_keys AS MATERIALIZED (
                SELECT * FROM chat_keys \(continuation) ORDER BY \(ordering) LIMIT \(limit + 1)
            ), visible_keys AS (
                SELECT * FROM page_keys ORDER BY \(ordering) LIMIT \(limit)
            )
            SELECT v.*, c.chat_identifier, c.display_name, c.room_name, c.guid, c.service_name,
                   c.group_id, c.style, (SELECT COUNT(*) FROM page_keys) AS page_count
            FROM visible_keys v JOIN chat c ON c.ROWID = v.chat_rowid
            ORDER BY \(ordering)
            """
        let rows = try reader.rows(sql, binds)
        let chatIDs = try rows.map { try requiredPositiveRowid($0, "chat_rowid") }
        let participantMap = try exactChatParticipants(chatIds: chatIDs)
        let visible = zip(rows, chatIDs).map { row, chatID in
            let rawDate = row.int("date")
            return ExactConversation(
                chat_rowid: chatID,
                chat_guid: Self.storedText(row.values["guid"]).text,
                chat_identifier: row.text("chat_identifier"),
                display_name: row.text("display_name"),
                room_name: row.text("room_name"),
                service_name: row.text("service_name"),
                group_id: row.text("group_id"),
                style: row.int("style"),
                is_group: row.int("style") == ChatDB.groupChatStyle,
                last_activity: rawDate.map(MessageTime.date(fromRaw:)),
                last_activity_timestamp: rawDate,
                last_activity_normalized_seconds: row.int("normalized_seconds"),
                last_activity_normalized_nanoseconds: row.int("normalized_nanoseconds"),
                participants: participantMap[chatID] ?? []
            )
        }
        let pageCount = try rows.first.map { try requiredInt($0, "page_count") } ?? 0
        let next = try pageCount > limit ? visible.last.map {
            try encodeCursor(ExactCursor(v: ChatDB.exactCursorVersion, op: "conversations",
                                         chatRowid: nil, chatGuid: nil, order: order.rawValue,
                                         maxMessageRowid: maxMessage, maxChatRowid: maxChat,
                                         lastSeconds: $0.last_activity_normalized_seconds,
                                         lastNanoseconds: $0.last_activity_normalized_nanoseconds,
                                         lastMessageRowid: nil, lastChatRowid: $0.chat_rowid))
        } : nil
        return ExactPage(items: visible, nextCursor: next, chat: nil)
    }

    public mutating func exactHistory(chat selector: ExactChatSelector, limit: Int,
                                      order: ExactOrder, cursor: String?,
                                      includeNativeEditContext: Bool = false,
                                      includeNativeMentions: Bool = false) throws -> ExactPage<ExactMessage> {
        try validateExactLimit(limit)
        let schema = try requireExactReadSchema()
        let chat = try resolveExactChat(selector)
        let decoded = try decodeCursor(cursor, op: "history", chat: chat, order: order)
        let maxMessage: Int64
        if let decoded {
            maxMessage = decoded.maxMessageRowid
        } else {
            maxMessage = try maxRowid(table: "message")
        }
        let orderSQL = order == .desc ? "DESC" : "ASC"
        let pageOrder = "normalized_seconds \(orderSQL), normalized_nanoseconds \(orderSQL), rowid \(orderSQL)"
        // Only the visible page needs message bodies, handle fields and attachments.
        var sql = """
            SELECT m.ROWID AS rowid, \(ChatDB.normalizedSecondsSQL) AS normalized_seconds,
                   \(ChatDB.normalizedNanosecondsSQL) AS normalized_nanoseconds
            FROM chat c
            JOIN message m ON m.ROWID IN (
                SELECT message_id FROM chat_message_join WHERE chat_id = c.ROWID
            )
            WHERE c.ROWID = ?1 AND m.ROWID <= ?2
            """
        var binds = [String(chat.rowid), String(maxMessage)]
        if let decoded, let lastMessage = decoded.lastMessageRowid {
            let lastSeconds = decoded.lastSeconds
            let lastNanos = decoded.lastNanoseconds
            if order == .desc {
                if let lastSeconds, let lastNanos {
                    sql += " AND (((\(ChatDB.normalizedSecondsSQL)) < CAST(?3 AS INTEGER)) OR ((\(ChatDB.normalizedSecondsSQL)) = CAST(?3 AS INTEGER) AND (\(ChatDB.normalizedNanosecondsSQL)) < CAST(?4 AS INTEGER)) OR ((\(ChatDB.normalizedSecondsSQL)) = CAST(?3 AS INTEGER) AND (\(ChatDB.normalizedNanosecondsSQL)) = CAST(?4 AS INTEGER) AND m.ROWID < ?5) OR ((\(ChatDB.normalizedSecondsSQL)) IS NULL))"
                    binds.append(String(lastSeconds))
                    binds.append(String(lastNanos))
                    binds.append(String(lastMessage))
                } else {
                    sql += " AND (\(ChatDB.normalizedSecondsSQL)) IS NULL AND m.ROWID < ?3"
                    binds.append(String(lastMessage))
                }
            } else {
                if let lastSeconds, let lastNanos {
                    sql += " AND (((\(ChatDB.normalizedSecondsSQL)) > CAST(?3 AS INTEGER)) OR ((\(ChatDB.normalizedSecondsSQL)) = CAST(?3 AS INTEGER) AND (\(ChatDB.normalizedNanosecondsSQL)) > CAST(?4 AS INTEGER)) OR ((\(ChatDB.normalizedSecondsSQL)) = CAST(?3 AS INTEGER) AND (\(ChatDB.normalizedNanosecondsSQL)) = CAST(?4 AS INTEGER) AND m.ROWID > ?5))"
                    binds.append(String(lastSeconds))
                    binds.append(String(lastNanos))
                    binds.append(String(lastMessage))
                } else {
                    sql += " AND (((\(ChatDB.normalizedSecondsSQL)) IS NOT NULL) OR ((\(ChatDB.normalizedSecondsSQL)) IS NULL AND m.ROWID > ?3))"
                    binds.append(String(lastMessage))
                }
            }
        }
        let membership = """
            JOIN visible_keys p ON c.ROWID = ?1
            JOIN message m ON m.ROWID = p.rowid
            """
        let projection = ChatDB.exactMessageSelect(seconds: "p.normalized_seconds", nanos: "p.normalized_nanoseconds",
                                                   membershipJoin: membership, schema: schema)
        let pageSQL = """
            WITH page_keys AS MATERIALIZED (\(sql) ORDER BY \(pageOrder) LIMIT \(limit + 1)),
                 visible_keys AS (SELECT * FROM page_keys ORDER BY \(pageOrder) LIMIT \(limit))
            SELECT payload.*, (SELECT COUNT(*) FROM page_keys) AS page_count
            FROM (\(projection)) AS payload
            ORDER BY \(pageOrder)
            """
        let rows = try reader.rows(pageSQL, binds)
        let visible = try shapeExactMessages(rows: rows, schema: schema,
                                             includeNativeEditContext: includeNativeEditContext,
                                             includeNativeMentions: includeNativeMentions)
        let pageCount = try rows.first.map { try requiredInt($0, "page_count") } ?? 0
        let next = try pageCount > limit ? visible.last.map {
            try encodeCursor(ExactCursor(v: ChatDB.exactCursorVersion, op: "history",
                                         chatRowid: chat.rowid, chatGuid: chat.guid,
                                         order: order.rawValue, maxMessageRowid: maxMessage,
                                         maxChatRowid: nil,
                                         lastSeconds: $0.normalized_seconds,
                                         lastNanoseconds: $0.normalized_nanoseconds,
                                         lastMessageRowid: $0.rowid, lastChatRowid: nil))
        } : nil
        return ExactPage(items: visible, nextCursor: next, chat: chat)
    }

    public mutating func exactGet(chat selector: ExactChatSelector,
                                  message messageSelector: ExactMessageSelector,
                                  includeNativeEditContext: Bool = false,
                                  includeNativeMentions: Bool = false) throws -> (ResolvedExactChat, ExactMessage) {
        try exactGet(chat: selector, message: messageSelector, forNativeAction: false,
                     includeNativeEditContext: includeNativeEditContext, includeNativeMentions: includeNativeMentions)
    }

    mutating func exactGet(chat selector: ExactChatSelector, message messageSelector: ExactMessageSelector,
                           forNativeAction: Bool, replyProof: Bool = false, includeNativeEditContext: Bool = false,
                           includeNativeMentions: Bool = false) throws -> (ResolvedExactChat, ExactMessage) {
        let schema: ExactReadSchema
        let chat: ResolvedExactChat
        if replyProof, case .rowid(let id) = selector, let prior = replyReadContext, prior.chat.rowid == id {
            (chat, schema) = prior
        } else {
            schema = try requireExactReadSchema()
            chat = try resolveExactChat(selector)
            if replyProof, reader is SQLiteReadTransaction { replyReadContext = (chat, schema) }
        }
        // Thread identity uses stored attachment GUIDs. Do not probe local
        // files while checking a root or witness inside the dispatch deadline.
        let message = try readExactMessage(in: chat, message: messageSelector, schema: schema, forNativeAction: forNativeAction,
                                           replyProof: replyProof, includeAttachmentPaths: !replyProof,
                                           includeNativeEditContext: includeNativeEditContext,
                                           includeNativeMentions: includeNativeMentions)
        return (chat, message)
    }

    private mutating func readExactMessage(in chat: ResolvedExactChat, message messageSelector: ExactMessageSelector,
                                           schema: ExactReadSchema, forNativeAction: Bool, replyProof: Bool,
                                           includeAttachmentPaths: Bool = true,
                                           includeNativeEditContext: Bool = false, includeNativeMentions: Bool = false) throws -> ExactMessage {
        let messagePredicate: String
        let bind: String
        switch messageSelector {
        case .rowid(let rowid):
            guard rowid > 0 else { throw AppleError.validation("message-rowid must be positive") }
            messagePredicate = "m.ROWID = ?2"
            bind = String(rowid)
        case .guid(let guid):
            let exactGUID = try validateOpaqueGUID(guid, name: "message-guid")
            let rows = try reader.rows("""
                SELECT ROWID AS rowid FROM message WHERE \(Self.exactSelectorGUIDPredicate) LIMIT 2
                """, [exactGUID])
            guard !rows.isEmpty else { throw AppleError.notFound("message not found") }
            guard rows.count == 1 else {
                throw AppleError.validation("message guid matches multiple rows; use --message-rowid")
            }
            messagePredicate = "m.ROWID = ?2"
            bind = String(try requiredInt(rows[0], "rowid"))
        }
        let membership = """
            JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID AND typeof(cmj.chat_id) = 'integer'
            JOIN message m ON m.ROWID = cmj.message_id AND typeof(cmj.message_id) = 'integer'
            """
        let sql = ChatDB.exactMessageSelect(membershipJoin: membership, schema: schema, replyProof: replyProof) + """

        WHERE c.ROWID = ?1 AND \(messagePredicate)
        LIMIT 1
        """
        let rows = try reader.rows(sql, [String(chat.rowid), bind])
        if replyProof, rows.contains(where: { !strictReplyOwnership($0.values["is_from_me"]).known }) {
            throw AppleError.validation("reply message authorship is unavailable")
        }
        let targetRows = replyProof ? try rows.map { try Self.decodeReplyText($0, requireTextOrNull: true) } : rows
        let messages = try shapeExactMessages(rows: targetRows, schema: schema,
                                              includeNativeEditContext: includeNativeEditContext,
                                              includeNativeMentions: includeNativeMentions, forNativeAction: forNativeAction,
                                              includeAttachmentPaths: includeAttachmentPaths)
        guard let message = messages.first else {
            throw AppleError.notFound("message is not a member of the selected conversation")
        }
        return message
    }

    mutating func exactReplyTarget(chat selector: ExactChatSelector,
                                           message messageSelector: ExactMessageSelector,
                                           partIndex: Int? = nil,
                                           allowingNested: Bool = false, allowingGroupTarget: Bool = false) throws -> ExactReplyTarget {
        try exactReplyTargetWithMessage(chat: selector, message: messageSelector, partIndex: partIndex,
                                        allowingNested: allowingNested, allowingGroupTarget: allowingGroupTarget).target
    }

    mutating func exactReplyTargetWithMessage(chat selector: ExactChatSelector, message messageSelector: ExactMessageSelector,
                                              partIndex: Int?, allowingNested: Bool, allowingGroupTarget: Bool, requiringDirectIMessage: Bool = true) throws
        -> (target: ExactReplyTarget, message: ExactMessage) {
        let (chat, message) = try exactGet(chat: selector, message: messageSelector, forNativeAction: true, replyProof: true)
        guard message.selected_chat_rowid == chat.rowid else {
            throw AppleError.validation("reply target message is not in the selected conversation")
        }
        let strictTarget = try exactReplyTargetEvidence(chatRowid: chat.rowid, messageRowid: message.rowid,
                                                      allowingGroupTarget: allowingGroupTarget, requiringDirectIMessage: requiringDirectIMessage)
        guard try exactReplyGUIDRowid(strictTarget.chatGUID, in: .chat) == chat.rowid,
              try exactReplyGUIDRowid(strictTarget.messageGUID) == message.rowid else {
            throw AppleError.validation("reply GUIDs must identify the exact conversation and message")
        }
        let participants = try exactReplyParticipants(chatRowid: chat.rowid)
        guard strictTarget.isGroup || participants.count == 1 else {
            throw AppleError.validation("reply target direct conversation must have exactly one participant")
        }
        let isRoot = message.thread_originator.reason == "no-linkage"
        // Nested callers must bind this selected/root relationship through worker verification.
        guard allowingNested || (message.thread_originator.available && isRoot) else {
            throw AppleError.validation("reply target must be a root message")
        }
        guard message.thread_originator.available else {
            throw AppleError.validation("reply target thread relationship is unavailable")
        }
        let nativePart = try resolveExactReplyPart(message, requested: partIndex,
                                                   groupMessageGUID: strictTarget.isGroup ? strictTarget.messageGUID : nil)
        let partGUID = message.native_parts?.first(where: { $0.index == nativePart })?.attachment_guid
        let root: ExactReplyThreadRoot
        if isRoot {
            try validateNestedReplyMembership(chatRowid: chat.rowid, messageRowid: message.rowid,
                                              requiringUnlinkedRoot: true)
            root = ExactReplyThreadRoot(message_rowid: message.rowid, message_guid: strictTarget.messageGUID,
                                       native_part: nativePart, part_guid: partGUID, is_from_me: strictTarget.isFromMe, nestedPart: nil)
        } else {
            guard message.uniqueNativeActionPart(requested: nil) != nil,
                  message.thread_originator.reason == "available",
                  let rootGUID = message.thread_originator.message_guid,
                  let rootPart = message.thread_originator.native_part,
                  !rootGUID.utf8.elementsEqual(strictTarget.messageGUID.utf8) else {
                throw AppleError.validation("nested reply target relationship is unsupported")
            }
            try validateNestedReplyMembership(chatRowid: chat.rowid, messageRowid: message.rowid,
                                              requiringUnlinkedRoot: false)
            let rootRowid = try exactReplyGUIDRowid(rootGUID)
            guard rootRowid != message.rowid else {
                throw AppleError.validation("nested reply target cannot reference itself")
            }
            // Resolve exactly one ancestor, never recurse or search by message text.
            let (_, rootMessage) = try exactGet(chat: .rowid(chat.rowid), message: .rowid(rootRowid), forNativeAction: true, replyProof: true)
            let strictRoot = try exactReplyTargetEvidence(chatRowid: chat.rowid, messageRowid: rootRowid,
                                                          allowingGroupTarget: allowingGroupTarget, requiringDirectIMessage: requiringDirectIMessage)
            try validateNestedReplyMembership(chatRowid: chat.rowid, messageRowid: rootRowid,
                                              requiringUnlinkedRoot: true)
            guard strictRoot.messageGUID.utf8.elementsEqual(rootGUID.utf8),
                  strictRoot.chatGUID.utf8.elementsEqual(strictTarget.chatGUID.utf8),
                  rootMessage.thread_originator.available,
                  rootMessage.thread_originator.reason == "no-linkage",
                  let rootActionPart = rootMessage.uniqueNativeActionPart(requested: nil),
                  let evidence = NestedReplyRootPart(part: rootActionPart, text: rootMessage.textForActionPart(rootPart), body: rootMessage.body) else {
                throw AppleError.validation("nested reply target requires a unique single-part thread root")
            }
            let resolvedRootPart = try resolveExactReplyPart(rootMessage, requested: rootPart,
                                                            groupMessageGUID: strictTarget.isGroup ? rootGUID : nil)
            root = ExactReplyThreadRoot(message_rowid: rootRowid, message_guid: strictRoot.messageGUID,
                                       native_part: resolvedRootPart,
                                       part_guid: rootMessage.native_parts?.first(where: { $0.index == resolvedRootPart })?.attachment_guid,
                                       is_from_me: strictRoot.isFromMe, nestedPart: evidence)
        }
        let target = ExactReplyTarget(chat_rowid: chat.rowid,
                                chat_guid: strictTarget.chatGUID,
                                message_rowid: message.rowid,
                                message_guid: strictTarget.messageGUID,
                                native_part: nativePart,
                                part_guid: partGUID,
                                participants: participants, isGroup: strictTarget.isGroup,
                                is_from_me: strictTarget.isFromMe,
                                thread_root: root,
                                thread_originator: message.thread_originator)
        return (target, message)
    }

    func exactReplyGUIDRowid(_ guid: String, in table: MessagesNativeTargetLookup.GUIDTable = .message) throws -> Int64 {
        guard let rowid = try threadGUIDRowid(guid, in: table) else {
            throw AppleError.validation("reply \(table.rawValue) GUID must identify one exact row")
        }
        return rowid
    }

    private func validateNestedReplyMembership(chatRowid: Int64, messageRowid: Int64,
                                              requiringUnlinkedRoot: Bool, requiringIMessage: Bool = false) throws {
        try requireUnambiguousReplyMessageKey(messageRowid)
        // Keep malformed competing edges visible until their storage types are checked.
        let predicate = MessagesNativeTargetLookup.membershipPredicate(column: "cmj.message_id", id: messageRowid)
        let rows = try reader.rows("""
            SELECT cmj.chat_id AS join_chat_id, cmj.message_id AS join_message_id,
                   m.thread_originator_guid, m.thread_originator_part,
                   typeof(m.service)='text' AND CAST(m.service AS BLOB)=CAST('iMessage' AS BLOB) AS imessage
            FROM chat_message_join cmj
            LEFT JOIN message m ON m.ROWID = cmj.message_id
            WHERE \(predicate)
            LIMIT 2
            """, [String(messageRowid)])
        guard rows.count == 1,
              case .integer(let joinedChat)? = rows[0].values["join_chat_id"], joinedChat == chatRowid,
              case .integer(let joinedMessage)? = rows[0].values["join_message_id"], joinedMessage == messageRowid else {
            throw AppleError.validation("nested reply message must belong to exactly one conversation")
        }
        if requiringIMessage, rows[0].values["imessage"] != .integer(1) {
            throw AppleError.validation("The witness must be an iMessage belonging exclusively to the selected conversation.")
        }
        if requiringUnlinkedRoot {
            guard case .null? = rows[0].values["thread_originator_guid"],
                  case .null? = rows[0].values["thread_originator_part"] else {
                throw AppleError.validation("nested reply thread root must have absent native linkage")
            }
        }
    }

    func exactReplyHasNoAttachments(messageRowid: Int64, expectedText: String? = nil) throws -> Bool {
        guard try !threadBlobJoinIDs(table: "message_attachment_join", column: "message_id").contains(messageRowid) else { return false }
        let membership = MessagesNativeTargetLookup.membershipPredicate(column: "message_id", id: messageRowid)
        // A legacy NULL cache flag supplies no evidence either way. A positive
        // or malformed flag contradicts a text-only result even without a join.
        let rows = try reader.rows("""
            SELECT attributedBody AS archive FROM message WHERE message.ROWID=CAST(?1 AS INTEGER)
              AND (cache_has_attachments IS NULL OR
                   (typeof(cache_has_attachments)='integer' AND cache_has_attachments=0))
              AND NOT EXISTS (SELECT 1 FROM message_attachment_join WHERE \(membership))
            """, [String(messageRowid)])
        guard rows.count == 1 else { return false }
        switch rows[0].values["archive"] {
        case .null?: return expectedText == nil
        case .blob(let archive)?:
            let decoded = NativeMessageParts.decode(archive, requireExactText: true)
            guard let parts = decoded.nativeParts, decoded.nativePartsAvailable,
                  decoded.text?.unicodeScalars.contains("\u{fffc}") == false else { return false }
            if let expectedText {
                guard let text = decoded.text, text.utf8.elementsEqual(expectedText.utf8),
                      let part = decoded.uniqueActionPart(requested: nil) else { return false }
                return part.attachmentGUID == nil
            }
            return parts.allSatisfy { $0.attachmentGUID == nil }
        default: return false
        }
    }

    /// Verify the receipt's emitted identifiers and sole conversation in one database observation.
    func exactReplyResultBelongsToChat(messageRowid: Int64, guid: String, chatRowid: Int64) throws -> Bool {
        guard messageRowid > 0, chatRowid > 0, !guid.isEmpty, !guid.utf8.contains(0) else { return false }
        guard try !threadBlobJoinIDs(table: "chat_message_join", column: "message_id").contains(messageRowid) else { return false }
        let membership = MessagesNativeTargetLookup.membershipPredicate(column: "message_id", id: messageRowid)
        let rows = try reader.rows("""
            SELECT (
                SELECT count(*) = 1 AND min(id) = CAST(?1 AS INTEGER) AND min(kind) = 'text' AND min(imessage) = 1
                FROM (SELECT ROWID AS id, typeof(guid) AS kind,
                             typeof(service)='text' AND CAST(service AS BLOB)=CAST('iMessage' AS BLOB) AS imessage
                      FROM message
                      WHERE \(MessagesNativeTargetLookup.guidBytesPredicate(for: guid, parameter: 3)) LIMIT 2)
            ) AS exact_message, (
                SELECT count(*) = 1 AND min(exact_edge) = 1 FROM (
                    SELECT typeof(message_id) = 'integer' AND typeof(chat_id) = 'integer'
                        AND chat_id = CAST(?2 AS INTEGER) AS exact_edge
                    FROM chat_message_join WHERE \(membership) LIMIT 2
                )
            ) AS exclusive_membership
            """, [String(messageRowid), String(chatRowid), guid], trailingBlob: Data(guid.utf8))
        return rows.first?.values["exact_message"] == .integer(1)
            && rows.first?.values["exclusive_membership"] == .integer(1)
    }

    /// A concurrent outgoing row prevents attributing the observed reply to this command.
    func isSoleFreshOutgoingReply(_ rowid: Int64, after highwater: Int64) throws -> Bool {
        let rows = try reader.rows("""
            SELECT ROWID AS id FROM message
            WHERE ROWID > CAST(?1 AS INTEGER)
              AND (typeof(is_from_me) != 'integer' OR is_from_me != 0)
            ORDER BY ROWID LIMIT 2
            """, [String(highwater)])
        return rows.count == 1 && rows[0].values["id"] == .integer(rowid)
    }

    func requireExactReplySendSchema(includesFile: Bool) throws {
        _ = try requiredColumns("message", ["is_sent", "error", "cache_has_attachments"])
        if includesFile {
            _ = try requiredColumns("attachment", ["ROWID", "guid", "filename", "total_bytes"])
        }
    }

    func exactReplyHighwater(chatRowid: Int64, includesFile: Bool = false) throws -> Int64 {
        guard chatRowid > 0 else { throw AppleError.validation("chatRowid must be > 0") }
        try requireExactReplySendSchema(includesFile: includesFile)
        try validateExactReplyMembershipEvidence(chatRowid: chatRowid)
        // A previously stored message can acquire its chat membership after dispatch.
        let rows = try reader.rows("SELECT COALESCE(MAX(ROWID), 0) AS max_rowid FROM message")
        guard let row = rows.first, case .integer(let highwater)? = row.values["max_rowid"] else {
            throw AppleError.upstream("Messages database reply highwater query returned an invalid rowid")
        }
        return highwater
    }

    mutating func exactReplyRows(chatRowid: Int64, afterHighwater: Int64) throws -> ExactReplyRowScan {
        guard chatRowid > 0 else { throw AppleError.validation("chatRowid must be > 0") }
        guard afterHighwater >= 0 else { throw AppleError.validation("afterHighwater must be >= 0") }
        try validateExactReplyMembershipEvidence(chatRowid: chatRowid)
        let schema = try requireExactReadSchema()
        let originatorSelect = schema.threadOriginatorColumnsAvailable
            ? [Self.replyTextColumn("thread_originator_guid", as: "thread_originator_guid"),
               Self.replyTextColumn("thread_originator_part", as: "thread_originator_part")].joined(separator: ", ")
            : "NULL AS thread_originator_guid, NULL AS thread_originator_part"
        // Read status in the same scan as the reply identity and body. A malformed
        // value can be arbitrarily large, so only project stored integers.
        let sendStatus = schema.messageColumns.isSuperset(of: ["is_sent", "error"])
            ? "CASE WHEN typeof(m.is_sent)='integer' THEN m.is_sent END AS is_sent, "
                + "CASE WHEN typeof(m.error)='integer' THEN m.error END AS error"
            : "NULL AS is_sent, NULL AS error"
        let rows = try reader.rows("""
            SELECT m.ROWID AS rowid, \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding,
                   \(Self.replyTextColumn("guid", as: "message_guid")), \(Self.replyTextColumn("text", as: "text")),
                   m.attributedBody AS attributedBody, m.is_from_me AS is_from_me,
                   \(sendStatus), \(originatorSelect), cmj.chat_id AS join_chat_id,
                   cmj.message_id AS join_message_id, c.ROWID AS selected_chat_rowid
            FROM chat_message_join cmj
            JOIN chat c ON c.ROWID = cmj.chat_id
            JOIN message m ON m.ROWID = cmj.message_id
            WHERE c.ROWID = ?1 AND m.ROWID > CAST(?2 AS INTEGER)
            ORDER BY m.ROWID ASC
            LIMIT \(ExactReplyRowScan.rowLimit)
            """, [String(chatRowid), String(afterHighwater)])
        let shaped = try shapeExactReplyRows(rows, chatRowid: chatRowid, schema: schema)
        return ExactReplyRowScan(chat_rowid: chatRowid,
                                 after_highwater: afterHighwater,
                                 row_limit: ExactReplyRowScan.rowLimit,
                                 rows_examined: shaped.count,
                                 overflow: shaped.count >= ExactReplyRowScan.rowLimit,
                                 rows: shaped)
    }

    private enum ReplyProofParent { case requested, threadRoot }

    private static func replyProofParent(target: ExactReplyTarget, parent: ReplyProofParent) -> (guid: String, part: Int) {
        switch parent {
        case .requested: return (target.message_guid, target.native_part)
        case .threadRoot: return (target.thread_root.message_guid, target.thread_root.native_part)
        }
    }

    // Thread-root metadata does not identify the immediate parent. This separate
    // proof requires an already-bound nested target and refuses concurrent sends.
    private static func replyThreadRootUncertainty(scan: ExactReplyRowScan, target: ExactReplyTarget,
                                                   parent: ReplyProofParent) -> String? {
        guard parent == .threadRoot else { return nil }
        let root = target.thread_root
        let originator = target.thread_originator
        guard target.message_rowid > 0, root.message_rowid > 0, root.message_rowid != target.message_rowid,
              !target.message_guid.isEmpty, !root.message_guid.isEmpty,
              !root.message_guid.utf8.elementsEqual(target.message_guid.utf8),
              target.native_part >= 0, root.native_part >= 0,
              originator.available, originator.reason == "available", originator.raw_part != nil,
              let guid = originator.message_guid, guid.utf8.elementsEqual(root.message_guid.utf8),
              originator.native_part == root.native_part else { return "thread-root-target-unavailable" }
        guard scan.chat_rowid == target.chat_rowid, scan.after_highwater >= 0,
              scan.row_limit == ExactReplyRowScan.rowLimit, scan.rows_examined == scan.rows.count else {
            return "thread-root-scan-mismatch"
        }
        if scan.overflow { return "row-limit-exceeded" }
        var outgoing = 0
        for row in scan.rows {
            guard row.ownershipKnown else { return "unknown-ownership" }
            guard row.is_from_me else { continue }
            outgoing += 1
            if outgoing > 1 { return "multiple-fresh-outgoing" }
        }
        return nil
    }

    static func judgeExactReplyThreadRootCorrespondence(scan: ExactReplyRowScan,
                                                        target: ExactReplyTarget,
                                                        expectedText: String) throws -> ExactReplyCorrespondence {
        try judgeExactReplyCorrespondence(scan: scan, target: target, expectedText: expectedText, parent: .threadRoot)
    }

    static func judgeExactReplyCorrespondence(scan: ExactReplyRowScan,
                                                     target: ExactReplyTarget,
                                                     expectedText: String) throws -> ExactReplyCorrespondence {
        try judgeExactReplyCorrespondence(scan: scan, target: target, expectedText: expectedText, parent: .requested)
    }

    private static func judgeExactReplyCorrespondence(scan: ExactReplyRowScan, target: ExactReplyTarget,
                                                       expectedText: String, parent: ReplyProofParent) throws -> ExactReplyCorrespondence {
        if let reason = replyThreadRootUncertainty(scan: scan, target: target, parent: parent) {
            return replyUncertain(reason)
        }
        let nativeParent = replyProofParent(target: target, parent: parent)
        if scan.overflow {
            return replyUncertain("row-limit-exceeded")
        }
        var matches: [ExactReplyRow] = []
        for row in scan.rows {
            guard row.ownershipKnown else { return replyUncertain("unknown-ownership") }
            guard row.is_from_me else { continue }
            guard row.bodyKnown else { return replyUncertain("unknown-outgoing-body") }
            guard let body = row.body, body.utf8.elementsEqual(expectedText.utf8) else { continue }
            guard row.rowid > scan.after_highwater, row.rowid > 0 else {
                return replyUncertain("matching-row-malformed")
            }
            guard row.selected_chat_rowid == target.chat_rowid else {
                return replyUncertain("matching-row-wrong-chat")
            }
            guard !row.messageGUIDMalformed, let guid = row.message_guid, !guid.isEmpty else {
                return replyUncertain("matching-row-missing-guid")
            }
            let originator = row.thread_originator
            guard originator.available else {
                switch originator.reason {
                case "partial" where originator.message_guid == nil:
                    return replyUncertain("matching-row-missing-parent-guid")
                case "partial" where originator.raw_part == nil:
                    return replyUncertain("matching-row-missing-parent-part")
                case "malformed", "unsupported-part-marker":
                    return replyUncertain("matching-row-malformed-parent")
                default:
                    return replyUncertain("matching-row-malformed-parent")
                }
            }
            guard originator.reason == "available",
                  let parentGUID = originator.message_guid,
                  parentGUID.utf8.elementsEqual(nativeParent.guid.utf8),
                  originator.native_part == nativeParent.part else {
                return replyUncertain("matching-row-wrong-parent")
            }
            matches.append(row)
        }
        guard let match = matches.first else {
            return ExactReplyCorrespondence(status: "waiting", reason: nil, message_rowid: nil,
                                            message_guid: nil, parent_message_guid: nil, parent_native_part: nil)
        }
        guard matches.count == 1 else {
            return replyUncertain("duplicate-matching-replies")
        }
        switch match.sendState {
        case .sent: break
        case .pending:
            return ExactReplyCorrespondence(status: "waiting", reason: nil, message_rowid: nil,
                                            message_guid: nil, parent_message_guid: nil, parent_native_part: nil)
        case .uncertain(let reason): return replyUncertain(reason)
        }
        return ExactReplyCorrespondence(status: "verified", reason: nil, message_rowid: match.rowid,
                                        message_guid: match.message_guid,
                                        parent_message_guid: match.thread_originator.message_guid,
                                        parent_native_part: match.thread_originator.native_part)
    }


    mutating func exactReplyThreadRootAttachmentCorrespondence(chatRowid: Int64, afterHighwater: Int64,
                                                     target: ExactReplyTarget,
                                                     expectedAttachmentSHA256: String,
                                                     expectedAttachmentSize: Int,
                                                     checkpoint: () throws -> Void = {}) throws -> ExactReplyAttachmentCorrespondence {
        try checkpoint()
        let scan = try exactReplyRows(chatRowid: chatRowid, afterHighwater: afterHighwater)
        return try exactReplyThreadRootAttachmentCorrespondence(scan: scan, target: target,
                                                   expectedAttachmentSHA256: expectedAttachmentSHA256,
                                                   expectedAttachmentSize: expectedAttachmentSize, checkpoint: checkpoint)
    }

    mutating func exactReplyThreadRootAttachmentCorrespondence(scan: ExactReplyRowScan, target: ExactReplyTarget,
                                                     expectedAttachmentSHA256: String,
                                                     expectedAttachmentSize: Int,
                                                     checkpoint: () throws -> Void = {}) throws -> ExactReplyAttachmentCorrespondence {
        try exactReplyAttachmentCorrespondence(scan: scan, target: target,
                                               expectedAttachmentSHA256: expectedAttachmentSHA256,
                                               expectedAttachmentSize: expectedAttachmentSize, parent: .threadRoot, checkpoint: checkpoint)
    }

    mutating func exactReplyAttachmentCorrespondence(chatRowid: Int64, afterHighwater: Int64,
                                                     target: ExactReplyTarget,
                                                     expectedAttachmentSHA256: String,
                                                     expectedAttachmentSize: Int,
                                                     checkpoint: () throws -> Void = {}) throws -> ExactReplyAttachmentCorrespondence {
        try checkpoint()
        let scan = try exactReplyRows(chatRowid: chatRowid, afterHighwater: afterHighwater)
        return try exactReplyAttachmentCorrespondence(scan: scan, target: target,
                                                   expectedAttachmentSHA256: expectedAttachmentSHA256,
                                                   expectedAttachmentSize: expectedAttachmentSize, checkpoint: checkpoint)
    }

    mutating func exactReplyAttachmentCorrespondence(scan: ExactReplyRowScan, target: ExactReplyTarget,
                                                     expectedAttachmentSHA256: String,
                                                     expectedAttachmentSize: Int,
                                                     checkpoint: () throws -> Void = {}) throws -> ExactReplyAttachmentCorrespondence {
        try exactReplyAttachmentCorrespondence(scan: scan, target: target,
                                               expectedAttachmentSHA256: expectedAttachmentSHA256,
                                               expectedAttachmentSize: expectedAttachmentSize, parent: .requested, checkpoint: checkpoint)
    }

    private mutating func exactReplyAttachmentCorrespondence(scan: ExactReplyRowScan, target: ExactReplyTarget,
                                                              expectedAttachmentSHA256: String,
                                                              expectedAttachmentSize: Int,
                                                              parent: ReplyProofParent,
                                                              checkpoint: () throws -> Void) throws -> ExactReplyAttachmentCorrespondence {
        try checkpoint()
        guard expectedAttachmentSHA256.hasPrefix("sha256:"), expectedAttachmentSHA256.utf8.count == 71,
              expectedAttachmentSize >= 1, expectedAttachmentSize <= AttachmentSource.maxBytes else {
            throw AppleError.validation("expected attachment proof is malformed")
        }
        if let reason = Self.replyThreadRootUncertainty(scan: scan, target: target, parent: parent) {
            return attachmentReplyUncertain(reason)
        }
        let nativeParent = Self.replyProofParent(target: target, parent: parent)
        if scan.overflow { return attachmentReplyUncertain("row-limit-exceeded") }
        var matches: [ExactReplyRow] = []
        for row in scan.rows {
            guard row.ownershipKnown else { return attachmentReplyUncertain("unknown-ownership") }
            guard row.is_from_me else { continue }
            guard row.bodyKnown else { return attachmentReplyUncertain("unknown-outgoing-body") }
            guard row.rowid > scan.after_highwater, row.rowid > 0 else { return attachmentReplyUncertain("matching-row-malformed") }
            guard row.selected_chat_rowid == target.chat_rowid else { return attachmentReplyUncertain("matching-row-wrong-chat") }
            guard Self.attachmentReplyBodyIsEmptyOrMarker(row.body) else { continue }
            guard !row.messageGUIDMalformed, let guid = row.message_guid, !guid.isEmpty else {
                return attachmentReplyUncertain("matching-row-missing-guid")
            }
            let originator = row.thread_originator
            guard originator.available, originator.reason == "available",
                  let parentGUID = originator.message_guid,
                  parentGUID.utf8.elementsEqual(nativeParent.guid.utf8),
                  originator.native_part == nativeParent.part else {
                return attachmentReplyUncertain("matching-row-wrong-parent")
            }
            _ = guid
            matches.append(row)
        }
        guard let match = matches.first else {
            return ExactReplyAttachmentCorrespondence(status: "waiting", reason: nil, message_rowid: nil, message_guid: nil,
                                                     parent_message_guid: nil, parent_native_part: nil,
                                                     attachment_rowid: nil, attachment_guid: nil, attachment_filename: nil,
                                                     attachment_sha256: nil, attachment_size: nil)
        }
        guard matches.count == 1 else { return attachmentReplyUncertain("duplicate-matching-replies") }
        switch try attachmentReplySendState(match) {
        case .sent: break
        case .pending:
            return ExactReplyAttachmentCorrespondence(status: "waiting", reason: nil, message_rowid: nil, message_guid: nil,
                                                     parent_message_guid: nil, parent_native_part: nil,
                                                     attachment_rowid: nil, attachment_guid: nil, attachment_filename: nil,
                                                     attachment_sha256: nil, attachment_size: nil)
        case .uncertain(let reason): return attachmentReplyUncertain(reason)
        }
        try checkpoint()
        let attachment = try exactSingleAttachmentJoin(forMessageRowid: match.rowid)
        switch attachment {
        case .uncertain(let reason): return attachmentReplyUncertain(reason)
        case .waiting: return ExactReplyAttachmentCorrespondence(status: "waiting", reason: nil, message_rowid: nil, message_guid: nil,
                                                                 parent_message_guid: nil, parent_native_part: nil,
                                                                 attachment_rowid: nil, attachment_guid: nil, attachment_filename: nil,
                                                                 attachment_sha256: nil, attachment_size: nil)
        case .row(let row):
            guard row.totalBytes == expectedAttachmentSize else { return attachmentReplyUncertain("attachment-content-mismatch") }
            guard try replyArchiveMatchesFile(messageID: match.rowid, fileGUID: row.attachmentGUID) else {
                return attachmentReplyUncertain("attachment-archive-mismatch")
            }
            let proof = try verifyAttachmentFile(filename: row.filename, expectedSHA256: expectedAttachmentSHA256,
                                                 expectedSize: expectedAttachmentSize, checkpoint: checkpoint)
            switch proof {
            case .verified(let digest, let size):
                return ExactReplyAttachmentCorrespondence(status: "verified", reason: nil,
                                                         message_rowid: match.rowid, message_guid: match.message_guid,
                                                         parent_message_guid: match.thread_originator.message_guid,
                                                         parent_native_part: match.thread_originator.native_part,
                                                         attachment_rowid: row.attachmentRowid, attachment_guid: row.attachmentGUID,
                                                         attachment_filename: row.filename,
                                                         attachment_sha256: digest, attachment_size: size)
            case .uncertain(let reason):
                return attachmentReplyUncertain(reason)
            }
        }
    }

    enum ReplySendState {
        case sent
        case pending
        case uncertain(String)
    }

    private func attachmentReplySendState(_ candidate: ExactReplyRow) throws -> ReplySendState {
        let columns = try requiredColumns("message", ["ROWID"])
        guard columns.isSuperset(of: ["error", "is_sent"]) else {
            return .uncertain("matching-row-send-state-unavailable")
        }
        let rows = try reader.rows("""
            SELECT guid, is_from_me, thread_originator_guid, thread_originator_part, error, is_sent
            FROM message WHERE ROWID = CAST(?1 AS INTEGER) LIMIT 2
            """, [String(candidate.rowid)])
        guard rows.count == 1, let row = rows.first,
              case .text(let guid)? = row.values["guid"], guid == candidate.message_guid,
              case .integer(1)? = row.values["is_from_me"],
              case .text(let parent)? = row.values["thread_originator_guid"], parent == candidate.thread_originator.message_guid,
              case .text(let part)? = row.values["thread_originator_part"], part == candidate.thread_originator.raw_part else {
            return .uncertain("matching-row-send-state-unavailable")
        }
        return Self.replySendState(row)
    }

    private static func replySendState(_ row: SQLiteReader.Row) -> ReplySendState {
        guard case .integer(let error)? = row.values["error"] else {
            return .uncertain("matching-row-send-state-unavailable")
        }
        guard error == 0 else { return .uncertain("matching-row-send-failed") }
        guard case .integer(let sent)? = row.values["is_sent"], sent == 0 || sent == 1 else {
            return .uncertain("matching-row-send-state-unavailable")
        }
        return sent == 1 ? .sent : .pending
    }

    private static func attachmentReplyBodyIsEmptyOrMarker(_ body: String?) -> Bool {
        guard let body else { return true }
        return body.isEmpty || body == "\u{fffc}" || body == "\u{fffc}\n"
    }

    private func replyArchiveMatchesFile(messageID: Int64, fileGUID: String) throws -> Bool {
        let rows = try reader.rows("SELECT attributedBody AS archive FROM message WHERE ROWID=CAST(?1 AS INTEGER)", [String(messageID)])
        guard rows.count == 1 else { return false }
        switch rows[0].values["archive"] {
        case .blob(let data)?:
            let decoded = NativeMessageParts.decode(data, requireExactText: true)
            guard let text = decoded.text, !text.isEmpty, Self.attachmentReplyBodyIsEmptyOrMarker(text),
                  let part = decoded.uniqueActionPart(requested: nil), let guid = part.attachmentGUID else { return false }
            return guid.utf8.elementsEqual(fileGUID.utf8)
        default: return false
        }
    }

    private struct ExactReplyAttachmentJoinRow {
        let attachmentRowid: Int64
        let attachmentGUID: String
        let filename: String
        let totalBytes: Int
    }

    private enum ExactReplyAttachmentJoinResult {
        case waiting
        case uncertain(String)
        case row(ExactReplyAttachmentJoinRow)
    }

    private func exactSingleAttachmentJoin(forMessageRowid messageRowid: Int64) throws -> ExactReplyAttachmentJoinResult {
        _ = try requiredColumns("message_attachment_join", ["message_id", "attachment_id"])
        let membership = MessagesNativeTargetLookup.membershipPredicate(column: "message_id", id: messageRowid)
        guard try !threadBlobJoinIDs(table: "message_attachment_join", column: "message_id").contains(messageRowid) else {
            return .uncertain("malformed-attachment-join")
        }
        let joinRows = try reader.rows("""
            SELECT message_id, attachment_id
            FROM message_attachment_join
            WHERE \(membership)
            ORDER BY attachment_id
            LIMIT 2
            """, [String(messageRowid)])
        guard let join = joinRows.first else { return .waiting }
        guard joinRows.count == 1 else { return .uncertain("duplicate-attachment-joins") }
        guard case .integer(let joinMessage)? = join.values["message_id"], joinMessage == messageRowid,
              case .integer(let attachmentRowid)? = join.values["attachment_id"], attachmentRowid > 0 else {
            return .uncertain("malformed-attachment-join")
        }
        _ = try requiredColumns("attachment", ["ROWID", "guid", "filename", "total_bytes"])
        let rows = try reader.rows("""
            SELECT ROWID AS attachment_rowid, \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS encoding,
                   CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS attachment_guid,
                   CASE WHEN typeof(filename)='text' THEN CAST(filename AS BLOB) END AS attachment_filename, total_bytes
            FROM attachment
            WHERE ROWID = CAST(?1 AS INTEGER)
            LIMIT 2
            """, [String(attachmentRowid)])
        guard let row = rows.first, rows.count == 1,
              case .integer(let storedRowid)? = row.values["attachment_rowid"], storedRowid == attachmentRowid else {
            return .uncertain("malformed-attachment-join")
        }
        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["encoding"])
        guard let guid = try? encoding.exactText(row.values["attachment_guid"]), !guid.isEmpty,
              let filename = try? encoding.exactText(row.values["attachment_filename"]), !filename.isEmpty,
              case .integer(let totalBytesRaw)? = row.values["total_bytes"], totalBytesRaw >= 1, totalBytesRaw <= Int64(AttachmentSource.maxBytes) else {
            return .uncertain("malformed-attachment-row")
        }
        let possibleOwners = try threadBlobJoinIDs(table: "message_attachment_join", column: "attachment_id")
        do {
            guard try replyAttachmentHasUniqueOwner(guid: guid, attachmentID: attachmentRowid, messageID: messageRowid,
                                                    ownersByAttachment: possibleOwners) else {
                return .uncertain("ambiguous-attachment-ownership")
            }
        } catch let error as AppleError where error.type == AppleErrorType.validation {
            return .uncertain("ambiguous-attachment-ownership")
        }
        return .row(ExactReplyAttachmentJoinRow(attachmentRowid: attachmentRowid, attachmentGUID: guid,
                                               filename: filename, totalBytes: Int(totalBytesRaw)))
    }

    private enum AttachmentContentProof {
        case verified(String, Int)
        case uncertain(String)
    }

    private func verifyAttachmentFile(filename raw: String, expectedSHA256: String, expectedSize: Int,
                                      checkpoint: () throws -> Void) throws -> AttachmentContentProof {
        try checkpoint()
        guard let path = attachmentPathUnderMessagesRoot(raw),
              let fd = withAttachmentParentNoFollow(path, { parent, name -> Int32? in
                  let file = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                  return file >= 0 ? file : nil
              }) else { return .uncertain("unsafe-attachment-path") }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              before.st_uid == getuid(),
              before.st_size == expectedSize else { return .uncertain("attachment-content-mismatch") }
        var digest = SHA256()
        var total = 0
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        while total <= AttachmentSource.maxBytes {
            try checkpoint()
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            total += chunk.count
            guard total <= AttachmentSource.maxBytes else { return .uncertain("attachment-content-mismatch") }
            digest.update(data: chunk)
        }
        try checkpoint()
        // A renamed parent leaves the open file and its timestamps unchanged.
        // Resolve the stored name again while the hashed inode is still pinned.
        guard let finalPath = attachmentPathUnderMessagesRoot(raw),
              let after = withAttachmentParentNoFollow(finalPath, { parent, name -> stat? in
                  var current = stat()
                  guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
                  return current
              }) else { return .uncertain("unsafe-attachment-path") }
        guard before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, before.st_mode == after.st_mode,
              before.st_uid == after.st_uid,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              total == expectedSize else { return .uncertain("attachment-content-mismatch") }
        let found = "sha256:" + digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard found == expectedSHA256 else { return .uncertain("attachment-content-mismatch") }
        return .verified(found, total)
    }

    private func attachmentPathUnderMessagesRoot(_ raw: String) -> String? {
        guard !raw.unicodeScalars.contains(where: { $0.value == 0 || $0.value < 0x20 || $0.value == 0x7f }) else { return nil }
        let home = Self.canonicalPath(Self.realpath(homeDirectoryForTilde) ?? URL(fileURLWithPath: homeDirectoryForTilde, isDirectory: true).standardizedFileURL.path)
        let root = home + "/Library/Messages/Attachments"
        let displayRoot = URL(fileURLWithPath: homeDirectoryForTilde, isDirectory: true)
            .appendingPathComponent("Library/Messages/Attachments", isDirectory: true)
            .standardizedFileURL.path
        let canonicalDisplayRoot = Self.canonicalPath(displayRoot)
        let prefixes = ["~/Library/Messages/Attachments/", root + "/", displayRoot + "/", canonicalDisplayRoot + "/"]
        guard let prefix = prefixes.first(where: { raw.utf8.starts(with: $0.utf8) }) else { return nil }
        let suffix = raw.utf8.dropFirst(prefix.utf8.count)
        let components = suffix.split(separator: 0x2f, omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }),
              !suffix.isEmpty else { return nil }
        return root + "/" + String(decoding: suffix, as: UTF8.self)
    }

    private static func realpath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func canonicalPath(_ path: String) -> String {
        path.utf8.starts(with: "/var/".utf8) ? "/private" + path : path
    }

    private func withAttachmentParentNoFollow<T>(_ absolutePath: String,
                                                 _ inspect: (Int32, String) -> T?) -> T? {
        let components = absolutePath.unicodeScalars.split(separator: "/").map(String.init)
        guard let leaf = components.last, !components.contains("."), !components.contains("..") else { return nil }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open("/", flags)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        for component in components.dropLast() {
            let next = openat(parent, component, flags)
            guard next >= 0 else { return nil }
            close(parent)
            parent = next
        }
        return inspect(parent, leaf)
    }

    private func attachmentReplyUncertain(_ reason: String) -> ExactReplyAttachmentCorrespondence {
        ExactReplyAttachmentCorrespondence(status: "uncertain", reason: reason, message_rowid: nil, message_guid: nil,
                                          parent_message_guid: nil, parent_native_part: nil,
                                          attachment_rowid: nil, attachment_guid: nil, attachment_filename: nil,
                                          attachment_sha256: nil, attachment_size: nil)
    }

    public mutating func exactReactionInspect(chat selector: ExactChatSelector,
                                              message messageSelector: ExactMessageSelector,
                                              partIndex: Int? = nil,
                                              rowLimit: Int = 512) throws -> ExactReactionInspect {
        guard (1...10_000).contains(rowLimit) else {
            throw AppleError.validation("rowLimit must be between 1 and 10000")
        }
        // The shared legacy binder uses C-string lengths. Refuse unsafe selectors
        // before exactGet so an embedded NUL cannot resolve a different GUID.
        if case .guid(let guid) = selector, !safeReactionTargetGUID(guid) {
            throw AppleError.validation("reaction chat GUID is empty or contains unsafe controls")
        }
        if case .guid(let guid) = messageSelector, !safeReactionTargetGUID(guid) {
            throw AppleError.validation("reaction message GUID is empty or contains unsafe controls")
        }
        let (chat, message) = try exactGet(chat: selector, message: messageSelector, forNativeAction: true)
        let chatTarget = ExactReactionChatTarget(rowid: chat.rowid, guid: chat.guid)
        let messageTarget = ExactReactionMessageTarget(rowid: message.rowid, guid: message.message_guid)
        var unknownReasons: [String] = []
        // ROWID selection bypasses selector validation; the stored identity still
        // has to be safe before either an outgoing state or mutation is authoritative.
        let chatGUIDSafe = chat.guid.map(safeReactionTargetGUID) ?? false
        if !chatGUIDSafe {
            unknownReasons.append(chat.guid == nil ? "missing-target-chat-guid" : "unsafe-target-chat-guid")
        }
        let chatGUIDUnique: Bool
        if chatGUIDSafe, let guid = chat.guid {
            chatGUIDUnique = try chatGUIDIdentifiesSelectedChat(guid, chatRowid: chat.rowid)
            if !chatGUIDUnique { unknownReasons.append("target-chat-guid-not-globally-unique") }
        } else {
            chatGUIDUnique = false
        }

        let reactionSchema = try reactionColumns()
        guard reactionSchema.available else {
            unknownReasons.append(contentsOf: reactionSchema.missing.map { "missing-reaction-column:\($0)" })
            return ExactReactionInspect(
                status: "unavailable",
                chat: chatTarget,
                message: messageTarget,
                target: ExactReactionTarget(chat_rowid: chat.rowid, chat_guid: chat.guid,
                                            message_rowid: message.rowid, message_guid: message.message_guid,
                                            part_index: nil, mutation_eligible: false),
                current_outgoing: ExactCurrentOutgoingReaction(status: "unknown", key: nil, reaction: nil),
                reactions_by_author: [],
                evidence: ExactReactionEvidence(row_limit: rowLimit, rows_examined: 0,
                                                rows_capped: false, unknown_reasons: unknownReasons)
            )
        }

        let provenPart = try resolveExactReactionPart(message, requested: partIndex, unknownReasons: &unknownReasons)
        guard let messageGUID = message.message_guid, safeReactionTargetGUID(messageGUID) else {
            unknownReasons.append(message.message_guid == nil ? "missing-target-guid" : "unsafe-target-guid")
            return ExactReactionInspect(
                status: message.message_guid == nil ? "unavailable" : "ambiguous",
                chat: chatTarget,
                message: messageTarget,
                target: ExactReactionTarget(chat_rowid: chat.rowid, chat_guid: chat.guid,
                                            message_rowid: message.rowid, message_guid: message.message_guid,
                                            part_index: provenPart, mutation_eligible: false),
                current_outgoing: ExactCurrentOutgoingReaction(status: "unknown", key: nil, reaction: nil),
                reactions_by_author: [],
                evidence: ExactReactionEvidence(row_limit: rowLimit, rows_examined: 0,
                                                rows_capped: false, unknown_reasons: unknownReasons)
            )
        }

        let aliases = Self.reactionAliases(messageGUID: messageGUID, parts: reactionAliasParts(message, selected: provenPart))
        let rows = try reactionRows(chatRowid: chat.rowid, aliases: aliases.all, rowLimit: rowLimit,
                                    hasCustomEmoji: reactionSchema.hasCustomEmoji)
        var capped = false
        let visibleRows: [SQLiteReader.Row]
        if rows.count > rowLimit {
            capped = true
            unknownReasons.append("reaction-row-limit-exceeded")
            visibleRows = Array(rows.prefix(rowLimit))
        } else {
            visibleRows = rows
        }

        let guidUnique = try messageGUIDIsGloballyUnique(messageGUID)
        if !guidUnique { unknownReasons.append("target-guid-not-globally-unique") }
        let aliasOwnershipUnique = try reactionAliasesHaveSingleOwner(aliases.all, messageRowid: message.rowid)
        if !aliasOwnershipUnique { unknownReasons.append("ambiguous-reaction-alias-ownership") }
        let membership = try exactSingleChatMembership(messageRowid: message.rowid, chatRowid: chat.rowid)
        if membership.capped {
            unknownReasons.append("target-chat-membership-limit-exceeded")
        } else if !membership.single {
            unknownReasons.append("target-message-not-distinct-single-chat-member")
        }
        let malformedEventMembership = visibleRows.contains { $0.values["exact_keys"] != .integer(1) }
        if malformedEventMembership { unknownReasons.append("invalid-reaction-event-membership") }
        let malformedEventReference = visibleRows.contains { $0.values["reference_is_text"] == .integer(0) }
        if malformedEventReference { unknownReasons.append("invalid-reaction-event-reference") }
        let targetUncertain = malformedEventReference || malformedEventMembership || !chatGUIDSafe || !chatGUIDUnique || !guidUnique || !aliasOwnershipUnique || !membership.single || membership.capped
            || provenPart == nil || capped
        let authorStates = foldReactions(rows: visibleRows, selectedAliases: aliases.selected,
                                         bareAliases: aliases.bare, targetUncertain: targetUncertain,
                                         hasCustomEmoji: reactionSchema.hasCustomEmoji,
                                         unknownReasons: &unknownReasons)
        if provenPart == nil {
            unknownReasons.append("unknown-part")
        }
        let currentOutgoing: ExactCurrentOutgoingReaction
        if targetUncertain || authorStates.contains(where: { $0.author.kind == "unknown" || ($0.author.kind == "self" && $0.status == "unknown") }) {
            currentOutgoing = ExactCurrentOutgoingReaction(status: "unknown", key: nil, reaction: nil)
        } else if let mine = authorStates.first(where: { $0.author.kind == "self" })?.current {
            currentOutgoing = ExactCurrentOutgoingReaction(status: "present", key: mine.key, reaction: mine)
        } else {
            currentOutgoing = ExactCurrentOutgoingReaction(status: "absent", key: nil, reaction: nil)
        }

        let mutationEligible = chatGUIDSafe
            && chatGUIDUnique
            && guidUnique
            && aliasOwnershipUnique
            && membership.single
            && !membership.capped
            && provenPart != nil
            && !capped
            && currentOutgoing.status != "unknown"
            && unknownReasons.isEmpty
        let status = unknownReasons.isEmpty ? "ok" : "ambiguous"

        return ExactReactionInspect(
            status: status,
            chat: chatTarget,
            message: messageTarget,
            target: ExactReactionTarget(chat_rowid: chat.rowid, chat_guid: chat.guid,
                                        message_rowid: message.rowid, message_guid: message.message_guid,
                                        part_index: provenPart, mutation_eligible: mutationEligible),
            current_outgoing: currentOutgoing,
            reactions_by_author: authorStates,
            evidence: ExactReactionEvidence(row_limit: rowLimit, rows_examined: visibleRows.count,
                                            rows_capped: capped,
                                            unknown_reasons: Array(Set(unknownReasons)).sorted())
        )
    }

    public func exactParticipantHandles(chatRowid: Int64) throws -> [String] {
        _ = try requiredColumns("chat_handle_join", ["chat_id", "handle_id"])
        _ = try requiredColumns("handle", ["ROWID", "id"])
        let rows = try reader.rows("""
            SELECT chj.chat_id AS join_chat_rowid, chj.handle_id AS handle_rowid, h.id AS handle
            FROM chat_handle_join chj
            LEFT JOIN handle h ON h.ROWID = chj.handle_id
            WHERE chj.chat_id = CAST(?1 AS INTEGER)
            ORDER BY chj.handle_id
            LIMIT 10001
            """, [String(chatRowid)])
        guard !rows.isEmpty, rows.count <= 10_000 else {
            throw AppleError.upstream("Messages database chat participants are missing or exceed the inspection limit")
        }
        var handles: [String] = []
        for row in rows {
            guard case .integer(let joinedChatRowid)? = row.values["join_chat_rowid"],
                  joinedChatRowid == chatRowid else {
                throw AppleError.upstream("Messages database chat participant references an invalid chat id")
            }
            guard case .integer(let handleRowid)? = row.values["handle_rowid"], handleRowid > 0 else {
                throw AppleError.upstream("Messages database returned a chat participant without a handle id")
            }
            guard case .text(let handle)? = row.values["handle"], !handle.isEmpty else {
                throw AppleError.upstream("Messages database chat participant references a missing or unknown handle")
            }
            handles.append(handle)
        }
        return handles
    }

    struct GroupCandidate: Encodable {
        let chat_rowid: Int64
        let chat_guid: String?
        let display_name: String?
        let participants: [String]
        let last_activity: Date?
    }

    /// Resolve the roster before consulting history. Only matching groups need a recency lookup.
    func groupCandidates(guid: String?, name: String?, handles: [String]) throws -> [GroupCandidate] {
        _ = try requiredColumns("chat", ["ROWID", "guid", "display_name", "style", "service_name"])
        _ = try requiredColumns("handle", ["ROWID", "id"])
        _ = try requiredColumns("message", ["ROWID", "date"])
        _ = try requiredColumns("chat_message_join", ["chat_id", "message_id"])
        _ = try requiredColumns("chat_handle_join", ["chat_id", "handle_id"])
        let filter = guid == nil ? "" : " AND " + Self.exactSelectorGUIDPredicate
        let rows = try reader.rows("""
            SELECT ROWID AS chat_id, guid,
                   \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding,
                   CASE WHEN typeof(display_name)='text' THEN CAST(display_name AS BLOB) END AS name_bytes
            FROM chat
            WHERE typeof(style)='integer' AND style=43 AND service_name='iMessage' COLLATE BINARY\(filter)
            ORDER BY ROWID
            """, guid.map { [$0] } ?? [])
        let selected = try rows.compactMap { row -> (id: Int64, guid: String?, displayName: String?)? in
            let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["text_encoding"])
            let displayName = try? encoding.exactText(row.values["name_bytes"])
            if let name, displayName?.caseInsensitiveCompare(name) != .orderedSame { return nil }
            return (try requiredPositiveRowid(row, "chat_id"), row.text("guid"), displayName)
        }
        let ids = selected.map(\.id)
        let byChat = handles.isEmpty ? [:] : try exactChatParticipants(chatIds: ids)
        func matches(_ roster: [String]) -> Bool {
            handles.count == roster.count && handles.allSatisfy { handle in
                roster.filter { Send.isAllowlisted($0, among: [handle]) }.count == 1
            }
        }
        var candidates: [(group: GroupCandidate, seconds: Int64, nanos: Int64)] = []
        var checkedPinnedHandleSchema = false
        for group in selected {
            let id = group.id
            if !handles.isEmpty && !matches(byChat[id] ?? []) { continue }
            if !checkedPinnedHandleSchema {
                try validateReplyHandleSchema()
                checkedPinnedHandleSchema = reader is SQLiteReadTransaction
            }
            let roster = try readReplyRoster(chatRowid: id)
            if !handles.isEmpty && !matches(roster) { continue }
            let latest = try reader.rows("""
                SELECT m.date AS date, \(Self.normalizedSecondsSQL) AS seconds, \(Self.normalizedNanosecondsSQL) AS nanos
                FROM chat_message_join j JOIN message m ON m.ROWID=j.message_id
                WHERE j.chat_id=CAST(?1 AS INTEGER) AND typeof(j.chat_id)='integer'
                  AND typeof(j.message_id)='integer' AND typeof(m.date)='integer'
                ORDER BY seconds DESC, nanos DESC LIMIT 1
                """, [String(id)]).first
            let candidate = GroupCandidate(chat_rowid: id, chat_guid: group.guid, display_name: group.displayName,
                participants: roster, last_activity: latest?.int("date").map(MessageTime.date(fromRaw:)))
            candidates.append((candidate, latest?.int("seconds") ?? .min, latest?.int("nanos") ?? 0))
        }
        return candidates.sorted {
            if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
            if $0.nanos != $1.nanos { return $0.nanos > $1.nanos }
            let left = $0.group.chat_guid ?? "", right = $1.group.chat_guid ?? ""
            return left == right ? $0.group.chat_rowid < $1.group.chat_rowid : left < right
        }.map(\.group)
    }

    func hasExactGroupAddress(_ candidate: GroupCandidate) throws -> Bool {
        guard let guid = candidate.chat_guid, guid.utf8.count <= 512, safeReactionTargetGUID(guid) else { return false }
        return try exactReplyGUIDRowid(guid, in: .chat) == candidate.chat_rowid
    }

    func exactReplyParticipants(chatRowid: Int64) throws -> [String] {
        try validateReplyHandleSchema()
        return try readReplyRoster(chatRowid: chatRowid)
    }

    private func validateReplyHandleSchema() throws {
        // A declared _rowid_ (including a generated one) can redirect a join to another handle.
        let columns = try reader.schemaRows(.columns, table: "handle")
        guard !columns.contains(where: { $0.text("name")?.lowercased() == "_rowid_" }) else { throw AppleError.validation("reply handle identity is ambiguous") }
    }

    private func readReplyRoster(chatRowid: Int64) throws -> [String] {
        guard try !threadBlobJoinIDs(table: "chat_handle_join", column: "chat_id").contains(chatRowid) else {
            throw AppleError.validation("reply participant identity is incomplete or ambiguous")
        }
        let predicate = MessagesNativeTargetLookup.membershipPredicate(column: "j.chat_id", id: chatRowid)
        let rows = try reader.rows("""
            SELECT j.chat_id, j.handle_id, h._rowid_ AS owner,
                   \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding,
                   CASE WHEN typeof(h.id)='text' AND length(CAST(h.id AS BLOB))
                             BETWEEN 1 AND 512 * length(\(MessagesNativeTargetLookup.StoredTextEncoding.probe))
                        THEN CAST(h.id AS BLOB) END AS address
            FROM chat_handle_join j LEFT JOIN handle h ON h._rowid_=j.handle_id
            WHERE \(predicate) LIMIT 33
            """, [String(chatRowid)])
        guard (1...32).contains(rows.count) else {
            throw AppleError.validation("reply participants are missing or exceed the 32-participant limit")
        }
        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: rows[0].values["text_encoding"])
        var addresses = Set<Data>()
        return try rows.map { row in
            guard row.values["chat_id"] == .integer(chatRowid),
                  case .integer(let id)? = row.values["handle_id"], id > 0, row.values["owner"] == .integer(id),
                  case .blob(let bytes)? = row.values["address"], addresses.insert(bytes).inserted,
                  let address = try encoding.exactText(row.values["address"]), address.utf8.count <= 512,
                  !address.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw AppleError.validation("reply participant identity is incomplete or ambiguous")
            }
            return address
        }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    private func exactReplyTargetEvidence(chatRowid: Int64, messageRowid: Int64,
                                          allowingGroupTarget: Bool, requiringDirectIMessage: Bool) throws -> (chatGUID: String, messageGUID: String, isFromMe: Bool, isGroup: Bool) {
        let rows = try reader.rows("""
            SELECT c.guid AS chat_guid, c.style AS chat_style,
                   typeof(c.service_name)='text' AND CAST(c.service_name AS BLOB)=CAST('iMessage' AS BLOB)
                       AND typeof(m.service)='text' AND CAST(m.service AS BLOB)=CAST('iMessage' AS BLOB) AS imessage,
                   m.guid AS message_guid, m.is_from_me AS is_from_me,
                   cmj.chat_id AS join_chat_id, cmj.message_id AS join_message_id
            FROM chat_message_join cmj
            JOIN chat c ON c.ROWID = cmj.chat_id
            JOIN message m ON m.ROWID = cmj.message_id
            WHERE c.ROWID = ?1 AND m.ROWID = ?2
            LIMIT 2
            """, [String(chatRowid), String(messageRowid)])
        guard rows.count == 1 else {
            throw AppleError.validation("reply target message is not a distinct member of the selected conversation")
        }
        let row = rows[0]
        guard case .integer(let joinedChat)? = row.values["join_chat_id"], joinedChat == chatRowid,
              case .integer(let joinedMessage)? = row.values["join_message_id"], joinedMessage == messageRowid else {
            throw AppleError.validation("reply target chat membership is malformed")
        }
        guard case .text(let chatGUID)? = row.values["chat_guid"], !chatGUID.isEmpty else {
            throw AppleError.validation("reply target chat is missing a strict GUID")
        }
        let isGroup = row.values["chat_style"] == .integer(ChatDB.groupChatStyle)
        if isGroup && allowingGroupTarget {
            guard row.values["imessage"] == .integer(1), chatGUID.utf8.count <= 512, safeReactionTargetGUID(chatGUID) else {
                throw AppleError.validation("a group reply requires an exact iMessage conversation and message")
            }
        } else if isGroup {
            throw AppleError.validation("Use messages resolve-group and messages reply read to select a group thread. Group sends require --witness-reply-guid and the full --expected-handle roster outside test mode.")
        } else if row.values["chat_style"] != .integer(ChatDB.directChatStyle) {
            throw AppleError.validation("reply target must be in a supported direct conversation")
        } else if requiringDirectIMessage && row.values["imessage"] != .integer(1) {
            throw AppleError.validation("a direct reply requires an exact iMessage conversation and message")
        }
        guard case .text(let messageGUID)? = row.values["message_guid"], !messageGUID.isEmpty else {
            throw AppleError.validation("reply target message is missing a strict GUID")
        }
        guard case .integer(let fromMeRaw)? = row.values["is_from_me"], fromMeRaw == 0 || fromMeRaw == 1 else {
            throw AppleError.validation("reply target ownership is malformed")
        }
        return (chatGUID, messageGUID, fromMeRaw != 0, isGroup)
    }

    private func validateExactReplyMembershipEvidence(chatRowid: Int64) throws {
        _ = try requiredColumns("chat_message_join", ["chat_id", "message_id"])
        _ = try requiredColumns("message", ["ROWID"])
        let malformed = try reader.rows("""
            SELECT cmj.chat_id AS join_chat_id, cmj.message_id AS join_message_id, m.ROWID AS rowid
            FROM chat_message_join cmj
            LEFT JOIN message m ON m.ROWID = cmj.message_id
            WHERE cmj.chat_id = CAST(?1 AS INTEGER)
              AND (typeof(cmj.chat_id) != 'integer'
                   OR typeof(cmj.message_id) != 'integer'
                   OR m.ROWID IS NULL)
            LIMIT 1
            """, [String(chatRowid)])
        guard malformed.isEmpty else {
            throw AppleError.upstream("Messages database reply chat membership evidence is malformed")
        }
    }

    private static func decodeReplyText(_ row: SQLiteReader.Row, requireTextOrNull: Bool) throws -> SQLiteReader.Row {
        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["text_encoding"])
        var values = row.values
        for key in ["message_guid", "text", "thread_originator_guid", "thread_originator_part"] {
            if values[key + "_stored_text"] == .integer(1) {
                guard let text = try encoding.exactText(values[key]) else { throw SQLiteReadTransaction.Failure.invalidText }
                values[key] = .text(text)
            } else if requireTextOrNull && values[key] != .null {
                throw AppleError.validation("reply target requires stored text or NULL")
            }
        }
        return SQLiteReader.Row(values: values)
    }

    private mutating func shapeExactReplyRows(_ rows: [SQLiteReader.Row], chatRowid: Int64,
                                              schema: ExactReadSchema) throws -> [ExactReplyRow] {
        try rows.map { stored in
            let row = try Self.decodeReplyText(stored, requireTextOrNull: false)
            let rowid = try requiredStrictInteger(row, "rowid")
            guard case .integer(let joinedChat)? = row.values["join_chat_id"], joinedChat == chatRowid,
                  case .integer(let joinedMessage)? = row.values["join_message_id"], joinedMessage == rowid else {
                throw AppleError.upstream("Messages database reply row membership evidence is malformed")
            }
            guard case .integer(let selectedChat)? = row.values["selected_chat_rowid"], selectedChat == chatRowid else {
                throw AppleError.upstream("Messages database reply row selected chat evidence is malformed")
            }
            let guidInfo = strictOptionalText(row.values["message_guid"])
            let ownership = strictReplyOwnership(row.values["is_from_me"])
            let body = strictReplyBody(row)
            return ExactReplyRow(rowid: rowid,
                                 message_guid: guidInfo.text,
                                 messageGUIDMalformed: guidInfo.malformed,
                                 selected_chat_rowid: selectedChat,
                                 ownershipKnown: ownership.known,
                                 is_from_me: ownership.isFromMe,
                                 bodyKnown: body.known,
                                 body: body.body,
                                 thread_originator: Self.exactThreadOriginator(row, columnsAvailable: schema.threadOriginatorColumnsAvailable),
                                 sendState: Self.replySendState(row))
        }
    }

    private func requiredStrictInteger(_ row: SQLiteReader.Row, _ column: String) throws -> Int64 {
        guard case .integer(let value)? = row.values[column] else {
            throw AppleError.upstream("Messages database query did not return strict integer column '\(column)'")
        }
        return value
    }

    private func strictOptionalText(_ value: SQLiteReader.Row.Value?) -> (text: String?, malformed: Bool) {
        switch value {
        case .text(let text)?: return (text, false)
        case .null?, nil: return (nil, false)
        default: return (nil, true)
        }
    }

    private func strictReplyOwnership(_ value: SQLiteReader.Row.Value?) -> (known: Bool, isFromMe: Bool) {
        guard case .integer(let raw)? = value, raw == 0 || raw == 1 else { return (false, false) }
        return (true, raw != 0)
    }

    private func strictReplyBody(_ row: SQLiteReader.Row) -> (known: Bool, body: String?) {
        switch row.values["text"] {
        case .text(let text)?: return (true, text)
        case .null?, nil: break
        default: return (false, nil)
        }
        switch row.values["attributedBody"] {
        case .blob(let data)?:
            guard let decoded = AttributedBody.decode(data) else { return (false, nil) }
            return (true, decoded)
        case .null?, nil:
            return (true, nil)
        default:
            return (false, nil)
        }
    }

    private static func replyUncertain(_ reason: String) -> ExactReplyCorrespondence {
        ExactReplyCorrespondence(status: "uncertain", reason: reason, message_rowid: nil,
                                 message_guid: nil, parent_message_guid: nil, parent_native_part: nil)
    }

    private func resolveExactReplyPart(_ message: ExactMessage, requested: Int?, groupMessageGUID: String?) throws -> Int {
        if let requested, requested < 0 { throw AppleError.validation("partIndex must be >= 0") }
        if let part = message.uniqueNativeActionPart(requested: requested) {
            if let groupMessageGUID {
                do {
                    try NativeMessagesURL.validate(messageGUID: groupMessageGUID, nativePartIndex: part.index, nativePartGUID: nil)
                } catch {
                    throw AppleError.validation("group reply target has no valid native part address")
                }
            }
            return part.index
        }
        if requested != nil { throw AppleError.validation("reply target native part is not proven") }
        guard message.native_parts_available else {
            throw AppleError.validation("reply target native parts are unavailable: \(message.native_parts_reason)")
        }
        throw AppleError.validation("reply target requires an explicit native part")
    }

    private func reactionColumns() throws -> (available: Bool, missing: [String], hasCustomEmoji: Bool) {
        let columns = try requiredColumns("message", ["ROWID"])
        let required: Set<String> = ["associated_message_guid", "associated_message_type", "is_from_me", "handle_id", "date"]
        let missing = required.subtracting(columns).sorted()
        return (missing.isEmpty, missing, columns.contains("associated_message_emoji"))
    }

    private func resolveExactReactionPart(_ message: ExactMessage, requested: Int?,
                                          unknownReasons: inout [String]) throws -> Int? {
        if let requested, requested < 0 { throw AppleError.validation("partIndex must be >= 0") }
        if let part = message.uniqueNativeActionPart(requested: requested) { return part.index }
        if requested != nil {
            unknownReasons.append("part-not-proven")
        } else if !message.native_parts_available {
            unknownReasons.append("native-parts-unavailable:\(message.native_parts_reason)")
        } else if let parts = message.native_parts, !parts.isEmpty {
            unknownReasons.append(parts.count > 1 ? "multiple-native-parts-require-explicit-part" : "part-not-proven")
        } else {
            unknownReasons.append("empty-native-parts")
        }
        return nil
    }

    private func reactionAliasParts(_ message: ExactMessage, selected: Int?) -> [Int] {
        if let selected { return [selected] }
        guard message.native_parts_available, let parts = message.native_parts else { return [] }
        return Array(Set(parts.map(\.index))).sorted()
    }

    static func reactionAliases(messageGUID: String, parts: [Int]) -> (selected: Set<String>, bare: Set<String>, all: [String]) {
        let bare = Set([messageGUID, "bp:\(messageGUID)"])
        var selected = bare
        for part in parts {
            selected.insert("p:\(part)/\(messageGUID)")
            selected.insert("p:\(part)/bp:\(messageGUID)")
        }
        return (selected, bare, Array(selected).sorted())
    }

    static func reactionAliasOwnerCandidates(_ aliases: [String]) -> [String] {
        // Invert EVERY accepted alias form: H, bp:H, p:N/H, p:N/bp:H.
        // A literal-GUID uniqueness check misses G versus bp:G, and checking only
        // those two misses a message whose literal GUID is p:N/G. Check globally,
        // including possible parts of other messages without assuming their bodies
        // prove absence. One additional possible owner is sufficient to refuse.
        var owners = Set(aliases)
        for alias in aliases {
            if alias.hasPrefix("bp:") { owners.insert(String(alias.dropFirst(3))) }
            if alias.hasPrefix("p:"), let slash = alias.firstIndex(of: "/") {
                let part = String(alias[alias.index(alias.startIndex, offsetBy: 2)..<slash])
                if let index = Int(part), index >= 0, String(index) == part {
                    let suffix = String(alias[alias.index(after: slash)...])
                    owners.insert(suffix)
                    if suffix.hasPrefix("bp:") { owners.insert(String(suffix.dropFirst(3))) }
                }
            }
        }
        return owners.sorted()
    }

    private func reactionAliasesHaveSingleOwner(_ aliases: [String], messageRowid: Int64) throws -> Bool {
        let candidates = Self.reactionAliasOwnerCandidates(aliases)
        let placeholders = candidates.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
        let rows = try reader.rows("""
            SELECT ROWID AS rowid FROM message
            WHERE guid COLLATE BINARY IN (\(placeholders))
            LIMIT 2
            """, candidates)
        return rows.count == 1 && rows[0].int("rowid") == messageRowid
    }

    private func reactionRows(chatRowid: Int64, aliases: [String], rowLimit: Int,
                              hasCustomEmoji: Bool) throws -> [SQLiteReader.Row] {
        guard !aliases.isEmpty else { return [] }
        let placeholders = aliases.indices.map { "?\($0 + 2)" }.joined(separator: ", ")
        // SQLite casts bound text to the database encoding. Legacy binary references
        // may instead carry UTF-8 bytes, even in a UTF-16 database.
        let encodedWidth = try reader.rows("SELECT length(CAST('A' AS BLOB)) AS width").first?.int("width")
        guard let encodedWidth, encodedWidth == 1 || encodedWidth == 2 else {
            throw AppleError.upstream("Messages database text encoding is unavailable")
        }
        let nativeBlobs = aliases.indices.map { "CAST(?\($0 + 2) AS BLOB)" }.joined(separator: ", ")
        var binaryMatch = "reaction.associated_message_guid IN (\(nativeBlobs))"
        var binds = [String(chatRowid)] + aliases
        if encodedWidth == 2 {
            let utf8Keys = aliases.indices.map { "?\(binds.count + $0 + 1)" }.joined(separator: ", ")
            let longest = aliases.map { $0.utf8.count }.max() ?? 0
            // hex() need only inspect blobs small enough to equal a requested alias.
            binaryMatch += """
                 OR CASE WHEN length(reaction.associated_message_guid) <= \(longest)
                         THEN hex(reaction.associated_message_guid) IN (\(utf8Keys)) ELSE 0 END
                """
            let digits = Array("0123456789ABCDEF".utf8)
            for alias in aliases {
                var encoded: [UInt8] = []
                encoded.reserveCapacity(alias.utf8.count * 2)
                for byte in alias.utf8 {
                    encoded.append(digits[Int(byte >> 4)])
                    encoded.append(digits[Int(byte & 15)])
                }
                binds.append(String(decoding: encoded, as: UTF8.self))
            }
        }
        // Keep malformed text local to its event. A UTF-16 code unit can take
        // twice the storage of its UTF-8 equivalent; enforce the UTF-8 limit
        // again after strict decoding.
        let customEmojiSQL = hasCustomEmoji ? """
            CASE WHEN typeof(m.associated_message_emoji) = 'text'
                      AND length(CAST(m.associated_message_emoji AS BLOB)) <= \(Self.maximumStoredEmojiEvidenceBytes * Int(encodedWidth))
                 THEN CAST(m.associated_message_emoji AS BLOB) END
            """ : "NULL"
        // Group per physical event before the row limit. A malformed link can make
        // the fold uncertain, but only an exact integer link authorizes event details.
        let exactEdge = "typeof(cmj.chat_id)='integer' AND typeof(cmj.message_id)='integer'"
        // Compare the stored reference by its actual type, independent of column
        // affinity. A numeric or binary match can establish uncertainty only.
        let disclosable = "membership.has_exact_edge AND typeof(m.associated_message_guid)='text'"
        // Visible events retain date/ID order. At a cutoff, only public diagnostic
        // classes determine which kinds of withheld evidence make the prefix.
        let sql = """
            SELECT m.ROWID AS rowid, membership.exact_keys,
                   CASE WHEN \(disclosable) THEN 0
                        WHEN NOT membership.has_exact_edge THEN 1
                        WHEN NOT membership.exact_keys THEN 2
                        ELSE 3 END AS evidence_order,
                   CASE WHEN membership.has_exact_edge THEN typeof(m.associated_message_guid)='text' END AS reference_is_text,
                   CASE WHEN \(disclosable) THEN m.guid END AS message_guid,
                   CASE WHEN \(disclosable) THEN m.associated_message_guid END AS associated_message_guid,
                   CASE WHEN \(disclosable) THEN m.associated_message_type END AS associated_message_type,
                   CASE WHEN \(disclosable) THEN \(customEmojiSQL) END AS associated_message_emoji,
                   \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS emoji_encoding,
                   CASE WHEN \(disclosable) THEN m.is_from_me END AS is_from_me,
                   CASE WHEN \(disclosable) THEN m.handle_id END AS handle_id,
                   CASE WHEN \(disclosable) THEN m.date END AS raw_date,
                   CASE WHEN \(disclosable) THEN \(ChatDB.normalizedSecondsSQL) END AS normalized_seconds,
                   CASE WHEN \(disclosable) THEN \(ChatDB.normalizedNanosecondsSQL) END AS normalized_nanoseconds
            FROM (
                SELECT reaction.ROWID AS event_id,
                       min(\(exactEdge)) AS exact_keys, max(\(exactEdge)) AS has_exact_edge
                FROM chat_message_join cmj
                JOIN message reaction ON reaction.ROWID = cmj.message_id
                    OR (typeof(cmj.message_id) != 'integer' AND reaction.ROWID = CAST(cmj.message_id AS INTEGER))
                WHERE \(MessagesNativeTargetLookup.membershipPredicate(column: "cmj.chat_id", id: chatRowid))
                  AND CASE WHEN typeof(reaction.associated_message_guid) IN ('integer','real')
                      THEN CAST(reaction.associated_message_guid AS NUMERIC) IN (\(placeholders))
                      WHEN typeof(reaction.associated_message_guid)='blob' THEN (\(binaryMatch))
                      ELSE CAST(reaction.associated_message_guid AS TEXT) COLLATE BINARY IN (\(placeholders))
                  END
                GROUP BY reaction.ROWID
            ) membership
            JOIN message m ON m.ROWID = membership.event_id
            ORDER BY evidence_order, normalized_seconds, normalized_nanoseconds, m.ROWID
            LIMIT \(rowLimit + 1)
            """
        return try reader.rows(sql, binds)
    }

    private func foldReactions(rows: [SQLiteReader.Row], selectedAliases: Set<String>, bareAliases: Set<String>,
                               targetUncertain: Bool, hasCustomEmoji: Bool,
                               unknownReasons: inout [String]) -> [ExactReactionAuthorState] {
        struct Accumulator {
            var author: ExactReactionAuthor
            var current: ExactReactionValue?
            var events: [ExactReactionEvent] = []
            var unknown = false
        }
        var states: [String: Accumulator] = [:]
        var order: [String] = []

        for row in rows {
            guard let associatedGUID = row.text("associated_message_guid"),
                  selectedAliases.contains(associatedGUID) else { continue }
            // No recorded contract proves any exact-associated type is irrelevant.
            // Retain future/NULL types as evidence; never guess their add/remove action.
            let rawType: Int64?
            if case .integer(let value)? = row.values["associated_message_type"] {
                rawType = value
            } else {
                rawType = nil
            }
            let customEmoji = Self.reactionEmoji(in: row, rawType: rawType)
            let mapped = rawType.flatMap {
                reactionValue(type: $0, emoji: customEmoji, hasCustomEmoji: hasCustomEmoji)
            } ?? (action: "unknown", value: ExactReactionValue(
                key: "unsupported:type:\(rawType.map(String.init) ?? "unknown")",
                name: "unknown", emoji: customEmoji, supported: false))
            var uncertain = targetUncertain || !mapped.value.supported
            if !mapped.value.supported { unknownReasons.append("unknown-reaction-type") }
            if rawType == 2006 || rawType == 3006, mapped.value.emoji == nil {
                unknownReasons.append("missing-custom-emoji")
            }
            // Even a sole decoded native part does not prove that a bare GUID or
            // bp:GUID event refers to it. The contract permits default part selection,
            // not alias remapping. Keep the evidence but refuse an authoritative fold.
            if bareAliases.contains(associatedGUID) {
                uncertain = true
                unknownReasons.append("bare-associated-message-guid-for-part-target")
            }

            let author = reactionAuthor(row)
            let authorKey = reactionAuthorKey(author)
            if author.kind == "unknown" {
                uncertain = true
                unknownReasons.append("unknown-author")
            }
            // SQL arithmetic can coerce malformed TEXT/REAL into plausible dates.
            // Only integer storage and integer normalization may establish ordering.
            let seconds: Int64?
            let nanos: Int64?
            if case .integer? = row.values["raw_date"],
               case .integer(let s)? = row.values["normalized_seconds"],
               case .integer(let n)? = row.values["normalized_nanoseconds"],
               (0..<1_000_000_000).contains(n) {
                seconds = s
                nanos = n
            } else {
                seconds = nil
                nanos = nil
                uncertain = true
                if case .null? = row.values["raw_date"] {
                    unknownReasons.append("null-reaction-timestamp")
                } else {
                    unknownReasons.append("invalid-reaction-timestamp")
                }
            }
            if states[authorKey] == nil {
                states[authorKey] = Accumulator(author: author)
                order.append(authorKey)
            }
            let event = ExactReactionEvent(
                rowid: row.int("rowid") ?? 0,
                message_guid: Self.storedText(row.values["message_guid"]).text,
                action: mapped.action,
                associated_message_guid: associatedGUID,
                reaction: mapped.value,
                normalized_seconds: seconds,
                normalized_nanoseconds: nanos
            )
            states[authorKey]?.events.append(event)
            // Uncertainty is sticky across this author's entire fold: a later known
            // event cannot establish ordering against an undated or unsupported event.
            if uncertain { states[authorKey]?.unknown = true }
            if mapped.action == "add" {
                states[authorKey]?.current = mapped.value
            } else if let current = states[authorKey]?.current,
                      current.key.utf8.elementsEqual(mapped.value.key.utf8) {
                // Swift String equality normalizes Unicode; reaction identity must
                // retain byte-distinct custom graphemes, including variation selectors.
                states[authorKey]?.current = nil
            }
        }
        return order.compactMap { key in
            guard let state = states[key] else { return nil }
            return ExactReactionAuthorState(author: state.author,
                                           current: state.unknown ? nil : state.current, events: state.events,
                                           status: state.unknown ? "unknown" : (state.current == nil ? "absent" : "present"))
        }
    }

    private func reactionAuthor(_ row: SQLiteReader.Row) -> ExactReactionAuthor {
        // Row.int intentionally coerces REAL/TEXT elsewhere. Author identity cannot
        // use that coercion: 0.5, NULL, or a future flag value is not a known sender.
        switch row.values["is_from_me"] {
        case .integer(1)?:
            return ExactReactionAuthor(kind: "self", handle_id: nil, is_from_me: true)
        case .integer(0)?:
            guard case .integer(let handleID)? = row.values["handle_id"], handleID > 0 else {
                return ExactReactionAuthor(kind: "unknown", handle_id: nil, is_from_me: false)
            }
            return ExactReactionAuthor(kind: "other", handle_id: handleID, is_from_me: false)
        default:
            return ExactReactionAuthor(kind: "unknown", handle_id: nil, is_from_me: nil)
        }
    }

    private func reactionAuthorKey(_ author: ExactReactionAuthor) -> String {
        switch author.kind {
        case "self": return "self"
        case "other": return "handle:\(author.handle_id ?? -1)"
        default: return "unknown"
        }
    }

    private func reactionValue(type: Int64, emoji: String?, hasCustomEmoji: Bool) -> (action: String, value: ExactReactionValue)? {
        guard (2000...2007).contains(type) || (3000...3007).contains(type) else { return nil }
        let add = (2000...2007).contains(type)
        let normalized = add ? type : type - 1000
        let action = add ? "add" : "remove"
        switch normalized {
        case 2000: return (action, ExactReactionValue(key: "heart", name: "heart", emoji: nil, supported: true))
        case 2001: return (action, ExactReactionValue(key: "like", name: "like", emoji: nil, supported: true))
        case 2002: return (action, ExactReactionValue(key: "dislike", name: "dislike", emoji: nil, supported: true))
        case 2003: return (action, ExactReactionValue(key: "laugh", name: "laugh", emoji: nil, supported: true))
        case 2004: return (action, ExactReactionValue(key: "emphasize", name: "emphasize", emoji: nil, supported: true))
        case 2005: return (action, ExactReactionValue(key: "question", name: "question", emoji: nil, supported: true))
        case 2006:
            let value = hasCustomEmoji ? emoji.flatMap { Self.validCustomReactionEmoji($0) ? $0 : nil } : nil
            return (action, ExactReactionValue(key: value.map { "custom:\($0)" } ?? "custom:unknown",
                                               name: value == nil ? "unknown" : "custom",
                                               emoji: value, supported: value != nil))
        case 2007:
            return (action, ExactReactionValue(key: "unsupported:sticker", name: "unknown", emoji: nil, supported: false))
        default:
            return nil
        }
    }

    private func safeReactionTargetGUID(_ guid: String) -> Bool {
        !guid.isEmpty && !guid.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return true
            default: return false
            }
        }
    }

    // The longest supported sequence is a technologist with a skin-tone modifier.
    static let maximumStoredCustomEmojiBytes = 15

    private static let maximumStoredEmojiEvidenceBytes = 256

    private static func reactionEmoji(in row: SQLiteReader.Row, rawType: Int64?) -> String? {
        guard let bytes = row.data("associated_message_emoji"),
              let encoding = try? MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["emoji_encoding"]) else { return nil }
        let text = encoding == .utf8 ? storedReactionEmoji(bytes) : try? encoding.exactText(.blob(bytes))
        let limit = (rawType == 2006 || rawType == 3006) ? maximumStoredCustomEmojiBytes : maximumStoredEmojiEvidenceBytes
        guard let text, text.utf8.count <= limit else { return nil }
        return text
    }

    static func storedReactionEmoji(_ bytes: Data) -> String? {
        let value = String(decoding: bytes, as: UTF8.self)
        return value.utf8.elementsEqual(bytes) ? value : nil
    }

    static func validCustomReactionEmoji(_ value: String) -> Bool {
        guard value.utf8.count <= maximumStoredCustomEmojiBytes else { return false }
        // Deliberately bounded grammar, not a claim to support every Unicode emoji:
        // * keycap: [0-9#*] FE0F? 20E3;
        // * standalone non-component emoji scalar, optionally FE0F for a text-
        //   presentation base OR one modifier for an Emoji_Modifier_Base;
        // * technologist ZWJ: [woman|man|person] modifier? 200D laptop.
        // Flags, tags, other ZWJ sequences and all unconsumed suffixes are unknown.
        // Validate scalars only; never normalize, strip or re-encode the value.
        let scalars = Array(value.unicodeScalars)
        guard let first = scalars.first else { return false }
        let codes = scalars.map(\.value)
        if (0x30...0x39).contains(first.value) || first.value == 0x23 || first.value == 0x2A {
            return codes == [first.value, 0x20E3] || codes == [first.value, 0xFE0F, 0x20E3]
        }
        if codes.contains(0x200D) {
            guard [UInt32(0x1F469), 0x1F468, 0x1F9D1].contains(first.value) else { return false }
            if codes.count == 3 { return codes[1...] == [0x200D, 0x1F4BB] }
            return codes.count == 4 && scalars[1].properties.isEmojiModifier
                && codes[2...] == [0x200D, 0x1F4BB]
        }
        guard first.value > 0x7F, first.properties.isEmoji,
              !first.properties.isEmojiModifier,
              !(0x1F1E6...0x1F1FF).contains(first.value), // regional-indicator components
              !(0x1F9B0...0x1F9B3).contains(first.value) // hair components
        else { return false }
        if codes.count == 1 { return true }
        guard codes.count == 2 else { return false }
        return (codes[1] == 0xFE0F && !first.properties.isEmojiPresentation)
            || (first.properties.isEmojiModifierBase && scalars[1].properties.isEmojiModifier)
    }

    private func messageGUIDIsGloballyUnique(_ guid: String) throws -> Bool {
        let rows = try reader.rows("SELECT COUNT(*) AS count FROM message WHERE guid = ?1", [guid])
        return rows.first?.int("count") == 1
    }

    private func chatGUIDIdentifiesSelectedChat(_ guid: String, chatRowid: Int64) throws -> Bool {
        let rows = try reader.rows("""
            SELECT ROWID AS rowid FROM chat
            WHERE guid COLLATE BINARY = ?1
            LIMIT 2
            """, [guid])
        return rows.count == 1 && rows[0].int("rowid") == chatRowid
    }

    private func exactSingleChatMembership(messageRowid: Int64, chatRowid: Int64) throws -> (single: Bool, capped: Bool) {
        // Retain ambiguous numeric matches so validation can reject malformed links.
        let rows = try reader.rows("""
            SELECT CASE WHEN typeof(chat_id)='integer' THEN chat_id END AS chat_id,
                   CASE WHEN typeof(message_id)='integer' THEN message_id END AS message_id
            FROM chat_message_join
            WHERE \(MessagesNativeTargetLookup.membershipPredicate(column: "message_id", id: messageRowid))
            LIMIT 10001
            """, [String(messageRowid)])
        if rows.count > 10_000 { return (false, true) }
        // Validate storage before deduplication; neither Row.int nor SQLite DISTINCT
        // may collapse malformed REAL membership evidence into an integer identity.
        var chatIDs: Set<Int64> = []
        for row in rows {
            guard case .integer(let id)? = row.values["chat_id"],
                  case .integer(let storedMessageID)? = row.values["message_id"],
                  storedMessageID == messageRowid else { return (false, false) }
            chatIDs.insert(id)
        }
        return (chatIDs.count == 1 && chatIDs.contains(chatRowid), false)
    }

    private mutating func shapeExactMessages(rows: [SQLiteReader.Row], schema: ExactReadSchema,
                                            includeNativeEditContext: Bool = false,
                                            includeNativeMentions: Bool = false,
                                            forNativeAction: Bool = false,
                                            includeAttachmentPaths: Bool = true) throws -> [ExactMessage] {
        let ids = try rows.map { try requiredPositiveRowid($0, "rowid") }
        let attachments = try strictAttachmentsByMessage(ids: ids, schema: schema, includePaths: includeAttachmentPaths)
        var out: [ExactMessage] = []
        var editBudget = NativeEditContextRead.Budget()
        var mentionBudget = NativeMentionsRead.Budget()
        for (row, rowid) in zip(rows, ids) {
            let selectedChat = try requiredPositiveRowid(row, "selected_chat_rowid")
            let joined = attachments[rowid] ?? []
            let bodyInfo = exactBody(row, hasAttachments: !joined.isEmpty)
            if includeNativeMentions { try Task.checkCancellation() }
            let nativeDecoded = NativeMessageParts.decode(
                row.data("attributedBody"),
                collectMentions: NativeMentionsRead.shouldCollect(requested: includeNativeMentions, budget: mentionBudget),
                requireExactText: forNativeAction)
            let nativePartsInfo = exactNativeParts(nativeDecoded)
            let mentions = NativeMentionsRead.context(row.values["attributedBody"],
                                                      storageType: row.text("native_mentions_storage_type"),
                                                      decoded: nativeDecoded,
                                                      requested: includeNativeMentions, budget: &mentionBudget)
            if includeNativeMentions { try Task.checkCancellation() }
            let threadOriginator = Self.exactThreadOriginator(row, columnsAvailable: schema.threadOriginatorColumnsAvailable)
            let rawDate = row.int("date")
            let date = rawDate.map(MessageTime.date(fromRaw:))
            let isFromMe = (row.int("is_from_me") ?? 0) != 0
            let address = row.text("address")
            let sender = senderName(isFromMe: isFromMe, address: address)
            let isGroup = row.int("selected_style") == ChatDB.groupChatStyle
            let groupName = row.text("selected_display_name").flatMap { $0.isEmpty ? nil : $0 }
            let editContext = try NativeEditContextRead.context(
                row, requested: includeNativeEditContext,
                budget: &editBudget, read: { sql, binds in
                    try beforeNativeEditSummaryRead?()
                    return try reader.rows(sql, binds)
                })
            out.append(ExactMessage(
                rowid: rowid,
                message_guid: Self.storedText(row.values["message_guid"]).text,
                selected_chat_rowid: selectedChat,
                chat_guid: Self.storedText(row.values["chat_guid"]).text,
                chat_identifier: row.text("chat_identifier"),
                date: date,
                date_local: date.map(MessageTime.localString(from:)),
                timestamp: rawDate,
                normalized_seconds: row.int("normalized_seconds"),
                normalized_nanoseconds: row.int("normalized_nanoseconds"),
                is_from_me: isFromMe,
                sender: sender,
                handle: address,
                service: row.text("service"),
                body: bodyInfo.body,
                body_availability: bodyInfo.availability,
                group_name: isGroup ? groupName : nil,
                hasDirectChatStyle: row.values["selected_style"] == .integer(ChatDB.directChatStyle),
                is_group: isGroup,
                has_attachments: (row.int("cache_has_attachments") ?? 0) != 0 || !joined.isEmpty,
                attachments: joined,
                native_parts_available: nativePartsInfo.available,
                native_parts_reason: nativePartsInfo.reason,
                native_parts: nativePartsInfo.parts,
                actionBody: forNativeAction ? nativeDecoded : nil,
                thread_originator: threadOriginator,
                native_status: NativeMessageStatusDecoder.decode(row),
                native_edit_context: editContext,
                native_mentions: mentions
            ))
        }
        return out
    }

    static func exactThreadOriginator(_ row: SQLiteReader.Row, columnsAvailable: Bool,
                                      opaquePartSuffix: Bool = false) -> ExactThreadOriginator {
        guard columnsAvailable else {
            return ExactThreadOriginator(available: false, reason: "missing-schema",
                                         message_guid: nil, raw_part: nil, native_part: nil)
        }
        let guid = storedText(row.values["thread_originator_guid"])
        let part = storedText(row.values["thread_originator_part"])
        let hasGUID = guid.text?.isEmpty == false
        let hasPart = part.text?.isEmpty == false
        if guid.wrongType || part.wrongType {
            return ExactThreadOriginator(available: false, reason: "malformed",
                                         message_guid: hasGUID ? guid.text : nil,
                                         raw_part: hasPart ? part.text : nil,
                                         native_part: nil)
        }
        guard hasGUID || hasPart else {
            return ExactThreadOriginator(available: true, reason: "no-linkage",
                                         message_guid: nil, raw_part: nil, native_part: nil)
        }
        guard let guidText = guid.text, hasGUID, let rawPart = part.text, hasPart else {
            return ExactThreadOriginator(available: false, reason: "partial",
                                         message_guid: hasGUID ? guid.text : nil,
                                         raw_part: hasPart ? part.text : nil,
                                         native_part: nil)
        }
        let parsed = parseThreadOriginatorPart(rawPart, opaqueSuffix: opaquePartSuffix)
        return ExactThreadOriginator(available: parsed.available, reason: parsed.reason,
                                     message_guid: guidText, raw_part: rawPart,
                                     native_part: parsed.nativePart)
    }

    private static func storedText(_ value: SQLiteReader.Row.Value?) -> (text: String?, wrongType: Bool) {
        switch value {
        case .text(let text)?: return (text, false)
        case .null?: return (nil, false)
        default: return (nil, true)
        }
    }

    private static func parseThreadOriginatorPart(_ raw: String, opaqueSuffix: Bool) -> (available: Bool, reason: String, nativePart: Int?) {
        // A combining mark in an opaque suffix can share the colon's grapheme.
        // Match the read query's ASCII delimiter while retaining action parsing.
        let delimiter = opaqueSuffix ? raw.utf8.firstIndex(of: 0x3a) : raw.firstIndex(of: ":")
        let bytes = raw.utf8[..<(delimiter ?? raw.endIndex)]
        guard !bytes.isEmpty, bytes.allSatisfy({ (48...57).contains($0) }),
              bytes.count == 1 || bytes.first != 48 else { return (false, "malformed", nil) }
        if bytes.elementsEqual(String(UInt64.max).utf8) {
            return (false, "unsupported-part-marker", nil)
        }
        var value = 0
        for byte in bytes {
            let digit = Int(byte - 48)
            guard value <= (Int.max - digit) / 10 else {
                return (false, "malformed", nil)
            }
            value = value * 10 + digit
        }
        return (true, "available", value)
    }

    private func exactNativeParts(_ decoded: NativeMessageParts.Decoded) -> (available: Bool, reason: String, parts: [ExactNativePart]?) {
        let parts = decoded.nativeParts.map { nativeParts in
            nativeParts.map { nativePart in
                ExactNativePart(
                    index: nativePart.index,
                    utf16_ranges: nativePart.utf16Ranges.map {
                        ExactNativePart.UTF16Range(location: $0.location, length: $0.length)
                    },
                    attachment_guid: nativePart.attachmentGUID
                )
            }
        }
        return (decoded.nativePartsAvailable, decoded.nativePartsReason, parts)
    }

    private func exactBody(_ row: SQLiteReader.Row, hasAttachments: Bool) -> (body: String?, availability: ExactBodyAvailability) {
        if let text = row.text("text") {
            return (text, ExactBodyAvailability(status: "available", reason: nil))
        }
        if let blob = row.data("attributedBody") {
            if let decoded = AttributedBody.decode(blob) {
                return (decoded, ExactBodyAvailability(status: "available", reason: nil))
            }
            return (nil, ExactBodyAvailability(status: "unavailable", reason: "attributedBody undecodable"))
        }
        if hasAttachments {
            return ("", ExactBodyAvailability(status: "empty", reason: "bodyless attachment row"))
        }
        return (nil, ExactBodyAvailability(status: "empty", reason: "no text, attributedBody, or attachments"))
    }

    private func strictAttachmentsByMessage(ids: [Int64], schema: ExactReadSchema, includePaths: Bool) throws -> [Int64: [Attachment]] {
        guard !ids.isEmpty else { return [:] }
        let columns: Set<String>
        if reader is SQLiteReadTransaction {
            columns = schema.attachmentColumns
        } else {
            // Ordinary reads can see schema changes between statements.
            columns = try requiredColumns("attachment", ["ROWID"])
            _ = try requiredColumns("message_attachment_join", ["message_id", "attachment_id"])
        }
        // A thread page verifies attachment GUIDs entirely in SQLite. Omitting
        // filenames also keeps local filesystem probes out of its transaction.
        let projectedColumns = includePaths ? columns : columns.subtracting(["filename"])
        let selectedColumns = [
            "guid", "filename", "mime_type", "uti", "transfer_name", "total_bytes",
            "is_sticker", "hide_attachment"
        ].map { attachmentSelect(column: $0, available: projectedColumns) }.joined(separator: ",\n                       ")
        var out: [Int64: [Attachment]] = [:]
        for chunk in ChatDB.idChunks(ids) {
            let placeholders = chunk.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
            let sql = """
                SELECT m.ROWID AS message_id, a.ROWID AS rowid,
                       \(selectedColumns), \(NativeAttachmentFlagsDecoder.projection(columns: columns)),
                       \(NativeAttachmentTransferDecoder.projection(columns: columns))
                FROM message m
                JOIN message_attachment_join maj ON maj.message_id = m.ROWID
                JOIN attachment a ON a.ROWID = maj.attachment_id
                WHERE m.ROWID IN (\(placeholders))
                ORDER BY m.ROWID, a.ROWID
                """
            for row in try reader.rows(sql, chunk.map(String.init)) {
                let raw = row.text("filename")
                let resolved = attachmentPath(from: raw)
                out[try requiredInt(row, "message_id"), default: []].append(Attachment(
                    rowid: try requiredInt(row, "rowid"),
                    guid: Self.storedText(row.values["guid"]).text,
                    filename: raw,
                    path: resolved.path,
                    exists: resolved.exists,
                    mime_type: row.text("mime_type"),
                    uti: row.text("uti"),
                    transfer_name: row.text("transfer_name"),
                    total_bytes: row.int("total_bytes"),
                    is_sticker: row.int("is_sticker").map { $0 != 0 },
                    hide_attachment: row.int("hide_attachment").map { $0 != 0 },
                    native_flags: NativeAttachmentFlagsDecoder.decode(row),
                    native_transfer: NativeAttachmentTransferDecoder.decode(row)
                ))
            }
        }
        return out
    }

    private func exactChatParticipants(chatIds: [Int64]) throws -> [Int64: [String]] {
        guard !chatIds.isEmpty else { return [:] }
        var out: [Int64: [String]] = [:]
        for chunk in ChatDB.idChunks(chatIds) {
            let placeholders = chunk.indices.map { "?\($0 + 1)" }.joined(separator: ", ")
            let sql = """
                SELECT c.ROWID AS chat_id, h.id AS handle
                FROM chat c
                JOIN chat_handle_join chj ON chj.chat_id = c.ROWID
                JOIN handle h ON h.ROWID = chj.handle_id
                WHERE c.ROWID IN (\(placeholders))
                ORDER BY c.ROWID, h.ROWID
                """
            for row in try reader.rows(sql, chunk.map(String.init)) {
                guard let handle = row.text("handle") else { continue }
                out[try requiredInt(row, "chat_id"), default: []].append(handle)
            }
        }
        return out
    }

    private func resolveExactChat(_ selector: ExactChatSelector) throws -> ResolvedExactChat {
        let rows: [SQLiteReader.Row]
        switch selector {
        case .rowid(let rowid):
            guard rowid > 0 else { throw AppleError.validation("chat-rowid must be positive") }
            rows = try reader.rows("""
                SELECT ROWID AS rowid, guid, chat_identifier, display_name, style
                FROM chat WHERE ROWID = ?1
                """, [String(rowid)])
        case .guid(let guid):
            let exactGUID = try validateOpaqueGUID(guid, name: "chat-guid")
            rows = try reader.rows("""
                SELECT ROWID AS rowid, guid, chat_identifier, display_name, style
                FROM chat WHERE \(Self.exactSelectorGUIDPredicate) LIMIT 2
                """, [exactGUID])
        }
        guard !rows.isEmpty else { throw AppleError.notFound("conversation not found") }
        guard rows.count == 1 else {
            throw AppleError.validation("chat guid matches multiple rows; use --chat-rowid")
        }
        let row = rows[0]
        return ResolvedExactChat(rowid: try requiredPositiveRowid(row, "rowid"),
                                 guid: Self.storedText(row.values["guid"]).text,
                                 identifier: row.text("chat_identifier"),
                                 displayName: row.text("display_name"),
                                 style: row.int("style"))
    }

    private func requireExactReadSchema() throws -> ExactReadSchema {
        let messageColumns = try requiredColumns("message", [
            "ROWID", "guid", "text", "attributedBody", "is_from_me", "handle_id",
            "cache_roomnames", "service", "cache_has_attachments", "date",
        ])
        _ = try requiredColumns("chat", [
            "ROWID", "chat_identifier", "display_name", "room_name", "guid",
            "service_name", "group_id", "style",
        ])
        _ = try requiredColumns("chat_message_join", ["chat_id", "message_id"])
        _ = try requiredColumns("chat_handle_join", ["chat_id", "handle_id"])
        _ = try requiredColumns("handle", ["ROWID", "id"])
        _ = try requiredColumns("message_attachment_join", ["message_id", "attachment_id"])
        let attachmentColumns = try requiredColumns("attachment", ["ROWID"])
        return ExactReadSchema(
            attachmentColumns: attachmentColumns,
            messageColumns: messageColumns,
            threadOriginatorColumnsAvailable: messageColumns.isSuperset(of: [
                "thread_originator_guid", "thread_originator_part",
            ])
        )
    }

    private func requiredColumns(_ table: String, _ required: Set<String>) throws -> Set<String> {
        let objects = try reader.schemaRows(.tableList, table: table)
        guard let object = objects.first else {
            throw AppleError.upstream("Messages database is missing required table '\(table)'")
        }
        guard objects.count == 1, object.text("type") == "table" else {
            throw AppleError.upstream("Messages database requires an ordinary table for '\(table)'")
        }
        let rows = try reader.schemaRows(.columns, table: table)
        var columns = Set(rows.filter { $0.int("hidden") == 0 }.compactMap { $0.text("name") })
        if required.contains("ROWID") {
            let invalid = AppleError.upstream("Messages database table '\(table)' has no usable native ROWID")
            guard object.int("wr") == 0 else { throw invalid }
            if let named = rows.first(where: { $0.text("name")?.lowercased() == "rowid" }) {
                // INTEGER PRIMARY KEY DESC and composite keys use a separate primary-key index.
                // Only a true integer rowid alias can identify the same record as native joins.
                guard named.int("hidden") == 0, named.int("pk") == 1,
                      named.text("type")?.uppercased() == "INTEGER" else { throw invalid }
                let indexes = try reader.schemaRows(.indexes, table: table)
                guard !indexes.contains(where: { $0.text("origin") == "pk" }) else { throw invalid }
            }
            columns.insert("ROWID")
        }
        let missing = required.subtracting(columns)
        guard missing.isEmpty else {
            throw AppleError.upstream("Messages database table '\(table)' is missing required column(s): \(missing.sorted().joined(separator: ", "))")
        }
        return columns
    }

    private func maxRowid(table: String) throws -> Int64 {
        try reader.rows("SELECT COALESCE(MAX(ROWID), 0) AS max_rowid FROM \(table) WHERE ROWID > 0")
            .first?.int("max_rowid") ?? 0
    }

    private func requiredPositiveRowid(_ row: SQLiteReader.Row, _ column: String) throws -> Int64 {
        let id = try requiredStrictInteger(row, column)
        guard id > 0 else {
            throw AppleError.upstream("Messages database returned a nonpositive row ID for '\(column)'")
        }
        return id
    }

    private func requiredInt(_ row: SQLiteReader.Row, _ column: String) throws -> Int64 {
        guard let value = row.int(column) else {
            throw AppleError.upstream("Messages database query did not return required column '\(column)'")
        }
        return value
    }

    private func decodeCursor(_ cursor: String?, op: String, chat: ResolvedExactChat?,
                              order: ExactOrder) throws -> ExactCursor? {
        guard let cursor else { return nil }
        guard cursor.utf8.count <= ChatDB.exactCursorMaxBytes else {
            throw AppleError.validation("cursor too large (max \(ChatDB.exactCursorMaxBytes) bytes)")
        }
        guard let data = Data(base64Encoded: cursor) else {
            throw AppleError.validation("cursor must be base64-encoded JSON")
        }
        let normalized = try validatedExactCursorData(data)
        let decoded: ExactCursor
        do {
            decoded = try JSONDecoder().decode(ExactCursor.self, from: normalized)
        } catch {
            throw AppleError.validation("cursor is malformed")
        }
        guard decoded.v == ChatDB.exactCursorVersion else {
            throw AppleError.validation("cursor version is unsupported")
        }
        guard decoded.op == op else { throw AppleError.validation("cursor is for a different operation") }
        guard decoded.order == order.rawValue else { throw AppleError.validation("cursor is for a different order") }
        guard decoded.maxMessageRowid >= 0, (decoded.maxChatRowid ?? 0) >= 0 else {
            throw AppleError.validation("cursor has an invalid range")
        }
        switch op {
        case "history":
            guard decoded.maxChatRowid == nil, decoded.lastChatRowid == nil else {
                throw AppleError.validation("cursor carries fields for a different operation")
            }
            guard let lastMessage = decoded.lastMessageRowid, lastMessage > 0,
                  lastMessage <= decoded.maxMessageRowid else {
                throw AppleError.validation("cursor has an invalid range")
            }
            guard let chat else { throw AppleError.validation("cursor is missing conversation scope") }
            let sameGUID = switch (decoded.chatGuid, chat.guid) {
            case let (stored?, current?): stored.utf8.elementsEqual(current.utf8)
            case (nil, nil): true
            default: false
            }
            guard decoded.chatRowid == chat.rowid, sameGUID else {
                throw AppleError.validation("cursor is for a different conversation")
            }
        case "conversations":
            guard decoded.chatRowid == nil, decoded.chatGuid == nil,
                  decoded.lastMessageRowid == nil else {
                throw AppleError.validation("cursor carries fields for a different operation")
            }
            guard let maxChat = decoded.maxChatRowid, maxChat >= 0,
                  let lastChat = decoded.lastChatRowid, lastChat > 0, lastChat <= maxChat else {
                throw AppleError.validation("cursor has an invalid range")
            }
        default:
            throw AppleError.validation("cursor is for an unsupported operation")
        }
        switch (decoded.lastSeconds, decoded.lastNanoseconds) {
        case (.some, .none), (.none, .some):
            throw AppleError.validation("cursor has an invalid sort key")
        case (_, let nanos?):
            guard nanos >= 0 && nanos < 1_000_000_000 else {
                throw AppleError.validation("cursor has an invalid sort key")
            }
        default:
            break
        }
        return decoded
    }

    private func encodeCursor(_ cursor: ExactCursor) throws -> String {
        let data = try JSONEncoder().encode(cursor)
        let encoded = data.base64EncodedString()
        guard encoded.utf8.count <= ChatDB.exactCursorMaxBytes else {
            throw AppleError.upstream("Messages database identity values produce an oversized pagination cursor")
        }
        return encoded
    }

    /// Foundation may round JSON decimals through Double when decoding an Int64.
    /// Normalize numeric fields exactly before the typed decoder checks field types.
    private func validatedExactCursorData(_ data: Data) throws -> Data {
        guard let text = String(data: data, encoding: .utf8) else {
            throw AppleError.validation("cursor is malformed")
        }
        let bytes = Array(text.utf8)
        var index = 0
        let malformed = AppleError.validation("cursor is malformed")
        func whitespace(_ byte: UInt8) -> Bool {
            byte == 32 || byte == 9 || byte == 10 || byte == 13
        }
        func skipWhitespace() {
            while index < bytes.count && whitespace(bytes[index]) { index += 1 }
        }
        func take(_ token: UInt8) -> Bool {
            skipWhitespace()
            guard index < bytes.count, bytes[index] == token else { return false }
            index += 1
            return true
        }
        func stringRange() throws -> Range<Int> {
            let start = index
            guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw malformed }
            index += 1
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == UInt8(ascii: "\\") {
                    guard index < bytes.count else { throw malformed }
                    index += 1
                } else if byte == UInt8(ascii: "\"") {
                    return start..<index
                }
            }
            throw malformed
        }

        let allowed = Set(ExactCursor.CodingKeys.allCases.map(\.stringValue))
        var seen = Set<String>()
        var normalized = Data()
        var copied = 0
        guard take(UInt8(ascii: "{")) else { throw malformed }
        repeat {
            skipWhitespace()
            let name = try stringRange()
            guard let key = try? JSONDecoder().decode(String.self, from: Data(bytes[name])) else { throw malformed }
            guard allowed.contains(key) else { throw AppleError.validation("cursor contains an unknown field") }
            guard seen.insert(key).inserted else { throw AppleError.validation("cursor contains a duplicate field") }
            guard take(UInt8(ascii: ":")) else { throw malformed }
            skipWhitespace()
            guard index < bytes.count else { throw malformed }
            if bytes[index] == UInt8(ascii: "\"") {
                _ = try stringRange()
            } else {
                let start = index
                while index < bytes.count && !whitespace(bytes[index]) &&
                    bytes[index] != UInt8(ascii: ",") && bytes[index] != UInt8(ascii: "}") { index += 1 }
                let token = String(decoding: bytes[start..<index], as: UTF8.self)
                if token != "null" {
                    guard let value = Self.exactCursorInteger(token) else { throw malformed }
                    normalized.append(contentsOf: bytes[copied..<start])
                    normalized.append(contentsOf: String(value).utf8)
                    copied = index
                }
            }
        } while take(UInt8(ascii: ","))
        guard take(UInt8(ascii: "}")) else { throw malformed }
        skipWhitespace()
        guard index == bytes.count else { throw malformed }
        normalized.append(contentsOf: bytes[copied...])
        return normalized
    }

    private static func exactCursorInteger(_ token: String) -> Int64? {
        guard let match = token.wholeMatch(of: #/(-?)(0|[1-9][0-9]*)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?/#) else {
            return nil
        }
        let (_, sign, whole, fraction, exponent) = match.output
        if fraction == nil && exponent == nil { return Int64(token) }
        let digits = (String(whole) + (fraction.map(String.init) ?? "")).drop(while: { $0 == "0" })
        if digits.isEmpty { return 0 }

        // The cursor byte limit also bounds the largest meaningful decimal shift.
        guard let power = Int(exponent ?? "0"), (-exactCursorMaxBytes...exactCursorMaxBytes).contains(power) else { return nil }
        let integerDigits = digits.count + power - (fraction?.count ?? 0)
        guard (1...19).contains(integerDigits), digits.dropFirst(integerDigits).allSatisfy({ $0 == "0" }) else { return nil }
        let padding = String(repeating: "0", count: max(0, integerDigits - digits.count))
        return Int64(String(sign) + digits.prefix(integerDigits) + padding)
    }

    // MARK: - iMessage availability (oracle `_check_imessage_availability`)

    public struct Availability: Encodable {
        public let recipient: String
        public let available: Bool
        public let service: String    // "iMessage" | "SMS" | "none"
        public let is_email: Bool
        public let recommendation: String
        public let handles: [HandleStat]
        public struct HandleStat: Encodable {
            public let service: String?
            public let text_count: Int
            public let errors: Int
        }
    }

    public func availability(recipient: String) -> Availability {
        let isEmail = recipient.contains("@")
        var binds: [String]
        if isEmail {
            binds = [recipient]
        } else {
            let normalized = Fuzzy.normalizePhone(recipient)
            binds = normalized.isEmpty ? [] : ChatDB.phoneFormats(normalized)
        }

        var handleStats: [Availability.HandleStat] = []
        var hasIMessage = false
        if !binds.isEmpty {
            let placeholders = binds.enumerated().map { "?\($0.offset + 1)" }.joined(separator: ", ")
            let sql = """
                SELECT h.ROWID AS rowid, h.service AS service,
                       COUNT(m.guid) AS text_count,
                       COUNT(CASE WHEN m.error != 0 THEN 1 END) AS errors
                FROM handle h
                LEFT JOIN message m ON h.ROWID = m.handle_id
                WHERE h.id IN (\(placeholders))
                GROUP BY h.ROWID, h.service
                """
            let rows = (try? reader.rows(sql, binds)) ?? []
            for row in rows {
                let service = row.text("service")
                let textCount = Int(row.int("text_count") ?? 0)
                let errors = Int(row.int("errors") ?? 0)
                handleStats.append(.init(service: service, text_count: textCount, errors: errors))
                if errors < textCount, service == "iMessage" || service == "iMessageLite" {
                    hasIMessage = true
                }
            }
        }

        let service: String
        let recommendation: String
        if hasIMessage {
            service = "iMessage"
            recommendation = "✅ \(recipient) has iMessage available - messages will be sent via iMessage"
        } else if recipient.contains(where: { $0.isASCII && $0.isNumber }) { // oracle uses ASCII isdigit()
            service = "SMS"
            recommendation = "📱 \(recipient) does not have iMessage - messages will automatically fall back to SMS/RCS"
        } else {
            service = "none"
            recommendation = "❌ \(recipient) does not have iMessage and SMS is not available for email addresses"
        }
        return Availability(recipient: recipient, available: hasIMessage, service: service,
                            is_email: isEmail, recommendation: recommendation, handles: handleStats)
    }

    // MARK: - DB access diagnostic (oracle `check_messages_db_access`)

    public struct DBCheck: Encodable {
        public let path: String
        public let exists: Bool
        public let readable: Bool
        public let connected: Bool
        public let table_count: Int?
        public let has_message_table: Bool
        public let has_handle_table: Bool
        public let has_chat_table: Bool
        public let message_count: Int?
    }

    /// Diagnose chat.db access WITHOUT a temp copy (mirrors the oracle's direct open —
    /// the point is whether direct access works).
    public static func diagnose(path: String = ChatDB.defaultPath()) -> DBCheck {
        let exists = FileManager.default.fileExists(atPath: path)
        var readable = false, connected = false
        var tableCount: Int? = nil, msgCount: Int? = nil
        var hasMsg = false, hasHandle = false, hasChat = false
        if exists, let h = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) {
            readable = true
            try? h.close()
        }
        if exists, let db = try? SQLiteReader(path: path, copyToTemp: false) {
            connected = true
            if let r = try? db.query("SELECT count(*) AS c FROM sqlite_master"), let c = r.first?["c"] ?? nil {
                tableCount = Int(c)
            }
            if let t = try? db.query("SELECT name FROM sqlite_master WHERE type='table' AND name IN ('message','handle','chat')") {
                let names = Set(t.compactMap { $0["name"] ?? nil })
                hasMsg = names.contains("message"); hasHandle = names.contains("handle"); hasChat = names.contains("chat")
            }
            if let c = try? db.query("SELECT COUNT(*) AS c FROM message"), let v = c.first?["c"] ?? nil {
                msgCount = Int(v)
            }
        }
        return DBCheck(path: path, exists: exists, readable: readable, connected: connected,
                       table_count: tableCount, has_message_table: hasMsg, has_handle_table: hasHandle,
                       has_chat_table: hasChat, message_count: msgCount)
    }
}

extension ChatDB {
    /// The caller holds one bounded read transaction for root selection, enumeration and membership checks.
    /// Resolves the saved child used by either a group or a witnessed DM.
    mutating func replyThreadWitness(chatID: Int64, rootGUID: String, part: Int, childGUID: String) throws -> (rowID: Int64, body: String, isFromMe: Bool) {
        let id = try exactReplyGUIDRowid(try validateOpaqueGUID(childGUID, name: "witness-reply-guid"))
        // The pinned GUID lookup already proved exclusive text ownership.
        // Check service and strict membership together in this same snapshot.
        try validateNestedReplyMembership(chatRowid: chatID, messageRowid: id, requiringUnlinkedRoot: false,
                                          requiringIMessage: true)
        if !(reader is SQLiteReadTransaction),
           try !exactReplyResultBelongsToChat(messageRowid: id, guid: childGUID, chatRowid: chatID) {
            throw AppleError.validation("The witness must be an iMessage belonging exclusively to the selected conversation.")
        }
        let (_, reply) = try exactGet(chat: .rowid(chatID), message: .rowid(id), forNativeAction: true, replyProof: true)
        guard reply.message_guid?.utf8.elementsEqual(childGUID.utf8) == true, reply.thread_originator.available,
              reply.thread_originator.message_guid?.utf8.elementsEqual(rootGUID.utf8) == true,
              reply.thread_originator.native_part == part, let body = reply.body else {
            throw AppleError.validation("The witness must be an existing text reply to this exact root and part.")
        }
        return (id, body, reply.is_from_me)
    }

    private func threadGUIDRowid(_ guid: String, in table: MessagesNativeTargetLookup.GUIDTable = .message) throws -> Int64? {
        guard !guid.isEmpty, !guid.utf8.contains(0) else {
            throw AppleError.validation("reply GUID is empty or contains NUL")
        }
        let rows = try reader.rows(MessagesNativeTargetLookup.guidOwnerQuery(for: guid, in: table),
                                   [guid], trailingBlob: Data(guid.utf8))
        if rows.isEmpty { return nil }
        if rows.first?.text("kind") == "limit" {
            throw AppleError.validation("reply GUID ownership exceeded the numeric candidate limit")
        }
        guard rows.count == 1,
              case .integer(let rowid)? = rows[0].values["rowid"], rowid > 0,
              rows[0].values["kind"] == .text("text") else {
            throw AppleError.validation("reply \(table.rawValue) GUID must identify one exact row")
        }
        return rowid
    }

    // SQLite interprets BLOB-to-INTEGER casts using the database encoding. In
    // UTF-16 stores, also check the ASCII integer prefix of malformed join keys.
    // These are index-range reads over BLOB keys only. An ordinary integer
    // membership never contributes an entry. The page's transaction limits apply.
    private func threadBlobJoinIDs(table: String, column: String) throws -> Set<Int64> {
        let key = table + "." + column
        if let cached = snapshotBlobIDs?.withLock({ $0[key] }) { return cached }
        let encoding = MessagesNativeTargetLookup.StoredTextEncoding.probe
        let rows = try reader.rows("""
            SELECT \(column) AS key FROM \(table)
            WHERE \(encoding) != x'41' AND (
                (\(column)>=x'09' AND \(column)<x'0e') OR
                (\(column)>=x'20' AND \(column)<x'21') OR
                (\(column)>=x'2b' AND \(column)<x'2c') OR
                (\(column)>=x'30' AND \(column)<x'3a'))
            """, [])
        var ids = Set<Int64>()
        for row in rows {
            guard case .blob(let bytes)? = row.values["key"] else {
                throw AppleError.validation("reply thread join key could not be verified")
            }
            let token = bytes.drop(while: { (9...13).contains($0) || $0 == 32 })
            let digits = token.first == 43 ? token.dropFirst() : token
            var id: Int64 = 0
            for byte in digits {
                guard (48...57).contains(byte) else { break }
                let digit = Int64(byte - 48)
                if id > (Int64.max - digit) / 10 { id = .max; break }
                id = id * 10 + digit
            }
            if id > 0 { ids.insert(id) }
        }
        snapshotBlobIDs?.withLock { [ids] in $0[key] = ids }
        return ids
    }

    func requireUnambiguousReplyMessageKey(_ id: Int64) throws {
        guard try !threadBlobJoinIDs(table: "chat_message_join", column: "message_id").contains(id) else {
            throw AppleError.validation("reply message membership is ambiguous")
        }
    }

    private struct ThreadBlobJoinIDs {
        let chatsByMessage: Set<Int64>
        let attachmentsByMessage: Set<Int64>
        let ownersByAttachment: Set<Int64>
    }

    private enum ThreadMembership { case elsewhere, exclusive, ambiguous }

    private func threadMembership(messageID: Int64, chatID: Int64, blobIDs: ThreadBlobJoinIDs) throws -> ThreadMembership {
        if blobIDs.chatsByMessage.contains(messageID) { return .ambiguous }
        let predicate = MessagesNativeTargetLookup.membershipPredicate(column: "j.message_id", id: messageID)
        let rows = try reader.rows("""
            SELECT CASE WHEN typeof(j.chat_id)='integer' AND j.chat_id>0
                         AND typeof(j.message_id)='integer' AND j.message_id=CAST(?1 AS INTEGER)
                        THEN c.ROWID END AS owner
            FROM chat_message_join j LEFT JOIN chat c ON c.ROWID=j.chat_id
            WHERE \(predicate) LIMIT 2
            """, [String(messageID)])
        guard rows.count == 1, case .integer(let owner)? = rows[0].values["owner"] else { return .ambiguous }
        return owner == chatID ? .exclusive : .elsewhere
    }

    private func replyAttachmentHasUniqueOwner(guid: String, attachmentID: Int64, messageID: Int64, ownersByAttachment: Set<Int64>) throws -> Bool {
        if ownersByAttachment.contains(attachmentID) { return false }
        guard try threadGUIDRowid(guid, in: .attachment) == attachmentID else { return false }
        let membership = MessagesNativeTargetLookup.membershipPredicate(column: "attachment_id", id: attachmentID)
        let owners = try reader.rows("SELECT message_id, attachment_id FROM message_attachment_join WHERE \(membership) LIMIT 2",
                                     [String(attachmentID)])
        return owners.count == 1 && owners[0].values["message_id"] == .integer(messageID)
            && owners[0].values["attachment_id"] == .integer(attachmentID)
    }

    private func threadAttachmentGUIDs(for messageID: Int64, hasGUID: Bool, blobIDs: ThreadBlobJoinIDs) throws -> [String] {
        guard !blobIDs.attachmentsByMessage.contains(messageID) else {
            throw AppleError.validation("reply thread attachment membership is ambiguous")
        }
        let membership = MessagesNativeTargetLookup.membershipPredicate(column: "j.message_id", id: messageID)
        let guid = hasGUID
            ? "CASE WHEN typeof(a.guid)='text' THEN CAST(a.guid AS BLOB) END" : "NULL"
        let edges = try reader.rows("""
            SELECT CASE WHEN typeof(j.message_id)='integer' THEN j.message_id END AS message_id,
                   CASE WHEN typeof(j.attachment_id)='integer' THEN j.attachment_id END AS attachment_id,
                   a.ROWID AS owner, \(guid) AS guid,
                   \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS encoding
            FROM message_attachment_join j LEFT JOIN attachment a ON a.ROWID=j.attachment_id
            WHERE \(membership) ORDER BY a.ROWID
            """, [String(messageID)])
        return try edges.map { edge in
            let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: edge.values["encoding"])
            guard edge.values["message_id"] == .integer(messageID),
                  case .integer(let id)? = edge.values["attachment_id"], id > 0, edge.values["owner"] == .integer(id),
                  let guid = try encoding.exactText(edge.values["guid"]), !guid.isEmpty,
                  try replyAttachmentHasUniqueOwner(guid: guid, attachmentID: id, messageID: messageID, ownersByAttachment: blobIDs.ownersByAttachment) else {
                throw AppleError.validation("reply thread attachment membership is ambiguous")
            }
            return guid
        }
    }

    private struct ThreadSourceMessage {
        let guid: String
        let isFromMe: Bool
        let linkage: ExactThreadOriginator
        let archive: NativeMessageParts.Decoded
        let hasArchive: Bool
        let body: String?
    }

    // Called after proving exclusive chat membership. Only a reply uses its whole body.
    private func threadMessage(_ id: Int64, replyFiles: [String]? = nil) throws -> ThreadSourceMessage {
        let bodyColumn = replyFiles == nil ? "NULL AS text" : Self.replyTextColumn("text", as: "text")
        let rows = try reader.rows("""
            SELECT \(Self.replyTextColumn("guid", as: "message_guid")), \(bodyColumn),
                   \(Self.replyTextColumn("thread_originator_guid", as: "thread_originator_guid")),
                   \(Self.replyTextColumn("thread_originator_part", as: "thread_originator_part")),
                   \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding,
                   m.is_from_me, typeof(m.attributedBody) AS archive_type,
                   CASE WHEN typeof(m.attributedBody)='blob' THEN m.attributedBody END AS attributedBody
            FROM message m WHERE m.ROWID=CAST(?1 AS INTEGER)
            """, [String(id)])
        guard let raw = rows.first else { throw AppleError.notFound("reply thread message not found") }
        let row = try Self.decodeReplyText(raw, requireTextOrNull: true)
        let owner = strictReplyOwnership(row.values["is_from_me"])
        guard owner.known else { throw AppleError.validation("reply message authorship is unavailable") }
        guard let guid = row.text("message_guid"), !guid.isEmpty else {
            throw AppleError.validation("reply message GUID is unavailable")
        }
        guard let type = row.text("archive_type"), type == "blob" || type == "null" else {
            throw AppleError.validation("reply thread message archive has an invalid storage type")
        }
        let archive = NativeMessageParts.decode(row.data("attributedBody"), requireExactText: true)
        let body = replyFiles.flatMap { files in
            row.text("text") ?? archive.text ?? (type == "null" && !files.isEmpty ? "" : nil)
        }
        return ThreadSourceMessage(guid: guid, isFromMe: owner.isFromMe,
                                   linkage: Self.exactThreadOriginator(row, columnsAvailable: true, opaquePartSuffix: true),
                                   archive: archive, hasArchive: type == "blob", body: body)
    }

    static func validateThreadReadBounds(part: Int, after: Int64, limit: Int) throws {
        guard (1...100).contains(limit), after >= 0, (0...Int(Int32.max)).contains(part) else {
            throw AppleError.validation("invalid reply thread page or part")
        }
    }

    mutating func readReplyThread(chatGUID: String, rootGUID: String, part: Int,
                                  after: Int64, limit: Int) throws -> ThreadReadPage {
        try Self.validateThreadReadBounds(part: part, after: after, limit: limit)
        _ = try requiredColumns("chat", ["ROWID", "guid"])
        _ = try requiredColumns("message", ["ROWID", "guid", "text", "attributedBody", "is_from_me",
                                            "thread_originator_guid", "thread_originator_part"])
        _ = try requiredColumns("chat_message_join", ["chat_id", "message_id"])
        _ = try requiredColumns("message_attachment_join", ["message_id", "attachment_id"])
        let hasFileGUID = try requiredColumns("attachment", ["ROWID"]).contains("guid")
        guard let chatID = try threadGUIDRowid(try validateOpaqueGUID(chatGUID, name: "chat-guid"), in: .chat) else {
            throw AppleError.notFound("reply thread conversation not found")
        }
        guard let rootID = try threadGUIDRowid(try validateOpaqueGUID(rootGUID, name: "root-guid")) else {
            throw AppleError.notFound("reply thread root message not found")
        }
        let blobIDs = try ThreadBlobJoinIDs(
            chatsByMessage: threadBlobJoinIDs(table: "chat_message_join", column: "message_id"),
            attachmentsByMessage: threadBlobJoinIDs(table: "message_attachment_join", column: "message_id"),
            ownersByAttachment: threadBlobJoinIDs(table: "message_attachment_join", column: "attachment_id")
        )
        guard try threadMembership(messageID: rootID, chatID: chatID, blobIDs: blobIDs) == .exclusive else {
            throw AppleError.validation("reply thread message must belong to exactly one conversation")
        }
        let message = try threadMessage(rootID)
        guard message.guid.utf8.elementsEqual(rootGUID.utf8), message.linkage.reason == "no-linkage" else {
            throw AppleError.validation("the selected message must be the thread root in the exact conversation")
        }
        let decoded = message.archive
        guard decoded.nativePartsAvailable, let archive = decoded.text,
              let parts = decoded.nativeParts,
              NativeMessageParts.hasUnambiguousIndex(part, among: parts, text: archive) else {
            throw AppleError.validation("root part could not be identified")
        }
        let matches = parts.filter { $0.index == part }
        guard matches.count == 1, let native = matches.first, !native.utf16Ranges.isEmpty else {
            throw AppleError.validation("root part could not be identified")
        }
        let units = Array(archive.utf16)
        var body = ""
        var end = 0
        for range in native.utf16Ranges {
            guard range.location >= end, range.location <= units.count, range.length >= 0,
                  range.length <= units.count - range.location else { throw AppleError.validation("invalid root part range") }
            end = range.location + range.length
            let slice = units[range.location..<end]
            let fragment = String(decoding: slice, as: UTF16.self)
            guard fragment.utf16.elementsEqual(slice) else { throw AppleError.validation("invalid root part text") }
            body += fragment
        }
        let rootFiles = try threadAttachmentGUIDs(for: rootID, hasGUID: hasFileGUID, blobIDs: blobIDs)
        let archivedFiles = parts.compactMap(\.attachmentGUID).map { Data($0.utf8) }
        guard archivedFiles.count == rootFiles.count, Set(archivedFiles) == Set(rootFiles.map { Data($0.utf8) }) else {
            throw AppleError.validation("root attachment membership disagrees with the decoded message")
        }
        let root = ThreadReadMessage(message_rowid: rootID, message_guid: rootGUID, is_from_me: message.isFromMe,
                                     body: body, attachment_guids: native.attachmentGUID.map { [$0] } ?? [],
                                     join_only_attachment_guids: nil)
        // A plausible link with the wrong storage type must reach validation;
        // dropping it here could produce an apparently complete, empty thread.
        // BLOBs may contain either the store's native text bytes or UTF-8.
        let partKey = String(part)
        // A UTF-16LE colon ends in 3a 00. Its byte-prefix successor is 3a 01,
        // while the encoded semicolon would include unrelated 3a xx neighbors.
        let littleEndianUpper = MessagesNativeTargetLookup.blobLiteral(partKey.utf8.flatMap { [$0, UInt8(0)] } + [0x3a, 0x01])
        // SQLite compares numeric keys differently from text on an untyped column.
        // Probe the numeric segment only for a numeric root, then check the actual spelling.
        let numericParent = Double(rootGUID) == nil ? "" : """
            OR (m.thread_originator_guid COLLATE BINARY < ''
                AND typeof(m.thread_originator_guid) IN ('integer','real')
                AND CAST(m.thread_originator_guid AS BLOB) = CAST(?1 AS BLOB))
            """
        let batchSize = max(32, limit + 1)
        let candidatesSQL = """
            SELECT m.ROWID AS id,
                   typeof(m.thread_originator_guid) AS parent_type, typeof(m.thread_originator_part) AS part_type
            FROM message m
            WHERE ((typeof(m.thread_originator_guid) IN ('text','blob') AND
                    m.thread_originator_guid COLLATE BINARY IN (?1, CAST(?1 AS BLOB), ?4)) \(numericParent))
              AND ((typeof(m.thread_originator_part) IN ('text','blob') AND (
                       CAST(m.thread_originator_part AS BLOB)=CAST(?2 AS BLOB) OR
                       (CAST(m.thread_originator_part AS BLOB)>=CAST(?2 || ':' AS BLOB) AND
                        CAST(m.thread_originator_part AS BLOB)<CASE WHEN \(MessagesNativeTargetLookup.StoredTextEncoding.probe)=x'4100'
                            THEN \(littleEndianUpper) ELSE CAST(?2 || ';' AS BLOB) END)))
                   OR (typeof(m.thread_originator_part)='blob' AND (
                       m.thread_originator_part=\(MessagesNativeTargetLookup.blobLiteral(Array(partKey.utf8))) OR
                       (m.thread_originator_part>=\(MessagesNativeTargetLookup.blobLiteral(Array((partKey + ":").utf8))) AND
                        m.thread_originator_part<\(MessagesNativeTargetLookup.blobLiteral(Array((partKey + ";").utf8))))))
                   OR (typeof(m.thread_originator_part) IN ('integer','real') AND
                       m.thread_originator_part = CAST(?2 AS INTEGER)))
              AND m.ROWID > CAST(?3 AS INTEGER)
            ORDER BY m.ROWID LIMIT \(batchSize)
            """
        var cursor = after
        var replies: [ThreadReadMessage] = []
        while true {
            let ids = try reader.rows(candidatesSQL, [rootGUID, partKey, String(cursor)], trailingBlob: Data(rootGUID.utf8))
            for row in ids {
                let id = try requiredPositiveRowid(row, "id")
                cursor = id
                let membership = try threadMembership(messageID: id, chatID: chatID, blobIDs: blobIDs)
                if membership == .elsewhere { continue }
                if replies.count == limit {
                    return ThreadReadPage(chat_guid: chatGUID, root_part: part, root: root, replies: replies,
                                          next_after_rowid: replies.last?.message_rowid)
                }
                guard membership == .exclusive else {
                    throw AppleError.validation("reply thread message must belong to exactly one conversation")
                }
                guard row.text("parent_type") == "text", row.text("part_type") == "text" else {
                    throw AppleError.validation("reply thread linkage has an invalid storage type")
                }
                let files = try threadAttachmentGUIDs(for: id, hasGUID: hasFileGUID, blobIDs: blobIDs)
                let reply = try threadMessage(id, replyFiles: files)
                guard try threadGUIDRowid(reply.guid) == id,
                      reply.linkage.available, reply.linkage.native_part == part,
                      reply.linkage.message_guid?.utf8.elementsEqual(rootGUID.utf8) == true else {
                    throw AppleError.validation("reply thread membership is ambiguous")
                }
                let hasArchive = reply.hasArchive
                if hasArchive {
                    guard let nativeParts = reply.archive.nativeParts else {
                        throw AppleError.validation("reply attachment membership requires a readable message archive")
                    }
                    let joined = Set(files.map { Data($0.utf8) })
                    let archived = nativeParts.compactMap(\.attachmentGUID).map { Data($0.utf8) }
                    guard archived.count == files.count, joined == Set(archived) else {
                        throw AppleError.validation("reply attachment membership disagrees with the decoded message")
                    }
                }
                replies.append(ThreadReadMessage(message_rowid: id, message_guid: reply.guid, is_from_me: reply.isFromMe,
                                                 body: reply.body, attachment_guids: hasArchive ? files : [],
                                                 join_only_attachment_guids: !hasArchive && !files.isEmpty ? files : nil))
            }
            if ids.count < batchSize { break }
        }
        return ThreadReadPage(chat_guid: chatGUID, root_part: part, root: root, replies: replies, next_after_rowid: nil)
    }
}
