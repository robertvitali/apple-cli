import AppleKit
import Foundation
import Testing
@testable import MessagesKit

struct MessagesNotifyAnywayButtonTests {
    private final class Node: MessagesAXElement {
        let roleName: String
        var id: String?
        var text: String?
        var title: String?
        var actionNames: [String] = []
        var available: Bool? = true
        var shown = true
        var pid: Int32 = 42
        var presses: [String] = []
        var pressError: MessagesAXNavigationError?
        weak var owner: Node?
        var nodes: [Node] = []

        init(_ role: String, id: String? = nil, text: String? = nil) {
            roleName = role
            self.id = id
            self.text = text
        }

        func setChildren(_ children: [Node]) {
            for old in nodes where old.owner === self { old.owner = nil }
            nodes = children
            for child in children { child.owner = self }
        }

        func sameIdentity(as other: any MessagesAXElement) -> Bool {
            self === (other as? Node)
        }

        func role(deadline: WorkerDeadline) throws -> String { roleName }
        func identifier(deadline: WorkerDeadline) throws -> String? { id }
        func axDescription(deadline: WorkerDeadline) throws -> String? { nil }
        func axTitle(deadline: WorkerDeadline) throws -> String? { title }
        func axValue(deadline: WorkerDeadline) throws -> String? { text }
        func candidateValueText(deadline: WorkerDeadline) throws -> String? { text }
        func subrole(deadline: WorkerDeadline) throws -> String? { nil }
        func enabled(deadline: WorkerDeadline) throws -> Bool? { available }
        func selected(deadline: WorkerDeadline) throws -> Bool? { nil }
        func valueSettable(deadline: WorkerDeadline) throws -> Bool? { false }
        func actions(deadline: WorkerDeadline) throws -> [String] { actionNames }
        func parent(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { owner }
        func processIdentifier(deadline: WorkerDeadline) throws -> Int32? { pid }

        func window(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
            var current = owner
            for _ in 0..<32 {
                guard let node = current else { return nil }
                if node.roleName == "AXWindow" { return node }
                current = node.owner
            }
            throw MessagesAXNavigationError.traversalLimit
        }

        func children(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
            guard nodes.count <= limit else {
                throw MessagesAXNavigationError.traversalLimit
            }
            return nodes
        }

        func directWindows(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { [] }
        func childrenInNavigationOrder(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement]? { nil }
        func linkedElements(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { [] }

        func setValue(_ value: String, deadline: WorkerDeadline) throws {
            Issue.record("Unexpected value mutation")
            throw MessagesAXNavigationError.axFailure
        }

        func performAction(named name: String, deadline: WorkerDeadline) throws {
            presses.append(name)
            if let pressError { throw pressError }
        }
    }

    private final class Fixture {
        let root = Node("AXApplication")
        let window = Node("AXWindow")
        let panel = Node("AXGroup")
        let transcript = Node("AXCollection", id: "TranscriptCollectionView")
        let row = Node("AXCell")
        let host = Node("AXGroup", id: "Sticker")
        let bubble = Node("AXTextArea", id: "CKBalloonTextView", text: "Example message")
        let field = Node("AXTextField", id: "messageBodyField")
        let parent = Node("AXGroup")
        let quietRow = Node("AXGroup")
        let quiet = Node("AXStaticText", text: "Alice: avisos silenciados")
        let buttonRow = Node("AXGroup")
        let button = Node("AXButton")

        var labels = MessagesActivityIndicators.Labels(
            windowTitle: "Alice", quiet: "%@: avisos silenciados", button: "Avisar ahora")

        init() {
            root.setChildren([window])
            window.setChildren([panel])
            panel.setChildren([transcript, parent])
            parent.setChildren([field])
            host.setChildren([bubble])
            row.setChildren([host])
            quietRow.setChildren([quiet])
            button.title = "Avisar ahora"
            button.actionNames = ["AXPress"]
            buttonRow.setChildren([button])
            transcript.setChildren([row, quietRow, buttonRow])
        }

        var anchor: MessagesTypingAX {
            MessagesTypingAX(
                visible: { element, _, _ in (element as? Node)?.shown == true },
                process: .init(identity: .init(
                    pid: 42, bundleURL: URL(fileURLWithPath: "/example/Messages.app"),
                    launchDate: Date(timeIntervalSince1970: 0)), root: root),
                window: window, transcript: transcript, bubble: bubble, field: field,
                parent: parent, panel: panel, text: "Example message")
        }

        var deadline: WorkerDeadline { .millisecondsFromNow(5_000) }

        func capture(retaining prior: MessagesNotifyAnywayButton? = nil) throws -> MessagesNotifyAnywayButton {
            try MessagesNotifyAnywayButton.capture(anchor: anchor, deadline: deadline,
                                                   retaining: prior) { _, _ in self.labels }
        }

        func press(_ captured: MessagesNotifyAnywayButton,
                   check: () throws -> Void = {}) throws {
            try captured.press(anchor: anchor, deadline: deadline, check: check)
        }
    }

    @Test func exactTerminalControl() throws {
        let f = Fixture()
        let captured = try f.capture()
        try f.press(captured) {
            #expect(f.button.presses.isEmpty)
        }
        #expect(f.button.presses == ["AXPress"])
        #expect(f.quiet.presses.isEmpty)
        #expect(f.bubble.presses.isEmpty)

        f.transcript.setChildren([f.row, f.quietRow])
        try captured.requireGone(anchor: f.anchor, deadline: f.deadline)

        f.transcript.setChildren([f.row])
        try captured.requireGone(anchor: f.anchor, deadline: f.deadline)
    }

    @Test func buttonWithoutQuietLabel() throws {
        let f = Fixture()
        f.transcript.setChildren([f.row, f.buttonRow])
        let captured = try f.capture()
        try f.press(captured)
        #expect(f.button.presses == ["AXPress"])
    }

    @Test func competingMessageRowsAreRefused() {
        for trailing in [true, false] {
            let f = Fixture()
            let newer = Node("AXCell")
            let host = Node("AXGroup", id: "Sticker")
            host.setChildren([Node("AXTextArea", id: "CKBalloonTextView", text: "Another message")])
            newer.setChildren([host])
            f.transcript.setChildren(trailing
                ? [f.row, f.quietRow, f.buttonRow, newer]
                : [f.row, newer, f.buttonRow])

            #expect(throws: (any Error).self) { try f.capture() }
            #expect(f.button.presses.isEmpty)
        }
    }

    @Test func unknownOrAmbiguousControlsAreRefused() {
        let faults: [(Fixture) -> Void] = [
            { $0.labels = .init() },
            { $0.button.title = "Different action" },
            { $0.button.title = nil },
            { $0.button.text = "Different action" },
            { $0.button.shown = false },
            { $0.button.available = nil },
            { $0.button.actionNames = [] },
            { $0.button.actionNames = ["AXPress", "AXPress"] },
            { $0.button.pid = 43 },
            { $0.button.owner = $0.parent },
            { $0.buttonRow.id = "message-row" },
            { $0.buttonRow.actionNames = ["AXPress"] },
            { $0.buttonRow.text = "Unrelated content" },
            { $0.buttonRow.setChildren([$0.button, Node("AXStaticText")]) },
            { $0.button.setChildren([Node("AXGroup")]) },
            { $0.quiet.text = "Different status" },
            { $0.transcript.setChildren([$0.row, $0.buttonRow, $0.buttonRow]) },
            { $0.transcript.setChildren([$0.row, $0.quietRow]) }
        ]

        for fault in faults {
            let f = Fixture()
            fault(f)
            #expect(throws: (any Error).self) { try f.capture() }
            #expect(f.button.presses.isEmpty)
        }
    }

    @Test func replacementControlCannotBePressed() throws {
        let f = Fixture()
        let captured = try f.capture()
        let replacement = Node("AXButton")
        replacement.title = f.button.title
        replacement.actionNames = ["AXPress"]
        f.buttonRow.setChildren([replacement])

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try f.capture(retaining: captured)
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try f.press(captured)
        }
        #expect(f.button.presses.isEmpty)
        #expect(replacement.presses.isEmpty)
    }

    @Test func finalCheckCanVetoDispatch() throws {
        let f = Fixture()
        let captured = try f.capture()
        var checks = 0

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try f.press(captured) {
                checks += 1
                if checks == 2 { throw MessagesAXNavigationError.targetDrift }
            }
        }
        #expect(checks == 2)
        #expect(f.button.presses.isEmpty)
    }

    @Test(arguments: [true, false])
    func relocatedOrRecreatedOverrideDoesNotProveDisappearance(retained: Bool) throws {
        let f = Fixture()
        let earlier = Node("AXCell")
        f.transcript.setChildren([earlier, f.row, f.buttonRow])
        let captured = try f.capture()
        try f.press(captured)
        f.transcript.setChildren([earlier, f.row])
        let moved = retained ? f.button : Node("AXButton")
        moved.title = retained ? nil : f.button.title
        earlier.setChildren([moved])
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try captured.requireGone(anchor: f.anchor, deadline: f.deadline)
        }
        #expect(f.button.presses == ["AXPress"])
    }

    @Test(arguments: [true, false])
    func duplicateButtonAnywhereInWindowVetoesPress(inTranscript: Bool) throws {
        let f = Fixture()
        let earlier = Node("AXCell")
        f.transcript.setChildren([earlier, f.row, f.buttonRow])
        let captured = try f.capture()
        let other = Node("AXButton")
        other.title = f.button.title
        other.actionNames = ["AXPress"]
        if inTranscript {
            earlier.setChildren([other])
        } else {
            f.panel.setChildren([f.transcript, f.parent, other])
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) { try f.press(captured) }
        #expect(f.button.presses.isEmpty && other.presses.isEmpty)
        #expect(throws: MessagesAXNavigationError.targetDrift) { try f.capture() }
    }

    @Test(arguments: ["button", "row", "label", "bubble", "host", "transcript"])
    func sharedNativeObjectHasNoUniqueOwner(edge: String) throws {
        let f = Fixture()
        let earlier = Node("AXCell")
        f.transcript.setChildren([earlier, f.row, f.quietRow, f.buttonRow])
        let captured = try f.capture()
        // Add a second forward edge but leave AXParent on the expected path.
        let aliases = ["button": f.button, "row": f.buttonRow, "label": f.quiet,
                       "bubble": f.bubble, "host": f.host, "transcript": f.transcript]
        earlier.nodes.append(try #require(aliases[edge]))
        #expect(throws: (any Error).self) { try f.press(captured) }
        #expect(f.button.presses.isEmpty)
        #expect(throws: (any Error).self) { try f.capture() }
    }

    @Test(arguments: ["transcript", "field", "message", "sheet", "dialog"])
    func competingAnchorAtDispatchStopsOverride(kind: String) throws {
        let f = Fixture()
        let captured = try f.capture()
        let extra: Node
        switch kind {
        case "transcript": extra = Node("AXCollection", id: "TranscriptCollectionView")
        case "field": extra = Node("AXTextField", id: "messageBodyField")
        case "message": extra = Node("AXTextArea", id: "CKBalloonTextView", text: f.bubble.text)
        case "sheet": extra = Node("AXSheet")
        default: extra = Node("AXDialog")
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try f.press(captured) {
                f.panel.setChildren([f.transcript, f.parent, extra])
            }
        }
        #expect(f.button.presses.isEmpty)
        #expect(throws: MessagesAXNavigationError.targetDrift) { try f.capture() }
    }

    @Test func absenceRequiresOriginalTerminalRow() throws {
        let f = Fixture()
        let captured = try f.capture()

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try captured.requireGone(anchor: f.anchor, deadline: f.deadline)
        }

        f.transcript.setChildren([f.row, Node("AXCell")])
        #expect(throws: (any Error).self) {
            try captured.requireGone(anchor: f.anchor, deadline: f.deadline)
        }

        let replacement = Node("AXCell")
        replacement.setChildren([f.host])
        f.transcript.setChildren([replacement])
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try captured.requireGone(anchor: f.anchor, deadline: f.deadline)
        }
    }

    @Test func failedDispatchCannotBeRetried() throws {
        let f = Fixture()
        let captured = try f.capture()
        f.button.pressError = .axFailure

        #expect(throws: MessagesAXNavigationError.axFailure) {
            try f.press(captured)
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try f.press(captured)
        }

        let retained = try f.capture(retaining: captured)
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try f.press(retained)
        }
        #expect(f.button.presses == ["AXPress"])
    }
}
