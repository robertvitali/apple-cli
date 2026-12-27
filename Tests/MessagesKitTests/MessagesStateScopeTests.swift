import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite("Messages native state scope")
struct MessagesStateScopeTests {
    private func fixture() throws -> ChatFixture {
        let fx = try ChatFixture()
        try fx.exec("""
            DELETE FROM chat_message_join WHERE chat_id=3 AND message_id=4;
            ALTER TABLE chat ADD COLUMN original_group_id TEXT;
            CREATE TABLE chat_lookup(chat INTEGER, identifier TEXT);
            INSERT INTO chat_lookup VALUES (3,'direct-alias'),(1,'group-alias');
            CREATE INDEX state_chat_messages ON chat_message_join(chat_id,message_id);
            CREATE INDEX state_message_chats ON chat_message_join(message_id,chat_id);
            CREATE INDEX state_message_guids ON message(guid);
            CREATE INDEX state_chat_handles ON chat_handle_join(chat_id,handle_id);
            CREATE INDEX state_handle_chats ON chat_handle_join(handle_id,chat_id);
            CREATE INDEX state_lookup_chat ON chat_lookup(chat);
            CREATE INDEX state_lookup_identifier ON chat_lookup(identifier);
            """)
        return fx
    }

    @Test(arguments: MessagesStateAction.allCases)
    func previewUsesSandboxAndLeavesAutomationUntouched(action: MessagesStateAction) throws {
        let fx = try fixture()
        let text = "apple-cli-test unique state control"
        let attr = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key("__kIMMessagePartAttributeName"): NSNumber(value: 0)])
        let hex = NSArchiver.archivedData(withRootObject: attr).map { String(format: "%02x", $0) }.joined()
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER;
            ALTER TABLE message ADD COLUMN date_edited INTEGER;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET attributedBody=NULL;
            UPDATE message SET is_sent=1,date_edited=0,date_retracted=0,
                date=900000000000000000, text='\(text)', attributedBody=X'\(hex)' WHERE ROWID=2;
            """)
        let command = try MessagesState.parse([action.rawValue, "--chat-rowid", "3", "--message-rowid", "2", "--dry-run"])
        var deps = MessagesCommandDependencies.live
        deps.launchObservedWorker = { _ in Issue.record("unexpected worker"); throw WorkerProtocolError.cancelled }
        deps.messagesAutomationStateRoot = { Issue.record("unexpected journal"); throw WorkerProtocolError.cancelled }
        let output = try command.perform(path: fx.path, gate: .init(willExecute: false, sandboxActive: true,
            allowedRecipients: ["+12125550100"]), dependencies: deps)
        #expect(output.dry_run && output.result == "would-check-conversation")
        #expect(output.observed == nil && output.operation_id == nil)
        #expect(throws: AppleError.self) {
            try command.perform(path: fx.path, gate: .init(willExecute: false, sandboxActive: true,
                allowedRecipients: ["+12125550101"]), dependencies: deps)
        }
    }

    private func addParts(_ fx: ChatFixture) throws {
        try fx.exec("""
            CREATE TABLE chat_part(ROWID INTEGER PRIMARY KEY, chat_id INTEGER);
            CREATE TABLE chat_part_message_join(chat_part_id INTEGER, message_id INTEGER);
            INSERT INTO chat_part VALUES (1,1),(2,2),(3,3);
            INSERT INTO chat_part_message_join
                SELECT chat_id,message_id FROM chat_message_join;
            CREATE INDEX state_chat_parts ON chat_part(chat_id);
            CREATE INDEX state_part_messages ON chat_part_message_join(chat_part_id,message_id);
            CREATE INDEX state_message_parts ON chat_part_message_join(message_id,chat_part_id);
            """)
    }

    private func validate(_ fx: ChatFixture, _ action: MessagesStateAction,
                          chat: Int64 = 3, message: Int64 = 1) throws {
        try SQLiteReader.withBoundedReadTransaction(
            path: fx.path,
            limits: .init(timeout: 5, rows: 4096, bytes: 1_048_576, valueBytes: 4096)
        ) { scope in
            let identity = try MessagesUndoSendIdentity.read(
                in: scope, chat: .rowid(chat), message: .rowid(message))
            try MessagesStateScope.validate(scope, identity: identity, action: action, deadline: .millisecondsFromNow(5000))
        }
    }

    @Test func disjointDirectAndGroupConversationsPass() throws {
        let fx = try fixture()

        for action in MessagesStateAction.allCases {
            try validate(fx, action)
            try validate(fx, action, chat: 1, message: 4)
        }

        try addParts(fx)
        try validate(fx, .read)
        try validate(fx, .unread, chat: 1, message: 4)
    }

    @Test(arguments: [
        "INSERT INTO chat_message_join VALUES (1,2)",
        "INSERT INTO chat_message_join VALUES (3,2)",
        "INSERT INTO chat_message_join VALUES (3,999)",
        "INSERT INTO chat_message_join VALUES (3,NULL)",
        "INSERT INTO chat_message_join VALUES (1,2.5)",
        "INSERT INTO chat_message_join VALUES (1,x'326530')",
        "INSERT INTO chat_message_join VALUES (x'302e336531',4)"
    ])
    func refusesInvalidLegacyMembershipOnAnyConversationMessage(sql: String) throws {
        let fx = try fixture()
        try validate(fx, .read)
        try fx.exec(sql)

        for action in [MessagesStateAction.read, .unread] {
            #expect(throws: MessagesStateScope.Failure.invalidMembership) {
                try validate(fx, action)
            }
        }
    }

    @Test(arguments: [
        "UPDATE message SET guid='g2' WHERE ROWID=4",
        "UPDATE message SET guid=x'6732' WHERE ROWID=4",
        "UPDATE message SET guid=NULL WHERE ROWID=2",
        """
        ALTER TABLE message RENAME COLUMN guid TO previous_guid;
        ALTER TABLE message ADD COLUMN guid TEXT COLLATE NOCASE;
        UPDATE message SET guid=previous_guid;
        UPDATE message SET guid='G2' WHERE ROWID=4
        """
    ])
    func refusesAmbiguousGUIDOfNonAnchorMessage(sql: String) throws {
        let fx = try fixture()
        try validate(fx, .read)
        try fx.exec(sql)

        #expect(throws: MessagesStateScope.Failure.duplicateGUID) {
            try validate(fx, .read)
        }
    }

    @Test(arguments: [
        "INSERT INTO chat_part_message_join VALUES (1,2)",
        "INSERT INTO chat_part_message_join VALUES (3,2)",
        "INSERT INTO chat_part_message_join VALUES (3,4)",
        "INSERT INTO chat_part_message_join VALUES (3,999)",
        "INSERT INTO chat_part_message_join VALUES (999,2)",
        "INSERT INTO chat_part_message_join VALUES (1,x'326530')",
        "INSERT INTO chat_part_message_join VALUES (x'302e336531',4)",
        "INSERT INTO chat_part VALUES (9,x'302e336531')",
        "DELETE FROM chat_part_message_join WHERE message_id=2"
    ])
    func refusesInvalidPartMembership(sql: String) throws {
        let fx = try fixture()
        try addParts(fx)
        try validate(fx, .read)
        try fx.exec(sql)

        for action in [MessagesStateAction.read, .unread] {
            #expect(throws: MessagesStateScope.Failure.invalidMembership) {
                try validate(fx, action)
            }
        }
    }

    @Test func multipleDistinctPartsOfSameConversationPass() throws {
        let fx = try fixture()
        try addParts(fx)
        try fx.exec("""
            INSERT INTO chat_part VALUES (9,3);
            INSERT INTO chat_part_message_join VALUES (9,2)
            """)
        try validate(fx, .unread)
    }

    @Test func incompletePartSchemaRefuses() throws {
        let fx = try fixture()
        try fx.exec("CREATE TABLE chat_part(ROWID INTEGER PRIMARY KEY, chat_id INTEGER)")

        #expect(throws: MessagesStateScope.Failure.unsupportedSchema) {
            try validate(fx, .read)
        }
    }

    @Test func unrelatedBadMembershipAndGUIDDoNotPreventRead() throws {
        let fx = try fixture()
        try addParts(fx)
        try fx.exec("""
            INSERT INTO chat_message_join VALUES (1,999),(2,4);
            INSERT INTO chat_part_message_join VALUES (1,999),(2,4);
            UPDATE message SET guid='g4' WHERE ROWID=5
            """)
        try validate(fx, .read)
        try validate(fx, .unread)
    }

    @Test(arguments: [
        "UPDATE chat SET chat_identifier=(SELECT chat_identifier FROM chat WHERE ROWID=3) WHERE ROWID=1",
        "UPDATE chat SET group_id=(SELECT chat_identifier FROM chat WHERE ROWID=3) WHERE ROWID=1",
        "UPDATE chat SET original_group_id=(SELECT chat_identifier FROM chat WHERE ROWID=3) WHERE ROWID=1",
        "INSERT INTO chat_lookup VALUES (1,'direct-alias')",
        "UPDATE chat SET original_group_id='direct-alias' WHERE ROWID=1",
        "INSERT INTO chat_lookup VALUES (1,x'6469726563742d616c696173')",
        "INSERT INTO chat_lookup VALUES (x'302e336531','another-alias')"
    ])
    func refusesSharedDirectAliases(sql: String) throws {
        let fx = try fixture()
        try validate(fx, .mute)
        try fx.exec(sql)

        for action in [MessagesStateAction.mute, .unmute] {
            #expect(throws: MessagesStateScope.Failure.sharedAlias) {
                try validate(fx, action)
            }
        }
    }

    @Test(arguments: [MessagesStateAction.mute, .unmute])
    func missingOptionalAliasesCannotHideLookupOverflow(action: MessagesStateAction) throws {
        let fx = try fixture()
        // The direct chat has two NULL group identifiers and one lookup entry.
        try fx.exec("""
            WITH RECURSIVE nums(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM nums WHERE n<60)
            INSERT INTO chat_lookup SELECT 3, 'additional-' || n FROM nums;
            """)
        try validate(fx, action)
        try fx.exec("""
            INSERT INTO chat_lookup VALUES (3,'one-more'), (3,'shared-last'), (1,'shared-last');
            """)
        #expect(throws: MessagesStateScope.Failure.sharedAlias) { try validate(fx, action) }
    }

    @Test(arguments: ["0161", "610A", "610062"])
    func invalidExtraAddressCannotDistinguishSameRoster(hex: String) throws {
        let fx = try fixture()
        try fx.exec("""
            INSERT INTO handle VALUES (20,CAST(X'\(hex)' AS TEXT),'iMessage');
            INSERT INTO chat_handle_join VALUES (4,2),(4,3),(4,20);
            """)
        #expect(throws: MessagesStateScope.Failure.ambiguousRoster) {
            try validate(fx, .mute, chat: 1, message: 4)
        }
    }

    @Test func refusesSharedGroupAliasWithDirectChat() throws {
        let fx = try fixture()
        try validate(fx, .mute, chat: 1, message: 4)

        try fx.exec("UPDATE chat SET original_group_id='group-alias' WHERE ROWID=3")

        #expect(throws: MessagesStateScope.Failure.sharedAlias) {
            try validate(fx, .unmute, chat: 1, message: 4)
        }
    }

    @Test func refusesIdenticalGroupRosterThroughDifferentHandleRows() throws {
        let fx = try fixture()
        try fx.exec("""
            INSERT INTO handle VALUES
                (20,'+12125550101','iMessage'),
                (21,'+12125550102','iMessage');
            INSERT INTO chat_handle_join VALUES (4,20),(4,21);
            """)
        #expect(throws: MessagesStateScope.Failure.ambiguousRoster) {
            try validate(fx, .mute, chat: 1, message: 4)
        }

        // A third genuine participant establishes a distinct roster.
        try fx.exec("INSERT INTO chat_handle_join VALUES (4,1)")
        try validate(fx, .mute, chat: 1, message: 4)
    }

    @Test func refusesIdenticalRosterHiddenByMalformedEdge() throws {
        let fx = try fixture()
        try fx.exec("""
            INSERT INTO chat_handle_join VALUES (4,2),(4,x'336530')
            """)

        #expect(throws: MessagesStateScope.Failure.ambiguousRoster) {
            try validate(fx, .unmute, chat: 1, message: 4)
        }
    }

    @Test func unrelatedMalformedAliasDoesNotPreventMute() throws {
        let fx = try fixture()
        try fx.exec("""
            UPDATE chat SET original_group_id=x'ff' WHERE ROWID=1;
            INSERT INTO chat_lookup VALUES (999,'unrelated-alias')
            """)
        try validate(fx, .mute)
        try validate(fx, .unmute)
    }

    @Test func missingAliasSchemaRefusesMute() throws {
        let fx = try fixture()
        try fx.exec("DROP TABLE chat_lookup")

        #expect(throws: MessagesStateScope.Failure.unsupportedSchema) {
            try validate(fx, .mute)
        }
        try validate(fx, .read)
    }
}
