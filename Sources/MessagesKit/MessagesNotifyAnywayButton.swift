import AppleKit
import Foundation

struct MessagesNotifyAnywayButton {
    private typealias Element = any MessagesAXElement
    typealias LabelSource = (any MessagesAXElement, WorkerDeadline) throws -> MessagesActivityIndicators.Labels

    private final class Attempt {
        var started = false
    }

    private struct Snapshot {
        let prefix: [Element]
        let suffix: [Element]
        let controls: [Element]
        let button: Element?
        let title: String
        let quiet: String?
    }

    private let anchor: MessagesTypingAX
    private let snapshot: Snapshot
    private let labels: LabelSource
    private let attempt: Attempt

    static func capture(anchor: MessagesTypingAX, deadline: WorkerDeadline,
                        retaining: Self? = nil) throws -> Self {
        try capture(anchor: anchor, deadline: deadline, retaining: retaining,
                    labels: MessagesActivityIndicators.liveLabels)
    }

    // Synthetic localization seam. Production resolves labels anew on every scan.
    static func capture(anchor: MessagesTypingAX, deadline: WorkerDeadline,
                        retaining prior: Self? = nil, labels: @escaping LabelSource) throws -> Self {
        if let prior { try prior.requireAnchor(anchor) }
        let current = try inspect(anchor, deadline: deadline, labels: labels)
        guard let button = current.button else { throw MessagesAXNavigationError.targetDrift }
        try requireWindow(anchor, snapshot: current, deadline: deadline)
        if let prior {
            guard same(current.prefix, prior.snapshot.prefix),
                  same(current.suffix, prior.snapshot.suffix),
                  same(current.controls, prior.snapshot.controls),
                  prior.snapshot.button?.sameIdentity(as: button) == true,
                  current.title == prior.snapshot.title,
                  current.quiet == prior.snapshot.quiet else {
                throw MessagesAXNavigationError.targetDrift
            }
        }
        return Self(anchor: anchor, snapshot: current, labels: labels,
                    attempt: prior?.attempt ?? Attempt())
    }

    func press(anchor: MessagesTypingAX, deadline: WorkerDeadline,
               check: () throws -> Void) throws {
        guard !attempt.started else { throw MessagesAXNavigationError.targetDrift }
        attempt.started = true

        try check()
        let current = try Self.capture(anchor: anchor, deadline: deadline,
                                       retaining: self, labels: labels)
        guard let button = current.snapshot.button else {
            throw MessagesAXNavigationError.targetDrift
        }
        try check()
        try checkMessagesAXDeadline(deadline)
        try button.performAction(named: "AXPress", latestStart: deadline, deadline: deadline)
    }

    func requireGone(anchor: MessagesTypingAX, deadline: WorkerDeadline) throws {
        try requireAnchor(anchor)
        // Removing the final row is insufficient. Messages can move the
        // original control into an existing row, or create a new instance.
        guard let original = snapshot.button else { throw MessagesAXNavigationError.targetDrift }
        let current = try Self.inspect(anchor, deadline: deadline, labels: labels)
        guard Self.same(current.prefix, snapshot.prefix),
              current.title == snapshot.title,
              current.quiet == snapshot.quiet,
              current.button == nil else {
            throw MessagesAXNavigationError.targetDrift
        }
        try Self.requireWindow(anchor, snapshot: current, excluding: original, deadline: deadline)
    }

    private static func requireWindow(_ anchor: MessagesTypingAX, snapshot: Snapshot,
                                      excluding original: Element? = nil, deadline: WorkerDeadline) throws {
        let navigator = MessagesAXNavigator(driver: LiveMessagesReplyComposerAXDriver())
        let graph = MessagesAXNavigator.ChildGraph()
        let controls = try navigator.collect(from: anchor.window, traversalPolicy: .childrenOnly,
                                             graph: graph, deadline: deadline) { element, role, _ in
            if let original, element.sameIdentity(as: original) { return true }
            guard role == "AXButton" else { return false }
            let labels = [try element.axTitle(deadline: deadline), try element.axDescription(deadline: deadline),
                          try element.candidateValueText(deadline: deadline)]
            return labels.contains(snapshot.title)
        }
        _ = try MessagesTypingAX.resolve(graph, text: anchor.text, process: anchor.process,
                                         window: anchor.window, deadline: deadline, retaining: anchor,
                                         visible: anchor.visible)
        let drift = MessagesAXNavigationError.targetDrift
        guard same(controls, snapshot.button.map { [$0] } ?? []),
              graph.parents[0] == nil,
              let transcript = graph.nodes.firstIndex(where: { $0.element.sameIdentity(as: anchor.transcript) }),
              let rows = graph.children[transcript],
              same(rows.map { graph.nodes[$0].element }, snapshot.prefix + snapshot.suffix),
              !snapshot.prefix.isEmpty else { throw drift }
        try graph.requireAnchor(transcript: transcript, panel: anchor.panel, window: anchor.window, deadline: deadline)

        // The traversal deduplicates elements, but preserves every parent edge.
        // The final message and each indicator must have one physical path.
        let targetRow = rows[snapshot.prefix.count - 1]
        guard let bubble = graph.nodes.firstIndex(where: { $0.element.sameIdentity(as: anchor.bubble) }) else { throw drift }
        var node = bubble
        var visited = Set<Int>()
        while node != targetRow {
            guard visited.insert(node).inserted else { throw drift }
            let parent = try graph.requireParent(of: node, deadline: deadline)
            guard graph.children[parent] == [node] else { throw drift }
            node = parent
        }
        guard try graph.requireParent(of: targetRow, deadline: deadline) == transcript else { throw drift }
        for (index, control) in snapshot.controls.enumerated() {
            let row = rows[snapshot.prefix.count + index]
            guard try graph.requireParent(of: row, deadline: deadline) == transcript,
                  let children = graph.children[row], children.count == 1,
                  let child = children.first, graph.nodes[child].element.sameIdentity(as: control),
                  try graph.requireParent(of: child, deadline: deadline) == row,
                  graph.children[child]?.isEmpty ?? true else { throw drift }
        }
    }

    private func requireAnchor(_ current: MessagesTypingAX) throws {
        guard anchor.process.identity == current.process.identity,
              anchor.process.root.sameIdentity(as: current.process.root),
              anchor.window.sameIdentity(as: current.window),
              anchor.transcript.sameIdentity(as: current.transcript),
              anchor.bubble.sameIdentity(as: current.bubble),
              anchor.field.sameIdentity(as: current.field),
              anchor.parent.sameIdentity(as: current.parent),
              anchor.panel.sameIdentity(as: current.panel),
              anchor.text.utf8.elementsEqual(current.text.utf8) else {
            throw MessagesAXNavigationError.targetDrift
        }
    }

    private static func same(_ lhs: [Element], _ rhs: [Element]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.sameIdentity(as: $1)
        }
    }

    private static func inspect(_ anchor: MessagesTypingAX, deadline: WorkerDeadline,
                                labels: LabelSource) throws -> Snapshot {
        let drift = MessagesAXNavigationError.targetDrift
        let rowRoles = ["AXGroup", "AXCell", "AXRow"]
        try checkMessagesAXDeadline(deadline)
        let localized = try labels(anchor.window, deadline)
        guard let title = localized.button else {
            throw MessagesAXNavigationError.unknownAXValue
        }

        var edges: [(parent: Element, children: [Element], limit: Int)] = []

        func children(_ parent: Element, limit: Int) throws -> [Element] {
            let nodes = try parent.children(limit: limit, deadline: deadline)
            guard nodes.count <= limit else {
                throw MessagesAXNavigationError.traversalLimit
            }
            for (index, node) in nodes.enumerated() {
                try checkMessagesAXDeadline(deadline)
                guard !nodes.prefix(index).contains(where: { $0.sameIdentity(as: node) })
                else { throw drift }
            }
            edges.append((parent, nodes, limit))
            return nodes
        }

        func prove(_ element: Element, parent: Element) throws {
            guard try element.parent(deadline: deadline)?.sameIdentity(as: parent) == true,
                  try element.window(deadline: deadline)?.sameIdentity(as: anchor.window) == true,
                  try element.processIdentifier(deadline: deadline) == anchor.process.identity.pid
            else { throw drift }
        }

        func matchingText(_ values: [String?], label: String, required: Bool) -> Bool {
            let present = values.compactMap { $0 }.filter { !$0.isEmpty }
            return (!required || !present.isEmpty) &&
                present.allSatisfy { $0.utf8.elementsEqual(label.utf8) }
        }

        try prove(anchor.transcript, parent: anchor.panel)
        guard ["AXGroup", "AXCollection"].contains(try anchor.transcript.role(deadline: deadline)),
              try anchor.transcript.identifier(deadline: deadline) == "TranscriptCollectionView",
              try anchor.bubble.role(deadline: deadline) == "AXTextArea",
              try anchor.bubble.identifier(deadline: deadline) == "CKBalloonTextView",
              try anchor.bubble.axValue(deadline: deadline)?.utf8.elementsEqual(anchor.text.utf8) == true,
              try anchor.visible(anchor.bubble, anchor.process, deadline),
              let host = try anchor.bubble.parent(deadline: deadline),
              try host.role(deadline: deadline) == "AXGroup",
              try host.identifier(deadline: deadline) == "Sticker",
              same(try children(host, limit: 1), [anchor.bubble]) else { throw drift }
        try prove(anchor.bubble, parent: host)

        // Resolve the exact physical transcript row through its native parents.
        // Refuse shared containers along this path because they may hold another item.
        var row = host
        var seen: [Element] = [anchor.bubble]
        while true {
            try checkMessagesAXDeadline(deadline)
            guard seen.count <= 32,
                  !seen.contains(where: { $0.sameIdentity(as: row) }),
                  let parent = try row.parent(deadline: deadline) else { throw drift }
            try prove(row, parent: parent)
            if parent.sameIdentity(as: anchor.transcript) { break }
            guard same(try children(parent, limit: 1), [row]) else { throw drift }
            seen.append(row)
            row = parent
        }

        guard rowRoles.contains(try row.role(deadline: deadline)) else { throw drift }
        let rows = try children(anchor.transcript, limit: 256)
        guard let index = rows.firstIndex(where: { $0.sameIdentity(as: row) }) else {
            throw drift
        }
        let suffix = Array(rows.dropFirst(index + 1))
        guard suffix.count <= 2 else { throw drift }

        var button: Element?
        var quietSeen = false
        var controls: [Element] = []

        for container in suffix {
            try prove(container, parent: anchor.transcript)
            guard rowRoles.contains(try container.role(deadline: deadline)),
                  (try container.identifier(deadline: deadline) ?? "").isEmpty,
                  try container.actions(deadline: deadline).isEmpty,
                  let control = try children(container, limit: 1).first,
                  !controls.contains(where: { $0.sameIdentity(as: control) })
            else { throw drift }

            try prove(control, parent: container)
            guard try children(control, limit: 0).isEmpty,
                  try anchor.visible(control, anchor.process, deadline) else { throw drift }

            let actions = try control.actions(deadline: deadline)
            let text = [
                try control.axTitle(deadline: deadline),
                try control.axDescription(deadline: deadline),
                try control.candidateValueText(deadline: deadline)
            ]

            let label: String
            switch try control.role(deadline: deadline) {
            case "AXButton":
                guard button == nil, actions == ["AXPress"],
                      try control.enabled(deadline: deadline) == true,
                      matchingText(text, label: title, required: true) else { throw drift }
                button = control
                label = title
            case "AXStaticText":
                guard !quietSeen, let quiet = localized.quiet, actions.isEmpty,
                      matchingText(text, label: quiet, required: true) else { throw drift }
                quietSeen = true
                label = quiet
            default:
                throw drift
            }

            guard matchingText([
                try container.axTitle(deadline: deadline),
                try container.axDescription(deadline: deadline),
                try container.candidateValueText(deadline: deadline)
            ], label: label, required: false) else { throw drift }
            controls.append(control)
        }

        for edge in edges.reversed() {
            try checkMessagesAXDeadline(deadline)
            guard same(edge.children, try edge.parent.children(limit: edge.limit, deadline: deadline))
            else { throw drift }
        }

        try checkMessagesAXDeadline(deadline)
        return Snapshot(prefix: Array(rows.prefix(index + 1)), suffix: suffix,
                        controls: controls, button: button, title: title, quiet: localized.quiet)
    }
}
