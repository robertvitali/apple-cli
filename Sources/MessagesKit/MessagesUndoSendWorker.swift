import AppleKit
import Foundation

enum MessagesUndoSendStage: String, CaseIterable {
    case preflight = "undo-send-preflight-unverified"
    case navigation = "undo-send-navigation-unverified"
    case isolation = "undo-send-isolation-unverified"
    case dispatch = "undo-send-dispatch-unverified"
    case cleanup = "undo-send-cleanup-unverified"
    case persistence = "undo-send-persistence-unverified"
}

struct MessagesUndoSendWorkerRegistry: WorkerOperationRegistry, @unchecked Sendable {
    let driver: any MessagesAXProcessDriving
    let databasePath: String

    init(driver: any MessagesAXProcessDriving = LiveMessagesReactionAXDriver(),
         databasePath: String = ChatDB.defaultPath()) {
        self.driver = driver
        self.databasePath = databasePath
    }

    func operation(for command: WorkerCommand) -> (any WorkerOperation)? {
        guard command.name == "messages.undo-send",
              let payload = try? MessagesUndoSendRequest.decode(command.payload) else {
            return nil
        }
        return MessagesUndoSendWorkerOperation(
            payload: payload, driver: driver, databasePath: databasePath)
    }
}

private struct MessagesUndoSendWorkerOperation: WorkerOperation, @unchecked Sendable {
    let payload: MessagesUndoSendRequest
    let driver: any MessagesAXProcessDriving
    let databasePath: String

    func run(_ request: WorkerRequest, deadline: WorkerDeadline) throws -> WorkerOperationResult {
        var stage = MessagesUndoSendStage.preflight
        let sequence = MessagesUndoSendWorkerSequence(
            payload: payload,
            read: { bounded in
                try MessagesUndoSendPreview.read(
                    databasePath: databasePath,
                    chat: .rowid(payload.chatRowID),
                    message: .rowid(payload.messageRowID),
                    partIndex: payload.partIndex,
                    gate: .init(willExecute: true, sandboxActive: false, allowedRecipients: []),
                    deadline: bounded,
                    isCancelled: { Task.isCancelled })
            },
            readPost: { bounded in
                try MessagesUndoSendPostSnapshot.read(
                    databasePath: databasePath,
                    chat: .rowid(payload.chatRowID),
                    message: .rowid(payload.messageRowID),
                    deadline: bounded,
                    isCancelled: { Task.isCancelled })
            },
            neighbors: { baseline, bounded in
                try MessagesUndoSendNeighbors.digest(
                    databasePath: databasePath,
                    baseline: baseline,
                    deadline: bounded,
                    isCancelled: { Task.isCancelled })
            },
            perform: { baseline, bounded, revalidate in
                try MessagesUndoSendAXAutomation(driver: driver, databasePath: databasePath, record: { stage = $0 }).perform(
                    baseline: baseline, deadline: bounded, revalidate: revalidate)
                stage = .persistence
            })
        let result = sequence.run(deadline: deadline)
        return result.category == .failed ? .failed(stage.rawValue) : result
    }
}

/// Coordinates one native submission and independently observed persistence.
/// Every validation callback resolves the authorized target from storage again.
struct MessagesUndoSendWorkerSequence {
    typealias Snapshot = MessagesUndoSendTargetSnapshot.Snapshot
    typealias PostSnapshot = MessagesUndoSendPostSnapshot.Snapshot

    let payload: MessagesUndoSendRequest
    let read: (WorkerDeadline) throws -> Snapshot
    let readPost: (WorkerDeadline) throws -> PostSnapshot
    let neighbors: (Snapshot, WorkerDeadline) throws -> Data
    let perform: (Snapshot, WorkerDeadline, () throws -> Void) throws -> Void

    var now: () -> Date = Date.init
    var isCancelled: () -> Bool = { false }
    var pause: (UInt64) throws -> Void = {
        Thread.sleep(forTimeInterval: Double($0) / 1_000_000_000)
    }

    func run(deadline: WorkerDeadline) -> WorkerOperationResult {
        let failure = WorkerOperationResult.failed("undo-send-unverified")

        do {
            let baseline = try validated(deadline: deadline)

            // An error from the native action leaves submission uncertain.
            // Invoke the actor once and propagate any failure.
            try perform(baseline, deadline) {
                _ = try validated(deadline: deadline, baseline: baseline)
            }

            for attempt in 0..<60 {
                try checkpoint(deadline)
                let observed = try readPost(deadline)
                try checkpoint(deadline)

                let assessment = try MessagesUndoSendTransition.assess(
                    before: baseline,
                    after: observed,
                    deadline: deadline,
                    isCancelled: { Task.isCancelled || isCancelled() })
                try checkpoint(deadline)

                guard try neighbors(baseline, deadline) == payload.neighbors else {
                    return failure
                }
                try checkpoint(deadline)

                switch assessment {
                case .verified:
                    return .init(.ack, detail: "undo-send-persisted-verified")
                case .unverified(.unchanged):
                    if attempt < 59 {
                        let duration = min(50_000_000, deadline.remainingNanoseconds)
                        guard duration > 0 else { return failure }
                        try pause(duration)
                    }
                case .unverified:
                    return failure
                }
            }
        } catch {
            // Database and AX errors can contain private values.
            return failure
        }

        return failure
    }

    private func validated(deadline: WorkerDeadline,
                           baseline: Snapshot? = nil) throws -> Snapshot {
        try checkpoint(deadline)
        let current = try read(deadline)
        try checkpoint(deadline)

        try MessagesUndoSendRestrictions.check(current)
        guard try payload.matches(current),
              current.satisfiesStoredPreconditions(at: now()) else {
            throw MessagesAXNavigationError.targetDrift
        }

        if let baseline,
           !MessagesUndoSendRevalidation.matches(baseline, current) {
            throw MessagesAXNavigationError.targetDrift
        }

        try checkpoint(deadline)
        guard try neighbors(baseline ?? current, deadline) == payload.neighbors else {
            throw MessagesAXNavigationError.targetDrift
        }

        // Neighbor inspection consumes eligibility time.
        try checkpoint(deadline)
        guard current.satisfiesStoredPreconditions(at: now()) else {
            throw MessagesAXNavigationError.targetDrift
        }
        try checkpoint(deadline)

        return current
    }

    private func checkpoint(_ deadline: WorkerDeadline) throws {
        if Task.isCancelled || isCancelled() {
            throw WorkerProtocolError.cancelled
        }
        try checkMessagesAXDeadline(deadline)
    }
}
