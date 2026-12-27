import AppleKit
import Darwin
import Foundation

/// An override is a separate one-shot request. It is never a send/reply option.
struct MessagesNotifyAnywayRequest: Codable, Sendable {
    let chat: Int64
    let message: Int64
    let fingerprint: Data

    func encoded() throws -> Data {
        guard chat > 0, message > 0, fingerprint.count == 32 else { throw MessagesAXNavigationError.targetDrift }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func binding() throws -> WorkerResolvedAction {
        let bytes = try encoded()
        let digest = try AppleAutomationJournal.targetDigest(
            forOpaqueIdentifier: String(decoding: bytes, as: UTF8.self))
        let subject = WorkerObservedTargetBinding(operationType: .notifyAnyway,
            conversationDigest: try AppleAutomationJournal.targetDigest(
                forOpaqueIdentifier: "notify-v1:\(chat):\(fingerprint.base64EncodedString())"),
            messageDigest: digest, partDigest: nil,
            minimumEvidence: .init(targetHash: digest, targetLength: bytes.count))
        return try WorkerResolvedAction(target: subject) { _ in
            try WorkerCommand(name: "messages.notify-anyway", payload: bytes)
        }
    }

    func load(path: String, deadline: WorkerDeadline, notified: Bool = false) throws -> MessagesNotifyAnywayTarget {
        let saved = try MessagesNotifyAnywayTarget.read(path: path, chat: chat, message: message,
                                                        deadline: deadline, notified: notified)
        guard saved.target.fingerprint == fingerprint else { throw MessagesAXNavigationError.targetDrift }
        return saved
    }

    func verify(_ before: MessagesNotifyAnywayObservation, path: String, deadline: WorkerDeadline) throws {
        let after = try load(path: path, deadline: deadline, notified: true)
        guard before.change(to: after.observation) == .recorded else { throw MessagesAXNavigationError.targetDrift }
    }
}

struct MessagesNotifyAnywayWorker: WorkerOperation {
    let payload: MessagesNotifyAnywayRequest

    static func operation(for command: WorkerCommand) -> Self? {
        guard command.name == "messages.notify-anyway", let bytes = command.payload, bytes.count <= 256,
              let data = try? JSONDecoder().decode(MessagesNotifyAnywayRequest.self, from: bytes),
              (try? data.encoded()) == bytes else { return nil }
        return Self(payload: data)
    }

    /// Only the read may repeat. An error at any point after the press
    /// leaves the serialized request unverified, including on timeout.
    static func transition(from initial: MessagesNotifyAnywayObservation,
                           press: () throws -> Void,
                           observe: () throws -> MessagesNotifyAnywayObservation,
                           wait: () throws -> Void) throws {
        guard initial.deliveredQuietly, !initial.notifiedRecipient else { throw MessagesAXNavigationError.targetDrift }
        try press()
        while true {
            switch initial.change(to: try observe()) {
            case .recorded: return
            case .unchanged: try wait()
            case .inconsistent, .ineligible: throw MessagesAXNavigationError.targetDrift
            }
        }
    }

    struct Budget {
        let dispatch: WorkerDeadline
        let marker: WorkerDeadline
        let verification: WorkerDeadline

        init(_ deadline: WorkerDeadline) {
            // Each full target read can use eight seconds. Keep separate
            // windows for the worker and parent, including their AX scans.
            verification = deadline.reserving(nanoseconds: 15_000_000_000)
            marker = verification.reserving(nanoseconds: 15_000_000_000)
            dispatch = marker.reserving(nanoseconds: 4_000_000_000)
        }
    }

    func run(_ request: WorkerRequest, deadline: WorkerDeadline) throws -> WorkerOperationResult {
        guard request.command == (try payload.binding()).command else { return .refused }
        let path = ChatDB.defaultPath()
        let budget = Budget(deadline)
        let work = budget.dispatch
        try checkMessagesAXDeadline(work)
        let before = try payload.load(path: path, deadline: work)
        let view = try MessagesStateView(target: before.target, deadline: work)
        let anchor = view.anchor
        let button = try MessagesNotifyAnywayButton.capture(anchor: anchor, deadline: work)
        try Self.transition(from: before.observation, press: {
            _ = try payload.load(path: path, deadline: work)
            try view.check(work)
            try button.press(anchor: anchor, deadline: work) {
                let window = try MessagesAXNavigator(driver: view.driver)
                    .uniqueRootWindow(process: anchor.process, deadline: work)
                guard window.sameIdentity(as: anchor.window) else { throw MessagesAXNavigationError.targetDrift }
                try anchor.requireDraft("", driver: view.driver, deadline: work)
                guard getppid() == request.parent.pid, !Task.isCancelled,
                      try view.driver.messagesProcessIsFrontmost(anchor.process, deadline: work),
                      try view.driver.focusedElement(in: anchor.process, deadline: work)?
                        .sameIdentity(as: anchor.field) == true else { throw WorkerProtocolError.cancelled }
            }
        }, observe: {
            try MessagesNotifyAnywayObservation.read(databasePath: path, chat: .rowid(payload.chat),
                message: .rowid(payload.message), deadline: budget.marker,
                isCancelled: { Task.isCancelled })
        }, wait: {
            try checkMessagesAXDeadline(budget.marker)
            Thread.sleep(forTimeInterval: 0.15)
        })
        try payload.verify(before.observation, path: path, deadline: budget.verification)
        try view.check(budget.verification)
        try button.requireGone(anchor: anchor, deadline: budget.verification)
        try checkMessagesAXDeadline(budget.verification)
        return .ack
    }
}
