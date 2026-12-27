import AppleKit
import Foundation
import Testing
@testable import MessagesKit

struct MessagesNotifyAnywayTargetTests {
    private func fixture() throws -> ChatFixture {
        let db = try ChatFixture()
        let text = "apple-cli-test unique quiet message"
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key("__kIMMessagePartAttributeName"): NSNumber(value: 0)
        ])
        let hex = NSArchiver.archivedData(withRootObject: attr)
            .map { String(format: "%02x", $0) }.joined()

        try db.exec("""
            DELETE FROM chat_message_join WHERE chat_id=3 AND message_id NOT IN (1,2);
            ALTER TABLE chat ADD COLUMN original_group_id TEXT;
            CREATE TABLE chat_lookup(chat INTEGER, identifier TEXT);
            INSERT INTO chat_lookup VALUES (3,'direct-alias');
            ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1;
            ALTER TABLE message ADD COLUMN date_edited INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            ALTER TABLE message ADD COLUMN was_delivered_quietly;
            ALTER TABLE message ADD COLUMN did_notify_recipient;
            ALTER TABLE message ADD COLUMN account;
            ALTER TABLE message ADD COLUMN account_guid;
            UPDATE message SET attributedBody=NULL;
            UPDATE message SET is_from_me=1,date=\(db.base - 100)
                WHERE ROWID=1;
            UPDATE message SET date=\(db.base),text='\(text)',attributedBody=X'\(hex)',
                was_delivered_quietly=1,did_notify_recipient=0,
                account='fixture-account' WHERE ROWID=2;
            """)
        return db
    }

    private func read(_ db: ChatFixture, notified: Bool = false) throws -> MessagesNotifyAnywayTarget {
        try MessagesNotifyAnywayTarget.read(
            path: db.path, chat: 3, message: 2,
            deadline: .millisecondsFromNow(5000), notified: notified
        )
    }

    @Test func previewChecksSandboxWithoutStartingTheWorker() throws {
        let db = try fixture()
        let command = try MessagesNotifyAnyway.parse(["--chat-rowid", "3", "--message-rowid", "2", "--dry-run"])
        var deps = MessagesCommandDependencies.live
        deps.launchObservedWorker = { _ in Issue.record("unexpected worker"); throw WorkerProtocolError.cancelled }
        deps.messagesAutomationStateRoot = { Issue.record("unexpected journal"); throw WorkerProtocolError.cancelled }
        let allowed = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550100"])
        let result = try command.perform(path: db.path, gate: allowed, dependencies: deps)
        #expect(result.dry_run && result.operation_id == nil && result.result == "would-check-notify-anyway")
        let blocked = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550101"])
        do {
            _ = try command.perform(path: db.path, gate: blocked, dependencies: deps)
            Issue.record("unlisted recipient accepted")
        } catch let error as AppleError {
            #expect(error.sandbox == true)
        }
        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=2")
        #expect(throws: AppleError.self) {
            try command.perform(path: db.path, gate: allowed, dependencies: deps)
        }
    }

    @Test func verifiesBeforeAndAfterOnTheSameRoute() throws {
        let db = try fixture()
        let before = try read(db)

        #expect(before.target.identity.messageRowid == 2)
        #expect(before.observation.deliveredQuietly)
        #expect(!before.observation.notifiedRecipient)
        #expect(throws: (any Error).self) { try read(db, notified: true) }

        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=2")

        #expect(throws: (any Error).self) { try read(db) }
        let after = try read(db, notified: true)
        #expect(before.target.fingerprint == after.target.fingerprint)
        #expect(before.observation.change(to: after.observation) == .recorded)

        try db.exec("UPDATE message SET account='other-fixture-account' WHERE ROWID=2")
        let changed = try read(db, notified: true)
        #expect(before.observation.change(to: changed.observation) == .inconsistent)
    }

    @Test func acceptsAccountGUIDWithoutAccount() throws {
        let db = try fixture()
        try db.exec("""
            UPDATE message SET account=NULL,account_guid='fixture-account-guid'
            WHERE ROWID=2
            """)
        #expect(try read(db).observation.deliveredQuietly)
    }

    @Test func acceptsMatchingEmailRoute() throws {
        let db = try fixture()
        try db.exec("""
            UPDATE handle SET id='alice@example.com' WHERE ROWID=1;
            UPDATE chat SET chat_identifier='alice@example.com',
                guid='iMessage;-;alice@example.com' WHERE ROWID=3;
            """)
        #expect(try read(db).observation.deliveredQuietly)
    }

    @Test(arguments: [0, 1])
    func newerOrdinaryOutgoingBlocksQuietTarget(notified: Int) throws {
        let db = try fixture()
        _ = try read(db)

        try db.insertMessage(rowid: 20, guid: "newer-ordinary", text: "newer ordinary message",
                             chatRowid: 3, date: db.base + 100)
        try db.exec("""
            UPDATE message SET is_from_me=1,was_delivered_quietly=0,
                did_notify_recipient=\(notified) WHERE ROWID=20
            """)

        #expect(throws: (any Error).self) { try read(db) }

        try db.exec("UPDATE message SET was_delivered_quietly=1 WHERE ROWID=20")
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test(arguments: [-100, 0, 100])
    func refusesLaterRowidRegardlessOfDate(offset: Int64) throws {
        let db = try fixture()
        try db.insertMessage(rowid: 20, guid: "another-outgoing", text: "another outgoing message",
                             chatRowid: 3, date: db.base + offset)
        try db.exec("UPDATE message SET is_from_me=1 WHERE ROWID=20")
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test func ignoresIncomingScheduledAndUnjoinedNewerRows() throws {
        let db = try fixture()
        try db.insertMessage(rowid: 20, guid: "incoming", text: "incoming fixture message",
                             chatRowid: 3, date: db.base + 100)
        try db.insertMessage(rowid: 21, guid: "scheduled", text: "scheduled fixture message",
                             chatRowid: 3, date: db.base + 200)
        try db.exec("""
            UPDATE message SET is_from_me=1,schedule_type=2,schedule_state=2
                WHERE ROWID=21;
            UPDATE message SET is_from_me=1,date=\(db.base + 300) WHERE ROWID=3;
            """)

        let value = try read(db)
        #expect(value.target.identity.messageRowid == 2)
        #expect(!value.target.latest)

        try db.exec("UPDATE message SET schedule_type=0,schedule_state=0 WHERE ROWID=21")
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test(arguments: [
        "UPDATE message SET date=(SELECT date FROM message WHERE ROWID=2) WHERE ROWID=1",
        "UPDATE message SET date=(SELECT date+100 FROM message WHERE ROWID=2) WHERE ROWID=1",
        "UPDATE message SET date=NULL WHERE ROWID=1",
        "UPDATE message SET date=x'31' WHERE ROWID=1",
        "UPDATE message SET is_from_me=NULL WHERE ROWID=1",
        "UPDATE message SET is_from_me=2 WHERE ROWID=1",
        "UPDATE message SET schedule_type=NULL WHERE ROWID=1",
        "UPDATE message SET schedule_state=4 WHERE ROWID=1",
        "UPDATE message SET schedule_type=2,schedule_state=2 WHERE ROWID=2",
        "UPDATE message SET is_sent=0 WHERE ROWID=2",
        "UPDATE message SET error=1 WHERE ROWID=2",
        "UPDATE message SET is_from_me=0 WHERE ROWID=2",
        "UPDATE message SET service='SMS' WHERE ROWID=2",
        "UPDATE message SET was_delivered_quietly=0 WHERE ROWID=2",
        "UPDATE message SET was_delivered_quietly='1' WHERE ROWID=2",
        "UPDATE message SET did_notify_recipient=NULL WHERE ROWID=2",
        "UPDATE message SET did_notify_recipient=2 WHERE ROWID=2",
        "UPDATE message SET account=NULL,account_guid=' ' WHERE ROWID=2",
        "UPDATE message SET account_guid=x'ff' WHERE ROWID=2",
        "UPDATE chat SET chat_identifier='other@example.com' WHERE ROWID=3",
        "UPDATE chat SET guid='iMessage;-;other@example.com' WHERE ROWID=3",
        "UPDATE chat SET service_name='SMS' WHERE ROWID=3",
        "DELETE FROM chat_message_join WHERE chat_id=3 AND message_id=2",
        "INSERT INTO chat_message_join VALUES (3,999)",
        "INSERT INTO chat_message_join VALUES (1,2)",
        "INSERT INTO chat_message_join VALUES (3,2)",
        "INSERT INTO chat_message_join VALUES (1,1)",
        "UPDATE message SET guid='g2' WHERE ROWID=3",
        "UPDATE message SET guid=x'6732' WHERE ROWID=3",
        "UPDATE chat SET guid=(SELECT guid FROM chat WHERE ROWID=3) WHERE ROWID=4",
        "UPDATE chat SET chat_identifier=(SELECT chat_identifier FROM chat WHERE ROWID=3) WHERE ROWID=4",
        "INSERT INTO chat_lookup VALUES (4,'direct-alias')",
        "INSERT INTO chat_handle_join VALUES (4,1)",
        "UPDATE message SET text=(SELECT text FROM message WHERE ROWID=2) WHERE ROWID=3"
    ])
    func refusesMalformedOrAmbiguousEvidence(sql: String) throws {
        let db = try fixture()
        _ = try read(db)
        try db.exec(sql)
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test func refusesAmbiguousMembershipHiddenByNumericCoercion() throws {
        let db = try fixture()
        try db.exec("""
            ALTER TABLE chat_message_join RENAME TO old_members;
            CREATE TABLE chat_message_join(chat_id BLOB,message_id BLOB);
            INSERT INTO chat_message_join SELECT * FROM old_members;
            """)
        _ = try read(db)

        try db.exec("INSERT INTO chat_message_join VALUES (x'302e336531',5)")
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test func refusesEquivalentRosterWithDifferentHandleRowid() throws {
        let db = try fixture()
        try db.exec("""
            INSERT INTO handle VALUES (20,'+12125550100','iMessage');
            INSERT INTO chat_handle_join VALUES (4,20);
            """)
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test func refusesMalformedMatchingDirectAddress() throws {
        let db = try fixture()
        try db.exec("""
            UPDATE handle SET id='invalid address' WHERE ROWID=1;
            UPDATE chat SET chat_identifier='invalid address',
                guid='iMessage;-;invalid address' WHERE ROWID=3;
            """)
        #expect(throws: (any Error).self) { try read(db) }
    }
}
