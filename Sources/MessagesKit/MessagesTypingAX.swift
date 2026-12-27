import AppleKit
import Foundation

/// A visible saved bubble anchors the already-open window. Do not follow links
/// to other windows or use the conversation title as a destination.
struct MessagesTypingAX {
    typealias Element = any MessagesAXElement
    typealias Visibility = (Element, MessagesAXProcess, WorkerDeadline) throws -> Bool
    let visible: Visibility

    static func displayed(_ element: Element, in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> Bool {
        guard let node = element as? LiveAXElement, let app = process.root as? LiveAXElement else { return false }
        return try node.isDisplayed(in: app, deadline: deadline, reportTimeout: true)
    }

    let process: MessagesAXProcess
    let window: Element
    let transcript: Element
    let bubble: Element
    let field: Element
    let parent: Element
    let panel: Element
    let text: String

    static func capture(text: String, driver: any MessagesReplyComposerAXDriving,
                        deadline: WorkerDeadline, retaining prior: Self? = nil, visible: @escaping Visibility = displayed) throws -> Self {
        let drift = MessagesAXNavigationError.targetDrift
        guard driver.checkAccessibilityTrusted(prompt: false) else { throw drift }
        let process = try driver.canonicalMessagesProcess(deadline: deadline)
        if let prior {
            guard prior.process.identity == process.identity, prior.process.root.sameIdentity(as: process.root) else { throw drift }
        }
        let nav = MessagesAXNavigator(driver: driver)
        let window = try nav.uniqueRootWindow(process: process, deadline: deadline)
        if let prior, !prior.window.sameIdentity(as: window) { throw drift }
        let graph = MessagesAXNavigator.ChildGraph()
        _ = try nav.collect(from: window, window: window, traversalPolicy: .childrenOnly,
                            graph: graph, deadline: deadline) { _, role, _ in
            guard role != "AXSheet", role != "AXDialog" else { throw drift }
            return false
        }
        return try resolve(graph, text: text, process: process, window: window,
                           deadline: deadline, retaining: prior, visible: visible)
    }

    // Consumers that already gathered an entire window must enforce the
    // same uniqueness and ancestry checks in that exact snapshot.
    static func resolve(_ graph: MessagesAXNavigator.ChildGraph, text: String,
                        process: MessagesAXProcess, window: Element, deadline: WorkerDeadline,
                        retaining prior: Self?, visible: @escaping Visibility) throws -> Self {
        let drift = MessagesAXNavigationError.targetDrift
        guard !graph.nodes.isEmpty, graph.nodes[0].element.sameIdentity(as: window),
              !graph.nodes.contains(where: { $0.role == "AXSheet" || $0.role == "AXDialog" }) else {
            throw drift
        }
        let nodes = graph.nodes
        func one(_ id: String, matching: (Element) throws -> Bool = { _ in true }) throws -> Int {
            let matches = try nodes.indices.filter { i in
                guard nodes[i].identifier == id else { return false }
                return try matching(nodes[i].element)
            }
            guard matches.count == 1, let match = matches.first else { throw drift }
            return match
        }
        let transcript = try one("TranscriptCollectionView")
        let field = try one("messageBodyField")
        if let prior {
            guard prior.transcript.sameIdentity(as: nodes[transcript].element),
                  prior.field.sameIdentity(as: nodes[field].element) else { throw drift }
        }
        let panel = try graph.requireParent(of: transcript, deadline: deadline)
        if let prior, !prior.panel.sameIdentity(as: nodes[panel].element) { throw drift }
        let parent = try graph.requireParent(of: field, deadline: deadline)
        if let prior, !prior.parent.sameIdentity(as: nodes[parent].element) { throw drift }
        let bubble = try one("CKBalloonTextView") {
            try $0.axValue(deadline: deadline)?.utf8.elementsEqual(text.utf8) == true
        }
        if let prior, !prior.bubble.sameIdentity(as: nodes[bubble].element) { throw drift }
        let host = try graph.requireParent(of: bubble, deadline: deadline)
        guard nodes[bubble].role == "AXTextArea", nodes[host].role == "AXGroup",
              nodes[host].identifier == "Sticker", graph.children[host] == [bubble],
              nodes[field].role == "AXTextField", nodes[panel].role == "AXGroup",
              ["AXGroup","AXCollection"].contains(nodes[transcript].role) else { throw drift }
        for (index, anchor) in [(bubble, transcript), (field, panel)] {
            var seen = Set<Int>()
            var current = index
            while current != 0 {
                let element = nodes[current].element
                guard seen.insert(current).inserted,
                      try element.window(deadline: deadline)?.sameIdentity(as: window) == true,
                      try element.processIdentifier(deadline: deadline) == process.identity.pid else { throw drift }
                current = try graph.requireParent(of: current, deadline: deadline)
            }
            guard seen.contains(anchor), nodes[0].element.sameIdentity(as: window) else { throw drift }
        }
        guard try visible(nodes[bubble].element, process, deadline),
              try visible(nodes[field].element, process, deadline) else { throw drift }
        return Self(visible: visible, process: process, window: window, transcript: nodes[transcript].element,
                    bubble: nodes[bubble].element, field: nodes[field].element,
                    parent: nodes[parent].element,
                    panel: nodes[panel].element, text: text)
    }

    func recheck(_ driver: any MessagesReplyComposerAXDriving, _ deadline: WorkerDeadline) throws {
        _ = try Self.capture(text: text, driver: driver, deadline: deadline, retaining: self, visible: visible)
    }

    func requireDraft(_ expected: String, driver: any MessagesReplyComposerAXDriving,
                      deadline: WorkerDeadline) throws {
        let drift = MessagesAXNavigationError.targetDrift
        let links = try field.linkedElements(limit: 2, deadline: deadline)
        guard let reader = field as? any MessagesReplyFieldReading,
              links.isEmpty || (links.count == 1 && links[0].sameIdentity(as: transcript)),
              try field.enabled(deadline: deadline) == true,
              try field.valueSettable(deadline: deadline) == true,
              try driver.messagesProcessIsFrontmost(process, deadline: deadline),
              try driver.focusedElement(in: process, deadline: deadline)?.sameIdentity(as: field) == true,
              try bubble.axValue(deadline: deadline)?.utf8.elementsEqual(text.utf8) == true else { throw drift }
        let imessage = try driver.iMessageComposePlaceholder(deadline: deadline)
        let value: (text: String, placeholder: String?)
        if let live = field as? LiveAXElement {
            value = try live.readComposerField(parent: parent, window: window, linkedTranscript: links.first,
                deadline: deadline, typing: (expected, imessage))
        } else {
            value = try reader.replyFieldText(parent: parent, window: window, linkedTranscript: links.first, deadline: deadline)
        }
        guard value.text.utf8.elementsEqual(expected.utf8),
              let placeholder = value.placeholder,
              imessage.utf8.elementsEqual(placeholder.utf8) else { throw drift }
    }
}
