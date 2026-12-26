import ArgumentParser
import AppleKit
import Foundation

/// Published separately so recipient discovery never has access to a send operation.
struct MessagesPreviewCreation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "preview-creation",
        abstract: "Preview the recipients and first message for an iMessage DM or group. Never sends.",
        discussion: """
        Creating a conversation requires an initial send. This command only previews it.
        It refuses --execute alone. With both flags, --dry-run takes precedence.
        Check every address. For ambiguous Contacts matches, repeat the preview with explicit addresses.
        A group roster cannot identify a unique existing chat. Use messages resolve-group for that.
        """)
    @OptionGroup var input: MessagesCreationInput

    func run() throws {
        try run(databasePath: ChatDB.defaultPath(), loadContacts: MessagesCreationInput.loadRawContacts)
    }

    func run(databasePath: String,
             loadContacts: @escaping (WorkerObservedContext) throws -> [MessagesConversationRawContacts.Record],
             resolveGate: (GlobalOptions) throws -> MessagesWriteGuard.Gate = MessagesCommandDependencies.live.resolveGate) throws {
        try runGuarded(tool: tool) {
            var options = input.global
            guard !options.execute || options.dryRun else {
                throw AppleError.validation("preview-creation does not send messages. Omit --execute.")
            }
            options.dryRun = true
            try input.emitPreview(gate: resolveGate(options), databasePath: databasePath,
                                  deadline: .millisecondsFromNow(60_000), loadContacts: loadContacts)
        }
    }
}

struct MessagesCreationInput: ParsableArguments {
    @OptionGroup var global: GlobalOptions
    @Option(name: .customLong("recipient"), help: "International number with +, email, or contact name. Repeat for each participant.")
    var recipients: [String] = []
    @Option(name: .long, help: "Proposed first message (1–2,048 UTF-8 bytes).")
    var message: String
    @Option(name: .long, help: "Explicit service: imessage. No SMS fallback.") var service: String

    func emitPreview(gate: MessagesWriteGuard.Gate, databasePath: String, deadline: WorkerDeadline,
                     isCancelled: @escaping () -> Bool = { false },
                     loadContacts: @escaping (WorkerObservedContext) throws -> [MessagesConversationRawContacts.Record]) throws {
        guard !gate.willExecute else { throw AppleError.validation("A read-only preview is required.") }
        do {
            let context = WorkerObservedContext(deadline: deadline, isCancelled: isCancelled)
            let result = try MessagesConversationPlan.build(inputs: recipients, message: message,
                service: service, gate: gate, deadline: deadline, isCancelled: isCancelled,
                loadContacts: { try loadContacts(context) })
            switch result {
            case .unresolved(let values): try emitUnresolved(values, gate: gate)
            case .ready(let plan):
                let preview = try MessagesConversationPreview.read(databasePath: databasePath, plan: plan,
                    deadline: deadline, isCancelled: isCancelled)
                try emitWrite(global, PreviewOutput(preview: preview), sandboxActive: gate.sandboxActive) {
                    Self.previewText(preview)
                }
            }
        } catch { throw Self.planningError(error) }
    }

    static func loadRawContacts(_ context: WorkerObservedContext) throws -> [MessagesConversationRawContacts.Record] {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AddressBook", isDirectory: true).path
        let paths = try MessagesConversationContactSources.discover(addressBookRoot: root,
            deadline: context.deadline, isCancelled: { context.isCancelled })
        return try MessagesConversationRawContacts.read(paths: paths, deadline: context.deadline,
                                                        isCancelled: { context.isCancelled })
    }

    static func planningError(_ error: any Error) -> AppleError {
        switch MessagesConversationExecution.ValidationFailure.classify(error) {
        case .sandboxViolation:
            return .safetyViolation("sandboxed creation requires labeled text and one allowed recipient", sandbox: true)
        case .invalidInput:
            return .validation("creation requires 1–32 distinct valid recipients, nonblank text within 2,048 UTF-8 bytes, and --service imessage")
        case .unsupportedRoute:
            return .validation("Use plain text and a unique DM or new group with exact contact names or international phone numbers. Check addresses with preview-creation.")
        case .existingGroup:
            return .validation("This group already exists. Use messages resolve-group and select the intended conversation.")
        case .invalidPayload:
            return .validation("creation request is invalid or exceeds the combined 4,096-byte encoded payload limit; shorten the message or reduce recipient data")
        case nil:
            return .upstream("conversation preview could not be read and verified within its limits")
        }
    }

    private static func previewText(_ preview: MessagesConversationPreview.Payload) -> String {
        var lines = ["[dry-run] Initial iMessage send required.",
            "Service: \(preview.service)",
            "Recipients: " + preview.recipients.map { String(reflecting: $0) }.joined(separator: ", "),
            "Initial text: " + String(reflecting: preview.initial_message),
            "Existing DM: \(preview.existing_dm.status)"]
        if let rowid = preview.existing_dm.chat_rowid, let guid = preview.existing_dm.chat_guid {
            lines.append("Conversation ROWID: \(rowid); GUID: " + String(reflecting: guid))
        }
        lines.append("Preview only. No message was sent and no conversation was created.")
        return lines.joined(separator: "\n")
    }

    func emitUnresolved(_ values: [MessagesConversationPlan.UnresolvedRecipient], gate: MessagesWriteGuard.Gate) throws {
        let payload = UnresolvedOutput(
            action: gate.willExecute ? "messages-conversations-create" : "messages-preview-creation",
            dry_run: !gate.willExecute, unresolved_recipients: values.map(Unresolved.init))
        try emitWrite(global, payload, sandboxActive: gate.sandboxActive) {
            payload.unresolved_recipients.map { value in
                "Recipient \(value.index + 1): \(value.reason). " + value.candidates.map(\.address).joined(separator: ", ")
            }.joined(separator: "\n") + "\nNo send. Re-run with explicit recipient addresses."
        }
    }

    private struct PreviewOutput: Encodable {
        let action = "messages-preview-creation"
        let execution_available = false
        let executed = false
        let dry_run = true
        let preview: MessagesConversationPreview.Payload
    }
    private struct UnresolvedOutput: Encodable {
        let action: String
        let execution_available = false
        let executed = false
        let dry_run: Bool
        let unresolved_recipients: [Unresolved]
    }
    private struct Unresolved: Encodable {
        struct Candidate: Encodable {
            let address: String
            let display_name: String?
            let score: Double
        }
        let index: Int
        let reason: String
        let candidates: [Candidate]
        init(_ value: MessagesConversationPlan.UnresolvedRecipient) {
            index = value.index
            switch value.reason {
            case .notFound: reason = "not_found"; candidates = []
            case .ambiguous(let matches):
                reason = "ambiguous"
                candidates = matches.map { Candidate(address: $0.address.canonical, display_name: $0.displayName, score: $0.score) }
            }
        }
    }
}

struct MessagesConversationCreate: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create-conversation",
        abstract: "Start an iMessage DM or group by sending one message. Requires --execute to send.",
        discussion: """
        Preview with --dry-run. Check the addresses and use --execute to send. Repeat --recipient
        for a group. Execution requires full international phone numbers or exact contact names that resolve
        to them. An existing unique DM may be reused. Use resolve-group for existing groups.
        Open Messages in front with one empty message field and grant Accessibility access.
        Leave Messages alone during the command. Messages can
        change the recipients or service after the last check. A failure may leave a draft or
        a sent message. Do not resend. Check the saved conversation and automation status.
        If you confirm the wrong message was sent, use Undo Send in Messages if still eligible.
        Check data.executed even when ok is true. A preview or unresolved recipient list
        returns executed=false without sending. Only executed=true identifies a verified
        saved message and chat. It cannot establish delivery or who created the chat.
        """)
    @OptionGroup var input: MessagesCreationInput
    var global: GlobalOptions { input.global }
    var message: String { input.message }

    func run() throws {
        try run(dependencies: .live, databasePath: ChatDB.defaultPath(), loadContacts: MessagesCreationInput.loadRawContacts)
    }

    func run(dependencies: MessagesCommandDependencies, databasePath: String,
             loadContacts: @escaping (WorkerObservedContext) throws -> [MessagesConversationRawContacts.Record],
             isCancelled: @escaping () -> Bool = { false }) throws {
        try runGuarded(tool: tool) {
            let gate = try dependencies.resolveGate(global)
            let deadline = WorkerDeadline.millisecondsFromNow(60_000)
            guard gate.willExecute else {
                try input.emitPreview(gate: gate, databasePath: databasePath, deadline: deadline,
                                      isCancelled: isCancelled, loadContacts: loadContacts)
                return
            }
            guard global.execute else {
                throw AppleError.validation("Preview with --dry-run or pass --execute to send the initial iMessage.")
            }
            // No authoritative contact or database read happens before the
            // launcher's lease and pending-operation gate call resolveWithContext.
            let stateRoot = try dependencies.messagesAutomationStateRoot()
            let session = MessagesConversationExecution(inputs: input.recipients, message: message, service: input.service,
                gate: gate, databasePath: databasePath, stateRoot: stateRoot,
                deadline: deadline, isCancelled: isCancelled, loadContacts: loadContacts)
            let outcome: WorkerObservedOutcome
            do { outcome = try dependencies.launchObservedWorker(session.action()) }
            catch {
                // Unknown launcher failures cannot establish whether a send occurred.
                throw AppleError.upstream(Self.uncertainMessage)
            }
            if !session.unresolvedRecipients.isEmpty {
                guard case .requestNotSent = outcome else { throw AppleError.upstream(Self.uncertainMessage) }
                // The session cannot bind or launch a mutation for this result.
                try input.emitUnresolved(session.unresolvedRecipients, gate: gate)
                return
            }
            switch outcome {
            case .observedState(let operationID, let verification):
                guard let evidence = session.verifiedEvidence else {
                    throw AppleError.upstream(Self.uncertainMessage)
                }
                try emitWrite(global, SuccessOutput(evidence: evidence, operationID: operationID, verification: verification),
                              sandboxActive: gate.sandboxActive) {
                    "Observed sent message \(evidence.messageRowid) in conversation \(evidence.conversation.rowid). Creation attribution is unproven."
                }
            case .requestNotSent, .spawnOrSetupFailedBeforeRequest:
                if let failure = session.validationFailure { throw MessagesCreationInput.planningError(failure) }
                throw AppleError.upstream("Initial send was not handed off. Check recipient inputs and messages automation status before retrying.")
            case .alreadyInDesiredState, .timedOut, .cancelled, .verificationFailed,
                 .childRefusedOrFailed, .protocolViolation:
                throw AppleError.upstream(Self.uncertainMessage)
            }
        }
    }

    private static let uncertainMessage = "Initial send was not verified. Do not resend. "
        + "Check recent outgoing messages, recipients, service, text and 'apple messages automation status'. "
        + "If you confirm an incorrect outgoing message, use Undo Send in Messages immediately if still eligible. "
        + "Check the exact message first. Recovery does not undo a send."

    private struct SuccessOutput: Encodable {
        let action = "messages-conversations-create"
        let executed = true
        let dry_run = false
        let chat_rowid: Int64
        let chat_guid: String
        let message_rowid: Int64
        let message_guid: String
        let conversation_observation: String
        let creation_attribution: String
        let operation_id: UUID
        let verification: String

        init(evidence: MessagesConversationVerification.Evidence, operationID: UUID, verification: String) {
            chat_rowid = evidence.conversation.rowid; chat_guid = evidence.conversation.guid
            message_rowid = evidence.messageRowid; message_guid = evidence.messageGUID
            conversation_observation = evidence.observation.rawValue
            creation_attribution = evidence.creationAttribution; operation_id = operationID
            self.verification = verification
        }
    }
}
