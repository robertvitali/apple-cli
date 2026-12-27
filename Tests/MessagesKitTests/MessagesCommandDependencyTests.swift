import ArgumentParser
import Foundation
import SQLite3
import Testing
@testable import AppleKit
@testable import MessagesKit
import TestSupport

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

// MARK: - Test-only dependency fixtures

/// The fake edge set every test in this file drives the commands through. It lives in the TEST
/// target, not the product target: shipping a fixture factory inside `MessagesKit` would link
/// test-only code into `apple` and count toward the product's coverage numerator.
///
/// Every closure FAILS CLOSED by default (an unconfigured edge throws rather than reaching a real
/// database, `osascript`, or the network), so a test that forgets to stub the edge it exercises
/// gets an error instead of silently touching the operator's machine.
extension MessagesCommandDependencies {
    static func fixture(
        book: AddressBook = AddressBook(),
        loadAddressBook: (@Sendable () -> AddressBook)? = nil,
        makeChatDB: @escaping @Sendable (AddressBook) throws -> ChatDB = { _ in
            throw AppleError.upstream("test ChatDB dependency not configured")
        },
        performSend: @escaping @Sendable (Send.Request) throws -> Send.Outcome = { _ in
            throw AppleError.upstream("test send dependency not configured")
        },
        dbDiagnostic: @escaping @Sendable () -> ChatDB.DBCheck = {
            ChatDB.DBCheck(path: syntheticChatDBPath, exists: false, readable: false,
                           connected: false, table_count: nil, has_message_table: false,
                           has_handle_table: false, has_chat_table: false, message_count: nil)
        },
        addressBookDiagnostic: @escaping @Sendable () -> AddressBook.Diagnostic = {
            AddressBook.Diagnostic(sources_dir: syntheticAddressBookDir, sources_dir_exists: false,
                                   database_count: 0, databases: [], contacts_with_handles: 0)
        },
        accessibilityDiagnostic: @escaping @Sendable () -> Permissions.AccessibilityPreflight = {
            Permissions.accessibilityPreflight(trusted: false)
        },
        hasFullDiskAccess: @escaping @Sendable () -> Bool = { false },
        messagesAutomationStateRoot: @escaping @Sendable () -> String = { "synthetic/messages-automation" },
        launchObservedWorker: @escaping @Sendable (WorkerObservedAction) throws -> WorkerObservedOutcome = { _ in
            throw AppleError.upstream("test worker dependency not configured")
        },
        captureReplyCleanState: @escaping @Sendable (MessagesReplyComposerProbeRequest, WorkerDeadline) throws -> MessagesReplyCleanStateToken = { _, _ in
            MessagesReplyCleanStateToken("synthetic-clean-state")
        },
        verifyReplyCleanState: @escaping @Sendable (MessagesReplyComposerProbeRequest, MessagesReplyCleanStateToken, WorkerDeadline) throws -> String = { _, _, _ in
            MessagesReplyComposerProbeDetail.verified
        },
        allowedRecipients: [String] = []
    ) -> MessagesCommandDependencies {
        MessagesCommandDependencies(
            loadAddressBook: loadAddressBook ?? { book },
            makeChatDB: makeChatDB,
            replyDatabaseLocation: { try makeChatDB($0).replyLocation },
            performSend: performSend,
            dbDiagnostic: dbDiagnostic,
            addressBookDiagnostic: addressBookDiagnostic,
            accessibilityDiagnostic: accessibilityDiagnostic,
            hasFullDiskAccess: hasFullDiskAccess,
            messagesAutomationStateRoot: messagesAutomationStateRoot,
            requireReplyFileBuild: {},
            requireEmptyReplyClipboard: { _ in },
            launchObservedWorker: launchObservedWorker,
            captureReplyCleanState: captureReplyCleanState,
            verifyReplyCleanState: verifyReplyCleanState,
            resolveGate: hermeticGate(allowedRecipients: allowedRecipients)
        )
    }

    /// Production's write-posture precedence, evaluated with the v2 environment variables pinned
    /// OFF and the recipient allowlist supplied directly.
    ///
    /// This is the whole point of the `resolveGate` seam. `MessagesWriteGuard.resolve` reads
    /// `APPLE_TEST_MODE`, `APPLE_DRY_RUN` and `APPLE_TEST_RECIPIENTS` from the process
    /// environment; swift-testing runs suites in PARALLEL, so a send test that `setenv`-ed any of
    /// them would race every other reader in the run (the failure mode documented on
    /// `GlobalOptions.willExecute(defaultDryRun:envVar:)`). The flag half of the precedence —
    /// `--dry-run` > `--execute` > default-execute, and `--test-mode` engaging the sandbox — is
    /// still exercised for real, via the same `GlobalOptions.resolveExecute` core production uses.
    static func hermeticGate(
        allowedRecipients: [String]
    ) -> @Sendable (GlobalOptions) throws -> MessagesWriteGuard.Gate {
        { global in
            MessagesWriteGuard.Gate(
                willExecute: GlobalOptions.resolveExecute(dryRunFlag: global.dryRun,
                                                          executeFlag: global.execute,
                                                          envDryRun: false,
                                                          defaultDryRun: false),
                sandboxActive: global.testMode,
                allowedRecipients: allowedRecipients)
        }
    }
}

/// Shorthands for the two `Send.Outcome` shapes the fixtures return, so a stubbed sender reads as
/// what it is ("this went out over iMessage") instead of as five positional fields.
extension Send.Outcome {
    static func sent(_ service: String?, files: Int = 0) -> Send.Outcome {
        Send.Outcome(ok: true, service: service, filesSent: files, failedFile: nil,
                     bodyDelivered: true, error: nil)
    }

    /// `bodyDelivered` defaults to FALSE so a test that cares about the body has to say so —
    /// the opposite default would let the "body was delivered and the envelope must say so"
    /// regression pass by accident.
    static func failed(error: String, filesSent: Int = 0, failedFile: Int? = nil,
                       bodyDelivered: Bool = false) -> Send.Outcome {
        Send.Outcome(ok: false, service: nil, filesSent: filesSent, failedFile: failedFile,
                     bodyDelivered: bodyDelivered, error: error)
    }
}

/// Placeholder path STRINGS for diagnostic payloads. They are never opened — they only have to be
/// recognizable in an envelope — so they are deliberately relative and carry no absolute
/// filesystem prefix. Tests that need a real path on disk take one from `ScratchDirs`.
private let syntheticChatDBPath = "synthetic/chat.db"
private let syntheticAddressBookDir = "synthetic/AddressBook"

private let commandNativePartKey = NSAttributedString.Key("__kIMMessagePartAttributeName")
private let commandNativeFileKey = NSAttributedString.Key("__kIMFileTransferGUIDAttributeName")

private func commandNativeArchive(_ text: String, _ attributes: [(NSAttributedString.Key, Any, NSRange)] = []) -> Data {
    let value = NSMutableAttributedString(string: text)
    for (key, object, range) in attributes {
        value.addAttribute(key, value: object, range: range)
    }
    return NSArchiver.archivedData(withRootObject: value)
}

private func commandReactionRange(_ text: String, _ needle: String) -> NSRange {
    let range = (text as NSString).range(of: needle)
    precondition(range.location != NSNotFound)
    return range
}

private extension ChatFixture {
    func addReactionColumns(includeCustomEmoji: Bool = true) throws {
        try exec("ALTER TABLE message ADD COLUMN associated_message_guid TEXT;")
        try exec("ALTER TABLE message ADD COLUMN associated_message_type INTEGER;")
        if includeCustomEmoji {
            try exec("ALTER TABLE message ADD COLUMN associated_message_emoji TEXT;")
        }
    }

    func insertReactionTarget(rowid: Int64, guid: String, text: String = "apple-cli-test target",
                              part: Int = 2, chatRowid: Int64 = 3) throws {
        let body = commandNativeArchive(text, [
            (commandNativePartKey, NSNumber(value: part), commandReactionRange(text, "target")),
        ])
        try insertMessage(rowid: rowid, guid: guid, text: text, attributedBody: body,
                          chatRowid: chatRowid, date: base + 10)
    }

    func insertReplyTarget(rowid: Int64, guid: String, text: String = "apple-cli-test target",
                           part: Int = 2, chatRowid: Int64 = 3) throws {
        try addThreadOriginatorColumns()
        try exec("ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1;")
        let body = commandNativeArchive(text, [
            (commandNativePartKey, NSNumber(value: part), commandReactionRange(text, "target")),
        ])
        try insertMessage(rowid: rowid, guid: guid, text: text, attributedBody: body,
                          chatRowid: chatRowid, date: base + 10)
        try setThreadOriginator(rowid: rowid, guidSQL: "NULL", partSQL: "NULL")
    }

    func insertReplyResult(rowid: Int64, guid: String, text: String, chatRowid: Int64 = 3,
                           parentGUID: String = "reply-target", parentPart: String = "2",
                           isFromMe: Int = 1) throws {
        try exec("""
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,thread_originator_guid,thread_originator_part)
            VALUES (\(rowid),'\(guid)','\(text)',\(isFromMe),1,'iMessage',\(base + rowid),0,'\(parentGUID)','\(parentPart)');
            INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
            """)
    }

    func insertNestedReplyTarget() throws {
        try addThreadOriginatorColumns()
        try exec("ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1;")
        let text = "apple-cli-test target"
        let body = commandNativeArchive(text, [
            (commandNativePartKey, NSNumber(value: 2), NSRange(location: 0, length: text.utf16.count))
        ])
        for (rowid, guid) in [(Int64(70), "reply-root"), (Int64(71), "reply-selected")] {
            try insertMessage(rowid: rowid, guid: guid, text: text, attributedBody: body, chatRowid: 3, date: base + 10)
        }
        try setThreadOriginator(rowid: 71, guidSQL: "'reply-root'", partSQL: "'2:0'")
        try exec("UPDATE message SET is_from_me=1 WHERE ROWID=71;")
    }

    func insertReaction(rowid: Int64, guid: String, associatedGUID: String, type: Int,
                        isFromMe: Int = 1, handleID: Int64? = 1, date: Int64,
                        chatRowid: Int64 = 3, emoji: String? = nil) throws {
        let handleSQL = handleID.map(String.init) ?? "NULL"
        let emojiSQL = emoji.map { "'\($0)'" } ?? "NULL"
        try exec("""
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,
                associated_message_guid,associated_message_type,associated_message_emoji)
            VALUES (\(rowid),'\(guid)',NULL,\(isFromMe),\(handleSQL),'iMessage',\(date),0,
                '\(associatedGUID)',\(type),\(emojiSQL));
            INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
            """)
    }
}

/// Rebuilds `chat` WITHOUT `style`, keeping `chat_message_join` intact. That is the one schema
/// shape where a store can join messages to chats but cannot classify them, so it is what makes
/// `--direct-only` unable to run — the fail-open case the `direct_only_applied` field exists for.
private let styleLessChatSchema = """
    DROP TABLE chat;
    CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, display_name TEXT,
        room_name TEXT, guid TEXT, service_name TEXT, group_id TEXT);
    """

@Suite("Messages command dependency injection", .serialized)
struct MessagesCommandDependencyTests {
    private let scratch = ScratchDirs("messages-command-dependencies")
    /// Held for the LIFETIME OF THE TEST, not just the statement that builds the dependencies.
    /// `fixtureDependencies` captures only the fixture's path strings, so a locally-scoped
    /// fixture could be released — and its `ScratchDirs` deinit could delete the database — before
    /// the command under test opens it. swift-testing builds a fresh suite instance per test, so a
    /// stored property is both alive for the whole test and reclaimed after it.
    private let chat: ChatFixture

    init() throws {
        chat = try ChatFixture()
    }

    @Test(arguments: [nil, ChatFixture.UTF16Encoding.littleEndian, .bigEndian] as [ChatFixture.UTF16Encoding?],
          ["root-native", "root-utf8", "part-native", "part-utf8", "rich-part-utf8", "integer-part", "real-part"])
    func threadReadRefusesMalformedLinkOnlyInRequestedThread(encoding: ChatFixture.UTF16Encoding?, malformed: String) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]
        func read() throws -> (stdout: String, stderr: String, exitCode: Int32?) {
            try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        }
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "child", chatRowid: 1, parentGUID: "root", parentPart: "2")
        switch malformed {
        case "root-native": try fx.exec("UPDATE message SET thread_originator_guid=CAST('root' AS BLOB) WHERE ROWID=80")
        case "root-utf8": try fx.exec("UPDATE message SET thread_originator_guid=x'726f6f74' WHERE ROWID=80")
        case "part-native": try fx.exec("UPDATE message SET thread_originator_part=CAST('2:0:1' AS BLOB) WHERE ROWID=80")
        case "integer-part": try fx.exec("UPDATE message SET thread_originator_part=2 WHERE ROWID=80")
        case "real-part": try fx.exec("UPDATE message SET thread_originator_part=2.0 WHERE ROWID=80")
        case "part-utf8": try fx.exec("UPDATE message SET thread_originator_part=x'32' WHERE ROWID=80")
        default: try fx.exec("UPDATE message SET thread_originator_part=x'323a303a31' WHERE ROWID=80")
        }
        let malformedPage = try read()
        #expect(malformedPage.exitCode != nil)
        #expect(!malformedPage.stdout.contains("\"replies\""))
        try fx.exec("UPDATE chat_message_join SET chat_id=4 WHERE message_id=80")
        #expect(try read().exitCode == nil)
        try fx.exec("UPDATE chat_message_join SET chat_id=1 WHERE message_id=80; UPDATE message SET thread_originator_part='20' WHERE ROWID=80")
        #expect(try read().exitCode == nil)
    }

    @Test func threadReadRejectsMalformedLookaheadWhenFollowingTheCursor() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 79, guid: "valid", text: "first", chatRowid: 1, parentGUID: "root")
        try fx.insertReplyResult(rowid: 80, guid: "malformed", text: "private", chatRowid: 1, parentGUID: "root")
        try fx.exec("UPDATE message SET thread_originator_part=x'32' WHERE ROWID=80")
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2", "--limit", "1"]
        let deps = replyDependencies(fx)
        let first = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        let page = try payload(from: first.stdout)
        #expect((page["replies"] as? [[String: Any]])?.compactMap { $0["message_guid"] as? String } == ["valid"])
        let cursor = try #require(page["next_after_rowid"] as? Int)
        #expect(cursor == 79)
        let next = try captureCommand {
            try ReplyRead.parse(args + ["--after-rowid", String(cursor)]).run(dependencies: deps)
        }
        #expect(next.exitCode != nil)
        #expect(next.stdout.contains("invalid storage type"))
        #expect(!next.stdout.contains("private"))
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian], ["native", "utf8"])
    func threadReadRefusesBinaryRootAlias(encoding: ChatFixture.UTF16Encoding, storage: String) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]
        #expect(try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }.exitCode == nil)
        let alias = storage == "native" ? "CAST('root' AS BLOB)" : "x'726f6f74'"
        try fx.exec("INSERT INTO message(ROWID, guid) VALUES(90, \(alias))")
        let refused = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        #expect(refused.exitCode != nil)
        #expect(!refused.stdout.contains("\"replies\""))
    }

    @Test(arguments: ["chat", "attachment"], [
        (ChatFixture.UTF16Encoding.littleEndian, "native"), (.littleEndian, "utf8"), (.littleEndian, "integer"),
        (.bigEndian, "native"), (.bigEndian, "utf8"), (.bigEndian, "integer")
    ])
    func threadReadChecksChatAndFileAliases(table: String, variation: (ChatFixture.UTF16Encoding, String)) throws {
        let (encoding, storage) = variation
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "fixture", chatRowid: 1, parentGUID: "root")
        try fx.exec("""
            ALTER TABLE \(table) RENAME COLUMN guid TO original_guid;
            ALTER TABLE \(table) ADD COLUMN guid;
            UPDATE \(table) SET guid=original_guid;
            """)
        let chatGUID = table == "chat" ? "12" : "iMessage;+;chat999"
        if table == "chat" {
            try fx.exec("UPDATE chat SET guid='12' WHERE ROWID=1")
        } else {
            try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(900,'12'); INSERT INTO message_attachment_join VALUES(80,900)")
        }
        let args = ["--chat-guid", chatGUID, "--root-guid", "root", "--part-index", "2"]
        let deps = replyDependencies(fx)
        #expect(try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }.exitCode == nil)
        let alias: String
        switch storage {
        case "native": alias = "CAST('12' AS BLOB)"
        case "utf8": alias = "x'3132'"
        default: alias = "12"
        }
        try fx.exec("INSERT INTO \(table)(ROWID,guid) VALUES(901,\(alias))")
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        #expect(result.exitCode != nil)
        #expect(!result.stdout.contains("\"replies\""))
    }

    @Test(arguments: ["integer", "real", "overfull"])
    func threadReadChecksNumericRootAliasesOnUntypedColumns(_ scenario: String) throws {
        let fx = try ChatFixture()
        let key = scenario == "integer" ? "12" : "1.0"
        try fx.insertReplyTarget(rowid: 70, guid: key, chatRowid: 1)
        try fx.exec("""
            ALTER TABLE message RENAME COLUMN guid TO original_guid;
            ALTER TABLE message ADD COLUMN guid;
            UPDATE message SET guid=original_guid;
            CREATE INDEX message_guid_lookup ON message(guid);
            """)
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", key, "--part-index", "2"]
        #expect(try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }.exitCode == nil)
        if scenario == "overfull" {
            // Nearby REALs fall within the bounded search interval without spelling "1.0".
            try fx.exec("""
                WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<33)
                INSERT INTO message(ROWID, guid) SELECT 100+n, 1.0000000000005 FROM ids;
                """)
        } else {
            try fx.exec("INSERT INTO message(ROWID, guid) VALUES(90, \(key))")
        }
        let refused = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        #expect(refused.exitCode != nil)
        if scenario == "overfull" {
            #expect((refused.stderr + refused.stdout).contains("numeric candidate limit"))
        }
        #expect(!refused.stdout.contains("\"replies\""))
    }

    @Test(arguments: ["12", "1.0"])
    func threadReadRefusesNumericParentWithMatchingSpelling(_ key: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: key, chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "child", chatRowid: 1, parentGUID: key)
        try fx.exec("UPDATE message SET thread_originator_guid=\(key) WHERE ROWID=80")
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", key, "--part-index", "2"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        #expect(result.exitCode != nil)
        #expect(result.stdout.contains("invalid storage type"))
    }

    @Test(arguments: [false, true])
    func threadReadComparesNumericParentsUsingTheirStoredSpelling(exactSpelling: Bool) throws {
        let root = exactSpelling ? "1" : "01"
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: root, chatRowid: 1)
        try fx.exec("""
            ALTER TABLE message RENAME COLUMN thread_originator_guid TO original_parent;
            ALTER TABLE message ADD COLUMN thread_originator_guid NUMERIC;
            """)
        try fx.insertReplyResult(rowid: 80, guid: "neighbor", text: "elsewhere", chatRowid: 1, parentGUID: "1")
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", root, "--part-index", "2", "--limit", "1"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        if exactSpelling {
            #expect(result.exitCode != nil)
            #expect(result.stdout.contains("invalid storage type"))
            return
        }
        let page = try payload(from: result.stdout)
        #expect((page["replies"] as? [[String: Any]])?.isEmpty == true)
        #expect(page["next_after_rowid"] == nil)
    }

    @Test func threadReadRefusesAnExhaustedJoinBudgetEvenForOneReply() throws {
        let fx = try ChatFixture(utf16Encoding: .littleEndian)
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "reply", chatRowid: 1, parentGUID: "root")
        let dependencies = replyDependencies(fx)
        func page() throws -> ThreadReadPage {
            try dependencies.withReplyDatabase(book: AddressBook(), deadline: .millisecondsFromNow(5_000)) { db in
                try db.readReplyThread(chatGUID: "iMessage;+;chat999", rootGUID: "root", part: 2, after: 0, limit: 1)
            }
        }
        #expect(try page().replies.map(\.message_guid) == ["child"])
        // All added keys spell 999 in UTF-8, unrelated to the requested message.
        try fx.exec("""
            WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n<16385)
            INSERT INTO chat_message_join(chat_id,message_id) SELECT 3,x'393939' FROM seq
            """)
        #expect(throws: SQLiteReadTransaction.Failure.rowLimit) { try page() }
    }

    @Test func threadReadRejectsInvalidBoundsBeforeOpeningTheStore() throws {
        var deps = MessagesCommandDependencies.fixture()
        deps.replyDatabaseLocation = { _ in
            Issue.record("invalid page arguments opened the message store")
            throw AppleError.upstream("test store unavailable")
        }
        for (part, after, limit) in [(2, 0, 0), (2, 0, 101), (-1, 0, 1), (2, -1, 1), (Int(Int32.max) + 1, 0, 1)] {
            let result = try captureCommand {
                try ReplyRead.parse(["--chat-guid", "chat", "--root-guid", "root", "--part-index=\(part)",
                                     "--after-rowid=\(after)", "--limit=\(limit)"]).run(dependencies: deps)
            }
            #expect(result.exitCode != nil)
            #expect(result.stdout.contains("invalid reply thread page or part"))
        }
    }

    @Test func threadReadDistinguishesEmptyRootLinksAndOpaqueReplySuffixes() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "child", chatRowid: 1, parentGUID: "root")
        try fx.exec("UPDATE message SET thread_originator_part='2:\u{0301}' WHERE ROWID=80")
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]
        for (guid, part, isRoot) in [("NULL", "''", true), ("''", "NULL", true), ("''", "''", true),
                                     ("'parent'", "''", false), ("''", "'2'", false), ("x''", "NULL", false)] {
            try fx.exec("UPDATE message SET thread_originator_guid=\(guid), thread_originator_part=\(part) WHERE ROWID=70")
            let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
            if isRoot {
                let payload = try payload(from: result.stdout)
                #expect((payload["replies"] as? [[String: Any]])?.compactMap { $0["message_guid"] as? String } == ["child"])
            } else {
                #expect(result.exitCode != nil && !result.stdout.contains("\"replies\""))
            }
        }

        // The combining-mark suffix must also survive lookahead and continuation.
        try fx.exec("UPDATE message SET thread_originator_guid=NULL, thread_originator_part=NULL WHERE ROWID=70")
        try fx.insertReplyResult(rowid: 79, guid: "first", text: "first", chatRowid: 1, parentGUID: "root")
        let pageArgs = args + ["--limit", "1"]
        let first = try captureCommand { try ReplyRead.parse(pageArgs).run(dependencies: replyDependencies(fx)) }
        let firstPage = try payload(from: first.stdout)
        #expect(firstPage["next_after_rowid"] as? Int == 79)
        let next = try captureCommand {
            try ReplyRead.parse(pageArgs + ["--after-rowid", "79"]).run(dependencies: replyDependencies(fx))
        }
        let lastPage = try payload(from: next.stdout)
        #expect((lastPage["replies"] as? [[String: Any]])?.compactMap { $0["message_guid"] as? String } == ["child"])
        #expect(lastPage["next_after_rowid"] == nil)
    }

    @Test func threadReadDistinguishesMissingSelectorsFromAmbiguousOwnership() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        func read(chat: String, root: String) throws -> (stdout: String, stderr: String, exitCode: Int32?) {
            try captureCommand {
                try ReplyRead.parse(["--chat-guid", chat, "--root-guid", root, "--part-index", "2"])
                    .run(dependencies: replyDependencies(fx))
            }
        }
        for (chat, root) in [("missing-chat", "root"), ("iMessage;+;chat999", "missing-root")] {
            let result = try read(chat: chat, root: root)
            #expect(result.exitCode == AppleExit.notFound)
            #expect(try errorPayload(from: result.stdout)["type"] as? String == AppleErrorType.notFound)
        }
        try fx.exec("INSERT INTO message(ROWID,guid) VALUES(71, 'root')")
        let ambiguous = try read(chat: "iMessage;+;chat999", root: "root")
        #expect(ambiguous.exitCode == AppleExit.usage)
        #expect(try errorPayload(from: ambiguous.stdout)["type"] as? String == AppleErrorType.validation)
    }

    @Test func threadReadMatchesTheCallersExactChatGUIDBytes() throws {
        let fx = try ChatFixture()
        let stored = " caf\u{e9} "
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.exec("UPDATE chat SET guid='\(stored)' WHERE ROWID=1")
        func read(_ chat: String) throws -> (stdout: String, stderr: String, exitCode: Int32?) {
            try captureCommand {
                try ReplyRead.parse(["--chat-guid", chat, "--root-guid", "root", "--part-index", "2"])
                    .run(dependencies: replyDependencies(fx))
            }
        }
        let valid = try payload(from: read(stored).stdout)
        let guid = try #require(valid["chat_guid"] as? String)
        #expect(guid.utf8.elementsEqual(stored.utf8))
        for other in [" cafe\u{301} ", "caf\u{e9}"] {
            let result = try read(other)
            #expect(result.exitCode == AppleExit.notFound)
            #expect(!result.stdout.contains("\"replies\""))
        }
    }

    @Test func threadReadKeepsDifferentUTF8SpellingsSeparate() throws {
        let fx = try ChatFixture()
        let root = "caf\u{e9}"
        let other = "cafe\u{301}"
        try fx.insertReplyTarget(rowid: 70, guid: root, chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "wanted", text: "wanted", chatRowid: 1, parentGUID: root)
        try fx.insertReplyResult(rowid: 81, guid: other, text: "neighbor", chatRowid: 1, parentGUID: other)
        let result = try captureCommand {
            try ReplyRead.parse(["--chat-guid", "iMessage;+;chat999", "--root-guid", root, "--part-index", "2"])
                .run(dependencies: replyDependencies(fx))
        }
        let page = try payload(from: result.stdout)
        #expect((page["replies"] as? [[String: Any]])?.compactMap { $0["message_guid"] as? String } == ["wanted"])
    }

    @Test(arguments: [50, 100], [false, true])
    func threadReadPaginatesSparseIndexedHistory(pageSize: Int, hasFiles: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.exec("""
            CREATE INDEX origin_lookup ON message(thread_originator_guid);
            CREATE INDEX message_lookup ON message(guid);
            CREATE INDEX chat_membership ON chat_message_join(message_id,chat_id);
            CREATE INDEX file_lookup ON attachment(guid);
            CREATE INDEX message_files ON message_attachment_join(message_id);
            CREATE INDEX file_owners ON message_attachment_join(attachment_id);
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<30000)
            INSERT INTO message(ROWID,guid,thread_originator_guid,thread_originator_part)
            SELECT 1000+n, 'other-'||n, 'other-root-'||(n%100), '2' FROM ids;
            INSERT INTO chat_message_join SELECT 4,ROWID FROM message WHERE ROWID>1000;
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<=\(pageSize))
            INSERT INTO message(ROWID,guid,text,is_from_me,handle_id,service,date,error,thread_originator_guid,thread_originator_part)
            SELECT 40000+n,'reply-'||n,'fixture',1,1,'iMessage',n,0,'root','2' FROM ids;
            INSERT INTO chat_message_join SELECT 1,ROWID FROM message WHERE ROWID>40000;

            """)
        if hasFiles {
            try fx.exec("""
                INSERT INTO attachment(ROWID,guid) SELECT ROWID,'file-'||ROWID FROM message WHERE ROWID>40000;
                INSERT INTO message_attachment_join SELECT ROWID,ROWID FROM message WHERE ROWID>40000;
                """)
            for offset in 1...(pageSize + 1) {
                let id = Int64(40000 + offset)
                let range = NSRange(location: 0, length: 7)
                let body = commandNativeArchive("fixture", [(commandNativePartKey, NSNumber(value: 0), range),
                                                           (commandNativeFileKey, "file-\(id)", range)])
                try replaceReplyAttributedBody(path: fx.path, rowid: id, body: body)
            }
        }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2", "--limit", String(pageSize)]
        let deps = replyDependencies(fx)
        let first = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        let page = try payload(from: first.stdout)
        let replies = try #require(page["replies"] as? [[String: Any]])
        #expect(replies.count == pageSize)
        #expect(replies.last?["attachment_guids"] as? [String] == (hasFiles ? ["file-\(40000 + pageSize)"] : []))
        let cursor = try #require(page["next_after_rowid"] as? Int)
        #expect(cursor == 40000 + pageSize)
        let next = try captureCommand { try ReplyRead.parse(args + ["--after-rowid", String(cursor)]).run(dependencies: deps) }
        let rest = try payload(from: next.stdout)
        #expect((rest["replies"] as? [[String: Any]])?.compactMap { $0["message_guid"] as? String } == ["reply-\(pageSize + 1)"])
        #expect(rest["next_after_rowid"] == nil)
    }

    @Test(arguments: ["neighbor-display", "handle-rowid", "handle-address"])
    func threadReadIgnoresUnusedSenderMetadata(_ scenario: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "incoming", text: "reply", chatRowid: 1, parentGUID: "root", isFromMe: 0)
        try fx.exec("""
            INSERT INTO handle(ROWID,id,service) VALUES(99,'sender@example.org','iMessage');
            INSERT INTO chat_handle_join(chat_id,handle_id) VALUES(4,99);
            UPDATE chat SET display_name=CAST(x'80' AS TEXT) WHERE ROWID=4;
            UPDATE message SET handle_id=99 WHERE ROWID=80;
            """)
        if scenario == "handle-rowid" {
            try fx.exec("UPDATE message SET handle_id=CAST(x'80' AS TEXT) WHERE ROWID=80")
        } else if scenario == "handle-address" {
            try fx.exec("UPDATE handle SET id=CAST(x'80' AS TEXT) WHERE ROWID=99")
        }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        let page = try payload(from: result.stdout)
        let replies = try #require(page["replies"] as? [[String: Any]])
        #expect(replies.count == 1)
        #expect(replies.first?["body"] as? String == "reply")
        #expect(replies.first?["is_from_me"] as? Bool == false)
    }

    @Test func threadReadUsesOnlyThreadColumnsAndVerifiedFileEdges() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "file", chatRowid: 1, parentGUID: "root", isFromMe: 0)
        try fx.exec("""
            DROP TABLE chat_handle_join;
            DROP TABLE handle;
            UPDATE chat SET display_name=CAST(x'80' AS TEXT), chat_identifier=CAST(x'81' AS TEXT) WHERE ROWID=1;
            UPDATE message SET handle_id=CAST(x'82' AS TEXT), service=zeroblob(16777217) WHERE ROWID=80;
            INSERT INTO attachment(ROWID,guid,transfer_name,filename) VALUES(900,'file',CAST(x'84' AS TEXT),CAST(x'85' AS TEXT));
            INSERT INTO message_attachment_join VALUES(80,900);
            """)
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        let page = try payload(from: result.stdout)
        let child = try #require((page["replies"] as? [[String: Any]])?.first)
        #expect(child["message_guid"] as? String == "child")
        #expect(child["join_only_attachment_guids"] as? [String] == ["file"])
    }

    @Test(arguments: [Int64(78), 80], [false, true])
    func threadReadExcludesNonmatchingUTF16LEPrefixBeforePaging(neighborID: Int64, storedAsText: Bool) throws {
        let fx = try ChatFixture(utf16Encoding: .littleEndian)
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 79, guid: "wanted", text: "wanted", chatRowid: 1, parentGUID: "root")
        try fx.insertReplyResult(rowid: neighborID, guid: "neighbor", text: "elsewhere", chatRowid: 1, parentGUID: "root")
        let stored = storedAsText ? "CAST(x'32003a01' AS TEXT)" : "x'32003a01'"
        try fx.exec("UPDATE message SET thread_originator_part=\(stored) WHERE ROWID=\(neighborID)")
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2", "--limit", "1"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        let page = try payload(from: result.stdout)
        #expect((page["replies"] as? [[String: Any]])?.compactMap { $0["message_guid"] as? String } == ["wanted"])
        #expect(page["next_after_rowid"] == nil)
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian],
          ["message-id", "chat-id", "competing-chat", "file-message", "file-owner"])
    func threadReadDetectsUTF8DecimalBlobEdgesInUTF16Stores(encoding: ChatFixture.UTF16Encoding, scenario: String) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "private reply", chatRowid: 1, parentGUID: "root")
        try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(900,'test-file'); INSERT INTO message_attachment_join VALUES(80,900)")
        switch scenario {
        case "message-id": try fx.exec("UPDATE chat_message_join SET message_id=x'3830' WHERE message_id=80")
        case "chat-id": try fx.exec("UPDATE chat_message_join SET chat_id=x'31' WHERE message_id=80")
        case "competing-chat": try fx.exec("INSERT INTO chat_message_join VALUES(4,x'3830')")
        case "file-message": try fx.exec("UPDATE message_attachment_join SET message_id=x'3830' WHERE message_id=80")
        default: try fx.exec("INSERT INTO message_attachment_join VALUES(5,x'393030')")
        }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        #expect(result.exitCode != nil)
        #expect(!result.stdout.contains("private reply"))
        #expect(!result.stdout.contains("\"replies\""))
    }

    @Test(arguments: [ChatFixture.UTF16Encoding?.none, .littleEndian, .bigEndian],
          ["padded-message", "signed-file", "space-prefix", "different-id"])
    func threadReadChecksAlternateDecimalBlobJoinKeys(encoding: ChatFixture.UTF16Encoding?, scenario: String) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "child body", chatRowid: 1, parentGUID: "root")
        try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(900,'file'); INSERT INTO message_attachment_join VALUES(80,900)")
        switch scenario {
        case "padded-message": try fx.exec("INSERT INTO chat_message_join VALUES(4,x'303830')") // 080
        case "signed-file": try fx.exec("INSERT INTO message_attachment_join VALUES(4,x'2b30393030')") // +0900
        case "space-prefix": try fx.exec("INSERT INTO message_attachment_join VALUES(x'092030383078',9001)") // TAB SPACE 080x
        default: try fx.exec("INSERT INTO chat_message_join VALUES(4,x'303831')") // 081
        }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        if scenario == "different-id" {
            let page = try payload(from: result.stdout)
            #expect((page["replies"] as? [[String: Any]])?.first?["message_guid"] as? String == "child")
        } else {
            #expect(result.exitCode != nil)
            #expect(!result.stdout.contains("child body"))
        }
    }

    @Test func threadReadPreservesPartOrderAndRangesWithManyNativeIndices() throws {
        let indices = Array((0..<128).reversed())
        let text = String(repeating: "x", count: 2 * indices.count)
        let attributes = (indices + indices).enumerated().map { offset, index in
            (commandNativePartKey, NSNumber(value: index), NSRange(location: offset, length: 1))
        }
        let archive = commandNativeArchive(text, attributes)
        let parts = try #require(NativeMessageParts.decode(archive, requireExactText: true).nativeParts)
        #expect(parts.map(\.index) == indices)
        for (offset, part) in parts.enumerated() {
            #expect(part.utf16Ranges.map(\.location) == [offset, offset + indices.count])
            #expect(part.utf16Ranges.map(\.length) == [1, 1])
        }
    }

    @Test(arguments: ["missing", "null", "dangling", "zero", "two-other-chats", "valid-neighbor"])
    func threadReadDistinguishesMissingOwnershipFromAnUnrelatedChat(scenario: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "valid", text: "first", chatRowid: 1, parentGUID: "root")
        try fx.insertReplyResult(rowid: 81, guid: "candidate", text: "unverified body", chatRowid: 4, parentGUID: "root")
        switch scenario {
        case "missing": try fx.exec("DELETE FROM chat_message_join WHERE message_id=81")
        case "null": try fx.exec("UPDATE chat_message_join SET chat_id=NULL WHERE message_id=81")
        case "dangling": try fx.exec("UPDATE chat_message_join SET chat_id=9999 WHERE message_id=81")
        case "zero": try fx.exec("UPDATE chat_message_join SET chat_id=0 WHERE message_id=81")
        case "two-other-chats": try fx.exec("INSERT INTO chat_message_join VALUES(3,81)")
        default: break
        }
        let deps = replyDependencies(fx)
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2", "--limit", "1"]
        let first = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        let page = try payload(from: first.stdout)
        #expect((page["replies"] as? [[String: Any]])?.first?["message_guid"] as? String == "valid")
        let next = try captureCommand { try ReplyRead.parse(args + ["--after-rowid", "80"]).run(dependencies: deps) }
        if scenario == "valid-neighbor" {
            #expect(page["next_after_rowid"] == nil)
            let end = try payload(from: next.stdout)
            #expect((end["replies"] as? [[String: Any]])?.isEmpty == true)
        } else {
            #expect(page["next_after_rowid"] as? Int == 80)
            #expect(next.exitCode != nil)
            #expect(!next.stdout.contains("\"replies\""))
        }
        #expect(!next.stdout.contains("unverified body"))
    }

    @Test func threadReadSkipsFullBatchesFromNeighboringChatsBeforeReturningACursor() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.exec("""
            WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<75)
            INSERT INTO message(ROWID,guid,thread_originator_guid,thread_originator_part)
            SELECT 100+n,'neighbor-'||n,'root','2' FROM ids;
            INSERT INTO chat_message_join SELECT 4,ROWID FROM message WHERE ROWID>100;
            """)
        try fx.insertReplyResult(rowid: 200, guid: "first", text: "first", chatRowid: 1, parentGUID: "root")
        try fx.insertReplyResult(rowid: 201, guid: "second", text: "second", chatRowid: 1, parentGUID: "root")
        let deps = replyDependencies(fx)
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2", "--limit", "1"]
        let first = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        let page = try payload(from: first.stdout)
        #expect((page["replies"] as? [[String: Any]])?.first?["message_guid"] as? String == "first")
        #expect(page["next_after_rowid"] as? Int == 200)
        let second = try captureCommand { try ReplyRead.parse(args + ["--after-rowid", "200"]).run(dependencies: deps) }
        let end = try payload(from: second.stdout)
        #expect((end["replies"] as? [[String: Any]])?.first?["message_guid"] as? String == "second")
        #expect(end["next_after_rowid"] == nil)
    }

    @Test func threadReadsNeutralizeTerminalControlsOnlyInText() throws {
        let fx = try ChatFixture()
        let label = "fixture\u{1B}[31m"
        let multiline = label + "\niMessage;+;fabricated\nReply imposter\r\nContinue with --after-rowid 999"
        try fx.insertReplyTarget(rowid: 70, guid: "test-root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "test-reply", text: multiline, chatRowid: 1, parentGUID: "test-root")
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        let args = ["--chat-guid", "iMessage;+;chat999", "--root-guid", "test-root", "--part-index", "2"]
        let text = try captureStdout { try ReplyRead.parse(args + ["--text"]).run(dependencies: deps) }
        #expect(text.contains("fixture^[[31m") && !text.contains("\u{1B}"))
        #expect(text.contains("\n    Reply imposter\n    Continue with --after-rowid 999"))
        let output = try captureStdout { try ReplyRead.parse(args).run(dependencies: deps) }
        let page = try payload(from: output)
        #expect((page["replies"] as? [[String: Any]])?.first?["body"] as? String == multiline)
    }

    @Test(arguments: [false, true])
    func readExactThreadReturnsOnlySelectedChatRootAndPart(group: Bool) throws {
        let fx = try ChatFixture()
        let chat: Int64 = group ? 1 : 3
        let guid = group ? "iMessage;+;chat999" : "iMessage;-;+12125550100"
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: chat)
        for (id, value, conversation, parent, part) in [
            (Int64(80), "first", chat, "root", "2:0:1"), (81, "second", chat, "root", "2"),
            (82, "different-part", chat, "root", "20"), (83, "different-chat", Int64(4), "root", "2"),
            (84, "different-root", chat, "another", "2")
        ] {
            try fx.insertReplyResult(rowid: id, guid: value, text: value, chatRowid: conversation,
                                     parentGUID: parent, parentPart: part)
        }
        let deps = replyDependencies(fx) { _ in Issue.record("read attempted to launch a worker"); return .timedOut }
        let args = ["--chat-guid", guid, "--root-guid", "root", "--part-index", "2", "--limit", "1"]
        let first = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        #expect(first.exitCode == nil, Comment(rawValue: first.stdout))
        let page = try payload(from: first.stdout)
        #expect((page["root"] as? [String: Any])?["body"] as? String == "target")
        #expect((page["replies"] as? [[String: Any]])?.compactMap { $0["body"] as? String } == ["first"])
        #expect(page["next_after_rowid"] as? Int == 80)
        let second = try captureCommand { try ReplyRead.parse(args + ["--after-rowid","80"]).run(dependencies: deps) }
        #expect(second.exitCode == nil)
        let rest = try payload(from: second.stdout)
        #expect((rest["replies"] as? [[String: Any]])?.compactMap { $0["body"] as? String } == ["second"])
        #expect(rest["next_after_rowid"] == nil)
        try fx.exec("INSERT INTO chat_message_join VALUES (4, 80)")
        let shared = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
        #expect(shared.exitCode != nil)
        #expect(!shared.stdout.contains("\"body\""))
    }

    @Test(arguments: ["valid", "wrong-root", "wrong-child", "extra-root-edge", "neighbor-file", "absent-archive", "unsupported-archive", "extra-child-edge", "missing-child-edge", "text-edge", "dangling", "shared", "duplicate-guid", "multiple-root-parts", "multiple-reply-parts"])
    func threadReadProvesRootAndReplyAttachmentMembership(_ scenario: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "child", text: "reply", chatRowid: 1, parentGUID: "root")
        let rootText = "apple-cli-test target"
        let range = commandReactionRange(rootText, "target")
        let fileRange = scenario == "neighbor-file" ? commandReactionRange(rootText, "apple-cli-test ") : range
        var rootAttributes: [(NSAttributedString.Key, Any, NSRange)] = [(commandNativePartKey, NSNumber(value: 2), range)]
        if scenario == "neighbor-file" {
            rootAttributes.append((commandNativePartKey, NSNumber(value: 1), fileRange))
        }
        if scenario != "extra-root-edge" {
            rootAttributes.append((commandNativeFileKey, scenario == "wrong-root" ? "child-file" : "root-file", fileRange))
        }
        if scenario == "multiple-root-parts" {
            let other = commandReactionRange(rootText, "apple-cli-test ")
            rootAttributes += [(commandNativePartKey, NSNumber(value: 1), other), (commandNativeFileKey, "root-file", other)]
        }
        let rootBody = commandNativeArchive(rootText, rootAttributes)
        try replaceReplyAttributedBody(path: fx.path, rowid: 70, body: rootBody)
        let childRange = NSRange(location: 0, length: 5)
        let childBody = commandNativeArchive("reply", [
            (commandNativePartKey, NSNumber(value: 0), childRange),
            (commandNativeFileKey, scenario == "wrong-child" ? "root-file" : "child-file", childRange),
        ])
        try replaceReplyAttributedBody(path: fx.path, rowid: 80, body: childBody)
        try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(900,'root-file'),(901,'child-file')")
        try fx.exec("ALTER TABLE message_attachment_join RENAME TO old_join; CREATE TABLE message_attachment_join(message_id, attachment_id); INSERT INTO message_attachment_join SELECT * FROM old_join")
        try fx.exec("INSERT INTO message_attachment_join VALUES(70,900)")
        if scenario == "valid" {
            try fx.exec("UPDATE message SET text=NULL WHERE ROWID=80")
        } else if scenario == "neighbor-file" {
            try fx.exec("UPDATE message SET text='stored reply' WHERE ROWID=80")
        }
        switch scenario {
        case "absent-archive":
            try fx.exec("UPDATE message SET attributedBody=NULL, text=NULL WHERE ROWID=80; INSERT INTO message_attachment_join VALUES(80,901)")
        case "multiple-reply-parts":
            let archive = commandNativeArchive("reply", [
                (commandNativePartKey, NSNumber(value: 0), NSRange(location: 0, length: 2)),
                (commandNativePartKey, NSNumber(value: 1), NSRange(location: 2, length: 3)),
                (commandNativeFileKey, "child-file", childRange)
            ])
            try replaceReplyAttributedBody(path: fx.path, rowid: 80, body: archive)
            try fx.exec("INSERT INTO message_attachment_join VALUES(80,901)")
        case "unsupported-archive":
            let conflicted = commandNativeArchive("reply", [
                (commandNativePartKey, NSNumber(value: 0), childRange),
                (commandNativeFileKey, "root-file", childRange),
                (NSAttributedString.Key("metadata"), ["one", "two"] as NSArray, childRange)
            ])
            try replaceReplyAttributedBody(path: fx.path, rowid: 80, body: conflicted)
            try fx.exec("INSERT INTO message_attachment_join VALUES(80,901)")
        case "missing-child-edge": break
        case "extra-child-edge": try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(902,'extra-child-file'); INSERT INTO message_attachment_join VALUES(80,901),(80,902)")
        case "text-edge": try fx.exec("INSERT INTO message_attachment_join VALUES('80',901)")
        case "dangling": try fx.exec("INSERT INTO message_attachment_join VALUES(80,999)")
        case "shared": try fx.exec("INSERT INTO message_attachment_join VALUES(80,901),(5,901)")
        case "duplicate-guid": try fx.exec("INSERT INTO message_attachment_join VALUES(80,901); INSERT INTO attachment(ROWID,guid) VALUES(902,'child-file')")
        default: try fx.exec("INSERT INTO message_attachment_join VALUES(80,901)")
        }
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        let result = try captureCommand {
            try ReplyRead.parse(["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]).run(dependencies: deps)
        }
        if ["valid", "absent-archive", "neighbor-file"].contains(scenario) {
            if scenario == "neighbor-file" {
                try fx.exec("UPDATE attachment SET filename='~/reply-probe.txt' WHERE ROWID IN (900,901)")
                var db = try ChatDB(path: fx.path, book: AddressBook(contacts: [:]), copyToTemp: false,
                                    homeDirectoryForTilde: fx.homePath)
                var probes = 0
                db.beforeAttachmentPathProbe = { probes += 1 }
                _ = try db.readReplyThread(chatGUID: "iMessage;+;chat999", rootGUID: "root", part: 2, after: 0, limit: 10)
                #expect(probes == 0)
                _ = try db.exactGet(chat: .rowid(1), message: .rowid(70))
                #expect(probes == 1)
            }
            let page = try payload(from: result.stdout)
            let expectedRootFiles = scenario == "neighbor-file" ? [] : ["root-file"]
            #expect((page["root"] as? [String: Any])?["attachment_guids"] as? [String] == expectedRootFiles)
            let child = try #require((page["replies"] as? [[String: Any]])?.first)
            let expectedBody = ["valid": "reply", "neighbor-file": "stored reply", "absent-archive": ""]
            #expect(child["body"] as? String == expectedBody[scenario])
            #expect(child["attachment_guids"] as? [String] == (scenario == "absent-archive" ? [] : ["child-file"]))
            #expect(child["join_only_attachment_guids"] as? [String] == (scenario == "absent-archive" ? ["child-file"] : nil))
        } else {
            #expect(result.exitCode != nil && !result.stdout.contains("\"attachment_guids\""))
        }
    }

    @Test func threadReadRefusesWrongChatBeforeExaminingRootFiles() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 3)
        try fx.exec("INSERT INTO message_attachment_join VALUES(70,999)")
        let result = try captureCommand {
            try ReplyRead.parse(["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"])
                .run(dependencies: replyDependencies(fx))
        }
        #expect(result.exitCode != nil)
        #expect(result.stdout.contains("must belong to exactly one conversation"))
        #expect(!result.stdout.contains("attachment"))
    }

    @Test(arguments: [0, 2])
    func threadReadAssemblesOnlyTheChosenPartsDisjointRanges(index: Int) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let text = "aaa BBB ccc"
        let archive = commandNativeArchive(text, [
            (commandNativePartKey, NSNumber(value: index), commandReactionRange(text, "aaa")),
            (commandNativePartKey, NSNumber(value: 1), commandReactionRange(text, " BBB ")),
            (commandNativePartKey, NSNumber(value: index), commandReactionRange(text, "ccc"))
        ])
        try replaceReplyAttributedBody(path: fx.path, rowid: 70, body: archive)
        try fx.exec("UPDATE message SET thread_originator_part='\(index):0' WHERE ROWID=71")
        let args = ["--chat-guid", "iMessage;-;+12125550100", "--root-guid", "reply-root", "--part-index", String(index)]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        let page = try payload(from: result.stdout)
        #expect(result.exitCode == nil)
        #expect((page["root"] as? [String: Any])?["body"] as? String == "aaaccc")
        #expect((page["replies"] as? [[String: Any]])?.first?["message_guid"] as? String == "reply-selected")
    }

    @Test func threadReadRefusesIndexZeroSharedWithUnindexedText() throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let root = "visible unindexed"
        let archive = commandNativeArchive(root, [(commandNativePartKey, NSNumber(value: 0), commandReactionRange(root, "visible"))])
        try replaceReplyAttributedBody(path: fx.path, rowid: 70, body: archive)
        try fx.exec("UPDATE message SET thread_originator_part='0:0' WHERE ROWID=71")
        let args = ["--chat-guid", "iMessage;-;+12125550100", "--root-guid", "reply-root", "--part-index", "0"]
        let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: replyDependencies(fx)) }
        #expect(result.exitCode != nil)
        #expect(result.stdout.contains("root part could not be identified"))
        #expect(!result.stdout.contains("visible") && !result.stdout.contains("reply-selected"))
    }

    @Test func fullThreadPageSharesSchemaChecksOnWideMessageTables() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        for (table, count) in [("message", 95), ("attachment", 45)] {
            try fx.exec((0..<count).map { "ALTER TABLE \(table) ADD COLUMN fixture_extra_\($0) TEXT" }.joined(separator: ";"))
        }
        for id in Int64(100)..<200 {
            try fx.insertReplyResult(rowid: id, guid: "reply-\(id)", text: "short", chatRowid: 1, parentGUID: "root")
        }
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        let result = try captureCommand {
            try ReplyRead.parse(["--chat-guid", "iMessage;+;chat999", "--root-guid", "root",
                                 "--part-index", "2", "--limit", "100"]).run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let page = try payload(from: result.stdout)
        #expect((page["replies"] as? [[String: Any]])?.compactMap { $0["message_rowid"] as? Int } == Array(100..<200))
        #expect(page["next_after_rowid"] == nil)
    }

    @Test(arguments: ["chat_id", "message_id", "max-rowid-real-edge", "root-author", "reply-author"])
    func exactThreadReadRefusesMalformedRows(_ scenario: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "reply", text: "child", chatRowid: 1, parentGUID: "root", parentPart: "2")
        switch scenario {
        case "chat_id": try fx.exec("UPDATE chat_message_join SET chat_id=x'31' WHERE message_id=80")
        case "message_id": try fx.exec("UPDATE chat_message_join SET message_id=x'3830' WHERE message_id=80")
        case "max-rowid-real-edge":
            try fx.exec("UPDATE message SET ROWID=9223372036854775807 WHERE ROWID=80; UPDATE chat_message_join SET message_id=1e100 WHERE message_id=80")
        case "root-author": try fx.exec("UPDATE message SET is_from_me=2 WHERE ROWID=70")
        default: try fx.exec("UPDATE message SET is_from_me=x'31' WHERE ROWID=80")
        }
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        let result = try captureCommand {
            try ReplyRead.parse(["--chat-guid", "iMessage;+;chat999", "--root-guid", "root", "--part-index", "2"]).run(dependencies: deps)
        }
        #expect(result.exitCode != nil)
        #expect(!result.stdout.contains("\"body\""))
    }

    @Test
    func threadReadSeparatesIdenticalBodiesInMatchingGroupsAndNeighboringThreads() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "first-root", chatRowid: 1)
        try fx.exec("""
            UPDATE chat SET display_name = 'Test Group' WHERE ROWID = 4;
            INSERT INTO chat_handle_join SELECT 4, handle_id FROM chat_handle_join WHERE chat_id = 1;
            """)
        for (id, root, chat) in [(71, "neighbor-root", 1), (72, "other-group-root", 4)] {
            try fx.exec("""
                INSERT INTO message(ROWID, guid, text, attributedBody, is_from_me, service)
                SELECT \(id), '\(root)', text, attributedBody, is_from_me, service FROM message WHERE ROWID = 70;
                INSERT INTO chat_message_join VALUES (\(chat), \(id));
                """)
        }
        let cases: [(String, Int64, String, String)] = [
            ("iMessage;+;chat999", 1, "first-root", "first-reply"),
            ("iMessage;+;chat999", 1, "neighbor-root", "neighbor-reply"),
            ("iMessage;+;chat888", 4, "other-group-root", "other-group-reply")
        ]
        for (i, entry) in cases.enumerated() {
            try fx.insertReplyResult(rowid: Int64(90 + i), guid: entry.3,
                                     text: "same reply", chatRowid: entry.1, parentGUID: entry.2, parentPart: "2")
        }
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        for (chat, _, root, expected) in cases {
            let args = ["--chat-guid", chat, "--root-guid", root, "--part-index", "2"]
            let result = try captureCommand { try ReplyRead.parse(args).run(dependencies: deps) }
            let data = try payload(from: result.stdout)
            #expect(data["chat_guid"] as? String == chat)
            #expect((data["root"] as? [String: Any])?["message_guid"] as? String == root)
            #expect((data["replies"] as? [[String: Any]])?.compactMap { $0["message_guid"] as? String } == [expected])
        }
        let crossed = ["--chat-guid", cases[2].0, "--root-guid", cases[0].2, "--part-index", "2"]
        let denied = try captureCommand { try ReplyRead.parse(crossed).run(dependencies: deps) }
        #expect(denied.exitCode != nil)
        #expect(!denied.stdout.contains("same reply"))
    }

    @Test func findContactUsesInjectedAddressBook() throws {
        let command = try FindContact.parse(["Alice"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(
                book: AddressBook(contacts: [
                    "12125550100": "Alice Example",
                ])
            ))
        }

        let data = try payload(from: output)
        #expect(data["count"] as? Int == 1)
        let contacts = try #require(data["contacts"] as? [[String: Any]])
        let first = try #require(contacts.first)
        #expect(first["name"] as? String == "Alice Example")
    }

    @Test func recentUsesInjectedChatDB() throws {
        let command = try Recent.parse(["--hours", "24", "--limit", "3"])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["count"] as? Int == 3)
        let messages = try #require(data["messages"] as? [[String: Any]])
        #expect(messages.map { $0["rowid"] as? Int } == [1, 2, 3])
    }

    @Test func recentHandleFilterUsesInjectedLookup() throws {
        let command = try Recent.parse(["--handle", "+1 (212) 555-0101", "--hours", "24"])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["resolved_handle_rowids"] as? [Int] == [2])
        let messages = try #require(data["messages"] as? [[String: Any]])
        #expect(messages.map { $0["rowid"] as? Int } == [4])
    }

    @Test func recentAmbiguousContactReturnsRankedCandidates() throws {
        let path = chat.path
        let homePath = chat.homePath
        let book = AddressBook(contacts: [
            "12125550100": "Alice Example",
            "12125550101": "Alice Example",
        ])
        let command = try Recent.parse(["--contact", "Alice"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(book: book, makeChatDB: { _ in
                try ChatDB(path: path, book: book, copyToTemp: false, homeDirectoryForTilde: homePath)
            }))
        }

        let data = try payload(from: output)
        #expect(data["ambiguous"] as? Bool == true)
        #expect(data["count"] as? Int == 0)
    }

    /// ORACLE-PARITY BRANCH (`get_recent_messages`). A single fuzzy `--contact` match resolves
    /// through the contact's HANDLE, and the handle decides the lookup: a phone goes to the
    /// phone-format expansion, an email to an exact-id lookup. Covered as a pair because the two
    /// branches are one `contains("@")` apart and only the pair proves which one ran.
    @Test func recentSingleFuzzyContactResolvesAPhoneHandle() throws {
        let path = chat.path
        let homePath = chat.homePath
        let book = AddressBook(contacts: ["12125550100": "Alice Example"])
        let command = try Recent.parse(["--contact", "Alice", "--hours", "24"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(book: book, makeChatDB: { _ in
                try ChatDB(path: path, book: book, copyToTemp: false, homeDirectoryForTilde: homePath)
            }))
        }

        let data = try payload(from: output)
        #expect(data["ambiguous"] as? Bool == false)
        #expect(data["contact"] as? String == "Alice")
        // handle ROWID 1 is `+12125550100` in the fixture; the phone branch expands formats.
        #expect(data["resolved_handle_rowids"] as? [Int] == [1])
        #expect((data["count"] as? Int ?? 0) > 0)
    }

    @Test func recentSingleFuzzyContactResolvesAnEmailHandle() throws {
        let dbPath = try emailHandleChatDBPath()
        let homePath = try scratch.directory().path
        let book = AddressBook(contacts: ["carol@example.com": "Carol Example"])
        let command = try Recent.parse(["--contact", "Carol", "--hours", "24"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(book: book, makeChatDB: { _ in
                try ChatDB(path: dbPath, book: book, copyToTemp: false,
                           homeDirectoryForTilde: homePath)
            }))
        }

        let data = try payload(from: output)
        // The email branch is the ONLY one that can find this row: the phone branch normalizes
        // `carol@example.com` to an empty digit string and returns no rowids at all.
        #expect(data["resolved_handle_rowids"] as? [Int] == [7])
        let messages = try #require(data["messages"] as? [[String: Any]])
        #expect(messages.map { $0["rowid"] as? Int } == [70])
    }

    /// The no-match `--contact` branch returns a 0-count envelope with an explanatory note — NOT
    /// an error, and NOT an unfiltered message list. The filter was requested and matched nobody.
    @Test func recentUnmatchedContactEmitsNoteWithoutMessages() throws {
        let command = try Recent.parse(["--contact", "Zzyzx Qqqqq", "--hours", "24"])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["ambiguous"] as? Bool == false)
        #expect(data["count"] as? Int == 0)
        #expect(data["resolved_handle_rowids"] == nil)
        #expect(data["note"] as? String == "No contacts found matching 'Zzyzx Qqqqq'.")
        #expect((data["messages"] as? [[String: Any]])?.isEmpty == true)
    }

    /// PARITY PIN. `recent` opens chat.db EAGERLY, before any contact-filter branch can return.
    /// A lazy open would let an unmatched or ambiguous `--contact` exit 0 on a machine where the
    /// database is unreadable, hiding the access failure behind a successful-looking envelope —
    /// the opposite of what every other read command reports on the same machine.
    @Test func recentSurfacesDatabaseFailureBeforeContactFilterBranches() throws {
        let unmatched = try captureCommand {
            let command = try Recent.parse(["--contact", "Nobody"])
            try command.run(dependencies: .fixture())
        }
        #expect(unmatched.exitCode == AppleExit.upstream)
        #expect(try errorPayload(from: unmatched.stdout)["type"] as? String == AppleErrorType.upstream)

        let ambiguous = try captureCommand {
            let command = try Recent.parse(["--contact", "Alice"])
            try command.run(dependencies: .fixture(book: AddressBook(contacts: [
                "12125550100": "Alice Able",
                "12125550101": "Alice Baker",
            ])))
        }
        #expect(ambiguous.exitCode == AppleExit.upstream)
        #expect(try errorPayload(from: ambiguous.stdout)["type"] as? String == AppleErrorType.upstream)
    }

    @Test func sendDryRunDoesNotInvokeSender() throws {
        let command = try Send_.parse(["--dry-run", "+1 (212) 555-0100", "--message", "synthetic hello"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("dry-run must not invoke sender")
                return .sent(nil)
            }))
        }

        let data = try payload(from: output)
        #expect(data["executed"] as? Bool == false)
        #expect(data["dry_run"] as? Bool == true)
        #expect(data["resolved_handle"] as? String == "12125550100")
    }

    @Test func sendExecuteUsesInjectedSender() throws {
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.handle == "12125550100")
                #expect(request.message == "synthetic hello")
                #expect(request.groupChat == false)
                // The default service, and no attachments, reach the sender as such.
                #expect(request.service == .auto)
                #expect(request.files.isEmpty)
                return .sent("iMessage")
            }))
        }

        let envelope = try successEnvelope(from: output)
        // Unsandboxed writes stay byte-identical to the pre-v2 envelope: the key is OMITTED,
        // never emitted as `false`.
        #expect(envelope["sandbox"] == nil)
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["executed"] as? Bool == true)
        #expect(data["dry_run"] as? Bool == false)
        #expect(data["service_used"] as? String == "iMessage")
    }

    @Test func sendGroupExecuteUsesInjectedSender() throws {
        let command = try Send_.parse(["--group", "iMessage;+;chat-example", "--message", "synthetic group hello"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.handle == "iMessage;+;chat-example")
                #expect(request.message == "synthetic group hello")
                #expect(request.groupChat == true)
                return .sent(nil)
            }))
        }

        let data = try payload(from: output)
        #expect(data["group_chat"] as? Bool == true)
        #expect(data["executed"] as? Bool == true)
    }

    @Test func sendAmbiguousContactDoesNotInvokeSender() throws {
        let command = try Send_.parse(["Alice", "--message", "synthetic hello"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(
                book: AddressBook(contacts: [
                    "12125550100": "Alice Able",
                    "12125550101": "Alice Baker",
                ]),
                performSend: { _ in
                    Issue.record("ambiguous contact must not invoke sender")
                    return .sent(nil)
                }
            ))
        }

        let data = try payload(from: output)
        #expect(data["ambiguous"] as? Bool == true)
        #expect(data["executed"] as? Bool == false)
    }

    // MARK: - Sandbox (write-model v2 opt-in policy mode)

    /// FAIL-CLOSED PIN. Inside the sandbox an empty allowlist matches nothing, so every recipient
    /// is refused rather than every recipient allowed — the worst possible default on a surface
    /// that reaches a real human. The refusal is a `validation_error` at exit 64 carrying
    /// `error.sandbox: true`, so a caller can tell a sandbox refusal from an ordinary bad argument.
    @Test(arguments: [[], ["merchant12125550100"]])
    func sandboxRefusesRecipientOutsideAllowlistAndNeverSends(_ allowed: [String]) throws {
        let command = try Send_.parse(["--test-mode", "+1 (212) 555-0100", "--message", "synthetic hello"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("a sandbox-refused recipient must not invoke sender")
                return .sent(nil)
            }, allowedRecipients: allowed))
        }

        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.validation)
        #expect(error["sandbox"] as? Bool == true)
        #expect((error["message"] as? String)?.hasPrefix("refusing send:") == true)
    }

    /// ORDERING PIN. The allowlist runs BEFORE the dry-run preview branch, so a preview refuses
    /// exactly what an execute would. A preview that reported "would send" for a recipient the
    /// execute path rejects is a lie, and on a send surface it is the lie most likely to be acted
    /// on.
    @Test func sandboxRefusalPrecedesDryRunPreview() throws {
        let command = try Send_.parse(["--dry-run", "--test-mode", "+1 (212) 555-0100",
                                       "--message", "synthetic hello"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(allowedRecipients: []))
        }

        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["sandbox"] as? Bool == true)
        // The preview envelope must NOT have been emitted before the refusal.
        #expect(!result.stdout.contains("would send"))
        #expect(!result.stdout.contains("dry_run"))
    }

    /// Sandboxed group send is refused even when the operator's own number IS on the allowlist:
    /// AGENTS.md makes group send operator-verify-only because a group has no self-addressed
    /// shape (HUMAN-DECISIONS.md D4).
    @Test func sandboxRefusesGroupChatEvenWithAnAllowlistEntry() throws {
        let command = try Send_.parse(["--test-mode", "--group", "iMessage;+;chat-example",
                                       "--message", "synthetic group hello"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("sandboxed group send must not invoke sender")
                return .sent(nil)
            }, allowedRecipients: ["+1 (212) 555-0100"]))
        }

        #expect(result.exitCode == AppleExit.usage)
        #expect(try errorPayload(from: result.stdout)["sandbox"] as? Bool == true)
    }

    /// REGRESSION PIN for the escape the "a chat id never matches a phone entry" argument missed.
    /// `Send.resolve` keeps a group id verbatim, `normalizeForAllowlist` strips it to digits on
    /// BOTH sides, and `phonesEquivalent` short-circuits on two equal strings before it checks
    /// they are digits — so an operator who pasted the chat id into the allowlist used to get a
    /// sandboxed group send delivered to real people. The refusal is structural now, so the
    /// allowlist content cannot re-open it. Both the execute and the preview invocation are
    /// covered: the refusal must precede the dry-run branch here too.
    @Test func sandboxRefusesGroupChatWhenTheChatIdItselfIsAllowlisted() throws {
        let chatId = "iMessage;+;chat-example"
        for extraArgs in [[], ["--dry-run"]] {
            let command = try Send_.parse(extraArgs + ["--test-mode", "--group", chatId,
                                                       "--message", "synthetic group hello"])
            let result = try captureCommand {
                try command.run(dependencies: .fixture(performSend: { _ in
                    Issue.record("a sandboxed group send must not invoke sender")
                    return .sent(nil)
                }, allowedRecipients: [chatId]))
            }

            #expect(result.exitCode == AppleExit.usage)
            let error = try errorPayload(from: result.stdout)
            #expect(error["type"] as? String == AppleErrorType.validation)
            #expect(error["sandbox"] as? Bool == true)
            let message = try #require(error["message"] as? String)
            #expect(message.hasPrefix("refusing send:"))
            // The GROUP-SPECIFIC wording, asserted both ways. Without this the test passes on the
            // allowlist-mismatch refusal too — the very path it exists to prove is unreachable —
            // so a regression that deleted the structural guard would stay green here.
            #expect(message.contains("group-chat send is unavailable"))
            #expect(!message.contains("not in the test allowlist"))
            #expect(!result.stdout.contains("would send"))
        }
    }

    /// The group refusal is a SANDBOX restriction, not a capability drop: unsandboxed, `--group`
    /// still reaches the sender exactly as `tool_send_message(group_chat=True)` does. Without
    /// this, tightening the sandbox could quietly become a parity regression.
    @Test func unsandboxedGroupSendStillReachesTheSender() throws {
        let chatId = "iMessage;+;chat-example"
        let command = try Send_.parse(["--group", chatId, "--message", "synthetic group hello"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.handle == chatId)
                #expect(request.groupChat == true)
                return .sent(nil)
            }, allowedRecipients: [chatId]))
        }

        let envelope = try successEnvelope(from: output)
        #expect(envelope["sandbox"] == nil)
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["group_chat"] as? Bool == true)
        #expect(data["executed"] as? Bool == true)
    }

    /// An allowlisted recipient sends, and the envelope is TAGGED `sandbox: true` so a caller can
    /// tell a restricted send from a normal one without re-reading the environment.
    @Test func sandboxTagsEnvelopeForAnAllowlistedRecipient() throws {
        let command = try Send_.parse(["--test-mode", "+1 (212) 555-0100", "--message", "synthetic hello"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.handle == "12125550100")
                return .sent("iMessage")
            }, allowedRecipients: ["+1 (212) 555-0100"]))
        }

        let envelope = try successEnvelope(from: output)
        #expect(envelope["sandbox"] as? Bool == true)
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["executed"] as? Bool == true)
        #expect(data["dry_run"] as? Bool == false)
    }

    /// The dry-run envelope carries the same sandbox tag — a preview taken inside the sandbox must
    /// not read as an unrestricted one.
    @Test func sandboxTagsDryRunPreviewEnvelope() throws {
        let command = try Send_.parse(["--dry-run", "--test-mode", "+1 (212) 555-0100",
                                       "--message", "synthetic hello"])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("dry-run must not invoke sender")
                return .sent(nil)
            }, allowedRecipients: ["+1 (212) 555-0100"]))
        }

        let envelope = try successEnvelope(from: output)
        #expect(envelope["sandbox"] as? Bool == true)
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["dry_run"] as? Bool == true)
        #expect(data["executed"] as? Bool == false)
    }

    /// `--text` write output is prefixed `[sandbox] ` on both the execute and the preview path.
    @Test func sandboxPrefixesTextWriteOutput() throws {
        let executed = try captureStdout {
            let command = try Send_.parse(["--text", "--test-mode", "+1 (212) 555-0100",
                                           "--message", "synthetic hello"])
            try command.run(dependencies: .fixture(performSend: { _ in .sent("iMessage") },
                                                   allowedRecipients: ["+1 (212) 555-0100"]))
        }
        #expect(executed.hasPrefix("[sandbox] Message sent successfully"))

        let preview = try captureStdout {
            let command = try Send_.parse(["--text", "--dry-run", "--test-mode",
                                           "+1 (212) 555-0100", "--message", "synthetic hello"])
            try command.run(dependencies: .fixture(allowedRecipients: ["+1 (212) 555-0100"]))
        }
        #expect(preview.hasPrefix("[sandbox] [dry-run] would send"))

        // Unsandboxed text output is unprefixed — the tag means something only if it is absent
        // when the sandbox is not engaged.
        let unsandboxed = try captureStdout {
            let command = try Send_.parse(["--text", "+1 (212) 555-0100", "--message", "synthetic hello"])
            try command.run(dependencies: .fixture(performSend: { _ in .sent("iMessage") }))
        }
        #expect(unsandboxed.hasPrefix("Message sent successfully"))
    }

    // MARK: - --service / --file (CLI extras over the oracle surface)

    /// A misspelled service is a BAD ARGUMENT, not a routing surprise: exit 64,
    /// `validation_error`, and the sender is never reached.
    @Test func sendRejectsAnUnknownService() throws {
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                       "--service", "rcs"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("an invalid service must not invoke sender")
                return .sent(nil)
            }))
        }

        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.validation)
        #expect((error["message"] as? String)?.contains("auto, imessage, sms") == true)
    }

    /// `--message` became optional, so a send with neither a body nor a file would otherwise
    /// dispatch an osascript run that delivers nothing and reports success.
    @Test func sendRequiresAMessageOrAFile() throws {
        let command = try Send_.parse(["+1 (212) 555-0100"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("an empty send must not invoke sender")
                return .sent(nil)
            }))
        }

        #expect(result.exitCode == AppleExit.usage)
        #expect(try errorPayload(from: result.stdout)["type"] as? String == AppleErrorType.validation)
    }

    /// PRESENCE, not emptiness. `--message ""` still means "send this (empty) body", exactly as it
    /// did when `--message` was mandatory — making it newly invalid would be a behaviour change
    /// dressed up as a validation improvement.
    @Test func anExplicitlyEmptyMessageIsStillASend() throws {
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", ""])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.message == "")
                return .sent("iMessage")
            }))
        }
        #expect(try payload(from: output)["executed"] as? Bool == true)
    }

    /// Attachments are validated BEFORE anything is dispatched. Messages fails on a missing path
    /// only after the body has already gone out, and a half-send cannot be taken back. The
    /// refusal is whatever the SHARED resolver says — `not_found` (65) for a path that names
    /// nothing, the same code Mail's `--attach` has always returned for it.
    @Test func sendRejectsAMissingOrUnusableAttachmentBeforeSending() throws {
        let dir = try scratch.directory()
        let missing = dir.appendingPathComponent("no-such-file.txt").path
        for badPath in [missing, dir.path] {
            let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                           "--file", badPath])
            let result = try captureCommand {
                try command.run(dependencies: .fixture(performSend: { _ in
                    Issue.record("an unusable attachment must not invoke sender")
                    return .sent(nil)
                }))
            }

            #expect(result.exitCode == AppleExit.notFound)
            #expect(try errorPayload(from: result.stdout)["type"] as? String == AppleErrorType.notFound)
        }
    }

    /// `messages send --file` goes through the SHARED outbound-attachment guard, not a
    /// Messages-local check — so the containment Mail's `--attach` has always had now applies
    /// here too. The extension blocklist is what this pins, because it needs nothing but a
    /// scratch file: the credential-directory cases (a direct path, a symlinked parent, a
    /// symlinked directory) are proven against a SYNTHETIC `$HOME` in `AttachmentSourceTests`,
    /// via the resolver's `home:` seam, since the command layer offers no way to redirect it and
    /// this suite must never touch the operator's real `~/.ssh`.
    @Test func sendRoutesAttachmentsThroughTheSharedGuard() throws {
        let path = try scratch.directory().appendingPathComponent("apple-cli-test-payload.sh").path
        try "#!/bin/sh".write(toFile: path, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                       "--file", path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("a blocked attachment type must not invoke sender")
                return .sent(nil)
            }))
        }

        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.validation)
        #expect((error["message"] as? String)?.contains("executable/script") == true)
        // A content-policy refusal, not a sandbox one — it fires with the sandbox off.
        #expect(error["sandbox"] == nil)
    }

    /// DRY-RUN REFUSES IDENTICALLY. A preview that reported "would send" for an attachment the
    /// execute path will refuse is the same class of lie as a preview that promises a refused
    /// recipient, and on this surface it is the one most likely to be acted on.
    @Test func aDryRunRefusesTheSameAttachmentsAnExecuteWould() throws {
        let dir = try scratch.directory()
        let executable = dir.appendingPathComponent("apple-cli-test-payload.sh").path
        try "#!/bin/sh".write(toFile: executable, atomically: true, encoding: .utf8)

        for path in [executable, dir.appendingPathComponent("no-such-file.txt").path,
                     dir.path] {
            var codes: [Int32] = []
            for extraArgs in [["--dry-run"], []] {
                let command = try Send_.parse(extraArgs + ["+1 (212) 555-0100",
                                                           "--message", "synthetic hello",
                                                           "--file", path])
                let result = try captureCommand {
                    try command.run(dependencies: .fixture(performSend: { _ in
                        Issue.record("a refused attachment must not invoke sender")
                        return .sent(nil)
                    }))
                }
                codes.append(result.exitCode ?? 0)
                #expect(!result.stdout.contains("would send"))
            }
            #expect(codes.first == codes.last, "dry-run and execute must refuse identically")
        }
    }

    /// EVERY path is checked before ANY of them is dispatched — a typo in the second path must not
    /// surface only after the first attachment has been delivered.
    @Test func oneBadAttachmentRefusesTheWholeBatch() throws {
        let dir = try scratch.directory()
        let good = dir.appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: good, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["+1 (212) 555-0100", "--file", good.path,
                                       "--file", dir.appendingPathComponent("missing.txt").path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("a batch with one bad path must not invoke sender at all")
                return .sent(nil)
            }))
        }

        #expect(result.exitCode == AppleExit.notFound)
    }

    /// The requested service reaches the sender, and the preview NAMES what the execute path will
    /// do. A preview that said "iMessage→SMS auto" for a send that will never try SMS is the same
    /// class of lie as a preview that promises a refused recipient.
    @Test func serviceFlagReachesTheSenderAndThePreview() throws {
        for (flag, plan) in [("auto", "iMessage→SMS auto"), ("imessage", "iMessage only"),
                             ("sms", "SMS only")] {
            let preview = try captureStdout {
                let command = try Send_.parse(["--dry-run", "+1 (212) 555-0100",
                                               "--message", "synthetic hello", "--service", flag])
                try command.run(dependencies: .fixture())
            }
            let previewData = try payload(from: preview)
            #expect(previewData["service_plan"] as? String == plan)
            #expect(previewData["service_requested"] as? String == flag)
            #expect(previewData["files"] as? [String] == [])

            let executed = try captureStdout {
                let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                               "--service", flag])
                try command.run(dependencies: .fixture(performSend: { request in
                    #expect(request.service == Send.Service(rawValue: flag))
                    return .sent("iMessage")
                }))
            }
            #expect(try payload(from: executed)["service_requested"] as? String == flag)
        }
    }

    /// `auto` stays the default, so an unflagged send is routed exactly as it was before
    /// `--service` existed.
    @Test func theDefaultServiceIsAuto() throws {
        let output = try captureStdout {
            let command = try Send_.parse(["--dry-run", "+1 (212) 555-0100",
                                           "--message", "synthetic hello"])
            try command.run(dependencies: .fixture())
        }
        let data = try payload(from: output)
        #expect(data["service_requested"] as? String == "auto")
        #expect(data["service_plan"] as? String == "iMessage→SMS auto")
    }

    /// A group send's service is the chat's own, so `--service` is ACCEPTED (one flag set works
    /// for both shapes) and has no effect: the plan stays "group chat" and the flag is reported
    /// verbatim so a caller can see it was ignored rather than silently honoured.
    @Test func groupSendAcceptsServiceButThePlanStaysGroupChat() throws {
        let output = try captureStdout {
            let command = try Send_.parse(["--dry-run", "--group", "iMessage;+;chat-example",
                                           "--message", "synthetic group hello", "--service", "sms"])
            try command.run(dependencies: .fixture())
        }
        let data = try payload(from: output)
        #expect(data["service_plan"] as? String == "group chat")
        #expect(data["service_requested"] as? String == "sms")
    }

    /// Attachments reach the sender as absolute standardized paths, in the order given, and both
    /// envelopes carry them: `files` on the preview and the execute, `files_sent` on the execute.
    @Test func attachmentsReachTheSenderAndBothEnvelopes() throws {
        let dir = try scratch.directory()
        let first = dir.appendingPathComponent("apple-cli-test-a.txt")
        let second = dir.appendingPathComponent("apple-cli-test-b.txt")
        try "synthetic a".write(to: first, atomically: true, encoding: .utf8)
        try "synthetic b".write(to: second, atomically: true, encoding: .utf8)

        let preview = try captureStdout {
            let command = try Send_.parse(["--dry-run", "+1 (212) 555-0100",
                                           "--message", "synthetic hello",
                                           "--file", first.path, "--file", second.path])
            try command.run(dependencies: .fixture())
        }
        #expect(try payload(from: preview)["files"] as? [String] == [first.path, second.path])

        let executed = try captureStdout {
            let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                           "--file", first.path, "--file", second.path])
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.files == [first.path, second.path])
                #expect(request.message == "synthetic hello")
                return .sent("iMessage", files: 2)
            }))
        }
        let data = try payload(from: executed)
        #expect(data["files"] as? [String] == [first.path, second.path])
        #expect(data["files_sent"] as? Int == 2)
    }

    /// A file-only send carries no body at all — `message: nil`, not `""` — so the script that is
    /// built reads no body argument and the envelope reports no `message`.
    @Test func aFileOnlySendCarriesNoBody() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-only.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)

        let output = try captureStdout {
            let command = try Send_.parse(["+1 (212) 555-0100", "--file", file.path])
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.message == nil)
                #expect(request.files == [file.path])
                return .sent("iMessage", files: 1)
            }))
        }
        let data = try payload(from: output)
        #expect(data["message"] == nil)
        #expect(data["files_sent"] as? Int == 1)
    }

    /// A multi-part send is NOT atomic: a failure at attachment 2 leaves the body and attachment 1
    /// delivered. The error must therefore name which attachment failed AND list what already went
    /// out in `error.applied`, because a retry that includes those sends them a second time.
    @Test func aMidBatchAttachmentFailureReportsWhatWasAlreadyDelivered() throws {
        let dir = try scratch.directory()
        let first = dir.appendingPathComponent("apple-cli-test-a.txt")
        let second = dir.appendingPathComponent("apple-cli-test-b.txt")
        try "synthetic a".write(to: first, atomically: true, encoding: .utf8)
        try "synthetic b".write(to: second, atomically: true, encoding: .utf8)

        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                       "--file", first.path, "--file", second.path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                .failed(error: "transfer refused", filesSent: 1, failedFile: 2)
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.upstream)
        let message = try #require(error["message"] as? String)
        #expect(message.contains("attachment 2 of 2"))
        #expect(message.contains(second.path))
        #expect(message.contains("files_sent=1"))
        #expect(error["applied"] as? [String] == [first.path])
        // The raw osascript text stays OFF the envelope and on the human channel, as it already
        // did for a whole-send failure.
        #expect(!result.stdout.contains("transfer refused"))
        #expect(result.stderr == "osascript: transfer refused\n")
    }

    /// A failure that was NOT during a file send delivered nothing, so the generic message stands
    /// and there is no `applied` list to exclude from a retry.
    @Test func aBodyFailureKeepsTheGenericMessageAndNoAppliedList() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                       "--file", file.path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                .failed(error: "no iMessage service")
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect(error["message"] as? String == "send failed (Messages returned an error).")
        #expect(error["applied"] == nil)
    }

    /// The reviewer's case, end to end: a FILE-ONLY send where the iMessage half died on the one
    /// attachment and no SMS account exists. The script clears the in-flight counter before the
    /// account lookup, so the outcome carries no failed attachment — and the CLI must then report
    /// the generic failure rather than claiming attachment 1 of 1 went wrong when nothing was
    /// transferred at all.
    @Test func aFallbackThatTransferredNothingDoesNotBlameAnAttachment() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["+1 (212) 555-0100", "--file", file.path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                .failed(error: "Both iMessage and SMS failed", filesSent: 0, failedFile: nil)
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect(error["message"] as? String == "send failed (Messages returned an error).")
        #expect(error["applied"] == nil)
        #expect((error["message"] as? String)?.contains("attachment") == false)
    }

    /// THE DUPLICATE THE OLD MESSAGE CAUSED. `filesSent` counts attachments only, so a run that
    /// delivered the BODY and then failed on attachment 1 has `filesSent == 0` and an empty
    /// `applied` — and the old wording ("anything already delivered is listed in `applied`") told
    /// an agent that nothing had gone out. Doing exactly what it said re-sent the body to a real
    /// person: the duplicate the fallback latch exists to prevent, reintroduced by the error text.
    @Test func aBodyDeliveredBeforeAFailedAttachmentIsNamedInTheEnvelope() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                       "--file", file.path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                .failed(error: "transfer refused", filesSent: 0, failedFile: 1, bodyDelivered: true)
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        let message = try #require(error["message"] as? String)
        #expect(message.contains("attachment 1 of 1"))
        #expect(message.contains("The message body WAS already delivered"))
        #expect(message.contains("omit --message from a retry"))
        // No attachment went out, so there is nothing to exclude by path.
        #expect(error["applied"] == nil)
    }

    /// The same fact on the OTHER branch: no attachment was ever in flight (body out, then the SMS
    /// account lookup failed), so `failedFile` is nil and the generic message is used — it must
    /// still say the body went out.
    @Test func aBodyDeliveredWithNoFailedAttachmentIsStillNamed() throws {
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                .failed(error: "no enabled SMS account", bodyDelivered: true)
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        let message = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(message.hasPrefix("send failed (Messages returned an error)."))
        #expect(message.contains("The message body WAS already delivered"))
    }

    /// And the converse, so the sentence means something: a file-only send that delivered nothing
    /// must NOT claim a body went out — there was no body to deliver.
    @Test func aFileOnlySendNeverClaimsADeliveredBody() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["+1 (212) 555-0100", "--file", file.path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                .failed(error: "Both iMessage and SMS failed", filesSent: 0, failedFile: 1)
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        let message = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(message.contains("attachment 1 of 1"))
        #expect(!message.contains("message body"))
    }

    /// `--group --file` is a real, reachable shape: the group script builds the same attachment
    /// loop, so every participant in the chat receives each file. Nothing downstream of the seam
    /// exercised it before, and no document mentioned it.
    @Test func groupSendCarriesAttachmentsToTheChat() throws {
        let dir = try scratch.directory()
        let first = dir.appendingPathComponent("apple-cli-test-a.txt")
        let second = dir.appendingPathComponent("apple-cli-test-b.txt")
        try "synthetic a".write(to: first, atomically: true, encoding: .utf8)
        try "synthetic b".write(to: second, atomically: true, encoding: .utf8)
        let chatId = "iMessage;+;chat-example"

        let preview = try captureStdout {
            let command = try Send_.parse(["--dry-run", "--group", chatId,
                                           "--message", "synthetic group hello",
                                           "--file", first.path, "--file", second.path])
            try command.run(dependencies: .fixture())
        }
        let previewData = try payload(from: preview)
        #expect(previewData["group_chat"] as? Bool == true)
        #expect(previewData["service_plan"] as? String == "group chat")
        #expect(previewData["files"] as? [String] == [first.path, second.path])

        let executed = try captureStdout {
            let command = try Send_.parse(["--group", chatId, "--message", "synthetic group hello",
                                           "--file", first.path, "--file", second.path])
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.groupChat == true)
                #expect(request.handle == chatId)
                #expect(request.files == [first.path, second.path])
                return .sent(nil, files: 2)
            }))
        }
        let data = try payload(from: executed)
        #expect(data["group_chat"] as? Bool == true)
        #expect(data["files"] as? [String] == [first.path, second.path])
        #expect(data["files_sent"] as? Int == 2)
        // A group send still reports no service — Messages does not name the chat's own.
        #expect(data["service_used"] == nil)
    }

    /// `--service sms` to an address with no digits in it is knowably impossible — the oracle's own
    /// phone-shaped test says so, and it is the same test that stops the `auto` fallback trying SMS
    /// for an email. Naming it at exit 64 beats an opaque `upstream_error` after Messages has been
    /// asked to do it.
    @Test func smsToAnEmailRecipientIsRefusedBeforeTheSender() throws {
        let command = try Send_.parse(["jane.doe@example.com", "--message", "synthetic hello",
                                       "--service", "sms"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("an unreachable SMS recipient must not invoke sender")
                return .sent(nil)
            }))
        }

        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.validation)
        #expect((error["message"] as? String)?.contains("SMS needs a phone number") == true)
    }

    /// The refusal is scoped: `auto` and `imessage` must still reach an email address, and a phone
    /// number must still reach `sms`. Without this the pre-validation could quietly become "no
    /// email recipients at all".
    @Test func theSMSPreValidationDoesNotTouchTheOtherServices() throws {
        for flag in ["auto", "imessage"] {
            let output = try captureStdout {
                let command = try Send_.parse(["--dry-run", "jane.doe@example.com",
                                               "--message", "synthetic hello", "--service", flag])
                try command.run(dependencies: .fixture())
            }
            #expect(try payload(from: output)["service_requested"] as? String == flag)
        }
        let phone = try captureStdout {
            let command = try Send_.parse(["--dry-run", "+1 (212) 555-0100",
                                           "--message", "synthetic hello", "--service", "sms"])
            try command.run(dependencies: .fixture())
        }
        #expect(try payload(from: phone)["service_plan"] as? String == "SMS only")
    }

    /// ORDERING PIN. Attachment resolution runs BELOW the sandbox gate. Above it, a sandbox-refused
    /// send with a bad path returned a plain file `validation_error` with no `sandbox: true` for a
    /// caller to branch on — and `--dry-run` stat-ed arbitrary paths, reporting exists/directory
    /// back on stdout, for a send that was never going to happen.
    @Test func theSandboxRefusalPrecedesAttachmentValidation() throws {
        let missing = try scratch.directory().appendingPathComponent("no-such-file.txt").path
        for extraArgs in [[], ["--dry-run"]] {
            let command = try Send_.parse(extraArgs + ["--test-mode", "+1 (212) 555-0100",
                                                       "--message", "synthetic hello",
                                                       "--file", missing])
            let result = try captureCommand {
                try command.run(dependencies: .fixture(allowedRecipients: []))
            }

            #expect(result.exitCode == AppleExit.usage)
            let error = try errorPayload(from: result.stdout)
            // The SANDBOX refusal, not the file one — that is the whole point of the ordering.
            #expect(error["sandbox"] as? Bool == true)
            #expect((error["message"] as? String)?.hasPrefix("refusing send:") == true)
            #expect(!result.stdout.contains("no-such-file"))
        }
    }

    /// The same ordering for the empty-send guard. Every refusal that depends on the RECIPIENT
    /// having been accepted belongs below the sandbox gate, so a caller branching on
    /// `error.sandbox` is never handed an ordinary argument error for a send the sandbox is what
    /// actually stopped.
    @Test func theSandboxRefusalPrecedesTheNothingToSendGuard() throws {
        let command = try Send_.parse(["--test-mode", "+1 (212) 555-0100"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(allowedRecipients: []))
        }

        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["sandbox"] as? Bool == true)
        #expect((error["message"] as? String)?.hasPrefix("refusing send:") == true)
        #expect((error["message"] as? String)?.contains("nothing to send") == false)
    }

    /// `files_sent` is an EXECUTE-only key: a dry run sent nothing, and reporting `0` there would
    /// read as "it ran and delivered none of them".
    @Test func theDryRunEnvelopeOmitsFilesSent() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        let output = try captureStdout {
            let command = try Send_.parse(["--dry-run", "+1 (212) 555-0100",
                                           "--message", "synthetic hello", "--file", file.path])
            try command.run(dependencies: .fixture())
        }
        let data = try payload(from: output)
        #expect(data["files"] as? [String] == [file.path])
        #expect(data["files_sent"] == nil)
        #expect(data["dry_run"] as? Bool == true)
    }

    /// The RESOLVED path is what reaches the sender and what the envelope reports — a symlink is
    /// sent as the file it points at, which is what the manual, the changelog and the port spec
    /// now say. (The first draft refused a symlink outright while all four documents promised the
    /// opposite.)
    @Test func aSymlinkedAttachmentIsReportedAsItsTarget() throws {
        let dir = try scratch.directory()
        let target = dir.appendingPathComponent("apple-cli-test-target.txt")
        try "synthetic".write(to: target, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("apple-cli-test-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let resolved = target.resolvingSymlinksInPath().path

        let output = try captureStdout {
            let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello",
                                           "--file", link.path])
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.files == [resolved])
                return .sent("iMessage", files: 1)
            }))
        }
        let data = try payload(from: output)
        #expect(data["files"] as? [String] == [resolved])
        #expect((data["files"] as? [String])?.first?.hasSuffix("apple-cli-test-link.txt") == false)
    }

    /// MUTATION KILL for the `message != nil` half of the body note. A file-only send whose
    /// outcome nonetheless reports `bodyDelivered` must NOT claim a body went out — there was no
    /// body. Without this, dropping the `message != nil` conjunct stays green.
    @Test func aFileOnlySendSuppressesTheBodyNoteEvenIfTheOutcomeClaimsIt() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["+1 (212) 555-0100", "--file", file.path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { request in
                #expect(request.message == nil)
                return .failed(error: "transfer refused", filesSent: 0, failedFile: 1,
                               bodyDelivered: true)
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        let message = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(message.contains("attachment 1 of 1"))
        #expect(!message.contains("message body"))
        #expect(!message.contains("omit --message"))
    }

    /// `--text` has to describe an attachment-bearing send too, or a file-only send renders as a
    /// blank line after "would send … via …:".
    @Test func textOutputDescribesAttachments() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)

        let preview = try captureStdout {
            let command = try Send_.parse(["--text", "--dry-run", "+1 (212) 555-0100",
                                           "--file", file.path])
            try command.run(dependencies: .fixture())
        }
        #expect(preview.contains("[1 file(s): \(file.path)]"))
        #expect(preview.contains("via iMessage→SMS auto"))

        let executed = try captureStdout {
            let command = try Send_.parse(["--text", "+1 (212) 555-0100",
                                           "--message", "synthetic hello", "--file", file.path])
            try command.run(dependencies: .fixture(performSend: { _ in .sent("iMessage", files: 1) }))
        }
        #expect(executed.contains("(1 of 1 file(s) sent)"))

        // A plain text send is unchanged — no attachment noise when there are none.
        let plain = try captureStdout {
            let command = try Send_.parse(["--text", "+1 (212) 555-0100", "--message", "synthetic hello"])
            try command.run(dependencies: .fixture(performSend: { _ in .sent("iMessage") }))
        }
        #expect(plain.hasPrefix("Message sent successfully via iMessage"))
        #expect(!plain.contains("file(s)"))
    }

    /// The sandbox restriction is unchanged by either flag: a non-allowlisted recipient is still
    /// refused before anything is validated, dispatched, or previewed.
    @Test func theSandboxAllowlistStillGovernsAnAttachmentSend() throws {
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-a.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        let command = try Send_.parse(["--test-mode", "+1 (212) 555-0100", "--service", "sms",
                                       "--file", file.path])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("a sandbox-refused recipient must not invoke sender")
                return .sent(nil)
            }, allowedRecipients: []))
        }

        #expect(result.exitCode == AppleExit.usage)
        #expect(try errorPayload(from: result.stdout)["sandbox"] as? Bool == true)
    }

    // MARK: - Reads + diagnostics

    @Test func chatsUsesInjectedChatDB() throws {
        let command = try Chats.parse([])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["count"] as? Int == 2)
        #expect(data["name_filter"] is NSNull)
        let chats = try #require(data["chats"] as? [[String: Any]])
        #expect(chats.first?["display_name"] as? String == "Test Group")
    }

    /// The chat-identity keys are contract-documented as `string|null`, so they must be PRESENT
    /// and null for a message in no chat — Swift's synthesized encoder would have omitted them,
    /// which is the shape a consumer cannot tell apart from an older binary.
    @Test func recentEmitsChatIdentityWithExplicitNulls() throws {
        let command = try Recent.parse(["--hours", "24", "--limit", "100"])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["direct_only"] as? Bool == false)
        let messages = try #require(data["messages"] as? [[String: Any]])
        let byRow = Dictionary(uniqueKeysWithValues: messages.compactMap { m -> (Int, [String: Any])? in
            (m["rowid"] as? Int).map { ($0, m) }
        })

        let group = try #require(byRow[4])
        #expect(group["chat_identifier"] as? String == "chat999")
        #expect(group["chat_guid"] as? String == "iMessage;+;chat999")
        #expect(group["is_group"] as? Bool == true)

        let orphan = try #require(byRow[3])
        #expect(orphan["chat_identifier"] is NSNull)
        #expect(orphan["chat_guid"] is NSNull)
        #expect(orphan["is_group"] as? Bool == false)
        // `group_name` keeps its pre-existing omit-when-absent shape; only the new keys are nulls.
        #expect(orphan["group_name"] == nil)
    }

    @Test func recentDirectOnlyFiltersAndIsEchoed() throws {
        let command = try Recent.parse(["--hours", "24", "--limit", "100", "--direct-only"])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["direct_only"] as? Bool == true)
        let messages = try #require(data["messages"] as? [[String: Any]])
        #expect(messages.compactMap { $0["rowid"] as? Int } == [1, 2, 3, 6, 8, 9, 10])
        #expect(messages.allSatisfy { $0["is_group"] as? Bool == false })
    }

    /// A `--direct-only` the store cannot honor must SAY so. The caller asked to exclude group
    /// chats and is getting them back, so silence here is a filter failing open — the shape this
    /// module already has a scar from (see the privacy note in `ChatDB.recent`).
    ///
    /// The text assertions are not padding: the warning goes to a terminal verbatim, which
    /// AGENTS.md treats as user-facing documentation, and this string was FIRST WRITTEN with a
    /// nine-space gap in the middle of the sentence — a wrapped source line rejoined without
    /// dropping its continuation indent. Reading the Swift source did not show it; rendering it
    /// did. So the rendering is what gets asserted.
    @Test func directOnlyWarnsOnStderrWhenTheStoreCannotClassifyChats() throws {
        try chat.exec(styleLessChatSchema)
        let result = try captureCommand {
            try Recent.parse(["--hours", "24", "--direct-only"])
                .run(dependencies: fixtureDependencies(chat))
        }

        #expect(result.stderr.contains("warning: --direct-only was not applied."))
        #expect(result.stderr.contains("cannot report which chat a message belongs to"))
        #expect(!result.stderr.contains("  "), "no run of spaces: \(result.stderr.debugDescription)")
        #expect(result.stderr.hasSuffix("excluded.\n"))
        // The read itself still succeeds and excludes nothing — the warning explains the rows,
        // it does not replace them.
        let data = try payload(from: result.stdout)
        #expect(data["direct_only"] as? Bool == true)
        #expect((data["messages"] as? [[String: Any]])?.count == 9)
        // THE JSON CHANNEL CARRIES IT TOO. stderr is not the versioned interface, so a machine
        // consumer that only reads stdout must still be able to see that the filter did not run.
        #expect(data["direct_only_applied"] as? Bool == false)
    }

    /// `search` has the same fail-open surface as `recent`, and had no coverage for it.
    @Test func searchDirectOnlyReportsWhenItCouldNotBeApplied() throws {
        try chat.exec(styleLessChatSchema)
        let result = try captureCommand {
            try Search.parse(["error", "--hours", "24", "--match", "contains", "--direct-only"])
                .run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: result.stdout)
        #expect(data["direct_only"] as? Bool == true)
        #expect(data["direct_only_applied"] as? Bool == false)
        // The group-chat hit is still present, which is exactly why the flag above must say so.
        #expect(data["count"] as? Int == 1)
        #expect(result.stderr.contains("warning: --direct-only was not applied."))
    }

    /// The applied case on both commands, so `direct_only_applied` is not vacuously always false.
    @Test func directOnlyAppliedIsTrueWhenTheFilterRuns() throws {
        let deps = fixtureDependencies(chat)

        let recent = try payload(from: captureStdout {
            try Recent.parse(["--hours", "24", "--direct-only"]).run(dependencies: deps)
        })
        #expect(recent["direct_only"] as? Bool == true)
        #expect(recent["direct_only_applied"] as? Bool == true)

        let search = try payload(from: captureStdout {
            try Search.parse(["hello", "--hours", "24", "--match", "contains", "--direct-only"])
                .run(dependencies: deps)
        })
        #expect(search["direct_only_applied"] as? Bool == true)

        // …and an unrequested filter reports both false rather than a vacuous "applied".
        let plain = try payload(from: captureStdout {
            try Recent.parse(["--hours", "24"]).run(dependencies: deps)
        })
        #expect(plain["direct_only"] as? Bool == false)
        #expect(plain["direct_only_applied"] as? Bool == false)
    }

    /// The `--contact` branches return EARLY. They used to emit `direct_only: true` with no
    /// warning and nothing to say the filter had not run, which is why the capability is now
    /// resolved above them rather than beside the query.
    @Test func directOnlyIsReportedOnTheEarlyContactReturns() throws {
        try chat.exec(styleLessChatSchema)
        let path = chat.path
        let homePath = chat.homePath
        let book = AddressBook(contacts: [
            "12125550100": "Alice Example",
            "12125550101": "Alice Example",
        ])
        let deps = MessagesCommandDependencies.fixture(book: book, makeChatDB: { _ in
            try ChatDB(path: path, book: book, copyToTemp: false, homeDirectoryForTilde: homePath)
        })

        // Unmatched contact — the "no contacts found" early return.
        let unmatched = try captureCommand {
            try Recent.parse(["--contact", "Zzyzx Qqqqq", "--hours", "24", "--direct-only"])
                .run(dependencies: deps)
        }
        let unmatchedData = try payload(from: unmatched.stdout)
        #expect(unmatchedData["direct_only"] as? Bool == true)
        #expect(unmatchedData["direct_only_applied"] as? Bool == false)
        #expect(unmatched.stderr.contains("warning: --direct-only was not applied."))

        // Ambiguous contact — the ranked-candidates early return.
        let ambiguous = try captureCommand {
            try Recent.parse(["--contact", "Alice", "--hours", "24", "--direct-only"])
                .run(dependencies: deps)
        }
        let ambiguousData = try payload(from: ambiguous.stdout)
        #expect(ambiguousData["ambiguous"] as? Bool == true)
        #expect(ambiguousData["direct_only_applied"] as? Bool == false)
        #expect(ambiguous.stderr.contains("warning: --direct-only was not applied."))
    }

    /// Negative control: a store that CAN classify chats must stay quiet, or the warning would
    /// be noise on every ordinary run and get tuned out.
    @Test func directOnlyIsSilentWhenTheFilterActuallyApplies() throws {
        let result = try captureCommand {
            try Recent.parse(["--hours", "24", "--direct-only"])
                .run(dependencies: fixtureDependencies(chat))
        }
        #expect(result.stderr.isEmpty)
        #expect((try payload(from: result.stdout)["messages"] as? [[String: Any]])?.count == 7)
    }

    @Test func searchDirectOnlyFiltersAndIsEchoed() throws {
        let deps = fixtureDependencies(chat)

        let all = try payload(from: captureStdout {
            try Search.parse(["error", "--hours", "24", "--match", "contains"]).run(dependencies: deps)
        })
        #expect(all["direct_only"] as? Bool == false)
        #expect(all["count"] as? Int == 1)

        let direct = try payload(from: captureStdout {
            try Search.parse(["error", "--hours", "24", "--match", "contains", "--direct-only"])
                .run(dependencies: deps)
        })
        #expect(direct["direct_only"] as? Bool == true)
        #expect(direct["count"] as? Int == 0)
    }

    @Test func chatsReportActivityParticipantsAndFilters() throws {
        let deps = fixtureDependencies(chat)

        let unfiltered = try payload(from: captureStdout {
            try Chats.parse([]).run(dependencies: deps)
        })
        let chats = try #require(unfiltered["chats"] as? [[String: Any]])
        let group = try #require(chats.first)
        // Assert the RENDERING, not merely that a string is there: the docs promise ISO-8601,
        // and a change of `dateEncodingStrategy` away from `.iso8601` would keep a
        // string-is-non-nil check green while breaking the documented contract.
        let expected = ISO8601DateFormatter().string(from: MessageTime.date(fromRaw: chat.base - 300))
        #expect(group["last_activity"] as? String == expected)
        #expect(group["last_activity_timestamp"] as? Int == Int(chat.base - 300))
        #expect(group["participants"] as? [String] == ["+12125550101", "+12125550102"])
        let quiet = try #require(chats.last)
        #expect(quiet["display_name"] as? String == "Other Group")
        #expect(quiet["last_activity"] is NSNull)
        #expect(quiet["last_activity_timestamp"] is NSNull)
        #expect((quiet["participants"] as? [String])?.isEmpty == true)

        let filtered = try payload(from: captureStdout {
            try Chats.parse(["--name", "oTHer"]).run(dependencies: deps)
        })
        #expect(filtered["count"] as? Int == 1)
        #expect(filtered["name_filter"] as? String == "oTHer")
        #expect((filtered["chats"] as? [[String: Any]])?.first?["display_name"] as? String == "Other Group")

        let limited = try payload(from: captureStdout {
            try Chats.parse(["--limit", "1"]).run(dependencies: deps)
        })
        #expect(limited["count"] as? Int == 1)
        #expect(limited["name_filter"] is NSNull)
        #expect((limited["chats"] as? [[String: Any]])?.first?["display_name"] as? String == "Test Group")
    }

    /// An empty `--name` is the reachable form of the envelope-vs-behavior mismatch: an unset
    /// shell variable expands to one. It must read as NO filter on both channels, not as a
    /// filter that happened to match everything.
    @Test func chatsEmptyNameIsNotAFilter() throws {
        let deps = fixtureDependencies(chat)

        let data = try payload(from: captureStdout {
            try Chats.parse(["--name", ""]).run(dependencies: deps)
        })
        #expect(data["name_filter"] is NSNull, "an empty --name must not echo as a filter")
        #expect(data["count"] as? Int == 2, "and must not narrow the listing")

        let text = try captureStdout {
            try Chats.parse(["--text", "--name", ""]).run(dependencies: deps)
        }
        #expect(text.contains("Available group chats:"))
        #expect(!text.contains("matching ''"))
    }

    @Test func chatsTextRendererShowsActivityAndParticipants() throws {
        let deps = fixtureDependencies(chat)

        let listing = try captureStdout {
            try Chats.parse(["--text", "--name", "test"]).run(dependencies: deps)
        }
        #expect(listing.contains("Available group chats matching 'test':"))
        #expect(listing.contains("1. Test Group (ID: chat999)"))
        #expect(listing.contains("last activity "))
        #expect(listing.contains("participants: +12125550101, +12125550102"))

        let empty = try captureStdout {
            try Chats.parse(["--text", "--name", "no-such-chat"]).run(dependencies: deps)
        }
        #expect(empty.contains("No named group chats matching 'no-such-chat'."))
    }

    @Test func conversationsCommandListsAllChatShapesAndPaginates() throws {
        let deps = fixtureDependencies(chat)
        let first = try payload(from: captureStdout {
            try Conversations.parse(["--limit", "1"]).run(dependencies: deps)
        })
        #expect(first["count"] as? Int == 1)
        #expect(first["cursor"] is NSNull)
        let cursor = try #require(first["next_cursor"] as? String)
        let rows = try #require(first["conversations"] as? [[String: Any]])
        #expect(rows.first?["chat_rowid"] != nil)
        #expect(rows.first?["last_activity_normalized_seconds"] != nil)
        #expect(rows.first?["last_activity_normalized_nanoseconds"] != nil)

        let second = try payload(from: captureStdout {
            try Conversations.parse(["--limit", "100", "--cursor", cursor]).run(dependencies: deps)
        })
        #expect(second["next_cursor"] is NSNull)
        let secondRows = try #require(second["conversations"] as? [[String: Any]])
        let ids = Set((rows + secondRows).compactMap { $0["chat_rowid"] as? Int })
        #expect(ids.isSuperset(of: [1, 2, 3]))
    }

    @Test func groupDiscoveryUsesContactsAndPinsTheChosenChat() throws {
        let fx = try ChatFixture()
        let book = AddressBook(contacts: ["2125550101": "Alice", "12125550102": "Bob"],
                               details: ["2125550101": .init(firstName: "Alice", lastName: "", nickname: "Al", fullName: "Alice")])
        let path = fx.path
        let deps = MessagesCommandDependencies.fixture(book: book, makeChatDB: { book in
            try ChatDB(path: path, book: book, copyToTemp: false)
        })
        func resolve(_ args: [String]) throws -> [String: Any] {
            let result = try captureCommand { try ResolveGroup.parse(args).run(dependencies: deps) }
            try #require(result.exitCode == nil, "Group resolution failed: \(result.stdout)")
            return try payload(from: result.stdout)
        }
        let names = ["--contact", "Al", "--contact", "bob"]
        #expect(try resolve(names)["status"] as? String == "matched")
        #expect(try resolve(["--group-name", "Test Group"])["status"] as? String == "matched")
        #expect(try resolve(["--contact", "Ali", "--contact", "Bob"])["status"] as? String == "contact_unresolved")
        try fx.exec("INSERT INTO chat_handle_join VALUES (2,2),(2,3)")
        let ambiguous = try resolve(names)
        #expect(ambiguous["status"] as? String == "choose_chat")
        let candidates = try #require(ambiguous["candidates"] as? [[String: Any]])
        #expect(candidates.compactMap { $0["chat_guid"] as? String } == ["iMessage;+;chat999", "iMessage;+;chatEMPTY"])
        try fx.insertMessage(rowid: 101, guid: "older", text: "activity", chatRowid: 1, date: 900_000_000_000_000_000)
        try fx.insertMessage(rowid: 102, guid: "newer", text: "activity", chatRowid: 2, date: 900_000_000_000_000_001)
        let sorted = try #require(try resolve(names)["candidates"] as? [[String: Any]])
        #expect(sorted.compactMap { $0["chat_rowid"] as? Int } == [2, 1])
        try fx.exec("UPDATE chat SET display_name='Test Group' WHERE ROWID=2")
        #expect(try resolve(["--group-name", "test group"])["status"] as? String == "choose_chat")
        let saved = ["--chat-guid", "iMessage;+;chat999", "--handle", "+1 (212) 555-0101", "--handle", "+12125550102"]
        try fx.exec("UPDATE chat SET display_name='Renamed' WHERE ROWID=1")
        #expect(try resolve(saved)["status"] as? String == "matched")
        try fx.exec("INSERT INTO chat_handle_join VALUES (1,1)")
        #expect(try resolve(saved)["status"] as? String == "no_match")
        try fx.exec("DELETE FROM chat_handle_join WHERE chat_id=1 AND handle_id=1")
        try fx.exec("UPDATE chat SET guid=NULL WHERE ROWID=2")
        let missing = try resolve(names)
        #expect(missing["status"] as? String == "missing_guid")
        #expect((missing["candidates"] as? [[String: Any]])?.count == 2)
        try fx.exec("INSERT INTO chat(ROWID,guid,chat_identifier,service_name,display_name) VALUES (103,'iMessage;+;chat999','chat103','iMessage','Third')")
        try fx.exec("INSERT INTO chat_handle_join VALUES (103,2),(103,3)")
        for latest in [2, 103] {
            try fx.insertMessage(rowid: Int64(200 + latest), guid: "latest-\(latest)", text: "activity", chatRowid: Int64(latest), date: 930_000_000_000_000_000 + Int64(latest))
            let result = try captureCommand { try ResolveGroup.parse(names).run(dependencies: deps) }
            #expect(result.exitCode != nil)
        }
        try fx.exec("UPDATE chat SET guid='iMessage;+;chat999' WHERE ROWID=2")
        for args in [names, saved] {
            let result = try captureCommand { try ResolveGroup.parse(args).run(dependencies: deps) }
            #expect(result.exitCode != nil)
        }
    }

    @Test func groupRecencyUsesOnlyIntegerMembershipOnUntypedJoinTables() throws {
        let fx = try ChatFixture()
        try fx.exec("INSERT INTO chat_handle_join VALUES (2,2),(2,3)")
        try fx.exec("ALTER TABLE chat_message_join RENAME TO saved_membership")
        try fx.exec("CREATE TABLE chat_message_join(chat_id, message_id)")
        try fx.exec("UPDATE message SET date = ROWID * 100")
        try fx.exec("INSERT INTO chat_message_join VALUES (1,1),(2,2),('1',5),(1,'4')")
        let db = try ChatDB(path: fx.path, book: AddressBook(contacts: [:]), copyToTemp: false)
        let groups = try db.groupCandidates(guid: nil, name: nil, handles: ["+12125550101", "+12125550102"])
        #expect(groups.map(\.chat_rowid) == [2, 1])
        #expect(groups.map(\.last_activity) == [200, 100].map { MessageTime.date(fromRaw: $0) })
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func groupNameSelectionRequiresWellFormedStoredText(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.exec("ALTER TABLE chat RENAME COLUMN display_name TO original_name")
        try fx.exec("ALTER TABLE chat ADD COLUMN display_name")
        try fx.exec("UPDATE chat SET display_name=123 WHERE ROWID=1")
        func freshDB() throws -> ChatDB { try ChatDB(path: fx.path, book: AddressBook(contacts: [:]), copyToTemp: false) }
        #expect(try freshDB().groupCandidates(guid: nil, name: "123", handles: []).isEmpty)
        let broken = encoding == .littleEndian ? "00D8" : "D800"
        try fx.exec("UPDATE chat SET display_name=CAST(X'\(broken)' AS TEXT) WHERE ROWID=1")
        #expect(try freshDB().groupCandidates(guid: nil, name: "�", handles: []).isEmpty)
        let unnamed = try freshDB().groupCandidates(guid: "iMessage;+;chat999", name: nil, handles: [])
        #expect(unnamed.count == 1 && unnamed.first?.display_name == nil)
        try fx.exec("UPDATE chat SET display_name='Grøup' WHERE ROWID=1")
        #expect(try freshDB().groupCandidates(guid: nil, name: "GRØUP", handles: []).map(\.chat_rowid) == [1])
    }

    @Test func groupDiscoveryAndThreadReadsNeutralizeTerminalControlsOnlyInText() throws {
        let fx = try ChatFixture()
        let label = "fixture\u{1B}[31m"
        let multiline = label + "\niMessage;+;fabricated\nReply imposter\r\nContinue with --after-rowid 999"
        try fx.exec("UPDATE chat SET display_name='\(multiline)' WHERE ROWID=1")
        try fx.exec("INSERT INTO chat_handle_join VALUES (2,2),(2,3)")
        try fx.insertReplyTarget(rowid: 70, guid: "test-root", chatRowid: 1)
        try fx.insertReplyResult(rowid: 80, guid: "test-reply", text: multiline, chatRowid: 1, parentGUID: "test-root")
        let deps = replyDependencies(fx) { _ in Issue.record("read launched a worker"); return .timedOut }
        for group in [false, true] {
            let args = group ? ["--handle", "+12125550101", "--handle", "+12125550102"]
                             : ["--chat-guid", "iMessage;+;chat999", "--root-guid", "test-root", "--part-index", "2"]
            func run(_ opts: [String]) throws -> String {
                try captureStdout {
                    if group { try ResolveGroup.parse(opts).run(dependencies: deps) }
                    else { try ReplyRead.parse(opts).run(dependencies: deps) }
                }
            }
            let text = try run(args + ["--text"])
            #expect(text.contains("fixture^[[31m") && !text.contains("\u{1B}"))
            #expect(text.contains("\n    Reply imposter\n    Continue with --after-rowid 999"))
            #expect(!text.contains("\nReply imposter") && !text.contains("\nContinue with --after-rowid 999"))
            let data = try payload(from: run(args))
            #expect(text.contains("\n    iMessage;+;fabricated") && !text.contains("\niMessage;+;fabricated"))
            if group {
                #expect(data["status"] as? String == "choose_chat")
                let candidates = text.split(separator: "\n").filter { $0.hasPrefix("iMessage;+;") }
                #expect(candidates.count == 2)
            }
            let rows = try #require(data[group ? "candidates" : "replies"] as? [[String: Any]])
            #expect(rows.first?[group ? "display_name" : "body"] as? String == multiline)
        }
    }

    @Test func groupDiscoveryRequiresExplicitChoiceForSeveralContactAddresses() throws {
        let book = AddressBook(contacts: ["12125550101": "Alice", "alice@example.com": "Alice"])
        let deps = MessagesCommandDependencies.fixture(book: book, makeChatDB: { _ in
            throw AppleError.validation("ambiguous contact should return before opening Messages")
        })
        let result = try payload(from: captureStdout {
            try ResolveGroup.parse(["--contact", "Alice"]).run(dependencies: deps)
        })
        #expect(result["status"] as? String == "choose_address")
        let choices = try #require(result["contacts"] as? [[String: Any]])
        #expect(choices.first?["handles"] as? [String] == ["12125550101", "alice@example.com"])
    }

    @Test func historyCommandSelectsByRowidAndGuid() throws {
        let deps = fixtureDependencies(chat)
        let byRowid = try payload(from: captureStdout {
            try History.parse(["--chat-rowid", "3", "--limit", "100"]).run(dependencies: deps)
        })
        #expect(byRowid["chat_rowid"] as? Int == 3)
        #expect(byRowid["chat_guid"] as? String == "iMessage;-;+12125550100")
        let rowMessages = try #require(byRowid["messages"] as? [[String: Any]])
        let multichat = try #require(rowMessages.first { $0["rowid"] as? Int == 4 })
        #expect(multichat["selected_chat_rowid"] as? Int == 3)
        #expect(multichat["chat_guid"] as? String == "iMessage;-;+12125550100")

        let byGuid = try payload(from: captureStdout {
            try History.parse(["--chat-guid", "iMessage;+;chat999", "--limit", "100"])
                .run(dependencies: deps)
        })
        #expect(byGuid["chat_rowid"] as? Int == 1)
        let guidMessages = try #require(byGuid["messages"] as? [[String: Any]])
        #expect(guidMessages.first { $0["rowid"] as? Int == 4 }?["selected_chat_rowid"] as? Int == 1)
    }

    @Test func getCommandRequiresSelectedConversationMembership() throws {
        let deps = fixtureDependencies(chat)
        let output = try payload(from: captureStdout {
            try Get.parse(["--chat-rowid", "3", "--message-rowid", "4"]).run(dependencies: deps)
        })
        #expect(output["chat_rowid"] as? Int == 3)
        let message = try #require(output["message"] as? [String: Any])
        #expect(message["rowid"] as? Int == 4)
        #expect(message["selected_chat_rowid"] as? Int == 3)
        #expect(message["native_parts"] is NSNull)
        #expect(message["native_parts_available"] as? Bool == false)
        #expect(message["native_parts_reason"] as? String == "absent-blob")
        let availability = try #require(message["body_availability"] as? [String: Any])
        #expect(availability["status"] as? String == "available")

        let wrongChat = try captureCommand {
            try Get.parse(["--chat-rowid", "1", "--message-rowid", "1"]).run(dependencies: deps)
        }
        #expect(wrongChat.exitCode == AppleExit.notFound)
    }

    @Test(arguments: [false, true])
    func publicExactReadsAlwaysExposeNativeEditContext(_ hasSummary: Bool) throws {
        if hasSummary {
            try chat.exec("ALTER TABLE message ADD COLUMN message_summary_info")
            let data = try PropertyListSerialization.data(fromPropertyList: ["ep": [0]],
                                                          format: .binary, options: 0)
            let hex = data.map { String(format: "%02x", $0) }.joined()
            try chat.exec("UPDATE message SET message_summary_info=X'\(hex)' WHERE ROWID=1")
        }
        let deps = fixtureDependencies(chat)
        let getText = try captureStdout {
            try Get.parse(["--chat-rowid", "3", "--message-rowid", "1"]).run(dependencies: deps)
        }
        let historyText = try captureStdout {
            try History.parse(["--chat-rowid", "3", "--limit", "1"]).run(dependencies: deps)
        }
        #expect(try successEnvelope(from: getText)["schema_version"] as? Int == 1)
        #expect(try successEnvelope(from: historyText)["schema_version"] as? Int == 1)
        let message = try #require(payload(from: getText)["message"] as? [String: Any])
        let messages = try #require(payload(from: historyText)["messages"] as? [[String: Any]])
        let historyMessage = try #require(messages.first)
        #expect(message["rowid"] as? Int == historyMessage["rowid"] as? Int)
        #expect(message["body"] as? String == "hello from friend")
        #expect(message["native_status"] is [String: Any])
        let context = try #require(message["native_edit_context"] as? [String: Any])
        let historyContext = try #require(historyMessage["native_edit_context"] as? [String: Any])
        #expect(NSDictionary(dictionary: context).isEqual(to: historyContext))
        #expect(Set(context.keys) == ["date_edited", "date_retracted", "summary_info"])
        let summary = try #require(context["summary_info"] as? [String: Any])
        #expect(summary["status"] as? String == (hasSummary ? "available" : "missing-schema"))
        #expect(summary["status"] as? String != "not-requested")
        let date = try #require(context["date_edited"] as? [String: Any])
        #expect(date["status"] as? String == "missing-schema")
        #expect(date["raw"] is NSNull)
    }

    @Test(arguments: [0, 1, 2])
    func publicExactReadsAlwaysExposeNativeMentions(_ fixtureKind: Int) throws {
        if fixtureKind > 0 {
            let text = NSMutableAttributedString(string: "Alice")
            if fixtureKind == 2 {
                text.addAttribute(NSAttributedString.Key("__kIMMentionConfirmedMention"),
                                  value: "alice@example.com", range: .init(location: 0, length: 5))
            }
            let data = NSArchiver.archivedData(withRootObject: text)
            let hex = data.map { String(format: "%02x", $0) }.joined()
            try chat.exec("UPDATE message SET attributedBody=X'\(hex)' WHERE ROWID=1")
        }
        let deps = fixtureDependencies(chat)
        let get = try payload(from: captureStdout {
            try Get.parse(["--chat-rowid", "3", "--message-rowid", "1"]).run(dependencies: deps)
        })
        let history = try payload(from: captureStdout {
            try History.parse(["--chat-rowid", "3", "--limit", "1"]).run(dependencies: deps)
        })
        let message = try #require(get["message"] as? [String: Any])
        let messages = try #require(history["messages"] as? [[String: Any]])
        let context = try #require(message["native_mentions"] as? [String: Any])
        let historyContext = try #require(messages.first?["native_mentions"] as? [String: Any])
        #expect(NSDictionary(dictionary: context).isEqual(to: historyContext))
        #expect(Set(context.keys) == ["status", "reason", "text", "range_encoding", "entries"])
        #expect(context["status"] as? String == (fixtureKind == 0 ? "absent-blob" : "available"))
        #expect(context["range_encoding"] as? String == "utf-16")
        #expect(message["body"] as? String == "hello from friend")
        if fixtureKind == 2 {
            #expect(context["text"] as? String == "Alice")
            let entries = try #require(context["entries"] as? [[String: Any]])
            #expect(entries.count == 1 && entries.first?["identifier"] as? String == "alice@example.com")
        } else {
            #expect(context["text"] is NSNull)
            if fixtureKind == 0 { #expect(context["entries"] is NSNull) }
            else { #expect((context["entries"] as? [Any])?.isEmpty == true) }
        }
    }

    @Test func reactionInspectUsesExactTargetAndReportsCurrentOutgoing() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-heart", associatedGUID: "p:2/reaction-target",
                              type: 2000, date: fx.base + 11)
        let addressBookLoads = LockedBox(0)
        let path = fx.path
        let homePath = fx.homePath
        let deps = MessagesCommandDependencies.fixture(
            loadAddressBook: {
                addressBookLoads.withLock { $0 += 1 }
                return AddressBook(contacts: ["12125550199": "Should Not Load"])
            },
            makeChatDB: { _ in
                try ChatDB(path: path, book: AddressBook(), copyToTemp: false,
                           homeDirectoryForTilde: homePath)
            })

        let output = try payload(from: captureStdout {
            try ReactionInspect.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                       "--part-index", "2", "--row-limit", "10"])
                .run(dependencies: deps)
        })

        #expect(addressBookLoads.value == 0)
        #expect(output["status"] as? String == "ok")
        let target = try #require(output["target"] as? [String: Any])
        #expect(target["message_rowid"] as? Int == 70)
        #expect(target["part_index"] as? Int == 2)
        #expect(target["mutation_eligible"] as? Bool == true)
        let current = try #require(output["current_outgoing"] as? [String: Any])
        #expect(current["status"] as? String == "present")
        #expect(current["key"] as? String == "heart")
        let evidence = try #require(output["evidence"] as? [String: Any])
        #expect(evidence["row_limit"] as? Int == 10)
        #expect(evidence["rows_examined"] as? Int == 1)
    }

    @Test func reactionInspectTextOutputPreservesDetailedCompatibilityFormat() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-heart", associatedGUID: "p:2/reaction-target",
                              type: 2000, date: fx.base + 11)
        let deps = fixtureDependencies(fx)

        let text = try captureStdout {
            try ReactionInspect.parse(["--text", "--chat-rowid", "3", "--message-rowid", "70",
                                       "--part-index", "2", "--row-limit", "10"])
                .run(dependencies: deps)
        }

        #expect(text == "reaction status=ok current=heart part=2 eligible=true\n")
    }

    @Test func reactionsInspectCommandReportsBoundedRows() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-like", associatedGUID: "p:2/reaction-target",
                              type: 2001, date: fx.base + 10)
        try fx.insertReaction(rowid: 101, guid: "reaction-heart", associatedGUID: "p:2/reaction-target",
                              type: 2000, isFromMe: 0, date: fx.base + 11)
        let deps = fixtureDependencies(fx)

        let output = try payload(from: captureStdout {
            try ReactionInspect.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                       "--row-limit", "1"])
                .run(dependencies: deps)
        })

        let evidence = try #require(output["evidence"] as? [String: Any])
        #expect(evidence["row_limit"] as? Int == 1)
        #expect(evidence["rows_examined"] as? Int == 1)
        #expect(evidence["rows_capped"] as? Bool == true)
        let reasons = try #require(evidence["unknown_reasons"] as? [String])
        #expect(reasons.contains("reaction-row-limit-exceeded"))
        let current = try #require(output["current_outgoing"] as? [String: Any])
        #expect(current["status"] as? String == "unknown")
    }

    @Test func reactionsInspectValidationErrorsEmitJSONWithoutLiveDependencies() throws {
        try expectValidationError(
            try ReactionInspect.parse(["--chat-rowid", "3", "--chat-guid", "chat",
                                       "--message-rowid", "70"]),
            run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(
            try ReactionInspect.parse(["--chat-rowid", "3"]),
            run: { try $0.run(dependencies: .fixture()) })

        let dbLoads = LockedBox(0)
        let deps = MessagesCommandDependencies.fixture(makeChatDB: { _ in
            dbLoads.withLock { $0 += 1 }
            throw AppleError.upstream("reaction inspect should validate before database construction")
        })
        let badLimit = try captureCommand {
            try ReactionInspect.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                       "--row-limit", "0"])
                .run(dependencies: deps)
        }
        #expect(badLimit.exitCode == AppleExit.usage)
        let error = try errorPayload(from: badLimit.stdout)
        #expect(error["type"] as? String == AppleErrorType.validation)
        #expect((error["message"] as? String)?.contains("rowLimit must be between 1 and 10000") == true)

        let badPart = try captureCommand {
            try ReactionInspect.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                       "--part-index=-1"])
                .run(dependencies: deps)
        }
        #expect(badPart.exitCode == AppleExit.usage)
        let partError = try errorPayload(from: badPart.stdout)
        #expect(partError["type"] as? String == AppleErrorType.validation)
        #expect((partError["message"] as? String)?.contains("partIndex must be >= 0") == true)
        #expect(dbLoads.value == 0)
    }

    @Test(arguments: [false, true])
    func reactionPreflightRetainsImplicitOrExplicitSelection(_ explicit: Bool) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let path = fx.path, text = "apple-cli-test target"
        let full = commandNativeArchive(text, [(commandNativePartKey, NSNumber(value: 2),
                                               NSRange(location: 0, length: text.utf16.count))])
        let split = commandNativeArchive(text, [(commandNativePartKey, NSNumber(value: 2),
                                                commandReactionRange(text, "target"))])
        try replaceReplyAttributedBody(path: path, rowid: 70, body: full)
        let checked = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let payload = try JSONDecoder().decode(MessagesReactionWorkerPayload.self, from: #require(resolved.command.payload))
            let target = MessagesReactionWorkerTarget(databasePath: path)
            try target.validate(payload, deadline: action.deadline)
            try replaceReplyAttributedBody(path: path, rowid: 70, body: split)
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            if explicit {
                try target.validate(payload, deadline: action.deadline)
                #expect(try action.preflight(resolved, context) == .requiresMutation)
            } else {
                #expect(throws: MessagesReactionAXError.targetDrift) { try target.validate(payload, deadline: action.deadline) }
                #expect(throws: (any Error).self) { try action.preflight(resolved, context) }
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--reaction", "like",
                    "--experimental-ui-handoff", "--test-mode", "--execute"] + (explicit ? ["--part-index", "2"] : [])
        _ = try captureCommand { try ReactionSet.parse(args).run(dependencies: deps) }
        #expect(checked.value)
    }

    @Test(arguments: ["unchanged", "alias", "owner", "label", "guid", "chat", "participant", "style",
                      "membership", "participant-key", "BOM-participant", "generated-guid",
                      "duplicate-membership", "conflicting-duplicate", "at-edge-cap", "excess-duplicates"])
    func reactionWorkerChecksResolvedTargetAtDispatch(_ variation: String) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let path = fx.path
        let checked = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let bytes = try #require(resolved.command.payload)
            let payload = try JSONDecoder().decode(MessagesReactionWorkerPayload.self, from: bytes)
            let guardTarget = MessagesReactionWorkerTarget(databasePath: path)
            try guardTarget.validate(payload, deadline: action.deadline)
            let sql: String?
            switch variation {
            case "alias": sql = "UPDATE message SET guid='p:2/bp:reaction-target' WHERE ROWID=1"
            case "owner": sql = "UPDATE message SET is_from_me=1-is_from_me WHERE ROWID=70"
            case "label": sql = "UPDATE message SET text='other label' WHERE ROWID=70"
            case "guid": sql = "UPDATE message SET guid='other-guid' WHERE ROWID=70"
            case "chat": sql = "UPDATE chat SET guid='other-chat' WHERE ROWID=3"
            case "participant": sql = "UPDATE handle SET id='+12125550101' WHERE ROWID=1"
            case "style": sql = "UPDATE chat SET style=43 WHERE ROWID=3"
            case "membership": sql = "INSERT INTO chat_message_join VALUES (3,70.5)"
            case "duplicate-membership": sql = "INSERT INTO chat_message_join VALUES (3,70)"
            case "conflicting-duplicate": sql = "INSERT INTO chat_message_join VALUES (3,70),(4,70)"
            case "at-edge-cap", "excess-duplicates":
                let additional = variation == "at-edge-cap" ? 9_999 : 10_000
                sql = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<\(additional)) INSERT INTO chat_message_join SELECT 3,70 FROM n"
            case "participant-key": sql = "INSERT INTO chat_handle_join VALUES (3.5,1)"
            case "BOM-participant": sql = "UPDATE handle SET id=char(65279)||id WHERE ROWID=1"
            case "generated-guid":
                sql = "ALTER TABLE message RENAME COLUMN guid TO source_guid; ALTER TABLE message ADD COLUMN guid TEXT AS (source_guid)"
            default: sql = nil
            }
            if let sql {
                try execReplySQL(path: path, sql)
                if variation == "duplicate-membership" || variation == "at-edge-cap" {
                    try guardTarget.validate(payload, deadline: action.deadline)
                } else {
                    #expect(throws: MessagesReactionAXError.targetDrift) {
                        try guardTarget.validate(payload, deadline: action.deadline)
                    }
                }
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        }
        _ = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--execute", "--test-mode"]).run(dependencies: deps)
        }
        #expect(checked.value)
    }

    @Test(arguments: [false, true])
    func ambiguousReactionRefusesBeforeWorker(_ execute: Bool) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "synthetic-reaction", part: 0)
        let launched = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "0",
                    "--reaction", "like", "--test-mode", execute ? "--execute" : "--dry-run"]
        let result = try captureCommand { try ReactionSet.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == AppleExit.usage)
        #expect(!launched.value)
    }

    @Test func accountLookupFailureStopsReactionBeforeWorkerLaunch() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        var deps = reactionDependencies(fx) { _ in
            Issue.record("launched a worker after account lookup failed")
            return .timedOut
        }
        deps.messagesAutomationStateRoot = { throw AppleAutomationJournal.Error.unsafeStateDirectory }
        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--execute", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode != nil)
        #expect(try errorPayload(from: result.stdout)["message"] as? String == "unsafe-state-directory")
    }

    @Test(arguments: ["edge", "NUMERIC", "BLOB", "untyped"], [false, true])
    func malformedReactionHistoryRefusesBeforeWorker(_ declaration: String, _ remove: Bool) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "123")
        let numericReference = declaration != "edge"
        if numericReference {
            try fx.exec("ALTER TABLE message DROP COLUMN associated_message_guid")
            let affinity = declaration == "untyped" ? "" : declaration
            try fx.exec("ALTER TABLE message ADD COLUMN associated_message_guid " + affinity)
        }
        try fx.insertReaction(rowid: 100, guid: "seen", associatedGUID: numericReference ? "123" : "p:2/123",
                              type: 2001, date: fx.base, chatRowid: numericReference ? 3 : 1)
        if numericReference { try fx.exec("UPDATE message SET associated_message_guid=123 WHERE ROWID=100") }
        if !numericReference { try fx.exec("INSERT INTO chat_message_join VALUES ('3suffix',100)") }
        let launched = LockedBox(false)
        let deps = reactionDependencies(fx, launchObservedWorker: { _ in
            launched.withLock { $0 = true }
            return .timedOut
        })
        let selector = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2"]
        let inspection = try payload(from: captureStdout {
            try ReactionInspect.parse(selector).run(dependencies: deps)
        })
        let evidence = try #require(inspection["evidence"] as? [String: Any])
        let reason = numericReference ? "invalid-reaction-event-reference" : "invalid-reaction-event-membership"
        #expect(evidence["unknown_reasons"] as? [String] == [reason])
        let args = selector + ["--reaction", "like", "--test-mode", "--execute"]
        let result = try captureCommand {
            if remove { try ReactionRemove.parse(args).run(dependencies: deps) }
            else { try ReactionSet.parse(args).run(dependencies: deps) }
        }
        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["message"] as? String == "message reaction target is not mutation-eligible")
        #expect(!launched.value)
    }

    @Test(arguments: [false, true], [false, true])
    func reactionPreflightRefusesHistoryThatChangesAfterResolution(_ remove: Bool, _ targetLink: Bool) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "outside-event", associatedGUID: "p:2/reaction-target",
                              type: 2001, date: fx.base, chatRowid: 1)
        let path = fx.path
        let refused = LockedBox(false)
        let deps = reactionDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            guard case .requiresMutation = try action.preflight(resolved, context) else {
                throw ReactionTestFailure("clean history should permit handoff")
            }
            let edge = targetLink ? "(1, 70.25)" : "('3suffix', 100)"
            try execReplySQL(path: path, "INSERT INTO chat_message_join VALUES " + edge)
            do {
                _ = try action.preflight(resolved, context)
                Issue.record("changed reaction history permitted handoff")
            } catch {
                refused.withLock { $0 = String(describing: error) == "target-drift" }
            }
            return .requestNotSent("synthetic preflight check")
        })
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                    "--reaction", "like", "--test-mode", "--execute"]
        _ = try captureCommand {
            if remove { try ReactionRemove.parse(args).run(dependencies: deps) }
            else { try ReactionSet.parse(args).run(dependencies: deps) }
        }
        #expect(refused.value)
    }

    @Test func reactionSetDryRunDoesNotLaunchObservedWorkerOrCreateJournal() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let launched = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }

        let output = try payload(from: captureStdout {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--dry-run", "--test-mode"])
                .run(dependencies: deps)
        })

        #expect(output["dry_run"] as? Bool == true)
        #expect(output["executed"] as? Bool == false)
        #expect(output["desired_reaction_key"] as? String == "like")
        #expect(launched.value == false)
    }

    @Test func reactionSandboxRequiresLabeledSingleAllowedParticipant() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target", text: "plain target")
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"])

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--dry-run", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.permissionDenied)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.safetyViolation)
        #expect(error["sandbox"] as? Bool == true)
    }

    @Test(arguments: ["--dry-run", "--execute"])
    func reactionSandboxRejectsOpaqueParticipantWithAllowedDigits(_ mode: String) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.exec("UPDATE handle SET id='merchant12125550100' WHERE ROWID=1")
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { _ in
            Issue.record("refused reaction launched a worker")
            return .timedOut
        }
        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", mode, "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.permissionDenied)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.safetyViolation)
        #expect(error["sandbox"] as? Bool == true)
    }

    @Test(arguments: ["43", "99", "45.5", "NULL", "'bogus'"])
    func reactionSandboxRequiresKnownDirectStyle(_ styleSQL: String) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.exec("UPDATE chat SET style=\(styleSQL) WHERE ROWID=3")
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { _ in
            Issue.record("refused sandbox reaction launched worker")
            return .timedOut
        }
        for mode in ["--dry-run", "--execute"] {
            let result = try captureCommand {
                try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", mode, "--test-mode"])
                    .run(dependencies: deps)
            }
            #expect(result.exitCode == AppleExit.permissionDenied)
            let error = try errorPayload(from: result.stdout)
            #expect(error["sandbox"] as? Bool == true)
        }
    }

    @Test(arguments: ["resolve", "preflight"])
    func reactionSandboxRechecksDirectStyleUnderLock(_ stage: String) throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let path = fx.path
        let refused = LockedBox(false)
        let deps = reactionDependencies(fx) { action in
            do {
                if stage == "resolve" { try execReplySQL(path: path, "UPDATE chat SET style=43 WHERE ROWID=3") }
                let resolved = try action.resolve()
                if stage == "preflight" { try execReplySQL(path: path, "UPDATE chat SET style=43 WHERE ROWID=3") }
                _ = try action.preflight(resolved, .init(deadline: action.deadline, isCancelled: { false }))
                Issue.record("sandbox accepted a direct-to-group transition")
            } catch let error as AppleError {
                refused.withLock { $0 = error.type == AppleErrorType.safetyViolation && error.sandbox == true }
            }
            return .requestNotSent("synthetic style transition")
        }
        _ = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--execute", "--test-mode"]).run(dependencies: deps)
        }
        #expect(refused.value)
    }

    @Test func reactionProductionDryRunAllowsExactGroupTargets() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target", chatRowid: 1)
        let deps = reactionDependencies(fx)

        let output = try payload(from: captureStdout {
            try ReactionSet.parse(["--chat-rowid", "1", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--dry-run"])
                .run(dependencies: deps)
        })

        #expect(output["dry_run"] as? Bool == true)
        #expect(output["executed"] as? Bool == false)
        #expect(output["desired_reaction_key"] as? String == "like")
    }

    @Test func reactionNoOpRunsThroughObservedLauncherPendingGate() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-like", associatedGUID: "p:2/reaction-target",
                              type: 2001, date: fx.base + 11)
        let sawAction = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            sawAction.withLock { $0 = true }
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected DB no-op: \(verification)")
            case .requiresMutation:
                let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
                                              category: .ack, detail: "reaction-set-unchanged-verified")
                let verification = try #require(try action.verify(resolved, response, context))
                return .observedState(operationID: UUID(uuidString: "10101010-1010-4010-8010-101010101010")!,
                                      verification: verification)
            }
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)

        #expect(sawAction.value == true)
        #expect(output["dry_run"] as? Bool == false)
        #expect(output["executed"] as? Bool == true)
        #expect(output["observed_state"] as? String == "observedState")
        #expect(output["verification_source"] as? String == "ui_selected_state_and_database_identity")
        #expect(output["reaction_changed"] as? Bool == false)
    }

    @Test func reactionExecuteRequiresAccessibilityAfterNoOpPreflight() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let attemptedHandoff = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"],
                                        accessibilityTrusted: false) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            do {
                switch try action.preflight(resolved, context) {
                case .alreadyInDesiredState:
                    throw ReactionTestFailure("accessibility is not required for a no-op")
                case .requiresMutation:
                    attemptedHandoff.withLock { $0 = true }
                    return .timedOut
                }
            } catch {
                return .requestNotSent(String(describing: error))
            }
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.permissionDenied)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.permissionDenied)
        #expect(error["status"] as? String == "accessibility_not_trusted")
        #expect(attemptedHandoff.value == false)
    }

    @Test func reactionExecuteBindsWorkerPayloadAndVerifiesFreshDatabaseState() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let observedCommand = LockedBox<WorkerCommand?>(nil)
        let operationID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            observedCommand.withLock { $0 = resolved.command }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected reaction no-op: \(verification)")
            case .requiresMutation:
                break
            }
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID,
                                          nonce: operationID, category: .ack,
                                          detail: "reaction-set-changed-verified")
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil)
        let output = try payload(from: result.stdout)

        let command = try #require(observedCommand.value)
        #expect(command.name == "messages.reaction.set")
        let payloadData = try #require(command.payload)
        let workerPayload = try JSONDecoder().decode(MessagesReactionWorkerPayload.self, from: payloadData)
        #expect(workerPayload.operation == .set)
        #expect(workerPayload.chatGUID == "iMessage;-;+12125550100")
        #expect(workerPayload.messageGUID == "reaction-target")
        #expect(workerPayload.nativePartIndex == 2)
        #expect(workerPayload.nativePartGUID == "p:2/reaction-target")
        #expect(output["dry_run"] as? Bool == false)
        #expect(output["executed"] as? Bool == true)
        #expect(output["operation_id"] as? String == operationID.uuidString)
        #expect(output["observed_state"] as? String == "observedState")
        #expect(output["verification_source"] as? String == "ui_selected_state_and_database_identity")
        #expect(output["reaction_changed"] as? Bool == true)
        let inspect = try #require(output["inspect"] as? [String: Any])
        let current = try #require(inspect["current_outgoing"] as? [String: Any])
        #expect(current["status"] as? String == "absent")
    }

    @Test func reactionExperimentalHandoffFlagBindsPayloadAndOutputMode() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let observedCommand = LockedBox<WorkerCommand?>(nil)
        let operationID = UUID(uuidString: "12121212-1212-4121-8121-121212121212")!
        let reactionDBPath = fx.path
        let reactionDate = fx.base + 12
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            observedCommand.withLock { $0 = resolved.command }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            guard case .requiresMutation = try action.preflight(resolved, context) else {
                throw ReactionTestFailure("unexpected no-op")
            }
            try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "reaction-like",
                                  associatedGUID: "p:2/reaction-target", type: 2001,
                                  date: reactionDate)
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID,
                                          nonce: operationID, category: .ack,
                                          detail: "reaction-set-changed-verified")
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--experimental-ui-handoff", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        let command = try #require(observedCommand.value)
        let payloadData = try #require(command.payload)
        let workerPayload = try JSONDecoder().decode(MessagesReactionWorkerPayload.self, from: payloadData)

        #expect(workerPayload.experimentalUIHandoff == true)
        #expect(output["targeting_mode"] as? String == "experimental_ui_handoff")
        #expect((output["limitation"] as? String)?.contains("cannot prove original message continuity after modal") == true)
    }

    @Test func reactionVerificationRejectsBareUnknownOrWrongOperationAckDetails() throws {
        for detail in [nil, "reaction-remove-changed-verified", "reaction-set-unknown-verified"] as [String?] {
            let fx = try ChatFixture()
            try fx.addReactionColumns()
            try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
            let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
                let resolved = try action.resolve()
                let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                guard case .requiresMutation = try action.preflight(resolved, context) else {
                    throw ReactionTestFailure("unexpected no-op")
                }
                let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
                                              category: .ack, detail: detail)
                if try action.verify(resolved, response, context) != nil {
                    throw ReactionTestFailure("unexpectedly accepted ACK detail")
                }
                return .verificationFailed
            }

            let result = try captureCommand {
                try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                       "--reaction", "like", "--test-mode"])
                    .run(dependencies: deps)
            }
            #expect(result.exitCode == AppleExit.upstream)
        }
    }

    @Test func reactionImplicitRemoveRequiresSelectorWhenDatabaseHasNoOutgoingReaction() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"])

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                      "--part-index", "2", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.usage)
    }

    private var groupSendArguments: [String] {
        ["--chat-guid", "iMessage;+;chat999", "--message-guid", "reply-root", "--part-index", "2",
         "--execute", "--witness-reply-guid", "reply-selected",
         "--expected-handle", "+12125550101", "--expected-handle", "+12125550102"]
    }

    private func witnessedGroupFixture() throws -> ChatFixture {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        try fx.exec("UPDATE chat_message_join SET chat_id=1 WHERE message_id IN (70,71)")
        try fx.exec("UPDATE message SET text='distinct existing group reply' WHERE ROWID=71")
        return fx
    }

    @Test(arguments: [false, true], [false, true])
    func witnessedGroupRefusesAnAttachmentBearingRootBeforeHandoff(preview: Bool, fileAttribute: Bool) throws {
        let fx = try witnessedGroupFixture()
        let text = "apple-cli-test target"
        let range = NSRange(location: 0, length: text.utf16.count)
        let body = commandNativeArchive(text, [(commandNativePartKey, NSNumber(value: 2), range),
                                              (commandNativeFileKey, "root-file", range)])
        if fileAttribute { try replaceReplyAttributedBody(path: fx.path, rowid: 70, body: body) }
        try fx.exec("INSERT INTO attachment(ROWID,guid) VALUES(900,'root-file'); INSERT INTO message_attachment_join VALUES(70,900)")
        let args = ["--chat-guid", "iMessage;+;chat999", "--message-guid", "reply-root", "--part-index", "2",
                    "--witness-reply-guid", "reply-selected", "--expected-handle", "+12125550101",
                    "--expected-handle", "+12125550102", "--body", "fresh content",
                    preview ? "--dry-run" : "--execute"]
        let deps = replyDependencies(fx) { _ in Issue.record("Unsupported group root launched worker"); return .timedOut }
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == AppleExit.usage)
        #expect(result.stdout.contains("text root part without an attachment"))
        if preview {
            let addressOnly = Array(args.prefix(6)) + ["--body", "fresh content", "--dry-run"]
            let resolved = try captureCommand { try ReplySend.parse(addressOnly).run(dependencies: deps) }
            #expect(resolved.exitCode == nil)
            #expect(resolved.stdout.contains("without establishing send eligibility"))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func groupReplyPreviewResolvesExactTarget(nested: Bool, file: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        try fx.exec("UPDATE chat_message_join SET chat_id=1 WHERE message_id IN (70,71)")
        let path = try scratch.directory().appendingPathComponent("apple-cli-test-group.txt")
        try Data("group preview".utf8).write(to: path)
        let launched = LockedBox(false)
        let deps = replyDependencies(fx) { _ in launched.withLock { $0 = true }; return .timedOut }
        let args = ["--chat-guid", "iMessage;+;chat999", "--message-guid", nested ? "reply-selected" : "reply-root",
                    "--part-index", "2", "--dry-run"] + (file ? ["--file", path.path] : ["--body", "group preview"])
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        let target = try #require(output["target"] as? [String: Any])
        #expect(output["executed"] as? Bool == false)
        #expect(target["participant_count"] as? Int == 2)
        #expect(target["participant_handle"] == nil)
        #expect(target["message_rowid"] as? Int == (nested ? 71 : 70))
        #expect(target["native_part"] as? Int == 2)
        let root = try #require(target["thread_root"] as? [String: Any])
        #expect(root["message_guid"] as? String == "reply-root")
        if file {
            let attachment = try #require(output["attachment"] as? [String: Any])
            #expect(attachment["basename"] as? String == path.lastPathComponent)
        }
        #expect(!result.stdout.contains("+12125550101") && !result.stdout.contains("+12125550102"))
        #expect(!launched.value)
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    @Test func groupReplyBindingIgnoresJoinOrderAndDetectsRosterDrift() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", chatRowid: 1)
        func current() throws -> ChatDB.ExactReplyTarget {
            var db = try ChatDB(path: fx.path, book: AddressBook(), copyToTemp: false)
            return try db.exactReplyTarget(chat: .rowid(1), message: .rowid(70), partIndex: 2, allowingGroupTarget: true)
        }
        let original = try current()
        try fx.exec("DELETE FROM chat_handle_join WHERE chat_id=1")
        try fx.exec("INSERT INTO chat_handle_join VALUES (1,3),(1,2)")
        #expect(try current().matchesConversation(original))
        try fx.exec("UPDATE chat_handle_join SET handle_id=1 WHERE chat_id=1 AND handle_id=2")
        #expect(try !current().matchesConversation(original))
    }

    @Test(arguments: [["--dry-run", "--test-mode"], ["--execute"],
                      ["--execute", "--test-mode"]], [false, true])
    func groupReplyWithoutWitnessDoesNotLaunchWorker(_ posture: [String], file: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", chatRowid: 1)
        let launched = LockedBox(false)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550101", "+12125550102"]) { _ in
            launched.withLock { $0 = true }; return .timedOut
        }
        let attachment = try scratch.directory().appendingPathComponent("apple-cli-test-group.txt")
        if file { try Data("apple-cli-test file".utf8).write(to: attachment) }
        let content = file ? ["--file", attachment.path] : ["--body", "apple-cli-test reply"]
        let args = ["--chat-rowid", "1", "--message-rowid", "70", "--part-index", "2"] + content + posture
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode != nil)
        #expect(!launched.value)
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    @Test(arguments: [false, true], ["row", "body", "author"])
    func groupReplyRefusesChangedWitnessBeforeHandoff(file: Bool, change: String) throws {
        let fx = try witnessedGroupFixture()
        let path = fx.path
        let attempted = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            attempted.withLock { $0 = true }
            let mutation = switch change {
            case "row": "UPDATE message SET ROWID=72 WHERE ROWID=71; UPDATE chat_message_join SET message_id=72 WHERE message_id=71"
            case "author": "UPDATE message SET is_from_me=0 WHERE ROWID=71"
            default: "UPDATE message SET text='replacement group reply' WHERE ROWID=71"
            }
            try execReplySQL(path: path, mutation)
            #expect(throws: Error.self) { _ = try action.resolve() }
            return .verificationFailed
        })
        let attachment = try scratch.directory().appendingPathComponent("apple-cli-test-group.txt")
        if file { try Data("synthetic file".utf8).write(to: attachment) }
        let args = groupSendArguments
        let content = file ? ["--file", attachment.path] : ["--body", "test reply"]
        let result = try captureCommand { try ReplySend.parse(args + content).run(dependencies: deps) }
        #expect(attempted.value)
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test(arguments: [false, true].flatMap { file in
        (["expected", "timeout", "cancelled", "verification", "bad-draft", "preflight", "protocol", "wrong-service-ack", "wrong-service-lost"] + (file ? ["clipboard", "sent"] : ["old-date", "future-date"])).map { (file, $0) }
    })
    func groupCommandVerifiesReplyAndDurableFileDisposition(file: Bool, resultKind: String) throws {
        let wrongService = resultKind.hasPrefix("wrong-service-")
        let uncertain = !["expected", "sent", "old-date", "future-date"].contains(resultKind)
        let fx = try witnessedGroupFixture()
        let path = fx.path, base = fx.base, home = fx.homePath
        let fileURL = try scratch.directory().appendingPathComponent("apple-cli-test-reply.txt")
        let bytes = Data("fixture attachment".utf8)
        try bytes.write(to: fileURL)
        let stagedFile = LockedBox<String?>(nil)
        let handoffs = LockedBox(0)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                let resolved = try action.resolve()
                let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                #expect(try action.preflight(resolved, context) == .requiresMutation)
                let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: #require(resolved.command.payload))
                #expect(request.threadWitness?.childGUID == "reply-selected")
                let operation = try lease.begin(resolved.journalRequest)
                try lease.markUncertainAfterHandoff(operationID: operation)
                handoffs.withLock { $0 += 1 }
                if file {
                    let draft = try #require(request.attachmentDraft)
                    stagedFile.withLock { $0 = draft.copyPath }
                    switch resultKind {
                    case "preflight": return .childRefusedOrFailed("target-drift-preflight")
                    case "protocol": return .protocolViolation("target-drift-preflight")
                    case "timeout": return .timedOut
                    case "cancelled": return .cancelled
                    case "verification": return .verificationFailed
                    case "clipboard": return .childRefusedOrFailed("reply-attachment-clipboard-drift")
                    case "bad-draft": return .childRefusedOrFailed(try Self.serializedPreReturnRefusal("reply-attachment-draft-unverified"))
                    default: break
                    }
                    let unexpectedACK = WorkerResponse(schemaVersion: 1, operationID: operation, nonce: UUID(), category: .ack,
                                                       detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
                    #expect(try action.verify(resolved, unexpectedACK, context) == nil)
                    if resultKind == "sent" || wrongService {
                        let filename = "Library/Messages/Attachments/zz/group-file.bin"
                        let saved = URL(fileURLWithPath: home).appendingPathComponent(filename)
                        try FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try bytes.write(to: saved)
                        try insertAttachmentReplyResultRow(path: path, rowid: 1000, guid: "group-sent", attachmentRowid: 900,
                            attachmentGUID: "group-file", filename: "~/" + filename, totalBytes: bytes.count, base: base,
                            chatRowid: 1, parentGUID: "reply-root")
                    } else {
                        return .childRefusedOrFailed(try Self.serializedPreReturnRefusal("reply-attachment-draft-unverified"))
                    }
                } else {
                    switch resultKind {
                    case "preflight": return .childRefusedOrFailed("target-drift-preflight")
                    case "protocol": return .protocolViolation("target-drift-preflight")
                    case "timeout": return .timedOut
                    case "cancelled": return .cancelled
                    case "verification": return .verificationFailed
                    case "bad-draft": return .childRefusedOrFailed(try Self.serializedPreReturnRefusal("reply-composer-text-mismatch"))
                    default: break
                    }
                    try insertReplyResultRow(path: path, rowid: 1000, guid: "group-sent", text: "fresh content",
                                             base: base, chatRowid: 1, parentGUID: "reply-root")
                }
                if resultKind == "old-date" || resultKind == "future-date" {
                    let date: Int64 = resultKind == "old-date" ? 1 : Int64.max
                    try execReplySQL(path: path, "UPDATE message SET date=\(date) WHERE ROWID=1000")
                }
                let ack = WorkerResponse(schemaVersion: 1, operationID: operation, nonce: UUID(), category: .ack,
                                         detail: resultKind == "old-date" ? MessagesReplySendACKDetail.retainedEmptyCancelledVerified
                                                                          : MessagesReplySendACKDetail.alreadyRestoredVerified)
                if wrongService {
                    try execReplySQL(path: path, "UPDATE message SET service='SMS' WHERE ROWID=1000")
                    if resultKind == "wrong-service-lost" { return .timedOut }
                    #expect(try action.verify(resolved, ack, context) == nil)
                    return .verificationFailed
                }
                let verification = try #require(try action.verify(resolved, ack, context))
                if let copy = stagedFile.value { #expect(FileManager.default.fileExists(atPath: copy)) }
                try lease.recordObservedState(operationID: operation)
                #expect(try lease.loadSnapshot().receipts.last?.operationID == operation)
                return .observedState(operationID: operation, verification: verification)
            }
        })
        let args = groupSendArguments
        let result = try captureCommand {
            try ReplySend.parse(args + (file ? ["--file", fileURL.path] : ["--body", "fresh content"])).run(dependencies: deps)
        }
        #expect(handoffs.value == 1)
        let state = try Self.replyState(home)
        let pending = uncertain || (file && resultKind == "expected")
        #expect((state.pending != nil) == (pending))
        #expect(state.receipts.map(\.disposition) == (pending ? [] : [.observedState]))
        if file { #expect(FileManager.default.fileExists(atPath: try #require(stagedFile.value)) == (pending)) }
        if file && pending {
            let copy = try #require(stagedFile.value)
            let diagnostic = try #require(try errorPayload(from: result.stdout)["message"] as? String)
            #expect(diagnostic.contains(URL(fileURLWithPath: copy).deletingLastPathComponent().path))
            if resultKind == "expected" {
                let pending = try #require(state.pending)
                let flags = ["--op-id", pending.operationID.uuidString]
                for (suffix, permitted) in [(["--execute"], false), (["--dry-run", "--acknowledge-possible-late-effects"], true),
                                            (["--execute", "--acknowledge-possible-late-effects"], true)] {
                    let recovery = try TestEnvironment.withoutWriteModeOverrides {
                        try captureCommand { try MessagesAutomationRecover.parse(flags + suffix).run(dependencies: deps) }
                    }
                    #expect((recovery.exitCode == nil) == permitted)
                    let snapshot = try readReactionJournalSnapshot(root: home + "/messages-automation")
                    #expect((snapshot.pending == nil) == (permitted && suffix.contains("--execute")))
                    #expect(try Data(contentsOf: URL(fileURLWithPath: copy)) == bytes)
                }
            }
        }
        if pending {
            #expect(result.exitCode == AppleExit.upstream)
            if resultKind == "preflight" {
                let db = try SQLiteReader(path: fx.path)
                #expect(try db.rows("SELECT ROWID FROM message WHERE guid='group-sent'", []).isEmpty)
                let journal = try readReactionJournalSnapshot(root: home + "/messages-automation")
                #expect(journal.pending != nil && journal.receipts.isEmpty)
                #expect(!result.stdout.contains("No request reached the reply worker"))
                #expect(result.stdout.contains("The send may have occurred"))
                if file {
                    let staged = try #require(stagedFile.value)
                    let directory = URL(fileURLWithPath: staged).deletingLastPathComponent().path
                    let detail = try #require(try errorPayload(from: result.stdout)["message"] as? String)
                    #expect(detail.hasSuffix("Private staging directory for this request: " + directory))
                    #expect(try Data(contentsOf: URL(fileURLWithPath: staged)) == bytes)
                }
            } else if wrongService {
                #expect(!result.stdout.contains("showed one matching outgoing reply"))
                #expect(result.stdout.contains("Do not resend"))
                #expect(state.receipts.isEmpty && state.pending != nil)
            } else if file {
                let expected = resultKind == "bad-draft" ? "The worker received the request but did not attempt to send the reply" : (uncertain ? "The send may have occurred" : "The worker received the request but did not attempt to send the reply")
                #expect(result.stdout.contains(expected))
                #expect(result.stdout.contains("send may have occurred") == (uncertain && resultKind != "bad-draft"))
                if resultKind == "clipboard" {
                    #expect(result.stdout.contains("reply-attachment-clipboard-drift") && result.stdout.contains("Do not resend"))
                    #expect(!result.stdout.contains("The worker received the request but did not attempt to send the reply"))
                }
                #expect(!result.stdout.contains("press Send yourself"))
            } else {
                let expected = ["timeout": "timed out", "cancelled": "was cancelled",
                                "verification": "could not verify completion", "bad-draft": "reply-composer-text-mismatch",
                                "protocol": "target-drift-preflight"]
                #expect(result.stdout.contains(try #require(expected[resultKind])))
                #expect(result.stdout.contains("The send may have occurred. Do not resend.") == (resultKind != "bad-draft"))
                #expect(result.stdout.contains("imessage-cli undo-send OUTGOING_MESSAGE_GUID") == (resultKind != "bad-draft"))
                #expect(result.stdout.contains("The worker received the request but did not attempt to send the reply") == (resultKind == "bad-draft"))
            }
        } else {
            let output = try payload(from: result.stdout)
            #expect(result.exitCode == nil)
            #expect(output["sent_message_guid"] as? String == "group-sent")
            #expect(output["parent_message_guid"] as? String == "reply-root")
            #expect(output["parent_native_part"] as? Int == 2)

        }
    }

    @Test(arguments: ["error", "is_sent", "cache_has_attachments", "guid", "filename", "total_bytes"])
    func groupFileRequiresReceiptSchemaBeforeStaging(_ missing: String) throws {
        let fx = try witnessedGroupFixture()
        let table = ["guid", "filename", "total_bytes"].contains(missing) ? "attachment" : "message"
        try fx.exec("ALTER TABLE \(table) DROP COLUMN \(missing)")
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("fixture".utf8).write(to: file)
        let args = groupSendArguments + ["--file", file.path]
        let deps = replyDependencies(fx) { _ in
            Issue.record("Cannot stage against an unqualified send schema")
            return .verificationFailed
        }
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains(missing))
    }

    @Test func witnessedDirectReplyChecksRecipientAndSavedThread() throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let child = "distinct previously saved child"
        try fx.exec("UPDATE message SET text='distinct previously saved child', attributedBody=NULL WHERE ROWID=71")
        let root = "apple-cli-test target"
        let witness = try ReplyThreadWitness(childRowID: 71, childGUID: "reply-selected", childIsFromMe: true,
            childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: child).value, directChat: true)
        let request = try MessagesReplySendRequest(chatGUID: "iMessage;-;+12125550100", messageGUID: "reply-root",
            nativePartIndex: 2, nativePartGUID: "p:2/reply-root", expectedChatRowID: 3, expectedMessageRowID: 70, highwater: 71,
            expectedParticipantHandles: ["+12125550100"], expectedIsFromMe: false,
            expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: root).value,
            expectedBodyUTF8Length: root.utf8.count, requiredBodyPrefix: "apple-cli-test",
            text: "apple-cli-test reply", sandboxPrefix: "apple-cli-test", threadWitness: witness)
        let decoded = try JSONDecoder().decode(MessagesReplySendRequest.self, from: request.workerPayloadData())
        #expect(decoded == request)
        let worker = MessagesReplyWorkerTarget(databasePath: fx.path)
        // Row 3 in the shared history fixture intentionally contains an incomplete archive.
        #expect(throws: MessagesReplyComposerAXError.unknownArchive) {
            try worker.validate(decoded, deadline: .millisecondsFromNow(5000))
        }
        try fx.exec("UPDATE message SET text='unrelated stored text', attributedBody=NULL WHERE ROWID=3")
        try worker.validate(decoded, deadline: .millisecondsFromNow(5000))
        try fx.exec("UPDATE message SET service='SMS' WHERE ROWID=70")
        #expect(throws: (any Error).self) { try worker.validate(decoded, deadline: .millisecondsFromNow(5000)) }
        try fx.exec("UPDATE message SET service='iMessage' WHERE ROWID=70")
        let args = ["--chat-guid", request.chatGUID, "--message-guid", request.messageGUID, "--part-index", "2",
                    "--dry-run", "--body", "apple-cli-test reply", "--witness-reply-guid", witness.childGUID,
                    "--expected-handle"]
        let deps = replyDependencies(fx)
        let good = try captureCommand { try ReplySend.parse(args + ["+12125550100"]).run(dependencies: deps) }
        #expect(good.exitCode == nil)
        let wrong = try captureCommand { try ReplySend.parse(args + ["+12125550199"]).run(dependencies: deps) }
        #expect(wrong.exitCode != nil)
        try fx.exec("UPDATE message SET thread_originator_part='3:0' WHERE ROWID=71")
        #expect(throws: MessagesReplyComposerAXError.targetDrift) {
            try worker.validate(decoded, deadline: .millisecondsFromNow(5000))
        }
    }

    @Test func groupReplyBindsTheWitnessAndEveryParticipant() throws {
        let fx = try witnessedGroupFixture()
        let deps = replyDependencies(fx)
        let args = ["--chat-guid", "iMessage;+;chat999", "--message-guid", "reply-root", "--part-index", "2",
                    "--dry-run", "--body", "test reply", "--witness-reply-guid", "reply-selected"]
        let roster = ["--expected-handle", "+12125550101", "--expected-handle", "+12125550102"]
        let accepted = try captureCommand { try ReplySend.parse(args + roster).run(dependencies: deps) }
        #expect(accepted.exitCode == nil, "Expected a verified preview: \(accepted.stdout)")
        for invalid in [args, args + Array(roster.prefix(2)),
                        Array(args.dropLast()) + ["missing-reply"] + roster,
                        args + ["--expected-handle", "+12125550101", "--expected-handle", "+12125550101"]] {
            let result = try captureCommand { try ReplySend.parse(invalid).run(dependencies: deps) }
            #expect(result.exitCode != nil)
        }
        try fx.exec("UPDATE message SET text=(SELECT text FROM message WHERE ROWID=70)||' quoted' WHERE ROWID=71")
        let overlapping = try captureCommand { try ReplySend.parse(args + roster).run(dependencies: deps) }
        #expect(overlapping.exitCode != nil)
        #expect(overlapping.stdout.contains("Neither may contain the other"))
        let root = "apple-cli-test target"
        let partial = commandNativeArchive(root, [(commandNativePartKey, NSNumber(value: 2), commandReactionRange(root, "target"))])
        let bytes = partial.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET text='distinct existing group reply' WHERE ROWID=71; UPDATE message SET attributedBody=X'\(bytes)' WHERE ROWID=70")
        let partialRoot = try captureCommand { try ReplySend.parse(args + roster).run(dependencies: deps) }
        #expect(partialRoot.exitCode != nil)
        #expect(partialRoot.stdout.contains("single-part thread root"))
    }

    @Test func directSMSReplyHasAddressOnlyPreviewAndRefusesExecution() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", chatRowid: 3)
        try fx.exec("UPDATE message SET service='SMS' WHERE ROWID=70")
        let deps = replyDependencies(fx, launchObservedWorker: { _ in
            Issue.record("An SMS target must never reach the reply worker")
            return .verificationFailed
        })
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2", "--body", "apple-cli-test reply"]
        let preview = try captureCommand { try ReplySend.parse(args + ["--dry-run"]).run(dependencies: deps) }
        #expect(preview.exitCode == nil)
        let plain = try captureCommand { try ReplySend.parse(args + ["--dry-run", "--text"]).run(dependencies: deps) }
        #expect(plain.exitCode == nil && plain.stdout.contains("Send eligibility remains unverified"))
        let live = try captureCommand { try ReplySend.parse(args + ["--execute"]).run(dependencies: deps) }
        #expect(live.exitCode == AppleExit.usage)
        #expect(live.stdout.contains("a direct reply requires an exact iMessage conversation and message"))
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    @Test(arguments: ["UPDATE chat SET service_name='SMS' WHERE ROWID=1",
                      "UPDATE message SET service='RCS' WHERE ROWID=70",
                      "UPDATE chat SET guid='iMessage;+;chat999' WHERE ROWID=2",
                      "INSERT INTO message(ROWID,guid) VALUES(100,'reply-target')",
                      "INSERT INTO chat_message_join VALUES(3,70)",
                      "INSERT INTO chat_message_join VALUES(3,'70x')",
                      "INSERT INTO chat_message_join VALUES(3,CAST('70' AS BLOB))",
                      "INSERT INTO chat_message_join VALUES(3,70.5)",
                      "ALTER TABLE handle ADD COLUMN _rowid_ INTEGER GENERATED ALWAYS AS (ROWID) VIRTUAL",
                      "DELETE FROM chat_handle_join WHERE chat_id=1",
                      "INSERT INTO chat_handle_join VALUES(1,2)",
                      "INSERT INTO chat_handle_join VALUES('1x',1)",
                      "INSERT INTO chat_handle_join VALUES(1,99)",
                      "UPDATE handle SET id=printf('%0513d',1) WHERE ROWID=2",
                      "UPDATE handle SET id=CAST(X'FF' AS TEXT) WHERE ROWID=2"])
    func groupReplyPreviewRefusesAmbiguousEvidence(_ setup: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", chatRowid: 1)
        try fx.exec(setup)
        let args = ["--chat-rowid", "1", "--message-rowid", "70", "--part-index", "2", "--body", "group preview", "--dry-run"]
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: replyDependencies(fx)) }
        #expect(result.exitCode != nil)
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    @Test(arguments: [false, true])
    func groupReplyRefusesInvalidNativeAddressAtEitherEnd(_ malformedRoot: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        try fx.exec("UPDATE chat_message_join SET chat_id=1 WHERE message_id IN (70,71)")
        if malformedRoot {
            try fx.exec("UPDATE message SET guid='bad/root' WHERE ROWID=70")
            try fx.exec("UPDATE message SET thread_originator_guid='bad/root' WHERE ROWID=71")
        } else {
            try fx.exec("UPDATE message SET guid='bad/selected' WHERE ROWID=71")
        }
        let args = ["--chat-rowid", "1", "--message-rowid", "71", "--part-index", "2",
                    "--body", "group preview", "--dry-run"]
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: replyDependencies(fx)) }
        #expect(result.exitCode == AppleExit.usage)
        #expect(result.stdout.contains("group reply target has no valid native part address"))
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    @Test(arguments: [1, 32, 33])
    func groupReplyParticipantBounds(_ count: Int) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", chatRowid: 1)
        try fx.exec("DELETE FROM chat_handle_join WHERE chat_id=1")
        for i in 1...count {
            let handle = i + 100
            try fx.exec("INSERT INTO handle VALUES(\(handle),'member-\(i)@example.invalid','iMessage')")
            try fx.exec("INSERT INTO chat_handle_join VALUES(1,\(handle))")
        }
        let args = ["--chat-rowid", "1", "--message-rowid", "70", "--part-index", "2", "--body", "group preview", "--dry-run"]
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: replyDependencies(fx)) }
        if count <= 32 {
            #expect(result.exitCode == nil)
            let output = try payload(from: result.stdout)
            let target = try #require(output["target"] as? [String: Any])
            #expect(target["participant_count"] as? Int == count)
            #expect(target["participant_handle"] == nil)
            #expect(!result.stdout.contains("@example.invalid"))
        } else {
            #expect(result.exitCode != nil)
        }
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    private static let nestedPart = ["--chat-rowid", "3", "--message-rowid", "71", "--part-index", "2"]
    private static let rootPart = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2"]

    private static func replyState(_ home: String) throws -> AppleAutomationJournal.Snapshot {
        try AppleAutomationJournal.withLockedJournal(root: home + "/messages-automation",
            deadline: WorkerDeadline.millisecondsFromNow(5000).journalDeadline) { try $0.loadSnapshot() }
    }

    @Test func shortReplyIdentifiesUnsupportedPart() throws {
        do {
            _ = try requireReplyPart(nil, .init(location: 0, length: 1))
            Issue.record("Expected validation error")
        } catch let error as AppleError {
            #expect(error.message.contains("selected reply part has no extractable text"))
        }
    }

    @Test func replySendDryRunResolvesExactTargetWithoutWorkerOrJournal() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let launched = LockedBox(false)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }

        let output = try payload(from: captureStdout {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--body", "apple-cli-test reply", "--dry-run", "--test-mode"])
                .run(dependencies: deps)
        })

        #expect(output["dry_run"] as? Bool == true)
        #expect(output["executed"] as? Bool == false)
        #expect(output["action"] as? String == "messages-reply-send")
        #expect(output["text"] as? String == "apple-cli-test reply")
        #expect(output["text_utf8_bytes"] as? Int == "apple-cli-test reply".utf8.count)
        let target = try #require(output["target"] as? [String: Any])
        #expect(target["participant_handle"] as? String == "+12125550100")
        #expect(launched.value == false)
    }

    @Test(arguments: [false, true], [false, true])
    func replyPreflightRequiresAndRechecksExplicitSelection(_ explicit: Bool, _ changed: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let path = fx.path, text = "apple-cli-test target"
        let full = commandNativeArchive(text, [(commandNativePartKey, NSNumber(value: 2),
                                               NSRange(location: 0, length: text.utf16.count))])
        let split = commandNativeArchive(text, [(commandNativePartKey, NSNumber(value: 2),
                                                commandReactionRange(text, "target"))])
        try replaceReplyAttributedBody(path: path, rowid: 70, body: full)
        let checked = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            if changed { try replaceReplyAttributedBody(path: path, rowid: 70, body: split) }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            if !changed {
                #expect(try action.preflight(resolved, context) == .requiresMutation)
            } else {
                #expect { try action.preflight(resolved, context) } throws: { error in
                    String(describing: error) == "target-drift"
                }
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        }, captureReplyCleanState: { _, _ in MessagesReplyCleanStateToken("synthetic") })
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--body", "apple-cli-test reply",
                    "--test-mode", "--execute"] + (explicit ? ["--part-index", "2"] : [])
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(checked.value == explicit)
        if !explicit {
            #expect(result.exitCode == AppleExit.usage && result.stdout.contains("explicit --part-index"))
        }
    }

    @Test(arguments: [false, true])
    func duplicatedReplyGUIDAfterResolveStopsPreflight(_ duplicateChat: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let path = fx.path
        let checked = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let sql = duplicateChat
                ? "INSERT INTO chat(ROWID,guid) SELECT 72,guid FROM chat WHERE ROWID=3"
                : "INSERT INTO message(ROWID,guid) SELECT 72,guid FROM message WHERE ROWID=70"
            try execReplySQL(path: path, sql)
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(throws: AppleError.self) { try action.preflight(resolved, context) }
            checked.withLock { $0 = true }
            return .verificationFailed
        })
        let args = ["--chat-guid", "iMessage;-;+12125550100", "--message-guid", "reply-target", "--part-index", "2",
                    "--body", "apple-cli-test reply", "--test-mode", "--execute"]
        _ = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(checked.value)
    }

    @Test(arguments: [false, true], ["empty-root-guid", "empty-root-part", "valid", "participant", "shared-membership", "duplicate-guid", "ownership", "body",
                      "implicit-ambiguous", "missing-selector", "nested-valid", "nested-root", "nested-root-content", "nested-body", "nested-link", "direct-chat-service", "direct-service", "nested-root-service", "nested-child-service",
                      "fractional-member", "text-member", "blob-member", "fractional-chat", "text-chat", "blob-chat"])
    func replyWorkerRevalidatesParentPayload(file: Bool, _ variant: String) throws {
        let fx = try ChatFixture()
        let nested = variant.hasPrefix("nested-")
        if nested { try fx.insertNestedReplyTarget() }
        else { try fx.insertReplyTarget(rowid: 70, guid: "reply-target") }
        let path = fx.path, checked = LockedBox(false)
        // The only visible index has an unindexed prefix. It needs explicit selection.
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            var bytes = try #require(resolved.command.payload)
            if variant == "implicit-ambiguous" || variant == "missing-selector" {
                var object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                if variant == "implicit-ambiguous" { object["explicit_part"] = false }
                else { object.removeValue(forKey: "explicit_part") }
                bytes = try JSONSerialization.data(withJSONObject: object)
            }
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: bytes)
            let target = MessagesReplyWorkerTarget(databasePath: path)
            let drift: String?
            switch variant {
            case "empty-root-guid": drift = "UPDATE message SET thread_originator_guid='' WHERE ROWID=70"
            case "empty-root-part": drift = "UPDATE message SET thread_originator_part='' WHERE ROWID=70"
            case "participant": drift = "UPDATE handle SET id='changed' WHERE ROWID=1"
            case "fractional-member": drift = "INSERT INTO chat_message_join VALUES (3,70.5)"
            case "text-member": drift = "INSERT INTO chat_message_join VALUES (3,'70bad')"
            case "blob-member": drift = "INSERT INTO chat_message_join VALUES (3,X'3730')"
            case "fractional-chat": drift = "INSERT INTO chat_handle_join VALUES (3.5,1)"
            case "text-chat": drift = "INSERT INTO chat_handle_join VALUES ('3bad',1)"
            case "blob-chat": drift = "INSERT INTO chat_handle_join VALUES (X'33',1)"
            case "direct-chat-service": drift = "UPDATE chat SET service_name='SMS' WHERE ROWID=3"
            case "direct-service", "nested-root-service": drift = "UPDATE message SET service='SMS' WHERE ROWID=70"
            case "nested-child-service": drift = "UPDATE message SET service='SMS' WHERE ROWID=71"
            case "shared-membership": drift = "INSERT INTO chat_message_join VALUES (4,70)"
            case "duplicate-guid": drift = "INSERT INTO message(ROWID,guid) VALUES (72,'reply-target')"
            case "ownership", "nested-root": drift = "UPDATE message SET is_from_me=1 WHERE ROWID=70"
            case "body", "nested-body": drift = "UPDATE message SET text='changed' WHERE ROWID=70"
            case "nested-link": drift = "UPDATE message SET thread_originator_part='2:1' WHERE ROWID=71"
            default: drift = nil
            }
            if variant == "nested-root-content" { try editNestedReplyFixtureRoot(path: path) }
            if let drift { try execReplySQL(path: path, drift) }
            if variant == "valid" || variant == "nested-valid" {
                try target.validate(request, deadline: action.deadline)
            } else {
                #expect(throws: MessagesReplyComposerAXError.targetDrift) {
                    try target.validate(request, deadline: action.deadline)
                }
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        })
        let input = try scratch.directory().appendingPathComponent("apple-cli-test-worker.txt")
        if file { try Data("apple-cli-test worker".utf8).write(to: input) }
        let args = ["--chat-rowid", "3", "--message-rowid", nested ? "71" : "70", "--part-index", "2",
                    "--test-mode", "--execute"] + (file ? ["--file", input.path] : ["--body", "apple-cli-test reply"])
        _ = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(checked.value)
    }

    @Test(arguments: ["chat", "message", "root"])
    func replyWorkerRefusesByteIdenticalBlobGUIDOwner(_ which: String) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let path = fx.path
        let checked = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let payload = try #require(resolved.command.payload)
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
            let target = MessagesReplyWorkerTarget(databasePath: path)
            if which == "chat" {
                var wire = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                wire["chat_guid"] = request.chatGUID + "\0suffix"
                let data = try JSONSerialization.data(withJSONObject: wire)
                #expect(throws: MessagesReplyComposerAXError.invalidPayload) {
                    try JSONDecoder().decode(MessagesReplySendRequest.self, from: data)
                }
                try target.validate(request, deadline: action.deadline)
                try execReplySQL(path: path, "UPDATE chat SET guid = guid || char(0) || 'suffix' WHERE ROWID=3")
                #expect(throws: MessagesReplyComposerAXError.targetDrift) {
                    try target.validate(request, deadline: action.deadline)
                }
                try execReplySQL(path: path, "UPDATE chat SET guid = substr(guid, 1, instr(guid, char(0)) - 1) WHERE ROWID=3")
            }
            if which == "message" {
                let guid = request.messageGUID + "\0suffix"
                var wire = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                wire["message_guid"] = guid
                wire["native_part_guid"] = "p:\(request.nativePartIndex)/" + guid
                let data = try JSONSerialization.data(withJSONObject: wire)
                #expect(throws: MessagesReactionAXError.invalidPayload) {
                    try JSONDecoder().decode(MessagesReplySendRequest.self, from: data)
                }
            }
            let table = which == "chat" ? "chat" : "message"
            let owner = which == "chat" ? 3 : (which == "message" ? 71 : 70)
            try execReplySQL(path: path, """
                INSERT INTO \(table)(ROWID, guid) SELECT 9001, CAST(guid || char(0) || 'suffix' AS BLOB)
                FROM \(table) WHERE ROWID=\(owner)
                """)
            try target.validate(request, deadline: action.deadline)
            try execReplySQL(path: path, """
                UPDATE \(table) SET guid = (SELECT CAST(guid AS BLOB) FROM \(table) WHERE ROWID=\(owner))
                WHERE ROWID=9001
                """)
            #expect(throws: MessagesReplyComposerAXError.targetDrift) {
                try target.validate(request, deadline: action.deadline)
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        })
        let args = ["--chat-rowid", "3", "--message-rowid", "71", "--part-index", "2",
                    "--body", "apple-cli-test reply", "--test-mode", "--execute"]
        _ = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(checked.value)
    }

    @Test(arguments: ["chat", "message", "root", "direct"])
    func replyPreviewRefusesByteIdenticalBlobGUIDOwner(_ which: String) throws {
        let fx = try ChatFixture()
        if which == "direct" {
            try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        } else {
            try fx.insertNestedReplyTarget()
        }
        let table = which == "chat" ? "chat" : "message"
        let owner = which == "chat" ? 3 : (which == "message" ? 71 : 70)
        try fx.exec("INSERT INTO \(table)(ROWID, guid) SELECT 9001, CAST(guid AS BLOB) FROM \(table) WHERE ROWID=\(owner)")
        let args = ["--chat-rowid", "3", "--message-rowid", which == "direct" ? "70" : "71",
                    "--part-index", "2", "--body", "apple-cli-test reply", "--test-mode", "--dry-run"]
        let deps = replyDependencies(fx) { _ in
            Issue.record("reply preview dispatched a worker")
            return .timedOut
        }
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == AppleExit.usage)
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func groupReplyPreviewReadsExactUTF16Participants(_ encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", chatRowid: 1)
        let args = ["--chat-rowid", "1", "--message-rowid", "70", "--part-index", "2",
                    "--body", "apple-cli-test group", "--dry-run"]
        var deps = replyDependencies(fx) { _ in
            Issue.record("group preview dispatched a worker")
            return .timedOut
        }
        deps.performSend = { _ in
            Issue.record("group preview invoked send")
            throw AppleError.validation("unexpected send")
        }
        deps.captureReplyCleanState = { _, _ in
            Issue.record("group preview inspected the native composer")
            throw AppleError.validation("unexpected composer inspection")
        }
        deps.verifyReplyCleanState = { _, _, _ in
            Issue.record("group preview verified native composer cleanup")
            throw AppleError.validation("unexpected cleanup")
        }
        let malformed = encoding == .littleEndian ? "00D8" : "D800"
        let setups: [(String, Bool)] = [
            ("'部屋🦋@example.invalid'", true),
            ("printf('%0512d',1)", true),
            ("printf('%0513d',1)", false),
            ("'" + String(repeating: "界", count: 170) + "ab'", true),
            ("'" + String(repeating: "界", count: 171) + "'", false),
            ("CAST(X'\(malformed)' AS TEXT)", false),
            ("char(0) || 'unrelated'", false),
            ("(SELECT id FROM handle WHERE ROWID=3)", false)
        ]
        for (value, valid) in setups {
            try fx.exec("UPDATE handle SET id=\(value) WHERE ROWID=2")
            let run = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
            if valid {
                try #require(run.exitCode == nil, Comment(rawValue: run.stdout))
                let preview = try payload(from: run.stdout)
                let target = try #require(preview["target"] as? [String: Any])
                #expect(target["participant_count"] as? Int == 2)
                #expect(preview["executed"] as? Bool == false)
            } else {
                #expect(run.exitCode != nil, Comment(rawValue: value))
            }
        }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian], [false, true])
    func directReplyWorkerRevalidatesUTF16Target(_ encoding: ChatFixture.UTF16Encoding, nested: Bool) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        if nested { try fx.insertNestedReplyTarget() }
        else { try fx.insertReplyTarget(rowid: 70, guid: "reply-target", text: "apple-cli-test 🦋 target") }
        let row = nested ? "71" : "70"
        let path = fx.path
        let checked = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self,
                                                   from: #require(resolved.command.payload))
            let target = MessagesReplyWorkerTarget(databasePath: path)
            try target.validate(request, deadline: action.deadline)
            let malformed = encoding == .littleEndian ? "00D8" : "D800"
            try execReplySQL(path: path, "UPDATE message SET text=CAST(X'\(malformed)' AS TEXT) WHERE ROWID=\(row)")
            #expect(throws: MessagesReplyComposerAXError.targetDrift) {
                try target.validate(request, deadline: action.deadline)
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        })
        let args = ["--chat-rowid", "3", "--message-rowid", row, "--part-index", "2",
                    "--body", "apple-cli-test reply", "--test-mode", "--execute"]
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(checked.value, Comment(rawValue: result.stdout))
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func directReplyPreviewChecksUTF8BinaryOwnerInUTF16Store(_ encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let reader = try SQLiteReader(path: fx.path)
        let settings = try reader.rows("PRAGMA encoding")
        try #require(settings.first?.text("encoding")?.lowercased() == encoding.rawValue.lowercased())

        let deps = replyDependencies(fx) { _ in
            Issue.record("a reply preview dispatched a worker")
            return .timedOut
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                    "--body", "apple-cli-test reply", "--dry-run"]
        let unique = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        try #require(unique.exitCode == nil, Comment(rawValue: unique.stdout))
        let preview = try payload(from: unique.stdout)
        let target = try #require(preview["target"] as? [String: Any])
        #expect(target["message_rowid"] as? Int == 70)
        #expect(target["message_guid"] as? String == "reply-target")
        #expect(preview["executed"] as? Bool == false)

        // This BLOB contains UTF-8 bytes in both UTF-16 stores.
        try fx.exec("INSERT INTO message(ROWID, guid) VALUES(9001, X'7265706c792d746172676574')")
        let ambiguous = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(ambiguous.exitCode == AppleExit.usage)
        let error = try errorPayload(from: ambiguous.stdout)
        #expect(error["type"] as? String == AppleErrorType.validation)
        #expect(error["message"] as? String == "reply message GUID must identify one exact row")
    }

    @Test(arguments: ["chat", "message", "root"])
    func replyWorkerRefusesNumericGUIDStorageAfterResolution(_ which: String) throws {
        let fx = try ChatFixture()
        if which == "root" {
            try fx.insertNestedReplyTarget()
            try fx.exec("UPDATE message SET guid='1e2' WHERE ROWID=70; UPDATE message SET thread_originator_guid='1e2' WHERE ROWID=71")
        } else {
            try fx.insertReplyTarget(rowid: 70, guid: which == "message" ? "1e2" : "reply-target")
            if which == "chat" { try fx.exec("UPDATE chat SET guid='1e2' WHERE ROWID=3") }
        }
        let path = fx.path, checked = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: #require(resolved.command.payload))
            let validator = MessagesReplyWorkerTarget(databasePath: path)
            try validator.validate(request, deadline: action.deadline)
            let table = which == "chat" ? "chat" : "message"
            try execReplySQL(path: path, """
                ALTER TABLE \(table) RENAME COLUMN guid TO prior_guid;
                ALTER TABLE \(table) ADD COLUMN guid NUMERIC;
                UPDATE \(table) SET guid=prior_guid;
                """)
            #expect(throws: MessagesReplyComposerAXError.targetDrift) {
                try validator.validate(request, deadline: action.deadline)
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        })
        let args = ["--chat-rowid", "3", "--message-rowid", which == "root" ? "71" : "70",
                    "--part-index", "2", "--body", "apple-cli-test reply",
                    "--test-mode", "--execute"]
        _ = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(checked.value)
    }

    @Test(arguments: [false, true])
    func ambiguousReplyAddressRefusesBeforeWorker(_ execute: Bool) throws {
        let fx = try ChatFixture()
        // The unindexed prefix and the explicit zero share their native address.
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", part: 0)
        let launched = LockedBox(false)
        let deps = replyDependencies(fx) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "0",
                    "--body", "apple-cli-test reply", "--test-mode",
                    execute ? "--execute" : "--dry-run"]
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == AppleExit.usage)
        #expect(!launched.value)
    }

    @Test(arguments: [false, true])
    func nestedReplyDryRunSeparatesSelectedAndRootWithoutWorker(attachment: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let file = try scratch.directory().appendingPathComponent("apple-cli-test.txt")
        try Data("apple-cli-test attachment".utf8).write(to: file)
        let launched = LockedBox(false)
        let deps = replyDependencies(fx) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "71", "--part-index", "2",
                    "--dry-run", "--test-mode"] + (attachment ? ["--file", file.path] : ["--body", "apple-cli-test reply"])
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        let target = try #require(output["target"] as? [String: Any])
        #expect(target["message_guid"] as? String == "reply-selected")
        #expect(target["is_from_me"] as? Bool == true)
        #expect(target["root_is_from_me"] as? Bool == false)
        let root = try #require(target["thread_root"] as? [String: Any])
        #expect(root["message_guid"] as? String == "reply-root")
        #expect(root["message_rowid"] as? Int == 70)
        #expect(root["native_part"] as? Int == 2)
        #expect(!launched.value)
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    @Test(arguments: ["70", "CAST('70' AS BLOB)"])
    func directReplyPreviewRequiresExclusiveRootMembership(_ edge: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-root")
        try fx.exec("INSERT INTO chat_message_join VALUES (1, \(edge))")
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test direct preview", "--dry-run"])
                .run(dependencies: replyDependencies(fx))
        }
        #expect(result.exitCode == AppleExit.usage)
        #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
    }

    @Test func nestedReplyWorkerUsesSelectedOwnershipAndBindsRawRelationship() throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let dbPath = fx.path
        let deps = replyDependencies(fx) { action in
            let first = try action.resolve()
            let payload = try #require(first.command.payload)
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
            #expect(request.messageGUID == "reply-selected")
            #expect(request.expectedIsFromMe)
            let object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            let digest = try #require(object["expected_thread_relationship_sha256"] as? String)
            #expect(digest.hasPrefix("sha256:") && digest.utf8.count == 71)
            try execReplySQL(path: dbPath, "UPDATE message SET thread_originator_part='2:1' WHERE ROWID=71;")
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(throws: Error.self) { _ = try action.preflight(first, context) }
            return .verificationFailed
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.nestedPart + ["--body", "apple-cli-test reply",
                                 "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test(arguments: [
        "UPDATE message SET thread_originator_guid=NULL, thread_originator_part=NULL WHERE ROWID=71;",
        "UPDATE message SET is_from_me=1 WHERE ROWID=70;",
        "root-content",
        "UPDATE message SET text='changed' WHERE ROWID=70;",
        "UPDATE message SET guid='changed-root' WHERE ROWID=70;",
        "UPDATE message SET thread_originator_part='2:1' WHERE ROWID=71;",
        "INSERT INTO chat_message_join VALUES (1,70);",
        "INSERT INTO chat_message_join VALUES (1,71);",
    ], [false, true])
    func nestedReplyRefusesRelationshipDriftBeforeHandoff(mutation: String, beforeResolve: Bool) throws {
        for attachment in [false, true] {
            let fx = try ChatFixture()
            try fx.insertNestedReplyTarget()
            let file = try scratch.directory().appendingPathComponent("apple-cli-test.txt")
            try Data("apple-cli-test attachment".utf8).write(to: file)
            let dbPath = fx.path
            @Sendable func changeRelationship() throws {
                if mutation == "root-content" { try editNestedReplyFixtureRoot(path: dbPath) }
                else { try execReplySQL(path: dbPath, mutation) }
            }
            let captureCalled = LockedBox(false)
            let deps = replyDependencies(fx, launchObservedWorker: { action in
                if beforeResolve {
                    try changeRelationship()
                    #expect(throws: Error.self) { _ = try action.resolve() }
                } else {
                    let resolved = try action.resolve()
                    try changeRelationship()
                    let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                    #expect(throws: Error.self) { _ = try action.preflight(resolved, context) }
                }
                return .verificationFailed
            }, captureReplyCleanState: { _, _ in
                captureCalled.withLock { $0 = true }
                return MessagesReplyCleanStateToken("synthetic")
            })
            let args = ["--chat-rowid", "3", "--message-rowid", "71", "--part-index", "2", "--test-mode"] +
                (attachment ? ["--file", file.path] : ["--body", "apple-cli-test reply"])
            let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
            #expect(result.exitCode == AppleExit.upstream)
            #expect(!captureCalled.value)
        }
    }

    @Test func nestedReplySandboxDoesNotUseAncestorLabel() throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        try fx.exec("UPDATE message SET text='unlabeled target', attributedBody=NULL WHERE ROWID=71;")
        let body = commandNativeArchive("unlabeled target", [
            (commandNativePartKey, NSNumber(value: 2), NSRange(location: 0, length: "unlabeled target".utf16.count)),
        ])
        try replaceReplyAttributedBody(path: fx.path, rowid: 71, body: body)
        let launched = LockedBox(false)
        let deps = replyDependencies(fx) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.nestedPart + ["--body", "apple-cli-test reply",
                                 "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.permissionDenied)
        #expect(!launched.value)
    }

    @Test(arguments: ["reply-selected", "reply-root", "changed"])
    func nestedReplyReportsObservedOriginatorWithoutInventingImmediateParent(observedParent: String) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let operationID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let path = fx.path
        let base = fx.base
        let verified = LockedBox(false)
        let deps = replyDependencies(fx) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            try insertReplyResultRow(path: path, rowid: 1_000_000, guid: "nested-sent", text: "apple-cli-test reply",
                                     base: base, parentGUID: observedParent == "changed" ? "reply-root" : observedParent)
            if observedParent == "changed" { try execReplySQL(path: path, "UPDATE message SET text='changed' WHERE ROWID=70") }
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            if observedParent == "changed" {
                do { _ = try action.verify(resolved, response, context) }
                catch { return .childRefusedOrFailed(String(describing: error)) }
                Issue.record("Expected root mismatch")
                return .verificationFailed
            }
            if let proof = try action.verify(resolved, response, context) {
                verified.withLock { $0 = true }
                return .observedState(operationID: operationID, verification: proof)
            }
            return .verificationFailed
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.nestedPart + ["--body", "apple-cli-test reply",
                                 "--test-mode"]).run(dependencies: deps)
        }
        if observedParent != "reply-root" {
            #expect(!verified.value && result.exitCode == AppleExit.upstream)
            #expect(!result.stdout.contains("Two local database samples showed one matching outgoing reply"))
            return
        }
        #expect(verified.value)
        #expect(result.exitCode == nil)
        guard result.exitCode == nil else { return }
        let output = try payload(from: result.stdout)
        #expect(output["parent_message_guid"] as? String == observedParent)
        #expect(output["sent_message_guid"] as? String == "nested-sent")
        #expect(output["persisted_parent_matches_requested"] as? Bool == false)
        #expect(output["reply_relationship"] as? String == "thread-root")
        let originator = try #require(output["observed_thread_originator"] as? [String: Any])
        #expect(originator["message_guid"] as? String == observedParent)
        #expect(originator["native_part"] as? Int == 2)
        #expect(output["verification_source"] as? String == MessagesReplySendACKDetail.verificationSource)
        if observedParent == "reply-root" {
            #expect(output["verification"] as? String == "observedState: UI clean state and database thread-root correspondence verified")
        }
    }

    @Test(arguments: [false, true])
    func nestedReplyRefusesRelationshipDriftAfterHandoff(duringCleanVerification: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let operationID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let path = fx.path
        let base = fx.base
        let verified = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            try insertReplyResultRow(path: path, rowid: 1_000_000, guid: "nested-sent", text: "apple-cli-test reply",
                                     base: base, parentGUID: "reply-selected")
            if !duringCleanVerification {
                try execReplySQL(path: path, "UPDATE message SET thread_originator_part='2:changed' WHERE ROWID=71;")
            }
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            do {
                if let proof = try action.verify(resolved, response, context) {
                    verified.withLock { $0 = true }
                    return .observedState(operationID: operationID, verification: proof)
                }
            } catch { }
            return .verificationFailed
        }, verifyReplyCleanState: { _, _, _ in
            if duringCleanVerification {
                try execReplySQL(path: path, "UPDATE message SET is_from_me=1 WHERE ROWID=70;")
            }
            return "synthetic-clean"
        })
        let result = try captureCommand {
            try ReplySend.parse(Self.nestedPart + ["--body", "apple-cli-test reply",
                                 "--test-mode"]).run(dependencies: deps)
        }
        #expect(!verified.value)
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test func replySendDryRunWithFileResolvesTargetAndAttachmentWithoutWorker() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let fileURL = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test attachment".utf8).write(to: fileURL)
        let launched = LockedBox(false)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }

        let output = try payload(from: captureStdout {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--file", fileURL.path, "--dry-run", "--test-mode"])
                .run(dependencies: deps)
        })

        #expect(output["dry_run"] as? Bool == true)
        #expect(output["executed"] as? Bool == false)
        #expect(output["text"] as? String == nil)
        #expect(output["text_utf8_bytes"] as? Int == nil)
        let attachment = try #require(output["attachment"] as? [String: Any])
        #expect(attachment["path"] as? String == fileURL.path)
        #expect(attachment["basename"] as? String == "apple-cli-test-file.txt")
        #expect(attachment["size"] as? Int == "apple-cli-test attachment".utf8.count)
        #expect(launched.value == false)
        #expect(FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation") == false)
    }

    @Test func replySubstepCannotExtendTheOverallDeadline() {
        let short = WorkerDeadline.millisecondsFromNow(100)
        #expect(short.capped(millisecondsFromNow: 10_000) == short)
        #expect(short.replyDatabaseSampleDeadline == short)
        let long = WorkerDeadline.millisecondsFromNow(30_000)
        #expect(long.replyDatabaseSampleDeadline.remainingNanoseconds <= 5_000_000_000)
        #expect(long.capped(millisecondsFromNow: 100).remainingNanoseconds <= 100_000_000)
        #expect(WorkerDeadline.millisecondsFromNow(0).capped(millisecondsFromNow: 10_000).expired)
    }

    private static func serializedPreReturnRefusal(_ reason: String) throws -> String {
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .refused,
                                      detail: "reply-pre-return:" + reason)
        let decoded = try JSONDecoder().decode(WorkerResponse.self, from: JSONEncoder().encode(response))
        return try #require(decoded.detail)
    }

    @Test(arguments: ["", ":reply-attachment-clipboard-drift"])
    func contradictoryWorkerPhasePreservesPossibleSendGuidance(_ suffix: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let deps = replyDependencies(fx) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            let wire: [String: Any] = ["schemaVersion": 1, "operationID": UUID().uuidString,
                "nonce": UUID().uuidString, "category": "refused",
                "detail": "reply-pre-return:reply-attachment-ownership-after-return-other" + suffix]
            let response = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: wire))
            #expect(response.detail == nil)
            return .childRefusedOrFailed(response.detail ?? "refused")
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains("The send may have occurred. Do not resend."))
    }

    @Test func preparedFileSurvivesAJournalFailureAfterPublication() throws {
        let fixture = try ChatFixture()
        try fixture.insertReplyTarget(rowid: 70, guid: "reply-target")
        let source = try scratch.directory().appendingPathComponent("apple-cli-test-journal.txt")
        let bytes = Data("apple-cli-test journal".utf8)
        try bytes.write(to: source)
        let copy = LockedBox<String?>(nil)
        let deps = replyDependencies(fixture) { action in
            try AppleAutomationJournal.withLockedJournalForCheckpointTesting(root: action.stateRoot,
                deadline: action.deadline.journalDeadline, checkpointHook: .init(target: .afterRename) { _ in
                    throw AppleError.upstream("synthetic journal checkpoint")
                }) { lease in
                    let resolved = try action.resolve()
                    let payload = try #require(resolved.command.payload)
                    let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
                    copy.withLock { $0 = request.attachmentDraft?.copyPath }
                    #expect(try action.preflight(resolved, .init(deadline: action.deadline, isCancelled: { false })) == .requiresMutation)
                    do { _ = try lease.begin(resolved.journalRequest) }
                    catch {
                        #expect(try lease.loadSnapshot().pending?.phase == .preparedBeforeHandoff)
                        return WorkerLauncher.observedBeginFailure(error, lease: lease)
                    }
                    Issue.record("Expected journal interruption after publication")
                    return .verificationFailed
                }
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--file", source.path, "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains("No request reached the reply worker") && result.stdout.contains("journal"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: #require(copy.value))) == bytes)
    }

    @Test func inheritedACLPreventsFileStaging() throws {
        let fixture = try scratch.directory()
        let parent = fixture.appendingPathComponent("acl-parent")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var acl: acl_t? = acl_init(1)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        var entry: acl_entry_t?
        try #require(acl_create_entry(&acl, &entry) == 0)
        let grant = try #require(entry)
        try #require(acl_set_tag_type(grant, ACL_EXTENDED_ALLOW) == 0)
        var principal = UUID().uuid
        try #require(acl_set_qualifier(grant, &principal) == 0)
        try #require(acl_set_permset_mask_np(grant, UInt64(ACL_READ_DATA.rawValue)) == 0)
        var flags: acl_flagset_t?
        try #require(acl_get_flagset_np(UnsafeMutableRawPointer(grant), &flags) == 0)
        try #require(acl_add_flag_np(flags, ACL_ENTRY_DIRECTORY_INHERIT) == 0)
        try #require(acl_add_flag_np(flags, ACL_ENTRY_FILE_INHERIT) == 0)
        try #require(acl_set_file(parent.path, ACL_TYPE_EXTENDED, acl) == 0)
        let state = parent.appendingPathComponent("state")
        #expect(throws: MessagesReplyComposerParentError.unsafeInputFile) {
            _ = try openReplyStagingDirectory(stateRoot: state.path, check: {})
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: state.path).isEmpty)
    }

    @Test func stagingRefusesASymbolicLinkBeforeCreatingAnyCopy() throws {
        let fixture = try scratch.directory()
        let state = fixture.appendingPathComponent("state")
        let other = fixture.appendingPathComponent("other")
        for path in [state, other] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try FileManager.default.createSymbolicLink(at: state.appendingPathComponent("reply-attachments"),
                                                   withDestinationURL: other)
        #expect(throws: MessagesReplyComposerParentError.unsafeInputFile) {
            _ = try openReplyStagingDirectory(stateRoot: state.path, check: {})
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
    }

    @Test func replyFailurePhaseRequiresAValidFailureFrame() throws {
        for prefix in ["reply-pre-return:", "reply-post-chooser:", "reply-post-return:"] {
            for stage in ["preflight", "open", "post-open-safety", "initial-route", "route-revalidation", "reply-open", "composer-readiness", "cleanup", "verification"] {
                let reason = prefix + "ax-failure-" + stage
                let valid = stage != "verification" || prefix == "reply-post-return:"
                #expect(WorkerOperationResult.failed(reason).detail == (valid ? reason : nil))
                #expect(WorkerOperationResult(.ack, detail: reason).detail == nil)
            }
            #expect(WorkerOperationResult.failed(prefix + "ax-failure-menu-open").detail == nil)
            let reason = prefix + "reply-composer-text-mismatch"
            #expect(WorkerOperationResult(.ack, detail: reason).detail == nil)
            #expect(WorkerOperationResult.failed(reason).detail == reason)
            let compound = reason + ":reply-attachment-clipboard-drift"
            #expect(WorkerOperationResult.refused(compound).detail == compound)
            #expect(WorkerOperationResult.refused(compound + ":extra").detail == nil)
            #expect(WorkerOperationResult.refused(prefix + "reply-direct-file-staged-for-operator").detail == nil)
        }
    }

    @Test func replyAttachmentRechecksSourceAfterValidatingPrivateCopy() throws {
        let parent = try scratch.directory()
        let selected = parent.appendingPathComponent("selected")
        let alternative = parent.appendingPathComponent("alternative")
        let previous = parent.appendingPathComponent("previous")
        let staging = parent.appendingPathComponent("scratch")
        let manager = FileManager.default
        for dir in [selected, alternative, staging] {
            try manager.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let file = selected.appendingPathComponent("report.txt")
        let bytes = Data("test report".utf8)
        try bytes.write(to: file)
        try manager.linkItem(at: file, to: alternative.appendingPathComponent("report.txt"))
        let source = try PinnedReplyAttachmentSource(rawPath: file.path, home: parent.path)
        var validated = false
        #expect(throws: MessagesReplyComposerParentError.unsafeInputFile) {
            _ = try prepareReplyAttachmentDraftCopy(source: source, scratchRoot: staging.path, deadline: .millisecondsFromNow(5_000)) { evidence, deadline in
                let url = try validateReplyAttachmentDraftCopy(evidence, deadline: deadline)
                validated = true
                try manager.moveItem(at: selected, to: previous)
                try manager.moveItem(at: alternative, to: selected)
                return url
            }
        }
        #expect(validated)
        #expect(try manager.contentsOfDirectory(atPath: staging.path).isEmpty)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func cancelledCopyValidationStopsBeforeRecheckingSource() async throws {
        let parent = try scratch.directory()
        try await Task {
            let input = parent.appendingPathComponent("report.txt")
            let staging = parent.appendingPathComponent("scratch")
            let manager = FileManager.default
            try manager.createDirectory(at: staging, withIntermediateDirectories: false)
            try Data("report".utf8).write(to: input)
            let source = try PinnedReplyAttachmentSource(rawPath: input.path, home: parent.path)
            var validated = false
            do {
                _ = try prepareReplyAttachmentDraftCopy(source: source, scratchRoot: staging.path,
                                                       deadline: .millisecondsFromNow(5_000)) { evidence, deadline in
                    let url = try validateReplyAttachmentDraftCopy(evidence, deadline: deadline)
                    try manager.moveItem(at: input, to: parent.appendingPathComponent("renamed.txt"))
                    validated = true
                    withUnsafeCurrentTask { $0?.cancel() }
                    return url
                }
                Issue.record("Cancelled validation continued")
            } catch WorkerProtocolError.cancelled {
                #expect(validated)
                #expect(try manager.contentsOfDirectory(atPath: staging.path).isEmpty)
            }
        }.value
    }

    @Test func cancelledCopyReadStopsBeforeHashOrNextRead() throws {
        var events: [String] = []
        do {
            for _ in 0..<2 {
                _ = try readReplyStagingChunk({
                    events.append("read")
                    return Data([1])
                }, check: { throw WorkerProtocolError.cancelled })
                events.append("hash")
            }
        } catch WorkerProtocolError.cancelled {
            #expect(events == ["read"])
            return
        }
        Issue.record("Missing cancellation check")
    }

    @Test func lateStagingEOFStopsBeforeAnyFurtherFileWork() throws {
        var events: [String] = []
        do {
            _ = try readReplyStagingChunk({
                events.append("EOF")
                return nil
            }, check: {
                events.append("deadline")
                throw MessagesAXNavigationError.deadlineExpired
            })
            events.append("forward staging")
        } catch MessagesAXNavigationError.deadlineExpired {
            events.append("rollback")
        }
        #expect(events == ["EOF", "deadline", "rollback"])
    }

    @Test(arguments: [1, 2])
    func staleDirectoryCheckVetoesCreation(_ stop: Int) throws {
        let root = try scratch.directory().appendingPathComponent("state")
        var calls = 0
        #expect(throws: WorkerProtocolError.deadlineExpired) {
            _ = try openReplyStagingDirectory(stateRoot: root.path) {
                calls += 1
                if calls == stop { throw WorkerProtocolError.deadlineExpired }
            }
        }
        #expect(FileManager.default.fileExists(atPath: root.path) == (stop == 2))
        #expect(!FileManager.default.fileExists(atPath: root.path + "/reply-attachments"))
    }

    @Test func expiredStagingCannotStartFileMutation() {
        var started = false
        #expect(throws: WorkerProtocolError.deadlineExpired) {
            _ = try mutateStagedFile(check: { throw WorkerProtocolError.deadlineExpired }) {
                started = true
                return 0
            }
        }
        #expect(!started)
    }

    @Test(arguments: [true, false])
    func failedStagingHonorsRollbackDeadline(expired: Bool) throws {
        let parent = try scratch.directory()
        let input = parent.appendingPathComponent("report.txt")
        let staging = parent.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        let bytes = Data("test report".utf8)
        try bytes.write(to: input)
        let source = try PinnedReplyAttachmentSource(rawPath: input.path, home: parent.path)
        var evidence: MessagesReplyAttachmentDraftEvidence?
        do {
            _ = try prepareReplyAttachmentDraftCopy(source: source, scratchRoot: staging.path,
                                                   deadline: .millisecondsFromNow(5_000),
                                                   cleanupDeadline: .millisecondsFromNow(expired ? 0 : 5_000)) { copy, _ in
                evidence = copy
                throw WorkerProtocolError.deadlineExpired
            }
            Issue.record("Failed staging unexpectedly succeeded")
        } catch {
            let copy = try #require(evidence)
            if expired {
                #expect(String(describing: error).contains(copy.directoryPath))
                #expect(try Data(contentsOf: URL(fileURLWithPath: copy.copyPath)) == bytes)
            } else {
                #expect(!FileManager.default.fileExists(atPath: copy.directoryPath))
            }
        }
    }

    @Test(arguments: ["replacement", "symlink", "same-inode"])
    func replySendRefusesAReplacedSourceDirectoryBeforeStaging(_ replacement: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let parent = try scratch.directory()
        let selected = parent.appendingPathComponent("selected")
        let previous = parent.appendingPathComponent("previous")
        let file = selected.appendingPathComponent("report.txt")
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        try Data("first".utf8).write(to: file)
        let alternative = parent.appendingPathComponent("alternative")
        if replacement == "same-inode" {
            try FileManager.default.createDirectory(at: alternative, withIntermediateDirectories: false)
            try FileManager.default.linkItem(at: file, to: alternative.appendingPathComponent("report.txt"))
        }
        let refused = LockedBox(false)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            try FileManager.default.moveItem(at: selected, to: previous)
            if replacement == "symlink" {
                try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: previous)
            } else if replacement == "same-inode" {
                try FileManager.default.moveItem(at: alternative, to: selected)
            } else {
                try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
                try Data("other".utf8).write(to: file)
            }
            do {
                _ = try action.resolve()
                Issue.record("staged a file after its source directory changed")
            } catch MessagesReplyComposerParentError.unsafeInputFile {
                refused.withLock { $0 = true }
            }
            return .requestNotSent("synthetic request not sent")
        }
        _ = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--file", file.path, "--test-mode"]).run(dependencies: deps)
        }
        #expect(refused.value)
        #expect(try Data(contentsOf: file) == Data((replacement == "replacement" ? "other" : "first").utf8))
        #expect(try Data(contentsOf: previous.appendingPathComponent("report.txt")) == Data("first".utf8))
    }

    @Test func replySendAttachmentExecuteAcceptsFilesUnderHomeAndSourceStyleDirectories() throws {
        for variant in ["home", "source"] {
            let fx = try ChatFixture()
            try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
            let root: URL
            if variant == "home" {
                root = URL(fileURLWithPath: fx.homePath, isDirectory: true).appendingPathComponent("Documents", isDirectory: true)
            } else {
                root = try scratch.directory().appendingPathComponent("source-dir", isDirectory: true)
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let fileURL = root.appendingPathComponent("apple-cli-test-file.txt")
            try Data("apple-cli-test attachment".utf8).write(to: fileURL)
            let reachedWorker = LockedBox(false)
            let preparedCopy = LockedBox<String?>(nil)
            let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
                let resolved = try action.resolve()
                let payload = try #require(resolved.command.payload)
                let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
                let draft = try #require(request.attachmentDraft)
                reachedWorker.withLock { $0 = true }
                preparedCopy.withLock { $0 = draft.copyPath }
                #expect(FileManager.default.fileExists(atPath: draft.copyPath) == true)
                return .requestNotSent("synthetic request not sent")
            }

            let result = try captureCommand {
                try ReplySend.parse(Self.rootPart + ["--file", fileURL.path, "--test-mode"])
                    .run(dependencies: deps)
            }

            #expect(result.exitCode == AppleExit.upstream, Comment(rawValue: variant + result.stdout))
            #expect(reachedWorker.value == true)
            let copy = try #require(preparedCopy.value)
            #expect(FileManager.default.fileExists(atPath: copy) == false)
        }
    }

    @Test(arguments: [false, true])
    func replySendRequiresExplicitPartBeforeHandoff(file: Bool) throws {
        let fixture = try ChatFixture()
        let result = try captureCommand {
            let content = file ? ["--file", fixture.homePath + "/unstaged.txt"] : ["--body", "reply text"]
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--execute"] + content)
                .run(dependencies: replyDependencies(fixture))
        }
        #expect(result.exitCode == AppleExit.usage)
        #expect(result.stdout.contains("explicit --part-index"))
        #expect(!FileManager.default.fileExists(atPath: fixture.homePath + "/messages-automation"))
    }

    @Test func replySendRequiresExactlyOneBodyOrFileInput() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let fileURL = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test attachment".utf8).write(to: fileURL)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"])

        let both = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--file", fileURL.path, "--dry-run", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(both.exitCode == AppleExit.usage)

        let neither = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--dry-run", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(neither.exitCode == AppleExit.usage)
    }

    @Test func replyTextRejectsAnInlineAttachmentMarker() throws {
        let fx = try ChatFixture()
        let deps = replyDependencies(fx) { _ in Issue.record("invalid text launched a worker"); return .timedOut }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test a\u{fffc}b", "--dry-run", "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.usage)
        #expect(result.stdout.contains("U+FFFC"))
        #expect(!result.stdout.contains("staged-for-operator"))
    }

    @Test(arguments: ["setup", "setup-protocol", "setup-intact", "cancel-after-spawn", "transition-after-spawn"])
    func setupFailureRequiresDurableNoDeliveryToRemoveReplyCopy(_ stage: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let source = try scratch.directory().appendingPathComponent("apple-cli-test-journal.txt")
        let bytes = Data("synthetic journal failure".utf8)
        try bytes.write(to: source)
        let prepared = LockedBox<String?>(nil)
        let deps = replyDependencies(fx) { action in
            let journalFile = URL(fileURLWithPath: action.stateRoot).appendingPathComponent("automation-state.json")
            let saved = journalFile.appendingPathExtension("fixture")
            let cancelled = LockedBox(false)
            let damageJournal: @Sendable () throws -> Void = {
                try FileManager.default.copyItem(at: journalFile, to: saved)
                try Data("invalid fixture state".utf8).write(to: journalFile, options: .atomic)
            }
            let launcher = !stage.hasPrefix("setup") ? WorkerLauncher(testSpawnedPIDHook: { _ in
                do { try damageJournal() } catch { Issue.record("Could not alter fixture journal") }
                cancelled.withLock { $0 = stage == "cancel-after-spawn" }
            }) : WorkerLauncher(testIO: FailedReplySetupIO {
                if stage == "setup-intact" { throw WorkerProtocolError.malformedFrame }
                try damageJournal()
                if stage == "setup-protocol" { throw WorkerProtocolError.malformedFrame }
            })
            let result = try launcher.launchObserved(WorkerObservedAction(stateRoot: action.stateRoot, deadline: action.deadline,
                isCancelled: { cancelled.value }, stoppedBeforeDispatch: action.stoppedBeforeDispatch, resolve: {
                    let resolution = try action.resolve()
                    let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: #require(resolution.command.payload))
                    prepared.withLock { $0 = request.attachmentDraft?.copyPath }
                    return resolution
                }, preflight: action.preflight, verify: action.verify))
            if stage == "setup-intact" {
                let state = try readReactionJournalSnapshot(root: action.stateRoot)
                #expect(state.pending == nil && state.receipts.map(\.disposition) == [.noDelivery])
                return result
            }
            #expect(result.description == "protocolViolation(no-delivery-journal-unverified)")
            try Data(contentsOf: saved).write(to: journalFile, options: .atomic)
            let state = try readReactionJournalSnapshot(root: action.stateRoot)
            #expect(state.pending?.phase == .preparedBeforeHandoff && state.receipts.isEmpty)
            return result
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--file", source.path,
                                 "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
        let copy = try #require(prepared.value)
        if stage == "setup-intact" {
            #expect(!FileManager.default.fileExists(atPath: copy))
            #expect(result.stdout.contains("No request reached the reply worker"))
            return
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: copy)) == bytes)
        let detail = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(detail.contains("No request reached the reply worker") && detail.contains("journal"))
        #expect(!detail.contains("may have occurred") && !detail.contains("staged-for-operator"))
        #expect(detail.contains(URL(fileURLWithPath: copy).deletingLastPathComponent().path))
    }

    @Test(arguments: ["reply-direct-file-staged-for-operator", "reply-group-file-staged-for-operator"],
          [WorkerResponseCategory.ack, .failed, .refused])
    func decodedWorkerFrameDiscardsObsoleteStageLabels(_ label: String, category: WorkerResponseCategory) throws {
        let wire: [String: Any] = [
            "schemaVersion": 1, "operationID": UUID().uuidString, "nonce": UUID().uuidString,
            "category": category.rawValue, "detail": label
        ]
        let bytes = try JSONSerialization.data(withJSONObject: wire)
        let result = try JSONDecoder().decode(WorkerResponse.self, from: bytes)
        #expect(result.detail == nil)
    }

    @Test(arguments: ["stage", "wrong-kind", "protocol-direct", "protocol-group", "refused-file", "unmarked-file", "ax-cleanup"])
    func obsoleteStageLabelsNeverAuthorizeManualSend(_ scenario: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let source = try scratch.directory().appendingPathComponent("apple-cli-test-stage.txt")
        let bytes = Data("synthetic attachment".utf8)
        try bytes.write(to: source)
        let copy = LockedBox<String?>(nil)
        let deps = replyDependencies(fx) { action in
            try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { journal in
                let resolution = try action.resolve()
                let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: #require(resolution.command.payload))
                #expect(request.threadWitness == nil)
                let draft = try #require(request.attachmentDraft)
                copy.withLock { $0 = draft.copyPath }
                let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                #expect(try action.preflight(resolution, context) == .requiresMutation)
                let operation = try journal.begin(resolution.journalRequest)
                try journal.markUncertainAfterHandoff(operationID: operation)
                for label in ["reply-group-file-staged-for-operator", "reply-direct-file-staged-for-operator"] {
                    #expect(WorkerOperationResult(.failed, detail: label).detail == nil)
                    #expect(WorkerOperationResult(.ack, detail: label).detail == nil)
                }
                let stage = WorkerOperationResult.refused("reply-direct-file-staged-for-operator")
                #expect(WorkerOperationResult.refused("reply-direct-file-staged-for-operator:extra").detail == nil)
                switch scenario {
                case "stage":
                    #expect(stage.detail == nil)
                    return .childRefusedOrFailed("reply-direct-file-staged-for-operator")
                case "wrong-kind": return .childRefusedOrFailed("reply-group-file-staged-for-operator")
                case "ax-cleanup": return .childRefusedOrFailed(try Self.serializedPreReturnRefusal("ax-failure-cleanup"))
                case "refused-file": return .childRefusedOrFailed(try Self.serializedPreReturnRefusal("reply-attachment-draft-unverified"))
                case "unmarked-file": return .childRefusedOrFailed("reply-attachment-draft-unverified")
                case "protocol-group": return .protocolViolation("reply-group-file-staged-for-operator")
                default: return .protocolViolation("reply-direct-file-staged-for-operator")
                }
            }
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--file", source.path,
                                 "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
        let message = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(!message.contains("press Send yourself"))
        #expect(!message.contains("reply-group-file-staged-for-operator"))
        #expect(!message.contains("reply-direct-file-staged-for-operator"))
        if scenario == "ax-cleanup" {
            #expect(message.contains("ax-failure-cleanup. The worker received the request but did not attempt to send the reply"))
            #expect(!message.contains("Undo Send"))
        }
        if scenario == "refused-file" || scenario == "unmarked-file" {
            #expect(message.contains("The worker received the request but did not attempt to send the reply") == (scenario == "refused-file"))
            #expect(message.contains("Undo Send") == (scenario == "unmarked-file"))
        }
        let staged = URL(fileURLWithPath: try #require(copy.value))
        #expect(message.contains(staged.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: staged) == bytes)
        let state = try readReactionJournalSnapshot(root: fx.homePath + "/messages-automation")
        #expect(state.pending != nil && state.receipts.isEmpty)
    }

    @Test func expiredReplySkipsInputContactsDatabaseAndWorker() throws {
        let fixture = try ChatFixture()
        var dependencies = replyDependencies(fixture) { _ in
            Issue.record("Expired reply launched the worker")
            return .timedOut
        }
        dependencies.loadAddressBook = {
            Issue.record("Expired reply loaded Contacts")
            return AddressBook()
        }
        dependencies.replyDatabaseLocation = { _ in
            Issue.record("Expired reply reached the database")
            throw WorkerProtocolError.deadlineExpired
        }
        dependencies.requireReplyFileBuild = { Issue.record("Expired reply checked the chooser build") }
        let target = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2", "--test-mode"]
        for payload in [["--body", "apple-cli-test expired"], ["--file", "/not-a-fixture/expired.txt"]] {
            let result = try captureCommand {
                try ReplySend.parse(target + payload).run(dependencies: dependencies, deadline: .millisecondsFromNow(0))
            }
            #expect(result.exitCode != nil)
            #expect(result.stdout.contains("deadline-expired"), "Expected deadline error: \(result.stdout)")
        }
    }

    @Test func nonemptyReplyClipboardStopsBeforeJournalOrPrivateCopy() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test attachment".utf8).write(to: file)
        var dependencies = replyDependencies(fx) { _ in
            Issue.record("A file with an occupied clipboard reached the worker")
            return .timedOut
        }
        let checked = LockedBox(false)
        dependencies.requireEmptyReplyClipboard = { _ in
            checked.withLock { $0 = true }
            throw MessagesReplyComposerAXError.replyAttachmentClipboardNotEmpty
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2", "--file", file.path, "--test-mode"]
        let stateRoot = try dependencies.messagesAutomationStateRoot()
        let preview = try captureCommand { try ReplySend.parse(args + ["--dry-run"]).run(dependencies: dependencies) }
        #expect(preview.exitCode == nil && !checked.value)
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: dependencies) }
        #expect(checked.value && result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains("empty clipboard before staging"))
        #expect(!FileManager.default.fileExists(atPath: stateRoot))
    }

    @Test func unverifiedFileBuildStopsBeforeJournalOrPrivateCopy() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test attachment".utf8).write(to: file)
        var dependencies = replyDependencies(fx) { _ in
            Issue.record("A refused build reached the worker")
            return .timedOut
        }
        dependencies.requireReplyFileBuild = { throw MessagesReplyComposerAXError.replyAttachmentChooserBuildUnverified }
        let stateRoot = try dependencies.messagesAutomationStateRoot()
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--file", file.path, "--test-mode"]).run(dependencies: dependencies)
        }
        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains("reply-attachment-chooser-build-unverified"))
        #expect(!FileManager.default.fileExists(atPath: stateRoot))
    }

    @Test(arguments: [false, true])
    func replySendAttachmentRequestNotSentCleansPreparedCopy(setup: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let fileURL = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test attachment".utf8).write(to: fileURL)
        let preparedCopy = LockedBox<String?>(nil)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let payload = try #require(resolved.command.payload)
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
            let draft = try #require(request.attachmentDraft)
            preparedCopy.withLock { $0 = draft.copyPath }
            #expect(FileManager.default.fileExists(atPath: draft.copyPath) == true)
            return setup ? .spawnOrSetupFailedBeforeRequest("setup failed") : .requestNotSent("synthetic request not sent")
        }

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--file", fileURL.path, "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains("No request reached the reply worker"))
        let copy = try #require(preparedCopy.value)
        #expect(FileManager.default.fileExists(atPath: copy) == false)
    }

    @Test(arguments: ["launcher-error", "timeout", "cancelled", "cancelled-after-preflight", "cancelled-with-changed-copy", "cancelled-after-spawn"])
    func replySendAttachmentFailureBeforeHandoffCleansPreparedCopy(_ outcome: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let fileURL = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test attachment".utf8).write(to: fileURL)
        let preparedCopy = LockedBox<String?>(nil)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolve = {
                let resolved = try action.resolve()
                let payload = try #require(resolved.command.payload)
                let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
                let draft = try #require(request.attachmentDraft)
                preparedCopy.withLock { $0 = draft.copyPath }
                #expect(FileManager.default.fileExists(atPath: draft.copyPath))
                return resolved
            }
            if outcome == "launcher-error" {
                _ = try resolve()
                throw AppleError.upstream("synthetic launcher failure before handoff")
            }
            let cancelled = outcome == "cancelled"
            let stopped = LockedBox(false)
            let launcher = WorkerLauncher(testSpawnedPIDHook: { _ in
                if outcome == "cancelled-after-spawn" {
                    stopped.withLock { $0 = true }
                } else {
                    Issue.record("Unexpected worker dispatch")
                }
            })
            let result = try launcher.launchObserved(WorkerObservedAction(
                stateRoot: action.stateRoot, deadline: action.deadline,
                isCancelled: { stopped.value }, stoppedBeforeDispatch: action.stoppedBeforeDispatch, resolve: resolve,
                preflight: { resolved, workerContext in
                    if outcome.hasPrefix("cancelled-") {
                        let result = try action.preflight(resolved, workerContext)
                        if outcome == "cancelled-with-changed-copy" {
                            let copy = try #require(preparedCopy.value)
                            try Data("replacement".utf8).write(to: URL(fileURLWithPath: copy), options: .atomic)
                        }
                        if outcome != "cancelled-after-spawn" { stopped.withLock { $0 = true } }
                        return result
                    }
                    let context = WorkerObservedContext(deadline: cancelled ? action.deadline : .millisecondsFromNow(0),
                                                        isCancelled: { cancelled })
                    return try action.preflight(resolved, context)
                }, verify: action.verify))
            #expect(result.description == (outcome.hasPrefix("cancelled") ? "cancelled" : "timedOut"))
            let snapshot = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot,
                                                                        deadline: .millisecondsFromNow(1_000)) { lease in
                try lease.loadSnapshot()
            }
            #expect(snapshot.pending == nil)
            if outcome == "cancelled-after-spawn" {
                #expect(stopped.value)
                #expect(snapshot.receipts.map(\.disposition) == [.noDelivery])
            }
            return result
        }

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--file", fileURL.path, "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.upstream)
        let copy = try #require(preparedCopy.value)
        if outcome != "launcher-error" {
            let message = try #require(try errorPayload(from: result.stdout)["message"] as? String)
            #expect(message.contains("No request reached the reply worker"))
            #expect(!message.contains("send may have occurred"))
        }
        if outcome == "cancelled-with-changed-copy" {
            #expect(try Data(contentsOf: URL(fileURLWithPath: copy)) == Data("replacement".utf8))
            let diagnostic = try #require(try errorPayload(from: result.stdout)["message"] as? String)
            #expect(diagnostic.contains("No request reached the reply worker"))
            #expect(!diagnostic.contains("send may have occurred"))
            #expect(diagnostic.contains("Private copy cleanup was incomplete"))
            #expect(diagnostic.contains(URL(fileURLWithPath: copy).deletingLastPathComponent().path))
        } else {
            #expect(!FileManager.default.fileExists(atPath: copy))
        }
    }

    @Test(arguments: [false, true])
    func replySendAttachmentUncertainHandoffPreservesPreparedCopy(protocolViolation: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let fileURL = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test attachment".utf8).write(to: fileURL)
        let preparedCopy = LockedBox<String?>(nil)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let payload = try #require(resolved.command.payload)
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
            let draft = try #require(request.attachmentDraft)
            preparedCopy.withLock { $0 = draft.copyPath }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            return protocolViolation ? .protocolViolation("synthetic malformed reply") : .childRefusedOrFailed("target-drift-verification")
        }

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--file", fileURL.path, "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.upstream)
        let message = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(message.contains(protocolViolation ? "synthetic malformed reply" : "target-drift-verification"))
        #expect(message.contains("send may have occurred"))
        #expect(message.contains("Do not resend"))
        #expect(message.contains("imessage-cli undo-send OUTGOING_MESSAGE_GUID"))
        #expect(message.contains("messages automation recover"))
        #expect(message.contains("messages automation status"))
        let copy = try #require(preparedCopy.value)
        #expect(FileManager.default.fileExists(atPath: copy) == true)
    }

    @Test(arguments: ["success", "cancelled", "timeout", "journal-failure", "publication-failure", "cleanup-failure"])
    func replySendAttachmentRetainsCopyUntilDurableSuccess(finish: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let fileURL = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        let bytes = Data("apple-cli-test attachment".utf8)
        try bytes.write(to: fileURL)
        let operationID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let replyDBPath = fx.path
        let replyBase = fx.base
        let homePath = fx.homePath
        let preparedCopy = LockedBox<String?>(nil)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let payload = try #require(resolved.command.payload)
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: payload)
            let draft = try #require(request.attachmentDraft)
            preparedCopy.withLock { $0 = draft.copyPath }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            let sentURL = URL(fileURLWithPath: homePath).appendingPathComponent("Library/Messages/Attachments/zz/sent-reply.bin")
            try Data(contentsOf: URL(fileURLWithPath: draft.copyPath)).write(to: sentURL)
            try insertAttachmentReplyResultRow(path: replyDBPath, rowid: 1_000_000, guid: "sent-attachment-reply",
                                               attachmentRowid: 900, attachmentGUID: "sent-attachment-guid",
                                               filename: "~/Library/Messages/Attachments/zz/sent-reply.bin",
                                               totalBytes: draft.copySize, base: replyBase)
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            let verification = try #require(try action.verify(resolved, response, context))
            #expect(FileManager.default.fileExists(atPath: draft.copyPath) == true)
            switch finish {
            case "cancelled": return .cancelled
            case "timeout": return .timedOut
            case "publication-failure":
                let op = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                    let op = try lease.begin(resolved.journalRequest)
                    try lease.markUncertainAfterHandoff(operationID: op)
                    return op
                }
                try AppleAutomationJournal.withLockedJournalForCheckpointTesting(root: action.stateRoot,
                    deadline: action.deadline.journalDeadline, checkpointHook: .init(target: .afterRename) { _ in
                        throw AppleError.upstream("synthetic terminal journal failure")
                    }) { lease in
                        #expect(throws: (any Error).self) { try lease.recordObservedState(operationID: op) }
                    }
                try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { next in
                    let snapshot = try next.loadSnapshot()
                    #expect(snapshot.pending?.operationID == op && snapshot.pending?.phase == .uncertainAfterHandoff)
                    #expect(snapshot.receipts.isEmpty)
                    #expect(throws: (any Error).self) { _ = try next.begin(resolved.journalRequest) }
                }
                return .protocolViolation("journal-binding")
            case "journal-failure": return .protocolViolation("synthetic journal commit failure")
            case "cleanup-failure": try Data("changed copy".utf8).write(to: URL(fileURLWithPath: draft.copyPath))
            default: break
            }
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--file", fileURL.path, "--test-mode"])
                .run(dependencies: deps)
        }

        let copy = try #require(preparedCopy.value)
        if ["cancelled", "timeout", "journal-failure", "publication-failure"].contains(finish) {
            #expect(result.exitCode == AppleExit.upstream)
            #expect(FileManager.default.fileExists(atPath: copy))
            return
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        #expect(output["sent_message_guid"] as? String == "sent-attachment-reply")
        #expect(output["verification_source"] as? String == MessagesReplySendACKDetail.attachmentVerificationSource)
        let attachment = try #require(output["attachment"] as? [String: Any])
        #expect(attachment["attachment_guid"] as? String == "sent-attachment-guid")
        #expect(attachment["attachment_size"] as? Int == bytes.count)
        #expect(attachment["copy_cleanup"] as? String == (finish == "cleanup-failure" ? "incomplete" : "complete"))
        #expect(FileManager.default.fileExists(atPath: copy) == (finish == "cleanup-failure"))
    }

    @Test func replySendAcceptsMaximumRawTextButRejectsOverflow() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let deps = replyDependencies(fx)
        let maxText = "apple-cli-test " + String(repeating: "x", count: 2048 - "apple-cli-test ".utf8.count)
        let maxOutput = try payload(from: captureStdout {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--body", maxText, "--dry-run"])
                .run(dependencies: deps)
        })
        #expect(maxOutput["text_utf8_bytes"] as? Int == 2048)

        let overflow = maxText + "x"
        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--body", overflow, "--dry-run"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.usage)
    }

    @Test func replySendRejectsEncodedWorkerPayloadOverflowBeforeWorkerOrJournal() throws {
        let fx = try ChatFixture()
        let longGUID = "reply-target-" + String(repeating: "g", count: 500)
        let longChatGUID = "iMessage;-;+" + String(repeating: "1", count: 500)
        let longHandle = "+" + String(repeating: "1", count: 511)
        try fx.insertReplyTarget(rowid: 70, guid: longGUID)
        try fx.exec("UPDATE chat SET guid='\(longChatGUID)' WHERE ROWID=3;")
        try fx.exec("UPDATE handle SET id='\(longHandle)' WHERE ROWID=1;")
        let launched = LockedBox(false)
        let deps = replyDependencies(fx, allowedRecipients: [longHandle]) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }
        let maxText = "apple-cli-test " + String(repeating: "x", count: 2048 - "apple-cli-test ".utf8.count)

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--body", maxText, "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.usage)
        try fx.exec("UPDATE chat SET guid='iMessage;-;+12125550100' WHERE ROWID=3;")
        try fx.exec("UPDATE message SET guid='ordinary-target' WHERE ROWID=70;")
        try fx.exec("UPDATE handle SET id='+12125550100' WHERE ROWID=1;")
        let escaped = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", String(repeating: "\"", count: 2048), "--dry-run"]).run(dependencies: deps)
        }
        #expect(escaped.exitCode == AppleExit.usage)
        #expect(try errorPayload(from: escaped.stdout)["message"] as? String ==
            "The encoded reply exceeds 4,096 bytes including the target, roster and content. Try a shorter reply.")
        #expect(launched.value == false)
    }

    @Test(arguments: [false, true])
    func directReplyRefusesPartRangeChangeBeforeResolution(attachment: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let body = "apple-cli-test target"
        let changed = commandNativeArchive(body, [
            (commandNativePartKey, NSNumber(value: 2), commandReactionRange(body, "apple-cli-test"))
        ])
        let file = try scratch.directory().appendingPathComponent("apple-cli-test.txt")
        try Data("apple-cli-test attachment".utf8).write(to: file)
        let dbPath = fx.path
        let reachedResolve = LockedBox(false)
        let deps = replyDependencies(fx) { action in
            try replaceReplyAttributedBody(path: dbPath, rowid: 70, body: changed)
            reachedResolve.withLock { $0 = true }
            #expect(throws: Error.self) { _ = try action.resolve() }
            return .verificationFailed
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2", "--test-mode"] +
            (attachment ? ["--file", file.path] : ["--body", "apple-cli-test reply"])
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(reachedResolve.value && result.exitCode == AppleExit.upstream)
    }

    @Test func replySendPreflightRefusesTargetDriftBeforeWorkerMutation() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let driftDBPath = fx.path
        let deps = replyDependencies(fx) { action in
            let resolved = try action.resolve()
            try execReplySQL(path: driftDBPath, "UPDATE message SET guid='reply-target-drifted' WHERE ROWID=70;")
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(throws: Error.self) {
                _ = try action.preflight(resolved, context)
            }
            return .verificationFailed
        }

        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test func replySendPreflightRefusesBodyOwnershipAndPartGUIDDriftBeforeHandoff() throws {
        for drift in ["body", "ownership", "part-guid"] {
            let fx = try ChatFixture()
            try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
            if drift == "part-guid" {
                let body = commandNativeArchive("apple-cli-test target", [
                    (commandNativePartKey, NSNumber(value: 2), commandReactionRange("apple-cli-test target", "target")),
                    (commandNativeFileKey, "attachment-guid-1", commandReactionRange("apple-cli-test target", "target")),
                ])
                try replaceReplyAttributedBody(path: fx.path, rowid: 70, body: body)
            }
            let driftDBPath = fx.path
            let deps = replyDependencies(fx) { action in
                let resolved = try action.resolve()
                switch drift {
                case "body":
                    try execReplySQL(path: driftDBPath, "UPDATE message SET text='apple-cli-test changed target' WHERE ROWID=70;")
                case "ownership":
                    try execReplySQL(path: driftDBPath, "UPDATE message SET is_from_me=1 WHERE ROWID=70;")
                case "part-guid":
                    let changed = commandNativeArchive("apple-cli-test target", [
                        (commandNativePartKey, NSNumber(value: 2), commandReactionRange("apple-cli-test target", "target")),
                    ])
                    try replaceReplyAttributedBody(path: driftDBPath, rowid: 70, body: changed)
                default:
                    break
                }
                let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                #expect(throws: Error.self, "drift: \(drift)") {
                    _ = try action.preflight(resolved, context)
                }
                return .verificationFailed
            }

            let result = try captureCommand {
                try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"])
                    .run(dependencies: deps)
            }
            #expect(result.exitCode == AppleExit.upstream, Comment(rawValue: drift + result.stdout))
        }
    }

    @Test(arguments: [false, true])
    func cancellationOfCallingTaskStopsReplyBeforeHandoff(file: Bool) async throws {
        try await Task {
            let fx = try ChatFixture()
            try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
            let input = URL(fileURLWithPath: fx.homePath).appendingPathComponent("apple-cli-test-cancelled.txt")
            if file { try Data("synthetic attachment".utf8).write(to: input) }
            let inspected = LockedBox(false)
            let handoffAttempted = LockedBox(false)
            let deps = replyDependencies(fx, launchObservedWorker: { action in
                try WorkerLauncher(testIO: FailedReplySetupIO { handoffAttempted.withLock { $0 = true } }).launchObserved(action)
            }, captureReplyCleanState: { _, _ in
                inspected.withLock { $0 = true }
                withUnsafeCurrentTask { $0?.cancel() }
                return MessagesReplyCleanStateToken("synthetic")
            })
            let result = try captureCommand {
                try ReplySend.parse(Self.rootPart + ["--test-mode"] + (file ? ["--file", input.path] : ["--body", "apple-cli-test reply"])).run(dependencies: deps)
            }
            #expect(inspected.value && Task.isCancelled && !handoffAttempted.value)
            #expect(result.exitCode == AppleExit.upstream)
            let state = try readReactionJournalSnapshot(root: fx.homePath + "/messages-automation")
            #expect(state.pending == nil && state.receipts.isEmpty)
            if file {
                let scratch = fx.homePath + "/messages-automation/reply-attachments"
                #expect(try FileManager.default.contentsOfDirectory(atPath: scratch).isEmpty)
            }
        }.value
    }

    @Test func replySendVerifyHonorsCancellationBeforeDBPolling() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let operationID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let deps = replyDependencies(fx) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { true })
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            #expect(throws: WorkerProtocolError.cancelled) {
                _ = try action.verify(resolved, response, context)
            }
            return .cancelled
        }

        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test(arguments: [false, true])
    func replySendVerifyRejectsWrongACKDetailBeforeCleanProof(nested: Bool) throws {
        let fx = try ChatFixture()
        if nested { try fx.insertNestedReplyTarget() }
        else { try fx.insertReplyTarget(rowid: 70, guid: "reply-target") }
        let path = fx.path
        let base = fx.base
        let operationID = UUID()
        let verified = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            try insertReplyResultRow(path: path, rowid: 1_000_000, guid: "unverified-result", text: "apple-cli-test reply",
                                     base: base, parentGUID: nested ? "reply-root" : "reply-target")
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: "reply-send-unverified")
            #expect(try action.verify(resolved, response, context) == nil)
            #expect(verified.value == false)
            return .verificationFailed
        }, verifyReplyCleanState: { _, _, _ in
            verified.withLock { $0 = true }
            return MessagesReplyComposerProbeDetail.verified
        })

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", nested ? "71" : "70", "--part-index", "2",
                                 "--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test func replySendVerifyPollsUntilDelayedReplyRowAppears() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let operationID = UUID()
        let replyDBPath = fx.path
        let replyBase = fx.base
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            // Publish one complete receipt. A polling reader must never see a partial fixture.
            let body = "apple-cli-test reply"
            let archive = commandNativeArchive(body, [(commandNativePartKey, NSNumber(value: 0),
                                                       NSRange(location: 0, length: body.utf16.count))])
            let hex = archive.map { String(format: "%02x", $0) }.joined()
            let failure = LockedBox<String?>(nil)
            let writer = DispatchWorkItem {
                do {
                    try execReplySQL(path: replyDBPath, """
                        PRAGMA busy_timeout = 2000;
                        BEGIN IMMEDIATE;
                        INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,
                                             thread_originator_guid,thread_originator_part,attributedBody)
                        VALUES (1000000,'sent-reply','apple-cli-test reply',1,1,'iMessage',\(replyBase + 1_000_000),
                                0,'reply-target','2',X'\(hex)');
                        INSERT INTO chat_message_join VALUES (3,1000000);
                        COMMIT;
                        """)
                } catch {
                    failure.withLock { $0 = String(describing: error) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05, execute: writer)
            defer {
                #expect(writer.wait(timeout: .now() + 3) == .success)
                #expect(failure.value == nil)
            }
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
    }

    @Test func replySendVerifyStopsPollingAtDeadlineWithoutCleanProof() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let operationID = UUID()
        let verified = LockedBox(false)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let preflight = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, preflight) == .requiresMutation)
            let context = WorkerObservedContext(deadline: .millisecondsFromNow(0), isCancelled: { false })
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            #expect(throws: WorkerProtocolError.deadlineExpired) {
                _ = try action.verify(resolved, response, context)
            }
            #expect(verified.value == false)
            return .timedOut
        }, verifyReplyCleanState: { _, _, _ in
            verified.withLock { $0 = true }
            return MessagesReplyComposerProbeDetail.verified
        })

        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test func replySendVerifyRequiresIndependentParentCleanUIAfterDBProof() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let operationID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let replyDBPath = fx.path
        let replyBase = fx.base
        let captured = LockedBox(false)
        let verified = LockedBox(false)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"], launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            #expect(captured.value == true)
            try insertReplyResultRow(path: replyDBPath, rowid: 1_000_000, guid: "sent-reply", text: "apple-cli-test reply", base: replyBase)
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            #expect(throws: MessagesReplyComposerAXError.self) {
                _ = try action.verify(resolved, response, context)
            }
            #expect(verified.value == true)
            return .verificationFailed
        }, captureReplyCleanState: { _, _ in
            captured.withLock { $0 = true }
            return MessagesReplyCleanStateToken("synthetic-clean-state")
        }, verifyReplyCleanState: { _, _, _ in
            verified.withLock { $0 = true }
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        })

        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian], ["chat", "text-attachment", "text-multipart", "file-attachment", "file-archive", "file-null-ack", "file-null-lost", "file-multipart", "file-misplaced-marker"])
    func malformedReplyReceiptRefusesSuccessAndSavedGuidance(_ encoding: ChatFixture.UTF16Encoding, _ defect: String) throws {
        let fixture = try ChatFixture(utf16Encoding: encoding)
        try fixture.insertReplyTarget(rowid: 70, guid: "reply-target")
        let path = fixture.path, base = fixture.base
        let input = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        let bytes = Data("synthetic receipt".utf8)
        try bytes.write(to: input)
        let saved = URL(fileURLWithPath: fixture.homePath).appendingPathComponent("Library/Messages/Attachments/zz/saved.bin")
        let file = defect.hasPrefix("file-")
        let attempts = LockedBox(0)
        let staged = LockedBox<String?>(nil)
        let deps = replyDependencies(fixture, allowedRecipients: ["+12125550100"]) { action in
            if defect.hasPrefix("file-null") {
                // Production creates the private journal before preparing the staged file.
                _ = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { try $0.loadSnapshot() }
            }
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            attempts.withLock { $0 += 1 }
            if defect.hasPrefix("file-null") {
                try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                    let id = try lease.begin(resolved.journalRequest)
                    try lease.markUncertainAfterHandoff(operationID: id)
                }
                let wire = try #require(resolved.command.payload)
                let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: wire)
                staged.withLock { $0 = request.attachmentDraft?.copyPath }
            }
            if file {
                try bytes.write(to: saved)
                try insertAttachmentReplyResultRow(path: path, rowid: 1000, guid: "saved", attachmentRowid: 900,
                    attachmentGUID: "same-guid", filename: "~/Library/Messages/Attachments/zz/saved.bin", totalBytes: bytes.count, base: base)
            } else {
                try insertReplyResultRow(path: path, rowid: 1000, guid: "saved", text: "apple-cli-test reply", base: base)
            }
            switch defect {
            case "chat": try execReplySQL(path: path, "INSERT INTO chat_message_join VALUES(1,X'31303030')")
            case "text-multipart":
                let text = "apple-cli-test reply"
                let archive = commandNativeArchive(text, [
                    (commandNativePartKey, NSNumber(value: 0), NSRange(location: 0, length: 6)),
                    (commandNativePartKey, NSNumber(value: 1), NSRange(location: 6, length: text.utf16.count - 6))
                ])
                #expect(NativeMessageParts.decode(archive, requireExactText: true).nativeParts?.count == 2)
                try replaceReplyAttributedBody(path: path, rowid: 1000, body: archive)
            case "file-multipart", "file-misplaced-marker":
                let text = "\u{fffc}\n"
                let fileOffset = defect == "file-multipart" ? 0 : 1
                let archive = commandNativeArchive(text, [
                    (commandNativeFileKey, "same-guid", NSRange(location: fileOffset, length: 1)),
                    (commandNativePartKey, NSNumber(value: 0), NSRange(location: 0, length: 1)),
                    (commandNativePartKey, NSNumber(value: 1), NSRange(location: 1, length: 1))
                ])
                let parts = try #require(NativeMessageParts.decode(archive, requireExactText: true).nativeParts)
                #expect(parts.count == 2 && parts[fileOffset].attachmentGUID == "same-guid")
                try replaceReplyAttributedBody(path: path, rowid: 1000, body: archive)
            case "file-null-ack", "file-null-lost":
                try execReplySQL(path: path, "UPDATE message SET attributedBody=NULL WHERE ROWID=1000")
            case "file-archive":
                let marker = "\u{fffc}\n"
                let archive = commandNativeArchive(marker, [
                    (commandNativeFileKey, "same-guid", NSRange(location: 0, length: 2)),
                    (commandNativePartKey, NSNumber(value: 0), NSRange(location: 0, length: 1)),
                    (commandNativePartKey, NSNumber(value: 1), NSRange(location: 1, length: 1))
                ])
                #expect(NativeMessageParts.decode(archive, requireExactText: true).nativeParts?.compactMap(\.attachmentGUID) == ["same-guid", "same-guid"])
                try replaceReplyAttributedBody(path: path, rowid: 1000, body: archive)
            default: try execReplySQL(path: path, "INSERT INTO message_attachment_join VALUES(X'31303030',901)")
            }
            if defect == "file-null-lost" { return .childRefusedOrFailed("truncated-frame") }
            let id = UUID()
            let ack = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .ack,
                                     detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            #expect(try action.verify(resolved, ack, context) == nil)
            return .childRefusedOrFailed("target-drift-verification")
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2", "--test-mode"]
            + (file ? ["--file", input.path] : ["--body", "apple-cli-test reply"])
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains(defect == "file-null-lost" ? "truncated-frame" : "target-drift-verification"))
        #expect(!result.stdout.contains("Two local database samples showed one matching outgoing reply"))
        if defect.hasPrefix("file-null") {
            #expect(attempts.value == 1)
            let copy = try #require(staged.value)
            #expect(try Data(contentsOf: URL(fileURLWithPath: copy)) == bytes)
            let snapshot = try Self.replyState(fixture.homePath)
            #expect(snapshot.pending?.phase == .uncertainAfterHandoff && snapshot.receipts.isEmpty)
        }
    }

    @Test(arguments: ["reply-pre-return:ax-failure-verification",
                      "reply-pre-return:reply-composer-cleanup-failed",
                      "reply-pre-return:reply-composer-possible-draft-remains",
                      "reply-pre-return:reply-composer-possible-draft-remains:reply-attachment-clipboard-drift",
                      "reply-post-chooser:reply-composer-possible-draft-remains",
                      "reply-pre-return:reply-composer-cleanup-failed:reply-attachment-clipboard-drift",
                      "reply-post-chooser:reply-composer-cleanup-failed",
                      "reply-pre-return:target-drift-verification-window-mismatch",
                      "reply-pre-return:reply-attachment-ownership-after-paste-retained-panel",
                      "reply-pre-return:reply-attachment-ownership-before-return-field-focus",
                      "reply-post-chooser:ax-failure-verification:reply-attachment-clipboard-drift"])
    func contradictoryReplyFrameCannotClaimNoSend(_ detail: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let id = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                let resolved = try action.resolve()
                let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                #expect(try action.preflight(resolved, context) == .requiresMutation)
                let id = try lease.begin(resolved.journalRequest)
                try lease.markUncertainAfterHandoff(operationID: id)
                return id
            }
            let base = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .failed)
            var wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
            wire["detail"] = detail
            let response = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: wire))
            #expect(response.detail == nil)
            return .childRefusedOrFailed(response.failureReason)
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
        let advice = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(!advice.contains("did not attempt") && advice.contains("Do not resend"))
        #expect(advice.contains("The send may have occurred"))
        let journal = try Self.replyState(fx.homePath)
        #expect(journal.pending?.phase == .uncertainAfterHandoff && journal.receipts.isEmpty)
    }

    @Test func combinedReplyFailureSurvivesWireAndPreservesPendingHandoff() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let input = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("test".utf8).write(to: input)
        let detail = "target-drift:reply-attachment-clipboard-drift"
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let id = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                // The production launcher locks the private journal before staging the file.
                let resolved = try action.resolve()
                let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                #expect(try action.preflight(resolved, context) == .requiresMutation)
                let id = try lease.begin(resolved.journalRequest)
                try lease.markUncertainAfterHandoff(operationID: id)
                return id
            }
            let response = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .refused, detail: detail)
            let frame = try JSONDecoder().decode(WorkerResponse.self, from: JSONEncoder().encode(response))
            let reported = try #require(frame.detail)
            #expect(reported == detail)
            let invalidACK = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .ack, detail: detail)
            let decodedACK = try JSONDecoder().decode(WorkerResponse.self, from: JSONEncoder().encode(invalidACK))
            #expect(decodedACK.detail == nil)
            #expect(WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .refused,
                                   detail: "private-value:reply-attachment-clipboard-drift").detail == nil)
            return .childRefusedOrFailed(reported)
        }
        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--file", input.path, "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream && result.stdout.contains(detail))
        let advice = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(!advice.contains("The worker received the request but did not attempt to send the reply"))
        #expect(advice.contains("Inspect the panel, the saved thread"))
        #expect(advice.contains("The send may have occurred") && advice.contains("Do not resend"))
        let journal = try AppleAutomationJournal.withLockedJournal(root: fx.homePath + "/messages-automation",
            deadline: WorkerDeadline.millisecondsFromNow(5000).journalDeadline) { try $0.loadSnapshot() }
        #expect(journal.pending?.phase == .uncertainAfterHandoff && journal.receipts.isEmpty)
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func savedGroupGUIDRefusesAmbiguousUTF16Roster(_ encoding: ChatFixture.UTF16Encoding) throws {
        let fixture = try ChatFixture(utf16Encoding: encoding)
        let deps = replyDependencies(fixture)
        let args = ["--chat-guid", "iMessage;+;chat999"]
        let clean = try captureCommand { try ResolveGroup.parse(args).run(dependencies: deps) }
        #expect(clean.exitCode == nil)
        #expect(try payload(from: clean.stdout)["status"] as? String == "matched")
        try fixture.exec("INSERT INTO chat_handle_join VALUES(X'31',1)")
        let ambiguous = try captureCommand { try ResolveGroup.parse(args).run(dependencies: deps) }
        #expect(ambiguous.exitCode != nil)
        #expect(ambiguous.stdout.contains("ambiguous"))
    }

    @Test func unwitnessedTextChecksAttachmentCacheColumnBeforeDispatch() throws {
        let fixture = try ChatFixture()
        try fixture.insertReplyTarget(rowid: 70, guid: "reply-target")
        try fixture.exec("ALTER TABLE message DROP COLUMN cache_has_attachments")
        let dependencies = replyDependencies(fixture, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            _ = try action.preflight(resolved, WorkerObservedContext(deadline: action.deadline, isCancelled: { false }))
            Issue.record("Missing receipt column authorized dispatch")
            return .verificationFailed
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", "apple-cli-test reply", "--test-mode"]).run(dependencies: dependencies)
        }
        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stdout.contains("cache_has_attachments"))
    }

    @Test(arguments: ["exact", "old-date", "future-date", "relationship-count", "concurrent-send", "post-return-focus", "post-return-wrong-part", "journal-failure", "journal-reload", "lost-response", "lost-response-wrong-part", "launcher-cancelled", "deadline-expiry", "wrong-part", "duplicate", "missing"])
    func replySendReportsSavedTextSeparatelyFromPanelFailure(_ resultKind: String) throws {
        let fixture = try ChatFixture()
        try fixture.insertReplyTarget(rowid: 70, guid: "reply-target")
        let path = fixture.path
        let base = fixture.base
        let body = "apple-cli-test saved reply"
        let cancelled = LockedBox(false)
        let readsAfterCancellation = LockedBox(0)
        var dependencies = replyDependencies(fixture, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let id = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                let id = try lease.begin(resolved.journalRequest)
                try lease.markUncertainAfterHandoff(operationID: id)
                return id
            }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            if resultKind != "missing" {
                try insertReplyResultRow(path: path, rowid: 1_000_000, guid: "first-reply", text: body, base: base,
                                         parentPart: resultKind.hasSuffix("wrong-part") ? "1" : "2")
            }
            if resultKind == "old-date" || resultKind == "future-date" {
                let date: Int64 = resultKind == "old-date" ? 1 : Int64.max
                try execReplySQL(path: path, "UPDATE message SET date=\(date) WHERE ROWID=1000000")
            }
            if resultKind == "duplicate" {
                try insertReplyResultRow(path: path, rowid: 1_000_001, guid: "second-reply", text: body, base: base)
            }
            if resultKind == "concurrent-send" {
                try insertReplyResultRow(path: path, rowid: 1_000_001, guid: "other", text: "other chat", base: base, chatRowid: 1)
            }
            if resultKind == "launcher-cancelled" {
                cancelled.withLock { $0 = true }
                return .cancelled
            }
            if resultKind == "deadline-expiry" {
                Thread.sleep(forTimeInterval: Double(action.deadline.remainingNanoseconds) / 1e9 + 0.001)
                #expect(action.deadline.expired)
                return .timedOut
            }
            if resultKind.hasPrefix("lost-response") { return .childRefusedOrFailed("truncated-frame") }
            if resultKind.hasPrefix("journal-") {
                let ack = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .ack,
                                         detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
                #expect(try action.verify(resolved, ack, context) != nil)
                if resultKind == "journal-reload" {
                    try execReplySQL(path: path, "UPDATE message SET thread_originator_part='1' WHERE guid='first-reply'")
                    return .childRefusedOrFailed("unsafe-state-file")
                }
                return .protocolViolation("journal-binding")
            }
            if resultKind.hasPrefix("post-return-") {
                let frame = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .refused,
                                           detail: "reply-post-return:reply-composer-ownership-drift")
                return .childRefusedOrFailed(try #require(frame.detail))
            }
            return .childRefusedOrFailed(resultKind == "relationship-count" ? "target-drift-verification-relationship-count-changed" : "target-drift-verification")
        }
        let locate = dependencies.replyDatabaseLocation
        dependencies.replyDatabaseLocation = { book in
            if cancelled.value { readsAfterCancellation.withLock { $0 += 1 } }
            return try locate(book)
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", body, "--test-mode"]).run(dependencies: dependencies, deadline: .millisecondsFromNow(resultKind == "deadline-expiry" ? 1_000 : 30_000))
        }
        #expect(result.exitCode == AppleExit.upstream)
        let diagnostic = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        let reason = resultKind.hasPrefix("post-return-") ? "reply-composer-ownership-drift"
            : resultKind.hasPrefix("lost-response") ? "truncated-frame"
            : resultKind == "launcher-cancelled" ? "was cancelled"
            : resultKind == "deadline-expiry" ? "timed out" : resultKind == "journal-reload" ? "unsafe-state-file" : resultKind == "journal-failure" ? "journal-binding" : "target-drift-verification"
        #expect(diagnostic.contains(reason))
        #expect(readsAfterCancellation.value == 0)
        let journal = try AppleAutomationJournal.withLockedJournal(root: fixture.homePath + "/messages-automation",
            deadline: WorkerDeadline.millisecondsFromNow(5000).journalDeadline) { try $0.loadSnapshot() }
        #expect(journal.pending?.phase == .uncertainAfterHandoff && journal.receipts.isEmpty)
        #expect(diagnostic.contains("Do not resend"))
        #expect(diagnostic.contains("Two local database samples showed one matching outgoing reply in the requested thread") == ["exact", "old-date", "future-date", "relationship-count", "concurrent-send", "post-return-focus", "lost-response"].contains(resultKind))
        #expect(diagnostic.contains("Its current state was not rechecked") == resultKind.hasPrefix("journal-"))
    }

    @Test(arguments: ["drift", "wrong-part", "expiry"])
    func parentPanelFailureChecksTheSavedThreadAfterWorkerACK(_ scenario: String) throws {
        let moveToWrongPart = scenario == "wrong-part"
        let fixture = try ChatFixture()
        try fixture.insertReplyTarget(rowid: 70, guid: "reply-target")
        let path = fixture.path, base = fixture.base
        let body = "apple-cli-test parent verification"
        let dispatches = LockedBox(0)
        let checks = LockedBox(0)
        let observedExpiry = LockedBox(false)
        let readsAfterExpiry = LockedBox(0)
        var dependencies = replyDependencies(fixture, allowedRecipients: ["+12125550100"], launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            let id = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                let id = try lease.begin(resolved.journalRequest)
                try lease.markUncertainAfterHandoff(operationID: id)
                return id
            }
            dispatches.withLock { $0 += 1 }
            try insertReplyResultRow(path: path, rowid: 1000, guid: "saved", text: body, base: base)
            let response = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .ack,
                                          detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            do {
                _ = try action.verify(resolved, response, context)
                Issue.record("Parent panel verification should throw")
                return .verificationFailed
            } catch { return .childRefusedOrFailed(String(describing: error)) }
        }, verifyReplyCleanState: { _, _, deadline in
            checks.withLock { $0 += 1 }
            if scenario == "expiry" {
                #expect(deadline.remainingNanoseconds <= 8_000_000_000)
                Thread.sleep(forTimeInterval: min(8.01, Double(deadline.remainingNanoseconds) / 1e9 + 0.005))
                observedExpiry.withLock { $0 = true }
                return MessagesReplyComposerProbeDetail.verified
            }
            if moveToWrongPart {
                try execReplySQL(path: path, "UPDATE message SET thread_originator_part = '1' WHERE ROWID = 1000")
            }
            throw MessagesReplyComposerAXError.replyComposerOriginalDraftDrift
        })
        let locate = dependencies.replyDatabaseLocation
        dependencies.replyDatabaseLocation = { book in
            if observedExpiry.value { readsAfterExpiry.withLock { $0 += 1 } }
            return try locate(book)
        }
        let result = try captureCommand {
            try ReplySend.parse(Self.rootPart + ["--body", body, "--test-mode"]).run(dependencies: dependencies)
        }
        #expect(result.exitCode == AppleExit.upstream)
        let advice = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        if scenario != "expiry" { #expect(advice.contains("reply-composer-original-draft-drift")) }
        #expect(advice.contains("Do not resend"))
        #expect(advice.contains("Two local database samples showed one matching outgoing reply") == (scenario == "drift"))
        #expect(dispatches.value == 1 && checks.value == 1 && readsAfterExpiry.value == 0)
        let journal = try AppleAutomationJournal.withLockedJournal(root: fixture.homePath + "/messages-automation",
            deadline: WorkerDeadline.millisecondsFromNow(5000).journalDeadline) { try $0.loadSnapshot() }
        #expect(journal.pending?.phase == .uncertainAfterHandoff && journal.receipts.isEmpty)
    }

    @Test(arguments: [false, true], ["target-drift-verification", "reply-post-return:reply-attachment-clipboard-drift",
                                     "reply-post-chooser:reply-attachment-ownership-after-paste-retained-panel",
                                     "reply-post-chooser:reply-attachment-ownership-after-paste-field-focus",
                                     "reply-post-chooser:reply-attachment-ownership-after-paste-modal-present"])
    func replySendReportsSavedFileAfterPanelFailureOnlyWhenBytesMatch(_ matchingBytes: Bool, _ failure: String) throws {
        let fixture = try ChatFixture()
        try fixture.insertReplyTarget(rowid: 70, guid: "reply-target")
        let input = try scratch.directory().appendingPathComponent("apple-cli-test-file.txt")
        try Data("apple-cli-test content".utf8).write(to: input)
        let home = fixture.homePath
        let path = fixture.path
        let base = fixture.base
        let deps = replyDependencies(fixture, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: #require(resolved.command.payload))
            let draft = try #require(request.attachmentDraft)
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            let saved = URL(fileURLWithPath: home).appendingPathComponent("Library/Messages/Attachments/zz/sent-reply.bin")
            var bytes = try Data(contentsOf: URL(fileURLWithPath: draft.copyPath))
            if !matchingBytes { bytes[bytes.startIndex] ^= 1 }
            try bytes.write(to: saved)
            try insertAttachmentReplyResultRow(path: path, rowid: 1_000_000, guid: "sent-file",
                                               attachmentRowid: 900, attachmentGUID: "saved-file",
                                               filename: "~/Library/Messages/Attachments/zz/sent-reply.bin",
                                               totalBytes: draft.copySize, base: base)
            let id = UUID()
            let response = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .refused, detail: failure)
            let frame = try JSONDecoder().decode(WorkerResponse.self, from: JSONEncoder().encode(response))
            return .childRefusedOrFailed(try #require(frame.detail))
        }
        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--file", input.path, "--test-mode"]).run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
        let message = try #require(try errorPayload(from: result.stdout)["message"] as? String)
        #expect(message.contains("Two local database samples showed one matching outgoing reply in the requested thread") == matchingBytes)
        #expect(message.contains("Do not resend"))
        #expect(!message.contains("The worker received the request but did not attempt to send the reply"))
        if failure.hasPrefix("reply-post-return:") { #expect(message.contains("reply-attachment-clipboard-drift")) }
    }

    @Test func directReplyRequiresSpontaneousRestorationAndIndependentParentProof() throws {
        for detail in [MessagesReplySendACKDetail.alreadyRestoredVerified, MessagesReplySendACKDetail.retainedEmptyCancelledVerified] {
            let fx = try ChatFixture()
            try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
            let operationID = UUID()
            let replyDBPath = fx.path
            let replyBase = fx.base
            let verified = LockedBox(false)
            let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"], launchObservedWorker: { action in
                let resolved = try action.resolve()
                let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
                #expect(try action.preflight(resolved, context) == .requiresMutation)
                try insertReplyResultRow(path: replyDBPath, rowid: 1_000_000, guid: "sent-reply", text: "apple-cli-test reply", base: replyBase)
                let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                              category: .ack, detail: detail)
                if detail == MessagesReplySendACKDetail.retainedEmptyCancelledVerified {
                    #expect(try action.verify(resolved, response, context) == nil)
                    return .verificationFailed
                }
                let verification = try #require(try action.verify(resolved, response, context))
                #expect(verification.contains("database reply correspondence"))
                return .observedState(operationID: operationID, verification: verification)
            }, verifyReplyCleanState: { _, token, _ in
                #expect((token.value as? String) == "synthetic-clean-state")
                verified.withLock { $0 = true }
                return MessagesReplyComposerProbeDetail.verified
            })

            let result = try captureCommand {
                try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                     "--body", "apple-cli-test reply", "--test-mode"])
                    .run(dependencies: deps)
            }
            if detail == MessagesReplySendACKDetail.retainedEmptyCancelledVerified {
                #expect(result.exitCode != nil)
                #expect(!verified.value)
            } else {
                #expect(result.exitCode == nil, Comment(rawValue: detail + result.stdout))
                #expect(verified.value)
            }
        }
    }

    @Test(arguments: ["error", "is_sent"])
    func replySendRefusesUnavailableStatusBeforeHandoff(_ column: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        try fx.exec("ALTER TABLE message DROP COLUMN \(column)")
        let deps = replyDependencies(fx) { action in
            _ = try action.resolve()
            Issue.record("Missing send status allowed handoff preparation")
            return .verificationFailed
        }
        let flags = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                     "--body", "apple-cli-test reply", "--test-mode"]
        let preview = try captureCommand {
            try ReplySend.parse(flags + ["--dry-run"]).run(dependencies: deps)
        }
        #expect(preview.exitCode == nil)
        let execution = try captureCommand {
            try ReplySend.parse(flags).run(dependencies: deps)
        }
        #expect(execution.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: execution.stdout)
        #expect((error["message"] as? String)?.contains(column) == true)
    }

    @Test(arguments: ["failed", "pending", "malformed", "missing", "wrong-service", "unexpected-attachment", "attachment-flag", "malformed-flag", "archive-null", "archive-file", "archive-text-mismatch", "unreadable-archive", "shadowed-alias", "fractional-roster", "target-file"], ["reply-selected", "reply-root"])
    func textReplyRequiresPersistedSendStatus(_ state: String, _ parent: String) throws {
        let fx = try ChatFixture()
        try fx.insertNestedReplyTarget()
        let path = fx.path
        let base = fx.base
        let handoffs = LockedBox(0)
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            let operationID = try AppleAutomationJournal.withLockedJournal(root: action.stateRoot, deadline: action.deadline.journalDeadline) { lease in
                let id = try lease.begin(resolved.journalRequest)
                try lease.markUncertainAfterHandoff(operationID: id)
                return id
            }
            handoffs.withLock { $0 += 1 }
            try insertReplyResultRow(path: path, rowid: 1_000_000, guid: "outgoing", text: "apple-cli-test reply",
                                     base: base, parentGUID: parent)
            switch state {
            case "target-file": break
            case "failed": try execReplySQL(path: path, "UPDATE message SET error=4 WHERE ROWID=1000000")
            case "pending": try execReplySQL(path: path, "UPDATE message SET is_sent=0 WHERE ROWID=1000000")
            case "malformed": try execReplySQL(path: path, "UPDATE message SET is_sent=X'31' WHERE ROWID=1000000")
            case "archive-null": try execReplySQL(path: path, "UPDATE message SET attributedBody=NULL WHERE ROWID=1000000")
            case "archive-file":
                let body = "apple-cli-test reply"
                let range = NSRange(location: 0, length: body.utf16.count)
                let archive = commandNativeArchive(body, [(commandNativePartKey, NSNumber(value: 0), range),
                                                         (commandNativeFileKey, "file-without-join", range)])
                let hex = archive.map { String(format: "%02x", $0) }.joined()
                try execReplySQL(path: path, "UPDATE message SET attributedBody=X'\(hex)', cache_has_attachments=0 WHERE ROWID=1000000")
            case "archive-text-mismatch":
                let body = "a different body"
                let archive = commandNativeArchive(body, [(commandNativePartKey, NSNumber(value: 0), NSRange(location: 0, length: body.utf16.count))])
                let hex = archive.map { String(format: "%02x", $0) }.joined()
                try execReplySQL(path: path, "UPDATE message SET attributedBody=X'\(hex)' WHERE ROWID=1000000")
            case "unreadable-archive":
                try execReplySQL(path: path, "UPDATE message SET attributedBody=X'0001', cache_has_attachments=0 WHERE ROWID=1000000")
            case "shadowed-alias":
                try execReplySQL(path: path, """
                    ALTER TABLE message ADD COLUMN _rowid_ INTEGER;
                    UPDATE message SET _rowid_=1000000, cache_has_attachments=0 WHERE ROWID=70;
                    UPDATE message SET _rowid_=70, cache_has_attachments=1 WHERE ROWID=1000000;
                    """)
            case "attachment-flag": try execReplySQL(path: path, "UPDATE message SET cache_has_attachments=1 WHERE ROWID=1000000")
            case "fractional-roster": try execReplySQL(path: path, "INSERT INTO chat_handle_join(chat_id,handle_id) VALUES(3.5,1)")
            case "wrong-service": try execReplySQL(path: path, "UPDATE message SET service='SMS' WHERE ROWID=1000000")
            case "malformed-flag": try execReplySQL(path: path, "UPDATE message SET cache_has_attachments=X'30' WHERE ROWID=1000000")
            case "unexpected-attachment": try execReplySQL(path: path, "INSERT INTO message_attachment_join VALUES(1000000,10)")
            default: try execReplySQL(path: path, "ALTER TABLE message DROP COLUMN is_sent")
            }
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            do {
                if let proof = try action.verify(resolved, response, context) {
                    return .observedState(operationID: operationID, verification: proof)
                }
                return .verificationFailed
            } catch { return .childRefusedOrFailed(String(describing: error)) }
        }, verifyReplyCleanState: { _, _, _ in
            if state == "target-file" { try execReplySQL(path: path, "UPDATE message SET cache_has_attachments=1 WHERE ROWID=71") }
            return "synthetic-clean"
        })
        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "71", "--part-index", "2", "--body", "apple-cli-test reply",
                                 "--test-mode"]).run(dependencies: deps)
        }
        #expect(handoffs.value == 1)
        #expect(result.exitCode == AppleExit.upstream)
        #expect(!result.stdout.contains("one matching outgoing reply"))
        let journal = try AppleAutomationJournal.withLockedJournal(root: fx.homePath + "/messages-automation",
            deadline: WorkerDeadline.millisecondsFromNow(5000).journalDeadline) { try $0.loadSnapshot() }
        #expect(journal.pending != nil && journal.receipts.isEmpty)
    }

    @Test(arguments: [false, true])
    func replySendExcludesMatchingRowThatPredatesHandoff(linkedAfterPreflight: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let path = fx.path
        let base = fx.base
        if linkedAfterPreflight {
            try fx.insertReplyResult(rowid: 1_000_000, guid: "existing", text: "apple-cli-test reply", chatRowid: 1)
        }
        let deps = replyDependencies(fx, launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            if linkedAfterPreflight {
                try execReplySQL(path: path, "UPDATE chat_message_join SET chat_id=3 WHERE message_id=1000000")
            }
            let id = UUID()
            let response = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .ack,
                                          detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            if let proof = try action.verify(resolved, response, context) {
                return .observedState(operationID: id, verification: proof)
            }
            return .verificationFailed
        }, captureReplyCleanState: { _, _ in
            if !linkedAfterPreflight {
                try insertReplyResultRow(path: path, rowid: 1_000_000, guid: "existing",
                                         text: "apple-cli-test reply", base: base)
            }
            return MessagesReplyCleanStateToken("synthetic-clean-state")
        })
        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == AppleExit.upstream)
        #expect(!result.stdout.contains("sent_message_guid"))
    }

    @Test(arguments: [false, true].flatMap { file in
        let changes = ["shared", "shared-during-clean", "shared-parent", "shared-parent-during-clean", "malformed-link", "duplicate-guid", "blob-guid", "replaced-guid", "unrelated",
                                     "send-failed", "reparented", "payload-changed", "new-matching-row",
                                     "equivalent-identifier", "rebound-row", "stored-body-le", "stored-body-be",
                                     "stored-parent-le", "stored-parent-be", "selected-blob", "selected-blob-during-clean",
                                     "selected-text-le", "selected-text-be", "selected-null", "literal-le", "literal-be"]
        return (changes + [file ? "archive-wrong-file" : "archive-removed"]).map { (file, $0) }
    })
    func replyReceiptRequiresStableEvidence(file: Bool, change: String) throws {
        let encoding: ChatFixture.UTF16Encoding? = switch change {
        case "stored-body-le", "stored-parent-le", "selected-text-le", "literal-le": .littleEndian
        case "stored-body-be", "stored-parent-be", "selected-text-be", "literal-be": .bigEndian
        default: nil
        }
        let fx = try ChatFixture(utf16Encoding: encoding)
        let literal = change.hasPrefix("selected-text") || change.hasPrefix("literal")
        let targetText = literal ? "apple-cli-test target�" : "apple-cli-test target"
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", text: targetText)
        if change == "selected-null" { try fx.exec("UPDATE message SET text=NULL WHERE ROWID=70") }
        let resultGUID = change == "equivalent-identifier" && !file ? "sent-é" : "sent-reply"
        let fileGUID = change == "equivalent-identifier" ? "file-é" : "sent-file"
        let path = fx.path
        let base = fx.base
        let sentFile = URL(fileURLWithPath: fx.homePath)
            .appendingPathComponent("Library/Messages/Attachments/zz/sent-reply.bin")
        let bytes = Data("apple-cli-test receipt".utf8)
        let input = try scratch.directory().appendingPathComponent("apple-cli-test-receipt.txt")
        if file { try bytes.write(to: input) }
        let cleaned = LockedBox(false)
        let invalidStoredText = LockedBox(false)
        let handoffs = LockedBox(0)
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"], launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            handoffs.withLock { $0 += 1 }
            if file {
                try bytes.write(to: sentFile)
                try insertAttachmentReplyResultRow(path: path, rowid: 1000, guid: resultGUID,
                                                   attachmentRowid: 900, attachmentGUID: fileGUID,
                                                   filename: "~/Library/Messages/Attachments/zz/sent-reply.bin",
                                                   totalBytes: bytes.count, base: base)
            } else {
                try insertReplyResultRow(path: path, rowid: 1000, guid: resultGUID, text: "apple-cli-test reply", base: base)
            }
            if change == "selected-blob" {
                try execReplySQL(path: path, "UPDATE message SET text=CAST(text AS BLOB) WHERE ROWID=70")
            }
            if change == "shared-parent" {
                try execReplySQL(path: path, "INSERT INTO chat_message_join VALUES (1, 70)")
            }
            if change == "shared" {
                try execReplySQL(path: path, "INSERT INTO chat_message_join VALUES (1, 1000)")
            }
            let op = UUID()
            let response = WorkerResponse(schemaVersion: 1, operationID: op, nonce: op, category: .ack,
                                          detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            do {
                guard let verification = try action.verify(resolved, response, context) else { return .verificationFailed }
                return .observedState(operationID: op, verification: verification)
            } catch SQLiteReadTransaction.Failure.invalidText where encoding != nil {
                invalidStoredText.withLock { $0 = true }
                return .childRefusedOrFailed("invalid stored text")
            } catch let error as AppleError where change.hasPrefix("shared-parent") || change.hasPrefix("selected-blob") {
                #expect(error.type == AppleErrorType.validation)
                // Match the production launcher's handling after handoff.
                return .childRefusedOrFailed(String(describing: error))
            }
        }, verifyReplyCleanState: { _, _, _ in
            cleaned.withLock { $0 = true }
            switch change {
            case "archive-wrong-file":
                let marker = "\u{fffc}"
                let range = NSRange(location: 0, length: 1)
                let archive = commandNativeArchive(marker, [(commandNativePartKey, NSNumber(value: 0), range),
                                                            (commandNativeFileKey, "other-file", range)])
                try execReplySQL(path: path, "UPDATE message SET text='\(marker)' WHERE ROWID=1000")
                try replaceReplyAttributedBody(path: path, rowid: 1000, body: archive)
            case "archive-removed":
                try execReplySQL(path: path, "UPDATE message SET attributedBody=NULL WHERE ROWID=1000")
            case "send-failed":
                try execReplySQL(path: path, "UPDATE message SET error=1 WHERE ROWID=1000")
            case "reparented":
                try execReplySQL(path: path, "UPDATE message SET thread_originator_part='3' WHERE ROWID=1000")
            case "payload-changed":
                if file {
                    try Data(repeating: 65, count: bytes.count).write(to: sentFile)
                } else {
                    try execReplySQL(path: path, "UPDATE message SET text='changed' WHERE ROWID=1000")
                }
            case "new-matching-row":
                if file {
                    try insertAttachmentReplyResultRow(path: path, rowid: 1001, guid: "second", attachmentRowid: 901,
                                                       attachmentGUID: "second-file", filename: "~/Library/Messages/Attachments/zz/sent-reply.bin",
                                                       totalBytes: bytes.count, base: base)
                } else {
                    try insertReplyResultRow(path: path, rowid: 1001, guid: "second", text: "apple-cli-test reply", base: base)
                }
            case "equivalent-identifier":
                if file {
                    try execReplySQL(path: path, "UPDATE attachment SET guid='file-e\u{301}' WHERE ROWID=900")
                } else {
                    try execReplySQL(path: path, "UPDATE message SET guid='sent-e\u{301}' WHERE ROWID=1000")
                }
            case "rebound-row":
                try execReplySQL(path: path, """
                    UPDATE message SET ROWID=1001 WHERE ROWID=1000;
                    UPDATE chat_message_join SET message_id=1001 WHERE message_id=1000;
                    UPDATE message_attachment_join SET message_id=1001 WHERE message_id=1000;
                    """)
            case "stored-body-le", "stored-body-be", "stored-parent-le", "stored-parent-be":
                let column = change.hasPrefix("stored-body") ? "text" : "thread_originator_guid"
                let bytes = encoding == .littleEndian ? "00D8" : "D800"
                try execReplySQL(path: path, "UPDATE message SET \(column)=CAST(X'\(bytes)' AS TEXT) WHERE ROWID=1000")
            case "selected-blob-during-clean":
                try execReplySQL(path: path, "UPDATE message SET text=CAST(text AS BLOB) WHERE ROWID=70")
            case "selected-text-le", "selected-text-be":
                // Preserve the valid prefix and replace only the literal U+FFFD with an unpaired surrogate.
                let suffix = encoding == .littleEndian ? "00D8" : "D800"
                try execReplySQL(path: path, "UPDATE message SET text=CAST(CAST('apple-cli-test target' AS BLOB) || X'\(suffix)' AS TEXT) WHERE ROWID=70")
            case "shared-parent-during-clean":
                try execReplySQL(path: path, "INSERT INTO chat_message_join VALUES (1, 70)")
            case "shared-during-clean":
                try execReplySQL(path: path, "INSERT INTO chat_message_join VALUES (1, 1000)")
            case "malformed-link":
                try execReplySQL(path: path, "INSERT INTO chat_message_join VALUES (1, CAST('1000' AS BLOB))")
            case "duplicate-guid", "unrelated":
                try insertReplyResultRow(path: path, rowid: 1001, guid: change == "duplicate-guid" ? "sent-reply" : "other",
                                         text: "apple-cli-test other chat", base: base, chatRowid: 1)
            case "blob-guid":
                try execReplySQL(path: path, "INSERT INTO message(ROWID,guid) SELECT 1001, CAST(guid AS BLOB) FROM message WHERE ROWID=1000")
            case "replaced-guid":
                try execReplySQL(path: path, "UPDATE message SET guid='replaced' WHERE ROWID=1000")
            default: break
            }
            return MessagesReplyComposerProbeDetail.verified
        })
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                    "--test-mode"] + (file ? ["--file", input.path] : ["--body", "apple-cli-test reply"])
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(handoffs.value == 1)
        #expect(invalidStoredText.value == (encoding != nil && !change.hasPrefix("literal")))
        #expect(cleaned.value == (change != "shared" && change != "shared-parent" && change != "selected-blob"))
        if change == "selected-null" || change.hasPrefix("literal") {
            #expect(result.exitCode == nil)
            #expect(try payload(from: result.stdout)["sent_message_guid"] as? String == "sent-reply")
        } else {
            #expect(result.exitCode == AppleExit.upstream)
            #expect(!result.stdout.contains("sent_message_guid"))
        }
    }

    @Test func replySendExecuteVerifiesFreshDBCorrespondenceBeforeSuccess() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let operationID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let replyDBPath = fx.path
        let replyBase = fx.base
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            #expect(resolved.command.name == "messages.reply.send")
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            try insertReplyResultRow(path: replyDBPath, rowid: 1_000_000, guid: "sent-reply", text: "apple-cli-test reply", base: replyBase)
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                          category: .ack, detail: MessagesReplySendACKDetail.alreadyRestoredVerified)
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--body", "apple-cli-test reply", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        #expect(output["dry_run"] as? Bool == false)
        #expect(output["executed"] as? Bool == true)
        #expect(output["sent_message_guid"] as? String == "sent-reply")
        #expect(output["sent_message_rowid"] as? Int == 1_000_000)
        #expect(output["parent_message_guid"] as? String == "reply-target")
        #expect(output["parent_native_part"] as? Int == 2)
    }

    @Test func replySendHelpHasNoExperimentalHandoffFlag() {
        #expect(!ReplySend.helpMessage().contains("--experimental-ui-handoff"))
    }

    @Test(arguments: [
        ("+12125550100", "merchant12125550100"),
        ("merchant12125550100", "+1 (212) 555-0100"),
        ("merchant", "unrelated"),
        ("first@@example.com", "first@@example.com")
    ])
    func replySandboxRefusesMalformedRecipientIdentities(_ participant: String, _ allowed: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        try fx.exec("UPDATE handle SET id='\(participant)' WHERE ROWID=1")
        let launched = LockedBox(false)
        let deps = replyDependencies(fx, allowedRecipients: [allowed]) { _ in
            launched.withLock { $0 = true }
            return .timedOut
        }
        let file = try scratch.directory().appendingPathComponent("apple-cli-test-reply.txt")
        try Data("apple-cli-test attachment".utf8).write(to: file)
        let target = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2", "--test-mode"]
        for input in [["--body", "apple-cli-test reply"], ["--file", file.path]] {
            for mode in ["--dry-run", "--execute"] {
                let result = try captureCommand {
                    try ReplySend.parse(target + input + [mode])
                        .run(dependencies: deps)
                }
                #expect(result.exitCode == AppleExit.permissionDenied)
                #expect(launched.value == false)
                #expect(!FileManager.default.fileExists(atPath: fx.homePath + "/messages-automation"))
            }
        }
    }

    @Test(arguments: [false, true])
    func replySandboxRequiresNativeTargetLabel(_ execute: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target", text: "ordinary target")
        try fx.exec("UPDATE message SET text='apple-cli-test target' WHERE ROWID=70")
        let launched = LockedBox(false)
        let deps = replyDependencies(fx) { _ in
            launched.withLock { $0 = true }
            return .verificationFailed
        }
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                    "--body", "apple-cli-test reply", "--test-mode",
                    execute ? "--execute" : "--dry-run"]
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(result.exitCode == AppleExit.permissionDenied)
        #expect(!launched.value)
    }

    @Test(arguments: [true, false])
    func replyWorkerRechecksNativeTargetLabel(_ sandbox: Bool) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let path = fx.path, checked = LockedBox(false)
        let deps = replyDependencies(fx) { action in
            let resolved = try action.resolve()
            let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: #require(resolved.command.payload))
            let validator = MessagesReplyWorkerTarget(databasePath: path)
            try validator.validate(request, deadline: action.deadline)
            // Change the label only. Both prefixes occupy 14 UTF-16 units, so
            // the selected part retains its original range in the ordinary run.
            let text = "ordinary-label target"
            let archive = commandNativeArchive(text, [
                (commandNativePartKey, NSNumber(value: 2), commandReactionRange(text, "target")),
            ])
            try replaceReplyAttributedBody(path: path, rowid: 70, body: archive)
            if sandbox {
                #expect(throws: MessagesReplyComposerAXError.targetDrift) {
                    try validator.validate(request, deadline: action.deadline)
                }
            } else {
                try validator.validate(request, deadline: action.deadline)
            }
            checked.withLock { $0 = true }
            return .verificationFailed
        }
        var args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                    "--body", "apple-cli-test reply", "--execute"]
        if sandbox { args.append("--test-mode") }
        _ = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        #expect(checked.value)
    }

    @Test(arguments: ["NULL", "'apple-cli-test alternate display'"])
    func replySandboxAllowsLabeledArchiveWithOptionalDisplay(_ displayed: String) throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        try fx.exec("UPDATE message SET text=\(displayed) WHERE ROWID=70")
        let deps = replyDependencies(fx)
        let args = ["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                    "--body", "apple-cli-test reply", "--dry-run", "--test-mode"]
        let result = try captureCommand { try ReplySend.parse(args).run(dependencies: deps) }
        let preview = try payload(from: result.stdout)
        #expect(result.exitCode == nil)
        #expect(preview["dry_run"] as? Bool == true)
        #expect(preview["executed"] as? Bool == false)
    }

    @Test func replySendSandboxRequiresLabeledTextAndAllowedRecipient() throws {
        let fx = try ChatFixture()
        try fx.insertReplyTarget(rowid: 70, guid: "reply-target")
        let deps = replyDependencies(fx, allowedRecipients: ["+12125550199"])

        let result = try captureCommand {
            try ReplySend.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                 "--body", "plain reply", "--dry-run", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.permissionDenied)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.safetyViolation)
    }

    @Test func reactionImplicitRemoveKeepsResolvedDesiredKeyAfterStateTurnsAbsent() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-heart", associatedGUID: "p:2/reaction-target",
                              type: 2000, date: fx.base + 11)
        let operationID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let reactionDBPath = fx.path
        let reactionDate = fx.base + 12
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected reaction no-op: \(verification)")
            case .requiresMutation:
                break
            }
            try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "remove-heart",
                                  associatedGUID: "p:2/reaction-target", type: 3000,
                                  date: reactionDate)
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID,
                                          nonce: operationID, category: .ack,
                                          detail: "reaction-remove-changed-verified")
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                      "--part-index", "2", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)

        #expect(output["desired_reaction_key"] as? String == "heart")
        #expect(output["observed_state"] as? String == "observedState")
        let inspect = try #require(output["inspect"] as? [String: Any])
        let current = try #require(inspect["current_outgoing"] as? [String: Any])
        #expect(current["status"] as? String == "absent")
    }

    @Test func reactionVerificationRejectsRowidRetargetedToDifferentGuid() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let reactionDBPath = fx.path
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected reaction no-op: \(verification)")
            case .requiresMutation:
                break
            }
            try updateMessageGUID(path: reactionDBPath, rowid: 70, guid: "retargeted-message")
            let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: "reaction-set-changed-verified")
            if let verification = try action.verify(resolved, response, context) {
                throw ReactionTestFailure("verification unexpectedly accepted retargeted identity: \(verification)")
            }
            return .verificationFailed
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.upstream)
    }

    @Test func reactionVerificationRejectsFreshAmbiguityForResolvedTarget() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let reactionDBPath = fx.path
        let duplicateDate = fx.base + 14
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected reaction no-op: \(verification)")
            case .requiresMutation:
                break
            }
            try insertBareMessage(path: reactionDBPath, rowid: 71, guid: "reaction-target", date: duplicateDate)
            let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: "reaction-set-changed-verified")
            if let verification = try action.verify(resolved, response, context) {
                throw ReactionTestFailure("verification unexpectedly accepted ambiguous identity: \(verification)")
            }
            return .verificationFailed
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.upstream)
    }

    @Test func reactionObservedOutputUsesInspectCapturedBeforePostLockDrift() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let operationID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let reactionDBPath = fx.path
        let firstReactionDate = fx.base + 12
        let secondReactionDate = fx.base + 13
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected reaction no-op: \(verification)")
            case .requiresMutation:
                break
            }
            try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "reaction-like",
                                  associatedGUID: "p:2/reaction-target", type: 2001,
                                  date: firstReactionDate)
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID,
                                          nonce: operationID, category: .ack,
                                          detail: "reaction-set-changed-verified")
            let verification = try #require(try action.verify(resolved, response, context))
            try insertReactionRow(path: reactionDBPath, rowid: 102, guid: "reaction-heart",
                                  associatedGUID: "p:2/reaction-target", type: 2000,
                                  date: secondReactionDate)
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        let inspect = try #require(output["inspect"] as? [String: Any])
        let current = try #require(inspect["current_outgoing"] as? [String: Any])
        #expect(current["key"] as? String == "like")
    }

    @Test func reactionNoOpOutputUsesPreflightInspectBeforePostLockDrift() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-like", associatedGUID: "p:2/reaction-target",
                              type: 2001, date: fx.base + 11)
        let reactionDBPath = fx.path
        let removalDate = fx.base + 12
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected DB no-op: \(verification)")
            case .requiresMutation:
                let operationID = UUID(uuidString: "20202020-2020-4020-8020-202020202020")!
                let response = WorkerResponse(schemaVersion: 1, operationID: operationID, nonce: operationID,
                                              category: .ack, detail: "reaction-set-unchanged-verified")
                let verification = try #require(try action.verify(resolved, response, context))
                try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "remove-like",
                                      associatedGUID: "p:2/reaction-target", type: 3001,
                                      date: removalDate)
                return .observedState(operationID: operationID, verification: verification)
            }
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        let inspect = try #require(output["inspect"] as? [String: Any])
        let current = try #require(inspect["current_outgoing"] as? [String: Any])
        #expect(current["key"] as? String == "like")
        #expect(output["verification_source"] as? String == "ui_selected_state_and_database_identity")
        #expect(output["reaction_changed"] as? Bool == false)
    }

    @Test func reactionExplicitCustomSetLaunchesWorkerWithExactPayload() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let observedCommand = LockedBox<WorkerCommand?>(nil)
        let operationID = UUID(uuidString: "23232323-2323-4323-8323-232323232323")!
        let reactionDBPath = fx.path
        let reactionDate = fx.base + 12
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            observedCommand.withLock { $0 = resolved.command }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            guard case .requiresMutation = try action.preflight(resolved, context) else {
                throw ReactionTestFailure("unexpected custom set no-op")
            }
            try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "reaction-custom",
                                  associatedGUID: "p:2/reaction-target", type: 2006,
                                  date: reactionDate, emoji: "👍🏽")
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID,
                                          nonce: operationID, category: .ack,
                                          detail: "reaction-set-changed-verified")
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReactionSet.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                   "--emoji", "👍🏽", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        let command = try #require(observedCommand.value)
        #expect(command.name == "messages.reaction.set")
        let payloadData = try #require(command.payload)
        let workerPayload = try JSONDecoder().decode(MessagesReactionWorkerPayload.self, from: payloadData)
        #expect(workerPayload.operation == .set)
        #expect(workerPayload.reaction == .custom("👍🏽"))
        #expect(output["desired_reaction_key"] as? String == "custom:👍🏽")
        #expect(output["reaction_changed"] as? Bool == true)
        let inspect = try #require(output["inspect"] as? [String: Any])
        let current = try #require(inspect["current_outgoing"] as? [String: Any])
        #expect(current["key"] as? String == "custom:👍🏽")
    }

    @Test func reactionExplicitCustomRemoveLaunchesWorkerWithExactPayload() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-custom", associatedGUID: "p:2/reaction-target",
                              type: 2006, date: fx.base + 11, emoji: "👍🏽")
        let observedCommand = LockedBox<WorkerCommand?>(nil)
        let operationID = UUID(uuidString: "24242424-2424-4242-8424-242424242424")!
        let reactionDBPath = fx.path
        let reactionDate = fx.base + 12
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            observedCommand.withLock { $0 = resolved.command }
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            guard case .requiresMutation = try action.preflight(resolved, context) else {
                throw ReactionTestFailure("unexpected custom remove no-op")
            }
            try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "remove-custom",
                                  associatedGUID: "p:2/reaction-target", type: 3006,
                                  date: reactionDate, emoji: "👍🏽")
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID,
                                          nonce: operationID, category: .ack,
                                          detail: "reaction-remove-changed-verified")
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                      "--emoji", "👍🏽", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        let command = try #require(observedCommand.value)
        #expect(command.name == "messages.reaction.remove")
        let payloadData = try #require(command.payload)
        let workerPayload = try JSONDecoder().decode(MessagesReactionWorkerPayload.self, from: payloadData)
        #expect(workerPayload.operation == .remove)
        #expect(workerPayload.reaction == .custom("👍🏽"))
        #expect(output["desired_reaction_key"] as? String == "custom:👍🏽")
        #expect(output["reaction_changed"] as? Bool == true)
        let inspect = try #require(output["inspect"] as? [String: Any])
        let current = try #require(inspect["current_outgoing"] as? [String: Any])
        #expect(current["status"] as? String == "absent")
    }

    @Test func reactionExplicitCustomRemoveWorkerFailureLeavesCommandUnverified() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-custom", associatedGUID: "p:2/reaction-target",
                              type: 2006, date: fx.base + 11, emoji: "👍🏽")
        let resolvedBeforeFailure = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            guard case .requiresMutation = try action.preflight(resolved, context) else {
                throw ReactionTestFailure("unexpected custom remove no-op")
            }
            resolvedBeforeFailure.withLock { $0 = true }
            return .childRefusedOrFailed("reaction-unavailable")
        }

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70", "--part-index", "2",
                                      "--emoji", "👍🏽", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.upstream)
        #expect((error["message"] as? String)?.contains("reaction-unavailable") == true)
        #expect((error["message"] as? String)?.contains("reaction may have changed") == true)
        #expect(resolvedBeforeFailure.value == true)
    }

    @Test func reactionImplicitCustomRemoveRemainsSafetyRefused() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-custom", associatedGUID: "p:2/reaction-target",
                              type: 2006, date: fx.base + 11, emoji: "👍")
        let preflightReached = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            do {
                _ = try action.resolve()
                preflightReached.withLock { $0 = true }
                return .timedOut
            } catch {
                return .requestNotSent(String(describing: error))
            }
        }

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                      "--part-index", "2", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.permissionDenied)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.safetyViolation)
        #expect(preflightReached.value == false)
    }

    @Test func reactionLockedResolveRefusesStandardToCustomImplicitRemoveDrift() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-heart", associatedGUID: "p:2/reaction-target",
                              type: 2000, date: fx.base + 11)
        let reactionDBPath = fx.path
        let base = fx.base
        let preflightReached = LockedBox(false)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "reaction-custom",
                                  associatedGUID: "p:2/reaction-target", type: 2006,
                                  date: base + 12, emoji: "👍")
            do {
                _ = try action.resolve()
                preflightReached.withLock { $0 = true }
                return .timedOut
            } catch {
                return .requestNotSent(String(describing: error))
            }
        }

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                      "--part-index", "2", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.permissionDenied)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.safetyViolation)
        #expect(preflightReached.value == false)
    }

    @Test func reactionImplicitRemoveOutputUsesLockedStandardAfterDrift() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        try fx.insertReaction(rowid: 100, guid: "reaction-heart", associatedGUID: "p:2/reaction-target",
                              type: 2000, date: fx.base + 11)
        let operationID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let reactionDBPath = fx.path
        let base = fx.base
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"]) { action in
            try insertReactionRow(path: reactionDBPath, rowid: 101, guid: "reaction-like",
                                  associatedGUID: "p:2/reaction-target", type: 2001,
                                  date: base + 12)
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            switch try action.preflight(resolved, context) {
            case .alreadyInDesiredState(let verification):
                throw ReactionTestFailure("unexpected reaction no-op: \(verification)")
            case .requiresMutation:
                break
            }
            try insertReactionRow(path: reactionDBPath, rowid: 102, guid: "remove-like",
                                  associatedGUID: "p:2/reaction-target", type: 3001,
                                  date: base + 13)
            let response = WorkerResponse(schemaVersion: 1, operationID: operationID,
                                          nonce: operationID, category: .ack,
                                          detail: "reaction-remove-changed-verified")
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: operationID, verification: verification)
        }

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                      "--part-index", "2", "--test-mode"])
                .run(dependencies: deps)
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        #expect(output["desired_reaction_key"] as? String == "like")
        let inspect = try #require(output["inspect"] as? [String: Any])
        let current = try #require(inspect["current_outgoing"] as? [String: Any])
        #expect(current["status"] as? String == "absent")
    }


    @Test func reactionExplicitRemoveAlreadyAbsentIsBlockedByPendingJournal() throws {
        let fx = try ChatFixture()
        try fx.addReactionColumns()
        try fx.insertReactionTarget(rowid: 70, guid: "reaction-target")
        let stateRoot = fx.homePath + "/messages-automation"
        let pendingID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        try seedUncertainPendingReaction(root: stateRoot, operationID: pendingID)
        let deps = reactionDependencies(fx, allowedRecipients: ["+12125550100"],
                                        launchObservedWorker: { try WorkerLauncher().launchObserved($0) })

        let result = try captureCommand {
            try ReactionRemove.parse(["--chat-rowid", "3", "--message-rowid", "70",
                                      "--part-index", "2", "--reaction", "like", "--test-mode"])
                .run(dependencies: deps)
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect((error["message"] as? String)?.contains("pending-operation-exists") == true)
    }

    @Test(arguments: [false, true])
    func activityStatusReadsNotifyAnywayWithoutExpandingLegacyOutput(handedOff: Bool) throws {
        let fixture = try ChatFixture()
        let dependencies = reactionDependencies(fixture)
        let root = fixture.homePath + "/messages-automation"
        let operationID = UUID()
        let request = MessagesNotifyAnywayRequest(chat: 3, message: 2, fingerprint: Data(repeating: 7, count: 32))
        try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(1_000)) { lease in
            try lease.beginForTesting(operationID, request: request.binding().journalRequest)
            if handedOff { try lease.markUncertainAfterHandoff(operationID: operationID) }
        }
        let before = try readReactionJournalSnapshot(root: root)
        let legacy = try captureCommand { try MessagesAutomationStatus.parse([]).run(dependencies: dependencies) }
        #expect(legacy.exitCode != nil && legacy.stdout.contains("malformed-state"))
        let result = try captureCommand { try MessagesAutomationActivityStatus.parse([]).run(dependencies: dependencies) }
        #expect(result.exitCode == nil)
        let envelope = try #require(try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(envelope["schema_version"] as? Int == 1)
        #expect(data["action"] as? String == "messages-automation-activity-status")
        let pending = try #require(data["pending"] as? [String: String])
        #expect(pending == ["operation_id": operationID.uuidString, "operation_type": "notifyAnyway",
                            "phase": handedOff ? "uncertainAfterHandoff" : "preparedBeforeHandoff"])
        #expect(try readReactionJournalSnapshot(root: root) == before)
    }

    @Test(arguments: [false, true])
    func activityStatusReadsTypingWithoutExpandingLegacyOutput(handedOff: Bool) throws {
        let fixture = try ChatFixture()
        let dependencies = reactionDependencies(fixture)
        let root = fixture.homePath + "/messages-automation"
        let operationID = UUID()
        try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(1_000)) { lease in
            try lease.beginForTesting(operationID, request: pendingReactionRequest(type: .typing))
            if handedOff { try lease.markUncertainAfterHandoff(operationID: operationID) }
        }
        let before = try readReactionJournalSnapshot(root: root)
        let legacy = try captureCommand { try MessagesAutomationStatus.parse([]).run(dependencies: dependencies) }
        #expect(legacy.exitCode != nil)
        #expect(legacy.stdout.contains("malformed-state"))
        let parsed = try MessagesCommand.parseAsRoot(["automation", "activity-status"])
        let command = try #require(parsed as? MessagesAutomationActivityStatus)
        let result = try captureCommand { try command.run(dependencies: dependencies) }
        #expect(result.exitCode == nil)
        let envelope = try #require(try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(envelope["schema_version"] as? Int == 1)
        #expect(data["action"] as? String == "messages-automation-activity-status")
        let pending = try #require(data["pending"] as? [String: String])
        #expect(pending == ["operation_id": operationID.uuidString, "operation_type": "typing",
                            "phase": handedOff ? "uncertainAfterHandoff" : "preparedBeforeHandoff"])
        #expect(try readReactionJournalSnapshot(root: root) == before)
    }

    @Test(arguments: [false, true])
    func automationTextStatusNamesPendingOperationAndPhase(handedOff: Bool) throws {
        let fx = try ChatFixture()
        let deps = reactionDependencies(fx)
        let stateRoot = fx.homePath + "/messages-automation"
        let id = UUID()
        let textStatus = try MessagesAutomationStatus.parse(["--text"])
        let empty = try captureStdout { try textStatus.run(dependencies: deps) }
        #expect(empty == "No pending Messages automation operation.\n")

        if handedOff {
            try seedUncertainPendingReaction(root: stateRoot, operationID: id)
        } else {
            try seedPreparedPendingReaction(root: stateRoot, operationID: id)
        }
        let before = try readReactionJournalSnapshot(root: stateRoot)
        let text = try captureStdout { try textStatus.run(dependencies: deps) }
        let phase = handedOff ? "uncertainAfterHandoff" : "preparedBeforeHandoff"
        #expect(text == "Pending Messages automation operation \(id.uuidString) (reactionSet, \(phase)).\n")
        #expect(try readReactionJournalSnapshot(root: stateRoot) == before)
    }

    @Test func automationRecoverDryRunFlagPreservesPendingJournal() throws {
        let fx = try ChatFixture()
        let stateRoot = fx.homePath + "/messages-automation"
        let pendingID = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
        try seedUncertainPendingReaction(root: stateRoot, operationID: pendingID)
        let deps = reactionDependencies(fx)

        let result = try TestEnvironment.withoutWriteModeOverrides {
            try captureCommand {
                try MessagesAutomationRecover.parse(["--op-id", pendingID.uuidString,
                                                     "--acknowledge-possible-late-effects", "--dry-run"])
                    .run(dependencies: deps)
            }
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        #expect(output["dry_run"] as? Bool == true)
        #expect(output["recovered"] as? Bool == false)
        let status = try readReactionJournalSnapshot(root: stateRoot)
        #expect(status.pending?.operationID == pendingID)
        #expect(status.receipts.isEmpty)
    }

    @Test func automationRecoverDryRunRejectsMismatchedOperationAndPreservesPendingJournal() throws {
        let fx = try ChatFixture()
        let stateRoot = fx.homePath + "/messages-automation"
        let pendingID = UUID(uuidString: "88888888-8888-4888-8888-888888888888")!
        let otherID = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
        try seedUncertainPendingReaction(root: stateRoot, operationID: pendingID)
        let deps = reactionDependencies(fx)

        let result = try TestEnvironment.withoutWriteModeOverrides {
            try captureCommand {
                try MessagesAutomationRecover.parse(["--op-id", otherID.uuidString,
                                                     "--acknowledge-possible-late-effects", "--dry-run"])
                    .run(dependencies: deps)
            }
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect((error["message"] as? String)?.contains("operation-not-found") == true)
        let status = try readReactionJournalSnapshot(root: stateRoot)
        #expect(status.pending?.operationID == pendingID)
        #expect(status.receipts.isEmpty)
    }

    @Test func automationRecoverDryRunRejectsAbsentPendingJournal() throws {
        let fx = try ChatFixture()
        let stateRoot = fx.homePath + "/messages-automation"
        let pendingID = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let deps = reactionDependencies(fx)

        let result = try TestEnvironment.withoutWriteModeOverrides {
            try captureCommand {
                try MessagesAutomationRecover.parse(["--op-id", pendingID.uuidString,
                                                     "--acknowledge-possible-late-effects", "--dry-run"])
                    .run(dependencies: deps)
            }
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect((error["message"] as? String)?.contains("operation-not-found") == true)
        let status = try readReactionJournalSnapshot(root: stateRoot)
        #expect(status.pending == nil)
        #expect(status.receipts.isEmpty)
    }

    @Test func automationRecoverDryRunRejectsPreparedBeforeHandoffAndPreservesPendingJournal() throws {
        let fx = try ChatFixture()
        let stateRoot = fx.homePath + "/messages-automation"
        let pendingID = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        try seedPreparedPendingReaction(root: stateRoot, operationID: pendingID)
        let deps = reactionDependencies(fx)

        let result = try TestEnvironment.withoutWriteModeOverrides {
            try captureCommand {
                try MessagesAutomationRecover.parse(["--op-id", pendingID.uuidString,
                                                     "--acknowledge-possible-late-effects", "--dry-run"])
                    .run(dependencies: deps)
            }
        }

        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect((error["message"] as? String)?.contains("handoff-not-recorded") == true)
        let status = try readReactionJournalSnapshot(root: stateRoot)
        #expect(status.pending?.operationID == pendingID)
        #expect(status.pending?.phase == .preparedBeforeHandoff)
        #expect(status.receipts.isEmpty)
    }

    @Test func automationRecoverDryRunEnvironmentPreservesPendingJournal() throws {
        let fx = try ChatFixture()
        let stateRoot = fx.homePath + "/messages-automation"
        let pendingID = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
        try seedUncertainPendingReaction(root: stateRoot, operationID: pendingID)
        let deps = reactionDependencies(fx)

        let result = try TestEnvironment.withoutWriteModeOverrides {
            try TestEnvironment.with(["APPLE_DRY_RUN": "1"]) {
                try captureCommand {
                    try MessagesAutomationRecover.parse(["--op-id", pendingID.uuidString,
                                                         "--acknowledge-possible-late-effects"])
                        .run(dependencies: deps)
                }
            }
        }
        #expect(result.exitCode == nil, Comment(rawValue: result.stdout))
        let output = try payload(from: result.stdout)
        #expect(output["dry_run"] as? Bool == true)
        #expect(output["recovered"] as? Bool == false)
        let status = try readReactionJournalSnapshot(root: stateRoot)
        #expect(status.pending?.operationID == pendingID)
        #expect(status.receipts.isEmpty)
    }

    @Test func exactCommandOutputCarriesNativePartsNullAndArrayShapes() throws {
        let fx = try ChatFixture()
        try fx.addThreadOriginatorColumns()
        let blob = commandNativeArchive("Alice", [
            (commandNativePartKey, NSNumber(value: 2), NSRange(location: 0, length: 5))
        ])
        try fx.insertMessage(rowid: 60, guid: "native-command-array", attributedBody: blob,
                             chatRowid: 3, date: fx.base - 60)
        try fx.insertMessage(rowid: 61, guid: "native-command-empty",
                             attributedBody: commandNativeArchive("plain"),
                             chatRowid: 3, date: fx.base - 61)
        try fx.setThreadOriginator(rowid: 60, guidSQL: "'origin-command'", partSQL: "'2:opaque'")
        let deps = fixtureDependencies(fx)

        let getOutput = try payload(from: captureStdout {
            try Get.parse(["--chat-rowid", "3", "--message-rowid", "60"]).run(dependencies: deps)
        })
        let getMessage = try #require(getOutput["message"] as? [String: Any])
        #expect(getMessage["native_parts_available"] as? Bool == true)
        #expect(getMessage["native_parts_reason"] as? String == "available")
        let getParts = try #require(getMessage["native_parts"] as? [[String: Any]])
        #expect(getParts.count == 1)
        #expect(getParts[0]["index"] as? Int == 2)
        let ranges = try #require(getParts[0]["utf16_ranges"] as? [[String: Any]])
        #expect(ranges.count == 1)
        #expect(ranges[0]["location"] as? Int == 0)
        #expect(ranges[0]["length"] as? Int == 5)
        #expect(getParts[0]["attachment_guid"] is NSNull)
        let getOriginator = try #require(getMessage["thread_originator"] as? [String: Any])
        #expect(getOriginator["available"] as? Bool == true)
        #expect(getOriginator["reason"] as? String == "available")
        #expect(getOriginator["message_guid"] as? String == "origin-command")
        #expect(getOriginator["raw_part"] as? String == "2:opaque")
        #expect(getOriginator["native_part"] as? Int == 2)

        let historyOutput = try payload(from: captureStdout {
            try History.parse(["--chat-rowid", "3", "--limit", "100"]).run(dependencies: deps)
        })
        let messages = try #require(historyOutput["messages"] as? [[String: Any]])
        let historyMessage = try #require(messages.first { $0["rowid"] as? Int == 60 })
        #expect(historyMessage["native_parts_available"] as? Bool == true)
        #expect(historyMessage["native_parts_reason"] as? String == "available")
        #expect((historyMessage["native_parts"] as? [[String: Any]])?.count == 1)

        let empty = try #require(messages.first { $0["rowid"] as? Int == 61 })
        #expect(empty["native_parts_available"] as? Bool == true)
        #expect(empty["native_parts_reason"] as? String == "empty-known")
        #expect((empty["native_parts"] as? [[String: Any]])?.isEmpty == true)
        let emptyOriginator = try #require(empty["thread_originator"] as? [String: Any])
        #expect(emptyOriginator["available"] as? Bool == true)
        #expect(emptyOriginator["reason"] as? String == "no-linkage")
        #expect(emptyOriginator["message_guid"] is NSNull)
        #expect(emptyOriginator["raw_part"] is NSNull)
        #expect(emptyOriginator["native_part"] is NSNull)

        let absentOutput = try payload(from: captureStdout {
            try Get.parse(["--chat-rowid", "3", "--message-rowid", "6"]).run(dependencies: deps)
        })
        let absent = try #require(absentOutput["message"] as? [String: Any])
        #expect(absent["native_parts"] is NSNull)
        #expect(absent["native_parts_available"] as? Bool == false)
        #expect(absent["native_parts_reason"] as? String == "absent-blob")
        let absentOriginator = try #require(absent["thread_originator"] as? [String: Any])
        #expect(absentOriginator["available"] as? Bool == true)
        #expect(absentOriginator["reason"] as? String == "no-linkage")
        #expect(absentOriginator["message_guid"] is NSNull)
        #expect(absentOriginator["raw_part"] is NSNull)
        #expect(absentOriginator["native_part"] is NSNull)
    }

    @Test func exactReadCursorsRejectWrongScopeAndMalformedInput() throws {
        let deps = fixtureDependencies(chat)
        let page = try payload(from: captureStdout {
            try History.parse(["--chat-rowid", "3", "--limit", "1"]).run(dependencies: deps)
        })
        let cursor = try #require(page["next_cursor"] as? String)

        let wrongOperation = try captureCommand {
            try Conversations.parse(["--cursor", cursor]).run(dependencies: deps)
        }
        #expect(wrongOperation.exitCode == AppleExit.usage)
        #expect((try errorPayload(from: wrongOperation.stdout)["message"] as? String)?
            .contains("different operation") == true)

        let wrongOrder = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--order", "asc", "--cursor", cursor])
                .run(dependencies: deps)
        }
        #expect(wrongOrder.exitCode == AppleExit.usage)
        #expect((try errorPayload(from: wrongOrder.stdout)["message"] as? String)?
            .contains("different order") == true)

        let wrongChat = try captureCommand {
            try History.parse(["--chat-rowid", "1", "--cursor", cursor]).run(dependencies: deps)
        }
        #expect(wrongChat.exitCode == AppleExit.usage)
        #expect((try errorPayload(from: wrongChat.stdout)["message"] as? String)?
            .contains("different conversation") == true)

        let malformed = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--cursor", "not-base64"]).run(dependencies: deps)
        }
        #expect(malformed.exitCode == AppleExit.usage)

        let oversize = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--cursor", String(repeating: "a", count: 4097)])
                .run(dependencies: deps)
        }
        #expect(oversize.exitCode == AppleExit.usage)
        #expect((try errorPayload(from: oversize.stdout)["message"] as? String)?
            .contains("cursor too large") == true)


        let missingLastMessage = cursorJSON(#"{"v":1,"op":"history","chatRowid":3,"chatGuid":"iMessage;-;+12125550100","order":"desc","maxMessageRowid":10,"lastSeconds":100,"lastNanoseconds":0}"#)
        let missingLast = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--cursor", missingLastMessage]).run(dependencies: deps)
        }
        #expect(missingLast.exitCode == AppleExit.usage)

        let badNanos = cursorJSON(#"{"v":1,"op":"history","chatRowid":3,"chatGuid":"iMessage;-;+12125550100","order":"desc","maxMessageRowid":10,"lastSeconds":100,"lastNanoseconds":1000000000,"lastMessageRowid":1}"#)
        let badSortKey = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--cursor", badNanos]).run(dependencies: deps)
        }
        #expect(badSortKey.exitCode == AppleExit.usage)

        let outOfRange = cursorJSON(#"{"v":1,"op":"history","chatRowid":3,"chatGuid":"iMessage;-;+12125550100","order":"desc","maxMessageRowid":10,"lastSeconds":100,"lastNanoseconds":0,"lastMessageRowid":11}"#)
        let badRange = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--cursor", outOfRange]).run(dependencies: deps)
        }
        #expect(badRange.exitCode == AppleExit.usage)

        let unknownField = cursorJSON(#"{"v":1,"op":"history","chatRowid":3,"chatGuid":"iMessage;-;+12125550100","order":"desc","maxMessageRowid":10,"lastSeconds":100,"lastNanoseconds":0,"lastMessageRowid":1,"extra":true}"#)
        let unknown = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--cursor", unknownField]).run(dependencies: deps)
        }
        #expect(unknown.exitCode == AppleExit.usage)

        let duplicateField = cursorJSON(#"{"v":1,"op":"history","op":"history","chatRowid":3,"chatGuid":"iMessage;-;+12125550100","order":"desc","maxMessageRowid":10,"lastSeconds":100,"lastNanoseconds":0,"lastMessageRowid":1}"#)
        let duplicate = try captureCommand {
            try History.parse(["--chat-rowid", "3", "--cursor", duplicateField]).run(dependencies: deps)
        }
        #expect(duplicate.exitCode == AppleExit.usage)

        let conversationWithChatSelector = cursorJSON(#"{"v":1,"op":"conversations","chatRowid":3,"order":"desc","maxMessageRowid":10,"maxChatRowid":3,"lastSeconds":100,"lastNanoseconds":0,"lastChatRowid":1}"#)
        let wrongConversationShape = try captureCommand {
            try Conversations.parse(["--cursor", conversationWithChatSelector]).run(dependencies: deps)
        }
        #expect(wrongConversationShape.exitCode == AppleExit.usage)
    }

    @Test func exactReadValidationErrorsEmitJSONWithoutLiveDependencies() throws {
        try expectValidationError(try History.parse(["--chat-rowid", "0"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try History.parse(["--chat-rowid", "1", "--chat-guid", "g"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try History.parse(["--chat-guid", ""]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try History.parse(["--chat-rowid", "1", "--limit", "1001"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try History.parse(["--chat-rowid", "1", "--order", "sideways"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Get.parse(["--chat-rowid", "1", "--message-rowid", "0"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Get.parse(["--chat-rowid", "1"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Conversations.parse(["--limit", "0"]),
                                  run: { try $0.run(dependencies: .fixture()) })
    }

    @Test func searchUsesInjectedChatDB() throws {
        let command = try Search.parse(["decoded", "--hours", "24", "--match", "contains"])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["count"] as? Int == 1)
        #expect(data["match"] as? String == "contains")
        let messages = try #require(data["messages"] as? [[String: Any]])
        #expect(messages.first?["body"] as? String == "decoded body")
    }

    @Test func checkAvailabilityUsesInjectedChatDB() throws {
        let command = try CheckAvailability.parse(["+1 (212) 555-0100"])
        let output = try captureStdout {
            try command.run(dependencies: fixtureDependencies(chat))
        }

        let data = try payload(from: output)
        #expect(data["available"] as? Bool == true)
        #expect(data["service"] as? String == "iMessage")
    }

    @Test func checkDBUsesInjectedDiagnostic() throws {
        let command = try CheckDB.parse([])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(dbDiagnostic: {
                ChatDB.DBCheck(path: syntheticChatDBPath, exists: true, readable: true,
                               connected: true, table_count: 3, has_message_table: true,
                               has_handle_table: true, has_chat_table: true, message_count: 12)
            }))
        }

        let data = try payload(from: output)
        #expect(data["path"] as? String == syntheticChatDBPath)
        #expect(data["connected"] as? Bool == true)
        #expect(data["message_count"] as? Int == 12)
    }

    @Test func checkContactsUsesInjectedAddressBookAndSortsSamples() throws {
        let command = try CheckContacts.parse([])
        let details = [
            "12125550101": AddressBook.Details(firstName: "Bob", lastName: "Yellow",
                                               nickname: "", fullName: "Bob Yellow"),
            "12125550100": AddressBook.Details(firstName: "Alice", lastName: "Able",
                                               nickname: "", fullName: "Alice Able"),
        ]
        let output = try captureStdout {
            try command.run(dependencies: .fixture(
                book: AddressBook(contacts: [
                    "12125550101": "Bob Yellow",
                    "12125550100": "Alice Able",
                ], details: details)
            ))
        }

        let data = try payload(from: output)
        #expect(data["count"] as? Int == 2)
        let samples = try #require(data["samples"] as? [[String: Any]])
        #expect(samples.first?["name"] as? String == "Alice Able")
    }

    @Test func checkAddressBookUsesInjectedDiagnostic() throws {
        let command = try CheckAddressBook.parse([])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(addressBookDiagnostic: {
                AddressBook.Diagnostic(
                    sources_dir: syntheticAddressBookDir,
                    sources_dir_exists: true,
                    database_count: 1,
                    databases: [
                        AddressBook.SourceReport(path: syntheticAddressBookDir + "/AddressBook-v22.abcddb",
                                                 readable: true, connected: true, table_count: 4,
                                                 has_zabcdrecord: true, has_zabcdphonenumber: true,
                                                 contact_count: 2),
                    ],
                    contacts_with_handles: 2
                )
            }))
        }

        let data = try payload(from: output)
        #expect(data["sources_dir"] as? String == syntheticAddressBookDir)
        #expect(data["contacts_with_handles"] as? Int == 2)
    }

    @Test func doctorUsesInjectedDiagnostics() throws {
        let command = try Doctor.parse([])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(
                dbDiagnostic: {
                    ChatDB.DBCheck(path: syntheticChatDBPath, exists: true, readable: true,
                                   connected: true, table_count: 3, has_message_table: true,
                                   has_handle_table: true, has_chat_table: true, message_count: 12)
                },
                addressBookDiagnostic: {
                    AddressBook.Diagnostic(sources_dir: syntheticAddressBookDir,
                                           sources_dir_exists: true, database_count: 0,
                                           databases: [], contacts_with_handles: 2)
                },
                accessibilityDiagnostic: { Permissions.accessibilityPreflight(trusted: true) },
                hasFullDiskAccess: { true }
            ))
        }

        let data = try payload(from: output)
        #expect(data["full_disk_access"] as? Bool == true)
        #expect(data["contacts_with_handles"] as? Int == 2)
        let accessibility = try #require(data["accessibility"] as? [String: Any])
        #expect(accessibility["trusted"] as? Bool == true)
        #expect(accessibility["identity"] as? String == "current_process")
        #expect((accessibility["notes"] as? [String]) == ["This status applies only to the current process; other launches may have different permissions."])
        #expect((data["notes"] as? [String])?.isEmpty == true)
    }

    @Test func doctorDeniedAccessibilitySucceedsAndPreservesExistingNotes() throws {
        let command = try Doctor.parse([])
        let output = try captureStdout {
            try command.run(dependencies: .fixture(
                dbDiagnostic: {
                    ChatDB.DBCheck(path: syntheticChatDBPath, exists: true, readable: true,
                                   connected: false, table_count: nil, has_message_table: false,
                                   has_handle_table: false, has_chat_table: false, message_count: nil)
                },
                addressBookDiagnostic: {
                    AddressBook.Diagnostic(sources_dir: syntheticAddressBookDir,
                                           sources_dir_exists: true, database_count: 0,
                                           databases: [], contacts_with_handles: 0)
                },
                accessibilityDiagnostic: { Permissions.accessibilityPreflight(trusted: false) },
                hasFullDiskAccess: { true }
            ))
        }

        let envelope = try successEnvelope(from: output)
        #expect(envelope["schema_version"] as? Int == 1)
        #expect(envelope["ok"] as? Bool == true)
        let data = try #require(envelope["data"] as? [String: Any])
        let accessibility = try #require(data["accessibility"] as? [String: Any])
        #expect(accessibility["trusted"] as? Bool == false)
        #expect(accessibility["identity"] as? String == "current_process")
        let accessibilityNotes = try #require(accessibility["notes"] as? [String])
        #expect(accessibilityNotes.contains("This status applies only to the current process; other launches may have different permissions."))
        #expect(accessibilityNotes.contains("Accessibility not trusted — enable Accessibility for apple or the host app shown by macOS in System Settings › Privacy & Security › Accessibility, then rerun this check."))
        let notes = try #require(data["notes"] as? [String])
        #expect(notes.contains("Messages chat.db not accessible."))
        #expect(notes.contains("Accessibility not trusted — enable Accessibility for apple or the host app shown by macOS in System Settings › Privacy & Security › Accessibility, then rerun this check."))
        #expect(notes.contains("No AddressBook contacts with phone/email found."))
    }

    @Test func textRenderersUseInjectedDependencies() throws {
        let deps = fixtureDependencies(chat)

        let recent = try captureStdout {
            let command = try Recent.parse(["--text", "--hours", "24", "--limit", "1"])
            try command.run(dependencies: deps)
        }
        #expect(recent.contains("Friend Name: hello from friend"))

        let chats = try captureStdout {
            let command = try Chats.parse(["--text"])
            try command.run(dependencies: deps)
        }
        #expect(chats.contains("Available group chats:"))

        let search = try captureStdout {
            let command = try Search.parse(["--text", "decoded", "--hours", "24", "--match", "contains"])
            try command.run(dependencies: deps)
        }
        #expect(search.contains("Found 1 messages matching"))

        let availability = try captureStdout {
            let command = try CheckAvailability.parse(["--text", "+1 (212) 555-0100"])
            try command.run(dependencies: deps)
        }
        #expect(availability.contains("iMessage available"))
    }

    /// The ranked-candidate `--text` renderings. These are the human half of the oracle's stateful
    /// `contact:N` replacement — the list a caller reads before re-running with an explicit
    /// handle — so a renderer that dropped the number, the handle or the score would leave the
    /// disambiguation unusable while the JSON path stayed green.
    @Test func ambiguousTextRenderersListRankedCandidates() throws {
        let path = chat.path
        let homePath = chat.homePath
        let book = AddressBook(contacts: [
            "12125550100": "Alice Example",
            "12125550101": "Alice Example",
        ])
        let deps = MessagesCommandDependencies.fixture(book: book, makeChatDB: { _ in
            try ChatDB(path: path, book: book, copyToTemp: false, homeDirectoryForTilde: homePath)
        }, performSend: { _ in
            Issue.record("an ambiguous recipient must not invoke sender")
            return .sent(nil)
        })

        let recent = try captureStdout {
            let command = try Recent.parse(["--text", "--contact", "Alice", "--hours", "24"])
            try command.run(dependencies: deps)
        }
        #expect(recent.contains("Multiple contacts found matching 'Alice':"))
        #expect(recent.contains("1. Alice Example (12125550100) - confidence "))

        let send = try captureStdout {
            let command = try Send_.parse(["--text", "Alice", "--message", "synthetic hello"])
            try command.run(dependencies: deps)
        }
        #expect(send.contains("Multiple contacts found matching 'Alice':"))
        #expect(send.contains("1. Alice Example (12125550100)"))
        // The send rendering deliberately omits the score the read paths show.
        #expect(!send.contains("confidence"))

        let findContact = try captureStdout {
            let command = try FindContact.parse(["--text", "Alice"])
            try command.run(dependencies: deps)
        }
        #expect(findContact.contains("Found 2 contacts matching 'Alice':"))
        #expect(findContact.contains("1. Alice Example (12125550100) - confidence "))
    }

    @Test func diagnosticTextRenderersUseInjectedDependencies() throws {
        let deps = MessagesCommandDependencies.fixture(
            dbDiagnostic: {
                ChatDB.DBCheck(path: syntheticChatDBPath, exists: true, readable: true,
                               connected: true, table_count: 3, has_message_table: true,
                               has_handle_table: true, has_chat_table: true, message_count: 12)
            },
            addressBookDiagnostic: {
                AddressBook.Diagnostic(
                    sources_dir: syntheticAddressBookDir,
                    sources_dir_exists: true,
                    database_count: 1,
                    databases: [
                        AddressBook.SourceReport(path: syntheticAddressBookDir + "/AddressBook-v22.abcddb",
                                                 readable: true, connected: true, table_count: 4,
                                                 has_zabcdrecord: true, has_zabcdphonenumber: true,
                                                 contact_count: 2),
                    ],
                    contacts_with_handles: 2
                )
            },
            accessibilityDiagnostic: { Permissions.accessibilityPreflight(trusted: false) },
            hasFullDiskAccess: { false }
        )

        let checkDB = try captureStdout {
            let command = try CheckDB.parse(["--text"])
            try command.run(dependencies: deps)
        }
        #expect(checkDB.contains("path: " + syntheticChatDBPath))

        let checkAddressBook = try captureStdout {
            let command = try CheckAddressBook.parse(["--text"])
            try command.run(dependencies: deps)
        }
        #expect(checkAddressBook.contains("contacts with handles: 2"))

        let trustedDoctor = try captureStdout {
            let command = try Doctor.parse(["--text"])
            try command.run(dependencies: .fixture(
                dbDiagnostic: {
                    ChatDB.DBCheck(path: syntheticChatDBPath, exists: true, readable: true,
                                   connected: true, table_count: 3, has_message_table: true,
                                   has_handle_table: true, has_chat_table: true, message_count: 12)
                },
                addressBookDiagnostic: {
                    AddressBook.Diagnostic(sources_dir: syntheticAddressBookDir,
                                           sources_dir_exists: true, database_count: 1,
                                           databases: [], contacts_with_handles: 2)
                },
                accessibilityDiagnostic: { Permissions.accessibilityPreflight(trusted: true) },
                hasFullDiskAccess: { true }
            ))
        }
        #expect(trustedDoctor.contains("Accessibility: trusted=true identity=current_process"))
        #expect(trustedDoctor.contains("This status applies only to the current process; other launches may have different permissions."))

        let doctor = try captureStdout {
            let command = try Doctor.parse(["--text"])
            try command.run(dependencies: deps)
        }
        #expect(doctor.contains("Full Disk Access: false"))
        #expect(doctor.contains("Accessibility: trusted=false identity=current_process"))
        #expect(doctor.contains("This status applies only to the current process; other launches may have different permissions."))
        #expect(doctor.contains("Full Disk Access not detected"))
        #expect(doctor.contains("Accessibility not trusted"))
        #expect(doctor.components(separatedBy: "This status applies only to the current process; other launches may have different permissions.").count == 2)
        #expect(doctor.components(separatedBy: "Accessibility not trusted").count == 2)
    }

    @Test func emptyTextRenderersUseInjectedDependencies() throws {
        let emptyPath = try emptyChatDBPath()
        let emptyHome = try scratch.directory().path
        let deps = MessagesCommandDependencies.fixture(
            book: AddressBook(),
            makeChatDB: { _ in
                try ChatDB(path: emptyPath, book: AddressBook(), copyToTemp: false,
                           homeDirectoryForTilde: emptyHome)
            },
            dbDiagnostic: {
                ChatDB.DBCheck(path: syntheticChatDBPath, exists: false, readable: false,
                               connected: false, table_count: nil, has_message_table: false,
                               has_handle_table: false, has_chat_table: false, message_count: nil)
            },
            addressBookDiagnostic: {
                AddressBook.Diagnostic(sources_dir: syntheticAddressBookDir,
                                       sources_dir_exists: false, database_count: 0,
                                       databases: [], contacts_with_handles: 0)
            }
        )

        let recent = try captureStdout {
            let command = try Recent.parse(["--text", "--hours", "24"])
            try command.run(dependencies: deps)
        }
        #expect(recent.contains("No messages found"))

        let findContact = try captureStdout {
            let command = try FindContact.parse(["--text", "Nobody"])
            try command.run(dependencies: deps)
        }
        #expect(findContact.contains("No contacts found"))

        let chats = try captureStdout {
            let command = try Chats.parse(["--text"])
            try command.run(dependencies: deps)
        }
        #expect(chats.contains("No named group chats"))

        let search = try captureStdout {
            let command = try Search.parse(["--text", "missing", "--hours", "24", "--match", "contains"])
            try command.run(dependencies: deps)
        }
        #expect(search.contains("No messages found matching"))

        let contacts = try captureStdout {
            let command = try CheckContacts.parse(["--text"])
            try command.run(dependencies: deps)
        }
        #expect(contacts.contains("No contacts found in AddressBook"))
    }

    @Test func validationErrorsEmitJSONWithoutLiveDependencies() throws {
        try expectValidationError(try Recent.parse(["--hours=-1"]), run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Recent.parse(["--limit", "0"]), run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try FindContact.parse([String(repeating: "a", count: 1025)]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Search.parse(["   "]), run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Search.parse(["term", "--threshold", "1.1"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Search.parse(["term", "--match", "bogus"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        // Upper bounds, alongside the lower bounds already pinned above. Both are resource
        // guards, and both must fail BEFORE any dependency is touched — the fail-closed fixture
        // would throw `upstream`, not `validation`, if the guard let the command through.
        try expectValidationError(try Recent.parse(["--hours", String(MessageTime.maxHours + 1)]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Search.parse(["term", "--hours", String(MessageTime.maxHours + 1)]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Search.parse([String(repeating: "a", count: 1025)]),
                                  run: { try $0.run(dependencies: .fixture()) })
        // `chats --limit` takes the same bound as `recent --limit`, and rejects it before the
        // fail-closed fixture would throw `upstream` instead.
        try expectValidationError(try Chats.parse(["--limit", "0"]),
                                  run: { try $0.run(dependencies: .fixture()) })
        try expectValidationError(try Chats.parse(["--limit", "10001"]),
                                  run: { try $0.run(dependencies: .fixture()) })
    }

    @Test("send preserves marked output-limit errors and identical unmarked errors")
    func sendOutputLimitErrorsAtCommandBoundary() throws {
        let cases: [(error: AppleError, type: String, exit: Int32, message: String)] = [
            (.outputLimitEnvironmentInvalid(), AppleErrorType.validation, AppleExit.usage,
             "APPLE_SCRIPT_MAX_OUTPUT_BYTES must be a positive decimal byte count"),
            (.outputLimitExplicitInvalid(), AppleErrorType.validation, AppleExit.usage,
             "maximumOutputBytes must be a positive byte count"),
            (.outputLimitExceeded(maximumOutputBytes: 17), AppleErrorType.upstream, AppleExit.upstream,
             "osascript output exceeded the configured limit of 17 bytes; no partial result returned. "
             + "The operation may have completed; verify its state before retrying."),
        ]
        for item in cases {
            for marked in [true, false] {
                let injected = marked ? item.error
                    : AppleError(type: item.error.type, message: item.error.message,
                                 exitCode: item.error.exitCode)
                #expect(AppleScriptRunner.isOutputLimitError(injected) == marked)
                for group in [false, true] {
                    let handle = group ? "iMessage;+;chat-example" : "12125550100"
                    let arguments = (group ? ["--group"] : [])
                        + [handle, "--message", "synthetic output-limit send"]
                    let command = try Send_.parse(arguments)
                    let calls = LockedBox<Int>(0)
                    let result = try captureCommand {
                        try command.run(dependencies: .fixture(performSend: { request in
                            calls.withLock { $0 += 1 }
                            #expect(request.handle == handle)
                            #expect(request.message == "synthetic output-limit send")
                            #expect(request.groupChat == group)
                            throw injected
                        }))
                    }
                    #expect(calls.value == 1)
                    #expect(result.exitCode == item.exit)
                    #expect(result.stderr.isEmpty)
                    let envelope = try #require(
                        try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
                    #expect(Set(envelope.keys) == Set(["schema_version", "tool", "ok", "error"]))
                    #expect(envelope["schema_version"] as? Int == 1)
                    #expect(envelope["tool"] as? String == "messages")
                    #expect(envelope["ok"] as? Bool == false)
                    let error = try #require(envelope["error"] as? [String: Any])
                    #expect(Set(error.keys) == Set(["type", "message"]))
                    #expect(error["type"] as? String == item.type)
                    #expect(error["message"] as? String == item.message)
                }
            }
        }
    }


    /// The raw `osascript` failure text is UNSTABLE and can echo store-derived content, so it goes
    /// to stderr (the human channel) only; stdout carries a fixed, parseable message. Asserting the
    /// stderr text, the EXACT stdout message, and the raw text's ABSENCE from stdout is what makes
    /// a regression that leaks it into the envelope fail here.
    @Test func sendFailureKeepsRawSenderErrorOffTheJSONEnvelope() throws {
        let rawError = "synthetic osascript failure"
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                .failed(error: rawError)
            }))
        }

        #expect(result.exitCode == AppleExit.upstream)
        #expect(result.stderr == "osascript: " + rawError + "\n")
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.upstream)
        #expect(error["message"] as? String == "send failed (Messages returned an error).")
        #expect(!result.stdout.contains(rawError))
        #expect(!result.stdout.contains("osascript"))
    }

    /// An UNPARSEABLE sender result must not be reported as "nothing was sent": the counters
    /// were never observed, so the envelope says delivery is unknown and withholds the retry
    /// advice that the parsed-failure branches build from those counters.
    @Test func sendUnknownResultSaysDeliveryIsUnknown() throws {
        let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Send.interpret("garbled line the grammar does not know")
            }))
        }
        #expect(result.exitCode == AppleExit.upstream)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.upstream)
        let message = error["message"] as? String ?? ""
        #expect(message.contains("WHAT WAS DELIVERED IS UNKNOWN"))
        #expect(message.contains("Check the conversation before retrying"))
        #expect(!message.contains("files_sent="), "no counter-derived retry advice")
        #expect(error["applied"] == nil)
        #expect((error["remediation"] as? String)?.hasPrefix("delivery unknown:") == true,
                "the machine-visible signal rides the existing remediation key")
        // The raw, unparseable sender text stays off the JSON channel, as on every failure path.
        #expect(!result.stdout.contains("garbled line"))
    }

    @Test func sendNotFoundEmitsNotFoundWithoutInvokingSender() throws {
        let command = try Send_.parse(["Unknown", "--message", "synthetic hello"])
        let result = try captureCommand {
            try command.run(dependencies: .fixture(performSend: { _ in
                Issue.record("not-found recipient must not invoke sender")
                return .sent(nil)
            }))
        }

        #expect(result.exitCode == AppleExit.notFound)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.notFound)
    }

    @Test func addressBookLoadIngestsSyntheticPhoneAndEmailRows() throws {
        let dbPath = try syntheticAddressBookPath()
        let missingPath = try nonexistentPath("missing-addressbook.abcddb")
        let warnings = LockedBox<[String]>([])

        let book = AddressBook.load(paths: [dbPath, missingPath]) { warning in
            warnings.withLock { $0.append(warning) }
        }

        #expect(book.nameForHandle("+1 (212) 555-0100") == "Alice Able")
        #expect(book.nameForHandle("bob@example.com") == "Bob Baker")
        #expect(book.findByName("Ally").first?.phone == "12125550100")
        #expect(warnings.value.contains { $0.contains("Cannot access") })
    }

    @Test func addressBookDiagnoseReadsSyntheticDatabaseMetadata() throws {
        let dbPath = try syntheticAddressBookPath()
        let missingPath = try nonexistentPath("missing-addressbook.abcddb")
        let loadedBook = AddressBook.load(paths: [dbPath])

        let diagnostic = AddressBook.diagnose(
            paths: [dbPath, missingPath],
            sourcesDir: syntheticAddressBookDir,
            sourcesDirExists: true,
            loadBook: { loadedBook }
        )

        #expect(diagnostic.sources_dir == syntheticAddressBookDir)
        #expect(diagnostic.sources_dir_exists == true)
        #expect(diagnostic.database_count == 2)
        #expect(diagnostic.contacts_with_handles == 2)
        #expect(diagnostic.databases[0].readable == true)
        #expect(diagnostic.databases[0].connected == true)
        #expect(diagnostic.databases[0].has_zabcdrecord == true)
        #expect(diagnostic.databases[0].has_zabcdphonenumber == true)
        #expect(diagnostic.databases[0].contact_count == 2)
        #expect(diagnostic.databases[1].readable == false)
        #expect(diagnostic.databases[1].connected == false)
    }

    @Test func chatDBDiagnoseReadsSyntheticDatabaseMetadata() throws {
        let diagnostic = ChatDB.diagnose(path: chat.path)

        #expect(diagnostic.exists == true)
        #expect(diagnostic.readable == true)
        #expect(diagnostic.connected == true)
        #expect(diagnostic.has_message_table == true)
        #expect(diagnostic.has_handle_table == true)
        #expect(diagnostic.has_chat_table == true)
        #expect(diagnostic.message_count == 11)
    }

    @Test func chatDBDiagnoseReportsMissingDatabase() throws {
        let diagnostic = ChatDB.diagnose(path: try nonexistentPath("missing-chat.db"))

        #expect(diagnostic.exists == false)
        #expect(diagnostic.readable == false)
        #expect(diagnostic.connected == false)
        #expect(diagnostic.table_count == nil)
        #expect(diagnostic.message_count == nil)
    }

    @Test func attributedBodyDecodesThreeAndFourByteLengths() {
        let threeByteBody = String(repeating: "x", count: 70_000)
        #expect(AttributedBody.decode(syntheticAttributedBody(threeByteBody, marker: 0x82)) == threeByteBody)

        let fourByteBody = String(repeating: "y", count: 70_000)
        #expect(AttributedBody.decode(syntheticAttributedBody(fourByteBody, marker: 0x83)) == fourByteBody)
    }

    @Test func attributedBodyRejectsUnsupportedLengthMarkerAndMissingPattern() {
        var unsupported = Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2b, 0x84]
        unsupported.append(contentsOf: Array("body".utf8))
        #expect(AttributedBody.decode(bytes: unsupported) == nil)
        #expect(AttributedBody.decode(bytes: Array("short".utf8)) == nil)
    }

    @Test func topLevelMessagesCommandEmitsSubcommandValidationError() throws {
        let result = try captureCommand {
            try MessagesCommand().run()
        }

        #expect(result.exitCode == AppleExit.usage)
        let error = try errorPayload(from: result.stdout)
        #expect(error["type"] as? String == AppleErrorType.validation)
    }

    @Test func defaultFixtureClosuresFailClosed() throws {
        let recent = try captureCommand {
            let command = try Recent.parse([])
            try command.run(dependencies: .fixture())
        }
        #expect(recent.exitCode == AppleExit.upstream)

        let send = try captureCommand {
            let command = try Send_.parse(["+1 (212) 555-0100", "--message", "synthetic hello"])
            try command.run(dependencies: .fixture())
        }
        #expect(send.exitCode == AppleExit.upstream)

        let checkDB = try captureStdout {
            let command = try CheckDB.parse([])
            try command.run(dependencies: .fixture())
        }
        let dbData = try payload(from: checkDB)
        #expect(dbData["path"] as? String == syntheticChatDBPath)

        let checkAddressBook = try captureStdout {
            let command = try CheckAddressBook.parse([])
            try command.run(dependencies: .fixture())
        }
        let abData = try payload(from: checkAddressBook)
        #expect(abData["sources_dir"] as? String == syntheticAddressBookDir)
    }

    @Test func defaultPathsAndUnknownSendResultStayDeterministic() {
        #expect(ChatDB.defaultPath().hasSuffix("/Library/Messages/chat.db"))
        let result = Send.interpret("unexpected")
        #expect(result.ok == false)
        #expect(result.error == "Unknown result: unexpected")
    }

    // MARK: - Fixture helpers

    /// A guaranteed-unique path that does NOT exist, inside a directory this suite instance owns.
    /// A predictable name in the SHARED temp root (a `missing-*.db` under it) is not safe here:
    /// another process could create a file or a symlink at that name between runs, and the code
    /// under test would then open whatever it pointed at — including a real Apple database.
    private func nonexistentPath(_ name: String) throws -> String {
        let path = try scratch.directory().appendingPathComponent(name).path
        #expect(!FileManager.default.fileExists(atPath: path))
        return path
    }

    private func emptyChatDBPath() throws -> String {
        let root = try scratch.directory()
        let dbPath = root.appendingPathComponent("empty-chat.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else { throw SQLiteFixtureError.open }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, """
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, display_name TEXT,
                room_name TEXT, guid TEXT, service_name TEXT, group_id TEXT, style INTEGER);
            CREATE TABLE chat_handle_join(chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
                is_from_me INTEGER, handle_id INTEGER, cache_roomnames TEXT, service TEXT,
                cache_has_attachments INTEGER, date INTEGER, error INTEGER);
            CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT,
                mime_type TEXT, uti TEXT, transfer_name TEXT, total_bytes INTEGER);
            CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER);
            """, nil, nil, nil)
        return dbPath
    }

    /// A chat.db whose only handle is an EMAIL address. Purpose-built rather than added to the
    /// shared `ChatFixture`, whose rowid expectations several other tests pin exactly.
    private func emailHandleChatDBPath() throws -> String {
        let root = try scratch.directory()
        let dbPath = root.appendingPathComponent("email-handle-chat.sqlite").path
        var db: OpaquePointer?
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else { throw SQLiteFixtureError.open }
        defer { sqlite3_close(db) }
        // Recent enough that a `--hours 24` window always includes it, regardless of run time.
        let date = Int64((Date().timeIntervalSince1970 - 3600 - MessageTime.appleUnixOffset) * 1_000_000_000)
        sqlite3_exec(db, """
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, display_name TEXT,
                room_name TEXT, guid TEXT, service_name TEXT, group_id TEXT, style INTEGER);
            CREATE TABLE chat_handle_join(chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
                is_from_me INTEGER, handle_id INTEGER, cache_roomnames TEXT, service TEXT,
                cache_has_attachments INTEGER, date INTEGER, error INTEGER);
            CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT,
                mime_type TEXT, uti TEXT, transfer_name TEXT, total_bytes INTEGER);
            CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER);
            INSERT INTO handle VALUES (7, 'carol@example.com', 'iMessage');
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error)
                VALUES (70,'e70','synthetic email-handle message',0,7,'iMessage',\(date),0);
            """, nil, nil, nil)
        return dbPath
    }

    private func syntheticAddressBookPath() throws -> String {
        let root = try scratch.directory()
        let dbPath = root.appendingPathComponent("AddressBook-v22.abcddb").path
        var db: OpaquePointer?
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else { throw SQLiteFixtureError.open }
        defer { sqlite3_close(db) }
        sqlite3_exec(db, """
            CREATE TABLE ZABCDRECORD(Z_PK INTEGER PRIMARY KEY, ZFIRSTNAME TEXT, ZLASTNAME TEXT, ZNICKNAME TEXT);
            CREATE TABLE ZABCDPHONENUMBER(ZOWNER INTEGER, ZFULLNUMBER TEXT, ZORDERINGINDEX INTEGER);
            CREATE TABLE ZABCDEMAILADDRESS(ZOWNER INTEGER, ZADDRESS TEXT);
            INSERT INTO ZABCDRECORD VALUES
                (1, 'Alice', 'Able', 'Ally'),
                (2, 'Bob', 'Baker', '');
            INSERT INTO ZABCDPHONENUMBER VALUES (1, '+1 (212) 555-0100;X-IMAGETYPE=0', 0);
            INSERT INTO ZABCDEMAILADDRESS VALUES (2, 'bob@example.com');
            """, nil, nil, nil)
        return dbPath
    }

    private func syntheticAttributedBody(_ body: String, marker: UInt8) -> Data {
        let bodyBytes = Array(body.utf8)
        var out = Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2b, marker]
        switch marker {
        case 0x82:
            out.append(UInt8(bodyBytes.count & 0xff))
            out.append(UInt8((bodyBytes.count >> 8) & 0xff))
            out.append(UInt8((bodyBytes.count >> 16) & 0xff))
        case 0x83:
            out.append(UInt8(bodyBytes.count & 0xff))
            out.append(UInt8((bodyBytes.count >> 8) & 0xff))
            out.append(UInt8((bodyBytes.count >> 16) & 0xff))
            out.append(UInt8((bodyBytes.count >> 24) & 0xff))
        default:
            out.append(UInt8(bodyBytes.count))
        }
        out.append(contentsOf: bodyBytes)
        return Data(out)
    }
}

private func captureStdout(_ body: () throws -> Void) throws -> String {
    try captureCommand(body).stdout
}

private func captureCommand(_ body: () throws -> Void) throws -> (stdout: String, stderr: String, exitCode: Int32?) {
    let stdout = MemoryOutputSink()
    let stderr = MemoryOutputSink()
    var exitCode: Int32?
    do {
        try Output.withStreams(CLIStreams(stdout: stdout, stderr: stderr), operation: body)
    } catch let code as ExitCode {
        exitCode = code.rawValue
    }
    return (
        String(decoding: stdout.data, as: UTF8.self),
        String(decoding: stderr.data, as: UTF8.self),
        exitCode
    )
}

private func successEnvelope(from output: String) throws -> [String: Any] {
    let data = Data(output.utf8)
    let envelope = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(envelope["ok"] as? Bool == true)
    return envelope
}

private func payload(from output: String) throws -> [String: Any] {
    try #require(try successEnvelope(from: output)["data"] as? [String: Any])
}

private func cursorJSON(_ json: String) -> String {
    Data(json.utf8).base64EncodedString()
}

private func errorPayload(from output: String) throws -> [String: Any] {
    let data = Data(output.utf8)
    let envelope = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(envelope["ok"] as? Bool == false)
    return try #require(envelope["error"] as? [String: Any])
}

private func expectValidationError<T>(_ command: T, run: (T) throws -> Void) throws {
    let result = try captureCommand { try run(command) }
    #expect(result.exitCode == AppleExit.usage)
    let error = try errorPayload(from: result.stdout)
    #expect(error["type"] as? String == AppleErrorType.validation)
}

private func fixtureDependencies(_ fx: ChatFixture) -> MessagesCommandDependencies {
    let path = fx.path
    let homePath = fx.homePath
    let book = AddressBook(contacts: ["12125550100": "Friend Name"])
    return .fixture(book: book, makeChatDB: { _ in
        try ChatDB(path: path, book: book, copyToTemp: false, homeDirectoryForTilde: homePath)
    })
}

private func replyDependencies(
    _ fx: ChatFixture,
    allowedRecipients: [String] = ["+12125550100"],
    accessibilityTrusted: Bool = true,
    launchObservedWorker: @escaping @Sendable (WorkerObservedAction) throws -> WorkerObservedOutcome = { _ in
        throw AppleError.upstream("test worker dependency not configured")
    },
    captureReplyCleanState: @escaping @Sendable (MessagesReplyComposerProbeRequest, WorkerDeadline) throws -> MessagesReplyCleanStateToken = { _, _ in
        MessagesReplyCleanStateToken("synthetic-clean-state")
    },
    verifyReplyCleanState: @escaping @Sendable (MessagesReplyComposerProbeRequest, MessagesReplyCleanStateToken, WorkerDeadline) throws -> String = { _, _, _ in
        MessagesReplyComposerProbeDetail.verified
    }
) -> MessagesCommandDependencies {
    reactionDependencies(fx, allowedRecipients: allowedRecipients, accessibilityTrusted: accessibilityTrusted,
                         launchObservedWorker: launchObservedWorker, captureReplyCleanState: captureReplyCleanState,
                         verifyReplyCleanState: verifyReplyCleanState)
}

private func reactionDependencies(
    _ fx: ChatFixture,
    allowedRecipients: [String] = ["+12125550100"],
    accessibilityTrusted: Bool = true,
    launchObservedWorker: @escaping @Sendable (WorkerObservedAction) throws -> WorkerObservedOutcome = { _ in
        throw AppleError.upstream("test worker dependency not configured")
    },
    captureReplyCleanState: @escaping @Sendable (MessagesReplyComposerProbeRequest, WorkerDeadline) throws -> MessagesReplyCleanStateToken = { _, _ in
        MessagesReplyCleanStateToken("synthetic-clean-state")
    },
    verifyReplyCleanState: @escaping @Sendable (MessagesReplyComposerProbeRequest, MessagesReplyCleanStateToken, WorkerDeadline) throws -> String = { _, _, _ in
        MessagesReplyComposerProbeDetail.verified
    }
) -> MessagesCommandDependencies {
    let path = fx.path
    let homePath = fx.homePath
    let book = AddressBook(contacts: ["12125550100": "Friend Name"])
    return .fixture(book: book, makeChatDB: { _ in
        try ChatDB(path: path, book: book, copyToTemp: false, homeDirectoryForTilde: homePath)
    }, accessibilityDiagnostic: { Permissions.accessibilityPreflight(trusted: accessibilityTrusted) },
       messagesAutomationStateRoot: { homePath + "/messages-automation" },
       launchObservedWorker: launchObservedWorker,
       captureReplyCleanState: captureReplyCleanState,
       verifyReplyCleanState: verifyReplyCleanState,
       allowedRecipients: allowedRecipients)
}

private func insertReplyResultRow(path: String, rowid: Int64, guid: String, text: String, base: Int64,
                                  chatRowid: Int64 = 3, parentGUID: String = "reply-target",
                                  parentPart: String = "2", isFromMe: Int = 1) throws {
    try execReplySQL(path: path, """
        INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,thread_originator_guid,thread_originator_part)
        VALUES (\(rowid),'\(guid)','\(text)',\(isFromMe),1,'iMessage',\(base + rowid),0,'\(parentGUID)','\(parentPart)');
        INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
        """)
    let range = NSRange(location: 0, length: text.utf16.count)
    let archive = commandNativeArchive(text, [(commandNativePartKey, NSNumber(value: 0), range)])
    try replaceReplyAttributedBody(path: path, rowid: rowid, body: archive)
}

private func insertAttachmentReplyResultRow(path: String, rowid: Int64, guid: String,
                                            attachmentRowid: Int64, attachmentGUID: String,
                                            filename: String, totalBytes: Int, base: Int64,
                                            chatRowid: Int64 = 3, parentGUID: String = "reply-target",
                                            parentPart: String = "2") throws {
    try execReplySQL(path: path, """
        INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,thread_originator_guid,thread_originator_part,cache_has_attachments)
        VALUES (\(rowid),'\(guid)',NULL,1,1,'iMessage',\(base + rowid),0,'\(parentGUID)','\(parentPart)',1);
        INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
        INSERT INTO attachment (ROWID,guid,filename,mime_type,uti,transfer_name,total_bytes,is_sticker,hide_attachment)
        VALUES (\(attachmentRowid),'\(attachmentGUID)','\(filename)','application/octet-stream','public.data','reply.bin',\(totalBytes),0,0);
        INSERT INTO message_attachment_join VALUES (\(rowid),\(attachmentRowid));
        """)
    let range = NSRange(location: 0, length: 1)
    let archive = commandNativeArchive("\u{fffc}", [(commandNativePartKey, NSNumber(value: 0), range),
                                                  (commandNativeFileKey, attachmentGUID, range)])
    try replaceReplyAttributedBody(path: path, rowid: rowid, body: archive)
}

private func execReplySQL(path: String, _ sql: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw SQLiteFixtureError.open }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteFixtureError.exec }
}

private func editNestedReplyFixtureRoot(path: String) throws {
    let text = "apple-cli-test edited"
    let archive = commandNativeArchive(text, [(commandNativePartKey, NSNumber(value: 2),
        NSRange(location: 0, length: text.utf16.count))])
    try replaceReplyAttributedBody(path: path, rowid: 70, body: archive)
    try execReplySQL(path: path, "UPDATE message SET text='apple-cli-test edited' WHERE ROWID=70")
}

private func replaceReplyAttributedBody(path: String, rowid: Int64, body: Data) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw SQLiteFixtureError.open }
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "UPDATE message SET attributedBody=?1 WHERE ROWID=?2", -1, &stmt, nil) == SQLITE_OK else {
        throw SQLiteFixtureError.exec
    }
    defer { sqlite3_finalize(stmt) }
    body.withUnsafeBytes { raw in
        _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(body.count), SQLITE_TRANSIENT)
    }
    sqlite3_bind_int64(stmt, 2, rowid)
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteFixtureError.exec }
}

private func insertReactionRow(path: String, rowid: Int64, guid: String, associatedGUID: String,
                               type: Int, date: Int64, chatRowid: Int64 = 3, emoji: String? = nil) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw SQLiteFixtureError.open }
    defer { sqlite3_close(db) }
    let emojiSQL = emoji.map { "'\($0)'" } ?? "NULL"
    let sql = """
        INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,
            associated_message_guid,associated_message_type,associated_message_emoji)
        VALUES (\(rowid),'\(guid)',NULL,1,1,'iMessage',\(date),0,
            '\(associatedGUID)',\(type),\(emojiSQL));
        INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
        """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteFixtureError.exec }
}

private func updateMessageGUID(path: String, rowid: Int64, guid: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw SQLiteFixtureError.open }
    defer { sqlite3_close(db) }
    let sql = "UPDATE message SET guid='\(guid)' WHERE ROWID=\(rowid);"
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteFixtureError.exec }
}

private func readReactionJournalSnapshot(root: String) throws -> AppleAutomationJournal.Snapshot {
    try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(1_000)) { lease in
        try lease.loadSnapshot()
    }
}

private func pendingReactionRequest(type: AppleAutomationJournal.PendingOperation.OperationType = .reactionSet) throws -> AppleAutomationJournal.OperationRequest {
    try AppleAutomationJournal.OperationRequest(
        operationType: type,
        conversationDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "chat:test"),
        messageDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "message:test"),
        partDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "part:2"),
        minimumEvidence: .init(targetHash: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "target:test"),
                               targetLength: "target:test".utf8.count)
    )
}

private func seedPreparedPendingReaction(root: String, operationID: UUID) throws {
    let request = try pendingReactionRequest()
    try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(1_000)) { lease in
        try lease.beginForTesting(operationID, request: request)
    }
}

private func seedUncertainPendingReaction(root: String, operationID: UUID) throws {
    try seedPreparedPendingReaction(root: root, operationID: operationID)
    try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(1_000)) { lease in
        try lease.markUncertainAfterHandoff(operationID: operationID)
    }
}

private func insertBareMessage(path: String, rowid: Int64, guid: String, date: Int64,
                               chatRowid: Int64 = 3) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw SQLiteFixtureError.open }
    defer { sqlite3_close(db) }
    let sql = """
        INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error)
        VALUES (\(rowid),'\(guid)','apple-cli-test duplicate',0,1,'iMessage',\(date),0);
        INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));
        """
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw SQLiteFixtureError.exec }
}

private struct ReactionTestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ value: T) {
        storage = value
    }

    var value: T {
        lock.withLock { storage }
    }

    func withLock(_ body: (inout T) -> Void) {
        lock.withLock { body(&storage) }
    }
}

private enum SQLiteFixtureError: Error {
    case open
    case exec
}


/// Fail the first pipe allocation after prepare, while the fixture journal is unreadable.
private struct FailedReplySetupIO: ScriptProcessIO {
    let disruptJournal: @Sendable () throws -> Void
    private let base = DarwinScriptProcessIO()
    init(_ disruptJournal: @escaping @Sendable () throws -> Void) { self.disruptJournal = disruptJournal }
    func pipe() throws -> (read: Int32, write: Int32) { try disruptJournal(); throw CocoaError(.fileWriteUnknown) }
    func nullInput() throws -> Int32 { try base.nullInput() }
    func capture(in directory: URL) throws -> Int32 { try base.capture(in: directory) }
    func read(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer) throws -> Int { try base.read(fd, into: buffer) }
    func write(_ fd: Int32, from buffer: UnsafeRawBufferPointer) throws -> Int { try base.write(fd, from: buffer) }
    func captureSize(_ fd: Int32) throws -> off_t { try base.captureSize(fd) }
    func captureSnapshot(_ fd: Int32, maximumBytes: Int?, configuredLimit: Int?) throws -> Data {
        try base.captureSnapshot(fd, maximumBytes: maximumBytes, configuredLimit: configuredLimit)
    }
    func close(_ fd: Int32) throws { try base.close(fd) }
}
