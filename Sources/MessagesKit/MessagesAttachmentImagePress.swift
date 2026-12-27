import AppleKit
import Foundation

/// Require an already open transcript. Never fall through to URL navigation
/// or another press if any part of this evidence is missing or has changed.
struct MessagesAttachmentImagePress {
    let driver: any MessagesReactionAXDriving
    let identity: MessagesAttachmentImageIdentity
    private let drift = MessagesAXNavigationError.targetDrift

    static func matches(_ description: String?, name: String) -> Bool {
        guard let description, description.utf8.count <= 2048, !name.isEmpty,
              description.components(separatedBy: name).count == 2 else { return false }
        return description.range(of: ", " + name + ", ", options: .literal) != nil
    }

    /// The existing selected-part route does not require neighboring files.
    /// Choose a route before any action, and never switch after a refusal.
    static func needsNeighbors(name: String, driver: any MessagesReactionAXDriving,
                               deadline: WorkerDeadline) throws -> Bool {
        // No process or no windows is a normal cold start. Failed or
        // ambiguous discovery must not be interpreted as absence.
        guard let process = try driver.runningMessagesProcess(deadline: deadline) else { return false }
        let nav = MessagesAXNavigator(driver: driver)
        guard try !nav.conversationWindows(process: process, deadline: deadline).isEmpty else { return false }
        let scope = try nav.captureWindowTranscript(process: process, deadline: deadline)
        let buttons = try nav.collect(from: scope.transcript, window: scope.window, traversalPolicy: .childrenOnly,
                                      deadline: deadline) { element, role, _ in
            guard role == "AXButton" else { return false }
            return try matches(element.axDescription(deadline: deadline), name: name)
        }
        guard buttons.count <= 1 else { throw MessagesAXNavigationError.ambiguousSelectedMessage }
        guard let button = buttons.first else { return false }
        guard let selected = try button.selected(deadline: deadline) else { throw MessagesAXNavigationError.unknownAXValue }
        return !selected
    }

    private struct Snapshot {
        let route: MessagesAXRoute
        let buttons: [any MessagesAXElement]
        let groups: [any MessagesAXElement]

        func agrees(with other: Self) -> Bool {
            route.window.sameIdentity(as: other.route.window) &&
            route.transcript.sameIdentity(as: other.route.transcript) &&
            buttons.elementsEqual(other.buttons) { $0.sameIdentity(as: $1) } &&
            groups.elementsEqual(other.groups) { $0.sameIdentity(as: $1) }
        }
    }

    private func capture(_ process: MessagesAXProcess, titles: [String], deadline: WorkerDeadline) throws -> Snapshot {
        let navigator = MessagesAXNavigator(driver: driver)
        let scope = try navigator.captureWindowTranscript(process: process, deadline: deadline)
        let names = [identity.previous, identity.name, identity.next]
        // Account for every occurrence, even a misleading copy on another
        // button or in another group. A match must be a physical parent/child pair.
        var matching: [any MessagesAXElement] = []
        _ = try navigator.collect(from: scope.transcript, window: scope.window, traversalPolicy: .childrenOnly,
                                  deadline: deadline) { element, role, _ in
            let selected = try element.selected(deadline: deadline)
            guard selected != true else { throw drift }
            if selected == nil {
                let actions = try element.actions(deadline: deadline)
                guard role != "AXButton", !actions.contains(where: { action in
                    titles.contains { MessagesReactionAXAutomation.matchesAction(action, title: $0) }
                }) else { throw MessagesAXNavigationError.unknownAXValue }
            }
            if let text = try element.axDescription(deadline: deadline), names.contains(where: { text.contains($0) }) {
                matching.append(element)
            }
            return false
        }
        guard matching.count == 6 else { throw drift }

        var buttons: [any MessagesAXElement] = []
        var groups: [any MessagesAXElement] = []
        for group in try scope.transcript.children(limit: 256, deadline: deadline) {
            guard try group.role(deadline: deadline) == "AXGroup" else { continue }
            let children = try group.children(limit: 256, deadline: deadline)
            for button in children where try button.role(deadline: deadline) == "AXButton" {
                guard matching.contains(where: { button.sameIdentity(as: $0) }) else {
                    if (1...2).contains(buttons.count) { throw drift }
                    continue
                }
                guard buttons.count < names.count, children.count == 1,
                      matching.contains(where: { group.sameIdentity(as: $0) }),
                      try group.parent(deadline: deadline)?.sameIdentity(as: scope.transcript) == true,
                      try button.parent(deadline: deadline)?.sameIdentity(as: group) == true,
                      try button.children(limit: 1, deadline: deadline).isEmpty,
                      try Self.matches(button.axDescription(deadline: deadline), name: names[buttons.count]),
                      try Self.matches(group.axDescription(deadline: deadline), name: names[buttons.count])
                else { throw drift }
                groups.append(group)
                buttons.append(button)
            }
        }
        guard buttons.count == 3, matching.allSatisfy({ element in
            (buttons + groups).filter { $0.sameIdentity(as: element) }.count == 1
        }) else { throw drift }
        let route = MessagesAXRoute(process: process, window: scope.window, transcript: scope.transcript,
                                    selected: buttons[1])
        try route.proveDescendant(scope.transcript, of: scope.window, deadline: deadline)
        for button in buttons { try route.proveDescendant(button, of: scope.transcript, deadline: deadline) }
        guard try driver.messagesProcessIsFrontmost(process, deadline: deadline) else { throw drift }
        return Snapshot(route: route, buttons: buttons, groups: groups)
    }

    func perform(deadline: WorkerDeadline, diagnostic: MessagesAttachmentDiagnostic,
                 revalidate: () throws -> Bool) throws {
        diagnostic.record(.trust)
        guard driver.checkAccessibilityTrusted(prompt: false) else { throw MessagesAttachmentAXPress.Failure.accessibilityDenied }
        let process = try driver.canonicalMessagesProcess(deadline: deadline)
        diagnostic.record(.titles)
        let titles = try MessagesReactionActionTitleResolver.canonicalize(driver.reactActionTitles(deadline: deadline))
        guard !titles.isEmpty else { throw drift }
        diagnostic.record(.route)
        let first = try capture(process, titles: titles, deadline: deadline)
        diagnostic.record(.revalidation)
        guard try revalidate() else { throw drift }
        diagnostic.record(.route)
        let last = try capture(process, titles: titles, deadline: deadline)
        guard first.agrees(with: last) else { throw drift }
        let button = last.route.selected
        diagnostic.record(.actions)
        let actions = try button.actions(deadline: deadline)
        guard actions.filter({ $0 == "AXPress" }).count == 1,
              actions.filter({ action in titles.contains { MessagesReactionAXAutomation.matchesAction(action, title: $0) } }).count == 1,
              try button.enabled(deadline: deadline) == true, try button.selected(deadline: deadline) == false,
              try Self.matches(button.axDescription(deadline: deadline), name: identity.name)
        else { throw MessagesAttachmentAXPress.Failure.pressUnavailable }
        diagnostic.record(.frontmost)
        guard try driver.messagesProcessIsFrontmost(process, deadline: deadline) else { throw drift }
        try checkMessagesAXDeadline(deadline)
        diagnostic.record(.press)
        try button.performAction(named: "AXPress", deadline: deadline)
        diagnostic.record(.postPressProcess)
        try MessagesAXNavigator(driver: driver).checkProcess(process, deadline: deadline)
    }
}
