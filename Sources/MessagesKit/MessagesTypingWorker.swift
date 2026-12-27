import AppleKit
import Darwin
import Foundation

struct MessagesTypingRequest: Codable, Sendable {
    let chat: Int64
    let message: Int64
    let fingerprint: Data
    let session: UUID
    let seconds: Int

    func encoded() throws -> Data {
        guard chat > 0, message > 0, fingerprint.count == 32, (1...10).contains(seconds) else {
            throw MessagesAXNavigationError.targetDrift
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func binding() throws -> WorkerResolvedAction {
        let data = try encoded()
        let target = try WorkerObservedTargetBinding(
            operationType: .typing,
            conversationDigest: Self.conversation(chat: chat, message: message, fingerprint: fingerprint),
            messageDigest: Self.sessionDigest(session), partDigest: nil,
            minimumEvidence: .init(targetHash: AppleAutomationJournal.targetDigest(
                forOpaqueIdentifier: String(decoding: data, as: UTF8.self)), targetLength: data.count))
        return try WorkerResolvedAction(target: target) { _ in try WorkerCommand(name: "messages.typing", payload: data) }
    }

    static func conversation(chat: Int64, message: Int64, fingerprint: Data) throws -> AppleAutomationJournal.TargetDigest {
        try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "typing-v1:\(chat):\(message):\(fingerprint.base64EncodedString())")
    }

    static func sessionDigest(_ id: UUID) throws -> AppleAutomationJournal.TargetDigest {
        try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "typing-session:\(id.uuidString)")
    }
}

/// Only the owner writes AXValue. Never retry an uncertain set or clear.
/// Cancellation and elapsed time share the same ownership-checked teardown.
struct MessagesTypingLifetime {
    enum Result: String { case cleared = "typing-cleared", stopped = "typing-stopped-before-start" }

    let stopped: () throws -> Bool
    let check: (String, WorkerDeadline) throws -> Void
    let write: (String, _ latestStart: WorkerDeadline, _ completion: WorkerDeadline) throws -> Void
    var now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    var pause: (UInt64) -> Void = { Thread.sleep(forTimeInterval: Double($0) / 1e9) }

    func run(seconds: Int, deadline: WorkerDeadline) throws -> Result {
        guard (1...10).contains(seconds) else { throw MessagesAXNavigationError.targetDrift }
        let nanos = UInt64(seconds) * 1_000_000_000
        let start = deadline.reserving(nanoseconds: nanos + 8_000_000_000)
        try check("", start)
        if try stopped() { return .stopped }
        try checkMessagesAXDeadline(start)
        let end = now() + nanos
        // A successful AX write can return after admission closes. Preserve
        // its acknowledgement and leave the teardown reserve intact.
        let observe = deadline.reserving(nanoseconds: 6_000_000_000)
        try write(" ", start, observe)
        var failure: Error?
        do {
            try check(" ", observe)
        } catch let error as MessagesAXNavigationError where error == .deadlineExpired || error == .axFailure {
            // Use the reserve for one fresh ownership check and cleanup.
            // Observed drift still exits immediately without touching the field.
            failure = error
        }
        do {
            while failure == nil && now() < end {
                try checkMessagesAXDeadline(observe)
                if try stopped() { break }
                let remaining = end - min(now(), end)
                pause(min(remaining, 50_000_000))
            }
        } catch { failure = error }

        try check(" ", deadline)
        try checkMessagesAXDeadline(deadline)
        try write("", deadline, deadline)
        try check("", deadline)
        if let failure { throw failure }
        return .cleared
    }
}

struct MessagesTypingWorker: WorkerOperation {
    let payload: MessagesTypingRequest

    static func operation(for command: WorkerCommand) -> Self? {
        guard command.name == "messages.typing", let bytes = command.payload, bytes.count <= 512,
              let payload = try? JSONDecoder().decode(MessagesTypingRequest.self, from: bytes),
              (try? payload.encoded()) == bytes else { return nil }
        return Self(payload: payload)
    }

    func run(_ request: WorkerRequest, deadline: WorkerDeadline) throws -> WorkerOperationResult {
        do {
            guard request.command == (try payload.binding()).command else { return .refused }
            let root = try MessagesAutomationState.productionRoot()
            let binding = try payload.binding().journalRequest
            guard let sessionDigest = binding.messageDigest,
                  try AppleAutomationJournal.typingOperation(root: root, conversation: binding.conversationDigest,
                      session: sessionDigest) == request.operationID else { return .refused }
            let token = try AppleAutomationJournal.TypingStopToken(root: root, operationID: request.operationID)
            var retired = false
            defer { if !retired { try? token.retire() } }
            let target = try MessagesTypingTarget.read(path: ChatDB.defaultPath(), chat: payload.chat,
                message: payload.message, deadline: deadline, checkUniqueText: true)
            guard target.fingerprint == payload.fingerprint,
                  MessagesTyping.supported(group: target.identity.chatStyle == 43,
                    major: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) else { return .refused }
            let driver = LiveMessagesReplyComposerAXDriver()
            let view = try MessagesTypingAX.capture(text: target.text, driver: driver, deadline: deadline)
            var activated = false
            let session = MessagesTypingLifetime(stopped: {
                if getppid() != request.parent.pid || Task.isCancelled { return true }
                return try token.stopped()
            }, check: { expected, bounded in
                if !activated {
                    let latest = try MessagesTypingTarget.read(path: ChatDB.defaultPath(), chat: payload.chat,
                        message: payload.message, deadline: bounded)
                    guard latest.fingerprint == payload.fingerprint else { throw MessagesAXNavigationError.targetDrift }
                }
                try view.recheck(driver, bounded)
                try view.requireDraft(expected, driver: driver, deadline: bounded)
            }, write: { value, latestStart, bounded in
                try view.field.setValue(value, latestStart: latestStart, deadline: bounded)
                activated = true
            })
            let result = try session.run(seconds: payload.seconds, deadline: deadline)
            try token.retire()
            retired = true
            return .init(.ack, detail: result.rawValue)
        } catch {
            return .failed("typing-unverified")
        }
    }
}
