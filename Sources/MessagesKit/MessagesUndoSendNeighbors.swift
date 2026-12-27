import AppleKit
import CryptoKit
import Foundation

/// Captures bounded evidence about other recent outgoing iMessages.
/// The target is excluded so its expected retraction preserves the digest.
enum MessagesUndoSendNeighbors {
    enum Failure: Error, Equatable {
        case duplicateBody, unavailableEvidence, candidateLimit
    }

    private static let maximumMessages = 256
    private static let windowNanoseconds: Int64 = 120_000_000_000

    static func digest(
        databasePath: String,
        baseline: MessagesUndoSendTargetSnapshot.Snapshot,
        deadline: WorkerDeadline,
        isCancelled: @escaping () -> Bool
    ) throws -> Data {
        func checkpoint() throws {
            if isCancelled() { throw WorkerProtocolError.cancelled }
            try checkMessagesAXDeadline(deadline)
        }

        try checkpoint()
        let identity = baseline.part.observation.identity
        let targetText = baseline.part.fullText
        guard identity.messageRowid > 0,
              identity.sentDateRaw > windowNanoseconds,
              !targetText.isEmpty else {
            throw Failure.unavailableEvidence
        }

        let cutoff = identity.sentDateRaw - windowNanoseconds
        let result = try SQLiteReader.withBoundedReadTransaction(
            path: databasePath,
            limits: .init(
                timeout: min(5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
                rows: 4096,
                bytes: 16_777_216,
                valueBytes: 1_048_576
            ),
            isCancelled: { isCancelled() || deadline.expired }
        ) { scope in
            var hash = SHA256()
            hash.update(data: Data("apple-cli/undo-send/neighbors/v1".utf8))
            appendInteger(UInt64(identity.messageRowid), into: &hash)
            appendInteger(UInt64(cutoff), into: &hash)

            var neighbors: [Int64] = []
            try scope.forEachRow("""
                SELECT m._rowid_ AS id, m.guid, m.date, m.is_from_me,
                       m.is_sent, m.error, m.service, m.schedule_type,
                       m.schedule_state, m.date_edited, m.date_retracted,
                       m.subject, m.balloon_bundle_id, m.text,
                       m.attributedBody AS body, m.message_summary_info
                FROM message m
                WHERE m.date >= CAST(?1 AS INTEGER)
                  AND typeof(m.date) = 'integer'
                  AND m._rowid_ != CAST(?2 AS INTEGER)
                  AND m.is_from_me = 1
                  AND m.service COLLATE BINARY = 'iMessage'
                ORDER BY m.date, m._rowid_
                LIMIT \(maximumMessages + 1)
                """, [String(cutoff), String(identity.messageRowid)]) { row in
                try checkpoint()
                guard neighbors.count < maximumMessages else {
                    throw Failure.candidateLimit
                }
                guard case .integer(let id)? = row.values["id"], id > 0 else {
                    throw Failure.unavailableEvidence
                }

                // Include recent outgoing rows from every conversation.
                // The archive is authoritative for duplicate-body comparison.
                switch row.values["body"] {
                case .blob(let archive)?:
                    let storedText: MessagesUndoSendObservation.Field<Data>
                    switch row.values["text"] {
                    case .text(let text)?: storedText = .value(Data(text.utf8))
                    case .null?: storedText = .null
                    default: throw Failure.unavailableEvidence
                    }
                    if try containsDuplicateBody(archive, sqlText: storedText, targetText: targetText,
                                                 checkpoint: checkpoint) {
                        throw Failure.duplicateBody
                    }
                case .null?:
                    // Bodyless rows can survive a retraction or carry only
                    // attachments. A text-only row cannot establish uniqueness.
                    guard row.values["text"] == .null ||
                          row.values["text"] == .text("") else {
                        throw Failure.unavailableEvidence
                    }
                default:
                    throw Failure.unavailableEvidence
                }

                neighbors.append(id)
                hash.update(data: Data([0x10]))
                try appendRow(row, into: &hash)
            }

            // Membership observations share the same pinned transaction.
            // The target's own membership is verified separately.
            for id in neighbors {
                try checkpoint()
                let membership = MessagesNativeTargetLookup.undoSendMembership(
                    column: "message_id", id: id
                )
                hash.update(data: Data([0x20]))
                appendInteger(UInt64(id), into: &hash)
                try scope.forEachRow("""
                    SELECT chat_id, message_id
                    FROM chat_message_join
                    WHERE \(membership)
                    ORDER BY typeof(chat_id), chat_id COLLATE BINARY,
                             typeof(message_id), message_id COLLATE BINARY
                    """, [String(id)]) { row in
                    hash.update(data: Data([0x21]))
                    try appendRow(row, into: &hash)
                }

                hash.update(data: Data([0x30]))
                appendInteger(UInt64(id), into: &hash)
                try scope.forEachRow("""
                    SELECT attachment_id, message_id
                    FROM message_attachment_join
                    WHERE \(membership)
                    ORDER BY typeof(attachment_id), attachment_id COLLATE BINARY,
                             typeof(message_id), message_id COLLATE BINARY
                    """, [String(id)]) { row in
                    hash.update(data: Data([0x31]))
                    try appendRow(row, into: &hash)
                }
            }

            try checkpoint()
            return Data(hash.finalize())
        }

        try checkpoint()
        return result
    }

    private static func containsDuplicateBody(
        _ archive: Data, sqlText: MessagesUndoSendObservation.Field<Data>,
        targetText: String,
        checkpoint: () throws -> Void
    ) throws -> Bool {
        let decoded = NativeMessageParts.decode(archive, requireExactText: true)
        try checkpoint()
        guard decoded.status == .decoded || decoded.status == .noNativeKeys,
              let text = decoded.text, let parts = decoded.nativeParts else {
            throw Failure.unavailableEvidence
        }

        // Canonically equivalent Unicode can also look identical in the UI.
        if text == targetText { return true }
        guard try MessagesUndoSendBodyConsistency.matches(sqlText, fullText: text,
            nativeParts: parts, checkpoint: checkpoint) else { throw Failure.unavailableEvidence }

        // A neighboring multipart message may expose a matching individual
        // bubble, including an unindexed text range.
        let spans = parts.flatMap(\.utf16Ranges).sorted {
            $0.location < $1.location
        }
        let units = Array(text.utf16)

        func matches(_ range: Range<Int>) throws -> Bool {
            guard !range.isEmpty else { return false }
            let fragment = String(decoding: units[range], as: UTF16.self)
            guard fragment.utf16.elementsEqual(units[range]) else {
                throw Failure.unavailableEvidence
            }
            return fragment == targetText
        }

        var end = 0
        for span in spans {
            try checkpoint()
            guard span.location >= end, span.location <= units.count,
                  span.length > 0, span.length <= units.count - span.location else {
                throw Failure.unavailableEvidence
            }
            if try matches(end..<span.location) { return true }
            end = span.location + span.length
            if try matches(span.location..<end) { return true }
        }
        return try matches(end..<units.count)
    }

    private static func appendInteger(_ value: UInt64, into hash: inout SHA256) {
        hash.update(data: withUnsafeBytes(of: value.bigEndian) { Data($0) })
    }

    private static func appendBytes(_ bytes: Data, into hash: inout SHA256) {
        appendInteger(UInt64(bytes.count), into: &hash)
        hash.update(data: bytes)
    }

    /// Frame each typed value independently. Only the digest leaves this reader.
    private static func appendRow(_ row: SQLiteReader.Row, into hash: inout SHA256) throws {
        appendInteger(UInt64(row.values.count), into: &hash)
        for name in row.values.keys.sorted() {
            appendBytes(Data(name.utf8), into: &hash)
            guard let value = row.values[name] else {
                throw Failure.unavailableEvidence
            }
            switch value {
            case .null:
                hash.update(data: Data([0]))
            case .integer(let number):
                hash.update(data: Data([1]))
                appendInteger(UInt64(bitPattern: number), into: &hash)
            case .real(let number):
                hash.update(data: Data([2]))
                appendInteger(number.bitPattern, into: &hash)
            case .text(let text):
                hash.update(data: Data([3]))
                appendBytes(Data(text.utf8), into: &hash)
            case .blob(let bytes):
                hash.update(data: Data([4]))
                appendBytes(bytes, into: &hash)
            }
        }
    }
}
