import AppleKit
import Foundation

/// A second way to identify a pending, single incoming image. Some Messages
/// builds expose a named button but never select it after URL navigation.
/// Read both flanking messages in the same snapshot. Never log their names.
struct MessagesAttachmentImageIdentity: Equatable {
    enum Failure: Error { case noNeighbor }

    struct File: Equatable {
        let message: Int64
        let attachment: Int64
        let name: String
    }

    let left: File
    let target: File
    let right: File
    var previous: String { left.name }
    var name: String { target.name }
    var next: String { right.name }
    private static let drift = MessagesAXNavigationError.targetDrift

    static func valid(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.utf8.count <= 180, parts.count == 2, ["heic", "jpeg", "png"].contains(parts[1]),
              parts[0].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return false }
        return UUID(uuidString: String(parts[0].suffix(36))) != nil
    }

    static func read(payload: MessagesAttachmentRetrievalRequest, databasePath: String,
                     deadline: WorkerDeadline) throws -> Self? {
        guard !payload.isFromMe, payload.membershipCount == 1 else { return nil }
        return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
            limits: .init(timeout: 5, rows: 101_024, bytes: 32 * 1024 * 1024, valueBytes: 65_536),
            isCancelled: { deadline.expired }) { scope in
            let items = try MessagesAttachmentTargetSnapshot.read(in: scope, chatRowid: payload.chatRowid,
                chatGUID: payload.chatGUID, messageRowid: payload.messageRowid, messageGUID: payload.messageGUID)
            guard let item = items.first, items.count == 1, item.identity.guid == Data(payload.selectedAttachmentGUID.utf8),
                  let membership = MessagesAttachmentMembership(items.map(\.identity)), payload.matches(membership)
            else { throw drift }
            guard item.transfer.raw == 0, let path = item.filename,
                  let leaf = path.split(separator: "/").last, valid(String(leaf)) else { return nil }
            _ = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: "message",
                required: ["date", "associated_message_type"], unsupported: drift)
            _ = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: "attachment",
                required: ["transfer_name", "filename", "mime_type"], unsupported: drift)
            let left = try neighbor(in: scope, payload: payload, before: true)
            let right = try neighbor(in: scope, payload: payload, before: false)
            let target = File(message: payload.messageRowid, attachment: item.identity.rowid, name: String(leaf))
            let result = Self(left: left, target: target, right: right)
            try result.checkNames(in: scope)
            return result
        }
    }

    private static func neighbor(in scope: SQLiteReadTransaction, payload: MessagesAttachmentRetrievalRequest,
                                 before: Bool) throws -> File {
        let order = before ? "DESC" : "ASC"
        let comparison = before ? "<=" : ">="
        var ids: [Int64] = []
        var dates = Set<Int64>()
        // Include the target to reject a tie on either side. Do not skip
        // an intervening text message in search of a convenient file.
        try scope.forEachRow("""
            SELECT m._rowid_ AS id, m.date AS stamp FROM chat_message_join j
            JOIN message m ON m._rowid_=j.message_id
            WHERE j.chat_id=CAST(?1 AS INTEGER) AND m.associated_message_type=0
              AND m.date \(comparison) (SELECT date FROM message WHERE _rowid_=CAST(?2 AS INTEGER))
            ORDER BY m.date \(order) LIMIT 3
            """, [String(payload.chatRowid), String(payload.messageRowid)]) { row in
            guard case .integer(let id)? = row.values["id"], id > 0,
                  case .integer(let stamp)? = row.values["stamp"], dates.insert(stamp).inserted else { throw drift }
            ids.append(id)
        }
        guard ids.first == payload.messageRowid else { throw drift }
        guard ids.count >= 2 else { throw Failure.noNeighbor }
        let id = ids[1]
        var result: File?
        try scope.forEachRow("""
            SELECT j.attachment_id AS aid, c.chat_id AS cid, a.transfer_name AS name FROM message_attachment_join j
            LEFT JOIN attachment a ON a._rowid_=j.attachment_id
            LEFT JOIN chat_message_join c ON c.message_id=j.message_id
            WHERE j.message_id=CAST(?1 AS INTEGER) LIMIT 2
            """, [String(id)]) { row in
            guard result == nil, case .integer(let aid)? = row.values["aid"], aid > 0,
                  case .integer(payload.chatRowid)? = row.values["cid"], case .text(let label)? = row.values["name"],
                  (10...180).contains(label.utf8.count),
                  label.utf8.allSatisfy({ (32...126).contains($0) && $0 != 44 && $0 != 47 }) else { throw drift }
            result = File(message: id, attachment: aid, name: label)
        }
        guard let result else { throw Failure.noNeighbor }
        return result
    }

    /// Transfer names are not identifiers. Refuse colliding names and UUIDs
    /// anywhere in the store, including attachments outside the three joins.
    private func checkNames(in scope: SQLiteReadTransaction) throws {
        let files = [left, target, right]
        let names = Set(files.map { $0.name.lowercased() })
        guard names.count == 3, let stem = name.split(separator: ".").first else { throw Self.drift }
        let token = stem.suffix(36).lowercased()
        var found = Set<Int64>()
        var rows = 0
        for file in files {
            var count = 0
            try scope.forEachRow("""
                SELECT j.message_id AS mid, a.mime_type AS mime
                FROM message_attachment_join j JOIN attachment a ON a._rowid_=j.attachment_id
                WHERE j.attachment_id=CAST(?1 AS INTEGER) LIMIT 2
                """, [String(file.attachment)]) { row in
                guard case .integer(file.message)? = row.values["mid"], case .text(let mime)? = row.values["mime"],
                      ["image/heic", "image/jpeg", "image/png"].contains(mime) else { throw Self.drift }
                count += 1
            }
            guard count == 1 else { throw Self.drift }
        }
        try scope.forEachRow("SELECT _rowid_ AS id, filename, transfer_name FROM attachment LIMIT 100001", []) { row in
            rows += 1
            guard rows <= 100_000, case .integer(let id)? = row.values["id"] else { throw Self.drift }
            for key in ["filename", "transfer_name"] {
                switch row.values[key] {
                case .null?: continue
                case .text(let raw)?:
                    let lower = raw.lowercased()
                    if lower.contains(token), id != target.attachment { throw Self.drift }
                    let leaf = key == "filename" ? String(raw.split(separator: "/").last ?? "") : raw
                    if names.contains(leaf.lowercased()) {
                        guard files.contains(where: { $0.attachment == id && $0.name.utf8.elementsEqual(leaf.utf8) })
                        else { throw Self.drift }
                        if key == "transfer_name" { found.insert(id) }
                    }
                default: throw Self.drift
                }
            }
        }
        guard found.count == 3 else { throw Self.drift }
    }
}
