import ArgumentParser
import AppleKit
import Foundation

struct Reply: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reply",
        abstract: "Read or send exact threaded replies in Messages.",
        discussion: "To select a group conversation, use messages resolve-group. Read with the saved chat GUID, root message GUID and native part. Before a live group write, verify that exact thread in Messages. The group check compares two visible bubble texts with a stored root and existing reply. Messages may hide their GUIDs. Stop on ambiguity or a missing witness. Supply --witness-reply-guid and the full saved --expected-handle roster to execute that check.",
        subcommands: [ReplyRead.self, ReplySend.self]
    )
    @OptionGroup var global: GlobalOptions
    func run() throws {
        try runGuarded(tool: tool) {
            throw AppleError.validation("specify a reply subcommand: read, send")
        }
    }
}

struct ReplySend: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send",
        abstract: "Send text or one file to an exact thread in a direct or group iMessage chat.",
        discussion: """
        Eligible replies send by default. Use --dry-run to preview. Select the exact chat, message and part. A witness is a reply to that root and part. For witnessed DMs and groups supply chat and root GUIDs, part index, --witness-reply-guid and --expected-handle for each participant. A witness identifies a DM thread even if selection clears. Use messages resolve-group to recheck group GUID and roster.

        Test mode supports direct replies only. Live group replies require a witness. Root and witness texts must each contain 12–4096 UTF-8 bytes. Neither may contain all the other's bytes in order, even with gaps. Matching assumes Messages preserves text order. Competing matches block execution.

        Leave Messages and the chooser untouched until the command returns. Typing can overwrite drafts or change sent text. An attachment added during final focus checks can accompany text. Switching chats at Return can send another draft. Inspect unsent text after insertion errors.

        File replies require macOS 27.2.1 (build 26B131), Messages 1491.200.101.1.4 and an empty clipboard. The CLI never writes to the clipboard. Late copies may go undetected. The CLI checks the staged file and invokes Send Message at most once. Late input can redirect a reply or add a caption. If Messages hides filenames, only saved bytes can reveal substitution. Database drift or outgoing rows above the pre-chooser maximum block Send. Older edits, late commits or delayed sends can still cause duplicates.

        Success requires worker acknowledgment, independent empty composer verification, two matching reads of thread, part and payload, and a durable receipt. Files must match size and SHA-256. Competing sends block receipts. Native file acknowledgment remains unverified.

        Exit 69 can mean refusal or a saved reply without a receipt. A match cannot prove which invocation sent it. Never resend on uncertainty. Inspect the panel, messages reply read and messages automation status. Recovery preview changes nothing. Execution clears the pending operation but leaves private copies. Preserve them. Retained DM panels stay open with cleanup unverified. Closing an empty group panel after submission can discard a new draft.
        """
    )
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Local conversation ROWID from chat.ROWID.") var chatRowid: Int64?
    @Option(name: .long, help: "Conversation GUID from chat.guid.") var chatGuid: String?
    @Option(name: .long, help: "Local message ROWID from message.ROWID.") var messageRowid: Int64?
    @Option(name: .long, help: "Saved message GUID. For a witnessed reply, select the thread root.") var messageGuid: String?
    @Option(name: .long, help: "Native Messages part index. Required to send a reply.") var partIndex: Int?
    @Option(help: "Stored GUID of an existing child reply in the selected root thread. For witnessed replies, pass the root with --message-guid and its part with --part-index.") var witnessReplyGuid: String?
    @Option(help: "Saved participant phone or email. Repeat for every participant in a witnessed thread.") var expectedHandle: [String] = []
    @Option(name: .customLong("body"), help: "Reply text. Must be nonempty and no more than 2048 UTF-8 bytes. Mutually exclusive with --file.") var text: String?
    @Option(name: .customLong("file"), help: "One attachment to send to the selected thread. Sending requires an empty clipboard. Mutually exclusive with --body.") var file: String?

    func run() throws { try run(dependencies: .live) }
    func run(dependencies: MessagesCommandDependencies, deadline: WorkerDeadline = .millisecondsFromNow(30_000)) throws {
        try runReplySend(global: global, dependencies: dependencies, options: self, actionDeadline: deadline)
    }
}

private struct ReplyResolvedTarget {
    let target: ChatDB.ExactReplyTarget
    let selection: ReplySendOptions
    let message: ChatDB.ExactMessage
    var participants: [String] { target.participants }
    let text: String?
    let attachmentDraft: MessagesReplyAttachmentDraftEvidence?
    let highwater: Int64?
    let payload: MessagesReplySendRequest?
    let workerCommand: WorkerCommand?
    let binding: WorkerObservedTargetBinding?
    let relationshipDigest: String?
    let threadWitness: ReplyThreadWitness?
}

private struct ReplyPreview: Encodable {
    let action: String
    let experimental: Bool
    let executed: Bool
    let dry_run: Bool
    let target: ReplyTargetOutput
    let text: String?
    let text_utf8_bytes: Int?
    let attachment: ReplyAttachmentPreview?
    let note: String
}

private struct ReplyResult: Encodable {
    let action: String
    let experimental: Bool
    let executed: Bool
    let operation_id: UUID
    let observed_state: String
    let verification: String
    let verification_source: String
    let sent_message_rowid: Int64
    let sent_message_guid: String
    let parent_message_guid: String
    let parent_native_part: Int
    let observed_thread_originator: ReplyObservedOriginator
    let persisted_parent_matches_requested: Bool
    let reply_relationship: ReplyProofRelationship
    let target: ReplyTargetOutput
    let attachment: ReplyAttachmentResult?
}

private struct ReplyObservedOriginator: Encodable {
    let message_guid: String
    let native_part: Int
}

private enum ReplyProofRelationship: String, Encodable {
    case requestedTarget = "requested-target"
    case threadRoot = "thread-root"
}

private struct ReplyAttachmentPreview: Encodable {
    let path: String
    let basename: String
    let size: Int
}

private struct ReplyAttachmentResult: Encodable {
    let attachment_rowid: Int64
    let attachment_guid: String
    let attachment_filename: String
    let attachment_sha256: String
    let attachment_size: Int
    let copy_cleanup: String
    let copy_directory: String?
}

private struct ReplyTargetOutput: Encodable {
    let chat_rowid: Int64
    let chat_guid: String?
    let message_rowid: Int64
    let message_guid: String
    let native_part: Int
    let participant_handle: String?
    let participant_count: Int?
    let root_is_from_me: Bool
    let is_from_me: Bool
    let thread_root: ReplyThreadRootOutput
}

private struct ReplyThreadRootOutput: Encodable {
    let message_rowid: Int64
    let message_guid: String
    let native_part: Int
    let is_from_me: Bool
}

private struct ReplyThreadRelationshipBinding: Encodable {
    let selected_rowid: Int64
    let selected_guid: String
    let selected_native_part: Int
    let selected_part_guid: String?
    let selected_is_from_me: Bool
    let originator_guid: String?
    let originator_raw_part: String?
    let originator_native_part: Int?
    let root: ReplyThreadRootOutput
    let root_part_guid: String?
    let root_part: ChatDB.NestedReplyRootPart
}

private func replyThreadRootOutput(_ target: ChatDB.ExactReplyTarget) -> ReplyThreadRootOutput {
    let root = target.thread_root
    return ReplyThreadRootOutput(message_rowid: root.message_rowid, message_guid: root.message_guid,
                                 native_part: root.native_part, is_from_me: root.is_from_me)
}

func replyRelationshipDigest(_ target: ChatDB.ExactReplyTarget) throws -> String? {
    guard target.message_rowid != target.thread_root.message_rowid else { return nil }
    guard let rootPart = target.thread_root.nestedPart else { throw ReplyTargetDrift() }
    let evidence = ReplyThreadRelationshipBinding(
        selected_rowid: target.message_rowid, selected_guid: target.message_guid,
        selected_native_part: target.native_part, selected_part_guid: target.part_guid,
        selected_is_from_me: target.is_from_me,
        originator_guid: target.thread_originator.message_guid,
        originator_raw_part: target.thread_originator.raw_part,
        originator_native_part: target.thread_originator.native_part,
        root: replyThreadRootOutput(target), root_part_guid: target.thread_root.part_guid, root_part: rootPart)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(evidence)
    guard data.count <= 4096 else { throw AppleError.validation("reply thread relationship exceeds bounded evidence") }
    return try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: String(decoding: data, as: UTF8.self)).value
}

private struct ReplyObservedVerification {
    let relationship: ReplyProofRelationship
    let verification: String
    let proof: ChatDB.ExactReplyCorrespondence?
    let attachmentProof: ChatDB.ExactReplyAttachmentCorrespondence?
}

private final class ReplyObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var stoppedBeforeDispatch = false
    private var parentVerificationFailed = false
    private var postACKDeadline: WorkerDeadline?
    private var undispatchedCleanupFailure: String?
    private var resolvedTarget: ReplyResolvedTarget?
    private var preflightEvidence: (cleanState: MessagesReplyCleanStateToken, highwater: Int64)?
    private var observedVerification: ReplyObservedVerification?

    func recordResolved(_ target: ReplyResolvedTarget) {
        lock.withLock { resolvedTarget = target }
    }

    func resolved(matching command: WorkerCommand) throws -> ReplyResolvedTarget {
        try lock.withLock {
            guard let target = resolvedTarget, let workerCommand = target.workerCommand,
                  sameReplyWorkerCommand(workerCommand, command) else {
                throw WorkerProtocolError.malformedFrame
            }
            return target
        }
    }

    func recordPreflight(cleanState: MessagesReplyCleanStateToken, highwater: Int64) {
        lock.withLock { preflightEvidence = (cleanState, highwater) }
    }

    func preflight() throws -> (cleanState: MessagesReplyCleanStateToken, highwater: Int64) {
        try lock.withLock {
            guard let preflightEvidence else { throw WorkerProtocolError.malformedFrame }
            return preflightEvidence
        }
    }

    func verifyAfterWorkerACK(deadline: WorkerDeadline, _ verify: () throws -> String?) rethrows -> String? {
        lock.withLock { postACKDeadline = deadline }
        do { return try verify() }
        catch {
            lock.withLock { parentVerificationFailed = true }
            throw error
        }
    }

    func diagnosticDeadline(action: WorkerDeadline) -> WorkerDeadline {
        lock.withLock { (postACKDeadline ?? action).capped(millisecondsFromNow: 3_000) }
    }

    func hasParentVerificationEvidence() -> Bool {
        lock.withLock { parentVerificationFailed || observedVerification != nil }
    }

    func recordObserved(_ verification: ReplyObservedVerification) {
        lock.withLock { observedVerification = verification }
    }

    func target() -> ReplyResolvedTarget? { lock.withLock { resolvedTarget } }
    func recordStoppedBeforeDispatch() {
        lock.withLock { stoppedBeforeDispatch = true }
    }

    func dispatchWasRuledOut() -> Bool {
        lock.withLock { stoppedBeforeDispatch || preflightEvidence == nil }
    }

    func cleanupUndispatchedCopy(_ draft: MessagesReplyAttachmentDraftEvidence?, deadline: WorkerDeadline) {
        guard let draft else { return }
        do { try cleanupReplyAttachmentDraftIfPresent(draft, deadline: deadline) }
        catch { lock.withLock { undispatchedCleanupFailure = draft.directoryPath } }
    }

    func reportingCleanupFailure(_ error: Error, reason: String? = nil) -> Error {
        guard let directory = lock.withLock({ undispatchedCleanupFailure }) else { return error }
        let cause = reason ?? String(describing: error)
        return AppleError.upstream("\(cause). No request reached the reply worker. Private copy cleanup was incomplete. Inspect the staging directory: \(directory)")
    }

    func hasStartingCleanState() -> Bool { lock.withLock { preflightEvidence != nil } }
    func observed() -> ReplyObservedVerification? { lock.withLock { observedVerification } }
}

private struct ReplyTargetDrift: Error, CustomStringConvertible { let description = "target-drift" }
private struct ReplyAccessibilityDenied: Error, CustomStringConvertible {
    let description = "accessibility-not-trusted: enable Accessibility for apple or the host app shown by macOS in System Settings > Privacy & Security > Accessibility, then retry"
}

extension WorkerDeadline {
    var replyDatabaseSampleDeadline: WorkerDeadline { capped(millisecondsFromNow: 5_000) }
}

extension MessagesCommandDependencies {
    func withReplyDatabase<T>(book: AddressBook, deadline: WorkerDeadline,
                              isCancelled: @escaping () -> Bool = { false },
                              _ body: (inout ChatDB) throws -> T) throws -> T {
        guard !isCancelled() else { throw WorkerProtocolError.cancelled }
        let location = try replyDatabaseLocation(book)
        let remaining = deadline.replyDatabaseSampleDeadline.remainingNanoseconds
        guard remaining > 0 else { throw WorkerProtocolError.deadlineExpired }
        let limits = SQLiteReadTransaction.Limits(timeout: Double(remaining) / 1_000_000_000,
                                                  rows: 16_384, bytes: 64 << 20, valueBytes: 16 << 20)
        do {
            return try SQLiteReader.withBoundedReadTransaction(path: location.path, limits: limits,
                                                               isCancelled: isCancelled) { transaction in
                var db = ChatDB(replyRead: transaction, location: location, book: book)
                return try body(&db)
            }
        } catch SQLiteReadTransaction.Failure.deadline {
            throw WorkerProtocolError.deadlineExpired
        } catch SQLiteReadTransaction.Failure.cancelled {
            throw WorkerProtocolError.cancelled
        }
    }
}

private func runReplySend(global: GlobalOptions, dependencies: MessagesCommandDependencies, options: ReplySend, actionDeadline: WorkerDeadline) throws {
    try runGuarded(tool: tool) {
        func checkBudget() throws {
            guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
            guard !actionDeadline.expired else { throw WorkerProtocolError.deadlineExpired }
        }
        try checkBudget()
        let gate = try dependencies.resolveGate(global)
        if gate.willExecute && options.partIndex == nil {
            throw AppleError.validation("Sending a reply requires an explicit --part-index. Preview the target with --dry-run.")
        }
        try checkBudget()
        let input = try resolveReplyInput(text: options.text, file: options.file,
                                          home: FileManager.default.homeDirectoryForCurrentUser.path,
                                          executing: gate.willExecute)
        try checkBudget()
        let book = dependencies.loadAddressBook()
        let sandboxPrefix = gate.sandboxActive ? gate.sandboxPrefix : nil
        try checkBudget()
        let previewTarget = try dependencies.withReplyDatabase(book: book, deadline: actionDeadline.capped(millisecondsFromNow: 5_000), isCancelled: { Task.isCancelled }) { db in
            if gate.willExecute && input.text == nil { try db.requireExactReplySendSchema(includesFile: true) }
            return try resolveReplyTarget(db: &db, options: options, input: input, attachmentDraft: nil, highwater: nil,
                                          sandboxPrefix: sandboxPrefix, allowingGroupTarget: !gate.sandboxActive && (!gate.willExecute || options.witnessReplyGuid != nil),
                                          requiringDirectIMessage: gate.willExecute)
        }
        try validateReplySandbox(target: previewTarget, gate: gate)

        guard gate.willExecute else {
            let data = ReplyPreview(action: "messages-reply-send", experimental: false, executed: false, dry_run: true,
                                    target: outputTarget(previewTarget), text: input.text, text_utf8_bytes: input.text?.utf8.count,
                                    attachment: input.attachmentPreview,
                                    note: previewTarget.target.isGroup ? "Group preview only. This resolves the database target without establishing send eligibility. Use messages resolve-group to recheck the saved GUID and roster. Sending requires a verified native thread match."
                                        : "Dry run - direct reply target resolved. Send eligibility remains unverified. No UI worker launched and no automation journal state created.")
            try emitWrite(global, data, sandboxActive: gate.sandboxActive) {
                if previewTarget.target.isGroup {
                    return "[dry-run] resolved group reply to message \(previewTarget.target.message_rowid). Send eligibility remains unverified. A live group reply requires a verified thread witness and the saved roster."
                }
                return "[dry-run] resolved direct reply target for message \(previewTarget.target.message_rowid). Send eligibility remains unverified."
            }
            return
        }

        try checkBudget()
        if input.text == nil {
            do { try dependencies.requireReplyFileBuild() }
            catch {
                throw AppleError.upstream("reply-attachment-chooser-build-unverified: file replies require a verified macOS and Messages build. No request reached the reply worker.")
            }
            // Avoid staging a private copy when the clipboard already rules out a file reply.
            // The worker still checks independently at each native handoff.
            try checkBudget()
            do { try dependencies.requireEmptyReplyClipboard(actionDeadline) }
            catch {
                try checkBudget()
                throw AppleError.upstream("The CLI could not confirm an empty clipboard before staging. It left the clipboard untouched and did not dispatch a reply.")
            }
        }
        try checkBudget()
        let stateRoot = try dependencies.messagesAutomationStateRoot()
        let observation = ReplyObservation()
        func cleanupBeforeCompletedPreflight() {
            guard !observation.hasStartingCleanState() else { return }
            observation.cleanupUndispatchedCopy(observation.target()?.attachmentDraft, deadline: actionDeadline)
        }
        let outcome: WorkerObservedOutcome
        do {
            outcome = try dependencies.launchObservedWorker(WorkerObservedAction(
                stateRoot: stateRoot,
                deadline: actionDeadline,
                isCancelled: { Task.isCancelled },
                stoppedBeforeDispatch: {
                    observation.recordStoppedBeforeDispatch()
                    observation.cleanupUndispatchedCopy(observation.target()?.attachmentDraft, deadline: actionDeadline)
                },
                resolve: {
                    let attachmentDraft = try input.prepareAttachmentDraftIfNeeded(stateRoot: stateRoot, deadline: actionDeadline)
                    do {
                        let resolved = try dependencies.withReplyDatabase(book: book, deadline: actionDeadline, isCancelled: { Task.isCancelled }) { db in
                            let highwater = try db.exactReplyHighwater(chatRowid: previewTarget.target.chat_rowid, includesFile: input.text == nil)
                            return try resolveReplyTarget(db: &db, options: options, input: input, attachmentDraft: attachmentDraft,
                                                          highwater: highwater, sandboxPrefix: sandboxPrefix, allowingGroupTarget: previewTarget.target.isGroup)
                        }
                        guard sameReplyTargetIdentity(resolved, previewTarget) else { throw ReplyTargetDrift() }
                        try validateReplySandbox(target: resolved, gate: gate)
                        guard let binding = resolved.binding, let workerCommand = resolved.workerCommand else { throw WorkerProtocolError.malformedFrame }
                        observation.recordResolved(resolved)
                        return try WorkerResolvedAction(target: binding) { _ in workerCommand }
                    } catch {
                        observation.cleanupUndispatchedCopy(attachmentDraft, deadline: actionDeadline)
                        throw error
                    }
                },
                preflight: { resolved, context in
                    let original = try observation.resolved(matching: resolved.command)
                    let current = try dependencies.withReplyDatabase(book: book, deadline: context.deadline,
                                                                     isCancelled: { context.isCancelled }) { db in
                        try loadBoundReplyTarget(db: &db, expected: original, input: input, highwater: original.highwater)
                    }
                    guard let fresh = current else {
                        throw ReplyTargetDrift()
                    }
                    try validateReplySandbox(target: fresh, gate: gate)
                    try requireReplyAccessibility(dependencies.accessibilityDiagnostic())
                    guard let payload = original.payload else { throw WorkerProtocolError.malformedFrame }
                    let clean = try dependencies.captureReplyCleanState(payload.probeRequest(), context.deadline)
                    guard let initialHighwater = original.highwater else { throw WorkerProtocolError.malformedFrame }
                    let dispatchHighwater = try dependencies.withReplyDatabase(book: book, deadline: context.deadline,
                                                                              isCancelled: { context.isCancelled }) { db in
                        try db.exactReplyHighwater(chatRowid: original.target.chat_rowid, includesFile: input.text == nil)
                    }
                    observation.recordPreflight(cleanState: clean, highwater: max(initialHighwater, dispatchHighwater))
                    return .requiresMutation
                },
                verify: { resolved, response, context in
                    let original = try observation.resolved(matching: resolved.command)
                    guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
                    guard !context.deadline.expired else { throw WorkerProtocolError.deadlineExpired }
                    guard response.category == .ack, MessagesReplySendACKDetail.isVerified(response.detail),
                          original.target.isGroup || response.detail == MessagesReplySendACKDetail.alreadyRestoredVerified else {
                        return nil
                    }
                    let verificationContext = WorkerObservedContext(deadline: context.deadline.capped(millisecondsFromNow: 8_000),
                                                                    isCancelled: { context.isCancelled })
                    return try observation.verifyAfterWorkerACK(deadline: verificationContext.deadline) {
                        let preflight = try observation.preflight()
                        let highwater = preflight.highwater
                        func observe(additionalPolls: Int) throws -> PolledReplyProof {
                            try pollReplyProof(dependencies: dependencies, book: book, expected: original,
                                               highwater: highwater, input: input, attachmentDraft: original.attachmentDraft,
                                               context: verificationContext, additionalPolls: additionalPolls, requireSoleOutgoing: true)
                        }
                        let first = try observe(additionalPolls: 20)
                        guard first.status == "verified" else { return nil }
                        guard let payload = original.payload else { throw WorkerProtocolError.malformedFrame }
                        _ = try dependencies.verifyReplyCleanState(payload.probeRequest(), preflight.cleanState, verificationContext.deadline)
                        let proof = try observe(additionalPolls: 0)
                        guard !verificationContext.isCancelled, !verificationContext.deadline.expired,
                              proof.matchesVerifiedReceipt(first) else { return nil }
                        let verification = proof.relationship == .threadRoot
                            ? (input.text == nil
                                ? "observedState: UI clean state, database thread-root correspondence, and attachment content verified"
                                : "observedState: UI clean state and database thread-root correspondence verified")
                            : input.text == nil
                                ? "observedState: UI clean state, database reply correspondence, and attachment content verified"
                                : "observedState: UI clean state and database reply correspondence verified"
                        observation.recordObserved(ReplyObservedVerification(relationship: proof.relationship, verification: verification,
                                                                               proof: proof.textProof, attachmentProof: proof.attachmentProof))
                        return verification
                    }
                }
            ))
        } catch {
            cleanupBeforeCompletedPreflight()
            throw observation.reportingCleanupFailure(error)
        }

        let copyLocation = observation.target()?.attachmentDraft.map { " Private staging directory for this request: " + $0.directoryPath } ?? ""
        let uncertainGuidance = "The send may have occurred. Do not resend. Inspect the panel, the saved thread, recent outgoing messages and `messages automation status` before using `messages automation recover`. If you confirm an incorrect outgoing message and it is still eligible, use Undo Send in Messages. With Beeper’s imessage-cli installed, the equivalent is `imessage-cli undo-send OUTGOING_MESSAGE_GUID`. Replace the placeholder with the verified outgoing GUID. Never use the parent GUID or latest." + copyLocation
        let savedMatch = "Two local database samples showed one matching outgoing reply in the requested thread. The samples cannot identify which invocation sent it. They do not rule out copies elsewhere. Do not resend. Inspect the reply panel, recent outgoing messages and `messages automation status` before further automation." + copyLocation
        func savedReplyGuidance(allowFreshReads: Bool = true) -> String? {
            // The launcher can fail to record a receipt after independent UI and database verification.
            if observation.observed() != nil {
                return "Before verification stopped, two database samples showed one matching outgoing reply in the requested thread. Its current state was not rechecked. Do not resend. Inspect the saved thread, reply panel, recent outgoing messages and `messages automation status` before further automation." + copyLocation
            }
            guard allowFreshReads, let target = observation.target(), let preflight = try? observation.preflight() else { return nil }
            // Reconciliation uses only the time remaining after dispatch.
            let remaining = observation.diagnosticDeadline(action: actionDeadline)
            guard !remaining.expired, !Task.isCancelled else { return nil }
            let context = WorkerObservedContext(deadline: remaining,
                                                isCancelled: { Task.isCancelled })
            func sample() throws -> PolledReplyProof {
                try pollReplyProof(dependencies: dependencies, book: book, expected: target,
                                   highwater: preflight.highwater, input: input, attachmentDraft: target.attachmentDraft,
                                   context: context, additionalPolls: 0, requireSoleOutgoing: false)
            }
            guard let first = try? sample(), first.status == "verified",
                  let second = try? sample(), second.matchesVerifiedReceipt(first) else { return nil }
            return savedMatch
        }
        func interrupted(_ reason: String, allowFreshReads: Bool = true) -> Error {
            cleanupBeforeCompletedPreflight()
            let guidance = observation.dispatchWasRuledOut() ? "No request reached the reply worker." : (savedReplyGuidance(allowFreshReads: allowFreshReads) ?? uncertainGuidance)
            return observation.reportingCleanupFailure(AppleError.upstream("\(reason). \(guidance)"), reason: reason)
        }
        switch outcome {
        case .alreadyInDesiredState:
            throw WorkerProtocolError.malformedFrame
        case .observedState(let operationID, let verification):
            guard let target = observation.target(), let observed = observation.observed() else { throw WorkerProtocolError.malformedFrame }
            let textProof = observed.proof
            let attachmentProof = observed.attachmentProof
            guard let sentRowID = textProof?.message_rowid ?? attachmentProof?.message_rowid,
                  let sentGUID = textProof?.message_guid ?? attachmentProof?.message_guid,
                  let parentGUID = textProof?.parent_message_guid ?? attachmentProof?.parent_message_guid,
                  let parentPart = textProof?.parent_native_part ?? attachmentProof?.parent_native_part else {
                throw WorkerProtocolError.malformedFrame
            }
            // The launcher has durably resolved the operation before returning
            // observedState. Reclamation must never consume recovery evidence
            // from inside its still-uncommitted verification callback.
            var copyCleanupComplete = true
            do { try cleanupReplyAttachmentDraftIfPresent(target.attachmentDraft, deadline: actionDeadline) }
            catch { copyCleanupComplete = false }
            let data = ReplyResult(action: "messages-reply-send", experimental: false, executed: true,
                                   operation_id: operationID, observed_state: "observedState",
                                   verification: verification,
                                   verification_source: input.text == nil ? MessagesReplySendACKDetail.attachmentVerificationSource : MessagesReplySendACKDetail.verificationSource,
                                   sent_message_rowid: sentRowID, sent_message_guid: sentGUID,
                                   parent_message_guid: parentGUID, parent_native_part: parentPart,
                                   observed_thread_originator: ReplyObservedOriginator(message_guid: parentGUID, native_part: parentPart),
                                   persisted_parent_matches_requested: observed.relationship == .requestedTarget,
                                   reply_relationship: observed.relationship,
                                   target: outputTarget(target),
                                   attachment: attachmentProof.flatMap {
                                       replyAttachmentResult($0, copyCleanupComplete: copyCleanupComplete,
                                                             copyDirectory: target.attachmentDraft?.directoryPath)
                                   })
            try emitWrite(global, ExecutedWrite(data), sandboxActive: gate.sandboxActive) { verification }
        case .timedOut:
            throw interrupted("Messages reply automation timed out")
        case .cancelled:
            throw interrupted("Messages reply automation was cancelled", allowFreshReads: false)
        case .verificationFailed:
            throw AppleError.upstream("Messages reply automation could not verify completion. \(savedReplyGuidance() ?? uncertainGuidance)")
        case .requestNotSent(let value), .spawnOrSetupFailedBeforeRequest(let value):
            observation.cleanupUndispatchedCopy(observation.target()?.attachmentDraft, deadline: actionDeadline)
            let detail = uncheckedReplyDetail(value)
            throw observation.reportingCleanupFailure(replyStateError(detail + ". No request reached the reply worker."), reason: detail)
        case .protocolViolation("no-delivery-journal-unverified"):
            throw replyStateError("No request reached the reply worker. The automation journal state could not be confirmed. Preserve any private copy and inspect automation status before further action." + copyLocation)
        case .childRefusedOrFailed(let detail) where detail.hasPrefix("reply-post-chooser:"):
            let reason = String(detail.dropFirst("reply-post-chooser:".count))
            throw replyStateError(uncheckedReplyDetail(reason) + ". " + (savedReplyGuidance() ?? uncertainGuidance))
        case .childRefusedOrFailed(let detail) where detail.hasPrefix("reply-post-return:"):
            let reason = String(detail.dropFirst("reply-post-return:".count))
            throw replyStateError(uncheckedReplyDetail(reason) + ". " + (savedReplyGuidance() ?? uncertainGuidance))
        case .childRefusedOrFailed(let detail) where observation.hasParentVerificationEvidence():
            throw replyStateError(uncheckedReplyDetail(detail) + ". " + (savedReplyGuidance() ?? uncertainGuidance))
        case .childRefusedOrFailed(let detail) where detail.hasPrefix("reply-pre-return:") &&
                WorkerOperationResult.refused(detail).detail == detail:
            let reason = String(detail.dropFirst("reply-pre-return:".count))
            throw replyStateError(uncheckedReplyDetail(reason) + ". The worker received the request but did not attempt to send the reply. Inspect the reply panel, clipboard and automation status before further action. Do not repeat the command." + copyLocation)
        case .protocolViolation(let detail):
            let guidance = observation.dispatchWasRuledOut() ? "No request reached the reply worker." : (savedReplyGuidance() ?? uncertainGuidance)
            throw replyStateError(uncheckedReplyDetail(detail) + ". " + guidance)
        case .childRefusedOrFailed(let detail) where ["target-drift-verification", "target-drift-verification-window-mismatch",
                "target-drift-verification-relationship-count-changed"].contains(detail) ||
                detail.hasPrefix("reply-attachment-ownership-after-return-"):
            throw replyStateError(uncheckedReplyDetail(detail) + ". " + (savedReplyGuidance() ?? uncertainGuidance))
        case .childRefusedOrFailed(let value):
            let panel = (value.contains("composer-readiness") || value.contains("verification")) ? " Inspect the open reply panel before further automation." : ""
            let guidance = observation.dispatchWasRuledOut() ? "No request reached the reply worker." : (savedReplyGuidance() ?? uncertainGuidance)
            throw replyStateError(uncheckedReplyDetail(value) + "." + panel + " " + guidance)
        }
    }
}

private struct ReplyInput {
    let text: String?
    let source: PinnedReplyAttachmentSource?
    let attachmentPreview: ReplyAttachmentPreview?

    func prepareAttachmentDraftIfNeeded(stateRoot: String, deadline: WorkerDeadline) throws -> MessagesReplyAttachmentDraftEvidence? {
        guard let source else { return nil }
        let staging = deadline.capped(millisecondsFromNow: 10_000)
        func check() throws {
            guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
            try checkMessagesAXDeadline(staging)
        }
        try check()
        let scratch = try openReplyStagingDirectory(stateRoot: stateRoot, check: check)
        return try prepareReplyAttachmentDraftCopy(source: source, scratchRoot: scratch.path,
            deadline: staging, cleanupDeadline: deadline, stagingHandle: scratch.handle)
    }
}

private func resolveReplyInput(text: String?, file: String?, home: String, executing: Bool) throws -> ReplyInput {
    switch (text, file) {
    case (.some(let value), nil):
        try validateReplyText(value)
        return ReplyInput(text: value, source: nil, attachmentPreview: nil)
    case (nil, .some(let raw)):
        if executing {
            let source = try PinnedReplyAttachmentSource(rawPath: raw, home: home)
            return ReplyInput(text: nil, source: source, attachmentPreview: ReplyAttachmentPreview(
                path: source.path, basename: source.basename, size: source.size))
        }
        let resolved = try AttachmentSource.resolve(raw, home: home)
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let basename = URL(fileURLWithPath: resolved).lastPathComponent
        try validateReplyAttachmentDraftBasename(basename)
        return ReplyInput(text: nil, source: nil,
                          attachmentPreview: ReplyAttachmentPreview(path: resolved, basename: basename, size: size))
    default:
        throw AppleError.validation("pass exactly one of --body or --file")
    }
}

private func validateReplyText(_ text: String) throws {
    guard !text.isEmpty else { throw AppleError.validation("reply text must be nonempty") }
    guard text.utf8.count <= 2048 else { throw AppleError.validation("reply text must be at most 2048 UTF-8 bytes") }
    guard !text.unicodeScalars.contains("\u{FFFC}") else {
        throw AppleError.validation("reply text cannot contain an attachment marker (U+FFFC)")
    }
}

private protocol ReplyTargetOptions {
    var witnessReplyGuid: String? { get }
    var expectedHandle: [String] { get }
    var chatRowid: Int64? { get }
    var chatGuid: String? { get }
    var messageRowid: Int64? { get }
    var messageGuid: String? { get }
    var partIndex: Int? { get }
}

extension ReplySend: ReplyTargetOptions {}

func requireReplyPart(_ text: String?, _ span: NativeMessageParts.UTF16Range?) throws -> (String, NativeMessageParts.UTF16Range) {
    guard let text, let span else {
        throw AppleError.validation("The selected reply part has no extractable text. Choose a text part.")
    }
    return (text, span)
}

private func resolveReplyTarget(db: inout ChatDB, options: any ReplyTargetOptions, input: ReplyInput,
                                attachmentDraft: MessagesReplyAttachmentDraftEvidence?, highwater: Int64?,
                                sandboxPrefix: String?, allowingGroupTarget: Bool = false, requiringDirectIMessage: Bool = true) throws -> ReplyResolvedTarget {
    let (target, message) = try db.exactReplyTargetWithMessage(
        chat: try parseReplyChatSelector(rowid: options.chatRowid, guid: options.chatGuid),
        message: try parseReplyMessageSelector(rowid: options.messageRowid, guid: options.messageGuid),
        partIndex: options.partIndex, allowingNested: true, allowingGroupTarget: allowingGroupTarget,
        requiringDirectIMessage: requiringDirectIMessage)
    if let prefix = sandboxPrefix, !message.hasReplyTargetLabel(prefix) {
        throw AppleError.safetyViolation("sandboxed Messages reply target must be labeled \(prefix)")
    }
    var body = message.body ?? ""
    let relationshipDigest = try replyRelationshipDigest(target)
    let payload: MessagesReplySendRequest?
    let payloadData: Data?
    var witness: ReplyThreadWitness?
    if let child = options.witnessReplyGuid {
        guard (!target.isGroup || sandboxPrefix == nil), options.chatGuid != nil, options.messageGuid != nil,
              options.partIndex != nil, target.thread_root.message_rowid == target.message_rowid,
              let rootText = message.wholeWitnessRootText(part: target.native_part),
              options.expectedHandle.count == target.participants.count,
              target.participants.allSatisfy({ member in options.expectedHandle.filter { Send.isAllowlisted(member, among: [$0]) }.count == 1 }),
              options.expectedHandle.allSatisfy({ handle in target.participants.filter { Send.isAllowlisted(handle, among: [$0]) }.count == 1 })
        else { throw AppleError.validation("Witnessed replies require --chat-guid, a single-part thread root selected with --message-guid and --part-index, and the full --expected-handle roster.") }
        body = rootText
        guard target.part_guid == nil, try db.exactReplyHasNoAttachments(messageRowid: target.message_rowid) else {
            throw AppleError.validation("A witnessed reply requires a text root part without an attachment.")
        }
        let (childRowID, childText, childIsFromMe) = try db.replyThreadWitness(chatID: target.chat_rowid, rootGUID: target.message_guid,
                                                     part: target.native_part, childGUID: child)
        guard (12...4096).contains(childText.utf8.count), (12...4096).contains(body.utf8.count),
              !ReplyThreadWitness.couldDisplay(Data(body.utf8), in: Data(childText.utf8)),
              !ReplyThreadWitness.couldDisplay(Data(childText.utf8), in: Data(body.utf8)) else {
            throw AppleError.validation("The root and witness texts must each contain 12–4096 UTF-8 bytes. Neither may contain the other's bytes in order, even with gaps between those bytes.")
        }
        witness = ReplyThreadWitness(childRowID: childRowID, childGUID: child, childIsFromMe: childIsFromMe, childDigest: try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: childText).value,
                                    directChat: target.isGroup ? nil : true)
    } else if !options.expectedHandle.isEmpty {
        throw AppleError.validation("Pass --witness-reply-guid with the saved participant roster.")
    }
    if (!target.isGroup || witness != nil) && (input.text != nil || attachmentDraft != nil) {
        var directPartDigest: String?
        var directPartRange: NativeMessageParts.UTF16Range?
        if witness == nil {
            let (partText, span) = try requireReplyPart(message.textForActionPart(target.native_part),
                message.uniqueNativeActionPart(requested: target.native_part)?.utf16Ranges.first)
            if span != .init(location: 0, length: body.utf16.count) || !partText.utf8.elementsEqual(body.utf8) {
                directPartRange = span
                directPartDigest = try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: partText).value
            }
        }
        do {
            let built = try MessagesReplySendRequest(chatGUID: target.chat_guid ?? "",
                                                     messageGUID: target.message_guid,
                                                     nativePartIndex: target.native_part,
                                                     nativePartGUID: "p:\(target.native_part)/\(target.message_guid)",
                                                     expectedChatRowID: target.chat_rowid,
                                                     expectedMessageRowID: target.message_rowid,
                                                     highwater: highwater ?? max(target.message_rowid, witness?.childRowID ?? 0),
                                                     expectedParticipantHandles: target.participants,
                                                     expectedIsFromMe: target.is_from_me,
                                                     expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: body).value,
                                                     expectedBodyUTF8Length: body.utf8.count,
                                                     requiredBodyPrefix: TestMode.canonicalSandboxPrefix,
                                                     text: input.text,
                                                     attachmentDraft: attachmentDraft,
                                                     expectedThreadRelationshipSHA256: relationshipDigest,
                                                     explicitPart: options.partIndex != nil,
                                                     expectedAttachmentGUID: target.part_guid, directPartDigest: directPartDigest,
                                                     directPartRange: directPartRange, sandboxPrefix: sandboxPrefix, threadWitness: witness)
            payload = built
            payloadData = try built.workerPayloadData()
        } catch is MessagesReplySendRequest.PayloadTooLarge {
            let advice = input.text == nil ? "The required file evidence does not fit." : "Try a shorter reply."
            let rosterAdvice = target.isGroup ? " Keep the complete roster." : ""
            throw AppleError.validation("The encoded reply exceeds 4,096 bytes including the target, roster and content. \(advice)\(rosterAdvice)")
        } catch {
            throw AppleError.validation("The target or content is unsupported for this reply.")
        }
    } else {
        payload = nil
        payloadData = nil
    }
    let contentEvidence = input.text.map { "text-bytes:\($0.utf8.count)" } ?? "attachment:\(attachmentDraft?.copySHA256 ?? input.attachmentPreview?.path ?? "pending")"
    let relationshipEvidence = relationshipDigest.map { "|thread:\($0)" } ?? ""
    let rawTarget = "chat:\(target.chat_rowid):\(target.chat_guid ?? "")|message:\(target.message_rowid):\(target.message_guid)|part:\(target.native_part)|\(contentEvidence)\(relationshipEvidence)"
    let binding: WorkerObservedTargetBinding?
    if let payloadData {
        binding = try WorkerObservedTargetBinding(
            operationType: .replySend,
            conversationDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "chat:\(target.chat_rowid):\(target.chat_guid ?? "")"),
            messageDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "message:\(target.message_rowid):\(target.message_guid)"),
            partDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "part:\(target.native_part)"),
            minimumEvidence: .init(targetHash: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: rawTarget),
                                   targetLength: payloadData.count))
    } else {
        binding = nil
    }
    return ReplyResolvedTarget(target: target, selection: ReplySendOptions(options), message: message, text: input.text,
                               attachmentDraft: attachmentDraft, highwater: highwater, payload: payload,
                               workerCommand: try payloadData.map { try WorkerCommand(name: "messages.reply.send", payload: $0) },
                               binding: binding, relationshipDigest: relationshipDigest, threadWitness: witness)
}

private func sameReplyTargetIdentity(_ fresh: ReplyResolvedTarget, _ expected: ReplyResolvedTarget) -> Bool {
    fresh.target.matchesConversation(expected.target) &&
        fresh.target.message_rowid == expected.target.message_rowid &&
        byteEqual(fresh.target.message_guid, expected.target.message_guid) &&
        fresh.target.native_part == expected.target.native_part &&
        byteEqual(fresh.target.part_guid, expected.target.part_guid) &&
        fresh.message.uniqueNativeActionPart(requested: fresh.target.native_part)?.utf16Ranges ==
            expected.message.uniqueNativeActionPart(requested: expected.target.native_part)?.utf16Ranges &&
        byteEqual(fresh.message.textForActionPart(fresh.target.native_part),
                  expected.message.textForActionPart(expected.target.native_part)) &&
        fresh.target.is_from_me == expected.target.is_from_me &&
        fresh.target.isGroup == expected.target.isGroup &&
        fresh.threadWitness?.directChat == expected.threadWitness?.directChat &&
        fresh.threadWitness?.childRowID == expected.threadWitness?.childRowID &&
        fresh.threadWitness?.childIsFromMe == expected.threadWitness?.childIsFromMe &&
        byteEqual(fresh.threadWitness?.childGUID, expected.threadWitness?.childGUID) &&
        byteEqual(fresh.threadWitness?.childDigest, expected.threadWitness?.childDigest) &&
        byteEqual(fresh.relationshipDigest, expected.relationshipDigest) &&
        byteEqual(fresh.message.body, expected.message.body)
}

private func loadBoundReplyTarget(db: inout ChatDB, expected: ReplyResolvedTarget, input: ReplyInput, highwater: Int64?) throws -> ReplyResolvedTarget? {
    let fresh = try resolveReplyTarget(db: &db, options: expected.selection, input: input,
                                       attachmentDraft: expected.attachmentDraft, highwater: highwater,
                                       sandboxPrefix: expected.payload?.sandboxPrefix, allowingGroupTarget: expected.target.isGroup)
    guard sameReplyTargetIdentity(fresh, expected) else { return nil }
    if fresh.threadWitness == nil {
        guard fresh.target.part_guid == nil,
              try db.exactReplyHasNoAttachments(messageRowid: fresh.target.message_rowid) else { return nil }
    }
    if let lhs = fresh.workerCommand, let rhs = expected.workerCommand {
        guard sameReplyWorkerCommand(lhs, rhs) else { return nil }
    } else if fresh.workerCommand != nil || expected.workerCommand != nil {
        return nil
    }
    return fresh
}

private struct ReplySendOptions: ReplyTargetOptions {
    let witnessReplyGuid: String?
    let expectedHandle: [String]
    let chatRowid: Int64?
    let chatGuid: String?
    let messageRowid: Int64?
    let messageGuid: String?
    let partIndex: Int?
    init(_ options: any ReplyTargetOptions) {
        witnessReplyGuid = options.witnessReplyGuid
        expectedHandle = options.expectedHandle
        chatRowid = options.chatRowid
        chatGuid = options.chatGuid
        messageRowid = options.messageRowid
        messageGuid = options.messageGuid
        partIndex = options.partIndex
    }
}

private func parseReplyChatSelector(rowid: Int64?, guid: String?) throws -> ChatDB.ExactChatSelector {
    switch (rowid, guid) {
    case (.some(let rowid), nil): return .rowid(rowid)
    case (nil, .some(let guid)): return .guid(guid)
    default: throw AppleError.validation("pass exactly one of --chat-rowid or --chat-guid")
    }
}

private func parseReplyMessageSelector(rowid: Int64?, guid: String?) throws -> ChatDB.ExactMessageSelector {
    switch (rowid, guid) {
    case (.some(let rowid), nil): return .rowid(rowid)
    case (nil, .some(let guid)): return .guid(guid)
    default: throw AppleError.validation("pass exactly one of --message-rowid or --message-guid")
    }
}

private func validateReplySandbox(target: ReplyResolvedTarget, gate: MessagesWriteGuard.Gate) throws {
    guard gate.sandboxActive else { return }
    let prefix = gate.sandboxPrefix
    if let text = target.text {
        guard text.utf8.starts(with: prefix.utf8) else {
            throw AppleError.safetyViolation("sandboxed Messages reply text must start with \(prefix)")
        }
    }
    guard target.participants.count == 1, let participant = target.participants.first else {
        throw AppleError.safetyViolation("sandboxed Messages reply requires one direct recipient")
    }
    guard Send.isAllowlisted(participant, among: gate.allowedRecipients) else {
        throw AppleError.safetyViolation("recipient not allowed by APPLE_TEST_RECIPIENTS: \(participant)")
    }
}

private func requireReplyAccessibility(_ diagnostic: Permissions.AccessibilityPreflight) throws {
    guard diagnostic.trusted else { throw ReplyAccessibilityDenied() }
}

private struct PolledReplyProof {
    let relationship: ReplyProofRelationship
    let status: String
    let textProof: ChatDB.ExactReplyCorrespondence?
    let attachmentProof: ChatDB.ExactReplyAttachmentCorrespondence?

    func matchesVerifiedReceipt(_ first: Self) -> Bool {
        // Each sample verifies the expected payload and parent independently. The
        // receipt must also identify exactly the same message and attachment.
        guard status == "verified", relationship == first.relationship,
              textProof == first.textProof, attachmentProof == first.attachmentProof else { return false }
        return byteEqual(textProof?.message_guid ?? attachmentProof?.message_guid,
                         first.textProof?.message_guid ?? first.attachmentProof?.message_guid)
            && byteEqual(attachmentProof?.attachment_guid, first.attachmentProof?.attachment_guid)
            && byteEqual(attachmentProof?.attachment_filename, first.attachmentProof?.attachment_filename)
    }

    func hasUniqueDestination(in db: ChatDB, chatRowid: Int64, expectedText: String?) throws -> Bool {
        guard let rowid = textProof?.message_rowid ?? attachmentProof?.message_rowid,
              let guid = textProof?.message_guid ?? attachmentProof?.message_guid else { return false }
        guard try db.exactReplyResultBelongsToChat(messageRowid: rowid, guid: guid, chatRowid: chatRowid) else { return false }
        if textProof != nil {
            guard let expectedText else { return false }
            return try db.exactReplyHasNoAttachments(messageRowid: rowid, expectedText: expectedText)
        }
        return true
    }
}

private func pollReplyProof(dependencies: MessagesCommandDependencies, book: AddressBook,
                            expected: ReplyResolvedTarget, highwater: Int64,
                            input: ReplyInput, attachmentDraft: MessagesReplyAttachmentDraftEvidence?,
                            context: WorkerObservedContext, additionalPolls: Int,
                            requireSoleOutgoing: Bool) throws -> PolledReplyProof {
    var last = PolledReplyProof(relationship: .requestedTarget, status: "waiting", textProof: nil, attachmentProof: nil)
    for attempt in 0...additionalPolls {
        guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
        guard !context.deadline.expired else { throw WorkerProtocolError.deadlineExpired }
        let sampleDeadline = context.deadline.replyDatabaseSampleDeadline
        func checkSample() throws {
            guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
            guard !sampleDeadline.expired else { throw WorkerProtocolError.deadlineExpired }
        }
        last = try dependencies.withReplyDatabase(book: book, deadline: sampleDeadline,
                                                  isCancelled: { context.isCancelled }) { db in
            guard try loadBoundReplyTarget(db: &db, expected: expected, input: input, highwater: expected.highwater) != nil else {
                throw ReplyTargetDrift()
            }
            let target = expected.target
            let scan = try db.exactReplyRows(chatRowid: target.chat_rowid, afterHighwater: highwater)
            let proofResult: PolledReplyProof
            let nested = target.message_rowid != target.thread_root.message_rowid
            let relationship: ReplyProofRelationship = nested ? .threadRoot : .requestedTarget
            if let expectedText = input.text {
                let proof = try nested
                    ? ChatDB.judgeExactReplyThreadRootCorrespondence(scan: scan, target: target, expectedText: expectedText)
                    : ChatDB.judgeExactReplyCorrespondence(scan: scan, target: target, expectedText: expectedText)
                proofResult = PolledReplyProof(relationship: relationship, status: proof.status, textProof: proof, attachmentProof: nil)
            } else if let attachmentDraft {
                let proof = try nested
                    ? db.exactReplyThreadRootAttachmentCorrespondence(scan: scan, target: target,
                        expectedAttachmentSHA256: attachmentDraft.copySHA256,
                        expectedAttachmentSize: attachmentDraft.copySize, checkpoint: checkSample)
                    : db.exactReplyAttachmentCorrespondence(scan: scan, target: target,
                        expectedAttachmentSHA256: attachmentDraft.copySHA256,
                        expectedAttachmentSize: attachmentDraft.copySize, checkpoint: checkSample)
                proofResult = PolledReplyProof(relationship: relationship, status: proof.status, textProof: nil, attachmentProof: proof)
            } else { throw WorkerProtocolError.malformedFrame }
            if proofResult.status == "verified" {
                let uncertain = PolledReplyProof(relationship: proofResult.relationship, status: "uncertain", textProof: nil, attachmentProof: nil)
                guard try proofResult.hasUniqueDestination(in: db, chatRowid: target.chat_rowid, expectedText: input.text) else { return uncertain }
                if requireSoleOutgoing {
                    guard let rowid = proofResult.textProof?.message_rowid ?? proofResult.attachmentProof?.message_rowid,
                          try db.isSoleFreshOutgoingReply(rowid, after: highwater) else { return uncertain }
                }
            }
            return proofResult
        }
        if last.status != "waiting" { return last }
        guard attempt < additionalPolls else { return last }
        let remaining = context.deadline.remainingNanoseconds
        if remaining == 0 { throw WorkerProtocolError.deadlineExpired }
        Thread.sleep(forTimeInterval: Double(min(250_000_000, remaining)) / 1_000_000_000)
    }
    return last
}

private func cleanupReplyAttachmentDraftIfPresent(_ draft: MessagesReplyAttachmentDraftEvidence?, deadline: WorkerDeadline) throws {
    guard let draft else { return }
    guard !deadline.expired else { throw WorkerProtocolError.deadlineExpired }
    _ = try removeReplyAttachmentDraftCopyIfOwned(draft, deadline: deadline.capped(millisecondsFromNow: 5_000))
}

private func replyAttachmentResult(_ proof: ChatDB.ExactReplyAttachmentCorrespondence,
                                    copyCleanupComplete: Bool, copyDirectory: String?) -> ReplyAttachmentResult? {
    guard let rowid = proof.attachment_rowid,
          let guid = proof.attachment_guid,
          let filename = proof.attachment_filename,
          let sha256 = proof.attachment_sha256,
          let size = proof.attachment_size else { return nil }
    return ReplyAttachmentResult(attachment_rowid: rowid, attachment_guid: guid,
                                 attachment_filename: filename, attachment_sha256: sha256,
                                 attachment_size: size,
                                 copy_cleanup: copyCleanupComplete ? "complete" : "incomplete",
                                 copy_directory: copyCleanupComplete ? nil : copyDirectory)
}


private func sameReplyWorkerCommand(_ lhs: WorkerCommand, _ rhs: WorkerCommand) -> Bool {
    lhs.name == rhs.name && lhs.payload == rhs.payload
}

private func outputTarget(_ resolved: ReplyResolvedTarget) -> ReplyTargetOutput {
    ReplyTargetOutput(chat_rowid: resolved.target.chat_rowid,
                      chat_guid: resolved.target.chat_guid,
                      message_rowid: resolved.target.message_rowid,
                      message_guid: resolved.target.message_guid,
                      native_part: resolved.target.native_part,
                      participant_handle: resolved.target.isGroup ? nil : resolved.participants.first,
                      participant_count: resolved.target.isGroup ? resolved.participants.count : nil,
                      root_is_from_me: resolved.target.root_is_from_me,
                      is_from_me: resolved.target.is_from_me,
                      thread_root: replyThreadRootOutput(resolved.target))
}

// An obsolete stage label is never evidence of an identifiable unsent file.
private func uncheckedReplyDetail(_ detail: String) -> String {
    if detail.hasPrefix("reply-direct-file-staged-for-operator") || detail.hasPrefix("reply-group-file-staged-for-operator") {
        return "Reply file staging could not be verified"
    }
    return detail
}

private func replyStateError(_ detail: String) -> Error {
    if detail.hasPrefix("accessibility-not-trusted") { return AppleError.permissionDenied(detail) }
    return AppleError.upstream(detail)
}

private func byteEqual(_ lhs: String?, _ rhs: String?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case (.some(let lhs), .some(let rhs)): return lhs.utf8.elementsEqual(rhs.utf8)
    default: return false
    }
}
