import ArgumentParser
import Foundation
import Testing
@testable import AppleKit
@testable import MessagesKit

@Suite struct MessagesUndoSendCommandTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_010)

    private struct Inspection: Decodable {
        let chat_rowid: Int64
        let message_rowid: Int64
        let native_part: Int
        let part_kind: String
        let stored_eligible: Bool
        let dry_run: Bool
        let executed: Bool
        let execution_available: Bool
    }

    private func fixture() throws -> ChatFixture {
        let fx = try ChatFixture()
        let text = "apple-cli-test text "
        let body = NSMutableAttributedString(string: text + "\u{fffc}")
        let attachmentRange = NSRange(location: text.utf16.count, length: 1)
        let partKey = NSAttributedString.Key("__kIMMessagePartAttributeName")

        body.addAttribute(partKey, value: NSNumber(value: 0),
                          range: NSRange(location: 0, length: text.utf16.count))
        body.addAttribute(partKey, value: NSNumber(value: 1), range: attachmentRange)
        body.addAttribute(.init("__kIMFileTransferGUIDAttributeName"),
                          value: "a10", range: attachmentRange)

        try fx.insertMessage(rowid: 60, guid: "synthetic-undo",
            attributedBody: NSArchiver.archivedData(withRootObject: body),
            chatRowid: 3, date: 800_000_000_000_000_000,
            cacheHasAttachments: true)
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER;
            ALTER TABLE message ADD COLUMN date_edited INTEGER;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET is_from_me=1,is_sent=1,date_edited=0,date_retracted=0 WHERE ROWID=60;
            INSERT INTO message_attachment_join VALUES(60,10);
            UPDATE attachment SET filename='/synthetic/apple-cli-test-file.txt' WHERE ROWID=10;
            """)
        return fx
    }

    private func dependencies(
        allowedRecipients: [String] = ["+12125550100"]
    ) -> MessagesCommandDependencies {
        var deps = MessagesCommandDependencies.fixture(launchObservedWorker: { _ in
            Issue.record("Undo Send launched an automation worker")
            throw WorkerProtocolError.malformedFrame
        }, allowedRecipients: allowedRecipients)

        deps.messagesAutomationStateRoot = {
            Issue.record("Undo Send accessed automation state")
            throw WorkerProtocolError.malformedFrame
        }
        deps.performSend = { _ in
            Issue.record("Undo Send invoked the send dependency")
            throw WorkerProtocolError.malformedFrame
        }
        deps.captureReplyCleanState = { _, _ in
            Issue.record("Undo Send invoked composer automation")
            throw WorkerProtocolError.malformedFrame
        }
        return deps
    }

    private func command(part: Int = 0, flags: [String] = []) throws -> MessagesUndoSend {
        let parsed = try MessagesCommand.parseAsRoot([
            "undo-send", "--chat-rowid", "3", "--message-rowid", "60",
            "--part-index", String(part)
        ] + flags)
        return try #require(parsed as? MessagesUndoSend)
    }

    private func refusal(
        _ command: MessagesUndoSend,
        dependencies: MessagesCommandDependencies,
        databasePath: String,
        at time: Date
    ) throws -> AppleError {
        do {
            _ = try command.inspect(dependencies: dependencies,
                                    databasePath: databasePath, now: { time })
            Issue.record("Undo Send unexpectedly accepted an unavailable operation")
            throw CancellationError()
        } catch let error as AppleError {
            return error
        }
    }

    @Test func expiredGroupAlsoReportsSandboxDenial() throws {
        let fx = try fixture()
        try fx.exec("UPDATE chat SET style=43 WHERE ROWID=3")
        let time = Date(timeIntervalSinceReferenceDate: 800_000_120)
        let refusal = try refusal(command(flags: ["--dry-run", "--test-mode"]),
            dependencies: dependencies(), databasePath: fx.path, at: time)
        #expect(refusal.type == AppleErrorType.safetyViolation)
        #expect(refusal.sandbox == true)
        #expect(refusal.message.contains("expired"))
        #expect(refusal.message.contains("direct recipient"))
    }

    @Test(arguments: [("is_sent=0", "own sent"), ("schedule_type=2, schedule_state=2", "schedule")])
    func reportsUnsentAndScheduledRefusals(_ update: String, _ reason: String) throws {
        let fx = try fixture()
        try fx.exec("UPDATE message SET \(update) WHERE ROWID=60")
        let error = try refusal(command(flags: ["--dry-run"]), dependencies: dependencies(),
                                databasePath: fx.path, at: now)
        #expect(error.type == AppleErrorType.validation)
        #expect(error.message.contains(reason))
    }

    @Test func registeredCommandAcceptsTextOutput() throws {
        let parsed = try command(flags: ["--dry-run", "--text"])
        #expect(!parsed.global.json)
    }

    @Test(arguments: [0, 1], [
        ["--dry-run"],
        ["--dry-run", "--execute"],
        ["--execute", "--dry-run"]
    ])
    func explicitDryRunInspectsExactPartWithoutExecution(
        part: Int, flags: [String]
    ) throws {
        let fx = try fixture()
        let url = URL(fileURLWithPath: fx.path)
        let before = try Data(contentsOf: url)
        let parsed = try command(part: part, flags: flags + ["--test-mode"])
        let output = try parsed.inspect(dependencies: dependencies(),
                                        databasePath: fx.path, now: { now })
        let data = try JSONDecoder().decode(Inspection.self,
                                           from: JSONEncoder().encode(output))

        #expect(data.chat_rowid == 3)
        #expect(data.message_rowid == 60)
        #expect(data.native_part == part)
        #expect(data.part_kind == (part == 0 ? "text" : "attachment"))
        #expect(data.stored_eligible)
        #expect(data.dry_run)
        #expect(!data.executed)
        #expect(!data.execution_available)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test(arguments: [[], ["--execute"]] as [[String]])
    func executionRefusesBeforeDatabaseAccessOrAutomation(flags: [String]) throws {
        let fx = try fixture()
        let url = URL(fileURLWithPath: fx.path)
        let before = try Data(contentsOf: url)
        let deps = dependencies()
        let parsed = try command(flags: flags)

        let error = try refusal(parsed, dependencies: deps,
                                databasePath: fx.path, at: now)
        #expect(error.exitCode != 0)
        #expect(error.message.contains("--dry-run"))

        let unreadable = try refusal(parsed, dependencies: deps,
                                     databasePath: fx.path + "/missing", at: now)
        #expect(unreadable.exitCode == error.exitCode)
        #expect(unreadable.type == error.type)
        #expect(unreadable.message == error.message)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test func implicitPreviewPostureStillRequiresExplicitDryRun() throws {
        let fx = try fixture()
        let url = URL(fileURLWithPath: fx.path)
        let before = try Data(contentsOf: url)
        var deps = dependencies()
        deps.resolveGate = { _ in
            .init(willExecute: false, sandboxActive: false, allowedRecipients: [])
        }

        let error = try refusal(command(), dependencies: deps,
                                databasePath: fx.path, at: now)
        #expect(error.exitCode != 0)
        #expect(error.message.contains("--dry-run"))
        #expect(try Data(contentsOf: url) == before)
    }

    @Test(arguments: [0, 1])
    func sandboxRefusesUnauthorizedRecipientDuringInspection(part: Int) throws {
        let fx = try fixture()
        let url = URL(fileURLWithPath: fx.path)
        let before = try Data(contentsOf: url)
        let deps = dependencies(allowedRecipients: ["+12125550101"])
        let parsed = try command(part: part, flags: ["--dry-run", "--test-mode"])

        let error = try refusal(parsed, dependencies: deps,
                                databasePath: fx.path, at: now)
        #expect(error.type == AppleErrorType.safetyViolation)
        #expect(error.sandbox == true)
        #expect(try Data(contentsOf: url) == before)
    }

    @Test(arguments: [0, 1])
    func inspectionRefusesExpiredAndIncomingParts(part: Int) throws {
        let fx = try fixture()
        let url = URL(fileURLWithPath: fx.path)
        let deps = dependencies()
        let parsed = try command(part: part, flags: ["--dry-run", "--test-mode"])

        let eligibleBaseline = try Data(contentsOf: url)
        let expired = try refusal(parsed, dependencies: deps,
            databasePath: fx.path,
            at: Date(timeIntervalSinceReferenceDate: 800_000_120))
        #expect(expired.type == AppleErrorType.validation)
        #expect(expired.message.contains("expired"))
        #expect(try Data(contentsOf: url) == eligibleBaseline)

        try fx.exec("UPDATE message SET is_from_me=0 WHERE ROWID=60")
        let incomingBaseline = try Data(contentsOf: url)
        let incoming = try refusal(parsed, dependencies: deps,
                                   databasePath: fx.path, at: now)
        #expect(incoming.type == AppleErrorType.validation)
        #expect(incoming.message.contains("own sent"))
        #expect(try Data(contentsOf: url) == incomingBaseline)
    }
}
