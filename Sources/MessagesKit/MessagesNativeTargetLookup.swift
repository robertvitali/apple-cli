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

    static func one(_ scope: SQLiteReadTransaction, _ sql: String, _ binds: [String]) throws -> SQLiteReader.Row {
        var result: SQLiteReader.Row?
        try scope.forEachRow(sql, binds) { row in
            guard result == nil else { throw MessagesAXNavigationError.targetDrift }
            result = row
        }
        guard let result else { throw MessagesAXNavigationError.targetDrift }
        return result
    }
}
