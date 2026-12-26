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
        let requireClosed = closureInspector(after: token, deadline: deadline)
        let unsafe = try collectCheckingDraftAttachments(window: window, expectedTranscript: expectedTranscript,
                                                       deadline: deadline, nestedInspection: requireClosed) { node, role, identifier in
            try isEditorOrDraft(node, role: role, identifier: identifier, after: token, deadline: deadline)
        }
        guard unsafe.isEmpty else { throw MessagesAXNavigationError.targetDrift }
        try navigator.checkProcess(process, deadline: deadline)
        guard try navigator.uniqueRootWindow(process: process, deadline: deadline).sameIdentity(as: window) else {
            throw MessagesAXNavigationError.targetDrift
        }
        try checkMessagesAXDeadline(deadline)
    }

    private func closureInspector(after token: Token?, deadline: WorkerDeadline) -> MessagesAXNavigator.InspectNode? {
        token.map { token in
            { node, role, identifier in
                if try self.isEditorOrDraft(node, role: role, identifier: identifier, after: token, deadline: deadline) {
                    throw MessagesAXNavigationError.targetDrift
                }
                if identifier == "messageBodyField", role != "AXTextField" && role != "AXTextArea" {
                    throw MessagesAXNavigationError.targetDrift
                }
            }
        }
    }

    private func isEditorOrDraft(_ node: any MessagesAXElement, role: String, identifier: String?,
                                 after token: Token?, deadline: WorkerDeadline) throws -> Bool {
        if let token, node.sameIdentity(as: token.field) || node.sameIdentity(as: token.confirm)
            || node.sameIdentity(as: token.cancel) { return true }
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
        return true
    }

    /// The same child-only scan supplies transcript identity and empty composers.
    /// Attachment checks follow that scan so they do not re-read the whole window.
    private func collectCheckingDraftAttachments(
        window: any MessagesAXElement, expectedTranscript: (any MessagesAXElement)?, deadline: WorkerDeadline,
        inspectEdge: ((any MessagesAXElement, any MessagesAXElement) throws -> Void)? = nil,
        nestedInspection: MessagesAXNavigator.InspectNode? = nil,
        onReadFailure: ((MessagesAXNavigator.TraversalRead) -> Void)? = nil,
        matching predicate: (any MessagesAXElement, String, String?) throws -> Bool
    ) throws -> [any MessagesAXElement] {
        var transcripts: [any MessagesAXElement] = []
        var emptyComposers: [any MessagesAXElement] = []
        let graph = MessagesAXNavigator.ChildGraph()
        var matches = try navigator.collect(from: window, window: window,
            traversalPolicy: .childrenOnly, graph: graph, deadline: deadline, inspectChildEdge: inspectEdge, onReadFailure: onReadFailure) { node, role, identifier in
            if (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView" {
                transcripts.append(node)
            }
            let matched = try predicate(node, role, identifier)
            // Each caller's predicate checks composer text before returning false.
            if identifier == "messageBodyField" {
                guard role == "AXTextField" || role == "AXTextArea" else {
                    throw MessagesAXNavigationError.targetDrift
                }
                if !matched { emptyComposers.append(node) }
            }
            return matched
        }
        try refuseObservedDraft(in: graph, window: window, transcript: expectedTranscript, deadline: deadline)
        guard !emptyComposers.isEmpty else { return matches }
        var draftComposers: [any MessagesAXElement] = []
        do {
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
                if try composerHasAttachmentEvidence(composer, window: window, transcript: expectedTranscript, inspect: nestedInspection, deadline: deadline) {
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

    private func refuseObservedDraft(in graph: MessagesAXNavigator.ChildGraph,
                                     window: any MessagesAXElement, transcript: (any MessagesAXElement)?,
                                     deadline: WorkerDeadline) throws {
        let roots = graph.nodes.indices.filter { graph.nodes[$0].identifier == "messageBodyField" }
        guard !roots.isEmpty, graph.nodes.contains(where: { attachment($0.role, $0.identifier) }) else { return }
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
                        guard try isTranscriptAttachment(node.element, graph.nodes[parent].element,
                                                         window: window, transcript: transcript,
                                                         deadline: deadline) else {
                            throw MessagesAXNavigationError.targetDrift
                        }
                    }
                }
            } else {
                guard ordinary.insert(index).inserted else { continue }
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


    private func isTranscriptAttachment(_ item: any MessagesAXElement, _ parent: any MessagesAXElement,
                                        window: any MessagesAXElement, transcript: (any MessagesAXElement)?,
                                        deadline: WorkerDeadline) throws -> Bool {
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
            try checkMessagesAXDeadline(deadline)
            let actions = try candidate.actions(deadline: deadline)
            if actions.contains(where: { MessagesReactionAXAutomation.matchesAction($0, title: editTitle) }) {
                return true
            }
            if !actions.isEmpty {
                let titles = try MessagesChatKitLocalizedStrings.live().resolveReplyTitles(deadline: deadline)
                if actions.contains(where: { action in
                    titles.contains { MessagesReactionAXAutomation.matchesAction(action, title: $0) }
                }) { return true }
            }
        }
        return false
    }

    private func composerHasAttachmentEvidence(_ composer: any MessagesAXElement,
                                               window: any MessagesAXElement,
                                               transcript: (any MessagesAXElement)?,
                                               inspect: MessagesAXNavigator.InspectNode? = nil,
                                               deadline: WorkerDeadline) throws -> Bool {
        // Only the child hierarchy of the retained transcript qualifies as
        // transcript content. A link leaving that hierarchy may expose a draft.
        let matches = try navigator.collect(from: composer, window: window,
            traversalPolicy: .childrenAndLinks, linkedTranscript: transcript,
            isMessageContent: { item, parent in
                try isTranscriptAttachment(item, parent, window: window, transcript: transcript, deadline: deadline)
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
            return attachment(role, identifier)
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
        let requireClosed = closureInspector(after: token, deadline: deadline)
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
        let drafts = try collectCheckingDraftAttachments(window: route.window, expectedTranscript: route.transcript, deadline: deadline) { node, role, identifier in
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
        let inspectPending: MessagesAXNavigator.InspectNode = { node, role, identifier in
            if let failure = self.retainedRoleFailure(node, role: role, token: token) {
                if failure == .completionFieldRoleChanged {
                    diagnostic?.recordChangedField(role: role, identifier: identifier)
                }
                diagnostic?.record(failure)
                throw MessagesAXNavigationError.targetDrift
            }
            try self.inspectPendingControl(node, role: role, identifier: identifier, token: token, deadline: deadline)
        }
        diagnostic?.record(.completionAnchor)
        try validateAnchor(token.anchor, route: route, pendingInspection: inspectPending, deadline: deadline)
        diagnostic?.record(.completionScan)
        let (controls, listedRetained) = try completionControls(token, route: route, deadline: deadline,
                                                                diagnostic: diagnostic)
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
                          parent.sameIdentity(as: token.host),
                          let hostParent = try token.host.parent(deadline: deadline),
                          hostParent.sameIdentity(as: token.anchor.panel),
                          try token.host.role(deadline: deadline) == "AXGroup",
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
            try validateAnchor(token.anchor, route: route, pendingInspection: inspectPending, deadline: deadline)
            guard detachedControl else {
                diagnostic?.record(.completionWait)
                throw MessagesEditObservationReadiness.notReady
            }
            diagnostic?.record(.completionRescan)
            let rescanned = try completionControls(token, route: route, deadline: deadline, diagnostic: diagnostic, rescan: true).controls
            trace(rescanned, rescan: true)
            guard rescanned.isEmpty else {
                throw MessagesAXNavigationError.targetDrift
            }
            completionPath = .rescannedAbsence
        }
        diagnostic?.record(.completionInactive)
        try requireInactive(route: route, deadline: deadline, after: token)
        diagnostic?.record(.completionAnchor)
        try validateAnchor(token.anchor, route: route, after: token, deadline: deadline)
        diagnostic?.recordCompletion(completionPath)
    }

    private func inspectPendingControl(_ node: any MessagesAXElement, role: String, identifier: String?,
                                       token: Token, deadline: WorkerDeadline) throws {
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
        // The anchor walk has read role and identifier. An unowned text
        // area with neither native classification is already contradictory.
        if role == "AXTextArea" && identifier != "messageBodyField"
            && identifier?.utf8.elementsEqual("CKBalloonTextView".utf8) != true {
            throw MessagesAXNavigationError.targetDrift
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

    private func completionControls(_ token: Token, route: MessagesAXRoute,
                                    deadline: WorkerDeadline, diagnostic: MessagesEditDiagnostic? = nil,
                                    rescan: Bool = false) throws -> (controls: [any MessagesAXElement],
                                                                     listed: [any MessagesAXElement]) {
        var retainedRoleFailure: MessagesEditDiagnostic.Stage?
        let checkRole: MessagesAXNavigator.InspectNode = { node, role, identifier in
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
        var controls = try collectCheckingDraftAttachments(window: route.window, expectedTranscript: route.transcript, deadline: deadline, inspectEdge: { parent, child in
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
            try self.inspectPendingControl(node, role: role, identifier: identifier, token: token, deadline: deadline)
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
            }) { node, role, identifier in
            try checkRole(node, role, identifier)
            if node.sameIdentity(as: token.field) || node.sameIdentity(as: token.confirm)
                || node.sameIdentity(as: token.cancel) {
                try self.inspectPendingControl(node, role: role, identifier: identifier, token: token, deadline: deadline)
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
            return true
        }
        for node in linkedRetained where !controls.contains(where: { $0.sameIdentity(as: node) }) {
            controls.append(node)
        }
        return (controls, listedRetained)
    }
}
