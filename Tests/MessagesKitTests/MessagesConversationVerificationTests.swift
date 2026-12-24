import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite("Conversation creation persisted verification")
struct MessagesConversationVerificationTests {
    private let text = "apple-cli-test creation"

    private func fixture() throws -> ChatFixture {
        let fx = try ChatFixture()
        try fx.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER;")
        return fx
    }

    @Test(arguments: [MessagesConversationStore.WatermarkTable.chat, .message])
    func exactOwnerUsesNativeGUIDIndex(table: MessagesConversationStore.WatermarkTable) throws {
        let fx = try fixture()
        let name = table.rawValue
        try fx.exec("""
            CREATE INDEX receipt_guid ON \(name)(guid);
            WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<8192)
                INSERT INTO \(name)(guid) SELECT printf('fixture-%05d',i) FROM ids;
            INSERT INTO \(name)(_rowid_,guid) VALUES(90000,'7F51766E-EFBB-4CC3-AD13-C4878EC59BD2');
            """)
        let guid = "7F51766E-EFBB-4CC3-AD13-C4878EC59BD2"
        func ownsRow() throws -> Bool {
            var limits = SQLiteReadTransaction.Limits(timeout: 5, rows: 4096, bytes: 2_000_000, valueBytes: 1_048_576)
            limits.fullScanSteps = 256
            return try SQLiteReader.withBoundedReadTransaction(path: fx.path, limits: limits) { scope in
                let schema = try MessagesConversationStore.validateSchema(in: scope)
                return try MessagesConversationStore.hasUniqueOwner(guid, in: table, rowid: 90000, schema: schema, scope: scope)
            }
        }
        #expect(try ownsRow())
        try fx.exec("INSERT INTO \(name)(guid) VALUES(CAST('\(guid)' AS BLOB))")
        #expect(try !ownsRow())
    }

    private func baseline(_ fx: ChatFixture, _ recipients: [String] = ["+12125550100"]) throws -> MessagesConversationBaseline.Snapshot {
        try MessagesConversationBaseline.read(databasePath: fx.path,
            recipients: recipients.map(MessagesConversationAddress.parse), deadline: .millisecondsFromNow(5000))
    }

    @Test func pendingWorkerReadCannotAcknowledgeBeforeSent() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        func poll() throws -> MessagesConversationVerification.Evidence? {
            try MessagesConversationVerification.read(databasePath: fx.path, baseline: before,
                initialText: text, deadline: .millisecondsFromNow(5000), requireUniqueConversation: true, waitForSent: true)
        }
        try fx.exec("UPDATE message SET is_sent=0 WHERE ROWID=60")
        #expect(try poll() == nil)
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
        try fx.exec("UPDATE message SET error=1 WHERE ROWID=60")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try poll() }
        try fx.exec("UPDATE message SET is_sent=1,error=0 WHERE ROWID=60")
        #expect(try poll()?.messageRowid == 60)
    }

    private func send(_ fx: ChatFixture, id: Int = 60, chat: Int = 3) throws {
        try fx.exec("""
            INSERT INTO message(ROWID,guid,text,is_from_me,is_sent,error,service)
            VALUES(\(id),'synthetic-create-\(id)','apple-cli-test creation',1,1,0,'iMessage');
            INSERT INTO chat_message_join VALUES(\(chat),\(id));
            """)
    }

    private func read(_ fx: ChatFixture, _ before: MessagesConversationBaseline.Snapshot,
                      text: String? = nil) throws -> MessagesConversationVerification.Evidence? {
        try MessagesConversationVerification.read(databasePath: fx.path, baseline: before,
            initialText: text ?? self.text, deadline: .millisecondsFromNow(5000))
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func creationEnforcesGUIDLimitAndOwnershipInUTF16(_ encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER")
        let before = try baseline(fx)
        try send(fx)
        let maximum = String(repeating: "g", count: 512)
        try fx.exec("UPDATE message SET guid='\(maximum)' WHERE ROWID=60")
        #expect(try read(fx, before)?.messageGUID == maximum)
        try fx.exec("UPDATE message SET guid='\(maximum)x' WHERE ROWID=60")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
        try fx.exec("UPDATE message SET guid='abc' WHERE ROWID=60")
        for alias in ["CAST('abc' AS BLOB)", "X'616263'"] {
            try fx.exec("UPDATE message SET guid=\(alias) WHERE ROWID=2")
            #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
        }
        try fx.exec("UPDATE message SET guid='unrelated' WHERE ROWID=2")
        #expect(try read(fx, before)?.messageGUID == "abc")
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func creationReadsNativeTextFromEachUTF16Store(_ encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER;
            ALTER TABLE handle ADD COLUMN country TEXT;
            UPDATE chat SET guid='会話🦋' WHERE ROWID=3;
            INSERT INTO handle(ROWID,id,country) VALUES(99,'5550199','us');
            INSERT INTO chat(ROWID,guid,style,service_name) VALUES(99,'unrelated',45,'iMessage');
            INSERT INTO chat_handle_join VALUES(99,99);
            """)
        let before = try baseline(fx)
        #expect(before.matchingConversations.map(\.guid) == ["会話🦋"])
        let group = try baseline(fx, ["+12125550101", "+12125550102"])
        try send(fx)
        try fx.exec("UPDATE message SET guid='送信🦋',text='apple-cli-test 初回🦋' WHERE ROWID=60")
        let seen = try #require(try read(fx, before, text: "apple-cli-test 初回🦋"))
        #expect(seen.messageGUID == "送信🦋")
        #expect(seen.conversation.rowid == 3)
        #expect(seen.observation == .presentAtBaseline)
        #expect(try read(fx, group, text: "apple-cli-test 初回🦋") == nil)
        try send(fx, id: 61, chat: 1)
        #expect(try read(fx, group)?.conversation.rowid == 1)
    }

    @Test(arguments: [
        "associated_message_type=2001, associated_message_guid='p:0/fixture'",
        "associated_message_type=3001, associated_message_guid='p:0/fixture'",
        "associated_message_type=2001", "associated_message_guid='p:0/fixture'",
        "associated_message_emoji='🐈'", "associated_message_type=x'30'",
        "associated_message_type=0.0", "associated_message_guid=char(0)",
    ])
    func creationWithholdsReceiptForAssociatedMessages(_ assignment: String) throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE message ADD COLUMN associated_message_type;
            ALTER TABLE message ADD COLUMN associated_message_guid TEXT;
            ALTER TABLE message ADD COLUMN associated_message_emoji TEXT;
            """)
        let before = try baseline(fx)
        try send(fx)
        try fx.exec("UPDATE message SET associated_message_type=0 WHERE rowid=60")
        #expect(try read(fx, before)?.messageRowid == 60)
        try fx.exec("UPDATE message SET \(assignment) WHERE rowid=60")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
    }

    @Test(arguments: ["subject='extra'", "subject=char(0)", "subject=zeroblob(0)",
                      "thread_originator_guid='parent',thread_originator_part='2:0'",
                      "thread_originator_guid='parent'", "thread_originator_part='0'",
                      "thread_originator_guid=x'00'", "thread_originator_part=0"])
    func creationWithholdsReceiptForExtraContentOrReplyContext(_ assignment: String) throws {
        let fx = try fixture()
        try fx.addThreadOriginatorColumns()
        let columns = try SQLiteReader(path: fx.path).query("SELECT name FROM pragma_table_info('message') WHERE name='subject'")
        if columns.isEmpty { try fx.exec("ALTER TABLE message ADD subject TEXT") }
        let before = try baseline(fx)
        try send(fx)
        #expect(try read(fx, before)?.messageRowid == 60)
        try fx.exec("UPDATE message SET subject='',thread_originator_guid='',thread_originator_part='' WHERE rowid=60")
        #expect(try read(fx, before)?.messageRowid == 60)
        try fx.exec("UPDATE message SET \(assignment) WHERE rowid=60")
        if assignment == "thread_originator_part=0" {
            let types = try SQLiteReader(path: fx.path).query("SELECT typeof(thread_originator_part) AS kind FROM message WHERE rowid=60")
            #expect(types.first?["kind"] == "integer")
        }
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
    }

    @Test(arguments: [60, 61])
    func sameTextReplyPreventsReceiptInEitherRowOrder(_ contextualID: Int) throws {
        let fx = try fixture()
        try fx.addThreadOriginatorColumns(guid: true, part: false)
        let before = try baseline(fx)
        try send(fx)
        try send(fx, id: 61)
        try fx.exec("UPDATE message SET thread_originator_guid='root' WHERE rowid=\(contextualID)")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
        try fx.exec("UPDATE message SET text='different',thread_originator_guid=CAST(zeroblob(2100000) AS TEXT) WHERE rowid=\(contextualID)")
        #expect(try read(fx, before)?.messageRowid == (contextualID == 60 ? 61 : 60))
    }

    @Test(arguments: [60, 61])
    func sameTextReactionPreventsCreationReceiptInEitherRowOrder(_ reactionID: Int) throws {
        let fx = try fixture()
        try fx.exec("ALTER TABLE message ADD COLUMN associated_message_type INTEGER")
        let before = try baseline(fx)
        try send(fx)
        try send(fx, id: 61)
        try fx.exec("UPDATE message SET associated_message_type=2001 WHERE ROWID=\(reactionID)")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
        try fx.exec("UPDATE message SET text='different' WHERE ROWID=\(reactionID)")
        #expect(try read(fx, before)?.messageRowid == (reactionID == 60 ? 61 : 60))
    }

    @Test(arguments: ["SuBJeCt", "ThReAd_OrIgInAtOr_GuId", "ThReAd_OrIgInAtOr_PaRt"])
    func matchingRowChecksMixedCaseContextWithinValueLimit(_ column: String) throws {
        let fx = try fixture()
        let existing = try SQLiteReader(path: fx.path).query(
            "SELECT name FROM pragma_table_info('message') WHERE name = ?1 COLLATE NOCASE", [column])
        if existing.isEmpty {
            try fx.exec("ALTER TABLE message ADD COLUMN \(column) TEXT")
        } else {
            try fx.exec("ALTER TABLE message RENAME COLUMN \(column.lowercased()) TO \(column)")
        }
        let before = try baseline(fx)
        try send(fx)
        #expect(try read(fx, before)?.messageRowid == 60)
        try fx.exec("UPDATE message SET \(column)=char(0) WHERE rowid=60")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
        try fx.exec("UPDATE message SET \(column)=CAST(zeroblob(2100000) AS TEXT) WHERE rowid=60")
        #expect(throws: SQLiteReadTransaction.Failure.valueLimit) { try read(fx, before) }
    }

    @Test func generatedThreadEvidenceFailsBeforeHandoff() throws {
        let fx = try fixture()
        try fx.exec("ALTER TABLE message ADD thread_originator_guid TEXT GENERATED ALWAYS AS (NULL) VIRTUAL")
        #expect(throws: MessagesConversationStore.Failure.unsupportedSchema) { try baseline(fx) }
    }

    @Test func firstMessageMatchesItsCompleteUTF8Text() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        try fx.exec("UPDATE message SET text=CAST(x'EFBBBF'||CAST(text AS BLOB) AS TEXT) WHERE rowid=60")
        #expect(try read(fx, before) == nil)
        #expect(try read(fx, before, text: "\u{FEFF}" + text)?.messageRowid == 60)
        try fx.exec("UPDATE message SET text=CAST(x'FF'||CAST(text AS BLOB) AS TEXT) WHERE rowid=60")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
    }

    @Test func messageServiceMustMatchStoredBytes() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        try fx.exec("UPDATE message SET service=CAST(x'EFBBBF694D657373616765' AS TEXT) WHERE rowid=60")
        #expect(try read(fx, before) == nil)
    }

    @Test func chatServiceMustStillMatchStoredBytesAfterBaseline() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        try fx.exec("UPDATE chat SET service_name=CAST(x'EFBBBF694D657373616765' AS TEXT) WHERE rowid=3")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
    }

    @Test func plainAndAttributedBodiesMustAgreeOnTheirFirstBytes() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        let body = NSMutableAttributedString(string: text)
        body.addAttribute(NSAttributedString.Key("__kIMMessagePartAttributeName"), value: NSNumber(value: 0),
                          range: NSRange(location: 0, length: body.length))
        let hex = NSArchiver.archivedData(withRootObject: body).map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET text=CAST(x'EFBBBF'||CAST(text AS BLOB) AS TEXT),attributedBody=x'\(hex)' WHERE rowid=60")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }
    }

    @Test(arguments: ["chat", "message"])
    func creationPreservesLeadingGUIDBytes(_ table: String) throws {
        let fx = try fixture()
        if table == "chat" {
            try fx.exec("UPDATE chat SET guid=CAST(X'EFBBBF6964' AS TEXT) WHERE rowid=3")
        }
        let before = try baseline(fx)
        try send(fx)
        if table == "message" {
            try fx.exec("UPDATE message SET guid=CAST(X'EFBBBF6964' AS TEXT) WHERE rowid=60")
        }
        let result = try #require(try read(fx, before))
        let observed = table == "chat" ? result.conversation.guid : result.messageGUID
        #expect(observed.utf8.elementsEqual("\u{FEFF}id".utf8))
        #expect(result.observation == .presentAtBaseline)
    }

    @Test func exactExistingDMReturnsObservedIdentity() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        let result = try #require(try read(fx, before))
        #expect(result.messageRowid == 60)
        #expect(result.messageGUID == "synthetic-create-60")
        #expect(result.conversation.rowid == 3)
        #expect(result.observation == .presentAtBaseline)
        #expect(result.creationAttribution == "unproven")
    }

    @Test func newConversationIsObservedWithoutCausalAttribution() throws {
        let fx = try fixture(), before = try baseline(fx, ["+12125550101"])
        try fx.exec("""
            INSERT INTO chat(ROWID,guid,style,service_name) VALUES(70,'synthetic-new-dm',45,'iMessage');
            INSERT INTO chat_handle_join VALUES(70,2);
            """)
        try send(fx, chat: 70)
        let result = try #require(try read(fx, before))
        #expect(result.conversation.rowid == 70)
        #expect(result.observation == .firstObservedAfterBaseline)
        #expect(result.creationAttribution == "unproven")
    }

    @Test func completeIdentityWithUnknownProvenanceRemainsExplicit() throws {
        let fx = try fixture(), before = try baseline(fx, ["+12125550101", "+12125550100"])
        try fx.exec("INSERT INTO chat_handle_join VALUES(2,1),(2,2);")
        try send(fx, chat: 2)
        let result = try #require(try read(fx, before))
        #expect(result.observation == .unestablished)
        #expect(result.creationAttribution == "unproven")
    }

    @Test func existingGroupReportsActualIdentityWithoutForcingReuse() throws {
        let fx = try fixture(), before = try baseline(fx, ["+12125550101", "+12125550102"])
        try send(fx, chat: 1)
        #expect(try read(fx, before)?.observation == .presentAtBaseline)
    }

    @Test func identicalConcurrentSendsNeverPickNewest() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx); try send(fx, id: 61)
        #expect(throws: MessagesConversationVerification.Failure.ambiguous) { try read(fx, before) }
    }

    @Test(arguments: [true, false], ["iMessage", "SMS", "RCS"])
    func concurrentSameTextOnAnotherRouteCannotSupplyAReceipt(intendedFirst: Bool, service: String) throws {
        let fx = try fixture(), before = try baseline(fx)
        let other = intendedFirst ? 61 : 60
        try send(fx, id: intendedFirst ? 60 : 61)
        try send(fx, id: other, chat: 1)
        try fx.exec("UPDATE message SET service='\(service)' WHERE ROWID=\(other)")
        #expect(throws: MessagesConversationVerification.Failure.ambiguous) { try read(fx, before) }

        try fx.exec("UPDATE message SET text='different synthetic message' WHERE ROWID=\(other)")
        #expect(try read(fx, before)?.messageRowid == (intendedFirst ? 60 : 61))
        try fx.exec("UPDATE message SET text='apple-cli-test creation', is_from_me=0 WHERE ROWID=\(other)")
        #expect(try read(fx, before)?.messageRowid == (intendedFirst ? 60 : 61))
    }

    @Test(arguments: ["SMS", "RCS"])
    func competingOutgoingAttemptCanRemainUnsent(service: String) throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        try send(fx, id: 61, chat: 1)
        try fx.exec("UPDATE message SET service='\(service)' WHERE ROWID=61")
        for state in ["is_sent=0,error=0", "is_sent=0,error=1", "is_sent=NULL,error=0", "is_sent=1,error=NULL"] {
            try fx.exec("UPDATE message SET \(state), text='apple-cli-test creation' WHERE ROWID=61")
            #expect(throws: MessagesConversationVerification.Failure.ambiguous) { try read(fx, before) }
            try fx.exec("UPDATE message SET text='different synthetic message' WHERE ROWID=61")
            #expect(try read(fx, before)?.messageRowid == 60)
        }
    }

    @Test(arguments: ["iMessage", "SMS"])
    func concurrentFileOnlyMessageRequiresAnExactTextComparison(service: String) throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        try send(fx, id: 61, chat: 1)
        let placeholder = "\u{fffc}"
        try fx.exec("UPDATE message SET service='\(service)' WHERE ROWID=61")
        try fx.exec("UPDATE message SET text='\(placeholder)' WHERE ROWID=60")
        #expect(try read(fx, before, text: placeholder)?.messageRowid == 60)
        try fx.exec("UPDATE message SET text='\(text)' WHERE ROWID=60")

        let file = NSMutableAttributedString(string: placeholder)
        let range = NSRange(location: 0, length: file.length)
        file.addAttribute(NSAttributedString.Key("__kIMMessagePartAttributeName"), value: NSNumber(value: 0), range: range)
        file.addAttribute(NSAttributedString.Key("__kIMFileTransferGUIDAttributeName"), value: "a10", range: range)
        let archive = NSArchiver.archivedData(withRootObject: file).map { String(format: "%02x", $0) }.joined()
        try fx.exec("""
            UPDATE message SET service='\(service)', text=NULL, attributedBody=X'\(archive)' WHERE ROWID=61;
            INSERT INTO message_attachment_join VALUES (61,10);
            """)
        #expect(try read(fx, before)?.messageRowid == 60)

        // A separate outgoing row with contradictory text cannot be excluded.
        try fx.exec("UPDATE message SET text='another text' WHERE ROWID=61")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) { try read(fx, before) }

        // A literal placeholder in the request must not match a file part.
        try fx.exec("UPDATE message SET text='\(placeholder)' WHERE ROWID IN (60,61)")
        #expect(throws: MessagesConversationVerification.Failure.invalidObservation) {
            try read(fx, before, text: placeholder)
        }
    }


    @Test func noNewMessageAndReusedRowidCannotMatchOldText() throws {
        let fx = try fixture()
        try send(fx)
        let before = try baseline(fx)
        #expect(try read(fx, before) == nil)
        try fx.exec("DELETE FROM message WHERE ROWID=60; DELETE FROM chat_message_join WHERE message_id=60;")
        try send(fx)
        #expect(try read(fx, before) == nil)
    }

    @Test func uniqueBaselineDMCannotSilentlySwitchConversation() throws {
        let fx = try fixture(), before = try baseline(fx)
        try fx.exec("""
            INSERT INTO chat(ROWID,guid,style,service_name) VALUES(70,'synthetic-other-dm',45,'iMessage');
            INSERT INTO chat_handle_join VALUES(70,1);
            """)
        try send(fx, chat: 70)
        #expect(throws: (any Error).self) { try read(fx, before) }
    }

    @Test(arguments: [
        "INSERT INTO chat_message_join VALUES(3,60);",
        "INSERT INTO chat_message_join VALUES(1,60);",
        "DELETE FROM chat_message_join WHERE message_id=60;",
        "UPDATE chat_message_join SET chat_id='3bad' WHERE message_id=60;",
        "UPDATE chat_message_join SET message_id='60bad' WHERE message_id=60;",
        "INSERT INTO chat_handle_join VALUES(3,1);",
        "UPDATE chat_handle_join SET handle_id=999 WHERE chat_id=3;",
        "UPDATE message SET is_sent=NULL WHERE ROWID=60;",
        "UPDATE message SET is_sent=0 WHERE ROWID=60;",
        "UPDATE message SET error=1 WHERE ROWID=60;",
        "UPDATE message SET text=X'616263' WHERE ROWID=60;",
        "UPDATE message SET text=CAST(X'ff' AS TEXT) WHERE ROWID=60;",
        "UPDATE message SET attributedBody=X'0000' WHERE ROWID=60;",
        "UPDATE message SET guid=X'616263' WHERE ROWID=60;",
        "UPDATE message SET guid='' WHERE ROWID=60;",
        "UPDATE message SET guid='g1' WHERE ROWID=60;",
        "UPDATE chat SET guid='synthetic-replaced' WHERE ROWID=3;",
        "INSERT INTO message_attachment_join VALUES(60,10);",
    ])
    func incompleteOrConflictingEvidenceCannotSucceed(_ sql: String) throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx); try fx.exec(sql)
        #expect(throws: (any Error).self) { try read(fx, before) }
    }

    @Test(arguments: [
        "UPDATE message SET is_from_me=0 WHERE ROWID=60;",
        "UPDATE message SET service='SMS' WHERE ROWID=60;",
        "UPDATE message SET text='different text' WHERE ROWID=60;",
        "UPDATE chat_message_join SET chat_id=1 WHERE message_id=60;",
    ])
    func knownNonmatchesDoNotBecomeSuccess(_ sql: String) throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx); try fx.exec(sql)
        #expect(try read(fx, before) == nil)
    }

    @Test func strictAttributedBodySuppliesMissingText() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        let body = NSMutableAttributedString(string: text)
        body.addAttribute(NSAttributedString.Key("__kIMMessagePartAttributeName"), value: NSNumber(value: 0),
            range: NSRange(location: 0, length: body.length))
        let hex = NSArchiver.archivedData(withRootObject: body).map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET text=NULL,attributedBody=X'\(hex)' WHERE ROWID=60;")
        #expect(try read(fx, before)?.messageRowid == 60)
        try fx.exec("UPDATE message SET text='conflicting' WHERE ROWID=60;")
        #expect(throws: (any Error).self) { try read(fx, before) }
    }

    @Test func textComparisonUsesBytesNotUnicodeCanonicalEquality() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        try fx.exec("UPDATE message SET text=CAST(X'65cc81' AS TEXT) WHERE ROWID=60;")
        #expect(try read(fx, before, text: "é") == nil)
    }

    @Test func exhaustedCandidateBudgetNeverMeansUnique() throws {
        let fx = try fixture(), before = try baseline(fx)
        try send(fx)
        try fx.exec("""
            WITH RECURSIVE n(x) AS (VALUES(100) UNION ALL SELECT x+1 FROM n WHERE x<611)
            INSERT INTO message(ROWID,guid,text,is_from_me,is_sent,error,service)
            SELECT x,'synthetic-unrelated-'||x,'different',0,1,0,'iMessage' FROM n;
            """)
        #expect(throws: (any Error).self) { try read(fx, before) }
    }

    @Test func cancellationAndDeadlinePrecedeRead() throws {
        let fx = try fixture(), before = try baseline(fx)
        #expect(throws: WorkerProtocolError.cancelled) {
            try MessagesConversationVerification.read(databasePath: "/synthetic-missing", baseline: before,
                initialText: text, deadline: .millisecondsFromNow(5000), isCancelled: { true })
        }
        #expect(throws: WorkerProtocolError.deadlineExpired) {
            try MessagesConversationVerification.read(databasePath: "/synthetic-missing", baseline: before,
                initialText: text, deadline: .millisecondsFromNow(0))
        }
    }

    @Test func attachmentSchemaIsRequiredBeforeHandoff() throws {
        let fx = try fixture()
        try fx.exec("DROP TABLE message_attachment_join;")
        #expect(throws: (any Error).self) { try baseline(fx) }
    }
}
