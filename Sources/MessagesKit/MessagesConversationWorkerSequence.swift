import AppleKit
import Foundation

/// One native send followed only by bounded persisted observations.
struct MessagesConversationWorkerSequence {
    typealias Baseline = MessagesConversationBaseline.Snapshot
    typealias Conversation = MessagesConversationStore.Conversation

    struct Route {
        let guid: String
        let envelope: MessagesConversationNativeEnvelope
    }

    /// All three observations must concern the same retained composer. The final
    /// store read can take time. The adapter must itself recheck ownership, the
    /// exact chat, recipients, service and text before its first external effect.
    /// Neither staging nor reading a route may send, accept a chat or change filters.
    struct PreparedComposer {
        let staged: Route
        let readRoute: () throws -> Route
        let send: (Conversation, MessagesConversationRequest, WorkerDeadline) throws -> Void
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
                guard route.guid.utf8.elementsEqual(composer.staged.guid.utf8) else {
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
            let destination = try staged.destination(guid: composer.staged.guid, since: baseline)
            try checkRoute()
            try store.confirmUnchanged(databasePath, deadline)
            try checkpoint(deadline)
            try composer.send(destination, payload, deadline)
            for attempt in 0..<60 {
                try checkpoint(deadline)
                let evidence = try verify(baseline, deadline)
                try checkpoint(deadline)
                if let evidence {
                    guard destination.hasSameIdentity(as: evidence.conversation) else {
                        throw MessagesAXNavigationError.targetDrift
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
