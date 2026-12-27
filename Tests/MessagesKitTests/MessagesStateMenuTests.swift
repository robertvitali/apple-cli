import ApplicationServices
import AppleKit
import Foundation
import Testing
@testable import MessagesKit

struct MessagesStateMenuTests {
    private final class Node: MessagesAXElement, MessagesStateMenuMarkReading {
        let roleName: String
        var id: String?
        var title: String?
        var pid: Int32 = 42
        var available: Bool? = true
        var marked: Bool?
        var actionNames = [kAXPressAction]
        var presses: [String] = []
        var pressError: MessagesAXNavigationError?
        weak var owner: Node?
        var nodes: [Node] = []

        init(_ role: String, id: String? = nil, title: String? = nil) {
            roleName = role
            self.id = id
            self.title = title
        }

        func setChildren(_ children: [Node]) {
            nodes = children
            for child in children { child.owner = self }
        }

        func sameIdentity(as other: any MessagesAXElement) -> Bool {
            self === (other as? Node)
        }

        func role(deadline: WorkerDeadline) throws -> String { roleName }
        func identifier(deadline: WorkerDeadline) throws -> String? { id }
        func axTitle(deadline: WorkerDeadline) throws -> String? { title }
        func axDescription(deadline: WorkerDeadline) throws -> String? { nil }
        func axValue(deadline: WorkerDeadline) throws -> String? { nil }
        func candidateValueText(deadline: WorkerDeadline) throws -> String? { nil }
        func subrole(deadline: WorkerDeadline) throws -> String? { nil }
        func enabled(deadline: WorkerDeadline) throws -> Bool? { available }
        func selected(deadline: WorkerDeadline) throws -> Bool? { nil }
        func window(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { nil }
        func directWindows(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { [] }
        func parent(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { owner }
        func processIdentifier(deadline: WorkerDeadline) throws -> Int32? { pid }
        func valueSettable(deadline: WorkerDeadline) throws -> Bool? { false }
        func actions(deadline: WorkerDeadline) throws -> [String] { actionNames }

        func children(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
            guard nodes.count <= limit else { throw MessagesAXNavigationError.traversalLimit }
            return nodes
        }

        func childrenInNavigationOrder(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement]? { nil }
        func linkedElements(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { [] }

        func setValue(_ value: String, deadline: WorkerDeadline) throws {
            Issue.record("Unexpected AX value write")
            throw MessagesAXNavigationError.axFailure
        }

        func performAction(named name: String, deadline: WorkerDeadline) throws {
            presses.append(name)
            if let pressError { throw pressError }
        }

        func stateMenuChecked(deadline: WorkerDeadline) throws -> Bool {
            guard let marked else { throw MessagesAXNavigationError.unknownAXValue }
            return marked
        }
    }

    private final class Fixture: MessagesReplyComposerAXDriving {
        let root = Node("AXApplication")
        let bar = Node("AXMenuBar")
        let heading = Node("AXMenuBarItem", id: "com.messages.conversationsmenu", title: "Conversation")
        let menu = Node("AXMenu")
        let read: Node
        let mute = Node("AXMenuItem", id: "hide_alerts", title: "Hide Alerts")
        let markAll = Node("AXMenuItem", id: "mark_all_as_read", title: "Mark All as Read")

        var identity = MessagesAXProcessIdentity(
            pid: 42, bundleURL: URL(fileURLWithPath: "/example/Messages.app"),
            launchDate: Date(timeIntervalSince1970: 0))
        var frontmost = true

        init(unread: Bool = false, muted: Bool = false) {
            read = Node("AXMenuItem", id: "mark_as_unread",
                        title: unread ? "Mark as Read" : "Mark as Unread")
            mute.marked = muted
            root.setChildren([bar])
            bar.setChildren([heading])
            heading.setChildren([menu])
            menu.setChildren([markAll, mute, read])
        }

        var process: MessagesAXProcess {
            MessagesAXProcess(identity: identity, root: root)
        }

        var presses: [String] {
            [root, bar, heading, menu, read, mute, markAll].flatMap(\.presses)
        }

        func capture() throws -> MessagesStateMenu {
            try MessagesStateMenu.capture(driver: self, process: process,
                                          deadline: .millisecondsFromNow(5000))
        }

        func press(_ action: MessagesStateAction, captured: MessagesStateMenu,
                   checkTarget: () throws -> Void = {}) throws {
            try captured.press(action, driver: self, process: process,
                               deadline: .millisecondsFromNow(5000), checkTarget: checkTarget)
        }

        func checkAccessibilityTrusted(prompt: Bool) -> Bool { true }

        func openMessages(url: URL, deadline: WorkerDeadline) throws -> MessagesAXProcess {
            Issue.record("Unexpected Messages navigation")
            throw MessagesAXNavigationError.axFailure
        }

        func openMessages(url: URL, deadline: WorkerDeadline,
                          inspectExisting: (MessagesAXProcess) throws -> [any MessagesAXElement]) throws -> MessagesAXProcess {
            try openMessages(url: url, deadline: deadline)
        }

        func canonicalMessagesProcess(deadline: WorkerDeadline) throws -> MessagesAXProcess { process }

        func messagesProcessIsFrontmost(_ process: MessagesAXProcess, deadline: WorkerDeadline) throws -> Bool {
            frontmost
        }

        func focusedElement(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { nil }

        func focusedElement(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
            nil
        }

        func verifyChooserBuild(_ identity: MessagesAXProcessIdentity) throws {}
        func replyMenuBar(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> any MessagesAXElement { bar }
        func replyActionTitles(deadline: WorkerDeadline) throws -> [String] { [] }
        func normalComposePlaceholders(deadline: WorkerDeadline) throws -> [String] { [] }
        func replyTranscriptDescription(deadline: WorkerDeadline) throws -> String? { nil }
    }

    @Test(arguments: MessagesStateAction.allCases)
    func pressesOnlyRequestedControl(action: MessagesStateAction) throws {
        let initial = MessagesStateSnapshot(unread: action == .read, muted: action == .unmute)
        let fixture = Fixture(unread: initial.unread, muted: initial.muted)
        let captured = try fixture.capture()
        #expect(captured.state == initial)

        var checks = 0
        try fixture.press(action, captured: captured) {
            #expect(fixture.presses.isEmpty)
            checks += 1
        }

        #expect(checks == 2)
        #expect(fixture.read.presses == (action.isMute ? [] : [kAXPressAction]))
        #expect(fixture.mute.presses == (action.isMute ? [kAXPressAction] : []))
        #expect(fixture.markAll.presses.isEmpty)
        #expect(fixture.presses == [kAXPressAction])

        // A fresh state observation may encounter rebuilt menu elements.
        let expected = initial.applying(action)
        let read = Node("AXMenuItem", id: expected.unread ? "mark_as_read" : "mark_as_unread",
                        title: expected.unread ? "Mark as Read" : "Mark as Unread")
        let mute = Node("AXMenuItem", id: "hide_alerts", title: "Hide Alerts")
        mute.marked = expected.muted
        fixture.menu.setChildren([read, fixture.markAll, mute])
        #expect(try fixture.capture().state == expected)
    }

    @Test(arguments: MessagesStateAction.allCases)
    func alreadySatisfiedActionDoesNotPress(action: MessagesStateAction) throws {
        let fixture = Fixture(unread: action == .unread, muted: action == .mute)
        let captured = try fixture.capture()
        try fixture.press(action, captured: captured)
        #expect(fixture.presses.isEmpty)
    }

    @Test func markAllCannotSubstituteForReadCommand() {
        let fixture = Fixture()
        fixture.menu.setChildren([fixture.markAll, fixture.mute])
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try fixture.capture()
        }

        fixture.markAll.id = "mark_as_unread"
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try fixture.capture()
        }
        #expect(fixture.presses.isEmpty)
    }

    @Test func invalidCommandEvidenceIsRefused() {
        let faults: [(Fixture) -> Void] = [
            { $0.read.id = "untrusted_command" },
            { $0.read.id = "mark_all_as_read" },
            { $0.read.id = "mark_as_read" },
            { $0.read.title = "Mark as Unread…" },
            { $0.mute.id = "untrusted_command" },
            { $0.mute.title = "Hide Alerts for Conversation" },
            { $0.mute.marked = nil },
            { $0.read.available = false },
            { $0.mute.available = nil },
            { $0.read.actionNames = [] },
            { $0.mute.actionNames = [kAXPressAction, kAXPressAction] }
        ]
        for fault in faults {
            let fixture = Fixture()
            fault(fixture)
            #expect(throws: MessagesAXNavigationError.unknownAXValue) {
                try fixture.capture()
            }
            #expect(fixture.presses.isEmpty)
        }
    }

    @Test func ambiguousDirectControlsAreRefused() {
        let fixture = Fixture()
        let duplicate = Node("AXMenuItem", id: "mark_as_unread", title: "Mark as Unread")
        fixture.menu.setChildren([fixture.read, fixture.mute, duplicate])
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try fixture.capture()
        }

        let duplicateMute = Node("AXMenuItem", id: "hide_alerts", title: "Hide Alerts")
        duplicateMute.marked = false
        fixture.menu.setChildren([fixture.read, fixture.mute, duplicateMute])
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try fixture.capture()
        }

        fixture.menu.setChildren([fixture.read, fixture.mute])
        let heading = Node("AXMenuBarItem", id: "com.messages.conversationsmenu", title: "Conversation")
        fixture.bar.setChildren([fixture.heading, heading])
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try fixture.capture()
        }
        #expect(fixture.presses.isEmpty)
    }

    @Test func nestedCommandCannotSubstituteForDirectControl() {
        let fixture = Fixture()
        let submenu = Node("AXMenu")
        submenu.setChildren([fixture.read])
        fixture.menu.setChildren([fixture.markAll, fixture.mute, submenu])
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try fixture.capture()
        }
        #expect(fixture.presses.isEmpty)
    }

    @Test func nativeMenuContainersAcceptOnlyLocalGroupParents() throws {
        let fx = Fixture()
        let wrapper = Node("AXGroup")
        fx.bar.owner = wrapper
        fx.menu.owner = wrapper
        let original = try fx.capture()
        wrapper.pid += 1
        #expect(throws: MessagesAXNavigationError.targetDrift) { try fx.press(.mute, captured: original) }
        wrapper.pid -= 1
        fx.mute.owner = wrapper
        #expect(throws: MessagesAXNavigationError.targetDrift) { try fx.press(.mute, captured: original) }
        #expect(fx.presses.isEmpty)
    }

    @Test func replacedCommandWithIdenticalValuesIsRefused() throws {
        let fixture = Fixture()
        let captured = try fixture.capture()
        let replacement = Node("AXMenuItem", id: fixture.read.id, title: fixture.read.title)

        fixture.menu.setChildren([fixture.markAll, replacement, fixture.mute])
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fixture.press(.unread, captured: captured)
        }
        #expect(fixture.presses.isEmpty)
        #expect(replacement.presses.isEmpty)
    }

    @Test func replacedMenuWithIdenticalCommandsIsRefused() throws {
        let fixture = Fixture()
        let captured = try fixture.capture()
        let replacement = Node("AXMenu")
        replacement.setChildren([fixture.markAll, fixture.read, fixture.mute])
        fixture.heading.setChildren([replacement])

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fixture.press(.unread, captured: captured)
        }
        #expect(fixture.presses.isEmpty)
        #expect(replacement.presses.isEmpty)
    }

    @Test func changedComplementaryStateIsRefused() throws {
        let fixture = Fixture()
        let captured = try fixture.capture()
        fixture.mute.marked = true

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fixture.press(.unread, captured: captured)
        }
        #expect(fixture.presses.isEmpty)
    }

    @Test func changedReadCommandIdentifierIsRefused() throws {
        let fixture = Fixture(unread: true)
        let captured = try fixture.capture()
        fixture.read.id = "mark_as_read"

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fixture.press(.read, captured: captured)
        }
        #expect(fixture.presses.isEmpty)
    }

    @Test func changedEnablementOrOwnershipIsRefused() throws {
        let faults: [(Fixture) -> Void] = [
            { $0.read.available = false },
            { $0.mute.available = false },
            { $0.read.pid = 43 },
            { $0.menu.pid = 43 },
            { $0.heading.owner = $0.root },
            { $0.mute.owner = $0.heading },
            { $0.frontmost = false }
        ]

        for fault in faults {
            let fixture = Fixture()
            let captured = try fixture.capture()
            fault(fixture)
            #expect(throws: (any Error).self) {
                try fixture.press(.unread, captured: captured)
            }
            #expect(fixture.presses.isEmpty)
        }
    }

    @Test func targetCheckCanVetoDispatch() throws {
        let fixture = Fixture()
        let captured = try fixture.capture()
        var checks = 0

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fixture.press(.unread, captured: captured) {
                checks += 1
                if checks == 2 { throw MessagesAXNavigationError.targetDrift }
            }
        }
        #expect(fixture.presses.isEmpty)
    }

    @Test func targetCheckCannotAuthorizeChangedMenu() throws {
        let fixture = Fixture()
        let captured = try fixture.capture()

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fixture.press(.unread, captured: captured) {
                fixture.read.title = "Mark as Read"
            }
        }
        #expect(fixture.presses.isEmpty)
    }

    @Test func failedPressIsNeverRepeated() throws {
        let fixture = Fixture()
        let captured = try fixture.capture()
        fixture.read.pressError = .axFailure

        #expect(throws: MessagesAXNavigationError.axFailure) {
            try fixture.press(.unread, captured: captured)
        }
        #expect(fixture.presses == [kAXPressAction])
    }

    @Test func onlyAdvertisedNoValueAndExactCheckMarkAreAccepted() throws {
        #expect(try !LiveAXElement.checkedStateMenuMark(
            advertised: true, status: .noValue, value: nil))
        #expect(try LiveAXElement.checkedStateMenuMark(
            advertised: true, status: .success, value: "\u{2713}" as NSString))

        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedStateMenuMark(
                advertised: false, status: .noValue, value: nil)
        }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedStateMenuMark(
                advertised: true, status: .attributeUnsupported, value: nil)
        }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedStateMenuMark(
                advertised: true, status: .success, value: nil)
        }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedStateMenuMark(
                advertised: true, status: .success, value: NSNumber(value: 1))
        }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedStateMenuMark(
                advertised: true, status: .success, value: "" as NSString)
        }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedStateMenuMark(
                advertised: true, status: .success, value: "\u{2717}" as NSString)
        }
        #expect(throws: MessagesAXNavigationError.axFailure) {
            try LiveAXElement.checkedStateMenuMark(
                advertised: true, status: .cannotComplete, value: nil)
        }
    }
}
