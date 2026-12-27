import AppleKit
import Foundation

extension MessagesUndoSend {
    func execute(dependencies: MessagesCommandDependencies, databasePath: String,
                 now: @escaping () -> Date = Date.init,
                 isCancelled: @escaping () -> Bool = { false }) throws -> Output {
        guard global.execute, !global.dryRun else {
            throw AppleError.validation("Pass --execute to perform Undo Send.")
        }
        guard args.chatRowid != nil || args.chatGuid != nil else {
            throw AppleError.validation("Undo Send execution is unavailable without --chat-rowid or --chat-guid.")
        }
        let gate = try dependencies.resolveGate(global)
        guard gate.willExecute else {
            throw AppleError.validation("Execution disabled. Pass --dry-run to inspect stored eligibility.")
        }
        let deadline = WorkerDeadline.millisecondsFromNow(60_000)
        func resolve(_ bounded: WorkerDeadline, _ cancelled: @escaping () -> Bool) throws
            -> (MessagesUndoSendTargetSnapshot.Snapshot, MessagesUndoSendRequest) {
            let snapshot = try args.resolve(databasePath: databasePath, gate: gate,
                deadline: bounded, now: now, isCancelled: cancelled)
            try MessagesUndoSendRestrictions.check(snapshot)
            do {
                let digest = try MessagesUndoSendNeighbors.digest(databasePath: databasePath,
                    baseline: snapshot, deadline: bounded, isCancelled: cancelled)
                guard !cancelled(), !bounded.expired, snapshot.satisfiesStoredPreconditions(at: now()) else {
                    throw MessagesAXNavigationError.targetDrift
                }
                return (snapshot, try MessagesUndoSendRequest(snapshot, neighbors: digest))
            } catch MessagesUndoSendNeighbors.Failure.duplicateBody {
                throw AppleError.validation("Another recent outgoing message has matching text. Undo Send refused.")
            } catch {
                throw AppleError.upstream("Could not verify unique recent text and Undo Send eligibility.")
            }
        }

        let (baseline, request) = try resolve(deadline, isCancelled)
        let binding = try MessagesUndoSendBinding(request)
        let outcome = try dependencies.launchObservedWorker(WorkerObservedAction(
            stateRoot: try dependencies.messagesAutomationStateRoot(), deadline: deadline, isCancelled: isCancelled,
            resolveWithContext: { context in
                let (_, fresh) = try resolve(context.deadline, { context.isCancelled })
                guard try fresh.encoded() == request.encoded() else {
                    throw AppleError.validation("Undo Send target changed before journal binding.")
                }
                return try binding.resolvedAction()
            }, preflight: { _, context in
                guard !context.isCancelled, !context.deadline.expired,
                      baseline.satisfiesStoredPreconditions(at: now()) else { throw WorkerProtocolError.deadlineExpired }
                return .requiresMutation
            }, verify: { resolved, response, context in
                guard !context.isCancelled, !context.deadline.expired,
                      resolved.command.name == binding.command.name, resolved.command.payload == binding.command.payload,
                      response.category == .ack, response.detail == "undo-send-persisted-verified",
                      let after = try? MessagesUndoSendPostSnapshot.read(databasePath: databasePath,
                          chat: .rowid(request.chatRowID), message: .rowid(request.messageRowID),
                          deadline: context.deadline, isCancelled: { context.isCancelled }),
                      (try? MessagesUndoSendTransition.assess(before: baseline, after: after,
                          deadline: context.deadline, isCancelled: { context.isCancelled })) == .verified,
                      (try? MessagesUndoSendNeighbors.digest(databasePath: databasePath, baseline: baseline,
                          deadline: context.deadline, isCancelled: { context.isCancelled })) == request.neighbors,
                      !context.isCancelled, !context.deadline.expired else { return nil }
                return "Verified the saved retraction for this message part. Recipients may still have a copy."
            }))
        switch outcome {
        case .observedState(let operationID, let verification):
            return Output(chat_rowid: request.chatRowID, message_rowid: request.messageRowID,
                native_part: request.partIndex, part_kind: "text", execution_available: true,
                operation_id: operationID, verification: verification, executed: true,
                dry_run: false, sandboxActive: gate.sandboxActive)
        case .requestNotSent(let detail), .spawnOrSetupFailedBeforeRequest(let detail):
            throw AppleError.upstream(detail)
        case .childRefusedOrFailed(let reason):
            throw Self.unverified(stage: MessagesUndoSendStage(rawValue: reason))
        case .alreadyInDesiredState, .timedOut, .cancelled, .verificationFailed, .protocolViolation:
            throw Self.unverified(stage: nil)
        }
    }

    private static func unverified(stage: MessagesUndoSendStage?) -> AppleError {
        let detail = stage.map { " (\($0.rawValue))" } ?? ""
        switch stage {
        case .preflight, .navigation, .isolation:
            return .upstream("Stopped before Undo Send\(detail). Check the open windows and messages automation status.")
        default:
            return .upstream("Undo Send was not verified\(detail). It may have occurred. Check the message and messages automation status. Do not retry.")
        }
    }
}
