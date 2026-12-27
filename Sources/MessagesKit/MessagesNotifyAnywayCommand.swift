import AppleKit
import ArgumentParser
import Foundation

struct MessagesNotifyAnyway: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "notify-anyway",
        abstract: "Explicitly request an alert for the newest quietly delivered outgoing iMessage in an open DM.",
        discussion: """
        This can interrupt the recipient during Focus. Send and reply never request it.
        Use --dry-run to check a saved target without UI changes. Only --execute requests an alert.
        Requires Accessibility, the visible unique text bubble at the end of the transcript, the
        Notify Anyway button and an empty focused message field. Leave Messages untouched. A new
        message or a chat switch during dispatch can redirect the action. A local record does not
        prove remote delivery. Never repeat an uncertain request.
        """)

    @OptionGroup var global: GlobalOptions
    @OptionGroup var address: MessagesActivityAddress

    struct Output: Encodable {
        let chat_rowid: Int64
        let message_rowid: Int64
        let dry_run: Bool
        let result: String
        let operation_id: UUID?
    }

    func run() throws {
        try runGuarded(tool: tool) {
            let dependencies = MessagesCommandDependencies.live
            let gate = try dependencies.resolveGate(global)
            let output = try perform(path: ChatDB.defaultPath(), gate: gate, dependencies: dependencies)
            try emitWrite(global, output, sandboxActive: gate.sandboxActive) {
                output.dry_run ? "Saved target eligible. No alert requested."
                    : "Alert request recorded locally. Recipient delivery unknown."
            }
        }
    }

    func perform(path: String, gate: MessagesWriteGuard.Gate, dependencies: MessagesCommandDependencies) throws -> Output {
        guard global.dryRun || (global.execute && gate.willExecute) else {
            throw AppleError.validation("Specify --dry-run or --execute for Notify Anyway.")
        }
        let chat = address.chatRowid, message = address.messageRowid
        let deadline = WorkerDeadline.millisecondsFromNow(90_000)
        let target = try address.read(path, deadline)
        try target.authorize(gate, operation: "Notify Anyway")
        let payload = MessagesNotifyAnywayRequest(chat: chat, message: message, fingerprint: target.fingerprint)
        let baseline: MessagesNotifyAnywayTarget
        do {
            baseline = try payload.load(path: path, deadline: deadline)
        } catch {
            throw AppleError.upstream("Cannot verify a unique latest outgoing DM delivered quietly without a prior alert request.")
        }
        if global.dryRun {
            return Output(chat_rowid: chat, message_rowid: message, dry_run: true,
                          result: "would-check-notify-anyway", operation_id: nil)
        }

        let view: MessagesStateView
        let button: MessagesNotifyAnywayButton
        do {
            view = try MessagesStateView(target: target, deadline: deadline)
            button = try MessagesNotifyAnywayButton.capture(anchor: view.anchor, deadline: deadline)
        } catch {
            throw AppleError.upstream("Cannot verify the open DM, empty message field and Notify Anyway button.")
        }
        let binding = try payload.binding()
        let root = try dependencies.messagesAutomationStateRoot()
        let outcome = try dependencies.launchObservedWorker(.init(stateRoot: root, deadline: deadline,
            resolveWithContext: { context in
                let saved = try payload.load(path: path, deadline: context.deadline)
                try saved.target.authorize(gate, operation: "Notify Anyway")
                return binding
            }, preflight: { _, context in
                guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
                try view.check(context.deadline)
                _ = try MessagesNotifyAnywayButton.capture(anchor: view.anchor, deadline: context.deadline, retaining: button)
                return .requiresMutation
            }, verify: { resolved, response, context in
                guard !context.isCancelled, resolved.command == binding.command,
                      response.category == .ack, response.detail == nil else { return nil }
                try view.check(context.deadline)
                try button.requireGone(anchor: view.anchor, deadline: context.deadline)
                try payload.verify(baseline.observation, path: path, deadline: context.deadline)
                return "Observed the alert request on the exact local message. Recipient delivery unknown."
            }))
        switch outcome {
        case .observedState(let id, _):
            return Output(chat_rowid: chat, message_rowid: message, dry_run: false,
                          result: "recorded-locally", operation_id: id)
        case .requestNotSent, .spawnOrSetupFailedBeforeRequest:
            throw AppleError.upstream("No alert requested. Check the open conversation and messages automation activity-status.")
        default:
            throw AppleError.upstream("Alert request unverified. Inspect Messages and messages automation activity-status. Do not retry.")
        }
    }
}
