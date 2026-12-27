import AppleKit
import ArgumentParser
import Foundation

struct MessagesActivityAddress: ParsableArguments {
    @Option(help: "Exact conversation row from messages history.") var chatRowid: Int64
    @Option(help: "A unique visible text bubble (part 0, 12–2048 UTF-8 bytes) in this chat.") var messageRowid: Int64

    func read(_ path: String, _ deadline: WorkerDeadline, unique: Bool = false) throws -> MessagesTypingTarget {
        guard chatRowid > 0, messageRowid > 0 else { throw AppleError.validation("Row IDs must be positive.") }
        do {
            return try MessagesTypingTarget.read(path: path, chat: chatRowid, message: messageRowid,
                                                 deadline: deadline, checkUniqueText: unique)
        } catch {
            throw AppleError.upstream("Could not verify the exact iMessage conversation and saved text bubble.")
        }
    }
}

struct MessagesActivity: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "activity",
        abstract: "Inspect typing and Focus indicators in the open iMessage conversation.",
        discussion: """
        Use the newest saved text message. Requires Accessibility and a single visible conversation.
        Reads the last ten exposed transcript rows once. No navigation or notification action.
        A typing label is presentation evidence only. Unknown never means idle or Focus off.
        Group observations may be incomplete. No participant identity is inferred.
        """)
    @OptionGroup var global: GlobalOptions
    @OptionGroup var address: MessagesActivityAddress

    struct Output: Encodable {
        let chat_rowid: Int64
        let message_rowid: Int64
        let typing: String
        let focus: String
        let reason: String
    }

    func run() throws {
        try runGuarded(tool: tool) {
            let result = try observe(path: ChatDB.defaultPath(), driver: LiveMessagesReplyComposerAXDriver())
            try emit(global, result) { "Typing: \(result.typing). Focus: \(result.focus). \(result.reason)" }
        }
    }

    func observe(path: String, driver: any MessagesReplyComposerAXDriving) throws -> Output {
        let deadline = WorkerDeadline.millisecondsFromNow(18_000)
        let baseline = try address.read(path, deadline)
        func output(_ reason: String, _ evidence: MessagesActivityIndicators.Result = .unknown) -> Output {
            Output(chat_rowid: address.chatRowid, message_rowid: address.messageRowid,
                   typing: evidence.typing, focus: evidence.focus, reason: reason)
        }
        guard baseline.latest else { return output("historical-message") }
        guard driver.checkAccessibilityTrusted(prompt: false) else { return output("accessibility-unavailable") }
        do {
            let view = try MessagesTypingAX.capture(text: baseline.text, driver: driver, deadline: deadline)
            let signals = try MessagesActivityIndicators.inspect(transcript: view.transcript, window: view.window, process: view.process, deadline: deadline)
            let fresh = try address.read(path, deadline, unique: true)
            guard fresh.latest, baseline.fingerprint == fresh.fingerprint else { return output("target-changed") }
            try view.recheck(driver, deadline)
            return output(signals == .unknown ? "no-reliable-indicator" : "visible-indicators", signals)
        } catch { return output("view-unverified") }
    }
}

struct MessagesTyping: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "typing",
        abstract: "Start, inspect or stop a bounded typing session in the open iMessage conversation.",
        discussion: """
        Use on with --duration 1–10, --execute and a fresh UUID. The command stays in the foreground.
        Leave Messages in front with one conversation and an empty focused message field. Do not type
        or switch windows. The worker sets one space and clears it only after checking ownership.
        A concurrent edit can still change the draft between checking and writing it.
        No message is sent. The other person may see a typing indicator. Remote display is unverified.
        Group typing requires macOS 26 or later and may not appear on every device.

        In another terminal use status with the same IDs, then off with --operation-id and --execute.
        Off requests a stop. Wait for on to confirm local cleanup. Use --dry-run for a read-only preview.
        After interruption, inspect the draft and messages automation activity-status before recovery.
        """)
    enum Action: String, ExpressibleByArgument { case on, off, status }
    @Argument var action: Action
    @OptionGroup var global: GlobalOptions
    @OptionGroup var address: MessagesActivityAddress
    @Option(help: "Fresh UUID per session. Reuse only for that session's status and off.") var sessionId: String
    @Option(help: "Pending operation UUID returned by status. Required for off.") var operationId: String?
    @Option(help: "Seconds to hold typing, 1 through 10. Required for on.") var duration: Int?

    struct Output: Encodable {
        let chat_rowid: Int64
        let message_rowid: Int64
        let session_id: UUID
        let operation_id: UUID?
        let state: String
        let dry_run: Bool
        let verification: String?
    }

    func validate() throws {
        guard UUID(uuidString: sessionId) != nil,
              action == .off ? operationId.flatMap(UUID.init(uuidString:)) != nil : operationId == nil,
              action == .on ? (1...10).contains(duration ?? 0) : duration == nil else {
            throw ValidationError("Supply a session UUID, --duration 1 through 10 only for on, and an operation UUID only for off.")
        }
    }

    func run() throws {
        try runGuarded(tool: tool) {
            let gate = try MessagesCommandDependencies.live.resolveGate(global)
            let result = try perform(path: ChatDB.defaultPath(), dependencies: .live, gate: gate)
            try emitWrite(global, result, sandboxActive: gate.sandboxActive) {
                [result.state, result.operation_id?.uuidString, result.verification].compactMap { $0 }.joined(separator: " ")
            }
        }
    }

    static func supported(group: Bool, major: Int) -> Bool { major >= (group ? 26 : 14) }

    func perform(path: String, dependencies: MessagesCommandDependencies, gate: MessagesWriteGuard.Gate) throws -> Output {
        try validate()
        guard let session = UUID(uuidString: sessionId),
              action == .status || global.dryRun || (global.execute && gate.willExecute) else {
            throw AppleError.validation("Use --dry-run to preview or --execute to request typing on or off.")
        }
        let deadline = WorkerDeadline.millisecondsFromNow(40_000)
        let baseline = try address.read(path, deadline)
        try baseline.authorize(gate)
        let chat = address.chatRowid, message = address.messageRowid
        func result(_ state: String, _ op: UUID? = nil, _ verification: String? = nil) -> Output {
            Output(chat_rowid: chat, message_rowid: message, session_id: session, operation_id: op,
                   state: state, dry_run: global.dryRun, verification: verification)
        }
        let root = try dependencies.messagesAutomationStateRoot()
        if action != .on {
            let conversation = try MessagesTypingRequest.conversation(chat: chat, message: message, fingerprint: baseline.fingerprint)
            let key = try MessagesTypingRequest.sessionDigest(session)
            let pending: UUID?
            do { pending = try AppleAutomationJournal.typingOperation(root: root, conversation: conversation, session: key) }
            catch { throw AppleError.upstream("Cannot read typing state. Check messages automation activity-status.") }
            if action == .status { return result(pending == nil ? "no-matching-operation" : "pending", pending) }
            guard let id = operationId.flatMap(UUID.init(uuidString:)), id == pending else {
                throw AppleError.validation("No matching pending typing operation.")
            }
            if global.dryRun { return result("would-request-stop", id) }
            do { try AppleAutomationJournal.requestTypingStop(root: root, conversation: conversation, session: key, operationID: id) }
            catch { throw AppleError.upstream("Stop not confirmed. Wait for the original typing command and inspect its result.") }
            return result("stop-submitted", id)
        }
        guard let seconds = duration, Self.supported(group: baseline.identity.chatStyle == 43,
            major: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) else {
            throw AppleError.validation("Typing is unavailable for this conversation on this macOS version.")
        }
        let payload = MessagesTypingRequest(chat: chat, message: message, fingerprint: baseline.fingerprint,
                                            session: session, seconds: seconds)
        if global.dryRun { return result("would-check-open-composer") }
        let driver = LiveMessagesReplyComposerAXDriver()
        let view: MessagesTypingAX
        do {
            view = try MessagesTypingAX.capture(text: baseline.text, driver: driver, deadline: deadline)
            try view.requireDraft("", driver: driver, deadline: deadline)
        } catch { throw AppleError.upstream("Open the exact chat and focus its empty message field. Check Accessibility access.") }
        let binding = try payload.binding()
        let outcome = try dependencies.launchObservedWorker(.init(stateRoot: root, deadline: deadline,
            resolveWithContext: { context in
                let target = try address.read(path, context.deadline, unique: true)
                try target.authorize(gate)
                guard target.fingerprint == payload.fingerprint else { throw AppleError.validation("Typing target changed.") }
                return binding
            }, preflight: { _, context in
                try view.recheck(driver, context.deadline)
                try view.requireDraft("", driver: driver, deadline: context.deadline)
                return .requiresMutation
            }, verify: { resolved, response, context in
                guard resolved.command == binding.command, response.category == .ack,
                      let detail = response.detail, let state = MessagesTypingLifetime.Result(rawValue: detail),
                      !context.isCancelled else { return nil }
                let current = try address.read(path, context.deadline)
                guard current.fingerprint == payload.fingerprint else { return nil }
                try view.recheck(driver, context.deadline)
                try view.requireDraft("", driver: driver, deadline: context.deadline)
                return state == .cleared ? "Observed one space and verified local cleanup." : "Stopped before inserting a space."
            }))
        switch outcome {
        case .observedState(let id, let verification): return result("finished", id, verification)
        case .requestNotSent, .spawnOrSetupFailedBeforeRequest:
            throw AppleError.upstream("Typing could not start. Check the exact visible message and automation status.")
        default:
            throw AppleError.upstream("Typing cleanup unverified. Inspect the draft and messages automation activity-status. Do not repeat the operation.")
        }
    }
}
