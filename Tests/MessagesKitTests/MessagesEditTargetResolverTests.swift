import ArgumentParser
import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite struct MessagesEditTargetResolverTests {
    private func fixture(encoding: ChatFixture.UTF16Encoding? = nil,
                         original: String = "apple-cli-test original") throws -> ChatFixture {
        let fx = try ChatFixture(utf16Encoding: encoding)
        let body = NSMutableAttributedString(string: original)
        body.addAttribute(NSAttributedString.Key("__kIMMessagePartAttributeName"), value: NSNumber(value: 0),
                          range: NSRange(location: 0, length: body.length))
        try fx.insertMessage(rowid: 60, guid: "synthetic-edit", attributedBody: NSArchiver.archivedData(withRootObject: body), chatRowid: 3, date: fx.base)
        let summary = try PropertyListSerialization.data(fromPropertyList: [String: String](), format: .binary, options: 0)
        let hex = summary.map { String(format: "%02x", $0) }.joined()
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER;
            ALTER TABLE message ADD COLUMN date_edited INTEGER;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET is_from_me=1,is_sent=1,date_edited=0,date_retracted=0,message_summary_info=X'\(hex)' WHERE ROWID=60;
            """)
        return fx
    }

    private func read(_ fx: ChatFixture) throws -> MessagesEditTargetResolver.Snapshot {
        try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .rowid(3), message: .rowid(60),
            partIndex: 0, sandboxPrefix: "apple-cli-test", deadline: .millisecondsFromNow(5000))
    }

    @Test(arguments: [nil, .littleEndian, .bigEndian] as [ChatFixture.UTF16Encoding?])
    func encodedEditTargetBindsTextAndParticipants(encoding: ChatFixture.UTF16Encoding?) throws {
        let original = "apple-cli-test édition 👩🏽‍💻"
        let chat = "edit-chat-é"
        let message = "edit-message-60"
        let fx = try fixture(encoding: encoding, original: original)
        try fx.exec("""
            UPDATE chat SET guid='edit-chat-é' WHERE ROWID=3;
            UPDATE message SET guid='edit-message-60', text='apple-cli-test édition 👩🏽‍💻' WHERE ROWID=60;
            """)
        let gate = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550100"])
        let now = Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2))
        for selectors in [["--chat-guid",chat,"--message-guid",message], ["--chat-rowid","3","--message-rowid","60"]] {
            let edit = try MessagesEdit.parse(selectors + ["--part-index","0","--replacement-text","apple-cli-test replacement"])
            let preview = try edit.resolve(databasePath: fx.path, gate: gate, now: now)
            #expect(preview.snapshot.partText.utf8.elementsEqual(original.utf8))
            #expect(preview.snapshot.chatGUID.utf8.elementsEqual(chat.utf8))
            #expect(preview.snapshot.messageGUID.utf8.elementsEqual(message.utf8))
            #expect(preview.snapshot.participantHandles == ["+12125550100"])
            #expect(try preview.request.matches(read(fx)))
        }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func encodedEditRefusesAdditionalGUIDOwnerAtWorkerRead(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try fixture(encoding: encoding)
        let preview = try read(fx)
        let payload = try MessagesEditRequest(snapshot: preview, replacement: "apple-cli-test replacement",
                                              sandboxPrefix: "apple-cli-test")
        // This store can hold both a TEXT GUID and a raw UTF-8 BLOB representation.
        try fx.exec("INSERT INTO message(ROWID,guid) VALUES(61,X'73796e7468657469632d65646974')")
        var attempts = 0
        let worker = MessagesEditWorkerSequence(payload: payload, read: { _ in try read(fx) },
            perform: { _, _, _ in attempts += 1 },
            now: { Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2)) })
        #expect(worker.run(deadline: .millisecondsFromNow(5000)) == .refused("edit-preflight-refused"))
        #expect(attempts == 0)
        #expect(throws: MessagesEditTargetResolver.Failure.invalidTarget) { try read(fx) }
    }

    @Test(arguments: [nil, .littleEndian, .bigEndian] as [ChatFixture.UTF16Encoding?])
    func workerAndPreviewRefuseAmbiguousGUIDStorage(encoding: ChatFixture.UTF16Encoding?) throws {
        // A column without affinity preserves the storage class of each inserted key.
        for (storage, expression) in [("blob", "CAST('123' AS BLOB)"),
                                      ("integer", "123"), ("real", "1.2345678901234567")] {
            let fx = try fixture(encoding: encoding)
            try fx.exec("""
                ALTER TABLE chat RENAME COLUMN guid TO fixture_original_guid;
                ALTER TABLE chat ADD COLUMN guid;
                UPDATE chat SET guid=fixture_original_guid;
                CREATE INDEX edit_guid_index ON chat(guid);
                UPDATE chat SET guid=CAST(\(expression) AS TEXT) WHERE ROWID=3;
                """)
            let original = try read(fx)
            let request = try MessagesEditRequest(snapshot: original, replacement: "apple-cli-test replacement",
                                                  sandboxPrefix: "apple-cli-test")
            try fx.exec("""
                INSERT INTO chat(ROWID,guid) VALUES(61,\(expression));
                CREATE TABLE verify_owners(ok INTEGER NOT NULL CHECK(ok=1));
                INSERT INTO verify_owners SELECT typeof(guid)='\(storage)' FROM chat WHERE ROWID=61;
                INSERT INTO verify_owners SELECT COUNT(*)=2 FROM chat
                    WHERE CAST(guid AS BLOB)=(SELECT CAST(guid AS BLOB) FROM chat WHERE ROWID=3);
                """)
            let gate = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true,
                                               allowedRecipients: ["+12125550100"])
            let now = Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2))
            for selector in [["--chat-guid", original.chatGUID], ["--chat-rowid", "3"]] {
                let edit = try MessagesEdit.parse(["--message-rowid", "60"] + selector
                    + ["--part-index", "0", "--replacement-text", "apple-cli-test replacement"])
                #expect {
                    try edit.resolve(databasePath: fx.path, gate: gate, now: now)
                } throws: { error in
                    (error as? AppleError)?.message == "edit target must identify a valid own sent native text part"
                }
            }
            var actions = 0
            let worker = MessagesEditWorkerSequence(payload: request, read: { _ in try read(fx) },
                perform: { _, _, _ in actions += 1 }, now: { now })
            #expect(worker.run(deadline: .millisecondsFromNow(5000)) == .refused("edit-preflight-refused"))
            #expect(actions == 0)
        }
    }

    @Test(arguments: [true, false])
    func denseNumericChatGUIDLookupHonorsCancellation(indexed: Bool) throws {
        let fx = try fixture()
        let guid = "9000000000000000000"
        try fx.exec("""
            ALTER TABLE chat RENAME COLUMN guid TO fixture_original_guid;
            ALTER TABLE chat ADD COLUMN guid;
            UPDATE chat SET guid=fixture_original_guid;
            UPDATE chat SET guid='9000000000000000000' WHERE ROWID=3;
            """)
        if indexed { try fx.exec("CREATE INDEX edit_chat_guids ON chat(guid)") }
        var checks = 0
        func resolve(until limit: Int) throws -> MessagesEditTargetResolver.Snapshot {
            checks = 0
            return try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .guid(guid),
                message: .rowid(60), partIndex: 0, sandboxPrefix: "apple-cli-test",
                deadline: .millisecondsFromNow(5000), isCancelled: { checks += 1; return checks >= limit })
        }
        let target = try resolve(until: .max)
        let limit = checks + 80
        let request = try MessagesEditRequest(snapshot: target, replacement: "apple-cli-test replacement",
                                              sandboxPrefix: "apple-cli-test")
        try fx.exec("""
            WITH RECURSIVE offsets(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM offsets WHERE n<50000)
            INSERT INTO chat(guid) SELECT 9000000000000000000+n FROM offsets;
            """)
        #expect(throws: SQLiteReadTransaction.Failure.cancelled) { try resolve(until: limit) }
        var actions = 0
        let worker = MessagesEditWorkerSequence(payload: request, read: { _ in try resolve(until: limit) },
            perform: { _, _, _ in actions += 1 },
            now: { Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2)) })
        #expect(worker.run(deadline: .millisecondsFromNow(5000)) == .refused("edit-preflight-refused"))
        #expect(actions == 0)
        #expect(try resolve(until: .max).chatRowid == 3)
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func editPreviewRejectsMalformedStoredParticipant(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try fixture(encoding: encoding)
        let original = try read(fx)
        let request = try MessagesEditRequest(snapshot: original, replacement: "apple-cli-test replacement",
                                              sandboxPrefix: "apple-cli-test")
        let unpairedSurrogate = encoding == .littleEndian ? "00D8" : "D800"
        try fx.exec("UPDATE handle SET id=CAST(X'\(unpairedSurrogate)' AS TEXT) WHERE ROWID=1")
        let gate = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true,
                                           allowedRecipients: ["+12125550100"])
        let now = Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2))
        for selectors in [["--chat-guid", original.chatGUID, "--message-guid", original.messageGUID],
                          ["--chat-rowid", "3", "--message-rowid", "60"]] {
            let edit = try MessagesEdit.parse(selectors + ["--part-index", "0", "--replacement-text",
                                                         "apple-cli-test replacement"])
            #expect {
                try edit.resolve(databasePath: fx.path, gate: gate, now: now)
            } throws: { error in
                (error as? AppleError)?.message == "edit target could not be read and verified within its limits"
            }
        }
        var actions = 0
        let worker = MessagesEditWorkerSequence(payload: request, read: { _ in try read(fx) },
            perform: { _, _, _ in actions += 1 }, now: { now })
        #expect(worker.run(deadline: .millisecondsFromNow(5000)) == .refused("edit-preflight-refused"))
        #expect(actions == 0)
    }

    @Test(arguments: [false, true])
    func fractionalTextOnAdjacentLargeIDDoesNotOwnSelectedMembership(participant: Bool) throws {
        let fx = try fixture()
        let id: Int64 = 9_007_199_254_740_992
        // Untyped join columns can hold both ordinary integer edges and text
        // edges without normalizing their stored representation.
        try fx.exec("""
            ALTER TABLE chat_message_join RENAME TO original_messages;
            CREATE TABLE chat_message_join(chat_id, message_id);
            INSERT INTO chat_message_join SELECT chat_id,message_id FROM original_messages;
            ALTER TABLE chat_handle_join RENAME TO original_handles;
            CREATE TABLE chat_handle_join(chat_id,handle_id);
            INSERT INTO chat_handle_join SELECT chat_id,handle_id FROM original_handles;
            CREATE INDEX edit_message_join_idx ON chat_message_join(message_id);
            CREATE INDEX edit_participant_join_idx ON chat_handle_join(chat_id);
            UPDATE chat SET ROWID=9007199254740992 WHERE ROWID=3;
            UPDATE message SET ROWID=9007199254740992 WHERE ROWID=60;
            UPDATE chat_message_join SET chat_id=9007199254740992 WHERE chat_id=3;
            UPDATE chat_message_join SET message_id=9007199254740992 WHERE message_id=60;
            UPDATE chat_handle_join SET chat_id=9007199254740992 WHERE chat_id=3;
            """)
        let column = participant ? "chat_handle_join(chat_id,handle_id)" : "chat_message_join(message_id,chat_id)"
        let other = participant ? 1 : id
        func readLargeTarget() throws -> MessagesEditTargetResolver.Snapshot {
            try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .rowid(id), message: .rowid(id),
                partIndex: 0, sandboxPrefix: "apple-cli-test", deadline: .millisecondsFromNow(5000))
        }
        try fx.exec("INSERT INTO \(column) VALUES('9007199254740991.75',\(other))")
        let target = try readLargeTarget()
        #expect(target.chatRowid == id && target.messageRowid == id && target.participantHandles.count == 1)
        try fx.exec("INSERT INTO \(column) VALUES('9007199254740992.75',\(other))")
        #expect(throws: MessagesEditTargetResolver.Failure.invalidTarget) { try readLargeTarget() }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func nativeServiceUsesOnlyCompleteStoredText(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try fixture(encoding: encoding)
        let baseline = try read(fx)
        let request = try MessagesEditRequest(snapshot: baseline, replacement: "apple-cli-test replacement",
                                              sandboxPrefix: "apple-cli-test")
        let stringEncoding: String.Encoding = encoding == .littleEndian ? .utf16LittleEndian : .utf16BigEndian
        let service = try #require("iMessage".data(using: stringEncoding))
        let native: MessagesNativeTargetLookup.StoredTextEncoding = encoding == .littleEndian ? .utf16LittleEndian : .utf16BigEndian
        #expect(throws: SQLiteReadTransaction.Failure.invalidText) {
            try native.exactText(.blob(service + Data([0x41])))
        }

        let surrogate: [UInt8] = encoding == .littleEndian ? [0, 0xd8] : [0xd8, 0]
        let hex = (service + surrogate).map { String(format: "%02x", $0) }.joined()
        try fx.exec("""
            UPDATE message SET service=CAST(X'\(hex)' AS TEXT) WHERE ROWID=60;
            CREATE TABLE verify_service(ok INTEGER NOT NULL CHECK(ok=1));
            INSERT INTO verify_service SELECT typeof(service)='text' AND CAST(service AS BLOB)=X'\(hex)'
                FROM message WHERE ROWID=60;
            """)
        #expect(throws: SQLiteReadTransaction.Failure.invalidText) { try read(fx) }
        var actions = 0
        let worker = MessagesEditWorkerSequence(payload: request, read: { _ in try read(fx) },
            perform: { _, _, _ in actions += 1 },
            now: { Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2)) })
        #expect(worker.run(deadline: .millisecondsFromNow(5000)) == .refused("edit-preflight-refused"))
        #expect(actions == 0)
    }

    private func indexedMembershipFixture() throws -> ChatFixture {
        let fx = try fixture()
        try fx.exec("""
            CREATE INDEX edit_message_membership ON chat_message_join(message_id);
            CREATE INDEX edit_participants ON chat_handle_join(chat_id,handle_id);
            """)
        return fx
    }

    @Test(arguments: ["INTEGER", "REAL", "NUMERIC"])
    func numericAffinityGUIDColumnsKeepTextAndBinaryOwnership(declaration: String) throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE message RENAME COLUMN guid TO original_guid;
            ALTER TABLE message ADD COLUMN guid \(declaration);
            UPDATE message SET guid=original_guid;
            CREATE INDEX numeric_message_guids ON message(guid);
            CREATE TABLE assert_text_owner(ok INTEGER CHECK(ok=1));
            INSERT INTO assert_text_owner SELECT typeof(guid)='text' FROM message WHERE ROWID=60;
            """)
        func lookup(_ selector: ChatDB.ExactMessageSelector) throws -> MessagesEditTargetResolver.Snapshot {
            try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .rowid(3), message: selector,
                partIndex: 0, sandboxPrefix: "apple-cli-test", deadline: .millisecondsFromNow(5000))
        }
        let selectors: [ChatDB.ExactMessageSelector] = [.guid("synthetic-edit"), .rowid(60)]
        for selector in selectors { #expect(try lookup(selector).messageRowid == 60) }
        try fx.exec("INSERT INTO message(ROWID,guid) VALUES(61,CAST('synthetic-edit' AS BLOB))")
        for selector in selectors {
            #expect(throws: MessagesEditTargetResolver.Failure.invalidTarget) { try lookup(selector) }
        }
    }

    @Test func indexedEditGUIDChecksStayBoundedWithNearbyTextGUIDs() throws {
        let fx = try indexedMembershipFixture()
        try fx.exec("""
            UPDATE chat SET guid='123' WHERE ROWID=3;
            UPDATE message SET guid='456' WHERE ROWID=60;
            CREATE INDEX edit_chat_guids ON chat(guid);
            CREATE INDEX edit_message_guids ON message(guid);
            """)
        func checks() throws -> Int {
            var visits = 0
            let target = try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .guid("123"),
                message: .guid("456"), partIndex: 0, sandboxPrefix: "apple-cli-test",
                deadline: .millisecondsFromNow(5000), isCancelled: { visits += 1; return false })
            #expect(target.chatRowid == 3 && target.messageRowid == 60)
            return visits
        }
        let initial = try checks()
        try fx.exec("""
            WITH RECURSIVE ids(n) AS (VALUES(1000) UNION ALL SELECT n+1 FROM ids WHERE n<50999)
            INSERT INTO chat(guid) SELECT '122.99999999999' || n FROM ids;
            WITH RECURSIVE ids(n) AS (VALUES(1000) UNION ALL SELECT n+1 FROM ids WHERE n<50999)
            INSERT INTO message(guid) SELECT '455.99999999999' || n FROM ids;
            """)
        #expect(try checks() <= initial + 80)
    }

    @Test func indexedEditMembershipChecksStayBoundedWithUnrelatedIntegerEdges() throws {
        let fx = try indexedMembershipFixture()
        func checkpointCount() throws -> Int {
            var checks = 0
            let snapshot = try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .rowid(3),
                message: .rowid(60), partIndex: 0, sandboxPrefix: "apple-cli-test",
                deadline: .millisecondsFromNow(5000), isCancelled: { checks += 1; return false })
            #expect(snapshot.messageRowid == 60)
            #expect(snapshot.participantHandles.count == 1)
            return checks
        }
        let initial = try checkpointCount()
        try fx.exec("""
            WITH RECURSIVE ids(id) AS (VALUES(1000) UNION ALL SELECT id+1 FROM ids WHERE id<50999)
            INSERT INTO chat_message_join(chat_id,message_id) SELECT 3,id FROM ids;
            WITH RECURSIVE ids(id) AS (VALUES(1000) UNION ALL SELECT id+1 FROM ids WHERE id<50999)
            INSERT INTO chat_handle_join(chat_id,handle_id) SELECT id,1 FROM ids;
            """)
        let populated = try checkpointCount()
        // A full scan calls the reader's SQLite progress handler hundreds of times.
        #expect(populated <= initial + 80)
    }

    @Test(arguments: [
        "INSERT INTO chat_message_join(chat_id,message_id) VALUES(3,60.75)",
        "INSERT INTO chat_message_join(chat_id,message_id) VALUES(3,CAST('60' AS BLOB))",
        "INSERT INTO chat_handle_join(chat_id,handle_id) VALUES(3.5,1)",
        "INSERT INTO chat_handle_join(chat_id,handle_id) VALUES(CAST('3' AS BLOB),1)"
    ])
    func indexedEditMembershipRejectsMalformedMatchingEdges(_ sql: String) throws {
        let fx = try indexedMembershipFixture()
        try fx.exec(sql)
        #expect(throws: MessagesEditTargetResolver.Failure.invalidTarget) { try read(fx) }
    }

    @Test func capturesExactOwnSentPartAndSelectedMembership() throws {
        let fx = try fixture()
        try fx.exec("INSERT INTO chat_message_join VALUES(1,60)")
        let value = try read(fx)
        #expect(value.chatRowid == 3)
        #expect(value.messageGUID == "synthetic-edit")
        #expect(value.partText == "apple-cli-test original")
        #expect(value.editContext.summary_info.edit_history.status == "missing-key")
        #expect(value.participantHandles == ["+12125550100"])
    }

    @Test(arguments: [
        "UPDATE message SET is_from_me=0 WHERE ROWID=60",
        "UPDATE message SET is_sent=0 WHERE ROWID=60",
        "UPDATE message SET service='SMS' WHERE ROWID=60",
        "UPDATE message SET service=CAST(X'EFBBBF' || CAST('iMessage' AS BLOB) AS TEXT) WHERE ROWID=60",
        "UPDATE message SET error=1 WHERE ROWID=60",
        "UPDATE message SET date_retracted=1 WHERE ROWID=60",
        "UPDATE message SET text='different body' WHERE ROWID=60",
        "INSERT INTO chat_message_join VALUES(3,60)",
        "INSERT INTO message(ROWID,guid) VALUES(61,'synthetic-edit')",
        "UPDATE message SET message_summary_info=zeroblob(1048577) WHERE ROWID=60",
        "ALTER TABLE message ADD COLUMN _rowid_ INTEGER"
    ]) func rejectsIneligibleAmbiguousOrUnboundedEvidence(_ sql: String) throws {
        let fx = try fixture()
        try fx.exec(sql)
        #expect(throws: (any Error).self) { try read(fx) }
    }

    @Test func identicalTextCannotSubstituteAnotherMessageIdentity() throws {
        let fx = try fixture()
        try fx.exec("""
            INSERT INTO message(ROWID,guid,text,attributedBody,is_from_me,is_sent,service,date,error,
                date_edited,date_retracted,message_summary_info)
            SELECT 61,'synthetic-other-edit',text,attributedBody,is_from_me,is_sent,service,date,error,
                date_edited,date_retracted,message_summary_info FROM message WHERE ROWID=60;
            INSERT INTO chat_message_join(chat_id,message_id) VALUES(3,61);
            """)
        let selected = try read(fx)
        let duplicate = try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .rowid(3),
            message: .guid("synthetic-other-edit"), partIndex: 0, sandboxPrefix: "apple-cli-test",
            deadline: .millisecondsFromNow(5000))
        #expect(selected.partText == duplicate.partText)
        #expect(selected.messageRowid == 60)
        #expect(duplicate.messageRowid == 61)
        let request = try MessagesEditRequest(snapshot: selected, replacement: "apple-cli-test replacement", sandboxPrefix: "apple-cli-test")
        #expect(try request.matches(selected))
        #expect(try !request.matches(duplicate))
        try fx.exec("DELETE FROM chat_message_join WHERE message_id=60; DELETE FROM message WHERE ROWID=60")
        #expect(throws: (any Error).self) { try read(fx) }
    }

    @Test(arguments: [
        ([nil, 0], 0, false), ([nil, 2], 2, true),
        ([0, 1, 0], 0, false), ([0, 1, 0], 1, true),
        ([2, 1, 2], 2, false), ([2, 1, 2], 1, true)
    ] as [([Int?], Int, Bool)])
    func editRequiresOneNativeTarget(_ indices: [Int?], _ selected: Int, _ eligible: Bool) throws {
        let fx = try fixture()
        let segment = "apple-cli-test duplicate"
        let value = NSMutableAttributedString(string: "")
        let partKey = NSAttributedString.Key("__kIMMessagePartAttributeName")
        for index in indices {
            let attributes = index.map { [partKey: NSNumber(value: $0)] } ?? [:]
            value.append(NSAttributedString(string: segment, attributes: attributes))
        }
        let hex = NSArchiver.archivedData(withRootObject: value).map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)' WHERE ROWID=60")
        let args = try MessagesEdit.parse(["--chat-rowid", "3", "--message-rowid", "60",
            "--part-index", String(selected), "--replacement-text", "apple-cli-test replacement"])
        let gate = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550100"])
        let now = Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2))
        if eligible {
            let result = try args.resolve(databasePath: fx.path, gate: gate, now: now)
            #expect(result.snapshot.partText == segment)
            #expect(result.request.nativePartIndex == selected)
        } else {
            #expect(throws: MessagesEditTargetResolver.Failure.invalidTarget) {
                try MessagesEditTargetResolver.read(databasePath: fx.path, chat: .rowid(3), message: .rowid(60),
                    partIndex: selected, sandboxPrefix: "apple-cli-test", deadline: .millisecondsFromNow(5000))
            }
            #expect {
                try args.resolve(databasePath: fx.path, gate: gate, now: now)
            } throws: { error in
                (error as? AppleError)?.message == "edit target must identify a valid own sent native text part"
            }
        }
    }

    @Test(arguments: [
        """
        ALTER TABLE message RENAME COLUMN is_from_me TO recorded_owner;
        UPDATE message SET recorded_owner=0 WHERE ROWID=60;
        ALTER TABLE message ADD COLUMN is_from_me INTEGER GENERATED ALWAYS AS (1) VIRTUAL;
        """,
        """
        ALTER TABLE message RENAME COLUMN date_retracted TO recorded_retraction;
        UPDATE message SET recorded_retraction=17 WHERE ROWID=60;
        ALTER TABLE message ADD COLUMN date_retracted INTEGER GENERATED ALWAYS AS (0) VIRTUAL;
        """,
        """
        ALTER TABLE chat_handle_join RENAME TO native_memberships;
        CREATE TABLE chat_handle_join(chat_id INTEGER, actual_handle INTEGER,
            handle_id INTEGER GENERATED ALWAYS AS (CASE WHEN chat_id=3 THEN 1 ELSE actual_handle END) STORED);
        INSERT INTO chat_handle_join(chat_id,actual_handle)
            SELECT chat_id,CASE WHEN chat_id=3 THEN 2 ELSE handle_id END FROM native_memberships;
        """
    ])
    func computedFieldsCannotEstablishEditEligibilityOrRecipient(_ sql: String) throws {
        let fx = try fixture()
        let edit = try MessagesEdit.parse(["--chat-rowid", "3", "--message-rowid", "60", "--part-index", "0",
                                          "--replacement-text", "apple-cli-test replacement"])
        let gate = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550100"])
        let now = Date(timeIntervalSinceReferenceDate: Double(fx.base / 1_000_000_000 + 2))
        let approved = try edit.resolve(databasePath: fx.path, gate: gate, now: now)
        try fx.exec(sql)
        var attempts = 0
        let worker = MessagesEditWorkerSequence(payload: approved.request, read: { _ in try read(fx) }, perform: { _, _, _ in
            attempts += 1
            throw MessagesAXNavigationError.targetDrift
        }, now: { now })
        #expect(worker.run(deadline: .millisecondsFromNow(5000)) == .refused("edit-preflight-refused"))
        #expect(attempts == 0)
        #expect(throws: MessagesEditTargetResolver.Failure.unsupportedSchema) { try read(fx) }
        #expect {
            try edit.resolve(databasePath: fx.path, gate: gate, now: now)
        } throws: { error in
            (error as? AppleError)?.message == "edit target could not be read and verified within its limits"
        }
    }

    @Test func unrelatedComputedColumnDoesNotInvalidateStoredEditEvidence() throws {
        let fx = try fixture()
        try fx.exec("ALTER TABLE message ADD COLUMN diagnostic INTEGER GENERATED ALWAYS AS (0) VIRTUAL")
        #expect(try read(fx).messageGUID == "synthetic-edit")
    }

    @Test func workerBaselineBindsParticipantsAlongsideBodyAndIdentity() throws {
        let fx = try fixture()
        let before = try read(fx)
        let request = try MessagesEditRequest(snapshot: before, replacement: "apple-cli-test replacement", sandboxPrefix: "apple-cli-test")
        #expect(try request.matches(before))
        let decoded = try JSONDecoder().decode(MessagesEditRequest.self, from: request.workerPayloadData())
        #expect(try decoded.matches(before))
        try fx.exec("UPDATE handle SET id='+12125550103' WHERE ROWID=1")
        let after = try read(fx)
        #expect(try !decoded.matches(after))
    }

}
