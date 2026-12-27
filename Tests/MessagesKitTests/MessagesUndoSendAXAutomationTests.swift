import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite struct MessagesUndoSendAXAutomationTests {
    private typealias Snapshot = MessagesUndoSendTargetSnapshot.Snapshot
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_010)

    private func snapshot() throws -> Snapshot {
        let text = "apple-cli-test this is a test please ignore"
        let body = NSMutableAttributedString(string: text)
        body.addAttribute(
            .init("__kIMMessagePartAttributeName"),
            value: NSNumber(value: 0),
            range: NSRange(location: 0, length: text.utf16.count))

        let observation = MessagesUndoSendObservation.Snapshot(
            identity: .init(
                chatRowid: 3, chatGUID: "synthetic-chat", chatStyle: 45,
                messageRowid: 60, messageGUID: "synthetic-undo",
                sentDateRaw: 800_000_000_000_000_000,
                participantHandles: ["alice@example.com"]),
            hasExclusiveChatMembership: true,
            isFromMe: .value(1),
            isSent: .value(1),
            schedule: .init(type: .value(0), state: .value(0)),
            error: .value(0),
            dateEdited: .value(0),
            dateRetracted: .value(0),
            serviceUTF8: .value(Data("iMessage".utf8)),
            balloonBundleUTF8: .null,
            subjectUTF8: .null,
            textUTF8: .null,
            attributedBody: .value(NSArchiver.archivedData(withRootObject: body)),
            summaryInfo: .null)

        let part = try MessagesUndoSendPart.resolve(
            observation, partIndex: 0, deadline: .millisecondsFromNow(5000))
        return .init(
            part: part, attachments: [],
            selectedAttachment: nil, canVerifyBaseline: true)
    }

    @Test func retractsOnlyInIsolatedWindowAndWaitsForRemoval() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        var removalWaits = 0

        fx.isolated.host.onPerform = {}
        fx.onPause = { [unowned fx] in
            guard fx.log.entries == [fx.openAttempt, fx.undoAttempt] else { return }
            removalWaits += 1
            fx.isolated.transcript.detach(fx.isolated.host)
        }

        try fx.run(baseline)

        let expectedURL = try NativeMessagesURL.message(
            messageGUID: baseline.part.observation.identity.messageGUID,
            nativePartIndex: 0, nativePartGUID: nil)
        #expect(fx.openedURLs == [expectedURL])
        #expect(fx.revalidations == 4)
        #expect(removalWaits == 1)
        #expect(fx.log.entries == [fx.openAttempt, fx.undoAttempt, fx.closeAttempt])
        #expect(fx.isolated.transcript.nodes.isEmpty)
        #expect(fx.main.transcript.nodes.first === fx.main.host)
        #expect(fx.root.nodes.count == 1)
        #expect(fx.root.nodes.first === fx.main.window)
    }

    enum Drift: CaseIterable, Sendable {
        case isolatedTargetReplaced
        case mainTargetReplaced
        case mainWindowReplaced
        case changedDraft
        case duplicateBubble
        case duplicateAction
        case expiredEligibility
        case windowFocusSwitched
        case applicationFocusLost
        case focusedOriginal, stacked, unreadable, missingAction, nonmodalEditor
    }

    @Test(arguments: Drift.allCases)
    func refusesDriftBeforeRetraction(drift: Drift) throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.run(baseline) { boundary in
                guard boundary == 3 else { return }
                switch drift {
                case .isolatedTargetReplaced:
                    fx.isolated.replaceBubble()
                case .mainTargetReplaced:
                    fx.main.replaceBubble()
                case .mainWindowReplaced:
                    fx.root.detach(fx.main.window)
                    let replacement = UndoSendAXNode("AXWindow", log: fx.log)
                    replacement.subroleName = "AXStandardWindow"
                    fx.root.attach(replacement)
                case .changedDraft:
                    fx.isolated.field.text = "synthetic draft"
                case .duplicateBubble:
                    fx.isolated.addDuplicateBubble()
                case .duplicateAction:
                    fx.isolated.host.actionNames.append("Name:Undo Send")
                case .expiredEligibility:
                    fx.clock = now.addingTimeInterval(120)
                case .windowFocusSwitched:
                    fx.main.window.isMain = true
                    fx.isolated.window.isMain = false
                case .focusedOriginal:
                    fx.focusedOriginal = true
                case .stacked:
                    fx.isolated.host.attach(UndoSendAXNode("AXTextArea", log: fx.log,
                        id: "CKBalloonTextView", text: "other"))
                case .unreadable:
                    let node = UndoSendAXNode("AXTextArea", log: fx.log, id: "CKBalloonTextView")
                    node.unreadable = true
                    fx.isolated.transcript.attach(node)
                case .missingAction:
                    fx.isolated.host.actionNames = []
                case .nonmodalEditor:
                    fx.isolated.window.attach(UndoSendAXNode("AXTextField", log: fx.log, text: "draft"))
                case .applicationFocusLost:
                    fx.frontmost = false
                }
            }
        }

        switch drift {
        case .focusedOriginal, .windowFocusSwitched, .applicationFocusLost, .expiredEligibility:
            #expect(fx.revalidations == 4)
        default: #expect(fx.revalidations == 3)
        }
        #expect(fx.log.entries == [fx.openAttempt])
    }

    @Test(arguments: ["unknown", "empty", "anotherUnknown", "unexpectedRole"])
    func uncertainSidebarNeverOpensAnotherWindow(change: String) throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        let list = try #require(fx.row.parentNode)
        fx.row.isSelected = false
        switch change {
        case "unknown": fx.row.isSelected = nil
        case "empty": list.detach(fx.row)
        case "anotherUnknown": list.attach(UndoSendAXNode("AXStaticText", log: fx.log))
        default:
            let button = UndoSendAXNode("AXButton", log: fx.log)
            button.isSelected = false
            list.attach(button)
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) { try fx.run(baseline) }
        #expect(fx.log.entries.isEmpty)
    }

    @Test func noSelectedRowOpensFocusedConversationAndRechecksIsolatedTarget() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        fx.row.isSelected = false
        try fx.run(baseline)
        #expect(fx.log.entries == [fx.command.entry("AXPress"), fx.undoAttempt, fx.closeAttempt])
    }

    @Test(arguments: ["wrongTitle", "disabled", "competing", "changed", "wrongWindow", "wrongText"])
    func unselectedSidebarStillRequiresUniqueCommandAndExactWindow(change: String) throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        fx.row.isSelected = false
        switch change {
        case "wrongTitle": fx.command.title = "Other"
        case "disabled": fx.command.available = false
        case "competing": fx.command.parentNode?.attach(UndoSendAXNode(
            "AXMenuItem", log: fx.log, id: "open_conversation_in_new_window"))
        case "wrongWindow": fx.isolated.window.title = "Another conversation"
        case "wrongText": fx.isolated.bubble.text = "Other"
        default: break
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.run(baseline) { check in
                if check == 2 && change == "changed" { fx.row.isSelected = true }
            }
        }
        let opened = change == "wrongWindow" || change == "wrongText"
        #expect(fx.log.entries == (opened ? [fx.command.entry("AXPress")] : []))
    }

    @Test func missingIsolatedWindowDoesNotFallBackToMain() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        fx.row.onPerform = {}

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.run(baseline)
        }

        #expect(fx.log.entries == [fx.openAttempt])
        #expect(fx.root.nodes.count == 1)
        #expect(fx.root.nodes.first === fx.main.window)
        #expect(fx.stage == .isolation)
        #expect(fx.main.transcript.nodes.first === fx.main.host)
    }

    enum RevalidationFailure: Error {
        case changed
    }

    @Test(arguments: [1, 2, 3, 4])
    func failedRevalidationPreventsNextEffect(boundary: Int) throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)

        #expect(throws: RevalidationFailure.changed) {
            try fx.run(baseline) { check in
                if check == boundary { throw RevalidationFailure.changed }
            }
        }

        #expect(fx.revalidations == boundary)
        #expect(fx.openedURLs.count == (boundary == 1 ? 0 : 1))
        #expect(fx.log.entries == (boundary >= 3 ? [fx.openAttempt] : []))
    }

    enum LateChange: CaseIterable {
        case sidebar, transcript, editor, duplicate
    }

    @Test(arguments: LateChange.allCases)
    func isolationChangesDuringFinalStoredCheck(change: LateChange) throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        let scene = fx.isolated
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.run(baseline) { check in
                guard check == 4 else { return }
                switch change {
                case .sidebar:
                    scene.window.attach(UndoSendAXNode("AXGroup", log: fx.log, id: "ConversationList"))
                case .editor:
                    scene.window.attach(UndoSendAXNode("AXTextField", log: fx.log, text: "draft"))
                case .duplicate:
                    scene.addDuplicateBubble()
                case .transcript:
                    let new = UndoSendAXNode("AXCollection", log: fx.log, id: "TranscriptCollectionView")
                    scene.transcript.detach(scene.host)
                    scene.window.detach(scene.transcript)
                    scene.window.attach(new)
                    new.attach(scene.host)
                }
            }
        }
        #expect(fx.revalidations == 4)
        #expect(fx.log.entries == [fx.openAttempt])
    }

    @Test(arguments: [1, 2])
    func storeCommitDuringFinalIsolationScanRefuses(bubbleRead: Int) throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        var committed = false
        var reads = 0
        #expect(throws: (any Error).self) {
            try fx.run(baseline) { check in
                guard check == 4, let store = fx.database else { return }
                fx.isolated.bubble.onValue = {
                    reads += 1
                    guard reads == bubbleRead else { return }
                    do {
                        try store.exec("CREATE TABLE changed_during_scan (id INTEGER)")
                        committed = true
                    } catch { Issue.record("Failed to commit synthetic change") }
                }
            }
        }
        #expect(committed)
        #expect(fx.log.entries == [fx.openAttempt])
    }

    @Test func storageChangesDuringLastScan() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        var changed = false
        #expect(throws: RevalidationFailure.changed) {
            try fx.run(baseline) { check in
                if check == 3 { fx.isolated.bubble.onValue = { changed = true } }
                if changed { throw RevalidationFailure.changed }
            }
        }
        #expect(changed)
        #expect(fx.log.entries == [fx.openAttempt])
    }

    @Test func sidebarAppearingAfterRetractionPreservesWindow() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        fx.isolated.host.onPerform = { [unowned fx] in
            fx.isolated.transcript.detach(fx.isolated.host)
            fx.isolated.window.attach(UndoSendAXNode("AXGroup", log: fx.log, id: "ConversationList"))
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) { try fx.run(baseline) }
        #expect(fx.log.entries == [fx.openAttempt, fx.undoAttempt])
        #expect(fx.root.nodes.count == 2)
    }

    @Test func onlyFixedStagesSurviveWorkerFiltering() {
        for stage in MessagesUndoSendStage.allCases {
            #expect(WorkerOperationResult.failed(stage.rawValue).detail == stage.rawValue)
            #expect(WorkerOperationResult.failed(stage.rawValue + "-extra").detail == nil)
        }
    }

    @Test func expiredDeadlinePreventsNavigation() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)

        #expect(throws: MessagesAXNavigationError.deadlineExpired) {
            try fx.run(baseline, deadline: .millisecondsFromNow(0))
        }

        #expect(fx.openedURLs.isEmpty)
        #expect(fx.revalidations == 0)
        #expect(fx.log.entries.isEmpty)
    }

    @Test func failedSubmissionIsNeverRetriedEvenAfterRemoval() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)

        fx.isolated.host.onPerform = { [unowned fx] in
            fx.isolated.transcript.detach(fx.isolated.host)
            throw MessagesAXNavigationError.axFailure
        }

        #expect(throws: MessagesAXNavigationError.axFailure) {
            try fx.run(baseline)
        }

        #expect(fx.log.entries == [fx.openAttempt, fx.undoAttempt])
        #expect(fx.stage == .dispatch)
        #expect(fx.isolated.transcript.nodes.isEmpty)
        #expect(fx.root.nodes.count == 2)
    }

    @Test func ignoredCloseIsNeverRetried() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        fx.isolated.close.onPerform = {}
        #expect(throws: MessagesAXNavigationError.targetDrift) { try fx.run(baseline) }
        #expect(fx.stage == .cleanup)
        #expect(fx.log.entries == [fx.openAttempt, fx.undoAttempt, fx.closeAttempt])
    }

    @Test func unconfirmedRemovalNeverRetriesOrClosesWindow() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)
        fx.isolated.host.onPerform = {}

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.run(baseline)
        }

        #expect(fx.log.entries == [fx.openAttempt, fx.undoAttempt])
        #expect(fx.isolated.transcript.nodes.first === fx.isolated.host)
        #expect(fx.root.nodes.count == 2)
    }

    @Test func draftAppearingAfterRetractionPreventsWindowClosure() throws {
        let baseline = try snapshot()
        let fx = UndoSendAXFixture(text: baseline.part.fullText, now: now)

        fx.isolated.host.onPerform = { [unowned fx] in
            fx.isolated.transcript.detach(fx.isolated.host)
            fx.isolated.field.text = "synthetic draft"
        }

        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.run(baseline)
        }

        #expect(fx.log.entries == [fx.openAttempt, fx.undoAttempt])
        #expect(fx.isolated.field.text == "synthetic draft")
        #expect(fx.root.nodes.count == 2)
    }
}

private final class UndoSendAXLog {
    struct Entry: Equatable {
        let target: ObjectIdentifier
        let action: String
    }

    var entries: [Entry] = []
}

private final class UndoSendAXFixture: MessagesAXProcessDriving {
    let log = UndoSendAXLog()
    let root: UndoSendAXNode
    let main: UndoSendAXWindow
    let isolated: UndoSendAXWindow
    let row: UndoSendAXNode
    let bar: UndoSendAXNode
    let command: UndoSendAXNode
    weak var database: ChatFixture?
    var clock: Date
    var frontmost = true
    var focusedOriginal = false
    var openedURLs: [URL] = []
    var revalidations = 0
    var stage = MessagesUndoSendStage.preflight
    var onPause: (() -> Void)?

    init(text: String, now: Date) {
        clock = now
        root = UndoSendAXNode("AXApplication", log: log)
        main = UndoSendAXWindow(text: text, log: log)
        isolated = UndoSendAXWindow(text: text, log: log)
        row = UndoSendAXNode("AXStaticText", log: log)
        bar = UndoSendAXNode("AXMenuBar", log: log)
        let file = UndoSendAXNode("AXMenuBarItem", log: log, id: "com.apple.menu.file")
        let menu = UndoSendAXNode("AXMenu", log: log)
        command = UndoSendAXNode("AXMenuItem", log: log, id: "open_conversation_in_new_window")
        command.title = "Open Conversation in New Window"
        command.actionNames = ["AXPress"]
        bar.attach(file)
        file.attach(menu)
        menu.attach(command)

        let sidebar = UndoSendAXNode("AXList", log: log, id: "ConversationList")
        row.isSelected = true
        row.actionNames = ["Name:Open in New Window"]
        root.attach(main.window)
        main.window.attach(sidebar)
        sidebar.attach(row)
        main.window.isMain = true

        row.onPerform = { [unowned self] in
            root.attach(isolated.window)
            main.window.isMain = false
            isolated.window.isMain = true
        }
        command.onPerform = row.onPerform
        isolated.host.onPerform = { [unowned self] in
            isolated.transcript.detach(isolated.host)
        }
        isolated.close.onPerform = { [unowned self] in
            root.detach(isolated.window)
            isolated.window.isMain = false
            main.window.isMain = true
        }
    }

    var openAttempt: UndoSendAXLog.Entry { row.entry("Name:Open in New Window") }
    var undoAttempt: UndoSendAXLog.Entry { isolated.host.entry("Name:Undo Send") }
    var closeAttempt: UndoSendAXLog.Entry { isolated.close.entry("AXPress") }

    func run(
        _ baseline: MessagesUndoSendTargetSnapshot.Snapshot,
        deadline: WorkerDeadline = .millisecondsFromNow(5000),
        revalidate: (Int) throws -> Void = { _ in }
    ) throws {
        let store = try ChatFixture()
        defer { withExtendedLifetime(store) {} }
        database = store
        let automation = MessagesUndoSendAXAutomation(
            driver: self, databasePath: store.path,
            resolveTitles: { deadline in
                try MessagesEditActionTitles.resolve(deadline: deadline) {
                    [
                        "edit.button": "Edit",
                        "editing.confirm.button": "Send edit",
                        "editing.reject.button": "Cancel edit"
                    ][$0]
                }
            },
            menuBar: { _, _ in self.bar },
            record: { self.stage = $0 },
            now: { self.clock },
            pause: { _ in self.onPause?() })

        try automation.perform(baseline: baseline, deadline: deadline) {
            revalidations += 1
            try revalidate(revalidations)
        }
    }

    var process: MessagesAXProcess {
        .init(
            identity: .init(
                pid: 123,
                bundleURL: URL(fileURLWithPath: "/Applications/Messages.app"),
                launchDate: Date(timeIntervalSince1970: 1)),
            root: root)
    }

    func checkAccessibilityTrusted(prompt: Bool) -> Bool { true }

    func openMessages(url: URL, deadline: WorkerDeadline) throws -> MessagesAXProcess {
        openedURLs.append(url)
        return process
    }

    func canonicalMessagesProcess(deadline: WorkerDeadline) throws -> MessagesAXProcess {
        process
    }

    func messagesProcessIsFrontmost(
        _ process: MessagesAXProcess, deadline: WorkerDeadline
    ) throws -> Bool {
        frontmost
    }

    func focusedElement(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        isolated.window.isMain && !focusedOriginal ? isolated.field : main.field
    }
}

private final class UndoSendAXWindow {
    let window: UndoSendAXNode
    let transcript: UndoSendAXNode
    let host: UndoSendAXNode
    let bubble: UndoSendAXNode
    let field: UndoSendAXNode
    let close: UndoSendAXNode

    init(text: String, log: UndoSendAXLog) {
        window = UndoSendAXNode("AXWindow", log: log)
        window.title = "Synthetic conversation"
        window.subroleName = "AXStandardWindow"
        transcript = UndoSendAXNode("AXCollection", log: log, id: "TranscriptCollectionView")
        host = UndoSendAXNode("AXGroup", log: log, id: "Sticker")
        host.actionNames = ["Name:Undo Send"]
        bubble = UndoSendAXNode("AXTextArea", log: log, id: "CKBalloonTextView", text: text)
        field = UndoSendAXNode("AXTextField", log: log, id: "messageBodyField")
        close = UndoSendAXNode("AXButton", log: log)
        close.subroleName = "AXCloseButton"
        close.actionNames = ["AXPress"]

        window.attach(transcript)
        window.attach(field)
        window.attach(close)
        transcript.attach(host)
        host.attach(bubble)
    }

    func replaceBubble() {
        host.detach(bubble)
        host.attach(UndoSendAXNode(
            "AXTextArea", log: host.log, id: "CKBalloonTextView", text: bubble.text))
    }

    func addDuplicateBubble() {
        let duplicate = UndoSendAXNode("AXGroup", log: host.log, id: "Sticker")
        duplicate.actionNames = host.actionNames
        transcript.attach(duplicate)
        duplicate.attach(UndoSendAXNode(
            "AXTextArea", log: host.log, id: "CKBalloonTextView", text: bubble.text))
    }
}

private final class UndoSendAXNode: MessagesAXElement {
    let roleName: String
    let log: UndoSendAXLog
    let id: String?
    var text: String
    var title: String?
    var subroleName: String?
    var isMain = false
    var isSelected: Bool?
    var actionNames: [String] = []
    var onPerform: (() throws -> Void)?
    weak var owner: UndoSendAXNode?
    weak var parentNode: UndoSendAXNode?
    var nodes: [UndoSendAXNode] = []

    init(_ role: String, log: UndoSendAXLog, id: String? = nil, text: String = "") {
        roleName = role
        self.log = log
        self.id = id
        self.text = text
    }

    func attach(_ node: UndoSendAXNode) {
        nodes.append(node)
        node.parentNode = self
        node.owner = roleName == "AXWindow" ? self : owner
    }

    func detach(_ node: UndoSendAXNode) {
        nodes.removeAll { $0 === node }
        node.parentNode = nil
        node.owner = nil
    }

    func entry(_ action: String) -> UndoSendAXLog.Entry {
        .init(target: ObjectIdentifier(self), action: action)
    }

    func sameIdentity(as other: any MessagesAXElement) -> Bool {
        (other as? UndoSendAXNode) === self
    }

    func role(deadline: WorkerDeadline) throws -> String { roleName }
    func identifier(deadline: WorkerDeadline) throws -> String? { id }
    func axDescription(deadline: WorkerDeadline) throws -> String? { nil }
    var unreadable = false
    var onValue: (() -> Void)?
    func axValue(deadline: WorkerDeadline) throws -> String? {
        onValue?()
        return unreadable ? nil : text
    }
    func candidateValueText(deadline: WorkerDeadline) throws -> String? { text }
    func axTitle(deadline: WorkerDeadline) throws -> String? { title }
    func subrole(deadline: WorkerDeadline) throws -> String? { subroleName }
    var available = true
    func enabled(deadline: WorkerDeadline) throws -> Bool? { available }
    func selected(deadline: WorkerDeadline) throws -> Bool? { isSelected }
    func mainWindow(deadline: WorkerDeadline) throws -> Bool? { isMain }
    func window(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { owner }
    func parent(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { parentNode }
    func processIdentifier(deadline: WorkerDeadline) throws -> Int32? { 123 }
    func valueSettable(deadline: WorkerDeadline) throws -> Bool? { id == "messageBodyField" }
    func actions(deadline: WorkerDeadline) throws -> [String] { actionNames }

    func directWindows(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        try children(limit: limit, deadline: deadline)
    }

    func children(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        guard nodes.count <= limit else { throw MessagesAXNavigationError.traversalLimit }
        return nodes
    }

    func childrenInNavigationOrder(
        limit: Int, deadline: WorkerDeadline
    ) throws -> [any MessagesAXElement]? { nil }

    func linkedElements(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        []
    }

    func bodyValueEvidence(deadline: WorkerDeadline) throws -> MessagesAXBodyValueEvidence {
        .init(
            valueKind: .string(text.utf16.count),
            characterCount: text.utf16.count, placeholder: nil)
    }

    func bodyTextSnapshot(deadline: WorkerDeadline) throws -> MessagesAXBodyTextSnapshot {
        try .init(text: text, characterCount: text.utf16.count)
    }

    func setValue(_ value: String, deadline: WorkerDeadline) throws {
        log.entries.append(entry("setValue"))
        text = value
    }

    func performAction(named name: String, deadline: WorkerDeadline) throws {
        log.entries.append(entry(name))
        guard actionNames.contains(name) else { throw MessagesAXNavigationError.axFailure }
        try onPerform?()
    }
}
