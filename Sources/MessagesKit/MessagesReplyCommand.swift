import ArgumentParser
import AppleKit
import Foundation

struct Reply: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reply",
        abstract: "Read a specific message thread or send a reply.",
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
    static let configuration = CommandConfiguration(commandName: "send",
                                                    abstract: "Send a direct reply or preview a group reply to an exact message.")
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Local conversation ROWID from chat.ROWID.") var chatRowid: Int64?
    @Option(name: .long, help: "Conversation GUID from chat.guid.") var chatGuid: String?
    @Option(name: .long, help: "Local message ROWID from message.ROWID.") var messageRowid: Int64?
    @Option(name: .long, help: "Message GUID from message.guid.") var messageGuid: String?
    @Option(name: .long, help: "Native Messages part index to reply to.") var partIndex: Int?
    @Option(name: .customLong("body"), help: "Reply text. Must be nonempty and no more than 2048 UTF-8 bytes. Mutually exclusive with --file.") var text: String?
    @Option(name: .customLong("file"), help: "Single attachment file to send as the reply. Mutually exclusive with --body.") var file: String?
    @Flag(name: .customLong("experimental-ui-handoff"), help: "Allow the bounded Messages UI handoff required to send the reply.")
    var experimentalUIHandoff = false

    func run() throws { try run(dependencies: .live) }
    func run(dependencies: MessagesCommandDependencies) throws {
        try runReplySend(global: global, dependencies: dependencies, options: self)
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
}

private func replyThreadRootOutput(_ target: ChatDB.ExactReplyTarget) -> ReplyThreadRootOutput {
    let root = target.thread_root
    return ReplyThreadRootOutput(message_rowid: root.message_rowid, message_guid: root.message_guid,
                                 native_part: root.native_part, is_from_me: root.is_from_me)
}

func replyRelationshipDigest(_ target: ChatDB.ExactReplyTarget) throws -> String? {
    guard target.message_rowid != target.thread_root.message_rowid else { return nil }
    let evidence = ReplyThreadRelationshipBinding(
        selected_rowid: target.message_rowid, selected_guid: target.message_guid,
        selected_native_part: target.native_part, selected_part_guid: target.part_guid,
        selected_is_from_me: target.is_from_me,
        originator_guid: target.thread_originator.message_guid,
        originator_raw_part: target.thread_originator.raw_part,
        originator_native_part: target.thread_originator.native_part,
        root: replyThreadRootOutput(target), root_part_guid: target.thread_root.part_guid)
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

    func recordObserved(_ verification: ReplyObservedVerification) {
        lock.withLock { observedVerification = verification }
    }

    func target() -> ReplyResolvedTarget? { lock.withLock { resolvedTarget } }
    func hasStartingCleanState() -> Bool { lock.withLock { preflightEvidence != nil } }
    func observed() -> ReplyObservedVerification? { lock.withLock { observedVerification } }
}

private struct ReplyTargetDrift: Error, CustomStringConvertible { let description = "target-drift" }
private struct ReplyAccessibilityDenied: Error, CustomStringConvertible {
    let description = "accessibility-not-trusted: enable Accessibility for apple or the host app shown by macOS in System Settings > Privacy & Security > Accessibility, then retry"
}

extension MessagesCommandDependencies {
    func withReplyDatabase<T>(book: AddressBook, deadline: WorkerDeadline,
                              isCancelled: @escaping () -> Bool = { false },
                              _ body: (inout ChatDB) throws -> T) throws -> T {
        guard !isCancelled() else { throw WorkerProtocolError.cancelled }
        let location = try replyDatabaseLocation(book)
        let remaining = deadline.remainingNanoseconds
        guard remaining > 0 else { throw WorkerProtocolError.deadlineExpired }
        let limits = SQLiteReadTransaction.Limits(timeout: min(5, Double(remaining) / 1_000_000_000),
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

private func runReplySend(global: GlobalOptions, dependencies: MessagesCommandDependencies, options: ReplySend) throws {
    try runGuarded(tool: tool) {
        let input = try resolveReplyInput(text: options.text, file: options.file, home: FileManager.default.homeDirectoryForCurrentUser.path)
        let gate = try dependencies.resolveGate(global)
        let book = dependencies.loadAddressBook()
        let sandboxPrefix = gate.sandboxActive ? gate.sandboxPrefix : nil
        let previewTarget = try dependencies.withReplyDatabase(book: book, deadline: .millisecondsFromNow(5_000)) { db in
            try resolveReplyTarget(db: &db, options: options, input: input, attachmentDraft: nil, highwater: nil,
                                   sandboxPrefix: sandboxPrefix, allowingGroupPreview: !gate.willExecute && !gate.sandboxActive)
        }
        try validateReplySandbox(target: previewTarget, gate: gate)

        guard gate.willExecute else {
            let data = ReplyPreview(action: "messages-reply-send", experimental: true, executed: false, dry_run: true,
                                    target: outputTarget(previewTarget), text: input.text, text_utf8_bytes: input.text?.utf8.count,
                                    attachment: input.attachmentPreview,
                                    note: previewTarget.target.isGroup ? "Group reply target resolved. Group sending is unavailable."
                                        : "Dry run - no UI worker launched and no automation journal state created.")
            try emitWrite(global, data, sandboxActive: gate.sandboxActive) {
                if previewTarget.target.isGroup {
                    return "[dry-run] resolved group reply to message \(previewTarget.target.message_rowid). Group sending is unavailable."
                }
                return "[dry-run] would send Messages reply to message \(previewTarget.target.message_rowid)"
            }
            return
        }
        guard options.experimentalUIHandoff else {
            throw AppleError.validation("pass --experimental-ui-handoff to execute Messages reply send")
        }

        let stateRoot = dependencies.messagesAutomationStateRoot()
        let observation = ReplyObservation()
        func cleanupBeforeCompletedPreflight() {
            guard !observation.hasStartingCleanState() else { return }
            try? cleanupReplyAttachmentDraftIfPresent(observation.target()?.attachmentDraft)
        }
        let actionDeadline = WorkerDeadline.millisecondsFromNow(30_000)
        let outcome: WorkerObservedOutcome
        do {
            outcome = try dependencies.launchObservedWorker(WorkerObservedAction(
            stateRoot: stateRoot,
            deadline: actionDeadline,
            resolve: {
                let attachmentDraft = try input.prepareAttachmentDraftIfNeeded(stateRoot: stateRoot, deadline: .millisecondsFromNow(10_000))
                do {
                    let resolved = try dependencies.withReplyDatabase(book: book, deadline: actionDeadline) { db in
                        let highwater = try db.exactReplyHighwater(chatRowid: previewTarget.target.chat_rowid)
                        return try resolveReplyTarget(db: &db, options: options, input: input, attachmentDraft: attachmentDraft,
                                                      highwater: highwater, sandboxPrefix: sandboxPrefix)
                    }
                    guard sameReplyTargetIdentity(resolved, previewTarget) else { throw ReplyTargetDrift() }
                    try validateReplySandbox(target: resolved, gate: gate)
                    guard let binding = resolved.binding, let workerCommand = resolved.workerCommand else { throw WorkerProtocolError.malformedFrame }
                    observation.recordResolved(resolved)
                    return try WorkerResolvedAction(target: binding) { _ in workerCommand }
                } catch {
                    try? cleanupReplyAttachmentDraftIfPresent(attachmentDraft)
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
                    try db.exactReplyHighwater(chatRowid: original.target.chat_rowid)
                }
                observation.recordPreflight(cleanState: clean, highwater: max(initialHighwater, dispatchHighwater))
                return .requiresMutation
            },
            verify: { resolved, response, context in
                let original = try observation.resolved(matching: resolved.command)
                guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
                guard !context.deadline.expired else { throw WorkerProtocolError.deadlineExpired }
                guard response.category == .ack, MessagesReplySendACKDetail.isVerified(response.detail) else { return nil }
                let preflight = try observation.preflight()
                let highwater = preflight.highwater
                func observe(additionalPolls: Int) throws -> PolledReplyProof {
                    try pollReplyProof(dependencies: dependencies, book: book, expected: original,
                                       highwater: highwater, input: input, attachmentDraft: original.attachmentDraft,
                                       context: context, additionalPolls: additionalPolls)
                }
                let first = try observe(additionalPolls: 20)
                guard first.status == "verified" else { return nil }
                guard let payload = original.payload else { throw WorkerProtocolError.malformedFrame }
                _ = try dependencies.verifyReplyCleanState(payload.probeRequest(), preflight.cleanState, context.deadline)
                let proof = try observe(additionalPolls: 0)
                guard proof.matchesVerifiedReceipt(first) else { return nil }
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
        ))
        } catch {
            cleanupBeforeCompletedPreflight()
            throw error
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
            do { try cleanupReplyAttachmentDraftIfPresent(target.attachmentDraft) }
            catch { copyCleanupComplete = false }
            let data = ReplyResult(action: "messages-reply-send", experimental: true, executed: true,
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
            cleanupBeforeCompletedPreflight()
            throw AppleError.upstream("Messages reply automation timed out; send may have occurred. An unresolved pending operation may block later writes until `messages automation status` and `messages automation recover` resolve it")
        case .cancelled:
            cleanupBeforeCompletedPreflight()
            throw AppleError.upstream("Messages reply automation was cancelled; send may have occurred. Check `messages automation status` before retrying")
        case .verificationFailed:
            throw AppleError.upstream("Messages reply automation could not verify UI cleanup and database correspondence; send may have occurred. Check `messages automation status` before retrying")
        case .requestNotSent(let value), .spawnOrSetupFailedBeforeRequest(let value):
            try? cleanupReplyAttachmentDraftIfPresent(observation.target()?.attachmentDraft)
            throw replyStateError(value)
        case .childRefusedOrFailed(let value), .protocolViolation(let value):
            throw replyStateError(value + ". The send may have occurred. Do not resend. "
                + "Check `messages automation status` and inspect the conversation before using `messages automation recover`.")
        }
    }
}

private struct ReplyInput {
    let text: String?
    let filePath: String?
    let attachmentPreview: ReplyAttachmentPreview?

    func prepareAttachmentDraftIfNeeded(stateRoot: String, deadline: WorkerDeadline) throws -> MessagesReplyAttachmentDraftEvidence? {
        guard let filePath else { return nil }
        let scratch = URL(fileURLWithPath: stateRoot, isDirectory: true).appendingPathComponent("reply-attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return try prepareReplyAttachmentDraftCopy(rawFilePath: filePath, scratchRoot: scratch.path,
                                                   home: FileManager.default.homeDirectoryForCurrentUser.path,
                                                   deadline: deadline)
    }
}

private func resolveReplyInput(text: String?, file: String?, home: String) throws -> ReplyInput {
    switch (text, file) {
    case (.some(let value), nil):
        try validateReplyText(value)
        return ReplyInput(text: value, filePath: nil, attachmentPreview: nil)
    case (nil, .some(let raw)):
        let resolved = try AttachmentSource.resolve(raw, home: home)
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let basename = URL(fileURLWithPath: resolved).lastPathComponent
        try validateReplyAttachmentDraftBasename(basename)
        return ReplyInput(text: nil, filePath: resolved,
                          attachmentPreview: ReplyAttachmentPreview(path: resolved, basename: basename, size: size))
    default:
        throw AppleError.validation("pass exactly one of --body or --file")
    }
}

private func validateReplyText(_ text: String) throws {
    guard !text.isEmpty else { throw AppleError.validation("reply text must be nonempty") }
    guard text.utf8.count <= 2048 else { throw AppleError.validation("reply text must be at most 2048 UTF-8 bytes") }
}

private protocol ReplyTargetOptions {
    var chatRowid: Int64? { get }
    var chatGuid: String? { get }
    var messageRowid: Int64? { get }
    var messageGuid: String? { get }
    var partIndex: Int? { get }
}

extension ReplySend: ReplyTargetOptions {}

private func resolveReplyTarget(db: inout ChatDB, options: any ReplyTargetOptions, input: ReplyInput,
                                attachmentDraft: MessagesReplyAttachmentDraftEvidence?, highwater: Int64?,
                                sandboxPrefix: String?, allowingGroupPreview: Bool = false) throws -> ReplyResolvedTarget {
    let (target, message) = try db.exactReplyTargetWithMessage(
        chat: try parseReplyChatSelector(rowid: options.chatRowid, guid: options.chatGuid),
        message: try parseReplyMessageSelector(rowid: options.messageRowid, guid: options.messageGuid),
        partIndex: options.partIndex, allowingNested: true, allowingGroupPreview: allowingGroupPreview)
    if let prefix = sandboxPrefix, !message.hasReplyTargetLabel(prefix) {
        throw AppleError.safetyViolation("sandboxed Messages reply target must be labeled \(prefix)")
    }
    let body = message.body ?? ""
    let relationshipDigest = try replyRelationshipDigest(target)
    let payload: MessagesReplySendRequest?
    let payloadData: Data?
    if !target.isGroup && (input.text != nil || attachmentDraft != nil) {
        do {
            let built = try MessagesReplySendRequest(chatGUID: target.chat_guid ?? "",
                                                     messageGUID: target.message_guid,
                                                     nativePartIndex: target.native_part,
                                                     nativePartGUID: "p:\(target.native_part)/\(target.message_guid)",
                                                     expectedChatRowID: target.chat_rowid,
                                                     expectedMessageRowID: target.message_rowid,
                                                     expectedParticipantHandles: target.participants,
                                                     expectedIsFromMe: target.is_from_me,
                                                     expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: body).value,
                                                     expectedBodyUTF8Length: body.utf8.count,
                                                     requiredBodyPrefix: TestMode.canonicalSandboxPrefix,
                                                     text: input.text,
                                                     attachmentDraft: attachmentDraft,
                                                     expectedThreadRelationshipSHA256: relationshipDigest,
                                                     explicitPart: options.partIndex != nil,
                                                     expectedAttachmentGUID: target.part_guid, sandboxPrefix: sandboxPrefix)
            payload = built
            payloadData = try built.workerPayloadData()
        } catch {
            throw AppleError.validation("reply target or reply content exceeds bounded worker payload")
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
                               binding: binding, relationshipDigest: relationshipDigest)
}

private func sameReplyTargetIdentity(_ fresh: ReplyResolvedTarget, _ expected: ReplyResolvedTarget) -> Bool {
    fresh.target.chat_rowid == expected.target.chat_rowid &&
        byteEqual(fresh.target.chat_guid, expected.target.chat_guid) &&
        fresh.target.message_rowid == expected.target.message_rowid &&
        byteEqual(fresh.target.message_guid, expected.target.message_guid) &&
        fresh.target.native_part == expected.target.native_part &&
        byteEqual(fresh.target.part_guid, expected.target.part_guid) &&
        fresh.target.is_from_me == expected.target.is_from_me &&
        byteEqual(fresh.relationshipDigest, expected.relationshipDigest) &&
        byteEqual(fresh.message.body, expected.message.body) &&
        fresh.participants.count == expected.participants.count &&
        zip(fresh.participants, expected.participants).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
}

private func loadBoundReplyTarget(db: inout ChatDB, expected: ReplyResolvedTarget, input: ReplyInput, highwater: Int64?) throws -> ReplyResolvedTarget? {
    let fresh = try resolveReplyTarget(db: &db, options: expected.selection, input: input,
                                       attachmentDraft: expected.attachmentDraft, highwater: highwater,
                                       sandboxPrefix: expected.payload?.sandboxPrefix)
    guard sameReplyTargetIdentity(fresh, expected) else { return nil }
    if let lhs = fresh.workerCommand, let rhs = expected.workerCommand {
        guard sameReplyWorkerCommand(lhs, rhs) else { return nil }
    } else if fresh.workerCommand != nil || expected.workerCommand != nil {
        return nil
    }
    return fresh
}

private struct ReplySendOptions: ReplyTargetOptions {
    let chatRowid: Int64?
    let chatGuid: String?
    let messageRowid: Int64?
    let messageGuid: String?
    let partIndex: Int?
    init(_ options: any ReplyTargetOptions) {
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

    func hasUniqueDestination(in db: ChatDB, chatRowid: Int64) throws -> Bool {
        guard let rowid = textProof?.message_rowid ?? attachmentProof?.message_rowid,
              let guid = textProof?.message_guid ?? attachmentProof?.message_guid else { return false }
        return try db.exactReplyResultBelongsToChat(messageRowid: rowid, guid: guid, chatRowid: chatRowid)
    }
}

private func pollReplyProof(dependencies: MessagesCommandDependencies, book: AddressBook,
                            expected: ReplyResolvedTarget, highwater: Int64,
                            input: ReplyInput, attachmentDraft: MessagesReplyAttachmentDraftEvidence?,
                            context: WorkerObservedContext, additionalPolls: Int) throws -> PolledReplyProof {
    var last = PolledReplyProof(relationship: .requestedTarget, status: "waiting", textProof: nil, attachmentProof: nil)
    for attempt in 0...additionalPolls {
        guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
        guard !context.deadline.expired else { throw WorkerProtocolError.deadlineExpired }
        last = try dependencies.withReplyDatabase(book: book, deadline: context.deadline,
                                                  isCancelled: { context.isCancelled }) { db in
            guard try loadBoundReplyTarget(db: &db, expected: expected, input: input, highwater: highwater) != nil else {
                throw ReplyTargetDrift()
            }
            let target = expected.target
            let scan = try db.exactReplyRows(chatRowid: target.chat_rowid, afterHighwater: highwater)
            let proofResult: PolledReplyProof
            if let expectedText = input.text {
                var proof = try ChatDB.judgeExactReplyCorrespondence(scan: scan, target: target, expectedText: expectedText)
                var relationship = ReplyProofRelationship.requestedTarget
                if expected.relationshipDigest != nil, proof.reason == "matching-row-wrong-parent" {
                    proof = try ChatDB.judgeExactReplyThreadRootCorrespondence(scan: scan, target: target, expectedText: expectedText)
                    relationship = .threadRoot
                }
                proofResult = PolledReplyProof(relationship: relationship, status: proof.status, textProof: proof, attachmentProof: nil)
            } else if let attachmentDraft {
                var proof = try db.exactReplyAttachmentCorrespondence(scan: scan,
                                                                      target: target,
                                                                      expectedAttachmentSHA256: attachmentDraft.copySHA256,
                                                                      expectedAttachmentSize: attachmentDraft.copySize,
                                                                      checkpoint: {
                                                                          guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
                                                                          guard !context.deadline.expired else { throw WorkerProtocolError.deadlineExpired }
                                                                      })
                var relationship = ReplyProofRelationship.requestedTarget
                if expected.relationshipDigest != nil, proof.reason == "matching-row-wrong-parent" {
                    proof = try db.exactReplyThreadRootAttachmentCorrespondence(scan: scan,
                                                                               target: target,
                                                                               expectedAttachmentSHA256: attachmentDraft.copySHA256,
                                                                               expectedAttachmentSize: attachmentDraft.copySize,
                                                                               checkpoint: {
                                                                                   guard !context.isCancelled else { throw WorkerProtocolError.cancelled }
                                                                                   guard !context.deadline.expired else { throw WorkerProtocolError.deadlineExpired }
                                                                               })
                    relationship = .threadRoot
                }
                proofResult = PolledReplyProof(relationship: relationship, status: proof.status, textProof: nil, attachmentProof: proof)
            } else { throw WorkerProtocolError.malformedFrame }
            if proofResult.status == "verified", try !proofResult.hasUniqueDestination(in: db, chatRowid: target.chat_rowid) {
                return PolledReplyProof(relationship: proofResult.relationship, status: "uncertain", textProof: nil, attachmentProof: nil)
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

private func cleanupReplyAttachmentDraftIfPresent(_ draft: MessagesReplyAttachmentDraftEvidence?) throws {
    guard let draft else { return }
    _ = try removeReplyAttachmentDraftCopyIfOwned(draft, deadline: .millisecondsFromNow(5_000))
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
