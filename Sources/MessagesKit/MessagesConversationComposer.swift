import AppleKit
import Foundation

import ApplicationServices

/// A visible recipient list is a precondition, never a saved-message receipt.
struct MessagesConversationComposer {
    typealias Element = any MessagesAXElement
    typealias Sequence = MessagesConversationWorkerSequence
    private typealias Failure = MessagesAXNavigationError

    var driver: any MessagesReplyComposerAXDriving = LiveMessagesReplyComposerAXDriver()
    var focus: (Element, WorkerDeadline) throws -> Void = { field, deadline in
        guard let field = field as? LiveAXElement else { throw Failure.targetDrift }
        try field.focusForComposition(deadline: deadline)
    }
    var submit: (MessagesAXProcess, WorkerDeadline) throws -> Void = { process, deadline in
        try LiveMessagesPairedKeyPresser(pid: process.identity.pid).pressReturn(flags: .cleared, deadline: deadline)
    }
    var visible: (Element, MessagesAXProcess, WorkerDeadline) throws -> Bool = { element, process, deadline in
        guard let label = element as? LiveAXElement, let app = process.root as? LiveAXElement else { return false }
        return try label.isDisplayed(in: app, deadline: deadline)
    }
    // Only a validated international number goes to the focused To field.
    // Never type the message as keystrokes or use the general clipboard.
    var enterPhone: (String, MessagesAXProcess, WorkerDeadline) throws -> Void = { phone, process, deadline in
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { throw Failure.axFailure }
        down.flags = []
        up.flags = []
        try Array(phone.utf16).withUnsafeBufferPointer { bytes in
            guard let start = bytes.baseAddress else { throw Failure.targetDrift }
            down.keyboardSetUnicodeString(stringLength: bytes.count, unicodeString: start)
            up.keyboardSetUnicodeString(stringLength: bytes.count, unicodeString: start)
        }
        try checkMessagesAXSession(CGSessionCopyCurrentDictionary() as NSDictionary?)
        try checkMessagesAXDeadline(deadline)
        down.postToPid(process.identity.pid)
        up.postToPid(process.identity.pid)
    }
    var pause: (UInt64) -> Void = { Thread.sleep(forTimeInterval: Double($0) / 1_000_000_000) }
    private var navigator: MessagesAXNavigator { MessagesAXNavigator(driver: driver) }

    private struct Surface {
        let window: Element
        let body: Element
        let parent: Element
        let transcript: Element?
        let to: Element?
    }

    private struct Binding {
        let surface: Surface
        let header: Element
        let tokens: [Element]

        func matches(_ other: Self) -> Bool {
            surface.window.sameIdentity(as: other.surface.window)
                && surface.body.sameIdentity(as: other.surface.body)
                && surface.parent.sameIdentity(as: other.surface.parent)
                && surface.to.map { old in other.surface.to.map { old.sameIdentity(as: $0) } == true } == true
                && header.sameIdentity(as: other.header)
                && tokens.elementsEqual(other.tokens, by: { $0.sameIdentity(as: $1) })
        }
    }

    func prepare(_ request: MessagesConversationRequest, deadline: WorkerDeadline) throws -> Sequence.PreparedComposer {
        try checkpoint(deadline)
        let recipients = request.recipients
        guard driver.checkAccessibilityTrusted(prompt: false), !request.initialText.unicodeScalars.contains("\u{fffc}"),
              (1...32).contains(recipients.count), Set(recipients).count == recipients.count,
              try recipients.allSatisfy({ raw in
                  let address = try MessagesConversationAddress.parse(raw)
                  return address.kind == .phone && address.canonical == raw
              }) else { throw Failure.targetDrift }
        let process = try driver.canonicalMessagesProcess(deadline: deadline)
        let previous = try scan(process, deadline)
        let window = previous.window
        let buttons = try navigator.collect(from: window, window: window, traversalPolicy: .childrenOnly,
                                           deadline: deadline) { _, role, identifier in
            role == "AXButton" && identifier == "composeButton"
        }
        guard previous.to == nil, buttons.count == 1, let compose = buttons.first,
              try plainBody(previous, deadline).provenEmpty else { throw Failure.targetDrift }
        try actionable(compose, window, process, deadline)
        try compose.performAction(named: "AXPress", deadline: deadline)

        var binding = try waitForHeader(process, window, nil, [], deadline)
        var selected: [String] = []
        for phone in recipients {
            guard let to = binding.surface.to else { throw Failure.targetDrift }
            let prefix = String(repeating: "\u{fffc}", count: selected.count)
            guard try resultLists(window, deadline).isEmpty,
                  try to.axValue(deadline: deadline) == prefix else { throw Failure.targetDrift }
            try checkFocus(to, process, deadline)
            try enterPhone(phone, process, deadline)
            try select(phone, to, prefix, window, process, deadline)
            selected.append(phone)
            binding = try waitForHeader(process, window, binding, selected, deadline)
        }
        let retained = binding
        let body = binding.surface.body
        if try body.focused(deadline: deadline) != true { try focus(body, deadline) }
        _ = try observe(retained, process, request, expected: "", deadline)
        // One AX value mutation, even for multiline text. Never inject body
        // keystrokes, populate the clipboard, cancel a draft or retry Return.
        guard try body.valueSettable(deadline: deadline) == true,
              try plainBody(retained.surface, deadline).provenEmpty else { throw Failure.targetDrift }
        try checkFocus(body, process, deadline)
        try body.setValue(request.initialText, deadline: deadline)
        func read() throws -> Sequence.Route {
            let envelope = try observe(retained, process, request, expected: request.initialText, deadline)
            try envelope.validate(request: request)
            return .init(guid: nil, envelope: envelope)
        }
        return try .init(staged: read(), readRoute: read, checkedSend: { _, _, limit, veto in
            _ = try read()
            try veto()
            // The store check can yield while the visible roster or service changes.
            _ = try read()
            guard try plainBody(retained.surface, limit).text.utf8.elementsEqual(request.initialText.utf8)
            else { throw Failure.targetDrift }
            try checkFocus(body, process, limit)
            try submit(process, limit)
        })
    }

    private func checkpoint(_ deadline: WorkerDeadline) throws {
        guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
        try checkMessagesAXDeadline(deadline)
    }

    private func actionable(_ button: Element, _ window: Element, _ process: MessagesAXProcess,
                            _ deadline: WorkerDeadline) throws {
        try navigator.checkProcess(process, deadline: deadline)
        guard try navigator.uniqueRootWindow(process: process, deadline: deadline).sameIdentity(as: window),
              try button.processIdentifier(deadline: deadline) == process.identity.pid,
              try button.window(deadline: deadline)?.sameIdentity(as: window) == true,
              try button.enabled(deadline: deadline) == true,
              try button.actions(deadline: deadline).contains("AXPress"),
              try visible(button, process, deadline),
              try driver.messagesProcessIsFrontmost(process, deadline: deadline) else { throw Failure.targetDrift }
        try checkpoint(deadline)
    }

    private func resultLists(_ window: Element, _ deadline: WorkerDeadline) throws -> [Element] {
        try navigator.collect(from: window, window: window, traversalPolicy: .childrenOnly,
                              deadline: deadline) { element, role, _ in
            guard role == "AXGroup" else { return false }
            return try element.axDescription(deadline: deadline) == "Results"
        }
    }

    private func select(_ phone: String, _ to: Element, _ prefix: String, _ window: Element,
                        _ process: MessagesAXProcess, _ deadline: WorkerDeadline) throws {
        func suggestion() throws -> Element? {
            let results = try resultLists(window, deadline)
            guard !results.isEmpty else { return nil }
            guard results.count == 1, let list = results.first else { throw Failure.targetDrift }
            let matches = try list.children(limit: 128, deadline: deadline).filter { button in
                guard try button.role(deadline: deadline) == "AXButton",
                      let label = try button.axDescription(deadline: deadline) else { return false }
                return ConversationSuggestion.matches(label, phone: phone)
            }
            guard !matches.isEmpty else { return nil }
            guard matches.count == 1, let button = matches.first,
                  try button.parent(deadline: deadline)?.sameIdentity(as: list) == true else { throw Failure.targetDrift }
            return button
        }
        for attempt in 0..<30 {
            try checkpoint(deadline)
            if let button = try suggestion() {
                try actionable(button, window, process, deadline)
                try checkFocus(to, process, deadline)
                guard try suggestion()?.sameIdentity(as: button) == true,
                      try to.axValue(deadline: deadline) == prefix + phone,
                      let label = try button.axDescription(deadline: deadline),
                      ConversationSuggestion.matches(label, phone: phone) else { throw Failure.targetDrift }
                try button.performAction(named: "AXPress", deadline: deadline)
                return
            }
            if attempt < 29 { pause(min(50_000_000, deadline.remainingNanoseconds)) }
        }
        throw Failure.targetDrift
    }

    private func waitForHeader(_ process: MessagesAXProcess, _ window: Element, _ prior: Binding?,
                               _ selected: [String], _ deadline: WorkerDeadline) throws -> Binding {
        for attempt in 0..<30 {
            try checkpoint(deadline)
            // Results may briefly replace the body while the selection settles.
            if prior != nil, try !resultLists(window, deadline).isEmpty {
                if attempt < 29 { pause(min(50_000_000, deadline.remainingNanoseconds)) }
                continue
            }
            let surface = try scan(process, deadline)
            guard window.sameIdentity(as: surface.window),
                  try plainBody(surface, deadline).provenEmpty else { throw Failure.targetDrift }
            if let to = surface.to, try to.axValue(deadline: deadline) == String(repeating: "\u{fffc}", count: selected.count) {
                let binding = try header(surface, process, selected, deadline).0
                if let prior {
                    guard prior.header.sameIdentity(as: binding.header),
                          prior.surface.to?.sameIdentity(as: to) == true,
                          prior.surface.body.sameIdentity(as: surface.body),
                          prior.surface.parent.sameIdentity(as: surface.parent),
                          prior.tokens.elementsEqual(binding.tokens.dropLast(), by: { $0.sameIdentity(as: $1) })
                    else { throw Failure.targetDrift }
                }
                return binding
            }
            if attempt < 29 { pause(min(50_000_000, deadline.remainingNanoseconds)) }
        }
        throw Failure.targetDrift
    }

    private func observe(_ original: Binding, _ process: MessagesAXProcess, _ request: MessagesConversationRequest,
                         expected: String, _ deadline: WorkerDeadline) throws -> MessagesConversationNativeEnvelope {
        try checkpoint(deadline)
        let surface = try scan(process, deadline)
        let (current, addresses) = try header(surface, process, request.recipients, deadline)
        guard original.matches(current) else { throw Failure.targetDrift }
        let text = try plainBody(surface, deadline)
        guard text.text.utf8.elementsEqual(expected.utf8) else { throw Failure.targetDrift }
        try checkFocus(surface.body, process, deadline)
        return .init(recipientAddresses: addresses, service: "iMessage", body: text)
    }

    private func checkFocus(_ body: Element, _ process: MessagesAXProcess, _ deadline: WorkerDeadline) throws {
        try navigator.checkProcess(process, deadline: deadline)
        guard try body.focused(deadline: deadline) == true,
              try driver.messagesProcessIsFrontmost(process, deadline: deadline),
              try driver.focusedElement(deadline: deadline)?.sameIdentity(as: body) == true,
              try driver.focusedElement(in: process, deadline: deadline)?.sameIdentity(as: body) == true else {
            throw Failure.targetDrift
        }
        try checkpoint(deadline)
    }

    private func scan(_ process: MessagesAXProcess, _ deadline: WorkerDeadline) throws -> Surface {
        let window = try navigator.uniqueRootWindow(process: process, deadline: deadline)
        guard try window.identifier(deadline: deadline) == "SceneWindow",
              try window.mainWindow(deadline: deadline) == true else { throw Failure.targetDrift }
        var body: Element?, to: Element?, transcript: Element?
        _ = try navigator.collect(from: window, window: window, traversalPolicy: .childrenOnly,
                                  deadline: deadline) { node, role, identifier in
            if ["AXSheet", "AXPopover", "AXDialog", "AXMenu"].contains(role)
                || identifier == "MessageEditView" || identifier == "replyBodyField" { throw Failure.targetDrift }
            if role == "AXTextField", identifier == "messageBodyField" {
                guard body == nil else { throw Failure.targetDrift }
                body = node
            } else if role == "AXTextField",
                      try node.axDescription(deadline: deadline) == "To:" || node.axTitle(deadline: deadline) == "To:" {
                guard to == nil else { throw Failure.targetDrift }
                to = node
            } else if identifier == "TranscriptCollectionView" {
                guard transcript == nil else { throw Failure.targetDrift }
                transcript = node
            } else { return false }
            guard try node.processIdentifier(deadline: deadline) == process.identity.pid else { throw Failure.targetDrift }
            return true
        }
        guard let body, let parent = try body.parent(deadline: deadline),
              try parent.role(deadline: deadline) == "AXGroup",
              try parent.processIdentifier(deadline: deadline) == process.identity.pid,
              try parent.window(deadline: deadline)?.sameIdentity(as: window) == true,
              try parent.children(limit: 64, deadline: deadline).filter({ child in
                  try child.role(deadline: deadline) == "AXTextField"
              }).elementsEqual([body], by: { $0.sameIdentity(as: $1) })
        else { throw Failure.targetDrift }
        return .init(window: window, body: body, parent: parent, transcript: transcript, to: to)
    }

    private func plainBody(_ surface: Surface, _ deadline: WorkerDeadline) throws -> MessagesAXBodyTextSnapshot {
        let body = surface.body
        guard try body.enabled(deadline: deadline) == true,
              try body.children(limit: 1, deadline: deadline).isEmpty else { throw Failure.targetDrift }
        let linked = try body.linkedElements(limit: 1, deadline: deadline)
        guard linked.isEmpty || (linked.count == 1 && surface.transcript?.sameIdentity(as: linked[0]) == true)
        else { throw Failure.targetDrift }
        return try body.bodyTextSnapshot(deadline: deadline)
    }

    private func header(_ surface: Surface, _ process: MessagesAXProcess, _ selected: [String],
                        _ deadline: WorkerDeadline) throws -> (Binding, [String]) {
        guard try resultLists(surface.window, deadline).isEmpty,
              let to = surface.to, let header = try to.parent(deadline: deadline),
              try header.role(deadline: deadline) == "AXGroup",
              try header.processIdentifier(deadline: deadline) == process.identity.pid,
              try header.window(deadline: deadline)?.sameIdentity(as: surface.window) == true,
              try to.enabled(deadline: deadline) == true else { throw Failure.targetDrift }
        let children = try header.children(limit: 64, deadline: deadline)
        guard let start = children.firstIndex(where: { $0.sameIdentity(as: to) }),
              children.filter({ $0.sameIdentity(as: to) }).count == 1,
              try to.children(limit: 1, deadline: deadline).isEmpty,
              try to.axValue(deadline: deadline) == String(repeating: "\u{fffc}", count: selected.count)
        else { throw Failure.targetDrift }
        let localized = try driver.iMessageComposePlaceholder(deadline: deadline)
        if !selected.isEmpty {
            guard try surface.body.bodyValueEvidence(deadline: deadline).placeholder == localized
            else { throw Failure.targetDrift }
        }
        var tokens: [Element] = []
        var addresses: [String] = []
        for (index, child) in children.enumerated() {
            let role = try child.role(deadline: deadline)
            if role == "AXStaticText" {
                let label = try child.axValue(deadline: deadline) ?? child.axDescription(deadline: deadline)
                guard label == "To:" || label == localized else { throw Failure.targetDrift }
            }
            guard role == "AXPopUpButton" else { continue }
            guard index == start + tokens.count + 1,
                  try child.parent(deadline: deadline)?.sameIdentity(as: header) == true,
                  try child.window(deadline: deadline)?.sameIdentity(as: surface.window) == true,
                  try child.processIdentifier(deadline: deadline) == process.identity.pid,
                  let description = try child.axDescription(deadline: deadline),
                  try visible(child, process, deadline) else { throw Failure.targetDrift }
            let phone = try ConversationSuggestion.tokenPhone(description)
            if let link = try child.stringAttribute(named: "AXURL", deadline: deadline), link != "tel:" + phone {
                throw Failure.targetDrift
            }
            tokens.append(child)
            addresses.append(phone)
        }
        let end = start + tokens.count + 1
        guard addresses == selected, end < children.count,
              try children[end].identifier(deadline: deadline) == "ComposeRecipientAddButton",
              try children[end].role(deadline: deadline) == "AXButton" else { throw Failure.targetDrift }
        return (.init(surface: surface, header: header, tokens: tokens), addresses)
    }
}
