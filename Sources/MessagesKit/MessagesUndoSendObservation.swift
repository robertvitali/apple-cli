import AppleKit
import Foundation

/// Raw persisted observations only. Marker semantics must be qualified before
/// any caller can interpret these fields as a successful native retraction.
enum MessagesUndoSendObservation {
    enum Failure: Error, Equatable { case unsupportedSchema, invalidObservation }

    enum Field<Value: Equatable & Sendable>: Equatable, Sendable {
        case value(Value)
        case null
        case wrongType
    }

    struct Schedule: Equatable, Sendable {
        let type: Field<Int64>
        let state: Field<Int64>

        var allowsRetraction: Bool {
            // Only these stored values have qualified native dispatch behavior.
            guard case .value(let type) = type, (0...3).contains(type),
                  case .value(let state) = state, (0...3).contains(state) else { return false }
            // This pair routes the native action to cancellation of a scheduled send.
            return !(type == 2 && state == 2)
        }
    }

    struct Snapshot: Sendable {
        let identity: MessagesUndoSendIdentity.Snapshot
        let hasExclusiveChatMembership: Bool
        let isFromMe: Field<Int64>
        let isSent: Field<Int64>
        let schedule: Schedule
        let error: Field<Int64>
        let dateEdited: Field<Int64>
        let dateRetracted: Field<Int64>
        let serviceUTF8: Field<Data>
        let balloonBundleUTF8: Field<Data>?
        let subjectUTF8: Field<Data>
        let textUTF8: Field<Data>
        let attributedBody: Field<Data>
        let summaryInfo: Field<Data>

        /// The transition verifier needs a known unretracted baseline and a
        /// pristine or modern Apple-epoch edit timestamp.
        var baselineEditDate: Int64? {
            guard dateRetracted == .value(0), case .value(let edited) = dateEdited,
                  edited == 0 || (edited >= identity.sentDateRaw && edited > 9_999_999_999) else { return nil }
            return edited
        }

        var hasValidSubjectStorage: Bool {
            switch subjectUTF8 {
            case .null: return true
            case .value(let bytes): return String(data: bytes, encoding: .utf8) != nil
            case .wrongType: return false
            }
        }
    }

    static func read(databasePath: String, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector, deadline: WorkerDeadline,
                     isCancelled: @escaping () -> Bool = { false }) throws -> Snapshot {
        if isCancelled() { throw WorkerProtocolError.cancelled }
        try checkMessagesAXDeadline(deadline)
        return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
            limits: .init(timeout: min(5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
                          rows: 4096, bytes: 16_777_216, valueBytes: 1_048_576),
            isCancelled: { isCancelled() || deadline.expired }) { scope in
            try read(in: scope, chat: chat, message: message)
        }
    }

    /// Read within the caller's pinned transaction so attachment membership
    /// can share the exact same snapshot as identity and message fields.
    static func read(in scope: SQLiteReadTransaction, chat: ChatDB.ExactChatSelector,
                     message: ChatDB.ExactMessageSelector) throws -> Snapshot {
        let identity = try MessagesUndoSendIdentity.read(in: scope, chat: chat, message: message)
        // Names and storage classes are fixed source constants, never caller input.
        var fields = [
            ("is_from_me", "integer"), ("is_sent", "integer"), ("error", "integer"),
            ("schedule_type", "integer"), ("schedule_state", "integer"),
            ("date_edited", "integer"), ("date_retracted", "integer"),
            ("service", "text"), ("subject", "text"), ("text", "text"),
            ("attributedBody", "blob"), ("message_summary_info", "blob")
        ]
        let columns = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: "message",
            required: Set(fields.map { $0.0.lowercased() }), optional: ["balloon_bundle_id"],
            unsupported: Failure.unsupportedSchema)
        if columns.contains("balloon_bundle_id") { fields.append(("balloon_bundle_id", "text")) }
        let projection = fields.map { name, type in
            let value = type == "text" ? "CAST(\(name) AS BLOB)" : name
            return "typeof(\(name)) AS \(name)_type, " +
                "CASE WHEN typeof(\(name))='\(type)' THEN \(value) END AS \(name)_value"
        }.joined(separator: ", ")
        // Identity resolution already proved the selected edge. A second candidate,
        // even a malformed numeric alias, makes conversation ownership ambiguous.
        let membership = MessagesNativeTargetLookup.undoSendMembership(column: "message_id", id: identity.messageRowid)
        var found: SQLiteReader.Row?
        try scope.forEachRow("""
            SELECT \(projection), \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding, NOT EXISTS (
                SELECT 1 FROM chat_message_join WHERE \(membership) LIMIT 1 OFFSET 1
            ) AS exclusive_chat
            FROM message WHERE _rowid_=CAST(?1 AS INTEGER) LIMIT 2
            """, [String(identity.messageRowid)]) { row in
            guard found == nil else { throw Failure.invalidObservation }
            found = row
        }
        guard let row = found, case .integer(let exclusive)? = row.values["exclusive_chat"],
              exclusive == 0 || exclusive == 1 else { throw Failure.invalidObservation }
        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: row.values["text_encoding"])
        func textBytes(_ name: String) throws -> Field<Data> {
            let field = try bytes(name, type: "text", row)
            guard encoding != .utf8, case .value(let data) = field else { return field }
            guard let decoded = try encoding.exactText(.blob(data)), decoded.utf8.count <= 1_048_576 else {
                throw Failure.invalidObservation
            }
            return .value(Data(decoded.utf8))
        }
        return try Snapshot(identity: identity, hasExclusiveChatMembership: exclusive == 1,
            isFromMe: integer("is_from_me", row), isSent: integer("is_sent", row),
            schedule: Schedule(type: integer("schedule_type", row), state: integer("schedule_state", row)),
            error: integer("error", row), dateEdited: integer("date_edited", row),
            dateRetracted: integer("date_retracted", row),
            serviceUTF8: textBytes("service"),
            balloonBundleUTF8: columns.contains("balloon_bundle_id") ? textBytes("balloon_bundle_id") : nil,
            subjectUTF8: textBytes("subject"),
            textUTF8: textBytes("text"),
            attributedBody: bytes("attributedBody", type: "blob", row),
            summaryInfo: bytes("message_summary_info", type: "blob", row))
    }

    private static func storage(_ name: String, _ row: SQLiteReader.Row) throws -> String {
        guard case .text(let type)? = row.values["\(name)_type"],
              ["null", "integer", "real", "text", "blob"].contains(type) else {
            throw Failure.invalidObservation
        }
        return type
    }

    private static func integer(_ name: String, _ row: SQLiteReader.Row) throws -> Field<Int64> {
        let type = try storage(name, row)
        if type == "null" { return .null }
        guard type == "integer" else { return .wrongType }
        guard case .integer(let value)? = row.values["\(name)_value"] else {
            throw Failure.invalidObservation
        }
        return .value(value)
    }

    private static func bytes(_ name: String, type expected: String,
                              _ row: SQLiteReader.Row) throws -> Field<Data> {
        let type = try storage(name, row)
        if type == "null" { return .null }
        guard type == expected else { return .wrongType }
        guard case .blob(let value)? = row.values["\(name)_value"] else {
            throw Failure.invalidObservation
        }
        return .value(value)
    }
}
