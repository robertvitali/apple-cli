import AppleKit
import Foundation
import Testing
@testable import MessagesKit

struct MessagesNotifyAnywayObservationTests {
    private func fixture() throws -> ChatFixture {
        let db = try ChatFixture()
        try db.exec("""
            ALTER TABLE message ADD COLUMN is_sent;
            ALTER TABLE message ADD COLUMN was_delivered_quietly;
            ALTER TABLE message ADD COLUMN did_notify_recipient;
            UPDATE message SET is_sent=1, is_from_me=1, error=0, service='iMessage',
                               was_delivered_quietly=1, did_notify_recipient=0 WHERE ROWID=2;
            """)
        return db
    }

    private func read(_ db: ChatFixture) throws -> MessagesNotifyAnywayObservation {
        try MessagesNotifyAnywayObservation.read(databasePath: db.path, chat: .rowid(3), message: .guid("g2"),
                                                deadline: .millisecondsFromNow(5000))
    }

    @Test func unrelatedIndexedMembershipsFitWithinObservationBudget() throws {
        let db = try fixture()
        try db.exec("""
            CREATE INDEX fixture_message_membership ON chat_message_join(message_id,chat_id);
            CREATE INDEX fixture_chat_participants ON chat_handle_join(chat_id,handle_id);
            WITH RECURSIVE n(i) AS (VALUES(1000) UNION ALL SELECT i+1 FROM n WHERE i<1255)
            INSERT INTO chat(ROWID,guid,style) SELECT i,'fixture-chat-'||i,43 FROM n;
            WITH RECURSIVE n(i) AS (VALUES(2000) UNION ALL SELECT i+1 FROM n WHERE i<2255)
            INSERT INTO message(ROWID,guid,date) SELECT i,'fixture-message-'||i,i FROM n;
            INSERT INTO chat_message_join SELECT c.ROWID,m.ROWID FROM chat c CROSS JOIN message m
                WHERE c.ROWID BETWEEN 1000 AND 1255 AND m.ROWID BETWEEN 2000 AND 2255;
            ANALYZE;
            """)
        // Bound SQLite work independently of host speed. The selected message
        // and its membership remain unchanged as unrelated edges accumulate.
        var checkpoints = 0
        let value = try MessagesNotifyAnywayObservation.read(databasePath: db.path,
            chat: .rowid(3), message: .rowid(2), deadline: .millisecondsFromNow(5000),
            isCancelled: {
                checkpoints += 1
                return checkpoints > 1000
            })
        #expect(value.deliveredQuietly && !value.notifiedRecipient)
    }

    @Test func requiresNewMarkerOnSameQuietMessage() throws {
        let db = try fixture()
        let quiet = try read(db)
        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=1")
        #expect(try quiet.change(to: read(db)) == .unchanged)
        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=2")
        let notified = try read(db)
        #expect(quiet.change(to: notified) == .recorded)
        #expect(notified.change(to: notified) == .ineligible)
        try db.exec("UPDATE message SET was_delivered_quietly=0 WHERE ROWID=2")
        let ordinary = try read(db)
        #expect(quiet.change(to: ordinary) == .inconsistent)
        #expect(ordinary.change(to: notified) == .ineligible)
    }

    @Test(arguments: ["service='SMS'", "is_from_me=0", "is_sent='1'", "error=2",
                      "did_notify_recipient=NULL", "was_delivered_quietly=2", "did_notify_recipient=zeroblob(2000000)"])
    func refusesUnavailableOrUnsuccessfulSend(_ assignments: String) throws {
        let db = try fixture()
        try db.exec("UPDATE message SET \(assignments) WHERE ROWID=2")
        #expect(throws: MessagesNotifyAnywayObservation.Failure.unobservable) { try read(db) }
    }

    @Test func detectsParticipantAndMessageIdentityDrift() throws {
        let db = try fixture()
        let original = try read(db)
        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=2; UPDATE handle SET id='other@example.invalid' WHERE ROWID=1")
        #expect(try original.change(to: read(db)) == .inconsistent)
        try db.exec("""
            UPDATE handle SET id='+12125550100' WHERE ROWID=1;
            UPDATE message SET ROWID=20 WHERE ROWID=2;
            UPDATE chat_message_join SET message_id=20 WHERE message_id=2;
            """)
        #expect(try original.change(to: read(db)) == .inconsistent)
    }

    @Test(arguments: ["chat.chat_identifier", "chat.service_name", "message.account", "message.account_guid"])
    func detectsStoredRouteDrift(_ field: String) throws {
        let db = try fixture()
        try db.exec("ALTER TABLE message ADD account; ALTER TABLE message ADD account_guid;")
        let isChat = field.hasPrefix("chat.")
        let table = isChat ? "chat" : "message"
        let column = String(field.split(separator: ".")[1])
        let update = "UPDATE \(table) SET \(column)="
        let target = isChat ? " WHERE ROWID=3" : " WHERE ROWID=2"
        try db.exec(update + "CAST(x'c3a9' AS TEXT)" + target)
        let before = try read(db)
        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=2")
        #expect(try before.change(to: read(db)) == .recorded)
        try db.exec(update + "CAST(x'65cc81' AS TEXT)" + target)
        #expect(try before.change(to: read(db)) == .inconsistent)
        try db.exec(update + "NULL" + target)
        #expect(try before.change(to: read(db)) == .inconsistent)
        try db.exec(update + "x'c3a9'" + target)
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test func distinguishesMissingAndNullAccountEvidence() throws {
        let db = try fixture()
        let before = try read(db)
        try db.exec("ALTER TABLE message ADD account_guid; UPDATE message SET did_notify_recipient=1 WHERE ROWID=2")
        #expect(try before.change(to: read(db)) == .inconsistent)
        try db.exec("ALTER TABLE message ADD account TEXT GENERATED ALWAYS AS ('fixture') VIRTUAL")
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test(arguments: ["message", "participant"])
    func rejectsCoercedEdges(_ edge: String) throws {
        let db = try fixture()
        if edge == "message" {
            try db.exec("""
                ALTER TABLE chat_message_join RENAME TO old_members;
                CREATE TABLE chat_message_join(chat_id BLOB,message_id BLOB);
                INSERT INTO chat_message_join SELECT * FROM old_members;
                """)
        } else {
            try db.exec("""
                ALTER TABLE chat_handle_join RENAME TO old_handles;
                CREATE TABLE chat_handle_join(chat_id BLOB,handle_id BLOB);
                INSERT INTO chat_handle_join SELECT * FROM old_handles;
                """)
        }
        #expect(try read(db).deliveredQuietly)
        if edge == "message" {
            try db.exec("INSERT INTO chat_message_join VALUES(1,'.2e1')")
            #expect(throws: MessagesNotifyAnywayObservation.Failure.unobservable) { try read(db) }
        } else {
            try db.exec("INSERT INTO chat_handle_join VALUES('.3e1',2)")
            #expect(throws: MessagesUndoSendIdentity.Failure.invalidTarget) { try read(db) }
        }
    }

    @Test func secondChatMembershipMakesFlagsUnobservable() throws {
        let db = try fixture()
        #expect(try read(db).deliveredQuietly)
        try db.exec("INSERT INTO chat_message_join VALUES(1,2)")
        #expect(throws: MessagesNotifyAnywayObservation.Failure.unobservable) { try read(db) }
    }

    @Test func secondChatWithSaturatingRealMessageIDMakesFlagsUnobservable() throws {
        let db = try fixture()
        try db.exec("""
            UPDATE message SET ROWID=9223372036854775807 WHERE ROWID=2;
            UPDATE chat_message_join SET message_id=9223372036854775807 WHERE message_id=2;
            """)
        #expect(try read(db).identity.messageRowid == Int64.max)
        try db.exec("INSERT INTO chat_message_join VALUES(1,1.0e100)")
        #expect(throws: MessagesNotifyAnywayObservation.Failure.unobservable) { try read(db) }
    }

    @Test func expiredDeadlineDuringObservationIsNotCallerCancellation() throws {
        let db = try fixture()
        let deadline = WorkerDeadline.millisecondsFromNow(1000)
        var checks = 0
        #expect(throws: MessagesAXNavigationError.deadlineExpired) {
            try MessagesNotifyAnywayObservation.read(databasePath: db.path, chat: .rowid(3), message: .rowid(2),
                deadline: deadline, isCancelled: {
                    checks += 1
                    if checks == 3 {
                        while !deadline.expired {
                            Thread.sleep(forTimeInterval: Double(deadline.remainingNanoseconds) / 1_000_000_000)
                        }
                    }
                    return false
                })
        }
        #expect(checks == 3)
        #expect(try read(db).deliveredQuietly)
    }

    @Test func cancellationDuringObservationAllowsAFreshRead() throws {
        let db = try fixture()
        var checks = 0
        #expect(throws: SQLiteReadTransaction.Failure.cancelled) {
            try MessagesNotifyAnywayObservation.read(databasePath: db.path, chat: .rowid(3), message: .rowid(2),
                deadline: .millisecondsFromNow(5000), isCancelled: {
                    checks += 1
                    return checks == 32
                })
        }
        #expect(checks == 32)
        #expect(try read(db).deliveredQuietly)
    }

    @Test func serviceChangePreventsSameRouteVerification() throws {
        let db = try fixture()
        let quiet = try read(db)
        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=2")
        #expect(try quiet.change(to: read(db)) == .recorded)
        try db.exec("UPDATE chat SET service_name='SMS' WHERE ROWID=3")
        #expect(try quiet.change(to: read(db)) == .inconsistent)
    }

    @Test func serviceEvidenceDistinguishesAbsentNullAndGeneratedStorage() throws {
        let db = try fixture()
        try db.exec("ALTER TABLE chat RENAME COLUMN service_name TO former_service")
        let absent = try read(db)
        try db.exec("UPDATE message SET did_notify_recipient=1 WHERE ROWID=2")
        #expect(try absent.change(to: read(db)) == .recorded)
        try db.exec("ALTER TABLE chat ADD COLUMN service_name TEXT")
        #expect(try absent.change(to: read(db)) == .inconsistent)
        try db.exec("ALTER TABLE chat RENAME COLUMN service_name TO nullable_service")
        try db.exec("ALTER TABLE chat ADD COLUMN service_name TEXT GENERATED ALWAYS AS (former_service) VIRTUAL")
        #expect(throws: MessagesUndoSendIdentity.Failure.unsupportedSchema) { try read(db) }
    }

    @Test func rejectsDerivedFlagsAndHonorsCancellation() throws {
        let db = try fixture()
        try db.exec("""
            ALTER TABLE message RENAME COLUMN did_notify_recipient TO stored_marker;
            ALTER TABLE message ADD COLUMN did_notify_recipient INTEGER GENERATED ALWAYS AS (1) VIRTUAL;
            """)
        #expect(throws: MessagesNotifyAnywayObservation.Failure.unobservable) { try read(db) }
        #expect(throws: WorkerProtocolError.cancelled) {
            try MessagesNotifyAnywayObservation.read(databasePath: db.path, chat: .rowid(3), message: .rowid(2),
                                                    deadline: .millisecondsFromNow(5000), isCancelled: { true })
        }
    }
}
