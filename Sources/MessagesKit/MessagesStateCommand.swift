import AppleKit
import ArgumentParser
import Foundation

extension MessagesStateAction: ExpressibleByArgument {}

struct MessagesState: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "state",
        abstract: "Mark the open iMessage conversation read or unread, or mute or unmute its alerts.",
        discussion: """
        Use read, unread, mute or unmute with --dry-run or --execute. Preview checks the stored target
        without navigating. Execution requires Accessibility, a visible unique saved text bubble, and
        the empty message field focused in the exact open chat. Leave Messages untouched. A concurrent
        change between a check and a menu action can affect a different chat. Marking read can send
        read receipts. Unread does not retract receipts. Never repeat an unverified operation.
        """)

    @Argument var action: MessagesStateAction
    @OptionGroup var address: MessagesActivityAddress
    @OptionGroup var global: GlobalOptions

    struct Output: Encodable {
        let chat_rowid: Int64
        let message_rowid: Int64
        let action: MessagesStateAction
        let dry_run: Bool
        let result: String
        let observed: MessagesStateSnapshot?
        let operation_id: UUID?
    }

    func run() throws {
        try runGuarded(tool: tool) {
            let deps = MessagesCommandDependencies.live
            let gate = try deps.resolveGate(global)
            let result = try perform(path: ChatDB.defaultPath(), gate: gate, dependencies: deps)
            try emitWrite(global, result, sandboxActive: gate.sandboxActive) {
                "\(action.rawValue): \(result.result)"
            }
        }
    }

    func perform(path: String, gate: MessagesWriteGuard.Gate, dependencies: MessagesCommandDependencies) throws -> Output {
        guard global.dryRun || (global.execute && gate.willExecute) else {
            throw AppleError.validation("Specify --dry-run or --execute for conversation state.")
        }
        let chat = address.chatRowid, message = address.messageRowid
        let deadline = WorkerDeadline.millisecondsFromNow(45_000)
        let target = try address.read(path, deadline)
        try target.authorize(gate, operation: "Conversation state")
        func output(_ result: String, _ state: MessagesStateSnapshot? = nil, _ id: UUID? = nil) -> Output {
            Output(chat_rowid: chat, message_rowid: message, action: action, dry_run: global.dryRun,
                   result: result, observed: state, operation_id: id)
        }
        do {
            let checked = try MessagesTypingTarget.read(path: path, chat: chat, message: message,
                deadline: deadline, checkUniqueText: true) { scope, identity in
                try MessagesStateScope.validate(scope, identity: identity, action: action, deadline: deadline)
            }
            guard checked.fingerprint == target.fingerprint else { throw MessagesAXNavigationError.targetDrift }
        } catch {
            throw AppleError.upstream("Cannot isolate this conversation. Check the saved message and shared memberships.")
        }
        if global.dryRun { return output("would-check-conversation") }
        let view: MessagesStateView
        let before: MessagesStateSnapshot
        do {
            view = try MessagesStateView(target: target, deadline: deadline)
            before = try view.observe(deadline).state
        } catch {
            throw AppleError.upstream("Cannot verify the open chat, focused empty message field and Conversation menu.")
        }
        let payload = MessagesStateRequest(chat: chat, message: message, fingerprint: target.fingerprint,
                                           action: action, before: before)
        let binding = try payload.binding()
        let root = try dependencies.messagesAutomationStateRoot()
        let after = before.applying(action)
        let outcome = try dependencies.launchObservedWorker(.init(stateRoot: root, deadline: deadline,
            resolveWithContext: { context in
                let current = try payload.target(path: path, deadline: context.deadline)
                try current.authorize(gate, operation: "Conversation state")
                return binding
            }, preflight: { _, context in
                guard !context.isCancelled, try view.observe(context.deadline).state == before else {
                    throw MessagesAXNavigationError.targetDrift
                }
                return before.requires(action) ? .requiresMutation : .alreadyInDesiredState("Local state already matches.")
            }, verify: { resolved, response, context in
                guard !context.isCancelled, resolved.command == binding.command,
                      response.category == .ack, response.detail == nil else { return nil }
                _ = try payload.target(path: path, deadline: context.deadline)
                guard try view.observe(context.deadline).state == after else { return nil }
                return "Observed the requested local conversation state and unchanged complementary control."
            }))
        switch outcome {
        case .observedState(let id, _): return output("verified", after, id)
        case .alreadyInDesiredState: return output("already-satisfied", before)
        case .requestNotSent, .spawnOrSetupFailedBeforeRequest:
            throw AppleError.upstream("No action dispatched. Check the selected chat and messages automation activity-status.")
        default:
            throw AppleError.upstream("Conversation state unverified. Inspect Messages and messages automation activity-status. Do not repeat the action.")
        }
    }
}
