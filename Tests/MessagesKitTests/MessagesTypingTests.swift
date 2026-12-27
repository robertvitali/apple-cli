import ApplicationServices
import AppleKit
import ArgumentParser
import Foundation
import Testing
@testable import MessagesKit

struct MessagesTypingTests {
    @Test func nativeReadTimeoutRemainsDistinctFromAbsentValue() throws {
        #expect(throws: MessagesAXNavigationError.axFailure) { try LiveAXElement.requireTypingRead(.cannotComplete) }
        try LiveAXElement.requireTypingRead(.noValue)
        try LiveAXElement.requireTypingRead(.success)
    }

    @Test(arguments: Array(0..<8))
    func batchReadTimeoutCannotMaskDrift(index: Int) throws {
        let parent = AXUIElementCreateApplication(1)
        let window = AXUIElementCreateSystemWide()
        var error = AXError.cannotComplete
        let timeout = try #require(AXValueCreate(.axError, &error))
        var values: [AnyObject] = [" " as NSString, parent, window, NSArray(), kCFBooleanTrue,
                                   NSArray(), NSNumber(value: 1), "iMessage" as NSString]
        func check(_ batch: [AnyObject]) throws {
            try LiveAXElement.checkTypingTimeouts(batch, parent: parent, window: window,
                transcript: nil, expected: " ", placeholder: "iMessage")
        }
        try check(values)
        var wrongService = values
        wrongService[7] = "SMS" as NSString
        #expect(throws: MessagesAXNavigationError.targetDrift) { try check(wrongService) }
        values[index] = timeout
        #expect(throws: MessagesAXNavigationError.axFailure) { try check(values) }
        if index == 0 { values[3] = NSArray(object: parent) }
        else { values[0] = "x" as NSString }
        #expect(throws: MessagesAXNavigationError.targetDrift) { try check(values) }
    }

    private final class Session {
        var value = ""
        var writes = [String]()
        var cancelled = false
        var tick: UInt64 = 0
        var onPause: () -> Void = {}
        var onStop: () throws -> Void = {}

        func run(seconds: Int = 1) throws -> MessagesTypingLifetime.Result {
            let lifetime = MessagesTypingLifetime(stopped: {
                try self.onStop()
                return self.cancelled
            }, check: { expected, _ in
                guard expected == self.value else { throw MessagesAXNavigationError.targetDrift }
            }, write: { text, _, _ in
                self.writes.append(text)
                self.value = text
            }, now: { self.tick }, pause: { delta in
                self.tick += delta
                self.onPause()
            })
            return try lifetime.run(seconds: seconds, deadline: .millisecondsFromNow(25_000))
        }
    }

    @Test(arguments: [1, 10])
    func expiryClearsExactlyOnce(seconds: Int) throws {
        let session = Session()
        #expect(try session.run(seconds: seconds) == .cleared)
        #expect(session.writes == [" ", ""])
        #expect(session.tick == UInt64(seconds) * 1_000_000_000)
    }

    @Test func cancelBeforeAndDuring() throws {
        let before = Session()
        before.cancelled = true
        #expect(try before.run() == .stopped)
        #expect(before.writes.isEmpty)
        let during = Session()
        during.onPause = { [weak during] in during?.cancelled = true }
        #expect(try during.run() == .cleared)
        #expect(during.writes == [" ", ""])
        #expect(during.tick == 50_000_000)
    }

    @Test(arguments: [true, false], [MessagesAXNavigationError.deadlineExpired, .axFailure])
    func readbackTimeoutUsesCleanupReserveOnlyWithOwnership(owned: Bool, fault: MessagesAXNavigationError) throws {
        var checks = 0
        var writes = [String]()
        let lifetime = MessagesTypingLifetime(stopped: { false }, check: { expected, deadline in
            checks += 1
            if checks == 2 { throw fault }
            if checks == 3 {
                #expect(expected == " ")
                #expect(deadline.remainingNanoseconds > 10_000_000_000)
                if !owned { throw MessagesAXNavigationError.targetDrift }
            }
        }, write: { text, _, _ in writes.append(text) })
        #expect(throws: MessagesAXNavigationError.self) {
            try lifetime.run(seconds: 1, deadline: .millisecondsFromNow(15_000))
        }
        #expect(writes == (owned ? [" ", ""] : [" "]))
        #expect(checks == (owned ? 4 : 3))
    }

    @Test(arguments: [true, false])
    func insertionCompletesAfterLatestStart(owned: Bool) throws {
        let overall = WorkerDeadline.millisecondsFromNow(25_000)
        let cutoff = overall.reserving(nanoseconds: 9_000_000_000)
        var tick = cutoff.uptimeNanoseconds - 1
        var writes = [String]()
        var checks = [String]()
        let session = MessagesTypingLifetime(stopped: { false }, check: { expected, _ in
            checks.append(expected)
            if checks.count == 3 && !owned { throw MessagesAXNavigationError.targetDrift }
        }, write: { text, start, completion in
            #expect(tick < start.uptimeNanoseconds)
            writes.append(text)
            if text == " " {
                #expect(start == cutoff)
                tick = cutoff.uptimeNanoseconds + 1
                #expect(completion == overall.reserving(nanoseconds: 6_000_000_000))
            }
            guard tick < completion.uptimeNanoseconds else { throw MessagesAXNavigationError.deadlineExpired }
        }, now: { tick }, pause: { tick += $0 })
        if owned {
            #expect(try session.run(seconds: 1, deadline: overall) == .cleared)
            #expect(writes == [" ", ""])
            #expect(checks == ["", " ", " ", ""])
        } else {
            #expect(throws: MessagesAXNavigationError.targetDrift) { try session.run(seconds: 1, deadline: overall) }
            #expect(writes == [" "])
        }
    }

    @Test func uncertainInsertionIsNeverRepeatedOrCleared() {
        var writes = [String]()
        let session = MessagesTypingLifetime(stopped: { false }, check: { _, _ in },
            write: { text, _, _ in
                writes.append(text)
                throw MessagesAXNavigationError.axFailure
            })
        #expect(throws: MessagesAXNavigationError.axFailure) {
            try session.run(seconds: 1, deadline: .millisecondsFromNow(25_000))
        }
        #expect(writes == [" "])
    }

    @Test func brokenStopPollStillCleansAndReportsFailure() {
        let session = Session()
        session.onStop = { [weak session] in
            if session?.value == " " { throw MessagesAXNavigationError.targetDrift }
        }
        #expect(throws: MessagesAXNavigationError.self) { try session.run() }
        #expect(session.writes == [" ", ""])
    }

    @Test func personalDraftSurvivesEntryAndStop() {
        let before = Session()
        before.value = "draft"
        #expect(throws: MessagesAXNavigationError.self) { try before.run() }
        #expect(before.writes.isEmpty)
        let after = Session()
        after.onPause = { [weak after] in after?.value = "changed" }
        #expect(throws: MessagesAXNavigationError.self) { try after.run() }
        #expect(after.writes == [" "])
        #expect(after.value == "changed")
    }

    @Test func durationProtocolAndPlatform() throws {
        #expect(!MessagesTyping.supported(group: false, major: 13))
        #expect(!MessagesTyping.supported(group: true, major: 25))
        #expect(MessagesTyping.supported(group: true, major: 26))
        let session = UUID()
        let args = ["--chat-rowid", "3", "--message-rowid", "2", "--session-id", session.uuidString]
        for suffix in [["on"], ["on", "--duration", "11"], ["off"], ["off", "--operation-id", "no"],
                       ["status", "--duration", "1"]] {
            #expect(throws: (any Error).self) { try MessagesTyping.parse(suffix + args) }
        }
        let request = MessagesTypingRequest(chat: 3, message: 2, fingerprint: Data(repeating: 1, count: 32),
                                            session: session, seconds: 2)
        let binding = try request.binding()
        #expect(binding.journalRequest.operationType == .typing)
        #expect(MessagesWorkerRegistry().operation(for: binding.command) != nil)
        let altered = try WorkerCommand(name: "messages.typing", payload: request.encoded() + Data([32]))
        #expect(MessagesWorkerRegistry().operation(for: altered) == nil)
    }

    private func store() throws -> ChatFixture {
        let fx = try ChatFixture()
        let text = "apple-cli-test unique typing control"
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
        return fx
    }

    @Test func historicalAndDuplicateBubble() throws {
        let fx = try store()
        func read() throws -> MessagesTypingTarget {
            try MessagesTypingTarget.read(path: fx.path, chat: 3, message: 2,
                deadline: .millisecondsFromNow(5000), checkUniqueText: true)
        }
        let target = try read()
        #expect(target.latest)
        try target.authorize(.init(willExecute: true, sandboxActive: true, allowedRecipients: ["+12125550100"]))
        #expect(throws: AppleError.self) {
            try target.authorize(.init(willExecute: true, sandboxActive: true, allowedRecipients: []))
        }
        try fx.exec("UPDATE message SET date=910000000000000000 WHERE ROWID=1")
        #expect(try !read().latest)
        try fx.exec("UPDATE message SET text='apple-cli-test unique typing control' WHERE ROWID=1")
        #expect(throws: (any Error).self) { try read() }
    }

    @Test func groupResolutionAndHistoricalActivity() throws {
        let fx = try store()
        try fx.exec("UPDATE chat_message_join SET chat_id=1 WHERE message_id=2")
        let view = try MessagesActivity.parse(["--chat-rowid", "1", "--message-rowid", "2"])
        let target = try view.address.read(fx.path, .millisecondsFromNow(5_000), unique: true)
        #expect(target.identity.chatStyle == 43)
        #expect(throws: AppleError.self) {
            try target.authorize(.init(willExecute: true, sandboxActive: true, allowedRecipients: ["+12125550100"]))
        }
        try fx.exec("UPDATE message SET date=910000000000000000 WHERE ROWID=4")
        let result = try view.observe(path: fx.path, driver: LiveMessagesReplyComposerAXDriver())
        #expect(result.reason == "historical-message")
        #expect(result.focus == "unknown" && result.typing == "unknown")
    }

    @Test func statusAndStopAddressTheSameOperation() throws {
        let fx = try store()
        let root = fx.path + ".control"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let session = UUID()
        let common = ["--chat-rowid", "3", "--message-rowid", "2", "--session-id", session.uuidString]
        let status = try MessagesTyping.parse(["status"] + common)
        let target = try status.address.read(fx.path, .millisecondsFromNow(5_000))
        let request = MessagesTypingRequest(chat: 3, message: 2, fingerprint: target.fingerprint,
                                            session: session, seconds: 5)
        var deps = MessagesCommandDependencies.live
        deps.messagesAutomationStateRoot = { root }
        let gate = MessagesWriteGuard.Gate(willExecute: true, sandboxActive: false, allowedRecipients: [])
        try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(3_000)) { lease in
            let id = try lease.begin(request.binding().journalRequest)
            let token = try AppleAutomationJournal.TypingStopToken(root: root, operationID: id)
            let active = try status.perform(path: fx.path, dependencies: deps, gate: gate)
            #expect(active.operation_id == id && active.state == "pending")
            let offArgs = ["off", "--operation-id", id.uuidString] + common
            let dry = try MessagesTyping.parse(offArgs + ["--dry-run"])
            let preview = try dry.perform(path: fx.path, dependencies: deps, gate: gate)
            #expect(preview.dry_run)
            #expect(try !token.stopped())
            let off = try MessagesTyping.parse(offArgs + ["--execute"])
            let result = try off.perform(path: fx.path, dependencies: deps, gate: gate)
            #expect(result.state == "stop-submitted")
            #expect(try token.stopped())
            try token.retire()
            #expect(try lease.loadSnapshot().pending?.operationID == id)
        }
    }

    @Test func previewNeverLaunchesOrCreatesControl() throws {
        let fx = try store()
        let command = try MessagesTyping.parse(["on", "--session-id", UUID().uuidString, "--duration", "1",
                                                "--chat-rowid", "3", "--message-rowid", "2", "--dry-run"])
        var deps = MessagesCommandDependencies.live
        deps.launchObservedWorker = { _ in Issue.record("unexpected worker"); throw WorkerProtocolError.cancelled }
        let root = fx.path + ".uncreated"
        deps.messagesAutomationStateRoot = { root }
        let output = try command.perform(path: fx.path, dependencies: deps,
            gate: .init(willExecute: false, sandboxActive: false, allowedRecipients: []))
        #expect(output.dry_run && output.operation_id == nil)
        #expect(!FileManager.default.fileExists(atPath: root))
    }
}
