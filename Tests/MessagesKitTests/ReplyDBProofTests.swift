import Foundation
import CryptoKit
import SQLite3
import Testing
@testable import MessagesKit
import AppleKit

@Suite("ChatDB exact reply database proof", .serialized)
struct ReplyDBProofTests {
    private let friendBook = AddressBook(contacts: ["12125550100": "Friend Name"])

    @Test func replyProofPreservesAttachmentIdentityWithoutProjectingFilenames() throws {
        let fx = try ChatFixture()
        try fx.addThreadOriginatorColumns()
        try fx.insertMessage(rowid: 70, guid: "reply-target", text: "saved child", chatRowid: 3)
        try fx.exec("INSERT INTO message_attachment_join VALUES(70,10)")
        var db = try makeDB(fx)
        let (_, normal) = try db.exactGet(chat: .rowid(3), message: .rowid(70))
        let (_, proof) = try db.exactGet(chat: .rowid(3), message: .rowid(70),
                                         forNativeAction: true, replyProof: true)
        let stored = try #require(normal.attachments.first)
        let bound = try #require(proof.attachments.first)
        #expect(stored.filename != nil && stored.guid != nil)
        #expect(bound.rowid == stored.rowid && bound.guid == stored.guid)
        #expect(bound.filename == nil && bound.path == nil)
    }

    private func makeDB(_ fx: ChatFixture) throws -> ChatDB {
        try ChatDB(path: fx.path, book: friendBook, copyToTemp: false, homeDirectoryForTilde: fx.homePath)
    }

    @Test(arguments: [false, true], [MessagesNativeTargetLookup.GUIDTable.chat, .message])
    func replyGUIDLookupSkipsUnrelatedNumericOwners(textAffinity: Bool, table: MessagesNativeTargetLookup.GUIDTable) throws {
        var connection: OpaquePointer?
        try #require(sqlite3_open(":memory:", &connection) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        try #require(sqlite3_exec(connection, """
            CREATE TABLE \(table.rawValue)(guid \(textAffinity ? "TEXT COLLATE NOCASE" : ""));
            CREATE INDEX message_guid ON \(table.rawValue)(guid COLLATE BINARY);
            WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<8192)
                INSERT INTO \(table.rawValue) SELECT \(textAffinity ? "printf('%d-noise', i)" : "i") FROM ids;
            WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<4096)
                INSERT INTO \(table.rawValue) SELECT 1.500000000001 FROM ids;
            WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<8192)
                INSERT INTO \(table.rawValue) SELECT 9000000000000000000 + i FROM ids;
            INSERT INTO \(table.rawValue) VALUES ('1.5'), ('9000000000000000000');
            INSERT INTO \(table.rawValue) VALUES ('0123-abcd'), ('8192'), ('65536.5'), (65536.5);
            """, nil, nil, nil) == SQLITE_OK)
        for (guid, owners) in [("1.5", textAffinity ? 1 : 0), ("9000000000000000000", textAffinity ? 1 : 0),
                               ("0123-abcd", 1), ("9876-absent", 0), ("9001", 0),
                               ("8192", textAffinity ? 1 : 2), ("65536.5", 2), ("8191.25", 0), ("0.0", 0)] {
            let sql = "SELECT rowid FROM \(table.rawValue) WHERE \(MessagesNativeTargetLookup.guidBytesPredicate(for: guid, in: table)) LIMIT 2"
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            try #require(sqlite3_bind_text(statement, 1, guid, -1, transient) == SQLITE_OK)
            let bound = Data(guid.utf8).withUnsafeBytes {
                sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient)
            }
            try #require(bound == SQLITE_OK)
            for _ in 0..<owners { try #require(sqlite3_step(statement) == SQLITE_ROW) }
            try #require(sqlite3_step(statement) == SQLITE_DONE)
            #expect(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0) < 1000)
        }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func replyStoredTextDistinguishesMalformedUTF16FromReplacement(_ order: ChatFixture.UTF16Encoding) throws {
        let little = order == .littleEndian
        let encoding = try MessagesNativeTargetLookup.StoredTextEncoding(
            probe: .blob(Data(little ? [0x41, 0x00] : [0x00, 0x41])))
        for bytes: [UInt8] in [[0x41], little ? [0x00, 0xD8] : [0xD8, 0x00],
                               little ? [0x00, 0xDC] : [0xDC, 0x00]] {
            #expect(throws: SQLiteReadTransaction.Failure.invalidText) {
                try encoding.exactText(.blob(Data(bytes)))
            }
        }
        let replacement = Data(little ? [0xFD, 0xFF] : [0xFF, 0xFD])
        #expect(try encoding.exactText(.blob(replacement)) == "�")
    }

    @Test(arguments: ["UTF-8", "UTF-16le", "UTF-16be"])
    func replyReceiptRejectsBothPhysicalAndUTF8BlobOwners(_ encoding: String) throws {
        let fixture = try ChatFixture()
        let path = URL(fileURLWithPath: fixture.homePath).appendingPathComponent("encoded.sqlite").path
        var writer: OpaquePointer?
        try #require(sqlite3_open(path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        func execute(_ sql: String) throws {
            try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
        }
        try execute("""
            PRAGMA encoding='\(encoding)';
            CREATE TABLE message(guid TEXT, service TEXT DEFAULT 'iMessage');
            CREATE UNIQUE INDEX message_guid ON message(guid);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            INSERT INTO message(rowid, guid) VALUES(6, 'réply');
            INSERT INTO chat_message_join VALUES(3, 6);
            """)
        func verify(_ expected: Bool, guid: String = "réply") throws {
            let direct = try ChatDB(path: path, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: fixture.homePath)
            #expect(try direct.exactReplyResultBelongsToChat(messageRowid: 6, guid: guid, chatRowid: 3) == expected)
            try SQLiteReader.withBoundedReadTransaction(path: path, limits: .init(timeout: 1, rows: 50, bytes: 8192, valueBytes: 1024), isCancelled: { false }) { scope in
                let db = ChatDB(replyRead: scope, location: .init(path: path, home: fixture.homePath), book: AddressBook())
                let belongs = try db.exactReplyResultBelongsToChat(messageRowid: 6, guid: guid, chatRowid: 3)
                #expect(belongs == expected)
            }
        }
        try verify(true)
        try execute("UPDATE message SET service='SMS' WHERE rowid=6")
        try verify(false)
        try execute("UPDATE message SET service=CAST('iMessage' AS BLOB) WHERE rowid=6")
        try verify(false)
        try execute("UPDATE message SET service='iMessage' WHERE rowid=6")
        try execute("INSERT INTO message(rowid, guid) VALUES(7, X'72c3a9706c79')")
        try verify(false)
        try execute("UPDATE message SET guid = CAST('réply' AS BLOB) WHERE rowid=7")
        try verify(false)
        try execute("UPDATE message SET guid = X'72c3a9706c7900' WHERE rowid=7")
        try verify(true)
        try execute("UPDATE message SET guid='réply' || char(0) || 'suffix' WHERE rowid=6")
        try verify(false, guid: "réply\0suffix")
        try execute("UPDATE message SET guid='réply' WHERE rowid=6")
        try verify(true)
    }

    @Test(arguments: ["123", "-123", "1.5", "0.0", "1e-300", "1e999", "-1e999",
                      "1.23*2.34", "-1.23*2.34", "5e-324", "1.7976931348623157e308"])
    func numericStorageCannotHideACompetingReplyGUID(_ expression: String) throws {
        let fx = try ChatFixture()
        // An untyped column preserves the native storage class of each insert.
        try fx.exec("""
            ALTER TABLE message RENAME COLUMN guid TO original_guid;
            ALTER TABLE message ADD COLUMN guid;
            UPDATE message SET guid=CAST(\(expression) AS TEXT) WHERE ROWID=6;
            """)
        let stored = try SQLiteReader(path: fx.path).rows("SELECT guid FROM message WHERE ROWID=6")
        let guid = try #require(stored.first?.text("guid"))
        #expect(try makeDB(fx).exactReplyResultBelongsToChat(messageRowid: 6, guid: guid, chatRowid: 3))
        try fx.exec("INSERT INTO message(ROWID,guid) VALUES(9001, \(expression))")
        #expect(try !makeDB(fx).exactReplyResultBelongsToChat(messageRowid: 6, guid: guid, chatRowid: 3))
    }

    @Test func replyReceiptRequiresExactBytesAndTextStorageForItsSoleOwner() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            UPDATE message SET guid='prefix' WHERE ROWID=6;
            INSERT INTO message(ROWID, guid) VALUES (9000, 'prefix' || char(0) || 'suffix');
            """)
        #expect(try makeDB(fx).exactReplyResultBelongsToChat(messageRowid: 6, guid: "prefix", chatRowid: 3))
        for guid in ["prefix\0suffix", "missing", ""] {
            #expect(try !makeDB(fx).exactReplyResultBelongsToChat(messageRowid: 6, guid: guid, chatRowid: 3))
        }
        try fx.exec("UPDATE message SET guid=CAST(guid AS BLOB) WHERE ROWID=6")
        #expect(try !makeDB(fx).exactReplyResultBelongsToChat(messageRowid: 6, guid: "prefix", chatRowid: 3))
    }

    @Test(arguments: [
        ([nil, 0], nil, false), ([nil, 0], 0, false),
        ([nil, 2], nil, false), ([nil, 2], 2, true),
        ([0, 1, 0], 0, false), ([0, 1, 0], 1, true),
        ([2, 1, 2], 2, false), ([2], nil, true), ([0, 1], 0, true), ([0, 1], nil, false)
    ] as [([Int?], Int?, Bool)])
    func replyRequiresOneNativeActionTarget(_ indices: [Int?], _ selected: Int?, _ eligible: Bool) throws {
        let fx = try replyFixture()
        let body = NSMutableAttributedString(string: "")
        for index in indices {
            let attributes = index.map { [replyNativePartKey: NSNumber(value: $0)] } ?? [:]
            body.append(NSAttributedString(string: "same", attributes: attributes))
        }
        try fx.insertMessage(rowid: 80, guid: "synthetic-reply-part", text: "same",
            attributedBody: NSArchiver.archivedData(withRootObject: body), chatRowid: 3, date: fx.base)
        var db = try makeDB(fx)
        let (_, message) = try db.exactGet(chat: .rowid(3), message: .rowid(80))
        #expect(message.body == "same")
        #expect(message.native_parts_available)
        #expect(Set(message.native_parts?.map(\.index) ?? []) == Set(indices.compactMap { $0 }))
        if eligible {
            let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(80), partIndex: selected)
            #expect(target.native_part == (selected ?? 2))
        } else {
            #expect(throws: AppleError.self) {
                try db.exactReplyTarget(chat: .rowid(3), message: .rowid(80), partIndex: selected)
            }
        }
    }

    @Test func normalizedDisplayTextCannotProveAReplyAddress() throws {
        let fx = try replyFixture()
        let text = "apple-cli-test target"
        var archive = nativeReplyArchive(text, [(replyNativePartKey, NSNumber(value: 2),
                                                NSRange(location: 0, length: text.utf16.count))])
        let bytes = Data(text.utf8)
        let range = try #require(archive.range(of: bytes))
        #expect(archive[range.lowerBound - 1] == UInt8(bytes.count))
        archive[range.lowerBound - 1] = UInt8(bytes.count + 3)
        archive.replaceSubrange(range, with: Data([0xef, 0xbb, 0xbf]) + bytes)
        try fx.insertMessage(rowid: 80, guid: "synthetic-reply-display", attributedBody: archive,
                             chatRowid: 3, date: fx.base)
        var db = try makeDB(fx)
        let (_, message) = try db.exactGet(chat: .rowid(3), message: .rowid(80))
        #expect(message.native_parts_available)
        #expect(message.native_parts?.first?.index == 2)
        #expect(throws: AppleError.self) {
            try db.exactReplyTarget(chat: .rowid(3), message: .rowid(80), partIndex: 2)
        }
    }

    @Test(arguments: [60, 61])
    func nestedReplyRequiresOneNativeTargetOnEachMessage(_ ambiguousRow: Int) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2'")
        let text = "same same"
        let archive = nativeReplyArchive(text, [(replyNativePartKey, NSNumber(value: 2),
                                                 NSRange(location: 5, length: 4))])
        let hex = archive.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)' WHERE ROWID=\(ambiguousRow)")
        var db = try makeDB(fx)
        #expect(throws: AppleError.self) {
            try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), partIndex: 2, allowingNested: true)
        }
    }

    @Test func replyTargetAllowsIncomingDirectRootWithSingleResolvedParticipant() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)

        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: nil)

        #expect(target.chat_rowid == 3)
        #expect(target.message_rowid == 60)
        #expect(target.message_guid == "reply-root")
        #expect(target.native_part == 2)
        #expect(target.part_guid == nil)
        #expect(target.participants == ["+12125550100"] && !target.isGroup)
        #expect(target.root_is_from_me == false)
        #expect(target.is_from_me == false)
        #expect(target.thread_root.message_rowid == target.message_rowid)
        #expect(target.thread_root.message_guid == target.message_guid)
        #expect(target.thread_root.native_part == target.native_part)
        #expect(target.thread_originator.reason == "no-linkage")
    }

    @Test(arguments: ["2", "2:0", "2:4", "2:opaque:suffix"])
    func nestedCandidateRetainsSelectedIdentitySeparateFromRoot(rawPart: String) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: sqlString(rawPart))
        try fx.exec("UPDATE message SET is_from_me = 1 WHERE ROWID = 61;")
        var db = try makeDB(fx)
        // The default resolver remains root-only; nested callers must opt in.
        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), partIndex: 2)
        }
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        #expect(target.message_rowid == 61)
        #expect(target.message_guid == "nested-root")
        #expect(target.native_part == 2)
        #expect(target.is_from_me)
        #expect(!target.root_is_from_me)
        #expect(target.thread_root.message_rowid == 60)
        #expect(target.thread_root.message_guid == "reply-root")
        #expect(target.thread_root.native_part == 2)
        #expect(target.thread_originator.raw_part == rawPart)
    }

    @Test(arguments: ["0", "0:0", "0:4"])
    func nestedCandidateSupportsNativePartZero(rawPart: String) throws {
        let fx = try replyFixture()
        let body = "apple-cli-test root"
        let archive = nativeReplyArchive(body, [(replyNativePartKey, NSNumber(value: 0), NSRange(location: 0, length: body.utf16.count))])
        try fx.insertMessage(rowid: 80, guid: "zero-root", attributedBody: archive, chatRowid: 3, date: fx.base)
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'zero-root'", partSQL: sqlString(rawPart))
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        #expect(!target.is_from_me)
        #expect(target.thread_root.message_rowid == 80)
        #expect(target.thread_root.native_part == 0)
        #expect(target.thread_originator.raw_part == rawPart)
    }

    @Test(arguments: ["NULL", "''", "'02'", "'-2'", "'٢'", "'2/2:0'", "':2'",
                      "'18446744073709551615'", "'99999999999999999999999999999'", "X'32'"])
    func nestedCandidateRejectsInvalidOrPartialNativeMarker(partSQL: String) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: partSQL)
        var db = try makeDB(fx)
        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        }
    }

    @Test(arguments: [
        "UPDATE message SET thread_originator_guid = NULL WHERE ROWID = 61;",
        "UPDATE message SET thread_originator_guid = X'7265706c792d726f6f74' WHERE ROWID = 61;",
        "UPDATE message SET thread_originator_guid = 'absent' WHERE ROWID = 61;",
        "UPDATE message SET thread_originator_guid = 'nested-root' WHERE ROWID = 61;",
        "UPDATE message SET thread_originator_guid = 'group-root' WHERE ROWID = 61;",
        "UPDATE message SET thread_originator_part = '3' WHERE ROWID = 61;",
        "UPDATE message SET thread_originator_guid = 'multi-root', thread_originator_part = '4' WHERE ROWID = 61;",
        "UPDATE message SET thread_originator_guid = 'nested-root', thread_originator_part = '2' WHERE ROWID = 60;",
        "UPDATE message SET thread_originator_guid = 'another-root', thread_originator_part = '2' WHERE ROWID = 60;",
        "UPDATE message SET thread_originator_guid = 'partial' WHERE ROWID = 60;",
        "UPDATE message SET guid = 'reply-root' WHERE ROWID = 62;",
        "UPDATE message SET guid = 'nested-root' WHERE ROWID = 70;",
        "UPDATE message SET is_from_me = 2 WHERE ROWID = 60;",
        "UPDATE message SET is_from_me = X'31' WHERE ROWID = 61;",
        "UPDATE message SET attributedBody = X'000102' WHERE ROWID = 60;",
        "UPDATE message SET attributedBody = (SELECT attributedBody FROM message WHERE ROWID = 62) WHERE ROWID = 61;",
        "INSERT INTO chat_message_join VALUES (3,60);",
        "INSERT INTO chat_message_join VALUES (3,61);",
        "INSERT INTO chat_message_join VALUES (1,60);",
        "INSERT INTO chat_message_join VALUES (1,61);",
        "INSERT INTO chat_message_join VALUES (1,'60');",
        "INSERT INTO chat_message_join VALUES (1,'61');",
        "UPDATE message SET thread_originator_guid = '' WHERE ROWID = 60;",
        "UPDATE message SET thread_originator_part = '' WHERE ROWID = 60;",
        "UPDATE message SET thread_originator_guid = '', thread_originator_part = '' WHERE ROWID = 60;",
        "UPDATE chat_message_join SET chat_id = 1 WHERE message_id = 60;",
        "ALTER TABLE message DROP COLUMN thread_originator_guid;",
    ])
    func nestedCandidateRejectsInvalidRootGraphAndStorage(mutation: String) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2'")
        try fx.exec(mutation)
        var db = try makeDB(fx)
        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), partIndex: 2, allowingNested: true)
        }
    }

    @Test(arguments: ["60", "61"], [false, true])
    func nestedCandidateRejectsMalformedJoinStorage(rowid: String, additionalConversation: Bool) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2'")
        try weakenChatMessageJoinAffinity(fx)
        if additionalConversation {
            try fx.exec("INSERT INTO chat_message_join VALUES (1,'\(rowid)');")
        } else {
            try fx.exec("UPDATE chat_message_join SET message_id = '\(rowid)' WHERE message_id = \(rowid);")
        }
        var db = try makeDB(fx)
        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        }
    }

    @Test func nestedCandidateRejectsCompleteTwoHopChain() throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2'")
        try fx.setThreadOriginator(rowid: 60, guidSQL: "'multi-root'", partSQL: "'4'")
        var db = try makeDB(fx)
        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        }
    }

    @Test(arguments: ["nested-root", "reply-root"])
    func nestedCandidateDoesNotRelaxSelectedParentCorrespondence(observedParent: String) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2:0'")
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertReplyResult(fx, rowid: highwater + 1, guid: "nested-result", text: "sent", chatRowid: 3,
                              parentGUID: observedParent, parentPart: "2", isFromMe: 1)
        db = try makeDB(fx)
        let proof = try ChatDB.judgeExactReplyCorrespondence(
            scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater), target: target, expectedText: "sent")
        #expect(proof.status == (observedParent == "nested-root" ? "verified" : "uncertain"))
        #expect(proof.reason == (observedParent == "nested-root" ? nil : "matching-row-wrong-parent"))
    }

    @Test(arguments: ["reply-root", "nested-root", "other-root"], ["2", "2:0:4", "3", "02"])
    func nestedRootTextProofKeepsNativeRelationshipExact(parent: String, part: String) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2:0'")
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertReplyResult(fx, rowid: highwater + 1, guid: "nested-result", text: "sent", chatRowid: 3,
                              parentGUID: parent, parentPart: part, isFromMe: 1)
        db = try makeDB(fx)
        let proof = try ChatDB.judgeExactReplyThreadRootCorrespondence(
            scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater), target: target, expectedText: "sent")
        #expect(proof.status == (parent == "reply-root" && ["2", "2:0:4"].contains(part) ? "verified" : "uncertain"))
        if proof.status == "verified" {
            #expect(proof.parent_message_guid == "reply-root")
            #expect(proof.parent_native_part == 2)
        }
    }

    @Test(arguments: ["none", "incoming", "different-outgoing", "duplicate-outgoing", "unknown-ownership",
                      "unknown-body", "missing-guid", "different-body", "overflow", "root-target"])
    func nestedRootTextProofRequiresUnambiguousFreshOutgoing(scenario: String) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2:0'")
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(scenario == "root-target" ? 60 : 61), allowingNested: true)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertReplyResult(fx, rowid: highwater + 1, guid: scenario == "missing-guid" ? nil : "nested-result",
                              text: scenario == "different-body" ? "different" : "sent", chatRowid: 3,
                              parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        switch scenario {
        case "incoming", "different-outgoing", "duplicate-outgoing", "unknown-ownership":
            try insertReplyResult(fx, rowid: highwater + 2, guid: "other", text: scenario == "duplicate-outgoing" ? "sent" : "different",
                                  chatRowid: 3, parentGUID: "reply-root", parentPart: "2",
                                  isFromMeSQL: scenario == "incoming" ? "0" : scenario == "unknown-ownership" ? "NULL" : "1")
        case "unknown-body":
            try fx.exec("UPDATE message SET text=NULL, attributedBody=X'000102' WHERE ROWID=\(highwater + 1);")
        case "overflow":
            for i in 1000..<1129 {
                try insertReplyResult(fx, rowid: Int64(i), guid: "incoming-\(i)", text: "incoming", chatRowid: 3,
                                      parentGUID: nil, parentPart: nil, isFromMe: 0)
            }
        default: break
        }
        db = try makeDB(fx)
        let proof = try ChatDB.judgeExactReplyThreadRootCorrespondence(
            scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater), target: target, expectedText: "sent")
        if ["none", "incoming"].contains(scenario) { #expect(proof.status == "verified") }
        else { #expect(proof.status != "verified") }
    }

    @Test func replyTargetRejectsGroupMultiParticipantNestedAndAmbiguousPart() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)

        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(1), message: .rowid(70), partIndex: 2)
        }
        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), partIndex: 2)
        }
        #expect(throws: (any Error).self) {
            _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(62), partIndex: nil)
        }
        let explicit = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(62), partIndex: 4)
        #expect(explicit.native_part == 4)
    }

    @Test func replyHighwaterIncludesAllMessagesAndChatScanIsExclusiveOrderedAndOverflowAware() throws {
        let fx = try replyFixture()
        try insertReplyResult(fx, rowid: 40, guid: "old-direct", text: "old", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: 101, guid: "new-direct-a", text: "a", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: 100, guid: "new-direct-b", text: "b", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: 200, guid: "new-group", text: "group", chatRowid: 1, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        var db = try makeDB(fx)

        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        #expect(highwater == 200)
        try insertReplyResult(fx, rowid: 202, guid: "after-a", text: "after", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: 204, guid: "after-c", text: "after", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: 203, guid: "after-b", text: "after", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: 205, guid: "after-other-chat", text: "other", chatRowid: 1, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        db = try makeDB(fx)

        let scan = try db.exactReplyRows(chatRowid: 3, afterHighwater: highwater)
        #expect(scan.overflow == false)
        #expect(scan.rows.map(\.rowid) == [202, 203, 204])

        for idx in 0..<129 {
            try insertReplyResult(fx, rowid: 300 + Int64(idx), guid: "overflow-\(idx)", text: "overflow", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        }
        db = try makeDB(fx)
        let overflow = try db.exactReplyRows(chatRowid: 3, afterHighwater: 299)
        #expect(overflow.overflow == true)
        #expect(overflow.rows_examined == 129)
    }

    @Test func replyProofVerifiesExactUTF8AndRejectsCanonicalUnicodeNearMatch() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        let composed = "caf\u{00e9}"
        let decomposed = "cafe\u{0301}"
        #expect(composed.utf8.elementsEqual(decomposed.utf8) == false)
        try insertReplyResult(fx, rowid: highwater + 1, guid: "unicode-near", text: decomposed, chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: highwater + 2, guid: "unicode-exact", text: composed, chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        db = try makeDB(fx)

        let proof = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                             target: target,
                                                             expectedText: composed)

        #expect(proof.status == "verified")
        #expect(proof.message_rowid == highwater + 2)
        #expect(proof.message_guid == "unicode-exact")
        #expect(proof.parent_message_guid == "reply-root")
        #expect(proof.parent_native_part == 2)
    }

    @Test func replyProofTreatsUnknownOutgoingBodyAsUncertainAndIgnoresIncomingOrUnrelatedRows() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertReplyResult(fx, rowid: highwater + 1, guid: "incoming-same-text", text: "sent", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 0)
        try insertReplyResult(fx, rowid: highwater + 2, guid: "outgoing-other", text: "different", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        db = try makeDB(fx)
        let waiting = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                               target: target,
                                                               expectedText: "sent")
        #expect(waiting.status == "waiting")

        try insertUnknownBodyReplyResult(fx, rowid: highwater + 3, guid: "unknown-body", chatRowid: 3,
                                         parentGUID: "reply-root", parentPart: "2")
        db = try makeDB(fx)
        let uncertain = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                                 target: target,
                                                                 expectedText: "sent")
        #expect(uncertain.status == "uncertain")
        #expect(uncertain.reason == "unknown-outgoing-body")
    }

    @Test func replyProofMarksTextMatchingMalformedWrongAssociationAndDuplicatesUncertain() throws {
        let cases: [(String, String?, String?, String)] = [
            ("missing-guid", nil, "2", "matching-row-missing-parent-guid"),
            ("wrong-guid", "other-root", "2", "matching-row-wrong-parent"),
            ("missing-part", "reply-root", nil, "matching-row-missing-parent-part"),
            ("wrong-part", "reply-root", "3", "matching-row-wrong-parent"),
            ("malformed-part", "reply-root", "03", "matching-row-malformed-parent"),
        ]

        for (name, parentGUID, parentPart, reason) in cases {
            let fx = try replyFixture()
            var db = try makeDB(fx)
            let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
            let highwater = try db.exactReplyHighwater(chatRowid: 3)
            try insertReplyResult(fx, rowid: highwater + 1, guid: name, text: "sent", chatRowid: 3,
                                  parentGUID: parentGUID, parentPart: parentPart, isFromMe: 1)
            db = try makeDB(fx)
            let proof = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                                 target: target,
                                                                 expectedText: "sent")
            #expect(proof.status == "uncertain")
            #expect(proof.reason == reason)
        }

        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertReplyResult(fx, rowid: highwater + 1, guid: "dup-a", text: "sent", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try insertReplyResult(fx, rowid: highwater + 2, guid: "dup-b", text: "sent", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        db = try makeDB(fx)
        let duplicate = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                                 target: target,
                                                                 expectedText: "sent")
        #expect(duplicate.status == "uncertain")
        #expect(duplicate.reason == "duplicate-matching-replies")
    }

    @Test func replyTargetRejectsMalformedAndUnknownDirectChatStyles() throws {
        for styleSQL in ["99", "45.5", "X'3435'", "'unsupported-style'", "NULL"] {
            let fx = try replyFixture()
            try fx.exec("UPDATE chat SET style = \(styleSQL) WHERE ROWID = 3;")
            var db = try makeDB(fx)
            #expect(throws: (any Error).self) {
                _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
            }
        }
    }

    @Test func replyTargetRejectsMalformedChatGuidAndParticipantJoinStorage() throws {
        do {
            let fx = try replyFixture()
            try fx.exec("UPDATE chat SET guid = X'6261642d67756964' WHERE ROWID = 3;")
            var db = try makeDB(fx)
            #expect(throws: (any Error).self) {
                _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
            }
        }

        do {
            let fx = try replyFixture()
            try weakenChatHandleJoinAffinity(fx)
            try fx.exec("DELETE FROM chat_handle_join WHERE chat_id = 3; INSERT INTO chat_handle_join VALUES ('3','1');")
            var db = try makeDB(fx)
            #expect(throws: (any Error).self) {
                _ = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
            }
        }
    }

    @Test func replyHighwaterAndScanRejectMalformedRawMembershipEvidence() throws {
        do {
            let fx = try replyFixture()
            try weakenChatMessageJoinAffinity(fx)
            try insertReplyResult(fx, rowid: 120, guid: "malformed-highwater", text: "sent", chatRowidSQL: "'3'", messageRowidSQL: "'120'", parentGUID: "reply-root", parentPart: "2", isFromMeSQL: "1")
            let db = try makeDB(fx)
            #expect(throws: (any Error).self) {
                _ = try db.exactReplyHighwater(chatRowid: 3)
            }
        }

        do {
            let fx = try replyFixture()
            var db = try makeDB(fx)
            let highwater = try db.exactReplyHighwater(chatRowid: 3)
            try weakenChatMessageJoinAffinity(fx)
            try insertReplyResult(fx, rowid: highwater + 1, guid: "malformed-scan", text: "sent", chatRowidSQL: "'3'", messageRowidSQL: "'\(highwater + 1)'", parentGUID: "reply-root", parentPart: "2", isFromMeSQL: "1")
            db = try makeDB(fx)
            #expect(throws: (any Error).self) {
                _ = try db.exactReplyRows(chatRowid: 3, afterHighwater: highwater)
            }
        }
    }

    @Test func replyProofRequiresByteExactParentGUIDMatch() throws {
        let fx = try replyFixture()
        let composed = "parent-caf\u{00e9}"
        let decomposed = "parent-cafe\u{0301}"
        #expect(composed.utf8.elementsEqual(decomposed.utf8) == false)
        try fx.exec("UPDATE message SET guid = \(sqlString(composed)) WHERE ROWID = 60;")
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertReplyResult(fx, rowid: highwater + 1, guid: "unicode-parent", text: "sent", chatRowid: 3,
                              parentGUID: decomposed, parentPart: "2", isFromMe: 1)
        db = try makeDB(fx)
        let proof = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                             target: target,
                                                             expectedText: "sent")
        #expect(proof.status == "uncertain")
        #expect(proof.reason == "matching-row-wrong-parent")
    }

    @Test func replyProofRejectsLossyOutgoingOwnershipAndBodyEvidence() throws {
        do {
            let fx = try replyFixture()
            var db = try makeDB(fx)
            let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
            let highwater = try db.exactReplyHighwater(chatRowid: 3)
            try insertReplyResult(fx, rowid: highwater + 1, guid: "real-ownership", text: "sent", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMeSQL: "1.5")
            db = try makeDB(fx)
            let proof = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                                 target: target,
                                                                 expectedText: "sent")
            #expect(proof.status == "uncertain")
            #expect(proof.reason == "unknown-ownership")
        }

        do {
            let fx = try replyFixture()
            var db = try makeDB(fx)
            let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
            let highwater = try db.exactReplyHighwater(chatRowid: 3)
            try insertReplyResult(fx, rowid: highwater + 1, guid: "blob-text", textSQL: "X'73656e74'", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
            db = try makeDB(fx)
            let proof = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                                 target: target,
                                                                 expectedText: "sent")
            #expect(proof.status == "uncertain")
            #expect(proof.reason == "unknown-outgoing-body")
        }
    }

    @Test func replyProofRejectsMatchingRowsWithMissingGuidOrWrongChat() throws {
        let target = ChatDB.ExactReplyTarget(chat_rowid: 3, chat_guid: "chat-guid", message_rowid: 60,
                                            message_guid: "reply-root", native_part: 2, part_guid: nil,
                                            participants: ["+12125550100"], isGroup: false, is_from_me: false,
                                            thread_root: .init(message_rowid: 60, message_guid: "reply-root", native_part: 2,
                                                               part_guid: nil, is_from_me: false, nestedPart: nil),
                                            thread_originator: .init(available: true, reason: "no-linkage",
                                                                     message_guid: nil, raw_part: nil, native_part: nil))
        let originator = ChatDB.ExactThreadOriginator(available: true, reason: "available",
                                                      message_guid: "reply-root", raw_part: "2", native_part: 2)
        let missingGUID = ChatDB.ExactReplyRow(rowid: 61, message_guid: nil, messageGUIDMalformed: false,
                                               selected_chat_rowid: 3, ownershipKnown: true, is_from_me: true,
                                               bodyKnown: true, body: "sent", thread_originator: originator, sendState: .sent)
        let missingProof = try ChatDB.judgeExactReplyCorrespondence(
            scan: ChatDB.ExactReplyRowScan(chat_rowid: 3, after_highwater: 60,
                                           row_limit: ChatDB.ExactReplyRowScan.rowLimit,
                                           rows_examined: 1, overflow: false, rows: [missingGUID]),
            target: target,
            expectedText: "sent")
        #expect(missingProof.status == "uncertain")
        #expect(missingProof.reason == "matching-row-missing-guid")

        let wrongChat = ChatDB.ExactReplyRow(rowid: 62, message_guid: "result", messageGUIDMalformed: false,
                                             selected_chat_rowid: 4, ownershipKnown: true, is_from_me: true,
                                             bodyKnown: true, body: "sent", thread_originator: originator, sendState: .sent)
        let wrongChatProof = try ChatDB.judgeExactReplyCorrespondence(
            scan: ChatDB.ExactReplyRowScan(chat_rowid: 3, after_highwater: 60,
                                           row_limit: ChatDB.ExactReplyRowScan.rowLimit,
                                           rows_examined: 1, overflow: false, rows: [wrongChat]),
            target: target,
            expectedText: "sent")
        #expect(wrongChatProof.status == "uncertain")
        #expect(wrongChatProof.reason == "matching-row-wrong-chat")
    }

    @Test func replyProofOverflowCountsIncomingRowsBeforeFiltering() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        for idx in 0..<129 {
            let rowid = Int64(1_000 + idx)
            try insertReplyResult(fx, rowid: rowid, guid: "incoming-overflow-\(idx)",
                                  text: "sent", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 0)
        }
        db = try makeDB(fx)
        let scan = try db.exactReplyRows(chatRowid: 3, afterHighwater: highwater)
        let proof = try ChatDB.judgeExactReplyCorrespondence(scan: scan, target: target, expectedText: "sent")
        #expect(scan.overflow == true)
        #expect(scan.rows_examined == 129)
        #expect(proof.status == "uncertain")
        #expect(proof.reason == "row-limit-exceeded")
    }

    @Test func replyProofUsesFreshScansForDelayedRows() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)

        let first = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                             target: target,
                                                             expectedText: "sent")
        #expect(first.status == "waiting")

        try insertReplyResult(fx, rowid: highwater + 1, guid: "delayed", text: "sent", chatRowid: 3, parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        db = try makeDB(fx)
        let second = try ChatDB.judgeExactReplyCorrespondence(scan: db.exactReplyRows(chatRowid: 3, afterHighwater: highwater),
                                                              target: target,
                                                              expectedText: "sent")
        #expect(second.status == "verified")
        #expect(second.message_guid == "delayed")
    }

    @Test func textReplyWaitsForTheSameOutgoingRowToBecomeSent() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        let id = highwater + 1
        try insertReplyResult(fx, rowid: id, guid: "outgoing", text: "sent", chatRowid: 3,
                              parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        for sent in [0, 1] {
            try fx.exec("UPDATE message SET is_sent=\(sent) WHERE ROWID=\(id)")
            db = try makeDB(fx)
            let scan = try db.exactReplyRows(chatRowid: 3, afterHighwater: highwater)
            let proof = try ChatDB.judgeExactReplyCorrespondence(scan: scan, target: target, expectedText: "sent")
            #expect(proof.status == (sent == 0 ? "waiting" : "verified"))
            #expect(proof.message_rowid == (sent == 0 ? nil : id))
        }
    }

    @Test(arguments: ["sent", "pending", "failed", "unknown", "second-outgoing", "child-originator"])
    func nestedRootAttachmentProofPreservesSendStateAndAmbiguity(scenario: String) throws {
        let fx = try replyFixture()
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2:0'")
        let bytes = Data("apple-cli-test attachment reply".utf8)
        let url = URL(fileURLWithPath: fx.homePath).appendingPathComponent("Library/Messages/Attachments/zz/nested.bin")
        try bytes.write(to: url)
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(61), allowingNested: true)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "nested-attachment", textSQL: "NULL", chatRowid: 3,
                                        parentGUID: scenario == "child-originator" ? target.message_guid : "reply-root", parentPart: "2:0:4", attachmentRowid: 401,
                                        attachmentGUID: "nested-file", filename: url.path, totalBytesSQL: String(bytes.count))
        let sent = scenario == "pending" ? "0" : scenario == "unknown" ? "NULL" : "1"
        let error = scenario == "failed" ? "1" : "0"
        try fx.exec("UPDATE message SET is_sent=\(sent),error=\(error) WHERE ROWID=\(highwater + 1);")
        if scenario == "second-outgoing" {
            try insertReplyResult(fx, rowid: highwater + 2, guid: "unrelated-send", text: "different", chatRowid: 3,
                                  parentGUID: nil, parentPart: nil, isFromMe: 1)
        }
        db = try makeDB(fx)
        let scan = try db.exactReplyRows(chatRowid: 3, afterHighwater: highwater)
        let strict = try db.exactReplyAttachmentCorrespondence(scan: scan, target: target,
                                                               expectedAttachmentSHA256: sha256(bytes), expectedAttachmentSize: bytes.count)
        if scenario != "child-originator" { #expect(strict.reason == "matching-row-wrong-parent") }
        let root = try db.exactReplyThreadRootAttachmentCorrespondence(scan: scan, target: target,
                                                                       expectedAttachmentSHA256: sha256(bytes), expectedAttachmentSize: bytes.count)
        switch scenario {
        case "sent":
            #expect(root.status == "verified")
            #expect(root.parent_message_guid == "reply-root")
            #expect(root.attachment_sha256 == sha256(bytes))
        case "child-originator": #expect(root.reason == "matching-row-wrong-parent")
        case "pending": #expect(root.status == "waiting")
        case "failed": #expect(root.reason == "matching-row-send-failed")
        case "unknown": #expect(root.reason == "matching-row-send-state-unavailable")
        default: #expect(root.reason == "multiple-fresh-outgoing")
        }
    }

    @Test(arguments: ["NULL", "text", "attributedBody"])
    func attachmentReplyDistinguishesMissingBodyFromEmptyBlob(_ storedBody: String) throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        let rowid = highwater + 1
        try insertAttachmentReplyResult(fx, rowid: rowid, guid: "reply-file", textSQL: "NULL", chatRowid: 3,
                                        parentGUID: "reply-root", parentPart: "2", attachmentRowid: 401,
                                        attachmentGUID: "reply-attachment",
                                        filename: "~/Library/Messages/Attachments/zz/apple-cli-present.png",
                                        totalBytesSQL: "3")
        try fx.exec("UPDATE message SET is_sent=1 WHERE ROWID=\(rowid)")
        if storedBody == "text" {
            try fx.exec("UPDATE message SET text=X'' WHERE ROWID=\(rowid)")
        } else if storedBody == "attributedBody" {
            try fx.exec("UPDATE message SET attributedBody=X'' WHERE ROWID=\(rowid)")
        }
        db = try makeDB(fx)
        let proof = try db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater,
                                                              target: target, expectedAttachmentSHA256: sha256(Data([1, 2, 3])),
                                                              expectedAttachmentSize: 3)
        if storedBody == "NULL" {
            #expect(proof.status == "verified")
            #expect(proof.message_guid == "reply-file")
        } else {
            #expect(proof.status == "uncertain")
            #expect(proof.reason == "unknown-outgoing-body")
            #expect(proof.message_guid == nil)
        }
    }

    @Test(arguments: ["0", "1", "NULL", "'invalid'", "0.5", "X'00'"], ["1", "0", "NULL", "'invalid'", "0.5", "X'00'"])
    func attachmentReplyProofRequiresOneJoinedAttachmentWithMatchingContent(errorSQL: String, sentSQL: String) throws {
        let fx = try replyFixture()
        let attachmentURL = URL(fileURLWithPath: fx.homePath)
            .appendingPathComponent("Library/Messages/Attachments/zz/apple-cli-reply.bin")
        let bytes = Data("apple-cli-test attachment reply".utf8)
        try bytes.write(to: attachmentURL)
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "attachment-reply",
                                        textSQL: "NULL", chatRowid: 3,
                                        parentGUID: "reply-root", parentPart: "2",
                                        attachmentRowid: 401, attachmentGUID: "attachment-guid",
                                        filename: "~/Library/Messages/Attachments/zz/apple-cli-reply.bin",
                                        totalBytesSQL: String(bytes.count))
        try fx.exec("UPDATE message SET error=\(errorSQL),is_sent=\(sentSQL) WHERE ROWID=\(highwater + 1);")
        db = try makeDB(fx)

        let proof = try db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater,
                                                             target: target, expectedAttachmentSHA256: sha256(bytes),
                                                             expectedAttachmentSize: bytes.count)

        if errorSQL != "0" {
            #expect(proof.status == "uncertain")
            #expect(proof.reason == (errorSQL == "1" ? "matching-row-send-failed" : "matching-row-send-state-unavailable"))
            return
        }
        if sentSQL != "1" {
            #expect(proof.status == (sentSQL == "0" ? "waiting" : "uncertain"))
            #expect(proof.reason == (sentSQL == "0" ? nil : "matching-row-send-state-unavailable"))
            return
        }
        #expect(proof.status == "verified")
        #expect(proof.message_guid == "attachment-reply")
        #expect(proof.attachment_guid == "attachment-guid")
        #expect(proof.attachment_filename == "~/Library/Messages/Attachments/zz/apple-cli-reply.bin")
        #expect(proof.attachment_sha256 == sha256(bytes))
        #expect(proof.attachment_size == bytes.count)
    }

    private static func sharedFile(_ fx: ChatFixture, _ mark: Int64, _ bytes: Data) throws {
        try insertAttachmentReplyResult(fx, rowid: mark + 1, guid: "fresh-reply", textSQL: "NULL",
            chatRowid: 3, parentGUID: "reply-root", parentPart: "2", attachmentRowid: 900,
            attachmentGUID: "shared-file", filename: "~/Library/Messages/Attachments/zz/a.bin",
            totalBytesSQL: String(bytes.count))
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func fileReceiptRefusesMalformedStoredFilename(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try replyFixture(encoding: encoding)
        let filename = "~/Library/Messages/Attachments/zz/file�.bin"
        let bytes = Data("file".utf8)
        try bytes.write(to: URL(fileURLWithPath: fx.homePath + String(filename.dropFirst())))
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "new-file", textSQL: "NULL", chatRowid: 3,
                                        parentGUID: "reply-root", parentPart: "2", attachmentRowid: 401,
                                        attachmentGUID: "file-guid", filename: filename, totalBytesSQL: String(bytes.count))
        for malformed in [false, true] {
            if malformed {
                let units = filename.utf16.map { unit -> String in
                    let value: UInt16 = unit == 0xfffd ? 0xd800 : unit
                    return String(format: "%04x", encoding == .littleEndian ? value.byteSwapped : value)
                }.joined()
                try fx.exec("UPDATE attachment SET filename=CAST(X'\(units)' AS TEXT) WHERE ROWID=401")
            }
            db = try makeDB(fx)
            let result = try db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater,
                target: target, expectedAttachmentSHA256: sha256(bytes), expectedAttachmentSize: bytes.count)
            #expect(result.status == (malformed ? "uncertain" : "verified"))
            if malformed { #expect(result.reason == "malformed-attachment-row") }
        }
    }

    @Test(arguments: [false, true])
    func replyVerifiesCombiningMarkFilenameDirectlyUnderAttachmentRoot(absolute: Bool) throws {
        let fx = try replyFixture()
        let leaf = "\u{301}reply.bin"
        let root = URL(fileURLWithPath: fx.homePath).appendingPathComponent("Library/Messages/Attachments")
        let file = root.appendingPathComponent(leaf)
        let stored = absolute ? file.path : "~/Library/Messages/Attachments/" + leaf
        let bytes = Data("apple-cli-test".utf8)
        try bytes.write(to: file)
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "unicode-reply", textSQL: "NULL",
                                        chatRowid: 3, parentGUID: "reply-root", parentPart: "2",
                                        attachmentRowid: 401, attachmentGUID: "unicode-file", filename: stored,
                                        totalBytesSQL: String(bytes.count))
        db = try makeDB(fx)
        let proof = try db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater,
                                                              target: target, expectedAttachmentSHA256: sha256(bytes),
                                                              expectedAttachmentSize: bytes.count)
        #expect(proof.status == "verified")
        #expect(proof.message_guid == "unicode-reply")
        #expect(proof.attachment_filename == stored)
    }

    @Test(arguments: [false, true])
    func attachmentReplyProofRejectsMalformedJoinsPathsRowsAndContent(threadRoot: Bool) throws {
        for (name, mutation, reason) in [
            ("wrong-chat", { (fx: ChatFixture, _: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: 91, guid: "wrong-chat", textSQL: "NULL", chatRowid: 1,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 501,
                                                attachmentGUID: "a501", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
            }, "waiting"),
            ("wrong-parent", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "wrong-parent", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "other-root", parentPart: "2", attachmentRowid: 502,
                                                attachmentGUID: "a502", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
            }, "matching-row-wrong-parent"),
            ("duplicate-fresh-reply", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "duplicate-a", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 503,
                                                attachmentGUID: "a503", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
                try insertAttachmentReplyResult(fx, rowid: highwater + 2, guid: "duplicate-b", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 504,
                                                attachmentGUID: "a504", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
            }, "duplicate-matching-replies"),
            ("malformed-join-storage", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "malformed-join", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 505,
                                                attachmentGUID: "a505", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
                try weakenMessageAttachmentJoinAffinity(fx)
                try fx.exec("DELETE FROM message_attachment_join WHERE message_id=\(highwater + 1); INSERT INTO message_attachment_join(message_id, attachment_id) VALUES (\(highwater + 1),'505');")
            }, "malformed-attachment-join"),
            ("competing-noncanonical-membership", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                let rowid = highwater + 1
                try insertAttachmentReplyResult(fx, rowid: rowid, guid: "ambiguous-membership", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 505,
                                                attachmentGUID: "a505", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
                try weakenMessageAttachmentJoinAffinity(fx)
                try fx.exec("INSERT INTO message_attachment_join VALUES ('0\(rowid)', 506)")
            }, "duplicate-attachment-joins"),
            ("duplicate-join", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "duplicate-join", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 506,
                                                attachmentGUID: "a506", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
                try fx.exec("""
                    INSERT INTO attachment (ROWID,guid,filename,mime_type,uti,transfer_name,total_bytes,is_sticker,hide_attachment)
                    VALUES (507,'a507','~/Library/Messages/Attachments/zz/a.bin','application/octet-stream','public.data','reply.bin',\(bytes.count),0,0);
                    INSERT INTO message_attachment_join VALUES (\(highwater + 1),507);
                    """)
            }, "duplicate-attachment-joins"),
            ("orphan-join", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "orphan-join", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 508,
                                                attachmentGUID: "a508", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
                try fx.exec("DELETE FROM attachment WHERE ROWID=508;")
            }, "malformed-attachment-join"),
            ("null-filename", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "null-filename", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 509,
                                                attachmentGUID: "a509", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
                try fx.exec("UPDATE attachment SET filename=NULL WHERE ROWID=509;")
            }, "malformed-attachment-row"),
            ("malformed-total-bytes", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "malformed-total", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 510,
                                                attachmentGUID: "a510", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: "'abc'")
            }, "malformed-attachment-row"),
            ("shared-attachment-owner", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try Self.sharedFile(fx, highwater, bytes)
                try fx.exec("INSERT INTO message_attachment_join VALUES(5,900)")
            }, "ambiguous-attachment-ownership"),
            ("duplicate-guid-owner", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try Self.sharedFile(fx, highwater, bytes)
                try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(901,'shared-file')")
            }, "ambiguous-attachment-ownership"),
            ("blob-guid-owner", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try Self.sharedFile(fx, highwater, bytes)
                try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(901,CAST('shared-file' AS BLOB))")
            }, "ambiguous-attachment-ownership"),
            ("raw-dotdot-normalizes-inside-root", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "raw-dotdot", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 511,
                                                attachmentGUID: "a511", filename: "~/Library/Messages/Attachments/zz/../zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
            }, "unsafe-attachment-path"),
            ("symlink-ancestor", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "symlink-ancestor", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 512,
                                                attachmentGUID: "a512", filename: "~/Library/Messages/Attachments/link/a.bin",
                                                totalBytesSQL: String(bytes.count))
            }, "unsafe-attachment-path"),
            ("symlink-before-combining-mark", { (fx: ChatFixture, highwater: Int64, _: URL, bytes: Data) throws in
                let home = URL(fileURLWithPath: fx.homePath)
                let leaf = "\u{301}reply.bin"
                try bytes.write(to: home.appendingPathComponent(leaf))
                let link = home.appendingPathComponent("Library/Messages/Attachments/linked")
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "combining-mark-link", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 515,
                                                attachmentGUID: "a515", filename: link.path + "/" + leaf,
                                                totalBytesSQL: String(bytes.count))
            }, "unsafe-attachment-path"),
            ("symlink-final", { (fx: ChatFixture, highwater: Int64, url: URL, bytes: Data) throws in
                let link = url.deletingLastPathComponent().appendingPathComponent("link.bin")
                try? FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "symlink-final", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 513,
                                                attachmentGUID: "a513", filename: "~/Library/Messages/Attachments/zz/link.bin",
                                                totalBytesSQL: String(bytes.count))
            }, "unsafe-attachment-path"),
            ("same-size-wrong-hash", { (fx: ChatFixture, highwater: Int64, url: URL, bytes: Data) throws in
                try Data(repeating: 0x78, count: bytes.count).write(to: url)
                try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "wrong-hash", textSQL: "NULL", chatRowid: 3,
                                                parentGUID: "reply-root", parentPart: "2", attachmentRowid: 514,
                                                attachmentGUID: "a514", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                                totalBytesSQL: String(bytes.count))
            }, "attachment-content-mismatch"),
        ] as [(String, (ChatFixture, Int64, URL, Data) throws -> Void, String)] {
            let fx = try replyFixture()
            try fx.setThreadOriginator(rowid: 61, guidSQL: "'reply-root'", partSQL: "'2:0'")
            let url = URL(fileURLWithPath: fx.homePath).appendingPathComponent("Library/Messages/Attachments/zz/a.bin")
            let bytes = Data("apple-cli-test attachment reply".utf8)
            try bytes.write(to: url)
            var db = try makeDB(fx)
            let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(threadRoot ? 61 : 60), partIndex: 2, allowingNested: true)
            let highwater = try db.exactReplyHighwater(chatRowid: 3)
            try mutation(fx, highwater, url, bytes)
            db = try makeDB(fx)

            let proof = try threadRoot
                ? db.exactReplyThreadRootAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater,
                                                                 target: target, expectedAttachmentSHA256: sha256(bytes),
                                                                 expectedAttachmentSize: bytes.count)
                : db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater, target: target,
                                                       expectedAttachmentSHA256: sha256(bytes), expectedAttachmentSize: bytes.count)
            #expect(proof.status == (reason == "waiting" ? "waiting" : "uncertain"), "\(name)")
            #expect(proof.reason == (reason == "waiting" ? nil : threadRoot && name == "duplicate-fresh-reply" ? "multiple-fresh-outgoing" : reason), "\(name)")
        }
    }

    @Test func attachmentReplyProofRefusesFIFOBeforeReadingContent() throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        let path = URL(fileURLWithPath: fx.homePath).appendingPathComponent("Library/Messages/Attachments/zz/pipe.bin").path
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "attachment-reply", textSQL: "NULL", chatRowid: 3,
                                        parentGUID: "reply-root", parentPart: "2", attachmentRowid: 401, attachmentGUID: "attachment-guid",
                                        filename: path, totalBytesSQL: "1")
        db = try makeDB(fx)
        try assertFIFORefusedWithoutWaiting(path: path) {
            let proof = try db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater, target: target,
                                                                 expectedAttachmentSHA256: sha256(Data([0])), expectedAttachmentSize: 1)
            #expect(proof.status == "uncertain")
            #expect(proof.reason == "attachment-content-mismatch")
        }
    }

    @Test(arguments: ["unchanged", "missing", "same-bytes", "different-bytes", "symlink"])
    func attachmentReplyRechecksPersistedPathAfterReading(_ replacement: String) throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        let storedPath = URL(fileURLWithPath: fx.presentAttachmentPath)
        let original = try Data(contentsOf: storedPath)
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "test-reply",
                                        textSQL: "NULL", chatRowid: 3, parentGUID: "reply-root", parentPart: "2",
                                        attachmentRowid: 401, attachmentGUID: "test-file", filename: storedPath.path,
                                        totalBytesSQL: String(original.count))
        db = try makeDB(fx)
        let scan = try db.exactReplyRows(chatRowid: 3, afterHighwater: highwater)
        var checks = 0
        let proof = try db.exactReplyAttachmentCorrespondence(
            scan: scan, target: target, expectedAttachmentSHA256: sha256(original),
            expectedAttachmentSize: original.count
        ) {
            checks += 1
            // The prior chunk is now hashed and the original descriptor is still open.
            guard checks == 5, replacement != "unchanged" else { return }
            let directory = storedPath.deletingLastPathComponent()
            let moved = directory.deletingLastPathComponent().appendingPathComponent("original")
            try FileManager.default.moveItem(at: directory, to: moved)
            switch replacement {
            case "same-bytes", "different-bytes":
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                try (replacement == "same-bytes" ? original : Data(repeating: 0, count: original.count)).write(to: storedPath)
            case "symlink":
                try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: moved)
            default: break
            }
        }
        #expect(checks >= 5)
        if replacement == "unchanged" {
            #expect(proof.status == "verified")
            #expect(proof.attachment_sha256 == sha256(original))
        } else {
            #expect(proof.status == "uncertain")
            #expect(proof.attachment_sha256 == nil)
            #expect(proof.message_guid == nil)
        }
    }

    @Test(arguments: [WorkerProtocolError.cancelled, .deadlineExpired])
    func attachmentReplyProofStopsBetweenChunks(_ failure: WorkerProtocolError) throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        let path = URL(fileURLWithPath: fx.homePath).appendingPathComponent("Library/Messages/Attachments/zz/checkpoint.bin")
        let bytes = Data(repeating: 1, count: 2_097_152)
        try bytes.write(to: path)
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "attachment-reply", textSQL: "NULL", chatRowid: 3,
                                        parentGUID: "reply-root", parentPart: "2", attachmentRowid: 401, attachmentGUID: "attachment-guid",
                                        filename: path.path, totalBytesSQL: String(bytes.count))
        db = try makeDB(fx)
        var checkpoints = 0
        #expect(throws: failure) {
            _ = try db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater, target: target,
                                                          expectedAttachmentSHA256: sha256(bytes), expectedAttachmentSize: bytes.count,
                                                          checkpoint: {
                                                              checkpoints += 1
                                                              if checkpoints == 5 { throw failure }
                                                          })
        }
        #expect(checkpoints == 5)
    }

    @Test func boundedReplyReadRefusesAnOversizedStoredBody() throws {
        let fx = try replyFixture()
        let db = try makeDB(fx)
        let location = db.replyLocation
        var dependencies = MessagesCommandDependencies.live
        dependencies.replyDatabaseLocation = { _ in location }
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertReplyResult(fx, rowid: highwater + 1, guid: "oversized-reply", text: "reply", chatRowid: 3,
                              parentGUID: "reply-root", parentPart: "2", isFromMe: 1)
        try fx.exec("UPDATE message SET attributedBody=zeroblob(16777217) WHERE guid='oversized-reply'")
        #expect(throws: SQLiteReadTransaction.Failure.valueLimit) {
            try dependencies.withReplyDatabase(book: friendBook, deadline: .millisecondsFromNow(5_000)) { reader in
                try reader.exactReplyRows(chatRowid: 3, afterHighwater: highwater)
            }
        }
    }

    @Test(arguments: ["guid", "filename", "total_bytes"])
    func attachmentReplyRequiresStoredProofColumns(_ column: String) throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        let bytes = Data([42])
        try bytes.write(to: URL(fileURLWithPath: fx.homePath).appendingPathComponent("Library/Messages/Attachments/zz/a.bin"))
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "reply", textSQL: "NULL", chatRowid: 3,
                                        parentGUID: "reply-root", parentPart: "2", attachmentRowid: 401,
                                        attachmentGUID: "a401", filename: "~/Library/Messages/Attachments/zz/a.bin",
                                        totalBytesSQL: "1")
        try fx.exec("""
            ALTER TABLE attachment RENAME COLUMN \(column) TO stored_value;
            ALTER TABLE attachment ADD COLUMN \(column) GENERATED ALWAYS AS (stored_value) VIRTUAL;
            """)
        var updated = try makeDB(fx)
        #expect(throws: AppleError.self) {
            try updated.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater, target: target,
                                                          expectedAttachmentSHA256: sha256(bytes), expectedAttachmentSize: 1)
        }
    }

    @Test(arguments: ["error", "is_sent"])
    func attachmentReplyProofRefusesUnavailableSendColumns(column: String) throws {
        let fx = try replyFixture()
        var db = try makeDB(fx)
        let target = try db.exactReplyTarget(chat: .rowid(3), message: .rowid(60), partIndex: 2)
        let highwater = try db.exactReplyHighwater(chatRowid: 3)
        try insertAttachmentReplyResult(fx, rowid: highwater + 1, guid: "attachment-reply", textSQL: "NULL", chatRowid: 3,
                                        parentGUID: "reply-root", parentPart: "2", attachmentRowid: 401, attachmentGUID: "attachment-guid",
                                        filename: "~/Library/Messages/Attachments/zz/file.bin", totalBytesSQL: "1")
        try fx.exec("ALTER TABLE message DROP COLUMN \(column);")
        db = try makeDB(fx)
        let proof = try db.exactReplyAttachmentCorrespondence(chatRowid: 3, afterHighwater: highwater, target: target,
                                                             expectedAttachmentSHA256: sha256(Data([0])), expectedAttachmentSize: 1)
        #expect(proof.status == "uncertain")
        #expect(proof.reason == "matching-row-send-state-unavailable")
    }

}

private func replyFixture(encoding: ChatFixture.UTF16Encoding? = nil) throws -> ChatFixture {
    let fx = try ChatFixture(utf16Encoding: encoding)
    try fx.addThreadOriginatorColumns()
    try fx.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1;")
    let text = "Root text"
    let singlePart = nativeReplyArchive(text, [(replyNativePartKey, NSNumber(value: 2), NSRange(location: 0, length: text.utf16.count))])
    try fx.insertMessage(rowid: 60, guid: "reply-root", attributedBody: singlePart, chatRowid: 3, date: fx.base - 60)
    try fx.setThreadOriginator(rowid: 60, guidSQL: "NULL", partSQL: "NULL")

    try fx.insertMessage(rowid: 61, guid: "nested-root", attributedBody: singlePart, chatRowid: 3, date: fx.base - 61)
    try fx.setThreadOriginator(rowid: 61, guidSQL: "'ancestor'", partSQL: "'2'")

    let multi = "First Second"
    let multiPart = nativeReplyArchive(multi, [
        (replyNativePartKey, NSNumber(value: 4), nativeReplyRange(multi, "First")),
        (replyNativePartKey, NSNumber(value: 5), nativeReplyRange(multi, "Second")),
    ])
    try fx.insertMessage(rowid: 62, guid: "multi-root", attributedBody: multiPart, chatRowid: 3, date: fx.base - 62)
    try fx.setThreadOriginator(rowid: 62, guidSQL: "NULL", partSQL: "NULL")

    try fx.insertMessage(rowid: 70, guid: "group-root", attributedBody: singlePart, chatRowid: 1, date: fx.base - 70)
    try fx.setThreadOriginator(rowid: 70, guidSQL: "NULL", partSQL: "NULL")
    return fx
}

private let replyNativePartKey = NSAttributedString.Key("__kIMMessagePartAttributeName")

private func nativeReplyArchive(_ text: String, _ attributes: [(NSAttributedString.Key, Any, NSRange)]) -> Data {
    let value = NSMutableAttributedString(string: text)
    for (key, object, range) in attributes { value.addAttribute(key, value: object, range: range) }
    return NSArchiver.archivedData(withRootObject: value)
}

private func nativeReplyRange(_ text: String, _ needle: String) -> NSRange {
    let range = (text as NSString).range(of: needle)
    precondition(range.location != NSNotFound)
    return range
}

private func sqlString(_ value: String?) -> String {
    guard let value else { return "NULL" }
    return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
}

private func insertReplyResult(_ fx: ChatFixture, rowid: Int64, guid: String?, text: String, chatRowid: Int64,
                               parentGUID: String?, parentPart: String?, isFromMe: Int) throws {
    try insertReplyResult(fx, rowid: rowid, guid: guid, textSQL: sqlString(text), chatRowidSQL: String(chatRowid),
                          messageRowidSQL: String(rowid), parentGUID: parentGUID, parentPart: parentPart,
                          isFromMeSQL: String(isFromMe))
}

private func insertReplyResult(_ fx: ChatFixture, rowid: Int64, guid: String?, text: String, chatRowid: Int64,
                               parentGUID: String?, parentPart: String?, isFromMeSQL: String) throws {
    try insertReplyResult(fx, rowid: rowid, guid: guid, textSQL: sqlString(text), chatRowidSQL: String(chatRowid),
                          messageRowidSQL: String(rowid), parentGUID: parentGUID, parentPart: parentPart,
                          isFromMeSQL: isFromMeSQL)
}

private func insertReplyResult(_ fx: ChatFixture, rowid: Int64, guid: String?, textSQL: String, chatRowid: Int64,
                               parentGUID: String?, parentPart: String?, isFromMe: Int) throws {
    try insertReplyResult(fx, rowid: rowid, guid: guid, textSQL: textSQL, chatRowidSQL: String(chatRowid),
                          messageRowidSQL: String(rowid), parentGUID: parentGUID, parentPart: parentPart,
                          isFromMeSQL: String(isFromMe))
}

private func insertReplyResult(_ fx: ChatFixture, rowid: Int64, guid: String?, text: String, chatRowidSQL: String,
                               messageRowidSQL: String, parentGUID: String?, parentPart: String?, isFromMeSQL: String) throws {
    try insertReplyResult(fx, rowid: rowid, guid: guid, textSQL: sqlString(text), chatRowidSQL: chatRowidSQL,
                          messageRowidSQL: messageRowidSQL, parentGUID: parentGUID, parentPart: parentPart,
                          isFromMeSQL: isFromMeSQL)
}

private func insertReplyResult(_ fx: ChatFixture, rowid: Int64, guid: String?, textSQL: String, chatRowidSQL: String,
                               messageRowidSQL: String, parentGUID: String?, parentPart: String?, isFromMeSQL: String) throws {
    try fx.exec("""
        INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,thread_originator_guid,thread_originator_part)
        VALUES (\(rowid),\(sqlString(guid)),\(textSQL),\(isFromMeSQL),1,'iMessage',\(fx.base + rowid),0,\(sqlString(parentGUID)),\(sqlString(parentPart)));
        INSERT INTO chat_message_join VALUES (\(chatRowidSQL),\(messageRowidSQL));
        """)
}

private func insertUnknownBodyReplyResult(_ fx: ChatFixture, rowid: Int64, guid: String, chatRowid: Int64,
                                          parentGUID: String, parentPart: String) throws {
    try fx.exec("""
        INSERT INTO message (ROWID,guid,attributedBody,is_from_me,handle_id,service,date,error,thread_originator_guid,thread_originator_part)
        VALUES (\(rowid),\(sqlString(guid)),X'000102',1,1,'iMessage',\(fx.base + rowid),0,\(sqlString(parentGUID)),\(sqlString(parentPart)));
        INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
        """)
}

private func weakenChatMessageJoinAffinity(_ fx: ChatFixture) throws {
    try fx.exec("""
        ALTER TABLE chat_message_join RENAME TO chat_message_join_old;
        CREATE TABLE chat_message_join(chat_id, message_id);
        INSERT INTO chat_message_join SELECT chat_id, message_id FROM chat_message_join_old;
        DROP TABLE chat_message_join_old;
        """)
}

private func weakenChatHandleJoinAffinity(_ fx: ChatFixture) throws {
    try fx.exec("""
        ALTER TABLE chat_handle_join RENAME TO chat_handle_join_old;
        CREATE TABLE chat_handle_join(chat_id, handle_id);
        INSERT INTO chat_handle_join SELECT chat_id, handle_id FROM chat_handle_join_old;
        DROP TABLE chat_handle_join_old;
        """)
}

private func insertAttachmentReplyResult(_ fx: ChatFixture, rowid: Int64, guid: String, textSQL: String,
                                         chatRowid: Int64, parentGUID: String, parentPart: String,
                                         attachmentRowid: Int64, attachmentGUID: String,
                                         filename: String, totalBytesSQL: String) throws {
    try fx.exec("""
        INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,thread_originator_guid,thread_originator_part,cache_has_attachments)
        VALUES (\(rowid),\(sqlString(guid)),\(textSQL),1,1,'iMessage',\(fx.base + rowid),0,\(sqlString(parentGUID)),\(sqlString(parentPart)),1);
        INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
        INSERT INTO attachment (ROWID,guid,filename,mime_type,uti,transfer_name,total_bytes,is_sticker,hide_attachment)
        VALUES (\(attachmentRowid),\(sqlString(attachmentGUID)),\(sqlString(filename)),'application/octet-stream','public.data','reply.bin',\(totalBytesSQL),0,0);
        INSERT INTO message_attachment_join VALUES (\(rowid),\(attachmentRowid));
        """)
    let range = NSRange(location: 0, length: 1)
    let archive = nativeReplyArchive("\u{fffc}", [(replyNativePartKey, NSNumber(value: 0), range),
        (NSAttributedString.Key("__kIMFileTransferGUIDAttributeName"), attachmentGUID, range)])
    let hex = archive.map { String(format: "%02x", $0) }.joined()
    try fx.exec("UPDATE message SET attributedBody=X'\(hex)' WHERE ROWID=\(rowid)")
}

private func weakenMessageAttachmentJoinAffinity(_ fx: ChatFixture) throws {
    try fx.exec("""
        ALTER TABLE message_attachment_join RENAME TO message_attachment_join_old;
        CREATE TABLE message_attachment_join(message_id, attachment_id);
        INSERT INTO message_attachment_join SELECT message_id, attachment_id FROM message_attachment_join_old;
        DROP TABLE message_attachment_join_old;
        """)
}

private func sha256(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
