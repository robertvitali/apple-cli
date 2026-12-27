import AppleKit
import Foundation

enum MessagesEditObservationReadiness: Error {
    case notReady
}

/// Retains structural identity across the selected-route to editor transition.
/// Text is only a consistency check; it does not prove native message identity.
struct MessagesEditEditorOwnership {
    struct Anchor {
        let container: any MessagesAXElement
        let panel: any MessagesAXElement
    }
    struct Token {
        let anchor: Anchor
        let group: any MessagesAXElement
        let host: any MessagesAXElement
        let field: any MessagesAXElement
        let confirm: any MessagesAXElement
        let cancel: any MessagesAXElement
    }

    // A completion observation owns its copy of this guard. Auxiliary
    // preview reads also list children outside the navigator's traversal.
    private var detachedHost: (any MessagesAXElement)?

    /// A fresh parent chain must agree with any preview already classified
    /// by this editor ownership check, including its initial predicate pass.
    private final class PreviewEvidence {
        struct Path {
            let item: any MessagesAXElement
            let role: String
            let link: any MessagesAXElement
            let bubble: any MessagesAXElement
            let transcript: any MessagesAXElement
        }
        private var paths: [Path] = []

        // A linked walk cannot grant a new exemption. Keep only the items
        // and ancestor edges proved in the most recent physical window scan.
        struct WindowScan {
            var items: [any MessagesAXElement] = []
            var ancestry: [(child: any MessagesAXElement, parent: any MessagesAXElement)] = []

            func recheck(transcript: (any MessagesAXElement)?, window: any MessagesAXElement,
                         excluding detachedHost: (any MessagesAXElement)?,
                         limit: Int, deadline: WorkerDeadline) throws {
                guard let transcript, ancestry.first?.child.sameIdentity(as: transcript) == true,
                      ancestry.last?.parent.sameIdentity(as: window) == true else {
                    throw MessagesAXNavigationError.targetDrift
                }
                for (child, parent) in ancestry {
                    try checkMessagesAXDeadline(deadline)
                    guard let live = try child.parent(deadline: deadline), live.sameIdentity(as: parent) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                    let children = try parent.children(limit: limit, deadline: deadline)
                    try MessagesEditEditorOwnership.checkListing(children, excluding: detachedHost, deadline: deadline)
                    guard children.count <= limit, children.filter({ $0.sameIdentity(as: child) }).count == 1 else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                }
            }
        }
        var scan = WindowScan()

        func recorded(_ item: any MessagesAXElement, deadline: WorkerDeadline) throws -> Path? {
            try paths.first { prior in
                try checkMessagesAXDeadline(deadline)
                return prior.item.sameIdentity(as: item)
            }
        }

        func observe(_ path: Path, limit: Int, deadline: WorkerDeadline) throws {
            if let prior = try recorded(path.item, deadline: deadline) {
                guard path.role == prior.role, prior.link.sameIdentity(as: path.link),
                      prior.bubble.sameIdentity(as: path.bubble),
                      prior.transcript.sameIdentity(as: path.transcript) else {
                    throw MessagesAXNavigationError.targetDrift
                }
                return
            }
            guard paths.count < limit else { throw MessagesAXNavigationError.traversalLimit }
            paths.append(path)
        }
    }
    private let previews = PreviewEvidence()


    let navigator: MessagesAXNavigator
    let editTitle: String
    let confirmTitle: String
    let cancelTitle: String

    init(navigator: MessagesAXNavigator, editTitle: String, confirmTitle: String, cancelTitle: String) throws {
        guard MessagesReactionActionTitleResolver.valid(editTitle),
              MessagesReactionActionTitleResolver.valid(confirmTitle),
              MessagesReactionActionTitleResolver.valid(cancelTitle),
              !confirmTitle.utf8.elementsEqual(cancelTitle.utf8) else { throw MessagesAXNavigationError.unknownAXValue }
        self.editTitle = editTitle
        self.navigator = navigator
        self.confirmTitle = confirmTitle
        self.cancelTitle = cancelTitle
    }

    init(navigator: MessagesAXNavigator, titles: MessagesEditActionTitles) throws {
        try self.init(navigator: navigator, editTitle: titles.edit, confirmTitle: titles.confirm, cancelTitle: titles.cancel)
    }

    /// Refuses any visible editor or composer draft without cancelling or
    /// clearing it. A cancel control alone is not editor evidence here.
    /// Completion separately requires retained controls to disappear.
    func requireInactive(route: MessagesAXRoute, deadline: WorkerDeadline, after token: Token? = nil) throws {
        try requireInactive(process: route.process, window: route.window, deadline: deadline,
                            expectedTranscript: route.transcript, after: token)
    }

    /// Pre-navigation checks do not require a selected message. The retained
    /// window must remain the canonical process's sole root window throughout.
    func requireInactive(process: MessagesAXProcess, window: any MessagesAXElement,
                         deadline: WorkerDeadline, expectedTranscript: (any MessagesAXElement)? = nil,
                         after token: Token? = nil) throws {
        try checkMessagesAXDeadline(deadline)
        try navigator.checkProcess(process, deadline: deadline)
        guard try navigator.uniqueRootWindow(process: process, deadline: deadline).sameIdentity(as: window) else {
            throw MessagesAXNavigationError.targetDrift
        }
        try requireNoDraft(window: window, deadline: deadline, expectedTranscript: expectedTranscript, after: token)
        try navigator.checkProcess(process, deadline: deadline)
        guard try navigator.uniqueRootWindow(process: process, deadline: deadline).sameIdentity(as: window) else {
            throw MessagesAXNavigationError.targetDrift
        }
        try checkMessagesAXDeadline(deadline)
    }

    /// For multi-window callers. The caller separately proves process and window ownership.
    func requireNoDraft(window: any MessagesAXElement, deadline: WorkerDeadline,
                        expectedTranscript: (any MessagesAXElement)? = nil, after token: Token? = nil,
                        graph: MessagesAXNavigator.ChildGraph = .init()) throws {
        let requireClosed = closureInspector(after: token, window: window, transcript: expectedTranscript, deadline: deadline)
        let unsafe = try collectCheckingDraftAttachments(window: window, expectedTranscript: expectedTranscript,
                                                       deadline: deadline, graph: graph, nestedInspection: requireClosed) { node, role, identifier, transcript in
            try isEditorOrDraft(node, role: role, identifier: identifier, window: window, transcript: transcript, after: token, deadline: deadline)
        }
        guard unsafe.isEmpty else { throw MessagesAXNavigationError.targetDrift }
    }

    private func closureInspector(after token: Token?, window: any MessagesAXElement,
                                  transcript: (any MessagesAXElement)?, deadline: WorkerDeadline) -> MessagesAXNavigator.InspectNode? {
        token.map { token in
            { node, role, identifier in
                if try self.isEditorOrDraft(node, role: role, identifier: identifier, window: window, transcript: transcript, after: token, deadline: deadline) {
                    throw MessagesAXNavigationError.targetDrift
                }
                if identifier == "messageBodyField", role != "AXTextField" && role != "AXTextArea" {
                    throw MessagesAXNavigationError.targetDrift
                }
            }
        }
    }

    private func isEditorOrDraft(_ node: any MessagesAXElement, role: String, identifier: String?,
                                 window: any MessagesAXElement, transcript: (any MessagesAXElement)?,
                                 after token: Token?, deadline: WorkerDeadline) throws -> Bool {
        if let token, node.sameIdentity(as: token.field) || node.sameIdentity(as: token.confirm)
            || node.sameIdentity(as: token.cancel)
            || detachedHost?.sameIdentity(as: node) == true { return true }
        if let title = try node.axDescription(deadline: deadline),
           title.utf8.elementsEqual(confirmTitle.utf8) || (token != nil && title.utf8.elementsEqual(cancelTitle.utf8)) {
            return true
        }
        guard role == "AXTextField" || role == "AXTextArea" else { return false }
        if role == "AXTextArea", identifier?.utf8.elementsEqual("CKBalloonTextView".utf8) == true { return false }
        if identifier == "messageBodyField" {
            return try !node.bodyTextSnapshot(deadline: deadline).provenEmpty
        }
        // A normal sidebar search field is not an editor. Require explicit
        // native classification and emptiness before permitting navigation.
        if role == "AXTextField", try node.subrole(deadline: deadline) == "AXSearchField" {
            return try !node.bodyTextSnapshot(deadline: deadline).provenEmpty
        }
        return try !isLinkPreview(node, role: role, identifier: identifier, window: window,
                                  transcript: transcript, deadline: deadline)
    }

    /// The same child-only scan supplies transcript identity and empty composers.
    /// Attachment checks follow that scan so they do not re-read the whole window.
    private func collectCheckingDraftAttachments(
        window: any MessagesAXElement, expectedTranscript: (any MessagesAXElement)?, deadline: WorkerDeadline,
        graph: MessagesAXNavigator.ChildGraph = .init(),
        inspectEdge: ((any MessagesAXElement, any MessagesAXElement) throws -> Void)? = nil,
        nestedInspection: MessagesAXNavigator.InspectNode? = nil,
        onReadFailure: ((MessagesAXNavigator.TraversalRead) -> Void)? = nil,
        matching predicate: (any MessagesAXElement, String, String?, (any MessagesAXElement)?) throws -> Bool
    ) throws -> [any MessagesAXElement] {
        var transcripts: [any MessagesAXElement] = []
        var emptyComposers: [any MessagesAXElement] = []
        var matches = try navigator.collect(from: window, window: window,
            traversalPolicy: .childrenOnly, graph: graph, deadline: deadline, inspectChildEdge: inspectEdge, onReadFailure: onReadFailure) { node, role, identifier in
            if (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView" {
                transcripts.append(node)
            }
            let matched = try predicate(node, role, identifier, expectedTranscript ?? transcripts.first)
            // Each caller's predicate checks composer text before returning false.
            if identifier == "messageBodyField" {
                guard role == "AXTextField" || role == "AXTextArea" else {
                    throw MessagesAXNavigationError.targetDrift
                }
                if !matched { emptyComposers.append(node) }
            }
            return matched
        }
        // Before navigation only a unique transcript from this physical window
        // scan can establish a preview. General attachments still require a route.
        var draftComposers: [any MessagesAXElement] = []
        do {
            guard transcripts.count <= 1 else { throw MessagesAXNavigationError.targetDrift }
            let history = expectedTranscript ?? transcripts.first
            try refuseObservedDraft(in: graph, window: window, transcript: history, deadline: deadline)
            guard !emptyComposers.isEmpty else { return matches }
            if let expectedTranscript {
                guard transcripts.count == 1, let transcript = transcripts.first else {
                    throw MessagesAXNavigationError.targetDrift
                }
                try checkMessagesAXDeadline(deadline)
                guard let owner = try transcript.window(deadline: deadline) else {
                    throw MessagesAXNavigationError.unknownAXValue
                }
                guard owner.sameIdentity(as: window) else { throw MessagesAXRouteDrift(.windowMismatch) }
                guard transcript.sameIdentity(as: expectedTranscript) else {
                    throw MessagesAXNavigationError.targetDrift
                }
            }
            for composer in emptyComposers {
                try checkMessagesAXDeadline(deadline)
                if try composerHasAttachmentEvidence(composer, window: window, transcript: history,
                                                     previewOnly: expectedTranscript == nil,
                                                     inspect: nestedInspection, deadline: deadline) {
                    draftComposers.append(composer)
                }
            }
        } catch {
            // Deferred attachment checks remain part of the scan predicate.
            onReadFailure?(.predicate)
            throw error
        }
        for composer in draftComposers {
            do {
                guard let owner = try composer.window(deadline: deadline) else {
                    throw MessagesAXNavigationError.unknownAXValue
                }
                try checkMessagesAXDeadline(deadline)
                guard owner.sameIdentity(as: window) else { throw MessagesAXRouteDrift(.windowMismatch) }
            } catch {
                onReadFailure?(.window)
                throw error
            }
            matches.append(composer)
        }
        return matches
    }

    private func attachment(_ role: String, _ identifier: String?) -> Bool {
        if role == "AXImage" { return true }
        guard let lower = identifier?.lowercased() else { return false }
        return lower.contains("attachment") || lower.contains("filetransfer")
    }

    // Fresh parent reads cannot undo a conflicting edge from this scan.
    // Require one physical path all the way back to the scanned window.
    private func validatePreviewPaths(in graph: MessagesAXNavigator.ChildGraph,
                                      window: any MessagesAXElement, transcript: (any MessagesAXElement)?,
                                      deadline: WorkerDeadline) throws {
        var scan = PreviewEvidence.WindowScan()
        for index in graph.nodes.indices {
            let item = graph.nodes[index]
            // Every anonymous text area depends on the preview exception.
            // A fresh, valid link cannot replace a missing recorded edge.
            let prior = try previews.recorded(item.element, deadline: deadline)
            if let prior, prior.role != item.role { throw MessagesAXNavigationError.targetDrift }
            guard item.role == "AXImage" || item.role == "AXTextArea" else { continue }
            if prior == nil && (item.role == "AXImage" || item.identifier?.isEmpty == false) {
                let linked = graph.parents[index]?.contains { graph.nodes[$0].role == "AXLink" } == true
                if !linked {
                    guard let parent = try item.element.parent(deadline: deadline),
                          try parent.role(deadline: deadline) == "AXLink" else { continue }
                }
            }
            let link = try graph.requireParent(of: index, deadline: deadline)
            let bubble = try graph.requireParent(of: link, deadline: deadline)
            let root = try graph.requireParent(of: bubble, deadline: deadline)
            guard let transcript, graph.nodes[root].element.sameIdentity(as: transcript),
                  graph.nodes[bubble].role == "AXGroup",
                  graph.nodes[link].role == "AXLink",
                  try isLinkPreview(item.element, role: item.role, identifier: item.identifier,
                                    window: window, transcript: transcript,
                                    recordedLink: graph.nodes[link].element,
                                    recordedBubble: graph.nodes[bubble].element, deadline: deadline) else {
                throw MessagesAXNavigationError.targetDrift
            }
            scan.items.append(item.element)
            if scan.ancestry.isEmpty {
                var current = root
                var visited = Set<Int>()
                while current != 0 {
                    guard visited.insert(current).inserted else { throw MessagesAXNavigationError.targetDrift }
                    let parent = try graph.requireParent(of: current, deadline: deadline)
                    scan.ancestry.append((graph.nodes[current].element, graph.nodes[parent].element))
                    current = parent
                }
                guard graph.nodes[0].element.sameIdentity(as: window) else {
                    throw MessagesAXNavigationError.targetDrift
                }
            }
        }
        previews.scan = scan
    }

    private func refuseObservedDraft(in graph: MessagesAXNavigator.ChildGraph,
                                     window: any MessagesAXElement, transcript: (any MessagesAXElement)?,
                                     deadline: WorkerDeadline) throws {
        try validatePreviewPaths(in: graph, window: window, transcript: transcript, deadline: deadline)
        let roots = graph.nodes.indices.filter { graph.nodes[$0].identifier == "messageBodyField" }
        guard !roots.isEmpty else { return }
        let transcriptIndex = transcript.flatMap { retained in
            graph.nodes.firstIndex { $0.element.sameIdentity(as: retained) }
        }
        // Preserve both paths to a shared node. A link can enter the transcript,
        // but only physical children can inherit its history exemption.
        var ordinary = Set<Int>()
        var history = Set<Int>()
        var pending = roots.map { ($0, false) }
        while let (index, content) = pending.popLast() {
            try checkMessagesAXDeadline(deadline)
            let node = graph.nodes[index]
            if content {
                guard history.insert(index).inserted else { continue }
                if index != transcriptIndex {
                    let parent = try graph.requireParent(of: index, deadline: deadline)
                    if attachment(node.role, node.identifier) {
                        guard try isTranscriptAttachment(node, graph.nodes[parent],
                                                         window: window, transcript: transcript,
                                                         deadline: deadline) else {
                            throw MessagesAXNavigationError.targetDrift
                        }
                    }
                }
            } else {
                guard ordinary.insert(index).inserted else { continue }
                if node.role == "AXTextArea", node.identifier?.isEmpty != false {
                    throw MessagesAXNavigationError.targetDrift
                }
                if attachment(node.role, node.identifier) {
                    for root in roots {
                        try checkMessagesAXDeadline(deadline)
                        guard let owner = try graph.nodes[root].element.window(deadline: deadline) else {
                            throw MessagesAXNavigationError.unknownAXValue
                        }
                        guard owner.sameIdentity(as: window) else { throw MessagesAXRouteDrift(.windowMismatch) }
                    }
                    throw MessagesAXNavigationError.targetDrift
                }
            }
            for child in graph.children[index] ?? [] {
                pending.append((child, content && node.identifier != "messageBodyField"))
            }
            for link in graph.links[index] ?? [] {
                pending.append((link, link == transcriptIndex))
            }
        }
    }


    // Messages exposes a read-only excerpt and thumbnail beneath the link
    // in a transcript bubble. A link from the composer alone proves nothing.
    private static func checkListing(_ children: [any MessagesAXElement],
                                     excluding detachedHost: (any MessagesAXElement)?,
                                     deadline: WorkerDeadline) throws {
        guard let detachedHost else { return }
        for child in children {
            try checkMessagesAXDeadline(deadline)
            if child.sameIdentity(as: detachedHost) { throw MessagesAXNavigationError.targetDrift }
        }
    }

    private func isLinkPreview(_ item: any MessagesAXElement, role: String, identifier: String?,
                               window: any MessagesAXElement, transcript: (any MessagesAXElement)?,
                               recordedLink: (any MessagesAXElement)? = nil,
                               recordedBubble: (any MessagesAXElement)? = nil,
                               deadline: WorkerDeadline) throws -> Bool {
        guard let transcript, role == "AXTextArea" || role == "AXImage",
              identifier?.isEmpty != false, try item.role(deadline: deadline) == role,
              try item.identifier(deadline: deadline) == identifier,
              try item.valueSettable(deadline: deadline) == false,
              let link = try item.parent(deadline: deadline), try link.role(deadline: deadline) == "AXLink",
              recordedLink?.sameIdentity(as: link) != false,
              try link.valueSettable(deadline: deadline) == false,
              let bubble = try link.parent(deadline: deadline), try bubble.role(deadline: deadline) == "AXGroup",
              recordedBubble?.sameIdentity(as: bubble) != false,
              let parent = try bubble.parent(deadline: deadline), parent.sameIdentity(as: transcript),
              try transcript.identifier(deadline: deadline) == "TranscriptCollectionView",
              let pid = try window.processIdentifier(deadline: deadline), pid > 0 else { return false }
        for node in [item, link, bubble, transcript] {
            try checkMessagesAXDeadline(deadline)
            guard try node.processIdentifier(deadline: deadline) == pid,
                  let owner = try node.window(deadline: deadline), owner.sameIdentity(as: window) else { return false }
        }
        for (child, owner) in [(item, link), (link, bubble), (bubble, transcript)] {
            let children = try owner.children(limit: navigator.maxChildren, deadline: deadline)
            try Self.checkListing(children, excluding: detachedHost, deadline: deadline)
            guard children.count <= navigator.maxChildren,
                  children.filter({ $0.sameIdentity(as: child) }).count == 1 else { return false }
        }
        for node in [item, link] {
            guard try hasMessageAction(node, deadline: deadline) else { return false }
        }
        try previews.observe(.init(item: item, role: role, link: link, bubble: bubble, transcript: transcript),
                             limit: navigator.maxTraversalNodes, deadline: deadline)
        return true
    }

    private func hasMessageAction(_ item: any MessagesAXElement, deadline: WorkerDeadline) throws -> Bool {
        try checkMessagesAXDeadline(deadline)
        let actions = try item.actions(deadline: deadline)
        if actions.contains(where: { MessagesReactionAXAutomation.matchesAction($0, title: editTitle) }) {
            return true
        }
        guard !actions.isEmpty else { return false }
        let titles = try MessagesChatKitLocalizedStrings.live().resolveReplyTitles(deadline: deadline)
        return actions.contains { action in
            titles.contains { MessagesReactionAXAutomation.matchesAction(action, title: $0) }
        }
    }


    private func isTranscriptAttachment(_ observation: MessagesAXNavigator.ChildGraph.Node,
                                        _ observedParent: MessagesAXNavigator.ChildGraph.Node,
                                        window: any MessagesAXElement, transcript: (any MessagesAXElement)?,
                                        deadline: WorkerDeadline) throws -> Bool {
        let item = observation.element
        let parent = observedParent.element
        // Bracket the child reads: a group becoming a link changes which
        // attachment rules apply. Never reclassify a changed pair in place.
        func parentMatches() throws -> Bool {
            try parent.identifier(deadline: deadline) == observedParent.identifier
                && parent.role(deadline: deadline) == observedParent.role
        }
        guard try parentMatches(),
              try item.role(deadline: deadline) == observation.role,
              try item.identifier(deadline: deadline) == observation.identifier,
              try parentMatches() else {
            throw MessagesAXNavigationError.targetDrift
        }
        // Once a preview was observed, changes to its role or parent cannot
        // downgrade it to the more permissive ordinary attachment check.
        let prior = try previews.recorded(item, deadline: deadline)
        let underLink = observedParent.role == "AXLink"
        if prior != nil || (underLink && (observation.role == "AXImage" || observation.role == "AXTextArea")) {
            return try isLinkPreview(item, role: observation.role, identifier: observation.identifier,
                                     window: window, transcript: transcript, recordedLink: parent,
                                     deadline: deadline)
        }
        // A transcript link alone cannot distinguish an attachment draft from history.
        guard let pid = try window.processIdentifier(deadline: deadline), pid > 0 else {
            throw MessagesAXNavigationError.targetDrift
        }
        for candidate in [item, parent] {
            guard try candidate.processIdentifier(deadline: deadline) == pid,
                  let owner = try candidate.window(deadline: deadline), owner.sameIdentity(as: window) else {
                throw MessagesAXNavigationError.targetDrift
            }
        }
        for candidate in [item, parent] where transcript?.sameIdentity(as: candidate) != true {
            if try hasMessageAction(candidate, deadline: deadline) { return true }
        }
        return false
    }

    private func composerHasAttachmentEvidence(_ composer: any MessagesAXElement,
                                               window: any MessagesAXElement,
                                               transcript: (any MessagesAXElement)?,
                                               previewOnly: Bool = false,
                                               inspect: MessagesAXNavigator.InspectNode? = nil,
                                               deadline: WorkerDeadline) throws -> Bool {
        // Only the child hierarchy of the retained transcript qualifies as
        // transcript content. A link leaving that hierarchy may expose a draft.
        let scan = previews.scan
        var usedPreview = false
        let matches = try navigator.collect(from: composer, window: window,
            traversalPolicy: .childrenAndLinks, linkedTranscript: transcript,
            isMessageContent: { item, parent in
                let allowed = try isTranscriptAttachment(item, parent, window: window,
                                                          transcript: transcript, deadline: deadline)
                if try previews.recorded(item.element, deadline: deadline) != nil {
                    guard try scan.items.contains(where: { prior in
                        try checkMessagesAXDeadline(deadline)
                        return prior.sameIdentity(as: item.element)
                    }) else { throw MessagesAXNavigationError.targetDrift }
                    usedPreview = true
                }
                return allowed
            },
            deadline: deadline) { node, role, identifier in
            try inspect?(node, role, identifier)
            if node.sameIdentity(as: composer) || identifier == "messageBodyField" {
                guard identifier == "messageBodyField", role == "AXTextArea" || role == "AXTextField",
                      try node.processIdentifier(deadline: deadline) == window.processIdentifier(deadline: deadline),
                      try node.bodyTextSnapshot(deadline: deadline).provenEmpty else {
                    throw MessagesAXNavigationError.targetDrift
                }
                guard let owner = try node.window(deadline: deadline) else {
                    throw MessagesAXNavigationError.unknownAXValue
                }
                guard owner.sameIdentity(as: window) else { throw MessagesAXRouteDrift(.windowMismatch) }
            }
            let unknownArea = role == "AXTextArea" && identifier != "messageBodyField"
                && identifier?.utf8.elementsEqual("CKBalloonTextView".utf8) != true
            let prior = try previews.recorded(node, deadline: deadline)
            if prior != nil || unknownArea || (previewOnly && attachment(role, identifier)) {
                guard try isLinkPreview(node, role: role, identifier: identifier, window: window,
                                        transcript: transcript, deadline: deadline) else {
                    throw MessagesAXNavigationError.targetDrift
                }
                // The navigator also checks how this element was reached. A
                // direct composer path must remain unsafe even for the same node.
                return true
            }
            return attachment(role, identifier)
        }
        if usedPreview {
            try scan.recheck(transcript: transcript, window: window, excluding: detachedHost,
                             limit: navigator.maxChildren, deadline: deadline)
        }
        return !matches.isEmpty
    }

    /// Capture before opening Edit, while the unique selected route is valid.
    func retainAnchor(route: MessagesAXRoute, deadline: WorkerDeadline) throws -> Anchor {
        var current = route.selected
        var seen: [any MessagesAXElement] = []
        for _ in 0...32 {
            try checkMessagesAXDeadline(deadline)
            guard !seen.contains(where: { $0.sameIdentity(as: current) }),
                  let parent = try current.parent(deadline: deadline) else {
                throw MessagesAXNavigationError.targetDrift
            }
            seen.append(current)
            if parent.sameIdentity(as: route.transcript) {
                guard try current.role(deadline: deadline) == "AXGroup",
                      let panel = try route.transcript.parent(deadline: deadline),
                      try panel.role(deadline: deadline) == "AXGroup" else {
                    throw MessagesAXNavigationError.targetDrift
                }
                try route.proveDescendant(route.selected, of: current, deadline: deadline)
                let anchor = Anchor(container: current, panel: panel)
                try validateAnchor(anchor, route: route, deadline: deadline)
                return anchor
            }
            try route.proveDescendant(current, of: parent, deadline: deadline)
            current = parent
        }
        throw MessagesAXNavigationError.traversalLimit
    }

    func validateAnchor(_ anchor: Anchor, route: MessagesAXRoute, after token: Token? = nil,
                        pendingInspection: MessagesAXNavigator.InspectNode? = nil, deadline: WorkerDeadline) throws {
        // Anchor validation observes the window after the inactivity check. Apply
        // the same policy to controls that first appear during these later reads.
        let requireClosed = closureInspector(after: token, window: route.window, transcript: route.transcript, deadline: deadline)
        var observedComposers: [any MessagesAXElement] = []
        let inspect: MessagesAXNavigator.InspectNode? = token.map { _ in
            { node, role, identifier in
                try requireClosed?(node, role, identifier)
                if identifier == "messageBodyField" {
                    guard role == "AXTextField" || role == "AXTextArea",
                          try !self.composerHasAttachmentEvidence(node, window: route.window,
                                transcript: route.transcript, inspect: requireClosed, deadline: deadline) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                    if !observedComposers.contains(where: { $0.sameIdentity(as: node) }) {
                        guard observedComposers.count < self.navigator.maxTraversalNodes else {
                            throw MessagesAXNavigationError.traversalLimit
                        }
                        observedComposers.append(node)
                    }
                }
            }
        } ?? pendingInspection
        // Window discovery is bounded by the navigator. A new branch first
        // returned during the final ancestry proof has never been checked for
        // nested editors or drafts. Stop even when its own role looks inert.
        var discovered: [any MessagesAXElement] = []
        let discovery: MessagesAXNavigator.InspectNode? = token.map { _ in
            { node, role, identifier in
                guard discovered.count < self.navigator.maxTraversalNodes else {
                    throw MessagesAXNavigationError.traversalLimit
                }
                discovered.append(node)
                try inspect?(node, role, identifier)
            }
        } ?? inspect
        let inspectChild: ((any MessagesAXElement) throws -> Void)? = inspect.map { inspect in
            { child in
                if token != nil {
                    let wasDiscovered = try discovered.contains { prior in
                        try checkMessagesAXDeadline(deadline)
                        return prior.sameIdentity(as: child)
                    }
                    guard wasDiscovered else { throw MessagesAXNavigationError.targetDrift }
                }
                let role = try child.role(deadline: deadline)
                try inspect(child, role, child.identifier(deadline: deadline))
            }
        }
        try navigator.checkProcess(route.process, deadline: deadline)
        let discoveryGraph = MessagesAXNavigator.ChildGraph()
        let current = try navigator.captureWindowTranscript(process: route.process, graph: discoveryGraph,
                                                             inspect: discovery, deadline: deadline)
        try refuseObservedDraft(in: discoveryGraph, window: route.window, transcript: route.transcript, deadline: deadline)
        guard current.window.sameIdentity(as: route.window), current.transcript.sameIdentity(as: route.transcript),
              try navigator.driver.messagesProcessIsFrontmost(route.process, deadline: deadline),
              let parent = try anchor.container.parent(deadline: deadline), parent.sameIdentity(as: route.transcript),
              let panel = try route.transcript.parent(deadline: deadline), panel.sameIdentity(as: anchor.panel) else {
            throw MessagesAXNavigationError.targetDrift
        }
        try route.proveDescendant(anchor.container, of: route.transcript, inspectChild: inspectChild, deadline: deadline)
        try route.proveDescendant(route.transcript, of: anchor.panel, inspectChild: inspectChild, deadline: deadline)
        try route.proveDescendant(anchor.panel, of: route.window, inspectChild: inspectChild, deadline: deadline)
        // Selection may clear or its leaf disappear. Inspect every subtree,
        // exempting only the retained container and original selected identity.
        func isCompetingSelection(_ node: any MessagesAXElement) throws -> Bool {
            guard !node.sameIdentity(as: anchor.container),
                  !node.sameIdentity(as: route.selected) else { return false }
            let selection = try node.selected(deadline: deadline)
            let editActions = try node.actions(deadline: deadline).filter {
                MessagesReactionAXAutomation.matchesAction($0, title: editTitle)
            }
            guard editActions.count <= 1 else { throw MessagesAXNavigationError.unknownAXValue }
            if !editActions.isEmpty && selection == nil {
                throw MessagesAXNavigationError.unknownAXValue
            }
            return selection == true
        }
        let containers = try route.transcript.children(limit: 256, deadline: deadline)
        guard containers.count <= 256 else { throw MessagesAXNavigationError.traversalLimit }
        guard containers.filter({ $0.sameIdentity(as: anchor.container) }).count == 1 else {
            throw MessagesAXNavigationError.targetDrift
        }
        for container in containers {
            if !container.sameIdentity(as: anchor.container) {
                let role = try container.role(deadline: deadline)
                try inspect?(container, role, container.identifier(deadline: deadline))
                if role == "AXGroup", try container.selected(deadline: deadline) == nil {
                    throw MessagesAXNavigationError.unknownAXValue
                }
            }
            let selected = try navigator.collect(from: container, window: route.window,
                traversalPolicy: .childrenOnly, deadline: deadline) { node, role, identifier in
                try inspect?(node, role, identifier)
                return try isCompetingSelection(node)
            }
            guard selected.isEmpty else { throw MessagesAXNavigationError.ambiguousSelectedMessage }
        }
        if token != nil {
            // An already-discovered wrapper can gain children during the ancestry
            // proof. Visit those branches before accepting the closed editor.
            let graph = MessagesAXNavigator.ChildGraph()
            let final = try navigator.captureWindowTranscript(process: route.process, graph: graph,
                                                               inspect: inspect, deadline: deadline)
            try refuseObservedDraft(in: graph, window: route.window, transcript: route.transcript, deadline: deadline)
            guard final.window.sameIdentity(as: route.window), final.transcript.sameIdentity(as: route.transcript),
                  let root = graph.nodes.firstIndex(where: { $0.element.sameIdentity(as: route.transcript) }),
                  let direct = graph.children[root],
                  let child = direct.first(where: { graph.nodes[$0].element.sameIdentity(as: anchor.container) }),
                  try graph.requireParent(of: child, deadline: deadline) == root,
                  graph.nodes[child].role == "AXGroup"
            else { throw MessagesAXNavigationError.targetDrift }
            try graph.requireAnchor(transcript: root, panel: anchor.panel, window: route.window, deadline: deadline)
            for index in try graph.descendants(of: [root], deadline: deadline) {
                let node = graph.nodes[index]
                if direct.contains(index), node.role == "AXGroup", !node.element.sameIdentity(as: anchor.container),
                   try node.element.selected(deadline: deadline) == nil {
                    throw MessagesAXNavigationError.unknownAXValue
                }
                if try isCompetingSelection(node.element) { throw MessagesAXNavigationError.ambiguousSelectedMessage }
            }
        }
        // A composer outside the anchor ancestry may be visited only once in
        // window discovery. Its children can change while that walk continues.
        for composer in observedComposers {
            try checkMessagesAXDeadline(deadline)
            guard try composer.processIdentifier(deadline: deadline) == route.process.identity.pid,
                  let owner = try composer.window(deadline: deadline), owner.sameIdentity(as: route.window),
                  try composer.identifier(deadline: deadline) == "messageBodyField" else {
                throw MessagesAXNavigationError.targetDrift
            }
            let role = try composer.role(deadline: deadline)
            guard role == "AXTextField" || role == "AXTextArea",
                  try composer.bodyTextSnapshot(deadline: deadline).provenEmpty,
                  try !composerHasAttachmentEvidence(composer, window: route.window,
                        transcript: route.transcript, inspect: requireClosed, deadline: deadline) else {
                throw MessagesAXNavigationError.targetDrift
            }
        }
        try checkMessagesAXDeadline(deadline)
    }

    func capture(route: MessagesAXRoute, anchor: Anchor, expectedText: String, deadline: WorkerDeadline,
                 allowPendingAppearance: Bool = false) throws -> Token {
        try checkMessagesAXDeadline(deadline)
        try validateAnchor(anchor, route: route, deadline: deadline)
        let confirmations = try navigator.collect(from: route.window, window: route.window,
            traversalPolicy: .childrenOnly, deadline: deadline) { node, role, _ in
            guard role == "AXButton", let title = try node.axDescription(deadline: deadline) else { return false }
            return title.utf8.elementsEqual(confirmTitle.utf8)
        }
        if confirmations.isEmpty && allowPendingAppearance {
            try requireInactive(route: route, deadline: deadline)
            throw MessagesEditObservationReadiness.notReady
        }
        guard confirmations.count == 1, let confirm = confirmations.first,
              let group = try confirm.parent(deadline: deadline) else { throw MessagesAXNavigationError.targetDrift }
        guard group.sameIdentity(as: anchor.panel) else { throw MessagesAXNavigationError.targetDrift }
        let fields = try navigator.collect(from: group, window: route.window,
            traversalPolicy: .childrenOnly, deadline: deadline) { _, role, identifier in
            role == "AXTextField" && identifier != "messageBodyField" && identifier != "CKBalloonTextView"
        }
        let cancellations = try navigator.collect(from: group, window: route.window,
            traversalPolicy: .childrenOnly, deadline: deadline) { node, role, _ in
            guard role == "AXButton", let title = try node.axDescription(deadline: deadline) else { return false }
            return title.utf8.elementsEqual(cancelTitle.utf8)
        }
        guard fields.count == 1, cancellations.count == 1, let field = fields.first, let cancel = cancellations.first,
              try field.enabled(deadline: deadline) == true, try field.valueSettable(deadline: deadline) == true,
              try confirm.enabled(deadline: deadline) != nil, try cancel.enabled(deadline: deadline) == true,
              try confirm.actions(deadline: deadline).filter({ $0 == "AXPress" }).count == 1 else {
            throw MessagesAXNavigationError.targetDrift
        }
        guard let host = try field.parent(deadline: deadline),
              try host.role(deadline: deadline) == "AXGroup",
              !host.sameIdentity(as: route.transcript),
              let hostParent = try host.parent(deadline: deadline), hostParent.sameIdentity(as: anchor.panel),
              let cancelParent = try cancel.parent(deadline: deadline), cancelParent.sameIdentity(as: anchor.panel) else {
            throw MessagesAXNavigationError.targetDrift
        }
        for node in [field, confirm, cancel] {
            try route.proveDescendant(node, of: group, deadline: deadline)
        }
        let drafts = try collectCheckingDraftAttachments(window: route.window, expectedTranscript: route.transcript, deadline: deadline) { node, role, identifier, _ in
            guard identifier == "messageBodyField", role == "AXTextField" || role == "AXTextArea" else { return false }
            return try !node.bodyTextSnapshot(deadline: deadline).provenEmpty
        }
        guard drafts.isEmpty else { throw MessagesAXNavigationError.targetDrift }
        let observed = try field.bodyTextSnapshot(deadline: deadline)
        guard observed.text.utf8.elementsEqual(expectedText.utf8) else { throw MessagesAXNavigationError.targetDrift }
        try checkMessagesAXDeadline(deadline)
        return Token(anchor: anchor, group: group, host: host, field: field, confirm: confirm, cancel: cancel)
    }

    func revalidate(_ token: Token, route: MessagesAXRoute, expectedText: String, deadline: WorkerDeadline) throws {
        let current = try capture(route: route, anchor: token.anchor, expectedText: expectedText, deadline: deadline)
        guard current.group.sameIdentity(as: token.group), current.host.sameIdentity(as: token.host), current.field.sameIdentity(as: token.field),
              current.confirm.sameIdentity(as: token.confirm), current.cancel.sameIdentity(as: token.cancel) else {
            throw MessagesAXNavigationError.targetDrift
        }
    }

    /// After the one confirmation, retained controls may disappear separately
    /// or become disabled. Observe closing; never recapture an active editor or
    /// repeat a mutation. Unknown reads and contradictory identities still fail.
    func requireCompleted(_ token: Token, route: MessagesAXRoute, expectedText: String,
                          deadline: WorkerDeadline, diagnostic: MessagesEditDiagnostic? = nil) throws {
        // This copy carries the stricter absence requirement only for this
        // observation. A detached host must never reappear during closure.
        var closing = self
        let inspectPending: MessagesAXNavigator.InspectNode = { node, role, identifier in
            if node.sameIdentity(as: token.host) {
                guard closing.detachedHost == nil, role == "AXGroup" else {
                    throw MessagesAXNavigationError.targetDrift
                }
                if let owner = try node.parent(deadline: deadline), !owner.sameIdentity(as: token.anchor.panel) {
                    throw MessagesAXNavigationError.targetDrift
                }
            }
            if let failure = self.retainedRoleFailure(node, role: role, token: token) {
                if failure == .completionFieldRoleChanged {
                    diagnostic?.recordChangedField(role: role, identifier: identifier)
                }
                diagnostic?.record(failure)
                throw MessagesAXNavigationError.targetDrift
            }
            try closing.inspectPendingControl(node, role: role, identifier: identifier, route: route, token: token, deadline: deadline)
        }
        diagnostic?.record(.completionAnchor)
        try validateAnchor(token.anchor, route: route, pendingInspection: inspectPending, deadline: deadline)
        diagnostic?.record(.completionScan)
        let (controls, listedRetained, host) = try completionControls(
            token, route: route, deadline: deadline, diagnostic: diagnostic)
        func trace(_ values: [any MessagesAXElement], rescan: Bool) {
            guard let diagnostic else { return }
            var mask: UInt8 = 0
            var foreign = false
            for value in values {
                if value.sameIdentity(as: token.field) { mask |= 1 }
                else if value.sameIdentity(as: token.confirm) { mask |= 2 }
                else if value.sameIdentity(as: token.cancel) { mask |= 4 }
                else { foreign = true }
            }
            diagnostic.recordScan(rescan: rescan, retainedMask: mask, foreignPresent: foreign)
        }
        trace(controls, rescan: false)
        var completionPath = MessagesEditDiagnostic.CompletionPath.initialAbsence
        if !controls.isEmpty {
            let retained = controls.contains { node in
                node.sameIdentity(as: token.field) || node.sameIdentity(as: token.confirm)
                    || node.sameIdentity(as: token.cancel)
            }
            diagnostic?.record(retained ? .completionOwnership : .completionInactive)
            func record(_ stage: MessagesEditDiagnostic.Stage) {
                if retained { diagnostic?.record(stage) }
            }
            var detachedControl = false
            for node in controls {
                try checkMessagesAXDeadline(deadline)
                record(.completionControlProcess)
                guard try node.processIdentifier(deadline: deadline) == route.process.identity.pid else {
                    throw MessagesAXNavigationError.targetDrift
                }
                record(.completionControlEnabled)
                guard try node.enabled(deadline: deadline) != nil else {
                    throw MessagesAXNavigationError.targetDrift
                }
                record(.completionControlParent)
                guard let parent = try node.parent(deadline: deadline) else {
                    // A scanned control can detach before its parent is read.
                    // Never accept the missing relationship alone or overlook
                    // a foreign control already observed in this snapshot.
                    guard controls.allSatisfy({ candidate in
                        candidate.sameIdentity(as: token.field)
                            || candidate.sameIdentity(as: token.confirm)
                            || candidate.sameIdentity(as: token.cancel)
                    }) else { throw MessagesAXNavigationError.targetDrift }
                    // Check attached siblings before a fresh scan can lose them.
                    detachedControl = true
                    continue
                }
                guard listedRetained.contains(where: { $0.sameIdentity(as: node) }) else {
                    throw MessagesAXNavigationError.targetDrift
                }
                if node.sameIdentity(as: token.field) {
                    record(.completionFieldIdentity)
                    let identifier = try node.identifier(deadline: deadline)
                    guard identifier != "messageBodyField", identifier != "CKBalloonTextView",
                          try node.role(deadline: deadline) == "AXTextField",
                          parent.sameIdentity(as: token.host) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                    if let hostParent = try token.host.parent(deadline: deadline) {
                        guard hostParent.sameIdentity(as: token.anchor.panel) else {
                            throw MessagesAXNavigationError.targetDrift
                        }
                    } else {
                        // The last field can still point to a host that just detached.
                        // Only the original panel's listing permits the single rescan.
                        guard controls.count == 1, host == .anchored else {
                            throw MessagesAXNavigationError.targetDrift
                        }
                        closing.detachedHost = token.host
                        detachedControl = true
                    }
                    guard try token.host.role(deadline: deadline) == "AXGroup",
                          try token.host.processIdentifier(deadline: deadline) == route.process.identity.pid,
                          let hostWindow = try token.host.window(deadline: deadline),
                          hostWindow.sameIdentity(as: route.window) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                    record(.completionOwnership)
                    guard try node.bodyTextSnapshot(deadline: deadline).text.utf8.elementsEqual(expectedText.utf8) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                } else {
                    record(.completionButtonIdentity)
                    guard node.sameIdentity(as: token.confirm) || node.sameIdentity(as: token.cancel),
                          parent.sameIdentity(as: token.anchor.panel),
                          try node.role(deadline: deadline) == "AXButton",
                          let label = try node.axDescription(deadline: deadline),
                          label.utf8.elementsEqual((node.sameIdentity(as: token.confirm) ? confirmTitle : cancelTitle).utf8) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                }
            }
            diagnostic?.record(.completionAnchor)
            try closing.validateAnchor(token.anchor, route: route, pendingInspection: inspectPending, deadline: deadline)
            guard detachedControl else {
                diagnostic?.record(.completionWait)
                throw MessagesEditObservationReadiness.notReady
            }
            diagnostic?.record(.completionRescan)
            let rescanned = try closing.completionControls(token, route: route, deadline: deadline, diagnostic: diagnostic, rescan: true)
            trace(rescanned.controls, rescan: true)
            guard rescanned.controls.isEmpty, closing.detachedHost == nil || rescanned.host == .absent else {
                throw MessagesAXNavigationError.targetDrift
            }
            completionPath = .rescannedAbsence
        }
        diagnostic?.record(.completionInactive)
        try closing.requireInactive(route: route, deadline: deadline, after: token)
        diagnostic?.record(.completionAnchor)
        try closing.validateAnchor(token.anchor, route: route, after: token, deadline: deadline)
        diagnostic?.recordCompletion(completionPath)
    }

    private func inspectPendingControl(_ node: any MessagesAXElement, role: String, identifier: String?,
                                       route: MessagesAXRoute, token: Token, deadline: WorkerDeadline) throws {
        if node.sameIdentity(as: token.field) {
            guard identifier != "messageBodyField", identifier != "CKBalloonTextView" else {
                throw MessagesAXNavigationError.targetDrift
            }
            return
        }
        if node.sameIdentity(as: token.confirm) || node.sameIdentity(as: token.cancel) { return }
        if identifier == "messageBodyField", role != "AXTextField" && role != "AXTextArea" {
            throw MessagesAXNavigationError.targetDrift
        }
        if role == "AXButton", let title = try node.axDescription(deadline: deadline),
           title.utf8.elementsEqual(confirmTitle.utf8) || title.utf8.elementsEqual(cancelTitle.utf8) {
            throw MessagesAXNavigationError.targetDrift
        }
        if role == "AXTextArea" && identifier != "messageBodyField"
            && identifier?.utf8.elementsEqual("CKBalloonTextView".utf8) != true {
            guard try isLinkPreview(node, role: role, identifier: identifier, window: route.window,
                                    transcript: route.transcript, deadline: deadline) else {
                throw MessagesAXNavigationError.targetDrift
            }
        }
        if role == "AXTextField", identifier != "messageBodyField",
           try node.subrole(deadline: deadline) != "AXSearchField" {
            throw MessagesAXNavigationError.targetDrift
        }
    }

    private func retainedRoleFailure(_ node: any MessagesAXElement, role: String,
                                     token: Token) -> MessagesEditDiagnostic.Stage? {
        if node.sameIdentity(as: token.field), role != "AXTextField" {
            return role == "AXUnknown" ? .completionFieldRoleUnknown : .completionFieldRoleChanged
        }
        if role != "AXButton" {
            if node.sameIdentity(as: token.confirm) {
                return role == "AXUnknown" ? .completionConfirmRoleUnknown : .completionConfirmRoleChanged
            }
            if node.sameIdentity(as: token.cancel) {
                return role == "AXUnknown" ? .completionCancelRoleUnknown : .completionCancelRoleChanged
            }
        }
        return nil
    }

    private enum HostObservation { case absent, anchored, unverified }

    private func completionControls(_ token: Token, route: MessagesAXRoute,
                                    deadline: WorkerDeadline, diagnostic: MessagesEditDiagnostic? = nil,
                                    rescan: Bool = false) throws -> (controls: [any MessagesAXElement],
                                                                     listed: [any MessagesAXElement],
                                                                     host: HostObservation) {
        var sawHost = false
        var retainedRoleFailure: MessagesEditDiagnostic.Stage?
        let checkRole: MessagesAXNavigator.InspectNode = { node, role, identifier in
            if node.sameIdentity(as: token.host) {
                guard role == "AXGroup" else { throw MessagesAXNavigationError.targetDrift }
                sawHost = true
            }
            if let failure = self.retainedRoleFailure(node, role: role, token: token) {
                if failure == .completionFieldRoleChanged {
                    diagnostic?.recordChangedField(role: role, identifier: identifier)
                }
                retainedRoleFailure = failure
                throw MessagesAXNavigationError.targetDrift
            }
        }
        // Only the three retained control identities can be added by linked
        // composer reads. Keep those observations even if a later read detaches.
        var linkedRetained: [any MessagesAXElement] = []
        var listedRetained: [any MessagesAXElement] = []
        var hostListings = 0
        var listedByPanel = false
        var controls = try collectCheckingDraftAttachments(window: route.window, expectedTranscript: route.transcript, deadline: deadline, inspectEdge: { parent, child in
            if child.sameIdentity(as: token.host) {
                hostListings += 1
                listedByPanel = parent.sameIdentity(as: token.anchor.panel)
            }
            let expectedParent: (any MessagesAXElement)?
            if child.sameIdentity(as: token.field) { expectedParent = token.host }
            else if child.sameIdentity(as: token.confirm) || child.sameIdentity(as: token.cancel) {
                expectedParent = token.anchor.panel
            } else { expectedParent = nil }
            if let expectedParent {
                guard parent.sameIdentity(as: expectedParent),
                      !listedRetained.contains(where: { $0.sameIdentity(as: child) }) else {
                    diagnostic?.record(.completionControlParent)
                    throw MessagesAXNavigationError.targetDrift
                }
                listedRetained.append(child)
            }
        }, nestedInspection: { node, role, identifier in
            try checkRole(node, role, identifier)
            if (node.sameIdentity(as: token.field) || node.sameIdentity(as: token.confirm) || node.sameIdentity(as: token.cancel)),
               !linkedRetained.contains(where: { $0.sameIdentity(as: node) }) {
                guard let owner = try node.window(deadline: deadline), owner.sameIdentity(as: route.window) else {
                    throw MessagesAXNavigationError.targetDrift
                }
                linkedRetained.append(node)
            }
            try self.inspectPendingControl(node, role: role, identifier: identifier, route: route, token: token, deadline: deadline)
        }, onReadFailure: { read in
                if let retainedRoleFailure {
                    diagnostic?.record(retainedRoleFailure)
                    return
                }
                switch read {
                case .role: diagnostic?.record(rescan ? .completionRescanRole : .completionScanRole)
                case .identifier: diagnostic?.record(rescan ? .completionRescanIdentifier : .completionScanIdentifier)
                case .predicate: diagnostic?.record(rescan ? .completionRescanPredicate : .completionScanPredicate)
                case .window: diagnostic?.record(rescan ? .completionRescanWindow : .completionScanWindow)
                case .children: diagnostic?.record(rescan ? .completionRescanChildren : .completionScanChildren)
                }
            }) { node, role, identifier, _ in
            try checkRole(node, role, identifier)
            if node.sameIdentity(as: token.field) || node.sameIdentity(as: token.confirm)
                || node.sameIdentity(as: token.cancel) {
                try self.inspectPendingControl(node, role: role, identifier: identifier, route: route, token: token, deadline: deadline)
                return true
            }
            let label = try node.axDescription(deadline: deadline)
            if let label, label.utf8.elementsEqual(confirmTitle.utf8)
                || label.utf8.elementsEqual(cancelTitle.utf8) { return true }
            guard role == "AXTextField" || role == "AXTextArea" else { return false }
            if role == "AXTextArea", identifier?.utf8.elementsEqual("CKBalloonTextView".utf8) == true { return false }
            if identifier == "messageBodyField" {
                return try !node.bodyTextSnapshot(deadline: deadline).provenEmpty
            }
            if role == "AXTextField", try node.subrole(deadline: deadline) == "AXSearchField" {
                return try !node.bodyTextSnapshot(deadline: deadline).provenEmpty
            }
            return try !isLinkPreview(node, role: role, identifier: identifier, window: route.window,
                                      transcript: route.transcript, deadline: deadline)
        }
        for node in linkedRetained where !controls.contains(where: { $0.sameIdentity(as: node) }) {
            controls.append(node)
        }
        let host: HostObservation
        if sawHost && hostListings == 1 && listedByPanel {
            host = .anchored
        } else {
            host = sawHost || hostListings > 0 ? .unverified : .absent
        }
        return (controls, listedRetained, host)
    }
}
