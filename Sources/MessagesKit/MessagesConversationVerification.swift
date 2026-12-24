import AppleKit
import Foundation

/// Read-only observed-state evidence. No result, or any thrown error, is not
/// permission to repeat a send or resolve a pending handoff.
enum MessagesConversationVerification {
    enum Failure: Error { case ambiguous, invalidObservation, invalidRequest, limitExceeded }
    enum Observation: String, Sendable {
        case presentAtBaseline = "present_at_baseline"
        case firstObservedAfterBaseline = "first_observed_after_baseline"
        case unestablished
    }
    struct Evidence: Sendable {
        let messageRowid: Int64
        let messageGUID: String
        let conversation: MessagesConversationStore.Conversation
        let observation: Observation
        var creationAttribution: String { "unproven" }

        // Both readers independently verify recipients, service and body against the
        // bound request. Bind their resulting identities across the worker pipe too.
        func resultDigest() throws -> AppleAutomationJournal.TargetDigest {
            let fields = ["conversation-create-observation-v1", String(conversation.rowid),
                          conversation.guid, String(messageRowid), messageGUID, observation.rawValue]
            let data = try JSONEncoder().encode(fields)
            return try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: String(decoding: data, as: UTF8.self))
        }
    }

    static func read(databasePath: String, baseline: MessagesConversationBaseline.Snapshot,
                     initialText: String, deadline: WorkerDeadline,
                     requireUniqueConversation: Bool = false, waitForSent: Bool = false,
                     isCancelled: @escaping () -> Bool = { false }) throws -> Evidence? {
        func checkpoint() throws {
            if isCancelled() { throw WorkerProtocolError.cancelled }
            if deadline.expired { throw WorkerProtocolError.deadlineExpired }
        }
        try checkpoint()
        guard initialText.utf8.prefix(2049).count <= 2048, !initialText.utf8.contains(0),
              !initialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.invalidRequest
        }
        return try SQLiteReader.withBoundedReadTransaction(path: databasePath,
            limits: .init(timeout: min(5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
                          rows: 65_536, bytes: 16_777_216, valueBytes: 1_048_576),
            isCancelled: { isCancelled() || deadline.expired }) { scope in
                let schema = try MessagesConversationStore.validateSchema(in: scope)
                // Finish enumeration before dependent reads: the transaction forbids
                // reentrant queries and a truncated set cannot prove uniqueness.
                var rows: [SQLiteReader.Row] = []
                try scope.forEachRow("""
                    SELECT _rowid_ AS id,
                           CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS guid,
                           typeof(text) AS text_type,
                           CASE WHEN typeof(text)='text' THEN CAST(text AS BLOB) END AS text,
                           attributedBody,is_from_me,is_sent,error,
                           CASE WHEN typeof(service)='text' THEN CAST(service AS BLOB) END AS service
                    FROM message WHERE _rowid_>CAST(?1 AS INTEGER) ORDER BY _rowid_ LIMIT 513
                    """, [String(baseline.maximumMessageRowid)]) { row in
                        guard rows.count < 512 else { throw Failure.limitExceeded }
                        rows.append(row)
                    }
                var result: Evidence?
                var pending = false
                for row in rows {
                    try checkpoint()
                    guard case .integer(let id)? = row.values["id"], id > baseline.maximumMessageRowid,
                          case .integer(let own)? = row.values["is_from_me"], own == 0 || own == 1,
                          case .blob(let serviceBytes)? = row.values["service"] else { throw Failure.invalidObservation }
                    guard let service = schema.text(serviceBytes) else {
                        throw SQLiteReadTransaction.Failure.invalidText
                    }
                    guard own == 1, service.utf8.elementsEqual("iMessage".utf8) else { continue }
                    let matches = try matchesInitialText(row, initialText, schema: schema)
                    try checkpoint()
                    guard matches else { continue }
                    guard case .integer(0)? = row.values["error"] else { throw Failure.invalidObservation }
                    if waitForSent, row.values["is_sent"] == .integer(0) {
                        pending = true
                    } else if row.values["is_sent"] != .integer(1) {
                        throw Failure.invalidObservation
                    }
                    let messageGUID = try guid(row.values["guid"], schema: schema)
                    guard try MessagesConversationStore.hasUniqueOwner(messageGUID, in: .message, rowid: id, schema: schema, scope: scope) else {
                        throw Failure.invalidObservation
                    }
                    let conversation = try conversation(for: id, schema: schema, in: scope)
                    guard conversation.recipients == baseline.requestedRecipients,
                          conversation.style == (baseline.requestedRecipients.count > 1 ? 43 : 45) else { continue }
                    if baseline.requestedRecipients.count == 1, baseline.matchingConversations.count == 1 {
                        guard conversation.hasSameIdentity(as: baseline.matchingConversations[0]) else {
                            throw Failure.invalidObservation
                        }
                    }
                    try requirePlainContext(messageRowid: id, columns: schema.initialMessageContextColumns, in: scope)
                    try requireNoAttachments(messageRowid: id, in: scope)
                    guard result == nil else { throw Failure.ambiguous }
                    let observation: Observation
                    if baseline.matchingConversations.contains(where: { $0.hasSameIdentity(as: conversation) }) {
                        observation = .presentAtBaseline
                    } else if conversation.rowid > baseline.maximumChatRowid,
                              !baseline.matchingConversations.contains(where: {
                                  $0.guid.utf8.elementsEqual(conversation.guid.utf8)
                              }) {
                        observation = .firstObservedAfterBaseline
                    } else { observation = .unestablished }
                    result = Evidence(messageRowid: id, messageGUID: messageGUID,
                                      conversation: conversation, observation: observation)
                }
                if let result {
                    // Check membership and the saved message under one pinned snapshot.
                    if requireUniqueConversation {
                        let fresh = try MessagesConversationBaseline.read(in: scope, recipients: baseline.requestedRecipients)
                        guard fresh.matchingConversations.count == 1,
                              fresh.matchingConversations.first?.hasSameIdentity(as: result.conversation) == true
                        else { throw Failure.ambiguous }
                    }
                    // Native handle resolution can narrow a group or select another service.
                    // Even a failed or pending attempt could be ours while a concurrent send succeeds.
                    for row in rows where row.values["id"] != .integer(result.messageRowid)
                        && row.values["is_from_me"] == .integer(1) {
                        try checkpoint()
                        if try matchesInitialText(row, initialText, schema: schema) { throw Failure.ambiguous }
                    }
                }
                try checkpoint()
                // Only the worker may wait for a pending row. It polls this read, never Send.
                return pending ? nil : result
            }
    }

    private static func matchesInitialText(_ row: SQLiteReader.Row, _ initialText: String,
                                           schema: MessagesConversationStore.Schema) throws -> Bool {
        let column: String?
        switch row.values["text_type"] {
        case .text("null"): column = nil
        case .text("text"):
            guard case .blob(let bytes)? = row.values["text"],
                  let value = schema.text(bytes) else { throw Failure.invalidObservation }
            column = value
        default: throw Failure.invalidObservation
        }
        switch row.values["attributedBody"] {
        case .null:
            guard let column else { throw Failure.invalidObservation }
            return column.utf8.elementsEqual(initialText.utf8)
        case .blob(let bytes):
            let decoded = NativeMessageParts.decode(bytes, requireExactText: true)
            guard let body = decoded.text, decoded.status == .decoded || decoded.status == .noNativeKeys else {
                throw Failure.invalidObservation
            }
            if let column, !column.utf8.elementsEqual(body.utf8) { throw Failure.invalidObservation }
            guard body.utf8.elementsEqual(initialText.utf8) else { return false }
            // A creation send is text only. Known attachment parts cannot be
            // accepted just because their body text happens to match.
            if let parts = decoded.nativeParts, parts.contains(where: { $0.attachmentGUID != nil }) {
                throw Failure.invalidObservation
            }
            return true
        default: throw Failure.invalidObservation
        }
    }

    private static func guid(_ value: SQLiteReader.Row.Value?, schema: MessagesConversationStore.Schema) throws -> String {
        guard case .blob(let bytes)? = value, !bytes.isEmpty,
              let guid = schema.text(bytes, limit: 512),
              !guid.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw Failure.invalidObservation
        }
        return guid
    }

    private static func conversation(for messageRowid: Int64, schema: MessagesConversationStore.Schema,
                                     in scope: SQLiteReadTransaction) throws -> MessagesConversationStore.Conversation {
        var chatID: Int64?
        try scope.forEachRow("""
            SELECT chat_id,message_id FROM chat_message_join
            WHERE (message_id=CAST(?1 AS INTEGER) OR CAST(message_id AS INTEGER)=CAST(?1 AS INTEGER)) LIMIT 2
            """, [String(messageRowid)]) { row in
                guard chatID == nil, case .integer(let chat)? = row.values["chat_id"], chat > 0,
                      case .integer(let message)? = row.values["message_id"], message == messageRowid else {
                    throw Failure.invalidObservation
                }
                chatID = chat
            }
        guard let chatID else { throw Failure.invalidObservation }
        var header: MessagesConversationStore.Header?
        try scope.forEachRow("""
            SELECT _rowid_ AS id,style,
                   CASE WHEN typeof(service_name)='text' THEN CAST(service_name AS BLOB) END AS service_name,
                   CASE WHEN typeof(guid)='text' THEN CAST(guid AS BLOB) END AS guid
            FROM chat WHERE _rowid_=CAST(?1 AS INTEGER) LIMIT 2
            """, [String(chatID)]) { row in
                guard header == nil, case .integer(let id)? = row.values["id"], id == chatID,
                      case .integer(let style)? = row.values["style"], [43, 45].contains(style),
                      case .blob(let service)? = row.values["service_name"], schema.text(service)?.utf8.elementsEqual("iMessage".utf8) == true,
                      case .blob(let guid)? = row.values["guid"] else { throw Failure.invalidObservation }
                header = .init(rowid: id, style: style, guidBytes: guid)
            }
        guard let header else { throw Failure.invalidObservation }
        let members = try MessagesConversationStore.members(chatRowid: chatID, schema: schema, in: scope)
        return try MessagesConversationStore.verifiedConversation(header: header, members: members, schema: schema, in: scope)
    }

    private static func requirePlainContext(messageRowid: Int64, columns: [String],
                                            in scope: SQLiteReadTransaction) throws {
        guard !columns.isEmpty else { return }
        // Only stored context columns admitted by validateSchema can occur.
        // Inspect the matching row so unrelated large subjects or thread fields
        // do not consume the read limit for an otherwise verifiable send.
        let plain = columns.map { column in
            if column == "associated_message_type" {
                return "(associated_message_type IS NULL OR (typeof(associated_message_type)='integer' AND associated_message_type=0))"
            }
            return "(\(column) IS NULL OR (typeof(\(column))='text' AND length(CAST(\(column) AS BLOB))=0))"
        }.joined(separator: " AND ")
        var matched = false
        try scope.forEachRow("SELECT 1 FROM message WHERE _rowid_=CAST(?1 AS INTEGER) AND \(plain)",
                             [String(messageRowid)]) { _ in matched = true }
        guard matched else { throw Failure.invalidObservation }
    }

    private static func requireNoAttachments(messageRowid: Int64, in scope: SQLiteReadTransaction) throws {
        try scope.forEachRow("""
            SELECT message_id FROM message_attachment_join
            WHERE (message_id=CAST(?1 AS INTEGER) OR CAST(message_id AS INTEGER)=CAST(?1 AS INTEGER)) LIMIT 1
            """, [String(messageRowid)]) { _ in throw Failure.invalidObservation }
    }
}
