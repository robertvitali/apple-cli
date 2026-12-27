import AppleKit
import Foundation

private typealias ReplyError = MessagesReplyComposerAXError

/// Recheck the exact database address at each native handoff. AX independently
/// checks retained UI objects; a database match does not identify an AX object.
struct MessagesReplyWorkerTarget {
    let databasePath: String

    func validate(
        _ request: MessagesReplySendRequest,
        deadline: WorkerDeadline,
        checkingBindingOnly: Bool = false,
        reservingReplySlot: Bool = false,
        maximumReadSeconds: TimeInterval = 8,
        replyDispatch: ReplyDispatchObservation? = nil,
        onValidatedSnapshot: () throws -> Void = {}
    ) throws {
        try checkMessagesAXDeadline(deadline)
        guard !request.chatGUID.utf8.contains(0) else { throw MessagesReplyComposerAXError.targetDrift }
        let checksDisplayedText = request.threadWitness != nil || reservingReplySlot
        let limits = SQLiteReadTransaction.Limits(
            timeout: min(maximumReadSeconds, checksDisplayedText ? 8 : 5, Double(deadline.remainingNanoseconds) / 1_000_000_000),
            rows: checksDisplayedText ? 250_000 : 2048, bytes: (checksDisplayedText ? 384 : 8) << 20,
            valueBytes: checksDisplayedText ? 2 << 20 : NativeMessageParts.Limits.default.maxBlobBytes)
        do {
            if !checkingBindingOnly, request.threadWitness != nil || reservingReplySlot {
                try replyDispatch?.beginUniquenessCheck(path: databasePath, deadline: deadline)
            }
            try SQLiteReader.withBoundedReadTransaction(path: databasePath, limits: limits,
                isCancelled: { Task.isCancelled || deadline.expired }) { scope in
                try validate(request, in: scope, deadline: deadline, checkingBindingOnly: checkingBindingOnly, reservingReplySlot: reservingReplySlot)
                try onValidatedSnapshot()
                try replyDispatch?.check(in: scope, after: request.highwater)
            }
        } catch SQLiteReadTransaction.Failure.deadline {
            throw ReplyError.deadlineExpired
        } catch SQLiteReadTransaction.Failure.rowLimit, SQLiteReadTransaction.Failure.byteLimit,
                SQLiteReadTransaction.Failure.valueLimit, ReplyError.replyStoreCapacity {
            throw ReplyError.replyStoreCapacity
        } catch let error as ReplyError where error == .unreadableStream || error == .unknownArchive {
            throw error
        } catch {
            try checkMessagesAXDeadline(deadline)
            throw MessagesReplyComposerAXError.targetDrift
        }
        try checkMessagesAXDeadline(deadline)
    }

    private func validate(_ request: MessagesReplySendRequest, in scope: SQLiteReadTransaction,
                          deadline: WorkerDeadline, checkingBindingOnly: Bool, reservingReplySlot: Bool) throws {
        for (name, columns, usesRowid): (String, Set<String>, Bool) in [
            ("chat", ["guid", "style", "service_name"], true), ("handle", ["id"], true),
            ("chat_message_join", ["chat_id", "message_id"], false),
            ("chat_handle_join", ["chat_id", "handle_id"], false),
            ("message", ["guid", "text", "attributedbody", "is_from_me", "service",
                         "thread_originator_guid", "thread_originator_part"], true)
        ] {
            _ = try MessagesAttachmentSnapshot.storedColumns(in: scope, table: name, required: columns,
                usesRowid: usesRowid, unsupported: MessagesReplyComposerAXError.targetDrift)
        }
        let chatID = request.expectedChatRowID
        let location = ReplyDatabaseLocation(path: databasePath, home: FileManager.default.homeDirectoryForCurrentUser.path)
        var db = ChatDB(replyRead: scope, location: location, book: AddressBook())
        try db.requireExactReplySendSchema(includesFile: request.attachmentDraft != nil)
        if let witness = request.threadWitness {
            let direct = witness.directChat == true
            // Exact target resolution already checks exclusive GUID ownership,
            // service storage, chat style and the expected membership edge.
            let (target, root) = try db.exactReplyTargetWithMessage(chat: .guid(request.chatGUID), message: .guid(request.messageGUID),
                partIndex: request.nativePartIndex, allowingNested: false, allowingGroupTarget: true)
            guard target.isGroup == !direct, target.chat_guid?.utf8.elementsEqual(request.chatGUID.utf8) == true,
                  target.message_guid.utf8.elementsEqual(request.messageGUID.utf8),
                  request.sandboxPrefix.map({ root.hasReplyTargetLabel($0) }) ?? true,
                  target.chat_rowid == chatID, target.message_rowid == request.expectedMessageRowID,
                  target.is_from_me == request.expectedIsFromMe, target.part_guid == nil, request.expectedAttachmentGUID == nil,
                  try db.exactReplyHasNoAttachments(messageRowid: target.message_rowid),
                  target.participants.map({ Data($0.utf8) }) == request.expectedParticipantHandles.map({ Data($0.utf8) }),
                  let body = root.wholeWitnessRootText(part: request.nativePartIndex), (12...4096).contains(body.utf8.count),
                  body.utf8.count == request.expectedBodyUTF8Length,
                  try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: body).value == request.expectedBodySHA256
            else { throw ReplyError.targetDrift }
            let probe = try scope.observationRows("SELECT \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS encoding", [])
            let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: probe.first?.values["encoding"])
            let (childID, text, childIsFromMe) = try db.replyThreadWitness(chatID: chatID, rootGUID: request.messageGUID,
                                                           part: request.nativePartIndex, childGUID: witness.childGUID)
            guard childID == witness.childRowID, childIsFromMe == witness.childIsFromMe, (12...4096).contains(text.utf8.count),
                  try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: text).value == witness.childDigest else {
                throw ReplyError.targetDrift
            }
            if !checkingBindingOnly {
                try verifyUniqueWitnessPair(in: scope, db: db, request: request, witness: witness, root: body, child: text, encoding: encoding,
                                          linkedRowLimit: reservingReplySlot ? 32_767 : 32_768, deadline: deadline)
            }
            return
        }
        let chat = try one(scope, """
            SELECT _rowid_ AS id, style,
                   typeof(service_name)='text' AND CAST(service_name AS BLOB)=CAST('iMessage' AS BLOB) AS imessage,
                   \(MessagesNativeTargetLookup.StoredTextEncoding.probe) AS text_encoding,
                   typeof(guid)='text' AND CAST(guid AS BLOB)=CAST(?1 AS BLOB) AS exact_guid
            FROM chat WHERE \(MessagesNativeTargetLookup.guidBytesPredicate(for: request.chatGUID, in: .chat)) LIMIT 2
            """, request.chatGUID, trailingBlob: Data(request.chatGUID.utf8))
        guard chat.values["imessage"] == .integer(1) else { throw ReplyError.targetDrift }
        guard chat.values["id"] == .integer(chatID), chat.values["style"] == .integer(45),
              chat.values["exact_guid"] == .integer(1) else {
            throw MessagesReplyComposerAXError.targetDrift
        }

        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(probe: chat.values["text_encoding"])
        let roster = try db.exactReplyParticipants(chatRowid: chatID)
        guard roster.count == 1, request.expectedParticipantHandles.count == 1,
              roster[0].utf8.elementsEqual(request.expectedParticipantHandles[0].utf8) else {
            throw ReplyError.targetDrift
        }

        let selected = try message(in: scope, db: db, guid: request.messageGUID, chatID: chatID, encoding: encoding)
        guard selected.id == request.expectedMessageRowID, selected.fromMe == request.expectedIsFromMe,
              let part = selected.decoded.uniqueActionPart(requested: request.explicitPart ? request.nativePartIndex : nil),
              part.index == request.nativePartIndex,
              part.attachmentGUID == nil, request.expectedAttachmentGUID == nil,
              try db.exactReplyHasNoAttachments(messageRowid: selected.id),
              let body = selected.body, body.utf8.count == request.expectedBodyUTF8Length,
              try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: body).value == request.expectedBodySHA256
        else { throw MessagesReplyComposerAXError.targetDrift }

        // Earlier frames omit the range for a whole-body part. An old partial
        // frame cannot establish its original range from matching text alone.
        let expectedRange = request.directPartRange ?? .init(location: 0, length: body.utf16.count)
        guard part.utf16Ranges == [expectedRange],
              let partText = selected.decoded.textForActionPart(part.index), !partText.isEmpty,
              try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: partText).value == (request.directPartDigest ?? request.expectedBodySHA256)
        else { throw ReplyError.targetDrift }
        if reservingReplySlot {
            // The UI has no persisted identifier for this bubble. Its text can
            // identify a part only if no other part or message can display it.
            let literal = Data(partText.utf8)
            guard let archived = selected.decoded.text, body.utf8.elementsEqual(archived.utf8),
                  let span = part.utf16Ranges.first,
                  let range = Range(NSRange(location: span.location, length: span.length), in: archived) else {
                throw ReplyError.targetDrift
            }
            let otherText = Data((archived[..<range.lowerBound] + archived[range.upperBound...]).utf8)
            guard !ReplyThreadWitness.couldDisplay(literal, in: otherText) else { throw ReplyError.targetDrift }
            try checkUniqueBubble(in: scope, excluding: selected.id, literal: literal, encoding: encoding, deadline: deadline)
        }
        if let prefix = request.sandboxPrefix,
           !selected.decoded.hasLabel(prefix, displayed: body) {
            throw MessagesReplyComposerAXError.targetDrift
        }

        let origin = selected.origin
        if origin.available && origin.reason == "no-linkage" {
            guard selected.linkageIsNull, request.expectedThreadRelationshipSHA256 == nil else {
                throw ReplyError.targetDrift
            }
            return
        }
        guard origin.available, origin.reason == "available", let guid = origin.message_guid,
              !guid.utf8.elementsEqual(request.messageGUID.utf8), let index = origin.native_part,
              selected.decoded.uniqueActionPart(requested: nil) != nil else { throw MessagesReplyComposerAXError.targetDrift }
        let root = try message(in: scope, db: db, guid: guid, chatID: chatID, encoding: encoding)
        guard root.id != selected.id, root.linkageIsNull,
              let rootPart = root.decoded.uniqueActionPart(requested: nil), rootPart.index == index,
              let rootEvidence = ChatDB.NestedReplyRootPart(part: rootPart, text: root.decoded.textForActionPart(index), body: root.body)
        else { throw MessagesReplyComposerAXError.targetDrift }
        let target = ChatDB.ExactReplyTarget(chat_rowid: chatID, chat_guid: request.chatGUID, message_rowid: selected.id,
            message_guid: request.messageGUID, native_part: part.index, part_guid: part.attachmentGUID,
            participants: roster, isGroup: false, is_from_me: selected.fromMe, thread_root: .init(message_rowid: root.id,
                message_guid: guid, native_part: index, part_guid: rootPart.attachmentGUID, is_from_me: root.fromMe, nestedPart: rootEvidence),
            thread_originator: origin)
        guard try replyRelationshipDigest(target) == request.expectedThreadRelationshipSHA256 else { throw MessagesReplyComposerAXError.targetDrift }
    }

    private struct Message {
        let id: Int64
        let fromMe: Bool
        let body: String?
        let decoded: NativeMessageParts.Decoded
        let origin: ChatDB.ExactThreadOriginator
        let linkageIsNull: Bool
    }

    private func message(in scope: SQLiteReadTransaction, db: ChatDB, guid: String, chatID: Int64,
                         encoding: MessagesNativeTargetLookup.StoredTextEncoding) throws -> Message {
        let row = try one(scope, """
            SELECT _rowid_ AS id, typeof(guid)='text' AND CAST(guid AS BLOB)=CAST(?1 AS BLOB) AS exact_guid,
                   typeof(service)='text' AND CAST(service AS BLOB)=CAST('iMessage' AS BLOB) AS imessage,
                   is_from_me, typeof(text) AS body_type, CAST(text AS BLOB) AS body_bytes,
                   attributedBody AS archive, typeof(thread_originator_guid) AS guid_type,
                   CAST(thread_originator_guid AS BLOB) AS guid_bytes, typeof(thread_originator_part) AS part_type,
                   CAST(thread_originator_part AS BLOB) AS part_bytes
            FROM message WHERE \(MessagesNativeTargetLookup.guidBytesPredicate(for: guid)) LIMIT 2
            """, guid, trailingBlob: Data(guid.utf8))
        guard case .integer(let id)? = row.values["id"], id > 0,
              row.values["exact_guid"] == .integer(1), row.values["imessage"] == .integer(1),
              case .integer(let owner)? = row.values["is_from_me"], owner == 0 || owner == 1,
              case .blob(let archive)? = row.values["archive"] else { throw MessagesReplyComposerAXError.targetDrift }
        try db.requireUnambiguousReplyMessageKey(id)
        let membership = try one(scope, """
            SELECT chat_id, message_id FROM chat_message_join
            WHERE \(MessagesNativeTargetLookup.membershipPredicate(column: "message_id", id: id)) LIMIT 2
            """, String(id))
        guard membership.values["chat_id"] == .integer(chatID), membership.values["message_id"] == .integer(id) else {
            throw MessagesReplyComposerAXError.targetDrift
        }
        func text(_ name: String) throws -> String? {
            if row.values[name + "_type"] == .text("null") { return nil }
            guard row.values[name + "_type"] == .text("text"),
                  let value = try encoding.exactText(row.values[name + "_bytes"]) else {
                throw MessagesReplyComposerAXError.targetDrift
            }
            return value
        }
        let originGUID = try text("guid"), originPart = try text("part")
        let origin = ChatDB.exactThreadOriginator(.init(values: [
            "thread_originator_guid": originGUID.map(SQLiteReader.Row.Value.text) ?? .null,
            "thread_originator_part": originPart.map(SQLiteReader.Row.Value.text) ?? .null
        ]), columnsAvailable: true)
        let decoded = NativeMessageParts.decode(archive, requireExactText: true)
        return Message(id: id, fromMe: owner == 1, body: try text("body") ?? AttributedBody.decode(archive), decoded: decoded,
                       origin: origin, linkageIsNull: originGUID == nil && originPart == nil)
    }

    func checkUniqueBubble(in scope: SQLiteReadTransaction, excluding message: Int64, literal: Data,
                           encoding: MessagesNativeTargetLookup.StoredTextEncoding, deadline: WorkerDeadline) throws {
        try scope.forEachRow("""
            SELECT typeof(text) AS plain_type, CAST(text AS BLOB) AS plain, attributedBody AS archive
            FROM message WHERE _rowid_!=?1
            """, [String(message)]) { row in
            try checkMessagesAXDeadline(deadline)
            guard try !possibleDisplayedTexts(in: row, encoding: encoding, root: literal).root else {
                throw ReplyError.targetDrift
            }
        }
    }

    private func possibleDisplayedTexts(in row: SQLiteReader.Row, encoding: MessagesNativeTargetLookup.StoredTextEncoding,
                                        root: Data, child: Data? = nil,
                                        decodeArchive: (Data) -> String? = NativeMessageParts.structurallyVerifiedText) throws -> (root: Bool, child: Bool) {
        let plain: String?
        switch row.values["plain_type"] {
        case .text("text")?: plain = try encoding.exactText(row.values["plain"])
        case .text("null")?: plain = nil
        default: return (true, child != nil)
        }
        let archive: Data?
        let archivedText: String?
        if case .blob(let data)? = row.values["archive"] {
            guard let text = decodeArchive(data) else {
                throw data.starts(with: "\u{4}\u{b}streamtyped".utf8) ? ReplyError.unreadableStream : ReplyError.unknownArchive
            }
            archive = data
            archivedText = text
        } else {
            guard row.values["archive"] == .null else { return (true, child != nil) }
            archive = nil
            archivedText = nil
        }
        let bodies = [plain, archivedText].compactMap { $0.map { Data($0.utf8) } }
        var wholePart: Bool?
        func possible(_ literal: Data) -> Bool {
            // A contiguous occurrence is also a subsequence. Most messages
            // cannot display the witness, so exclude those before substring search.
            guard bodies.contains(where: { ReplyThreadWitness.couldDisplay(literal, in: $0) }) else { return false }
            if bodies.contains(where: { $0.count >= literal.count && $0.range(of: literal) != nil }) { return true }
            // Joined text ranges can produce a match even if the whole body lacks
            // the literal. Exclude that alternative only for one proven whole part.
            if wholePart == nil {
                if let archive, let archivedText, plain.map({ $0.utf8.elementsEqual(archivedText.utf8) }) != false {
                    wholePart = NativeMessageParts.decode(archive, requireExactText: true).uniqueActionPart(requested: nil) != nil
                } else {
                    wholePart = false
                }
            }
            return wholePart != true
        }
        return (possible(root), child.map(possible) ?? false)
    }

    /// The UI exposes two bubbles without their roles. Check every stored thread in both
    /// directions, including two siblings beneath an unrelated root. Unknown archives
    /// stop the scan. Stream each reply within the shared read budget.
    private func verifyUniqueWitnessPair(in scope: SQLiteReadTransaction, db: ChatDB, request: MessagesReplySendRequest,
                                       witness: ReplyThreadWitness, root: String, child: String, encoding: MessagesNativeTargetLookup.StoredTextEncoding, linkedRowLimit: Int, deadline: WorkerDeadline) throws {
        let rootBytes = Data(root.utf8), childBytes = Data(child.utf8)
        let bodyColumns = "typeof(text) AS plain_type, CAST(text AS BLOB) AS plain, attributedBody AS archive"
        // Duplicate short bodies need one decode. The cache holds one byte-exact
        // pair for this pinned scan; every row still undergoes its linkage checks.
        var previous: (plain: Data, archive: Data, result: (root: Bool, child: Bool))?
        // Different plain bodies can share identical archive bytes. Reuse only
        // the decoded archive within this scan, never the plain text or linkage.
        var lastArchive: (bytes: Data, text: String?)?
        func decodeArchive(_ bytes: Data) -> String? {
            guard bytes.count <= 16_384 else { return NativeMessageParts.structurallyVerifiedText(bytes) }
            if let lastArchive, lastArchive.bytes == bytes { return lastArchive.text }
            let text = NativeMessageParts.structurallyVerifiedText(bytes)
            lastArchive = (bytes, text)
            return text
        }
        func matches(_ row: SQLiteReader.Row) throws -> (root: Bool, child: Bool) {
            guard row.values["plain_type"] == .text("text"),
                  case .blob(let plain)? = row.values["plain"], plain.count <= 4096,
                  case .blob(let archive)? = row.values["archive"], archive.count <= 16_384 else {
                previous = nil
                return try possibleDisplayedTexts(in: row, encoding: encoding, root: rootBytes, child: childBytes, decodeArchive: decodeArchive)
            }
            if let previous, previous.plain == plain, previous.archive == archive { return previous.result }
            let result = try possibleDisplayedTexts(in: row, encoding: encoding, root: rootBytes, child: childBytes, decodeArchive: decodeArchive)
            previous = (plain, archive, result)
            return result
        }
        // A reply visible in Messages can lack local originator linkage.
        // Keep candidate row IDs so uncertain pairs can be checked by chat
        // after streaming, without opening a nested query on the snapshot.
        var linkedRoots = [Int64](), linkedChildren = [Int64]()
        var unlinkedRoots = [Int64](), unlinkedChildren = [Int64]()
        var candidates: [Data: (root: Bool, child: Bool)] = [:]
        let intended = Data(request.messageGUID.utf8)
        var seen = 0, found = false
        try scope.forEachRow("""
            SELECT _rowid_ AS child_id, typeof(thread_originator_guid) AS parent_type,
                   CAST(thread_originator_guid AS BLOB) AS parent_bytes, \(bodyColumns)
            FROM message WHERE thread_originator_guid IS NOT NULL LIMIT 32769
            """) { row in
            seen += 1
            guard seen <= linkedRowLimit else { throw ReplyError.replyStoreCapacity }
            try checkMessagesAXDeadline(deadline)
            let possible = try matches(row)
            guard possible.root || possible.child else { return }
            guard row.values["parent_type"] == .text("text"), let parent = try encoding.exactText(row.values["parent_bytes"]),
                  !parent.isEmpty, parent.utf8.count <= 512 else { throw ReplyError.targetDrift }
            let key = Data(parent.utf8)
            if key == intended {
                // The exact witness and its part were verified in this snapshot.
                guard !found, !possible.root, possible.child, row.values["child_id"] == .integer(witness.childRowID) else {
                    throw ReplyError.targetDrift
                }
                found = true
            } else {
                let prior = candidates[key] ?? (false, false)
                let combined = (prior.0 || possible.root, prior.1 || possible.child)
                guard !(combined.0 && combined.1) else { throw ReplyError.targetDrift }
                candidates[key] = combined
                guard case .integer(let id)? = row.values["child_id"] else { throw ReplyError.targetDrift }
                if possible.root { linkedRoots.append(id) }
                if possible.child { linkedChildren.append(id) }
            }
        }
        guard found else { throw ReplyError.targetDrift }
        // A multipart message can supply both visible bubbles even when nobody has
        // replied to it. Linked messages were checked above. Scan the remaining
        // bodies regardless of GUID type. Candidate parent owners are rechecked below.
        try scope.forEachRow("SELECT _rowid_ AS id, \(bodyColumns) FROM message WHERE thread_originator_guid IS NULL") { row in
            try checkMessagesAXDeadline(deadline)
            let parent = try matches(row)
            if parent.root && parent.child { throw ReplyError.targetDrift }
            guard parent.root || parent.child else { return }
            guard case .integer(let id)? = row.values["id"] else { throw ReplyError.targetDrift }
            if id != request.expectedMessageRowID {
                if parent.root { unlinkedRoots.append(id) }
                if parent.child { unlinkedChildren.append(id) }
            }
        }
        func chatForCandidate(_ id: Int64) throws -> Int64 {
            try checkMessagesAXDeadline(deadline)
            try db.requireUnambiguousReplyMessageKey(id)
            let membership = try scope.observationRows("""
                SELECT cmj.chat_id, cmj.message_id, c._rowid_ AS existing_chat_id
                FROM chat_message_join cmj LEFT JOIN chat c ON c._rowid_ = cmj.chat_id
                WHERE \(MessagesNativeTargetLookup.membershipPredicate(column: "cmj.message_id", id: id)) LIMIT 2
                """, [String(id)])
            guard membership.count == 1, membership[0].values["message_id"] == .integer(id),
                  case .integer(let chatID)? = membership[0].values["chat_id"], chatID > 0,
                  membership[0].values["existing_chat_id"] == .integer(chatID) else {
                throw ReplyError.targetDrift
            }
            return chatID
        }
        // Validate each plausible row even when it has no opposite-text
        // candidate. Every row belongs to at most one of these four lists.
        let unlinkedRootChats = Set(try unlinkedRoots.map(chatForCandidate))
        let unlinkedChildChats = Set(try unlinkedChildren.map(chatForCandidate))
        let linkedRootChats = Set(try linkedRoots.map(chatForCandidate))
        let linkedChildChats = Set(try linkedChildren.map(chatForCandidate))
        guard !unlinkedRootChats.contains(request.expectedChatRowID),
              !unlinkedChildChats.contains(request.expectedChatRowID),
              unlinkedRootChats.isDisjoint(with: unlinkedChildChats),
              unlinkedRootChats.isDisjoint(with: linkedChildChats),
              unlinkedChildChats.isDisjoint(with: linkedRootChats) else {
            throw ReplyError.targetDrift
        }
        for (key, replies) in candidates {
            let owner = try db.exactReplyGUIDRowid(String(decoding: key, as: UTF8.self))
            let parents = try scope.observationRows("""
                SELECT thread_originator_guid IS NULL AND thread_originator_part IS NULL AS unlinked, \(bodyColumns)
                FROM message WHERE _rowid_=?1 LIMIT 2
                """, [String(owner)])
            // A matching descendant of another reply could appear beside its ancestor.
            guard parents.count == 1, parents[0].values["unlinked"] == .integer(1) else { throw ReplyError.targetDrift }
            let parent = try matches(parents[0])
            if (parent.root && replies.child) || (parent.child && replies.root) || (parent.root && parent.child) {
                throw ReplyError.targetDrift
            }
        }
    }

    private func one(_ scope: SQLiteReadTransaction, _ sql: String, _ bind: String,
                     trailingBlob: Data? = nil) throws -> SQLiteReader.Row {
        try MessagesNativeTargetLookup.one(scope, sql, [bind], trailingBlob: trailingBlob)
    }
}

/// In addition to the pre-chooser outgoing ROWID check, require an
/// unchanged database since the start of the final uniqueness scan.
final class ReplyDispatchObservation {
    private(set) var sendStarted = false

    // data_version is comparable only across reads on the same connection.
    // Do not pin a transaction here: each probe must see subsequent commits.
    private struct UniquenessCheck {
        let reader: SQLiteReader
        let path: String
        let device: dev_t
        let inode: ino_t
        let version: Int64
        let afterSend: Bool

        static func identity(_ path: String) throws -> stat {
            var info = stat()
            guard path.hasPrefix("/"), !path.utf8.contains(0), lstat(path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { throw ReplyError.targetDrift }
            return info
        }

        static func readVersion(_ reader: SQLiteReader, deadline: WorkerDeadline) throws -> Int64 {
            try checkMessagesAXDeadline(deadline)
            guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
            let rows = try reader.rows("PRAGMA main.data_version")
            guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
            try checkMessagesAXDeadline(deadline)
            guard rows.count == 1, case .integer(let value)? = rows[0].values["data_version"] else {
                throw ReplyError.targetDrift
            }
            return value
        }
    }

    private var uniqueness: UniquenessCheck?

    func beginUniquenessCheck(path: String, deadline: WorkerDeadline) throws {
        // Group cleanup needs a new observation after submission. The
        // outgoing-row guard stays disabled once the send starts.
        uniqueness = nil
        guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
        try checkMessagesAXDeadline(deadline)
        let identity = try UniquenessCheck.identity(path)
        let reader = try SQLiteReader(path: path, directOpen: .walAware)
        let version = try UniquenessCheck.readVersion(reader, deadline: deadline)
        let current = try UniquenessCheck.identity(path)
        guard current.st_dev == identity.st_dev, current.st_ino == identity.st_ino else {
            throw ReplyError.targetDrift
        }
        uniqueness = UniquenessCheck(reader: reader, path: path, device: identity.st_dev, inode: identity.st_ino, version: version, afterSend: sendStarted)
    }

    func markSendStarted() {
        // Defer closing the prior observer until cleanup or worker exit.
        sendStarted = true
    }

    /// Rebind the saved audience, target and part in the same fresh transaction
    /// as the outgoing check. The earlier store-wide uniqueness scan remains
    /// mandatory, but must not be repeated inside the short dispatch window.
    func checkBeforeSend(target: MessagesReplyWorkerTarget, request: MessagesReplySendRequest,
                         deadline: WorkerDeadline) throws {
        guard uniqueness != nil, !sendStarted else {
            throw ReplyError.targetDrift
        }
        try target.validate(request, deadline: deadline, checkingBindingOnly: true,
                            maximumReadSeconds: 1, replyDispatch: self)
        try confirmUnchanged(target.databasePath, deadline)
    }

    func confirmUnchanged(_ path: String, _ deadline: WorkerDeadline, afterRead: () throws -> Void = {}) throws {
        guard let uniqueness, uniqueness.afterSend == sendStarted, uniqueness.path.utf8.elementsEqual(path.utf8) else {
            throw ReplyError.targetDrift
        }
        do {
            func checkPath() throws {
                let id = try UniquenessCheck.identity(path)
                guard id.st_dev == uniqueness.device, id.st_ino == uniqueness.inode else { throw ReplyError.targetDrift }
            }
            try checkPath()
            let version = try UniquenessCheck.readVersion(uniqueness.reader, deadline: deadline)
            try afterRead()
            try checkPath()
            try checkMessagesAXDeadline(deadline)
            guard version == uniqueness.version else { throw ReplyError.targetDrift }
        } catch {
            try checkMessagesAXDeadline(deadline)
            throw ReplyError.targetDrift
        }
    }

    // A new worker snapshot must not hide sends since parent resolution.
    func check(in scope: SQLiteReadTransaction, after highwater: Int64) throws {
        guard !sendStarted else { return }
        let rows = try scope.observationRows("""
            SELECT _rowid_ FROM message WHERE _rowid_ > CAST(?1 AS INTEGER)
            AND (typeof(is_from_me) != 'integer' OR is_from_me != 0) LIMIT 1
            """, [String(highwater)])
        guard rows.isEmpty else { throw ReplyError.targetDrift }
    }
}
