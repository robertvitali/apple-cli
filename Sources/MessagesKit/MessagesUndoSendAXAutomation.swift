import AppleKit
import Foundation

/// The AX action is context-sensitive. Always use a separate, retained
/// conversation window. Matching text and title cannot prove a native GUID.
struct MessagesUndoSendAXAutomation {
    typealias Element = any MessagesAXElement
    let driver: any MessagesAXProcessDriving
    let databasePath: String
    var resolveTitles: (WorkerDeadline) throws -> MessagesEditActionTitles = {
        try MessagesEditActionTitles.live(deadline: $0)
    }
    var menuBar: (MessagesAXProcess, WorkerDeadline) throws -> Element? = { process, deadline in
        try (process.root as? LiveAXElement)?.menuBar(deadline: deadline)
    }
    var record: (MessagesUndoSendStage) -> Void = { _ in }
    var now: () -> Date = Date.init
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }

    private var navigator: MessagesAXNavigator { MessagesAXNavigator(driver: driver) }
    private var drift: MessagesAXNavigationError { .targetDrift }

    func perform(baseline: MessagesUndoSendTargetSnapshot.Snapshot, deadline: WorkerDeadline,
                 revalidate: () throws -> Void) throws {
        try MessagesUndoSendRestrictions.check(baseline)
        let url = try NativeMessagesURL.message(messageGUID: baseline.part.observation.identity.messageGUID,
            nativePartIndex: 0, nativePartGUID: nil)
        let text = baseline.part.fullText
        func checkpoint() throws {
            try Task.checkCancellation()
            try checkMessagesAXDeadline(deadline)
            guard baseline.satisfiesStoredPreconditions(at: now()) else { throw drift }
        }
        try checkpoint()
        guard driver.checkAccessibilityTrusted(prompt: false) else { throw MessagesAXNavigationError.axFailure }
        let titles = try resolveTitles(deadline)
        let process = try driver.canonicalMessagesProcess(deadline: deadline)
        let main = try navigator.uniqueRootWindow(process: process, deadline: deadline)
        try revalidate()
        try MessagesEditEditorOwnership(navigator: navigator, titles: titles)
            .requireInactive(process: process, window: main, deadline: deadline)
        try windows(process, original: main, isolated: nil, deadline: deadline)
        try checkpoint()
        record(.navigation)
        let opened = try driver.openMessages(url: url, deadline: deadline)
        guard process.identity == opened.identity, process.root.sameIdentity(as: opened.root) else { throw drift }
        pause(0.5)
        let route = try scan(main, process, text, titles, sidebar: true, deadline: deadline)
        let menu = try route.row == nil ? windowCommand(process, deadline) : nil
        try revalidate()
        let current = try scan(main, process, text, titles, sidebar: true, deadline: deadline)
        guard route.matches(current) else { throw drift }
        let opener: Element
        let open: String
        if let row = current.row, let action = current.open {
            guard try row.selected(deadline: deadline) == true else { throw drift }
            opener = row
            open = action
        } else {
            // Deep-link navigation can leave every sidebar row unselected.
            // Address the focused conversation directly, never a guessed row.
            guard current.row == nil, let menu,
                  try windowCommand(process, deadline).sameIdentity(as: menu) else { throw drift }
            opener = menu
            open = "AXPress"
        }
        try windows(process, original: main, isolated: nil, deadline: deadline)
        try focus(process, main, deadline)
        try checkpoint()
        record(.isolation)
        try opener.performAction(named: open, deadline: deadline)

        pause(0.8)
        let all = try process.root.directWindows(limit: 2, deadline: deadline)
        guard all.count == 2, let separate = all.first(where: { !$0.sameIdentity(as: main) }) else { throw drift }
        try windows(process, original: main, isolated: separate, deadline: deadline)
        let isolated = try scan(separate, process, text, titles, sidebar: false, deadline: deadline)
        guard isolated.title == route.title else { throw drift }

        try revalidate()
        let original = try scan(main, process, text, titles, sidebar: true, deadline: deadline)
        guard original.matches(route) else { throw drift }
        let final = try scan(separate, process, text, titles, sidebar: false, deadline: deadline)
        guard final.matches(isolated) else { throw drift }
        try windows(process, original: main, isolated: separate, deadline: deadline)
        // The final database check can outlive a window transition. Rebuild
        // the isolated route afterward and veto any concurrent store commit
        // using one live connection spanning both observations.
        let observation = ReplyDispatchObservation()
        try observation.beginUniquenessCheck(path: databasePath, deadline: deadline)
        try revalidate()
        let retained = try scan(separate, process, text, titles, sidebar: false, deadline: deadline)
        guard retained.matches(final) else { throw drift }
        try windows(process, original: main, isolated: separate, deadline: deadline)
        try observation.confirmUnchanged(databasePath, deadline)
        let children = try final.host.children(limit: 256, deadline: deadline)
        if let row = route.row, try row.selected(deadline: deadline) != true { throw drift }
        guard children.count == 1, children.first?.sameIdentity(as: final.bubble) == true,
              try final.bubble.children(limit: 256, deadline: deadline).isEmpty,
              try final.field.bodyValueEvidence(deadline: deadline).provenEmpty,
              try final.field.children(limit: 256, deadline: deadline).isEmpty,
              try final.bubble.parent(deadline: deadline)?.sameIdentity(as: final.host) == true,
              try final.host.window(deadline: deadline)?.sameIdentity(as: separate) == true,
              try action(final.host, "Undo Send", deadline) == final.undo,
              try final.bubble.axValue(deadline: deadline)?.utf8.elementsEqual(text.utf8) == true else { throw drift }
        try focus(process, separate, deadline)
        // Retained-element and focus reads also take time. End with the
        // cheap store veto, without restarting either full scan.
        try observation.confirmUnchanged(databasePath, deadline)
        try checkpoint()
        // Sole retraction attempt. A thrown AX error may still mean submission.
        record(.dispatch)
        try final.host.performAction(named: final.undo, deadline: deadline)
        record(.cleanup)
        try finish(process, main, separate, final, text, titles, deadline)
    }

    private struct Route {
        let title: Data
        let transcript: Element
        let field: Element
        let bubble: Element
        let host: Element
        let undo: String
        let row: Element?
        let open: String?

        func matches(_ other: Route) -> Bool {
            title == other.title && transcript.sameIdentity(as: other.transcript)
                && field.sameIdentity(as: other.field) && bubble.sameIdentity(as: other.bubble)
                && host.sameIdentity(as: other.host) && undo == other.undo && open == other.open
                && (row.map { other.row?.sameIdentity(as: $0) == true } ?? (other.row == nil))
        }
    }

    private func windows(_ process: MessagesAXProcess, original: Element,
                         isolated: Element?, deadline: WorkerDeadline) throws {
        try navigator.checkProcess(process, deadline: deadline)
        let all = try process.root.directWindows(limit: 2, deadline: deadline)
        guard all.count == (isolated == nil ? 1 : 2),
              all.filter({ $0.sameIdentity(as: original) }).count == 1 else { throw drift }
        if let isolated {
            guard !isolated.sameIdentity(as: original),
                  all.contains(where: { $0.sameIdentity(as: isolated) }) else { throw drift }
        }
        for window in all {
            guard try window.processIdentifier(deadline: deadline) == process.identity.pid,
                  try window.role(deadline: deadline) == "AXWindow",
                  try window.subrole(deadline: deadline) == "AXStandardWindow" else { throw drift }
        }
    }

    // Match the reply worker: query the retained Messages application directly.
    // The system-wide focused element can be unavailable even when the app owns focus.
    private func appFocus(_ process: MessagesAXProcess, _ deadline: WorkerDeadline) throws -> Element? {
        if let root = process.root as? LiveAXElement {
            return try root.focusedElement(deadline: deadline)
        }
        return try driver.focusedElement(deadline: deadline)
    }

    private func focus(_ process: MessagesAXProcess, _ window: Element, _ deadline: WorkerDeadline) throws {
        try navigator.checkProcess(process, deadline: deadline)
        guard try window.mainWindow(deadline: deadline) == true,
              try driver.messagesProcessIsFrontmost(process, deadline: deadline),
              let focused = try appFocus(process, deadline),
              try focused.processIdentifier(deadline: deadline) == process.identity.pid,
              try focused.window(deadline: deadline)?.sameIdentity(as: window) == true else { throw drift }
    }

    private func action(_ node: Element, _ name: String, _ deadline: WorkerDeadline) throws -> String {
        let matches = try node.actions(deadline: deadline).filter {
            MessagesReactionAXAutomation.matchesAction($0, title: name)
        }
        guard matches.count == 1, let value = matches.first else { throw drift }
        return value
    }

    private func windowCommand(_ process: MessagesAXProcess, _ deadline: WorkerDeadline) throws -> Element {
        guard let bar = try menuBar(process, deadline),
              try bar.role(deadline: deadline) == "AXMenuBar" else { throw drift }
        let files = try bar.children(limit: 64, deadline: deadline).filter {
            try $0.role(deadline: deadline) == "AXMenuBarItem"
                && $0.identifier(deadline: deadline) == "com.apple.menu.file"
        }
        guard files.count == 1, let file = files.first else { throw drift }
        let menus = try file.children(limit: 1, deadline: deadline)
        guard menus.count == 1, let menu = menus.first, try menu.role(deadline: deadline) == "AXMenu" else {
            throw drift
        }
        let commands = try menu.children(limit: 128, deadline: deadline).filter {
            try $0.role(deadline: deadline) == "AXMenuItem"
                && $0.identifier(deadline: deadline) == "open_conversation_in_new_window"
        }
        guard commands.count == 1, let command = commands.first,
              try command.processIdentifier(deadline: deadline) == process.identity.pid,
              try command.axTitle(deadline: deadline) == "Open Conversation in New Window",
              try command.enabled(deadline: deadline) == true,
              try command.actions(deadline: deadline).filter({ $0 == "AXPress" }).count == 1 else { throw drift }
        return command
    }

    private func checkedGraph(_ window: Element, _ titles: MessagesEditActionTitles,
                              _ deadline: WorkerDeadline, transcript: Element? = nil) throws
        -> MessagesAXNavigator.ChildGraph {
        let graph = MessagesAXNavigator.ChildGraph()
        try MessagesEditEditorOwnership(navigator: navigator, titles: titles)
            .requireNoDraft(window: window, deadline: deadline, expectedTranscript: transcript, graph: graph)
        guard !graph.nodes.contains(where: { ["AXSheet", "AXDialog", "AXPopover"].contains($0.role) }) else {
            throw drift
        }
        return graph
    }

    private func scan(_ window: Element, _ process: MessagesAXProcess, _ text: String,
                      _ titles: MessagesEditActionTitles, sidebar: Bool, deadline: WorkerDeadline) throws -> Route {
        try navigator.checkProcess(process, deadline: deadline)
        guard let title = try window.axTitle(deadline: deadline), !title.isEmpty else { throw drift }
        // Resolve the route from the same physical graph that passed draft checks.
        let graph = try checkedGraph(window, titles, deadline)
        let nodes = graph.nodes
        func indices(_ id: String) -> [Int] { nodes.indices.filter { nodes[$0].identifier == id } }
        func one(_ list: [Int]) throws -> Int {
            guard list.count == 1, let index = list.first else { throw drift }
            return index
        }
        func requirePath(_ index: Int, through anchor: Int) throws {
            var seen = Set<Int>(), current = index
            while current != 0 {
                guard seen.insert(current).inserted else { throw drift }
                current = try graph.requireParent(of: current, deadline: deadline)
            }
            guard seen.contains(anchor), nodes[0].element.sameIdentity(as: window) else { throw drift }
        }
        let transcript = try one(indices("TranscriptCollectionView"))
        let field = try one(indices("messageBodyField"))
        let bubble = try one(indices("CKBalloonTextView").filter {
            guard let value = try nodes[$0].element.axValue(deadline: deadline) else { throw drift }
            return value.utf8.elementsEqual(text.utf8)
        })
        let host = try graph.requireParent(of: bubble, deadline: deadline)
        guard nodes[bubble].role == "AXTextArea", nodes[host].role == "AXGroup",
              nodes[host].identifier == "Sticker", graph.children[host] == [bubble],
              (graph.children[bubble] ?? []).isEmpty,
              try nodes[bubble].element.processIdentifier(deadline: deadline) == process.identity.pid,
              try nodes[bubble].element.window(deadline: deadline)?.sameIdentity(as: window) == true,
              try nodes[host].element.processIdentifier(deadline: deadline) == process.identity.pid,
              try nodes[host].element.window(deadline: deadline)?.sameIdentity(as: window) == true,
              try nodes[field].element.bodyValueEvidence(deadline: deadline).provenEmpty,
              try nodes[field].element.children(limit: 256, deadline: deadline).isEmpty else { throw drift }
        try requirePath(bubble, through: transcript)
        try requirePath(field, through: field)
        let lists = indices("ConversationList")
        var row: Element?
        var open: String?
        if sidebar {
            let list = try one(lists)
            try requirePath(list, through: list)
            guard let rows = graph.children[list], !rows.isEmpty else { throw drift }
            let selections = try rows.filter { index in
                let row = nodes[index]
                guard row.role == "AXStaticText",
                      try graph.requireParent(of: index, deadline: deadline) == list,
                      try row.element.window(deadline: deadline)?.sameIdentity(as: window) == true,
                      let selected = try row.element.selected(deadline: deadline) else { throw drift }
                return selected
            }
            guard selections.count <= 1 else { throw drift }
            if let selection = selections.first {
                let selected = nodes[selection].element
                row = selected
                open = try action(selected, "Open in New Window", deadline)
            }
        } else if !lists.isEmpty { throw drift }
        return Route(title: Data(title.utf8), transcript: nodes[transcript].element, field: nodes[field].element,
                     bubble: nodes[bubble].element, host: nodes[host].element,
                     undo: try action(nodes[host].element, "Undo Send", deadline), row: row, open: open)
    }

    /// Wait for removal in the retained transcript. Never dismiss an unrecognized window or draft.
    private func finish(_ process: MessagesAXProcess, _ main: Element, _ window: Element, _ route: Route,
                        _ text: String, _ titles: MessagesEditActionTitles, _ deadline: WorkerDeadline) throws {
        for _ in 0..<20 {
            try Task.checkCancellation()
            try windows(process, original: main, isolated: window, deadline: deadline)
            let matches = try navigator.collect(from: route.transcript, window: window,
                traversalPolicy: .childrenOnly, deadline: deadline) { node, _, id in
                guard id == "CKBalloonTextView" else { return false }
                return try node.axValue(deadline: deadline)?.utf8.elementsEqual(text.utf8) == true
            }
            if !matches.isEmpty { pause(0.1); continue }
            let controls = try window.children(limit: 256, deadline: deadline).filter {
                try $0.subrole(deadline: deadline) == "AXCloseButton"
            }
            guard controls.count == 1, let close = controls.first,
                  try close.window(deadline: deadline)?.sameIdentity(as: window) == true,
                  try close.enabled(deadline: deadline) == true,
                  try window.axTitle(deadline: deadline).map({ Data($0.utf8) }) == route.title else { throw drift }
            let graph = try checkedGraph(window, titles, deadline, transcript: route.transcript)
            let fields = graph.nodes.filter { $0.identifier == "messageBodyField" }
            guard !graph.nodes.contains(where: { $0.identifier == "ConversationList" }),
                  fields.count == 1, fields.first?.element.sameIdentity(as: route.field) == true,
                  graph.nodes.contains(where: { $0.element.sameIdentity(as: close) }) else { throw drift }
            try windows(process, original: main, isolated: window, deadline: deadline)
            try focus(process, window, deadline)
            guard try route.field.window(deadline: deadline)?.sameIdentity(as: window) == true,
                  try route.field.bodyValueEvidence(deadline: deadline).provenEmpty,
                  try route.field.children(limit: 256, deadline: deadline).isEmpty else { throw drift }
            try close.performAction(named: "AXPress", deadline: deadline)
            // The window list is temporarily unavailable while Messages closes the scene.
            // Allow teardown to settle before observing. Never repeat the press.
            pause(0.7)
            for _ in 0..<20 {
                try Task.checkCancellation()
                try navigator.checkProcess(process, deadline: deadline)
                let windows = try process.root.directWindows(limit: 2, deadline: deadline)
                guard windows.contains(where: { $0.sameIdentity(as: main) }) else { throw drift }
                if windows.count == 1 { return }
                guard windows.count == 2, windows.contains(where: { $0.sameIdentity(as: window) }) else { throw drift }
                pause(0.1)
            }
            throw drift
        }
        throw drift
    }
}
