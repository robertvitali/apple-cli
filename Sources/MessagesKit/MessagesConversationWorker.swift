import AppleKit
import Foundation

struct MessagesConversationWorker: WorkerOperation {
    let payload: MessagesConversationRequest

    static func operation(for command: WorkerCommand) -> Self? {
        guard command.name == "messages.conversations.create", let data = command.payload,
              let payload = try? MessagesConversationRequest.decodeWorkerPayload(data) else { return nil }
        return Self(payload: payload)
    }

    func run(_ request: WorkerRequest, deadline: WorkerDeadline) throws -> WorkerOperationResult {
        guard request.command.name == "messages.conversations.create",
              request.command.payload == (try payload.workerPayloadData()) else {
            return .refused("conversation-create-preflight-refused")
        }
        return run(databasePath: ChatDB.defaultPath(), composer: MessagesConversationComposer(), deadline: deadline)
    }

    func run(databasePath: String, composer: MessagesConversationComposer,
             deadline: WorkerDeadline) -> WorkerOperationResult {
        MessagesConversationWorkerSequence(payload: payload, databasePath: databasePath,
            readBaseline: { limit in
                let recipients = try payload.recipients.map(MessagesConversationAddress.parse)
                guard recipients.allSatisfy({ $0.kind == .phone }),
                      !payload.initialText.unicodeScalars.contains("\u{fffc}") else { throw MessagesAXNavigationError.targetDrift }
                let baseline = try MessagesConversationBaseline.read(databasePath: databasePath,
                    recipients: recipients, deadline: limit, isCancelled: { Task.isCancelled })
                guard recipients.count == 1 || baseline.matchingConversations.isEmpty else {
                    throw MessagesAXNavigationError.targetDrift
                }
                return baseline
            }, prepare: { _, limit in
                try composer.prepare(payload, deadline: limit)
            }, verify: { original, limit in
                try MessagesConversationVerification.read(databasePath: databasePath, baseline: original,
                    initialText: payload.initialText, deadline: limit, requireUniqueConversation: true,
                    waitForSent: true, isCancelled: { Task.isCancelled })
            }).run(deadline: deadline)
    }
}
