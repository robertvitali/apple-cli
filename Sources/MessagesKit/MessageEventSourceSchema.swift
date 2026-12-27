import AppleKit
import CoreFoundation
import CryptoKit
import Foundation

typealias EventSourceTextEncoding = MessagesNativeTargetLookup.StoredTextEncoding

extension EventSourceTextEncoding {
    init(eventSnapshot db: SQLiteReadTransaction) throws {
        let row = try MessagesNativeTargetLookup.one(db, "SELECT \(Self.probe) AS encoding", [])
        try self.init(probe: row.values["encoding"])
    }

    func validatedEventBytes(_ stored: Data) throws -> Data? {
        if self == .utf8 { return stored.isValidEventSourceUTF8 ? stored : nil }
        return try eventBytes(stored)
    }

    /// Return the journal's UTF-8 representation without repairing malformed source text.
    func eventBytes(_ stored: Data) throws -> Data? {
        if self == .utf8 || stored.isEmpty { return stored }
        guard stored.count.isMultiple(of: 2) else { return nil }
        let encoding = self == .utf16LittleEndian ? CFStringBuiltInEncodings.UTF16LE : .UTF16BE
        let utf8 = CFStringBuiltInEncodings.UTF8.rawValue
        let limit = 8 << 20
        return try stored.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            // Opposite-endian text may need a temporary copy. Limit that copy
            // to one chunk, keeping a surrogate pair together at each boundary.
            func convert(into output: UnsafeMutableBufferPointer<UInt8>?) -> Int? {
                let bytes = source.bindMemory(to: UInt8.self)
                var position = 0
                var total = 0
                while position < bytes.count {
                    var length = min(32 << 10, bytes.count - position)
                    if length < bytes.count - position {
                        let last = source.loadUnaligned(fromByteOffset: position + length - 2, as: UInt16.self)
                        let unit = self == .utf16LittleEndian ? UInt16(littleEndian: last) : UInt16(bigEndian: last)
                        if (0xd800...0xdbff).contains(unit) { length += 2 }
                    }
                    let chunk = UnsafeBufferPointer(rebasing: bytes[position..<(position + length)])
                    guard let text = CFStringCreateWithBytesNoCopy(nil, chunk.baseAddress, chunk.count,
                                                                   encoding.rawValue, false, kCFAllocatorNull),
                          CFStringGetLength(text) == length / 2 else { return nil }
                    let range = CFRange(location: 0, length: length / 2)
                    let remaining = output.map { UnsafeMutableBufferPointer(rebasing: $0[total...]) }
                    var size = 0
                    guard CFStringGetBytes(text, range, utf8, 0, false, remaining?.baseAddress,
                                           remaining?.count ?? 0, &size) == range.length,
                          size <= (remaining?.count ?? Int.max) else { return nil }
                    total = min(limit + 1, total + size)
                    position += length
                }
                return total
            }
            // Measure the complete field so malformed data after a large prefix
            // keeps its status. Allocate canonical output only for a valid size.
            guard let count = convert(into: nil) else { return nil }
            guard count <= limit else { throw SQLiteReadTransaction.Failure.valueLimit }
            var output = Data(count: count)
            let written = output.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                convert(into: buffer.bindMemory(to: UInt8.self))
            }
            return written == count ? output : nil
        }
    }
}

/// The v1 source fingerprint covers the stored schema, independently of its physical layout.
struct MessageEventSourceSchema {
    enum Failure: Error { case schemaCapacity, invalidSourceSchema }

    let digest: Data
    let hasAttachment: Bool
    let hasEdge: Bool
    var canReadAttachments: Bool { hasAttachment && hasEdge }

    /// Allow the 4,096 catalog objects plus room for planner statistics and the pin query.
    /// Apply this to every new source connection, including the final schema recheck.
    static func withSnapshot<T>(path: String, limits: SQLiteReadTransaction.Limits,
                                isCancelled: @escaping () -> Bool,
                                _ body: (SQLiteReadTransaction) throws -> T) throws -> T {
        var bounded = limits
        // SQLite parses the source catalog before our 2 MiB serialized-catalog check.
        // Sampling its parsed schema also covers wide definitions below the setup row limit.
        bounded.snapshotSchemaBytes = min(limits.snapshotSchemaBytes ?? 128 << 20, 128 << 20)
        // The source file header can request a much larger cache for the membership scans.
        // SQLite can load planner statistics before it applies the connection's cache target.
        bounded.snapshotCacheBytes = min(limits.snapshotCacheBytes ?? 16 << 20, 16 << 20)
        bounded.pageCacheKiB = min(limits.pageCacheKiB ?? 2048, 2048)
        bounded.allowsUnlikelyHint = true
        bounded.snapshotSetupRows = min(limits.snapshotSetupRows ?? 8192, 8192)
        // Two unfiltered passes may each walk 250,000 memberships. Count actual
        // full scans across the snapshot, including repeated inner join scans
        // chosen from stale statistics. Indexed lookups do not spend this budget.
        bounded.fullScanSteps = min(limits.fullScanSteps ?? 2_000_000, 2_000_000)
        do {
            return try SQLiteReader.withBoundedReadTransaction(path: path, limits: bounded,
                                                               isCancelled: isCancelled, body)
        } catch SQLiteReadTransaction.Failure.snapshotSetupLimit {
            throw Failure.schemaCapacity
        } catch SQLiteReadTransaction.Failure.fullScanLimit {
            throw MessageEventCaptureLimit.sourceScanSteps
        }
    }

    // A 2 MiB canonical catalog can occupy up to 4 MiB of UTF-16 storage.
    // Allow another MiB for row metadata and preflight query-plan results.
    static let catalogReadBytes = 5 << 20

    /// Qualify the actual read plans in the same snapshot before reserving a stream slot.
    static func preflight(path: String, isCancelled: @escaping () -> Bool,
                          qualify: (SQLiteReadTransaction, Self) throws -> Void) throws -> Self {
        // The catalog has at most 4,096 rows. The remaining allowance is shared by
        // physical-column and query-plan checks. No source messages are fetched here.
        try withSnapshot(path: path, limits: .init(
            timeout: 5, rows: 8192, bytes: catalogReadBytes, valueBytes: 1 << 20), isCancelled: isCancelled) { db in
            let schema = try read(db)
            try qualify(db, schema)
            return schema
        }
    }

    static func read(_ db: SQLiteReadTransaction) throws -> Self {
        let encoding = try EventSourceTextEncoding(eventSnapshot: db)
        let unitBytes = encoding == .utf8 ? 1 : 2
        let sql = """
            SELECT CASE WHEN typeof(type)='text' AND length(CAST(type AS BLOB)) BETWEEN 1 AND \(7 * unitBytes) THEN CAST(type AS BLOB) END AS kind,
                   CASE WHEN typeof(name)='text' AND length(CAST(name AS BLOB)) BETWEEN 1 AND \(1024 * unitBytes) THEN CAST(name AS BLOB) END AS name,
                   CASE WHEN typeof(tbl_name)='text' AND length(CAST(tbl_name AS BLOB)) BETWEEN 1 AND \(1024 * unitBytes) THEN CAST(tbl_name AS BLOB) END AS owner,
                   typeof(sql) AS ddl_kind,
                   CASE WHEN typeof(sql)='text' AND length(CAST(sql AS BLOB))<=\(32768 * unitBytes) THEN CAST(sql AS BLOB) END AS ddl,
                   CASE WHEN type IN ('table','view') THEN CASE name COLLATE NOCASE
                       WHEN 'attachment' THEN 1 WHEN 'message_attachment_join' THEN 2 ELSE 0 END ELSE 0 END AS attachment_object
            FROM main.sqlite_schema
            """
        let kinds = Set(["table", "view", "index", "trigger"].map { Data($0.utf8) })
        var leaves: [Data] = []
        var byteCount = 0
        var attachment = false
        var edge = false
        try db.forEachRow(sql) { row in
            func bytes(_ field: String, limit: Int) throws -> Data {
                guard case .blob(let raw)? = row.values[field], let value = try encoding.eventBytes(raw),
                      value.count <= limit else { throw Failure.schemaCapacity }
                return value
            }
            let kind = try bytes("kind", limit: 7)
            guard leaves.count < 4096, kinds.contains(kind),
                  case .integer(let object)? = row.values["attachment_object"] else { throw Failure.schemaCapacity }
            var leaf = SHA256()
            func append(_ tag: UInt8, _ bytes: Data) throws {
                byteCount += 9 + bytes.count
                guard byteCount <= 2 << 20 else { throw Failure.schemaCapacity }
                leaf.update(data: [tag])
                withUnsafeBytes(of: Int64(bytes.count).bigEndian) { leaf.update(bufferPointer: $0) }
                leaf.update(data: bytes)
            }
            try append(1, kind)
            try append(2, bytes("name", limit: 1024))
            try append(3, bytes("owner", limit: 1024))
            switch (row.values["ddl_kind"], row.values["ddl"]) {
            case (.text("text")?, .blob?): try append(4, bytes("ddl", limit: 32768))
            case (.text("null")?, .null?): try append(5, Data())
            default: throw Failure.schemaCapacity
            }
            leaves.append(Data(leaf.finalize()))
            attachment = attachment || object == 1
            edge = edge || object == 2
        }
        var digest = SHA256()
        digest.update(data: Data("messages-source-schema-v1".utf8))
        withUnsafeBytes(of: Int64(leaves.count).bigEndian) { digest.update(bufferPointer: $0) }
        for leaf in leaves.sorted(by: { $0.lexicographicallyPrecedes($1) }) { digest.update(data: leaf) }
        return Self(digest: Data(digest.finalize()), hasAttachment: attachment, hasEdge: edge)
    }

    /// If either attachment table is missing, validate the surviving object before
    /// reporting missing-schema availability. A full pair is validated by the capture query.
    func validatePartialPair(_ db: SQLiteReadTransaction, attachmentFields: Set<String>) throws {
        guard !canReadAttachments else { return }
        if hasAttachment {
            _ = try MessagesAttachmentSnapshot.storedColumns(in: db, table: "attachment", required: [],
                optional: attachmentFields, unsupported: Failure.invalidSourceSchema)
        }
        if hasEdge {
            _ = try MessagesAttachmentSnapshot.storedColumns(in: db, table: "message_attachment_join",
                required: ["message_id", "attachment_id"], usesRowid: false, unsupported: Failure.invalidSourceSchema)
        }
    }
}
