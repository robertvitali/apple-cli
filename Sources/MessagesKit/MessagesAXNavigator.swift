import Foundation
import AppleKit

struct MessagesAXNavigator {
    typealias TargetEligibility = (any MessagesAXElement, WorkerDeadline) throws -> Bool

    enum TraversalRead { case role, identifier, predicate, window, children }

    enum TraversalPolicy {
        case childrenAndLinks
        case childrenOnly
    }

    let driver: any MessagesAXProcessDriving
    let maxTraversalNodes: Int
    let maxTraversalDepth: Int
    let maxChildren: Int
    let readinessNow: () -> UInt64
    let readinessPause: (UInt64) -> Void

    init(driver: any MessagesAXProcessDriving, maxTraversalNodes: Int = 2_048, maxTraversalDepth: Int = 32,
         maxChildren: Int = 256, readinessNow: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         readinessPause: @escaping (UInt64) -> Void = { Thread.sleep(forTimeInterval: Double($0) / 1_000_000_000) }) {
        self.driver = driver
        self.maxTraversalNodes = maxTraversalNodes
        self.maxTraversalDepth = maxTraversalDepth
        self.maxChildren = maxChildren
        self.readinessNow = readinessNow
        self.readinessPause = readinessPause
    }

    func captureRoute(process: MessagesAXProcess, isTargetEligible: TargetEligibility,
                      deadline: WorkerDeadline) throws -> MessagesAXRoute {
        try captureRouteSnapshot(process: process, isTargetEligible: isTargetEligible,
                                 expectedWindow: nil, expectedTranscript: nil, deadline: deadline).route()
    }

    // Indices refer to the bounded discovery queue. Record physical child
    // relationships even if a link discovered the same node first.
    final class ChildGraph {
        struct Node {
            let element: any MessagesAXElement
            let role: String
            let identifier: String?
        }
        fileprivate(set) var nodes: [Node] = []
        fileprivate(set) var children: [Int: [Int]] = [:]

        fileprivate(set) var links: [Int: [Int]] = [:]
        fileprivate(set) var parents: [Int: [Int]] = [:]

        // Links can expose a detached subtree. Only recorded child edges with
        // matching native parents establish physical ancestry.
        func requireParent(of child: Int, deadline: WorkerDeadline) throws -> Int {
            try checkMessagesAXDeadline(deadline)
            guard let owners = parents[child], owners.count == 1, let parent = owners.first,
                  let current = try nodes[child].element.parent(deadline: deadline),
                  current.sameIdentity(as: nodes[parent].element) else {
                throw MessagesAXNavigationError.targetDrift
            }
            return parent
        }

        func requireAnchor(transcript: Int, panel: any MessagesAXElement,
                           window: any MessagesAXElement, deadline: WorkerDeadline) throws {
            var current = try requireParent(of: transcript, deadline: deadline)
            guard nodes[current].role == "AXGroup", nodes[current].element.sameIdentity(as: panel),
                  nodes[0].element.sameIdentity(as: window) else {
                throw MessagesAXNavigationError.targetDrift
            }
            var visited = Set<Int>()
            while current != 0 {
                guard visited.insert(current).inserted else { throw MessagesAXNavigationError.targetDrift }
                current = try requireParent(of: current, deadline: deadline)
            }
        }


        func descendants(of roots: [Int], deadline: WorkerDeadline) throws -> Set<Int> {
            var visited = Set<Int>()
            var pending = roots
            while let index = pending.popLast() {
                try checkMessagesAXDeadline(deadline)
                for child in children[index] ?? [] where visited.insert(child).inserted {
                    pending.append(child)
                }
            }
            return visited
        }
    }

    typealias InspectNode = (any MessagesAXElement, String, String?) throws -> Void

    func captureWindowTranscript(process: MessagesAXProcess, graph: ChildGraph? = nil,
                                 inspect: InspectNode? = nil,
                                 deadline: WorkerDeadline) throws -> (window: any MessagesAXElement, transcript: any MessagesAXElement) {
        let window = try uniqueRootWindow(process: process, deadline: deadline)
        let transcripts = try collect(from: window, window: window, graph: graph, deadline: deadline) { node, role, identifier in
            try inspect?(node, role, identifier)
            return (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView"
        }
        guard transcripts.count == 1, let transcript = transcripts.first else {
            throw MessagesAXNavigationError.targetDrift
        }
        return (window, transcript)
    }

    func captureInitialRoute(process: MessagesAXProcess, isTargetEligible: TargetEligibility,
                             deadline: WorkerDeadline) throws -> MessagesAXRoute {
        let started = readinessNow()
        let cap: UInt64 = 750_000_000
        let localDeadline = WorkerDeadline.millisecondsFromNow(750)
        let readDeadline = deadline.remainingNanoseconds <= localDeadline.remainingNanoseconds ? deadline : localDeadline
        var expectedWindow: (any MessagesAXElement)?
        var expectedTranscript: (any MessagesAXElement)?
        func remainingLocalBudget() throws -> UInt64 {
            try checkMessagesAXDeadline(deadline)
            if readDeadline.expired { throw MessagesAXNavigationError.targetDrift }
            let now = readinessNow()
            guard now >= started, now - started < cap else { throw MessagesAXNavigationError.targetDrift }
            return cap - (now - started)
        }
        for attempt in 0...15 {
            try checkMessagesAXDeadline(deadline)
            do {
                let snapshot = try captureRouteSnapshot(process: process, isTargetEligible: isTargetEligible,
                                                        expectedWindow: expectedWindow,
                                                        expectedTranscript: expectedTranscript,
                                                        deadline: readDeadline)
                _ = try remainingLocalBudget()
                switch snapshot {
                case .available(let route):
                    try checkMessagesAXDeadline(deadline)
                    return route
                case .zeroSelected(let window, let transcript):
                    expectedWindow = window
                    expectedTranscript = transcript
                }
            } catch MessagesAXNavigationError.deadlineExpired {
                try checkMessagesAXDeadline(deadline)
                throw MessagesAXNavigationError.targetDrift
            }
            guard attempt < 15 else { throw MessagesAXNavigationError.targetDrift }
            let pause = min(50_000_000, try remainingLocalBudget(), readDeadline.remainingNanoseconds)
            guard pause > 0 else { throw MessagesAXNavigationError.targetDrift }
            readinessPause(pause)
            try checkMessagesAXDeadline(deadline)
        }
        throw MessagesAXNavigationError.targetDrift
    }

    private enum CaptureRouteSnapshot {
        case available(MessagesAXRoute)
        case zeroSelected(any MessagesAXElement, any MessagesAXElement)

        func route() throws -> MessagesAXRoute {
            switch self {
            case .available(let route): return route
            case .zeroSelected: throw MessagesAXNavigationError.targetDrift
            }
        }
    }

    private func captureRouteSnapshot(process: MessagesAXProcess, isTargetEligible: TargetEligibility,
                                      expectedWindow: (any MessagesAXElement)?,
                                      expectedTranscript: (any MessagesAXElement)?,
                                      deadline: WorkerDeadline) throws -> CaptureRouteSnapshot {
        let (rootWindow, transcript) = try captureWindowTranscript(process: process, deadline: deadline)
        if let expectedWindow, !rootWindow.sameIdentity(as: expectedWindow) {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        if let expectedTranscript, !transcript.sameIdentity(as: expectedTranscript) {
            throw MessagesAXNavigationError.targetDrift
        }
        let messages = try collect(from: transcript, window: rootWindow, deadline: deadline) { element, _, _ in
            guard try isTargetEligible(element, deadline) else { return false }
            guard let selected = try element.selected(deadline: deadline) else {
                throw MessagesAXNavigationError.unknownAXValue
            }
            return selected
        }
        guard messages.count <= 1 else {
            throw MessagesAXNavigationError.ambiguousSelectedMessage
        }
        guard let message = messages.first else { return .zeroSelected(rootWindow, transcript) }
        return .available(MessagesAXRoute(process: process, window: rootWindow, transcript: transcript, selected: message))
    }

    func revalidate(_ route: MessagesAXRoute, isTargetEligible: TargetEligibility,
                    deadline: WorkerDeadline) throws {
        let current = try captureRoute(process: route.process, isTargetEligible: isTargetEligible, deadline: deadline)
        guard route.window.sameIdentity(as: current.window),
              route.transcript.sameIdentity(as: current.transcript),
              route.selected.sameIdentity(as: current.selected) else {
            throw MessagesAXNavigationError.targetDrift
        }
        try checkMessagesAXDeadline(deadline)
    }

    func uniqueCurrentWindow(_ route: MessagesAXRoute, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        let window = try uniqueRootWindow(process: route.process, deadline: deadline)
        guard window.sameIdentity(as: route.window) else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        return window
    }

    func uniqueRootWindow(process: MessagesAXProcess, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        let windows = try conversationWindows(process: process, deadline: deadline)
        guard windows.count == 1, let window = windows.first else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        guard try window.role(deadline: deadline) == "AXWindow",
              try window.processIdentifier(deadline: deadline) == process.identity.pid else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        try checkProcess(process, deadline: deadline)
        return window
    }

    // Window sharing adds a non-conversation AXDialog beside SceneWindow.
    // Recognize only its observed, inert structure; other dialogs and unknown
    // attributes remain ambiguous. Never act on the sharing control itself.
    func conversationWindows(process: MessagesAXProcess, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        try conversationWindowSnapshot(process: process, deadline: deadline).conversation
    }

    func conversationWindowSnapshot(process: MessagesAXProcess, deadline: WorkerDeadline) throws
        -> (direct: [any MessagesAXElement], conversation: [any MessagesAXElement]) {
        try checkProcess(process, deadline: deadline)
        let windows = try process.root.directWindows(limit: maxChildren, deadline: deadline)
        guard windows.count > 1 else { return (windows, windows) }
        let first = try sharingWindowSnapshot(windows, process: process, deadline: deadline)
        let current = try process.root.directWindows(limit: maxChildren, deadline: deadline)
        let second = try sharingWindowSnapshot(current, process: process, deadline: deadline)
        guard first.scene.sameIdentity(as: second.scene),
              first.overlay.sameIdentity(as: second.overlay),
              first.button.sameIdentity(as: second.button),
              first.relationships == second.relationships else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        try checkProcess(process, deadline: deadline)
        return (current, [second.scene])
    }

    private func sharingWindowSnapshot(_ windows: [any MessagesAXElement], process: MessagesAXProcess,
                                       deadline: WorkerDeadline) throws -> (scene: any MessagesAXElement,
                                                                          overlay: any MessagesAXElement,
                                                                          button: any MessagesAXElement,
                                                                          relationships: [MessagesAXRelationshipCount]) {
        guard windows.count == 2, !windows[0].sameIdentity(as: windows[1]) else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        for window in windows {
            guard try window.role(deadline: deadline) == "AXWindow",
                  try window.processIdentifier(deadline: deadline) == process.identity.pid,
                  let parent = try window.parent(deadline: deadline), parent.sameIdentity(as: process.root) else {
                throw MessagesAXRouteDrift(.windowMismatch)
            }
        }
        let sceneIndex: Int
        if try windows[0].identifier(deadline: deadline) == "SceneWindow" { sceneIndex = 0 }
        else { sceneIndex = 1 }
        let scene = windows[sceneIndex]
        let overlay = windows[1 - sceneIndex]
        guard try scene.identifier(deadline: deadline) == "SceneWindow",
              try scene.subrole(deadline: deadline) == "AXStandardWindow",
              try overlay.identifier(deadline: deadline) != "SceneWindow",
              try overlay.subrole(deadline: deadline) == "AXDialog",
              try overlay.mainWindow(deadline: deadline) == false,
              try overlay.focused(deadline: deadline) == false else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        let children = try overlay.children(limit: maxChildren, deadline: deadline)
        guard children.count == 1, let button = children.first,
              try button.role(deadline: deadline) == "AXButton",
              try button.axTitle(deadline: deadline) == "WindowSharingSessionButton",
              try button.processIdentifier(deadline: deadline) == process.identity.pid,
              let parent = try button.parent(deadline: deadline), parent.sameIdentity(as: overlay),
              try button.window(deadline: deadline) == nil else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        let overlayLinks = try overlay.relationshipCount(.linkedElements, limit: maxChildren, deadline: deadline)
        let buttonChildren = try button.relationshipCount(.children, limit: maxChildren, deadline: deadline)
        let buttonLinks = try button.relationshipCount(.linkedElements, limit: maxChildren, deadline: deadline)
        // The system sharing affordance reports unsupported links and no-value
        // leaf children on current macOS. These explicit states are part of the
        // recognized shape, not claims that an array was successfully read.
        // Require the same states in both complete snapshots; reject other
        // absence states, positive counts, errors and every unknown adapter.
        guard (overlayLinks == .unsupported || overlayLinks == .available(0)),
              (buttonChildren == .noValue || buttonChildren == .available(0)),
              (buttonLinks == .unsupported || buttonLinks == .available(0)) else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        try checkMessagesAXDeadline(deadline)
        return (scene, overlay, button, [overlayLinks, buttonChildren, buttonLinks])
    }

    func checkProcess(_ expected: MessagesAXProcess, deadline: WorkerDeadline) throws {
        try checkMessagesAXDeadline(deadline)
        let current = try driver.canonicalMessagesProcess(deadline: deadline)
        guard current.identity == expected.identity, expected.root.sameIdentity(as: current.root) else {
            throw MessagesAXNavigationError.targetDrift
        }
        try checkMessagesAXDeadline(deadline)
    }

    func retainedRouteDiscovery(process: MessagesAXProcess, originalRoute: MessagesAXRoute,
                                isTargetEligible: TargetEligibility,
                                deadline: WorkerDeadline) throws -> MessagesAXRetainedRouteDiscovery {
        try checkProcess(process, deadline: deadline)
        let window = try uniqueRootWindow(process: process, deadline: deadline)
        guard window.sameIdentity(as: originalRoute.window) else { throw MessagesAXRouteDrift(.windowMismatch) }
        let transcripts = try collect(from: window, window: window, deadline: deadline) { _, role, identifier in
            (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView"
        }
        guard !transcripts.isEmpty else { return .unavailable(.missingTranscript) }
        guard transcripts.count == 1, let transcript = transcripts.first else {
            throw MessagesAXRouteDrift(.relationshipCountChanged)
        }
        guard transcript.sameIdentity(as: originalRoute.transcript) else {
            throw MessagesAXRouteDrift(.replacedTranscript)
        }
        let messages = try collect(from: transcript, window: window, deadline: deadline) { element, _, _ in
            element.sameIdentity(as: originalRoute.selected)
        }
        guard !messages.isEmpty else { return .unavailable(.missingRetainedTarget) }
        guard messages.count == 1 else { throw MessagesAXRouteDrift(.relationshipCountChanged) }
        guard try isTargetEligible(messages[0], deadline) else {
            throw MessagesAXRouteDrift(.retainedTargetActionMissing)
        }
        return .available(MessagesAXRoute(process: process, window: window,
                                          transcript: transcript, selected: messages[0]))
    }

    func collect(from root: any MessagesAXElement, window: (any MessagesAXElement)? = nil,
                 traversalPolicy: TraversalPolicy = .childrenAndLinks,
                 requiringChildless leaf: (any MessagesAXElement)? = nil,
                 observeEdges: ((any MessagesAXElement, [any MessagesAXElement], [any MessagesAXElement]) -> Void)? = nil,
                 graph: ChildGraph? = nil,
                 linkedTranscript: (any MessagesAXElement)? = nil,
                 isMessageContent: ((ChildGraph.Node, ChildGraph.Node) throws -> Bool)? = nil,
                 deadline: WorkerDeadline,
                 inspectChildEdge: ((any MessagesAXElement, any MessagesAXElement) throws -> Void)? = nil,
                 onReadFailure: ((TraversalRead) -> Void)? = nil,
                 matching predicate: (any MessagesAXElement, String, String?) throws -> Bool) throws -> [any MessagesAXElement] {
        guard maxTraversalNodes > 0, maxTraversalDepth >= 0, maxChildren >= 0 else {
            throw MessagesAXNavigationError.traversalLimit
        }
        func read<Value>(_ phase: TraversalRead, _ body: () throws -> Value) throws -> Value {
            do { return try body() }
            catch { onReadFailure?(phase); throw error }
        }
        var discovered: [(element: any MessagesAXElement, depth: Int, transcriptContent: Bool,
                          parent: ChildGraph.Node?)] = [(root, 0, false, nil)]
        var cursor = 0
        var matches: [any MessagesAXElement] = []
        while cursor < discovered.count {
            try checkMessagesAXDeadline(deadline)
            let (next, depth, transcriptContent, parent) = discovered[cursor]
            cursor += 1
            let role = try read(.role) { try next.role(deadline: deadline) }
            let identifier = try read(.identifier) { try next.identifier(deadline: deadline) }
            guard role.utf8.count <= 128, identifier.map({ $0.utf8.count <= 2048 }) ?? true else {
                throw MessagesAXNavigationError.unknownAXValue
            }
            let observed = ChildGraph.Node(element: next, role: role, identifier: identifier)
            graph?.nodes.append(observed)
            if try read(.predicate, { try predicate(next, role, identifier) }) {
                if let window {
                    try read(.window) {
                        guard let owner = try next.window(deadline: deadline) else {
                            throw MessagesAXNavigationError.unknownAXValue
                        }
                        try checkMessagesAXDeadline(deadline)
                        guard owner.sameIdentity(as: window) else { throw MessagesAXRouteDrift(.windowMismatch) }
                    }
                }
                if transcriptContent, let parent, let isMessageContent {
                    guard let current = try next.parent(deadline: deadline), current.sameIdentity(as: parent.element),
                          try isMessageContent(observed, parent) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                } else {
                    matches.append(next)
                }
            }
            try checkMessagesAXDeadline(deadline)
            let children: [any MessagesAXElement]
            if let leaf, next.sameIdentity(as: leaf) {
                guard try next.relationshipCount(.children, limit: maxChildren, deadline: deadline) == .available(0),
                      try next.children(limit: 1, deadline: deadline).isEmpty else {
                    throw MessagesAXRouteDrift(.relationshipCountChanged)
                }
                children = []
            } else {
                children = try read(.children) { try next.children(limit: maxChildren, deadline: deadline) }
            }
            try checkMessagesAXDeadline(deadline)
            guard children.count <= maxChildren else { throw MessagesAXNavigationError.traversalLimit }
            // A link into the retained transcript can reach sent content through its
            // child tree. Other links can lead outside that tree, including back to
            // a composer. Visit both paths when they reach the same element.
            let childIsContent = transcriptContent && identifier != "messageBodyField"
            func enqueue(_ candidate: any MessagesAXElement, asContent: Bool,
                         parent: ChildGraph.Node? = nil) throws -> Int {
                let known = try discovered.firstIndex { entry in
                    try checkMessagesAXDeadline(deadline)
                    return entry.transcriptContent == asContent && entry.element.sameIdentity(as: candidate)
                }
                if let known { return known }
                guard discovered.count < maxTraversalNodes, depth < maxTraversalDepth else {
                    throw MessagesAXNavigationError.traversalLimit
                }
                discovered.append((candidate, depth + 1, asContent, parent))
                return discovered.count - 1
            }
            for child in children {
                try inspectChildEdge?(next, child)
                if childIsContent {
                    try checkMessagesAXDeadline(deadline)
                    guard let parent = try child.parent(deadline: deadline), parent.sameIdentity(as: next) else {
                        throw MessagesAXNavigationError.targetDrift
                    }
                }
                let childIndex = try enqueue(child, asContent: childIsContent, parent: childIsContent ? observed : nil)
                graph?.children[cursor - 1, default: []].append(childIndex)
                graph?.parents[childIndex, default: []].append(cursor - 1)
            }
            if traversalPolicy == .childrenAndLinks {
                let remaining = maxChildren - children.count
                let linked = try next.linkedElements(limit: remaining, deadline: deadline)
                try checkMessagesAXDeadline(deadline)
                guard linked.count <= remaining else { throw MessagesAXNavigationError.traversalLimit }
                observeEdges?(next, children, linked)
                for candidate in linked {
                    try checkMessagesAXDeadline(deadline)
                    let entersTranscript = linkedTranscript.map { candidate.sameIdentity(as: $0) } ?? false
                    let linkIndex = try enqueue(candidate, asContent: entersTranscript)
                    graph?.links[cursor - 1, default: []].append(linkIndex)
                }
            } else {
                observeEdges?(next, children, [])
            }
        }
        try checkMessagesAXDeadline(deadline)
        return matches
    }
}
