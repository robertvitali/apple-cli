import AppleKit
import ArgumentParser
import Foundation
import Testing
@testable import MessagesKit

struct MessagesNotifyAnywayCommandTests {
    private func marker(quiet: Bool = true, notified: Bool = false, message: Int64 = 2) -> MessagesNotifyAnywayObservation {
        .init(identity: .init(chatRowid: 3, chatGUID: "chat", chatStyle: 45, messageRowid: message,
                             messageGUID: "message", sentDateRaw: 100, participantHandles: ["bob@example.invalid"]),
              deliveredQuietly: quiet, notifiedRecipient: notified)
    }

    @Test func reservesBothVerifiersBeforePress() {
        let deadline = WorkerDeadline.millisecondsFromNow(90_000)
        let budget = MessagesNotifyAnywayWorker.Budget(deadline)
        #expect(deadline.uptimeNanoseconds - budget.verification.uptimeNanoseconds == 15_000_000_000)
        #expect(budget.verification.uptimeNanoseconds - budget.marker.uptimeNanoseconds == 15_000_000_000)
        #expect(budget.marker.uptimeNanoseconds - budget.dispatch.uptimeNanoseconds == 4_000_000_000)
        let late = MessagesNotifyAnywayWorker.Budget(.millisecondsFromNow(33_000))
        #expect(late.dispatch.expired)
    }

    @Test func needsExplicitExecutionEvenWhenWritesAreEnabled() throws {
        let command = try MessagesNotifyAnyway.parse(["--chat-rowid", "3", "--message-rowid", "2"])
        var deps = MessagesCommandDependencies.live
        deps.launchObservedWorker = { _ in Issue.record("unexpected dispatch"); throw WorkerProtocolError.cancelled }
        do {
            _ = try command.perform(path: "/nonexistent", gate: .init(willExecute: true, sandboxActive: false,
                allowedRecipients: []), dependencies: deps)
            Issue.record("accepted implicit override")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.validation)
        }
    }

    @Test func ordinarySendAndReplyCannotRequestAnOverride() throws {
        let send = ["bob@example.invalid", "--message", "apple-cli-test ordinary send", "--execute"]
        let reply = ["--chat-rowid", "3", "--message-rowid", "2", "--part-index", "0",
                     "--body", "apple-cli-test ordinary reply", "--execute"]
        _ = try Send_.parse(send)
        _ = try ReplySend.parse(reply)
        #expect(throws: (any Error).self) { try Send_.parse(send + ["--notify-anyway"]) }
        #expect(throws: (any Error).self) { try ReplySend.parse(reply + ["--notify-anyway"]) }
        let request = MessagesNotifyAnywayRequest(chat: 3, message: 2, fingerprint: Data(repeating: 7, count: 32))
        let command = try request.binding().command
        #expect(MessagesNotifyAnywayWorker.operation(for: command) != nil)
        let bytes = try request.encoded()
        for other in ["messages.reply.send", "messages.send", "messages.typing", "messages.state"] {
            let mismatched = try WorkerCommand(name: other, payload: bytes)
            #expect(MessagesNotifyAnywayWorker.operation(for: mismatched) == nil)
        }
        let extra = try WorkerCommand(name: command.name, payload: bytes + Data([32]))
        #expect(MessagesNotifyAnywayWorker.operation(for: extra) == nil)
    }

    @Test(arguments: [true, false], [true, false])
    func requiresExactlyOneNewLocalRecord(quiet: Bool, notified: Bool) throws {
        let start = marker(quiet: quiet, notified: notified)
        var presses = 0, reads = 0
        func run() throws {
            try MessagesNotifyAnywayWorker.transition(from: start, press: { presses += 1 }, observe: {
                reads += 1
                return reads == 1 ? start : marker(notified: true)
            }, wait: { if reads > 1 { throw WorkerProtocolError.deadlineExpired } })
        }
        if quiet && !notified {
            try run()
            #expect(presses == 1 && reads == 2)
        } else {
            #expect(throws: MessagesAXNavigationError.targetDrift) { try run() }
            #expect(presses == 0 && reads == 0)
        }
    }

    @Test(arguments: ["press", "read", "drift", "marker", "timeout"])
    func uncertaintyNeverRepeatsThePress(fault: String) {
        var presses = 0
        #expect(throws: (any Error).self) {
            try MessagesNotifyAnywayWorker.transition(from: marker(), press: {
                presses += 1
                if fault == "press" { throw WorkerProtocolError.cancelled }
            }, observe: {
                if fault == "read" { throw WorkerProtocolError.cancelled }
                return marker(quiet: fault != "marker", notified: fault != "timeout", message: fault == "drift" ? 4 : 2)
            }, wait: { throw WorkerProtocolError.deadlineExpired })
        }
        #expect(presses == 1)
    }
}
