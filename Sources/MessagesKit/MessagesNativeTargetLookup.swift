import AppleKit
import Foundation

enum MessagesNativeTargetLookup {
    enum StoredTextEncoding {
        case utf8, utf16LittleEndian, utf16BigEndian

        // CAST of a text literal to BLOB uses the database encoding, including
        // inside the worker's pinned transaction where PRAGMA reads are restricted.
        static let probe = "CAST('A' AS BLOB)"

        init(probe: SQLiteReader.Row.Value?) throws {
            switch probe {
            case .blob(Data([0x41])): self = .utf8
            case .blob(Data([0x41, 0])): self = .utf16LittleEndian
            case .blob(Data([0, 0x41])): self = .utf16BigEndian
            default: throw SQLiteReadTransaction.Failure.invalidText
            }
        }

        func exactText(_ value: SQLiteReader.Row.Value?) throws -> String? {
            if self == .utf8 { return try MessagesAttachmentSnapshot.exactText(value) }
            guard case .blob(let data)? = value else { return nil }
            guard data.count.isMultiple(of: 2) else { throw SQLiteReadTransaction.Failure.invalidText }
            var units = [UInt16](repeating: 0, count: data.count / 2)
            _ = units.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            let hostIsLittleEndian = UInt16(littleEndian: 1) == 1
            if (self == .utf16LittleEndian) != hostIsLittleEndian {
                for index in units.indices { units[index] = units[index].byteSwapped }
            }
            let text = String(decoding: units, as: UTF16.self)
            guard text.utf16.elementsEqual(units) else {
                throw SQLiteReadTransaction.Failure.invalidText
            }
            return text
        }
    }

    enum GUIDTable: String { case chat, message, attachment }

    // A text lookup can miss a second owner stored as a BLOB. Numeric storage
    // can share bytes only with a numeric spelling, e.g. "123" or "1.5".
    static func guidOwnerQuery(for guid: String, in table: GUIDTable, parameter: Int = 1) -> String {
        let bind = "?\(parameter)"
        let blob = "?\(parameter + 1)"
        // The first BLOB uses the store's encoding, the second uses the CLI's UTF-8 bytes.
        let exactKeys = "guid COLLATE BINARY IN (\(bind), CAST(\(bind) AS BLOB), \(blob))"
        let exactBytes = "(CAST(guid AS BLOB) = CAST(\(bind) AS BLOB) OR guid = \(blob))"
        guard let number = Double(guid), !number.isNaN else {
            return """
                SELECT ROWID AS rowid, typeof(guid) AS kind FROM \(table.rawValue)
                WHERE \(exactKeys) AND \(exactBytes) LIMIT 2
                """
        }

        let numericKeys: String
        if guid == "Inf" || guid == "-Inf" {
            numericKeys = number.sign == .minus ? "guid COLLATE BINARY = -1e999" : "guid COLLATE BINARY = 1e999"
        } else {
            // Older SQLite versions round REALs to 15 significant digits when
            // casting to text. Adjacent doubles can therefore own identical
            // bytes. Seek a wider 12-digit interval, padded for subnormals.
            // A rounded decimal at the finite limit can parse as infinity.
            let center: String
            if number.isFinite {
                center = "CAST(\(bind) AS REAL)"
            } else {
                center = number.sign == .minus ? "-1.7976931348623157e308" : "1.7976931348623157e308"
            }
            let below = number.sign == .minus ? "1.000000000001" : "0.999999999999"
            let above = number.sign == .minus ? "0.999999999999" : "1.000000000001"
            // TEXT affinity compares range endpoints lexicographically. Probe
            // the index for a numeric key first: an empty scalar subquery
            // supplies NULL, so SQLite skips the range on ordinary TEXT stores.
            let upper = "(SELECT \(center) * \(above) + 1e-320 FROM \(table.rawValue) WHERE guid COLLATE BINARY < '' LIMIT 1)"
            numericKeys = "guid COLLATE BINARY BETWEEN (\(center) * \(below) - 1e-320) AND \(upper)"
        }
        // Some stores give the GUID column no affinity. Many adjacent REAL
        // keys can fall in the rounding interval without owning the requested
        // bytes. Refuse an overfull interval before inspecting individual keys.
        let candidateLimit = 32
        return """
            WITH candidates(id, guid) AS MATERIALIZED (
                SELECT ROWID, guid FROM \(table.rawValue)
                WHERE \(exactKeys) OR \(numericKeys) LIMIT \(candidateLimit + 1)
            ), overflow AS (SELECT 1 FROM candidates LIMIT 1 OFFSET \(candidateLimit))
            SELECT NULL AS rowid, 'limit' AS kind FROM overflow
            UNION ALL
            SELECT id, typeof(guid) FROM candidates
            WHERE NOT EXISTS (SELECT 1 FROM overflow) AND \(exactBytes)
            LIMIT 2
            """
    }

    static func guidBytesPredicate(for guid: String, in table: GUIDTable = .message, parameter: Int = 1) -> String {
        let owners = guidOwnerQuery(for: guid, in: table, parameter: parameter)
        return "ROWID IN (SELECT rowid FROM (\(owners)) WHERE rowid IS NOT NULL)"
    }

    static func blobLiteral(_ bytes: [UInt8]) -> String {
        "x'" + bytes.map { String(format: "%02x", $0) }.joined() + "'"
    }

    // A positive ID can be hidden in a REAL that truncates to it, or a TEXT/BLOB key.
    // Unary + keeps the numeric bound free of affinity even on untyped join columns.
    // Both range endpoints can then constrain the index before CAST filters candidates.
    static func membershipPredicate(column: String, id: Int64) -> String {
        let ceiling = id == .max ? "''" : "(CAST(?1 AS INTEGER) + 1)"
        return """
            (\(column) BETWEEN +CAST(?1 AS INTEGER) AND \(ceiling) OR \(column) >= '')
            AND (\(column) = CAST(?1 AS INTEGER) OR CAST(\(column) AS INTEGER) = CAST(?1 AS INTEGER))
            """
    }

    static func one(_ scope: SQLiteReadTransaction, _ sql: String, _ binds: [String],
                    trailingBlob: Data? = nil) throws -> SQLiteReader.Row {
        var result: SQLiteReader.Row?
        try scope.forEachRow(sql, binds, trailingBlob: trailingBlob) { row in
            guard result == nil else { throw MessagesAXNavigationError.targetDrift }
            result = row
        }
        guard let result else { throw MessagesAXNavigationError.targetDrift }
        return result
    }
}
