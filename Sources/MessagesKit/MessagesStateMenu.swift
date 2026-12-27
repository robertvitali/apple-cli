import ApplicationServices
import AppleKit
import Foundation

protocol MessagesStateMenuMarkReading {
    func stateMenuChecked(deadline: WorkerDeadline) throws -> Bool
}

extension LiveAXElement: MessagesStateMenuMarkReading {
    func stateMenuChecked(deadline: WorkerDeadline) throws -> Bool {
        func prepare() throws {
            try checkMessagesAXDeadline(deadline)
            let timeout = Float(min(0.30, Double(deadline.remainingNanoseconds) / 2_000_000_000))
            guard timeout > 0, AXUIElementSetMessagingTimeout(element, timeout) == .success else {
                throw MessagesAXNavigationError.axFailure
            }
            try checkMessagesAXDeadline(deadline)
        }

        let attribute = "AXMenuItemMarkChar"
        try prepare()
        var names: CFArray?
        let namesStatus = AXUIElementCopyAttributeNames(element, &names)
        try checkMessagesAXDeadline(deadline)
        guard namesStatus == .success, let names, CFArrayGetCount(names) <= 128 else {
            throw MessagesAXNavigationError.unknownAXValue
        }
        let attributes = try (names as [AnyObject]).map {
            try Self.checkedString($0, limit: 2048)
        }
        guard attributes.filter({ $0 == attribute }).count == 1 else {
            throw MessagesAXNavigationError.unknownAXValue
        }

        try prepare()
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        try checkMessagesAXDeadline(deadline)
        return try Self.checkedStateMenuMark(advertised: true, status: status, value: value)
    }

    static func checkedStateMenuMark(advertised: Bool, status: AXError, value: CFTypeRef?) throws -> Bool {
        guard advertised else { throw MessagesAXNavigationError.unknownAXValue }

        switch status {
        case .noValue:
            guard value == nil else { throw MessagesAXNavigationError.unknownAXValue }
            return false
        case .success:
            guard let value,
                  try checkedString(value, limit: 8) == "\u{2713}" else {
                throw MessagesAXNavigationError.unknownAXValue
            }
            return true
        case .attributeUnsupported, .notImplemented:
            throw MessagesAXNavigationError.unknownAXValue
        default:
            throw MessagesAXNavigationError.axFailure
        }
    }
}

struct MessagesStateMenu {
    let state: MessagesStateSnapshot

    // Native AX identifiers. Titles alone cannot authorize a command.
    private enum Identifier: String {
        case mark_as_read, mark_as_unread, hide_alerts
    }

    private struct Command {
        let element: any MessagesAXElement
        let identifier: Identifier?
        let title: String?

        func matches(_ other: Self) -> Bool {
            element.sameIdentity(as: other.element) &&
                identifier == other.identifier && title == other.title
        }
    }

    private let process: MessagesAXProcess
    private let bar: any MessagesAXElement
    private let heading: any MessagesAXElement
    private let menu: any MessagesAXElement
    private let readCommand: Command
    private let muteCommand: Command

    static func capture(driver: any MessagesReplyComposerAXDriving, process: MessagesAXProcess,
                        deadline: WorkerDeadline) throws -> Self {
        let navigator = MessagesAXNavigator(driver: driver)
        try navigator.checkProcess(process, deadline: deadline)
        guard try process.root.role(deadline: deadline) == kAXApplicationRole,
              try process.root.processIdentifier(deadline: deadline) == process.identity.pid,
              try driver.messagesProcessIsFrontmost(process, deadline: deadline) else {
            throw MessagesAXNavigationError.targetDrift
        }

        let bar = try driver.replyMenuBar(in: process, deadline: deadline)
        try requireNode(bar, role: kAXMenuBarRole, parent: process.root,
                        pid: process.identity.pid, deadline: deadline)

        let headings = try bar.children(limit: 64, deadline: deadline).filter {
            let identifier = try $0.identifier(deadline: deadline)
            let title = try $0.axTitle(deadline: deadline)
            return identifier == "com.messages.conversationsmenu" || title == "Conversation"
        }
        guard headings.count == 1, let heading = headings.first,
              try heading.identifier(deadline: deadline) == "com.messages.conversationsmenu",
              try heading.axTitle(deadline: deadline) == "Conversation",
              try heading.enabled(deadline: deadline) == true else {
            throw MessagesAXNavigationError.unknownAXValue
        }
        try requireNode(heading, role: kAXMenuBarItemRole, parent: bar,
                        pid: process.identity.pid, deadline: deadline)

        let menus = try heading.children(limit: 1, deadline: deadline)
        guard menus.count == 1, let menu = menus.first else {
            throw MessagesAXNavigationError.unknownAXValue
        }
        try requireNode(menu, role: kAXMenuRole, parent: heading,
                        pid: process.identity.pid, deadline: deadline)

        let children = try menu.children(limit: 128, deadline: deadline)
        guard children.count <= 128 else { throw MessagesAXNavigationError.traversalLimit }
        let commands = try children.map {
            Command(element: $0, identifier: try $0.identifier(deadline: deadline).flatMap(Identifier.init(rawValue:)),
                    title: try $0.axTitle(deadline: deadline))
        }

        let readCommands = commands.filter {
            $0.identifier == .mark_as_read || $0.identifier == .mark_as_unread ||
                $0.title == "Mark as Read" || $0.title == "Mark as Unread"
        }
        let muteCommands = commands.filter {
            $0.identifier == .hide_alerts || $0.title == "Hide Alerts"
        }

        guard readCommands.count == 1, let read = readCommands.first,
              muteCommands.count == 1, let mute = muteCommands.first,
              !read.element.sameIdentity(as: mute.element),
              mute.identifier == .hide_alerts, mute.title == "Hide Alerts" else {
            throw MessagesAXNavigationError.unknownAXValue
        }

        let unread: Bool
        switch (read.identifier, read.title) {
        case (.mark_as_unread, "Mark as Unread"):
            unread = false
        case (.mark_as_read, "Mark as Read"), (.mark_as_unread, "Mark as Read"):
            unread = true
        default:
            throw MessagesAXNavigationError.unknownAXValue
        }

        for command in [read, mute] {
            try requireNode(command.element, role: kAXMenuItemRole, parent: menu,
                            pid: process.identity.pid, deadline: deadline)
            guard try command.element.enabled(deadline: deadline) == true,
                  try command.element.actions(deadline: deadline)
                    .filter({ $0 == kAXPressAction }).count == 1 else {
                throw MessagesAXNavigationError.unknownAXValue
            }
        }

        guard let markReader = mute.element as? any MessagesStateMenuMarkReading else {
            throw MessagesAXNavigationError.unknownAXValue
        }
        let muted = try markReader.stateMenuChecked(deadline: deadline)
        try navigator.checkProcess(process, deadline: deadline)
        guard try driver.messagesProcessIsFrontmost(process, deadline: deadline) else {
            throw MessagesAXNavigationError.targetDrift
        }

        return Self(state: MessagesStateSnapshot(unread: unread, muted: muted),
                    process: process, bar: bar, heading: heading, menu: menu,
                    readCommand: read, muteCommand: mute)
    }

    func press(_ action: MessagesStateAction, driver: any MessagesReplyComposerAXDriving,
               process: MessagesAXProcess, deadline: WorkerDeadline,
               checkTarget: () throws -> Void) throws {
        guard self.process.identity == process.identity,
              self.process.root.sameIdentity(as: process.root) else {
            throw MessagesAXNavigationError.targetDrift
        }

        try checkTarget()
        let current = try Self.capture(driver: driver, process: process, deadline: deadline)
        guard state == current.state,
              bar.sameIdentity(as: current.bar),
              heading.sameIdentity(as: current.heading),
              menu.sameIdentity(as: current.menu),
              readCommand.matches(current.readCommand),
              muteCommand.matches(current.muteCommand) else {
            throw MessagesAXNavigationError.targetDrift
        }

        // The caller revalidates the target and empty foreground composer
        // after the menu reads. AX offers no atomic check-and-press operation.
        try checkTarget()
        try checkMessagesAXDeadline(deadline)

        guard state.requires(action) else { return }

        let command = action.isMute ? current.muteCommand : current.readCommand
        try command.element.performAction(named: kAXPressAction, deadline: deadline)
    }

    // Messages may publish an AXGroup as the reverse parent of the bar
    // or menu. Their forward links come directly from AXMenuBar and the
    // heading's sole child. The heading and commands need exact parents.
    private static func owns(_ owner: any MessagesAXElement, parent: any MessagesAXElement,
                             role: String, pid: Int32, deadline: WorkerDeadline) throws -> Bool {
        if owner.sameIdentity(as: parent) { return true }
        guard role == kAXMenuBarRole || role == kAXMenuRole,
              try owner.processIdentifier(deadline: deadline) == pid else { return false }
        return try owner.role(deadline: deadline) == kAXGroupRole
    }

    private static func requireNode(_ element: any MessagesAXElement, role: String,
                                    parent: any MessagesAXElement, pid: Int32,
                                    deadline: WorkerDeadline) throws {
        guard try element.role(deadline: deadline) == role,
              try element.processIdentifier(deadline: deadline) == pid,
              let owner = try element.parent(deadline: deadline),
              try owns(owner, parent: parent, role: role, pid: pid, deadline: deadline) else {
            throw MessagesAXNavigationError.targetDrift
        }
    }
}
