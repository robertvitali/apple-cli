import AppleKit
import Foundation

/// One native send followed only by bounded persisted observations.
struct MessagesConversationWorkerSequence {
    typealias Baseline = MessagesConversationBaseline.Snapshot
    typealias Conversation = MessagesConversationStore.Conversation

    struct Route {
        let guid: String?
        let envelope: MessagesConversationNativeEnvelope
    }

    /// All three observations must concern the same retained composer. The final
    /// store read can take time. The adapter must itself recheck ownership, route,
    /// exact recipients, service and text before its first external effect.
    /// Neither staging nor reading a route may send, accept a chat or change filters.
    struct PreparedComposer {
        let staged: Route
        let readRoute: () throws -> Route
        typealias CheckedSend = (Conversation?, MessagesConversationRequest, WorkerDeadline, () throws -> Void) throws -> Void
        let checkedSend: CheckedSend

        func send(_ destination: Conversation?, _ request: MessagesConversationRequest, _ deadline: WorkerDeadline) throws {
            try checkedSend(destination, request, deadline, {})
        }

        init(staged: Route, readRoute: @escaping () throws -> Route, checkedSend: @escaping CheckedSend) {
            self.staged = staged
            self.readRoute = readRoute
            self.checkedSend = checkedSend
        }

        init(staged: Route, readRoute: @escaping () throws -> Route,
             sendToRecipients: @escaping (Conversation?, MessagesConversationRequest, WorkerDeadline) throws -> Void) {
            self.staged = staged
            self.readRoute = readRoute
            self.checkedSend = { conversation, request, deadline, veto in
                try veto()
                try sendToRecipients(conversation, request, deadline)
            }
        }

        /// Compatibility for adapters requiring a concrete GUID destination.
        init(staged: Route, readRoute: @escaping () throws -> Route,
             send: @escaping (Conversation, MessagesConversationRequest, WorkerDeadline) throws -> Void) {
            self.init(staged: staged, readRoute: readRoute, sendToRecipients: {
                (destination: Conversation?, request: MessagesConversationRequest, deadline: WorkerDeadline) in
                guard let destination else { throw MessagesAXNavigationError.targetDrift }
                try send(destination, request, deadline)
            })
        }
    }

    let payload: MessagesConversationRequest
    let databasePath: String
    let readBaseline: (WorkerDeadline) throws -> Baseline
    let prepare: (Baseline, WorkerDeadline) throws -> PreparedComposer
    let verify: (Baseline, WorkerDeadline) throws -> MessagesConversationVerification.Evidence?
    var isCancelled: () -> Bool = { Task.isCancelled }
    var pause: (UInt64) throws -> Void = { Thread.sleep(forTimeInterval: Double($0) / 1_000_000_000) }

    func run(deadline: WorkerDeadline) -> WorkerOperationResult {
        let baseline: Baseline
        do {
            try checkpoint(deadline)
            baseline = try readBaseline(deadline)
            try checkpoint(deadline)
            guard try payload.matches(baseline),
                  payload.recipients.count > 1 || baseline.matchingConversations.count <= 1 else {
                throw MessagesAXNavigationError.targetDrift
            }
            try checkpoint(deadline)
        } catch { return .refused("conversation-create-preflight-refused") }
        do {
            // Keep the original baseline through composition. A new conversation
            // may appear before send; recapturing it would erase that evidence.
            let composer = try prepare(baseline, deadline)
            try checkpoint(deadline)
            try composer.staged.envelope.validate(request: payload)
            func checkRoute() throws {
                try checkpoint(deadline)
                let route = try composer.readRoute()
                try checkpoint(deadline)
                switch (composer.staged.guid, route.guid) {
                case (nil, nil):
                    break
                case let (expected?, observed?) where observed.utf8.elementsEqual(expected.utf8):
                    break
                default:
                    throw MessagesAXNavigationError.targetDrift
                }
                try route.envelope.validate(request: payload)
            }

            // Bracket the fresh snapshot and both native reads with the same
            // WAL-aware change observer that exact replies use. A concurrent
            // commit (even an unrelated one) vetoes this attempt.
            let store = ReplyDispatchObservation()
            try store.beginUniquenessCheck(path: databasePath, deadline: deadline)
            try checkRoute()
            let staged = try MessagesConversationBaseline.read(databasePath: databasePath,
                recipients: baseline.requestedRecipients, deadline: deadline, isCancelled: isCancelled)
            let destination: Conversation?
            if let guid = composer.staged.guid {
                destination = try staged.destination(guid: guid, since: baseline)
            } else {
                // Recipient-only composition requires an unchanged complete
                // baseline and permits reuse only of a unique existing DM.
                guard try payload.matches(staged),
                      baseline.matchingConversations.isEmpty ||
                        (baseline.requestedRecipients.count == 1 &&
                         baseline.matchingConversations.count == 1 &&
                         baseline.matchingConversations[0].style == 45) else {
                    throw MessagesAXNavigationError.targetDrift
                }
                destination = nil
            }
            try checkRoute()
            try store.confirmUnchanged(databasePath, deadline)
            try checkpoint(deadline)
            try composer.checkedSend(destination, payload, deadline) {
                try store.confirmUnchanged(databasePath, deadline)
                try checkpoint(deadline)
            }
            for attempt in 0..<60 {
                try checkpoint(deadline)
                let evidence = try verify(baseline, deadline)
                try checkpoint(deadline)
                if let evidence {
                    if let destination {
                        guard destination.hasSameIdentity(as: evidence.conversation) else {
                            throw MessagesAXNavigationError.targetDrift
                        }
                    } else {
                        let fresh = try MessagesConversationBaseline.read(databasePath: databasePath,
                            recipients: baseline.requestedRecipients, deadline: deadline, isCancelled: isCancelled)
                        try checkpoint(deadline)
                        guard fresh.matchingConversations.count == 1,
                              let conversation = fresh.matchingConversations.first,
                              conversation.hasSameIdentity(as: evidence.conversation) else {
                            throw MessagesAXNavigationError.targetDrift
                        }
                        if let prior = baseline.matchingConversations.first {
                            guard evidence.observation == .presentAtBaseline,
                                  conversation.hasSameIdentity(as: prior) else {
                                throw MessagesAXNavigationError.targetDrift
                            }
                        } else {
                            guard evidence.observation == .firstObservedAfterBaseline,
                                  conversation.rowid > baseline.maximumChatRowid else {
                                throw MessagesAXNavigationError.targetDrift
                            }
                        }
                    }
                    return try .init(.ack, detail: "conversation-create-persisted-verified",
                                     conversationResultDigest: evidence.resultDigest())
                }
                if attempt < 59 { try pause(min(50_000_000, deadline.remainingNanoseconds)) }
            }
        } catch {
            // A throw may follow a send. Do not repeat the action or turn a later
            // matching observation into ACK after this attempt became uncertain.
        }
        return .failed("conversation-create-unverified")
    }

    private func checkpoint(_ deadline: WorkerDeadline) throws {
        if isCancelled() { throw WorkerProtocolError.cancelled }
        if deadline.expired { throw WorkerProtocolError.deadlineExpired }
    }
}

private extension MessagesConversationBaseline.Snapshot {
    typealias Conversation = MessagesConversationStore.Conversation

    /// The store returns complete matches in ascending ROWID order. Reuse is
    /// unambiguous only for a single unchanged match. A newly staged group can
    /// share a roster with older groups, but must be the only new match.
    func destination(guid: String, since original: Self) throws -> Conversation {
        guard requestedRecipients == original.requestedRecipients,
              maximumMessageRowid == original.maximumMessageRowid,
              let chat = matchingConversations.last,
              chat.guid.utf8.elementsEqual(guid.utf8) else { throw MessagesAXNavigationError.targetDrift }
        let prior = original.matchingConversations
        if chat.rowid <= original.maximumChatRowid {
            guard matchingConversations.count == 1, prior.count == 1, chat.hasSameIdentity(as: prior[0]) else {
                throw MessagesAXNavigationError.targetDrift
            }
        } else {
            guard requestedRecipients.count > 1 || prior.isEmpty,
                  !prior.contains(where: { $0.guid.utf8.elementsEqual(chat.guid.utf8) }),
                  matchingConversations.dropLast().elementsEqual(prior, by: { $0.hasSameIdentity(as: $1) }) else {
                throw MessagesAXNavigationError.targetDrift
            }
        }
        return chat
    }
}
