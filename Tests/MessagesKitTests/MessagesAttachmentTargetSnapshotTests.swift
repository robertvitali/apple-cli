import AppleKit
import Foundation
import SQLite3
import Testing
@testable import MessagesKit

@Suite struct MessagesAttachmentTargetSnapshotTests {
    private func read(_ fx: ChatFixture, chat: Int64 = 3, guid: String = "g6") throws -> [MessagesAttachmentSnapshot.Item] {
        try SQLiteReader.withBoundedReadTransaction(path: fx.path,
            limits: .init(timeout: 5, rows: 2048, bytes: 16 * 1024 * 1024, valueBytes: 65536), isCancelled: { false }) {
            try MessagesAttachmentTargetSnapshot.read(in: $0, chatRowid: chat,
                chatGUID: "iMessage;-;+12125550100", messageRowid: 6, messageGUID: guid)
        }
    }

    @Test func exactMembershipAndDrift() throws {
        let fx = try ChatFixture()
        #expect(try read(fx).map(\.identity.rowid).sorted() == [10, 11])
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx, chat: 1) }
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx, guid: "different") }
        try fx.exec("UPDATE message SET guid='changed' WHERE ROWID=6")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    @Test func blobMessageOwnerCannotHideBehindTextGUIDIndex() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            CREATE INDEX attachment_test_message_guid ON message(guid);
            INSERT INTO message (ROWID, guid) VALUES (100, CAST('g6' AS BLOB));
            """)
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    @Test(arguments: ["guid", "CAST(guid AS BLOB)"])
    func rowIDCannotBypassChatGUIDOwnership(storedGUID: String) throws {
        let fx = try ChatFixture()
        try fx.exec("""
            CREATE INDEX attachment_test_chat_guid ON chat(guid);
            INSERT INTO chat (ROWID, guid) VALUES (100, CAST('unrelated' AS BLOB));
            """)
        #expect(try read(fx).count == 2)
        try fx.exec("""
            INSERT INTO chat (ROWID, guid)
            SELECT 101, \(storedGUID) FROM chat WHERE ROWID=3;
            """)
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func utf16ReturnsExactAttachmentBytesAndRejectsCompetingUTF8Owner(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        let name = "résumé-📎.txt"
        try fx.exec("UPDATE attachment SET guid='資料📎', filename='\(name)' WHERE ROWID=10")
        let items = try read(fx)
        let attachment = try #require(items.first { $0.identity.rowid == 10 })
        #expect(attachment.identity.guid.elementsEqual("資料📎".utf8))
        #expect(attachment.filename?.utf8.elementsEqual(name.utf8) == true)
        try fx.exec("INSERT INTO message (ROWID, guid) VALUES (100, X'6736')")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func utf16AttachmentLimitsCountDecodedUTF8Bytes(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        for boundary in [String(repeating: "a", count: 4096), String(repeating: "界", count: 1364) + "📎"] {
            try #require(boundary.utf8.count == 4096)
            try fx.exec("UPDATE attachment SET guid='\(boundary)', filename='\(boundary)' WHERE ROWID=10")
            let atLimit = try #require(try read(fx).first { $0.identity.rowid == 10 })
            #expect(atLimit.filename == boundary)
            #expect(atLimit.identity.guid.elementsEqual(boundary.utf8))
            try fx.exec("UPDATE attachment SET filename=filename || 'x' WHERE ROWID=10")
            let oversizedName = try #require(try read(fx).first { $0.identity.rowid == 10 })
            #expect(oversizedName.filename == nil)
            try fx.exec("UPDATE attachment SET guid=guid || 'x' WHERE ROWID=10")
            #expect(throws: MessagesAttachmentSnapshot.Failure.incompleteIdentity) { try read(fx) }
        }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func undoSendRetainsItsStoredFilenameLimit(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        func undoName() throws -> String? {
            try SQLiteReader.withBoundedReadTransaction(path: fx.path,
                limits: .init(timeout: 5, rows: 2048, bytes: 1_048_576, valueBytes: 65536), isCancelled: { false }) {
                try MessagesAttachmentSnapshot.read(in: $0, messageRowid: 6, forUndoSend: true)
                    .first { $0.identity.rowid == 10 }?.filename
            }
        }
        let name = String(repeating: "界", count: 2048)
        try fx.exec("UPDATE attachment SET filename='\(name)' WHERE ROWID=10")
        #expect(try undoName() == name)
        #expect(try read(fx).first { $0.identity.rowid == 10 }?.filename == nil)
        try fx.exec("UPDATE attachment SET filename=filename || 'x' WHERE ROWID=10")
        #expect(try undoName() == nil)
    }

    @Test func indexedNumericOwnerCannotHideUnderTextAffinity() throws {
        let fx = try ChatFixture()
        // Only the disposable fixture changes schema. Simulate a legacy numeric
        // value remaining on disk after the GUID column acquired TEXT affinity.
        try fx.exec("""
            ALTER TABLE message RENAME TO original_message;
            CREATE TABLE message(guid BLOB);
            INSERT INTO message(ROWID, guid) VALUES (6,'42'), (80,42);
            """)
        try changeDeclaration(fx, from: "message(guid BLOB)", to: "message(guid TEXT)")
        try fx.exec("CREATE INDEX test_message_guid ON message(guid)")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx, guid: "42") }
        try fx.exec("UPDATE message SET guid='other' WHERE ROWID=80")
        #expect(try read(fx, guid: "42").count == 2)
    }

    @Test func legacyTextOwnerInNumericIndex() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            ALTER TABLE message RENAME TO original_message;
            CREATE TABLE message(guid BLOB);
            INSERT INTO message(ROWID, guid) VALUES (6,'42');
            """)
        try changeDeclaration(fx, from: "message(guid BLOB)", to: "message(guid REAL)")
        try fx.exec("CREATE INDEX test_message_guid ON message(guid)")
        #expect(try read(fx, guid: "42").count == 2)
        try fx.exec("INSERT INTO message(ROWID,guid) VALUES(80,X'3432')")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx, guid: "42") }
    }

    @Test func legacyIntegerJoinInTextIndex() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            ALTER TABLE chat_message_join RENAME TO original_join;
            CREATE TABLE chat_message_join(chat_id, message_id BLOB);
            INSERT INTO chat_message_join VALUES (3,6);
            """)
        try changeDeclaration(fx, from: "chat_message_join(chat_id, message_id BLOB)",
                              to: "chat_message_join(chat_id, message_id TEXT)")
        try fx.exec("CREATE INDEX test_join_key ON chat_message_join(message_id)")
        #expect(try read(fx).count == 2)
        try fx.exec("INSERT INTO chat_message_join VALUES(7,X'36')")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    // Rewrite only an equal-length declaration in the closed synthetic fixture.
    // A normal INSERT would convert the legacy value to the new column type.
    private func changeDeclaration(_ fx: ChatFixture, from: String, to: String) throws {
        let url = URL(fileURLWithPath: fx.path)
        var db = try Data(contentsOf: url)
        let before = Data("CREATE TABLE \(from)".utf8)
        let after = Data("CREATE TABLE \(to)".utf8)
        try #require(before.count == after.count)
        let range = try #require(db.range(of: before))
        try #require(db.range(of: before, options: .backwards) == range)
        db.replaceSubrange(range, with: after)
        try db.write(to: url, options: .atomic)
    }

    @Test func duplicateJoinIsNotHidden() throws {
        let fx = try ChatFixture()
        try fx.exec("INSERT INTO chat_message_join VALUES(3,6)")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    @Test(arguments: [("8.5", "6.5"), ("'8x'", "'6x'"), ("X'3878'", "X'3678'"), ("X'386531'", "X'3630652d31'")])
    func malformedMessageKeyCannotHideMembership(unrelated: String, alias: String) throws {
        let fx = try ChatFixture()
        try fx.exec("""
            ALTER TABLE chat_message_join RENAME TO original_chat_message_join;
            CREATE TABLE chat_message_join(chat_id, message_id);
            CREATE INDEX test_message_key ON chat_message_join(message_id);
            INSERT INTO chat_message_join VALUES(3,6), (1,\(unrelated));
            """)
        #expect(try read(fx).map(\.identity.rowid).sorted() == [10, 11])
        try fx.exec("UPDATE chat_message_join SET message_id = \(alias) WHERE chat_id = 1")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    @Test func indexedOwnerAndMembershipQueriesAvoidLinearWork() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            WITH RECURSIVE ids(i) AS (VALUES(100) UNION ALL SELECT i+1 FROM ids WHERE i<8291)
            INSERT INTO message(ROWID, guid) SELECT i, 'fixture-' || i FROM ids;
            INSERT INTO chat_message_join SELECT 1, ROWID FROM message WHERE ROWID >= 100;
            INSERT INTO chat(ROWID, guid) SELECT ROWID, guid FROM message WHERE ROWID >= 100;
            CREATE INDEX test_chat_guid ON chat(guid);
            CREATE INDEX test_message_guid ON message(guid);
            CREATE INDEX test_message_key ON chat_message_join(message_id);
            """)
        var connection: OpaquePointer?
        let opened = sqlite3_open_v2(fx.path, &connection, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(connection) }
        try #require(opened == SQLITE_OK)
        let predicate = MessagesNativeTargetLookup.undoSendMembership(column: "message_id", id: 6)
        let queries = [
            (MessagesNativeTargetLookup.guidOwnerQuery(for: "iMessage;-;+12125550100", in: .chat, physicalRowID: true, includeNumericPrefix: true), "iMessage;-;+12125550100"),
            (MessagesNativeTargetLookup.guidOwnerQuery(for: "g6", in: .message, physicalRowID: true, includeNumericPrefix: true), "g6"),
            ("SELECT chat_id, message_id FROM chat_message_join WHERE \(predicate) LIMIT 2", "6")
        ]
        for (sql, value) in queries {
            var statement: OpaquePointer?
            let prepared = sqlite3_prepare_v2(connection, sql, -1, &statement, nil)
            defer { sqlite3_finalize(statement) }
            try #require(prepared == SQLITE_OK)
            let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            try #require(sqlite3_bind_text(statement, 1, value, -1, copy) == SQLITE_OK)
            if sqlite3_bind_parameter_count(statement) == 2 {
                let bytes = Array(value.utf8)
                let bound = bytes.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), copy) }
                try #require(bound == SQLITE_OK)
            }
            try #require(sqlite3_step(statement) == SQLITE_ROW)
            try #require(sqlite3_step(statement) == SQLITE_DONE)
            #expect(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_FULLSCAN_STEP, 0) == 0)
            #expect(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0) < 1000)
        }
    }

    @Test func malformedJoinStorageIsRejected() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            ALTER TABLE chat_message_join RENAME TO original_chat_message_join;
            CREATE TABLE chat_message_join(chat_id, message_id);
            INSERT INTO chat_message_join VALUES(3.0,6);
            """)
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.targetDrift) { try read(fx) }
    }

    @Test func shadowRowidAndInvalidTargetAreRejected() throws {
        let fx = try ChatFixture()
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.invalidTarget) { try read(fx, chat: 0) }
        try fx.exec("ALTER TABLE message ADD COLUMN _rowid_ INTEGER")
        #expect(throws: MessagesAttachmentTargetSnapshot.Failure.unsupportedSchema) { try read(fx) }
    }
}
