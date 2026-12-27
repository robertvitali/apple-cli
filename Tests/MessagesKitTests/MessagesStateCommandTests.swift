import AppleKit
import ArgumentParser
import Foundation
import Testing
@testable import MessagesKit

struct MessagesStateCommandTests {
    private func request(_ action: MessagesStateAction, _ initial: MessagesStateSnapshot) -> MessagesStateRequest {
        .init(chat: 3, message: 2, fingerprint: Data(repeating: 1, count: 32), action: action, before: initial)
    }

    @Test(arguments: MessagesStateAction.allCases, [true, false])
    func oneTransitionPreservesOtherState(action: MessagesStateAction, other: Bool) throws {
        let initial = MessagesStateSnapshot(unread: action.isMute ? other : action == .read,
                                            muted: action.isMute ? action == .unmute : other)
        let wanted = initial.applying(action)
        #expect(initial != wanted)
        #expect(action.isMute ? wanted.unread == other : wanted.muted == other)
        #expect(!wanted.requires(action))
        let input = request(action, initial)
        let binding = try input.binding()
        #expect(MessagesStateWorker.operation(for: binding.command) != nil)
        var presses = 0
        try MessagesStateWorker.transition(input, initial: initial, press: { presses += 1 }, observed: { wanted })
        #expect(presses == 1)
        let repeatCommand = try request(action, wanted).binding().command
        #expect(MessagesStateWorker.operation(for: repeatCommand) == nil)
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try MessagesStateWorker.transition(input, initial: wanted, press: { presses += 1 }, observed: { wanted })
        }
        #expect(presses == 1)
    }

    @Test(arguments: MessagesStateAction.allCases, ["mismatch", "other", "uncertain", "drift"])
    func wrongResultNeverResubmits(action: MessagesStateAction, fault: String) throws {
        let initial = MessagesStateSnapshot(unread: action == .read, muted: action == .unmute)
        let desired = initial.applying(action)
        let other = MessagesStateSnapshot(unread: !initial.unread, muted: !initial.muted)
        var presses = 0
        #expect(throws: (any Error).self) {
            try MessagesStateWorker.transition(request(action, initial), initial: fault == "drift" ? other : initial,
                press: {
                    presses += 1
                    if fault == "uncertain" { throw MessagesAXNavigationError.deadlineExpired }
                }, observed: { fault == "mismatch" ? initial : (fault == "other" ? other : desired) })
        }
        #expect(presses == (fault == "drift" ? 0 : 1))
    }

    @Test func ambiguousOrNoncanonicalRequestIsRejected() throws {
        let input = request(.mute, .init(unread: false, muted: false))
        let bytes = try input.encoded()
        let other = try WorkerCommand(name: "messages.typing", payload: bytes)
        let extra = try WorkerCommand(name: "messages.state", payload: bytes + Data([32]))
        #expect(MessagesStateWorker.operation(for: other) == nil)
        #expect(MessagesStateWorker.operation(for: extra) == nil)
        #expect(throws: (any Error).self) {
            _ = try MessagesState.parse(["toggle", "--chat-rowid", "3", "--message-rowid", "2"])
        }
    }

    @Test func refusesImplicitExecutionBeforeLookup() throws {
        let command = try MessagesState.parse(["mute", "--chat-rowid", "3", "--message-rowid", "2"])
        var deps = MessagesCommandDependencies.live
        deps.launchObservedWorker = { _ in fatalError("no worker") }
        deps.messagesAutomationStateRoot = { fatalError("no journal") }
        do {
            _ = try command.perform(path: "/nonexistent", gate: .init(willExecute: true, sandboxActive: false,
                allowedRecipients: []), dependencies: deps)
            Issue.record("missing explicit authorization")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.validation)
            #expect(error.message == "Specify --dry-run or --execute for conversation state.")
        }
    }
}
