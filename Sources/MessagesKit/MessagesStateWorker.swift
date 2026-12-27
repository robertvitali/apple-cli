import AppleKit
import Darwin
import Foundation

enum MessagesStateAction: String, Codable, Sendable, CaseIterable {
    case read, unread, mute, unmute

    var isMute: Bool { self == .mute || self == .unmute }
}

struct MessagesStateSnapshot: Codable, Equatable, Sendable {
    let unread: Bool
    let muted: Bool

    func requires(_ action: MessagesStateAction) -> Bool { self != applying(action) }

    func applying(_ action: MessagesStateAction) -> Self {
        switch action {
        case .read, .unread: return .init(unread: action == .unread, muted: muted)
        case .mute, .unmute: return .init(unread: unread, muted: action == .mute)
        }
    }
}

struct MessagesStateRequest: Codable, Sendable {
    let chat: Int64
    let message: Int64
    let fingerprint: Data
    let action: MessagesStateAction
    let before: MessagesStateSnapshot

    func encoded() throws -> Data {
        guard chat > 0, message > 0, fingerprint.count == 32 else { throw MessagesAXNavigationError.targetDrift }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func binding() throws -> WorkerResolvedAction {
        let bytes = try encoded()
        let identity = try WorkerObservedTargetBinding(
            operationType: action.isMute ? .muteState : .readState,
            conversationDigest: AppleAutomationJournal.targetDigest(
                forOpaqueIdentifier: "state-v1:\(chat):\(message):\(fingerprint.base64EncodedString())"),
            messageDigest: nil, partDigest: nil,
            minimumEvidence: .init(targetHash: AppleAutomationJournal.targetDigest(
                forOpaqueIdentifier: String(decoding: bytes, as: UTF8.self)), targetLength: bytes.count))
        return try WorkerResolvedAction(target: identity) { _ in try WorkerCommand(name: "messages.state", payload: bytes) }
    }

    func target(path: String, deadline: WorkerDeadline) throws -> MessagesTypingTarget {
        let current = try MessagesTypingTarget.read(path: path, chat: chat, message: message,
            deadline: deadline, checkUniqueText: true) { scope, identity in
            try MessagesStateScope.validate(scope, identity: identity, action: action, deadline: deadline)
        }
        guard current.fingerprint == fingerprint else { throw MessagesAXNavigationError.targetDrift }
        return current
    }
}

/// The command observes an already-open chat. It never selects a sidebar row,
/// opens a deep link, changes focus, or drives a transcript to mark it read.
struct MessagesStateView {
    let driver: any MessagesReplyComposerAXDriving
    let anchor: MessagesTypingAX

    init(target: MessagesTypingTarget, deadline: WorkerDeadline) throws {
        let live = LiveMessagesReplyComposerAXDriver()
        self.driver = live
        self.anchor = try MessagesTypingAX.capture(text: target.text, driver: live, deadline: deadline)
        try anchor.requireDraft("", driver: live, deadline: deadline)
    }

    func check(_ deadline: WorkerDeadline) throws {
        try anchor.recheck(driver, deadline)
        try anchor.requireDraft("", driver: driver, deadline: deadline)
        guard try driver.messagesProcessIsFrontmost(anchor.process, deadline: deadline),
              try driver.focusedElement(in: anchor.process, deadline: deadline)?.sameIdentity(as: anchor.field) == true
        else { throw MessagesAXNavigationError.targetDrift }
    }

    func observe(_ deadline: WorkerDeadline) throws -> MessagesStateMenu {
        try check(deadline)
        let menu = try MessagesStateMenu.capture(driver: driver, process: anchor.process, deadline: deadline)
        try check(deadline)
        return menu
    }
}

struct MessagesStateWorker: WorkerOperation {
    let payload: MessagesStateRequest

    static func operation(for command: WorkerCommand) -> Self? {
        guard command.name == "messages.state", let bytes = command.payload, bytes.count <= 512,
              let data = try? JSONDecoder().decode(MessagesStateRequest.self, from: bytes),
              (try? data.encoded()) == bytes, data.before.requires(data.action) else { return nil }
        return Self(payload: data)
    }

    // A failed observation after dispatch must never trigger a second action.
    static func transition(_ request: MessagesStateRequest, initial: MessagesStateSnapshot,
                           press: () throws -> Void, observed: () throws -> MessagesStateSnapshot) throws {
        guard initial == request.before, initial.requires(request.action) else { throw MessagesAXNavigationError.targetDrift }
        try press()
        guard try observed() == initial.applying(request.action) else { throw MessagesAXNavigationError.targetDrift }
    }

    func run(_ request: WorkerRequest, deadline: WorkerDeadline) throws -> WorkerOperationResult {
        guard request.command == (try payload.binding()).command else { return .refused }
        let path = ChatDB.defaultPath()
        let work = deadline.reserving(nanoseconds: 6_000_000_000)
        let target = try payload.target(path: path, deadline: work)
        let view = try MessagesStateView(target: target, deadline: work)
        let menu = try view.observe(work)
        try Self.transition(payload, initial: menu.state, press: {
            _ = try payload.target(path: path, deadline: work)
            try view.check(work)
            try menu.press(payload.action, driver: view.driver, process: view.anchor.process, deadline: work) {
                try view.anchor.requireDraft("", driver: view.driver, deadline: work)
                guard try view.driver.messagesProcessIsFrontmost(view.anchor.process, deadline: work),
                      try view.driver.focusedElement(in: view.anchor.process, deadline: work)?
                        .sameIdentity(as: view.anchor.field) == true else { throw MessagesAXNavigationError.targetDrift }
                guard getppid() == request.parent.pid, !Task.isCancelled else { throw WorkerProtocolError.cancelled }
            }
        }, observed: {
            // Allow the application to publish the state change. Only an
            // unchanged prior state may be observed again within this window.
            let bound = deadline.capped(millisecondsFromNow: 4_000)
            while true {
                let updated = try view.observe(bound).state
                if updated != payload.before { return updated }
                try checkMessagesAXDeadline(bound)
                Thread.sleep(forTimeInterval: 0.1)
            }
        })
        return .ack
    }
}
