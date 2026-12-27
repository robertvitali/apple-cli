import ApplicationServices
import Foundation
import AppleKit

// Recheck all four file attributes together after the last caption read.
// A missing value is allowed for an opaque attachment, an AX failure is not.
protocol MessagesReplyFileAliasReading {
    func replyFileAliases(deadline: WorkerDeadline) throws -> [String: String]
}

extension LiveAXElement: MessagesReplyFileAliasReading {
    private func prepareReplyRead(_ deadline: WorkerDeadline) throws {
        try checkMessagesAXDeadline(deadline)
        let timeout = Float(min(0.30, Double(deadline.remainingNanoseconds) / 2_000_000_000))
        guard timeout > 0, AXUIElementSetMessagingTimeout(element, timeout) == .success else {
            throw MessagesAXNavigationError.axFailure
        }
    }

    func replyFileAliases(deadline: WorkerDeadline) throws -> [String: String] {
        try prepareReplyRead(deadline)
        let names = ["AXURL", "AXDocument", "AXPath", "AXFilePath"]
        var raw: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw)
        try checkMessagesAXDeadline(deadline)
        guard status == .success, let values = raw as? [AnyObject], values.count == names.count else {
            throw MessagesAXNavigationError.axFailure
        }
        var aliases: [String: String] = [:]
        for (name, value) in zip(names, values) {
            switch CFGetTypeID(value) {
            case AXValueGetTypeID():
                var error = AXError.success
                guard AXValueGetType(value as! AXValue) == .axError,
                      AXValueGetValue(value as! AXValue, .axError, &error),
                      error == .attributeUnsupported || error == .noValue else {
                    throw MessagesAXNavigationError.axFailure
                }
            case CFStringGetTypeID():
                aliases[name] = try Self.checkedString(value, limit: 2048)
            case CFURLGetTypeID():
                guard let url = value as? URL, url.absoluteString.utf8.count <= 2048 else {
                    throw MessagesAXNavigationError.unknownAXValue
                }
                aliases[name] = url.absoluteString
            default: throw MessagesAXNavigationError.unknownAXValue
            }
        }
        return aliases
    }
}

// Ask for the field value and its immediate ownership in the same AX request.
protocol MessagesReplyFieldReading {
    func replyFieldText(parent: any MessagesAXElement, window: any MessagesAXElement, linkedTranscript: (any MessagesAXElement)?,
                        deadline: WorkerDeadline) throws -> (text: String, placeholder: String?)
}

extension LiveAXElement: MessagesReplyFieldReading {
    func replyFieldText(parent: any MessagesAXElement, window: any MessagesAXElement, linkedTranscript: (any MessagesAXElement)?,
                        deadline: WorkerDeadline) throws -> (text: String, placeholder: String?) {
        try readComposerField(parent: parent, window: window, linkedTranscript: linkedTranscript, deadline: deadline, typing: nil)
    }

    static func requireTypingRead(_ status: AXError) throws {
        if status == .cannotComplete { throw MessagesAXNavigationError.axFailure }
    }

    // A timed-out attribute permits one fresh cleanup check. Never let it
    // hide a different field, attachment, changed text or lost focus.
    static func checkTypingTimeouts(_ values: [AnyObject], parent: AXUIElement, window: AXUIElement,
                                    transcript: AXUIElement?, expected: String, placeholder: String) throws {
        let drift = MessagesAXNavigationError.targetDrift
        guard values.count == 8 else { throw drift }
        let missing = values.map { value -> Bool in
            var error = AXError.success
            return CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType(value as! AXValue) == .axError
                && AXValueGetValue(value as! AXValue, .axError, &error) && error == .cannotComplete
        }
        let timedOut = missing.contains(true)
        if !missing[0] {
            let text = try checkedReplyFieldText(value: values[0], count: NSNumber(value: expected.utf16.count))
            guard text.utf8.elementsEqual(expected.utf8) else { throw drift }
        }
        guard missing[1] || CFEqual(values[1], parent), missing[2] || CFEqual(values[2], window),
              missing[3] || (values[3] as? NSArray)?.count == 0,
              missing[4] || (CFGetTypeID(values[4]) == CFBooleanGetTypeID() && CFEqual(values[4], kCFBooleanTrue))
        else { throw drift }
        if !missing[5] {
            if let transcript {
                guard let links = values[5] as? NSArray, links.count == 1,
                      CFEqual(links[0] as CFTypeRef, transcript) else { throw drift }
            } else if !replyFieldHasNoValue(values[5]), (values[5] as? NSArray)?.count != 0 { throw drift }
        }
        if !missing[6], !replyFieldHasNoValue(values[6]),
           try checkedInteger(values[6], limit: 4096) != expected.utf16.count { throw drift }
        if !missing[7], try checkedReplyPlaceholder(values[7])?.utf8.elementsEqual(placeholder.utf8) != true { throw drift }
        if timedOut { throw MessagesAXNavigationError.axFailure }
    }

    func readComposerField(parent: any MessagesAXElement, window: any MessagesAXElement,
                           linkedTranscript: (any MessagesAXElement)?, deadline: WorkerDeadline,
                           typing: (expected: String, placeholder: String)?) throws -> (text: String, placeholder: String?) {
        let names = [kAXValueAttribute, kAXParentAttribute, kAXWindowAttribute, kAXChildrenAttribute, kAXFocusedAttribute, kAXLinkedUIElementsAttribute, kAXNumberOfCharactersAttribute, kAXPlaceholderValueAttribute] as CFArray
        // Messages can return noValue for the batched count even when its individual read succeeds.
        func readCharacterCount() throws -> Int {
            try prepareReplyRead(deadline)
            var rawCount: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &rawCount)
            if typing != nil { try Self.requireTypingRead(status) }
            guard status == .success, let rawCount else { throw MessagesAXNavigationError.unknownAXValue }
            try checkMessagesAXDeadline(deadline)
            return try Self.checkedInteger(rawCount, limit: 4096)
        }
        let countBefore = try readCharacterCount()
        if let typing, countBefore != typing.expected.utf16.count { throw MessagesAXNavigationError.targetDrift }
        var raw: CFArray?
        try prepareReplyRead(deadline)
        let status = AXUIElementCopyMultipleAttributeValues(element, names, [], &raw)
        try checkMessagesAXDeadline(deadline)
        guard status == .success, let values = raw as? [AnyObject], values.count == 8 else {
            throw MessagesAXNavigationError.axFailure
        }
        if let typing, let parent = parent as? LiveAXElement, let window = window as? LiveAXElement {
            try Self.checkTypingTimeouts(values, parent: parent.element, window: window.element,
                transcript: (linkedTranscript as? LiveAXElement)?.element, expected: typing.expected,
                placeholder: typing.placeholder)
        }
        guard let parent = parent as? LiveAXElement, let window = window as? LiveAXElement,
              CFGetTypeID(values[1]) == AXUIElementGetTypeID(), CFEqual(values[1], parent.element),
              CFGetTypeID(values[2]) == AXUIElementGetTypeID(), CFEqual(values[2], window.element),
              CFGetTypeID(values[4]) == CFBooleanGetTypeID(), CFEqual(values[4], kCFBooleanTrue) else {
            throw ReplyError.replyComposerOwnershipDrift
        }
        guard CFGetTypeID(values[3]) == CFArrayGetTypeID(), (values[3] as? NSArray)?.count == 0 else {
            throw ReplyError.replyComposerAttachmentEvidence
        }
        if CFGetTypeID(values[5]) == CFArrayGetTypeID(), let links = values[5] as? NSArray {
            if let linkedTranscript {
                guard links.count == 1, let linked = links.firstObject, let transcript = linkedTranscript as? LiveAXElement,
                      CFGetTypeID(linked as CFTypeRef) == AXUIElementGetTypeID(), CFEqual(linked as CFTypeRef, transcript.element) else {
                    throw ReplyError.replyComposerAttachmentEvidence
                }
            } else if links.count != 0 { throw ReplyError.replyComposerAttachmentEvidence }
        } else {
            var error = AXError.success
            guard linkedTranscript == nil, CFGetTypeID(values[5]) == AXValueGetTypeID(),
                  AXValueGetType(values[5] as! AXValue) == .axError,
                  AXValueGetValue(values[5] as! AXValue, .axError, &error), error == .noValue else {
                throw ReplyError.replyComposerAttachmentEvidence
            }
        }
        var count = values[6]
        if Self.replyFieldHasNoValue(count) {
            // Positive text stays the last field observation. Missing text also
            // needs a fresh zero count immediately after the unavailable value.
            let checked = Self.replyFieldHasNoValue(values[0]) ? try readCharacterCount() : countBefore
            count = NSNumber(value: checked)
        }
        let text = try Self.checkedReplyFieldText(value: values[0], count: count)
        guard text.utf16.count == countBefore else { throw MessagesAXNavigationError.unknownAXValue }
        return (text, try Self.checkedReplyPlaceholder(values[7]))
    }

    static func checkedReplyPlaceholder(_ raw: AnyObject) throws -> String? {
        if CFGetTypeID(raw) == AXValueGetTypeID(), AXValueGetType(raw as! AXValue) == .axError {
            var error = AXError.success
            if AXValueGetValue(raw as! AXValue, .axError, &error),
               error == .noValue || error == .attributeUnsupported { return nil }
            throw MessagesAXNavigationError.unknownAXValue
        }
        return try checkedString(raw, limit: 512)
    }

    private static func replyFieldHasNoValue(_ value: AnyObject) -> Bool {
        guard CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError else { return false }
        var error = AXError.success
        return AXValueGetValue(value as! AXValue, .axError, &error) && error == .noValue
    }

    static func checkedReplyFieldText(value: AnyObject, count: AnyObject) throws -> String {
        let text: String
        if let string = value as? String { text = string }
        else if let attributed = value as? NSAttributedString { text = attributed.string }
        else {
            guard replyFieldHasNoValue(value) else { throw MessagesAXNavigationError.unknownAXValue }
            text = ""
        }
        let characters = try Self.checkedInteger(count, limit: 4096)
        return try MessagesAXBodyTextSnapshot(text: text, characterCount: characters).text
    }
}

/// An attachment can be embedded in the attributed marker without appearing
/// in AXChildren or AXLinkedUIElements. Treat this as another object to verify.
protocol MessagesDraftMarkerReading {
    func attachmentAtDraftMarker(deadline: WorkerDeadline) throws -> (any MessagesAXElement)?
}

extension LiveAXElement: MessagesDraftMarkerReading {
    func attachmentAtDraftMarker(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        try prepareReplyRead(deadline)
        var range = CFRange(location: 0, length: 1)
        guard let parameter = AXValueCreate(.cfRange, &range) else { throw MessagesAXNavigationError.axFailure }
        var raw: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(element, kAXAttributedStringForRangeParameterizedAttribute as CFString, parameter, &raw)
        try checkMessagesAXDeadline(deadline)
        if status == .parameterizedAttributeUnsupported || status == .noValue { return nil }
        guard status == .success, let raw else { throw MessagesAXNavigationError.axFailure }
        guard CFGetTypeID(raw) == CFAttributedStringGetTypeID() else { throw MessagesAXNavigationError.unknownAXValue }
        let text = raw as! CFAttributedString
        guard CFAttributedStringGetLength(text) == 1,
              CFStringGetCharacterAtIndex(CFAttributedStringGetString(text), 0) == 0xfffc else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        guard let object = CFAttributedStringGetAttribute(text, 0, "AXAttachment" as CFString, nil) else { return nil }
        guard CFGetTypeID(object) == AXUIElementGetTypeID() else { throw MessagesAXNavigationError.unknownAXValue }
        return LiveAXElement(element: object as! AXUIElement)
    }
}

package enum MessagesReplyComposerProbeDetail {
    package static let verified = "no-send-empty-owned-composer-closed-verified"
    package static let attachmentDraftVerified = "no-send-exact-attachment-draft-closed-verified"
}

enum MessagesReplyComposerAXOutcome: Equatable, Sendable {
    case ack(String)
    case refused(String)
    case failed(String)
}

struct MessagesReplyComposerCleanState {
    let process: MessagesAXProcess
    let window: any MessagesAXElement
    let transcript: any MessagesAXElement
    let normalBody: any MessagesAXElement
    let normalDraft: MessagesAXBodyValueEvidence
}

struct MessagesReplyComposerStartingState {
    let process: MessagesAXProcess
    let window: any MessagesAXElement
    let transcript: any MessagesAXElement
    let normalBody: any MessagesAXElement
    let normalDraft: MessagesAXBodyValueEvidence
}

enum MessagesReplyComposerAXError: String, Error, CustomStringConvertible, CaseIterable {
    case accessibilityDenied = "accessibility-denied"
    case axFailure = "ax-failure"
    case deadlineExpired = "deadline-expired"
    case invalidPayload = "invalid-payload"
    case unknownArchive = "reply-composer-archive-format"
    case unreadableStream = "reply-composer-archive-typedstream"
    case replyStoreCapacity = "reply-store-capacity-exhausted"
    case replyActionUnavailable = "reply-action-unavailable"
    case replyComposerExisting = "reply-composer-existing"
    case replyComposerAmbiguous = "reply-composer-ambiguous"
    case replyComposerNotEmpty = "reply-composer-not-empty"
    case replyComposerEvidenceUnavailable = "reply-composer-evidence-unavailable"
    case replyComposerOwnershipDrift = "reply-composer-ownership-drift"
    case replyComposerAttachmentEvidence = "reply-composer-attachment-evidence"
    case replyComposerCleanupUnavailable = "reply-composer-cleanup-unavailable"
    case replyComposerCleanupFailed = "reply-composer-cleanup-failed"
    case replyComposerOriginalDraftDrift = "reply-composer-original-draft-drift"
    case replyComposerTextMismatch = "reply-composer-text-mismatch"
    case replyComposerPossibleDraftRemains = "reply-composer-possible-draft-remains"
    case replyAttachmentClipboardNotEmpty = "reply-attachment-clipboard-not-empty"
    case replyAttachmentClipboardDrift = "reply-attachment-clipboard-drift"
    case replyAttachmentLayoutDrift = "reply-attachment-layout-drift"
    case replyAttachmentChooserBuildUnverified = "reply-attachment-chooser-build-unverified"
    case replyAttachmentDraftUnverified = "reply-attachment-draft-unverified"
    case targetDrift = "target-drift"
    case traversalLimit = "traversal-limit"
    case unknownAXValue = "unknown-ax-value"

    var description: String { rawValue }
}

/// Fixed structural diagnostics only: no AX values, identifiers, or action names.
private enum ReplyComposerOwnershipReason: String, Error {
    case transcriptCount = "transcript-count"
    case replyTranscript = "reply-transcript"
    case transcriptProcess = "transcript-process"
    case mainTranscript = "main-transcript"
    case childTranscriptDrift = "child-transcript-drift"
    case bodyMainLinkMissing = "body-main-link-missing"
    case mainTargetMissing = "main-target-missing"
    case mainTargetProcess = "main-target-process"
    case mainTargetActionMissing = "main-target-action-missing"
    case retainedPanel = "retained-panel"
    case modalPresent = "modal-present"
    case fieldFocus = "field-focus"
    case other
}

private struct ReplyAttachmentOwnershipFailure: Error {
    // Keep the original wire values for callers that classify diagnostics.
    enum Phase: String {
        case beforeChooser = "before-paste"
        case afterOpen = "after-paste"
        case beforeSend = "before-return"
        case sendStarted = "return-started"
        case afterSend = "after-return"
    }
    let phase: Phase
    let reason: ReplyComposerOwnershipReason
    var detail: String { "reply-attachment-ownership-\(phase.rawValue)-\(reason.rawValue)" }
}

private typealias ReplyError = MessagesReplyComposerAXError

protocol MessagesReplyComposerAXDriving: MessagesAXProcessDriving {
    func verifyChooserBuild(_ identity: MessagesAXProcessIdentity) throws
    func openMessages(url: URL, deadline: WorkerDeadline,
                      inspectExisting: (MessagesAXProcess) throws -> [any MessagesAXElement]) throws -> MessagesAXProcess
    func replyMenuBar(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> any MessagesAXElement
    func replyActionTitles(deadline: WorkerDeadline) throws -> [String]
    func normalComposePlaceholders(deadline: WorkerDeadline) throws -> [String]
    func iMessageComposePlaceholder(deadline: WorkerDeadline) throws -> String
    func replyTranscriptDescription(deadline: WorkerDeadline) throws -> String?
    func focusedElement(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> (any MessagesAXElement)?
}

extension MessagesReplyComposerAXDriving {
    func iMessageComposePlaceholder(deadline: WorkerDeadline) throws -> String {
        try checkMessagesAXDeadline(deadline)
        guard let value = MessagesLocalizedResource.chatKit.string(forKey: "MADRID"),
              MessagesChatKitLocalizedStrings.valid(value),
              MessagesLocalizedResource.chatKit.string(forKey: "TEXT_MESSAGE").map({ $0.utf8.elementsEqual(value.utf8) }) != true else {
            throw ReplyError.unknownAXValue
        }
        return value
    }
}

struct MessagesChatKitLocalizedStrings {
    var replyTitle: (String) -> String?
    var replyTranscriptDescription: (WorkerDeadline) throws -> String?
    var normalComposePlaceholders: (WorkerDeadline) throws -> [String]

    static func live() -> Self {
        Self(
            replyTitle: { key in
                MessagesLocalizedResource.accessibility.string(forKey: key)
            },
            replyTranscriptDescription: { deadline in
                try checkMessagesAXDeadline(deadline)
                return MessagesLocalizedResource.accessibility.string(forKey: "group.reply.collection")
            },
            normalComposePlaceholders: { deadline in
                try checkMessagesAXDeadline(deadline)
                return [
                    MessagesLocalizedResource.chatKit.string(forKey: "MADRID"),
                    MessagesLocalizedResource.chatKit.string(forKey: "TEXT_MESSAGE")
                ].compactMap { $0 }
            })
    }

    func resolveReplyTitles(deadline: WorkerDeadline) throws -> [String] {
        try checkMessagesAXDeadline(deadline)
        let base = replyTitle("balloon.message.reply")
        let mac = replyTitle("balloon.message.reply.macOS")
        // Older resource bundles expose only the base title.
        let full = mac ?? base.map { $0 + "…" }
        return try canonicalize([base, full].compactMap { $0 })
    }

    func resolveNormalPlaceholders(deadline: WorkerDeadline) throws -> [String] {
        try canonicalize(try normalComposePlaceholders(deadline))
    }

    func resolveReplyTranscriptDescription(deadline: WorkerDeadline) throws -> String? {
        guard let value = try replyTranscriptDescription(deadline) else { return nil }
        guard Self.valid(value) else { throw MessagesReplyComposerAXError.unknownAXValue }
        return value
    }

    private func canonicalize(_ raw: [String]) throws -> [String] {
        var values: [String] = []
        for value in raw {
            guard Self.valid(value) else { throw MessagesReplyComposerAXError.unknownAXValue }
            if !values.contains(where: { $0.utf8.elementsEqual(value.utf8) }) { values.append(value) }
        }
        guard !values.isEmpty, values.count <= 2 else { throw MessagesReplyComposerAXError.unknownAXValue }
        return values
    }

    fileprivate static func valid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0)
        }
    }

}

final class LiveMessagesReplyComposerAXDriver: MessagesReplyComposerAXDriving {
    func verifyChooserBuild(_ identity: MessagesAXProcessIdentity) throws {
        try MessagesReplyChooserBuild.requireStagingSupport(identity)
    }

    private let localized: MessagesChatKitLocalizedStrings
    private let base = LiveMessagesReactionAXDriver()

    init(localized: MessagesChatKitLocalizedStrings = .live()) {
        self.localized = localized
    }

    func replyMenuBar(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        guard let root = process.root as? LiveAXElement, let bar = try root.menuBar(deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerEvidenceUnavailable
        }
        return bar
    }

    func replyActionTitles(deadline: WorkerDeadline) throws -> [String] {
        try localized.resolveReplyTitles(deadline: deadline)
    }

    func normalComposePlaceholders(deadline: WorkerDeadline) throws -> [String] {
        try localized.resolveNormalPlaceholders(deadline: deadline)
    }

    func replyTranscriptDescription(deadline: WorkerDeadline) throws -> String? {
        try localized.resolveReplyTranscriptDescription(deadline: deadline)
    }

    func checkAccessibilityTrusted(prompt: Bool) -> Bool { base.checkAccessibilityTrusted(prompt: prompt) }
    func openMessages(url: URL, deadline: WorkerDeadline) throws -> MessagesAXProcess { try base.openMessages(url: url, deadline: deadline) }
    func openMessages(url: URL, deadline: WorkerDeadline,
                      inspectExisting: (MessagesAXProcess) throws -> [any MessagesAXElement]) throws -> MessagesAXProcess {
        try base.openMessages(url: url, deadline: deadline, inspectExisting: inspectExisting)
    }
    func canonicalMessagesProcess(deadline: WorkerDeadline) throws -> MessagesAXProcess { try base.canonicalMessagesProcess(deadline: deadline) }
    func messagesProcessIsFrontmost(_ process: MessagesAXProcess, deadline: WorkerDeadline) throws -> Bool { try base.messagesProcessIsFrontmost(process, deadline: deadline) }
    func focusedElement(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { try base.focusedElement(deadline: deadline) }
    func focusedElement(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        guard let root = process.root as? LiveAXElement else { throw MessagesAXNavigationError.axFailure }
        return try root.focusedElement(deadline: deadline)
    }
}

private enum MessagesReplyComposerAXStage: String {
    case preflight
    case open
    case postOpenSafety = "post-open-safety"
    case initialRoute = "initial-route"
    case routeRevalidation = "route-revalidation"
    case replyOpen = "reply-open"
    case composerReadiness = "composer-readiness"
    case cleanup
    case verification

    var axFailureDetail: String { "ax-failure-\(rawValue)" }
    var targetDriftDetail: String { "target-drift-\(rawValue)" }
}

private struct MessagesReplyComposerStagedAXFailure: Error {
    let stage: MessagesReplyComposerAXStage
    var detail: String { stage.axFailureDetail }
}

private struct MessagesReplyComposerStagedTargetDrift: Error {
    let stage: MessagesReplyComposerAXStage
    let reason: MessagesAXRouteDriftReason?

    init(stage: MessagesReplyComposerAXStage, reason: MessagesAXRouteDriftReason? = nil) {
        self.stage = stage
        self.reason = reason
    }

    var detail: String {
        if (stage == .composerReadiness || stage == .verification), let reason,
           reason == .relationshipCountChanged || reason == .windowMismatch {
            return "\(stage.targetDriftDetail)-\(reason.rawValue)"
        }
        return stage.targetDriftDetail
    }
}

struct MessagesReplyComposerAXAutomation {
    let driver: any MessagesReplyComposerAXDriving
    let maxTraversalNodes: Int
    let maxTraversalDepth: Int
    let maxChildren: Int
    private let readinessNow: () -> UInt64
    private let readinessPause: (UInt64) -> Void
    private let onChooserActionMaySubmit: () -> Void
    private let confirmStore: (WorkerDeadline) throws -> Void
    private let checkStoreBeforeSend: (WorkerDeadline) throws -> Void
    private let actionStartDeadline: (WorkerDeadline) -> WorkerDeadline
    private let onSendStarted: () -> Void
    typealias AttachmentChooser = (
        _ file: URL, _ route: MessagesAXRoute, _ transcript: any MessagesAXElement,
        _ field: any MessagesAXElement, _ deadline: WorkerDeadline,
        _ beforeFolderReturn: () -> Void, _ beforeOpen: () throws -> Void,
        _ recheckDraft: (ReplyChooserCheck) throws -> Void
    ) throws -> Void

    private let chooseAttachment: AttachmentChooser
    private let sendReturnKey: (pid_t, WorkerDeadline) throws -> Void
    private let clipboardFactory: () -> any MessagesClipboarding
    private let pasteKeyResolver: (any MessagesPasteKeyResolving)?
    private let sendPasteKey: (pid_t, UInt16, WorkerDeadline) throws -> Void
    private let allowedAttachmentDraftMarkers: Set<String>

    init(driver: any MessagesReplyComposerAXDriving = LiveMessagesReplyComposerAXDriver(),
                 maxTraversalNodes: Int = 2_048, maxTraversalDepth: Int = 32, maxChildren: Int = 256,
                 readinessNow: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                 readinessPause: @escaping (UInt64) -> Void = { Thread.sleep(forTimeInterval: Double($0) / 1_000_000_000) },
                 chooseAttachment: @escaping AttachmentChooser = { file, route, transcript, body, deadline, beforeFolderReturn, beforeOpen, recheckDraft in
                     guard let window = route.window as? LiveAXElement,
                           let panel = transcript as? LiveAXElement,
                           let field = body as? LiveAXElement else { throw ReplyError.axFailure }
                     let chooser = MessagesReplyFileChooser(process: route.process, window: window,
                         replyPanel: panel, replyField: field, deadline: deadline)
                     try chooser.choose(file, beforeFolderReturn: beforeFolderReturn,
                         beforeOpen: beforeOpen, recheckDraft: recheckDraft)
                 },
                 onChooserActionMaySubmit: @escaping () -> Void = {},
                 confirmStore: @escaping (WorkerDeadline) throws -> Void = { _ in },
                 checkStoreBeforeSend: @escaping (WorkerDeadline) throws -> Void = { _ in },
                 actionStartDeadline: @escaping (WorkerDeadline) -> WorkerDeadline = { $0.capped(millisecondsFromNow: 20) },
                 onSendStarted: @escaping () -> Void = {},
                 sendReturnKey: @escaping (pid_t, WorkerDeadline) throws -> Void = { pid, deadline in
                     let presser = LiveMessagesPairedKeyPresser(pid: pid)
                     do { try presser.pressReturn(flags: .cleared, deadline: deadline) }
                     catch MessagesPairedKeyPressError.deadlineExpired { throw MessagesReplyComposerAXError.deadlineExpired }
                     catch { throw MessagesReplyComposerAXError.axFailure }
                 },
                 clipboardFactory: @escaping () -> any MessagesClipboarding = { LiveMessagesClipboard() },
                 pasteKeyResolver: (any MessagesPasteKeyResolving)? = nil,
                 allowedAttachmentDraftMarkers: Set<String> = ["\u{fffc}\n"],
                 sendPasteKey: @escaping (pid_t, UInt16, WorkerDeadline) throws -> Void = { _, _, _ in
                     throw ReplyError.replyAttachmentClipboardDrift
                 }) {
        self.driver = driver
        self.maxTraversalNodes = maxTraversalNodes
        self.maxTraversalDepth = maxTraversalDepth
        self.maxChildren = maxChildren
        self.readinessNow = readinessNow
        self.readinessPause = readinessPause
        self.chooseAttachment = chooseAttachment
        self.onChooserActionMaySubmit = onChooserActionMaySubmit
        self.confirmStore = confirmStore
        self.checkStoreBeforeSend = checkStoreBeforeSend
        self.actionStartDeadline = actionStartDeadline
        self.onSendStarted = onSendStarted
        self.sendReturnKey = sendReturnKey
        self.clipboardFactory = clipboardFactory
        self.pasteKeyResolver = pasteKeyResolver
        self.sendPasteKey = sendPasteKey
        self.allowedAttachmentDraftMarkers = allowedAttachmentDraftMarkers
    }

    private var navigator: MessagesAXNavigator {
        MessagesAXNavigator(driver: driver, maxTraversalNodes: maxTraversalNodes,
                            maxTraversalDepth: maxTraversalDepth, maxChildren: maxChildren,
                            readinessNow: readinessNow, readinessPause: readinessPause)
    }

    private static func throwReplyCommonReactionError(_ error: MessagesReactionAXError, stage: MessagesReplyComposerAXStage) throws -> Never {
        switch error {
        case .deadlineExpired:
            throw MessagesReplyComposerAXError.deadlineExpired
        case .axFailure:
            throw MessagesReplyComposerStagedAXFailure(stage: stage)
        case .targetDrift, .ambiguousSelectedMessage:
            throw MessagesReplyComposerStagedTargetDrift(stage: stage)
        case .unknownAXValue:
            throw MessagesReplyComposerAXError.unknownAXValue
        case .traversalLimit:
            throw MessagesReplyComposerAXError.traversalLimit
        default:
            throw error
        }
    }

    func inspect(_ request: MessagesReplyComposerProbeRequest, deadline: WorkerDeadline) throws -> MessagesReplyComposerAXOutcome {
        do { return try execute(request, deadline: deadline) }
        catch let error as MessagesReplyComposerStagedAXFailure { return .failed(error.detail) }
        catch let error as MessagesReplyComposerStagedTargetDrift { return .refused(error.detail) }
        catch let error as MessagesReplyComposerAXError {
            switch error {
            case .axFailure, .deadlineExpired: return .failed(error.description)
            default: return .refused(error.description)
            }
        } catch let error as MessagesAXNavigationError {
            let mapped = Self.replyError(from: error)
            switch mapped {
            case .axFailure, .deadlineExpired: return .failed(mapped.description)
            default: return .refused(mapped.description)
            }
        } catch let error as MessagesAXRouteDrift {
            let mapped = Self.replyError(from: error)
            return .refused(mapped.description)
        } catch {
            return .failed(MessagesReplyComposerAXError.axFailure.description)
        }
    }

    func send(
        _ request: MessagesReplySendRequest,
        deadline: WorkerDeadline,
        bindingCheck: ((WorkerDeadline) throws -> Void)? = nil,
        dispatchTargetCheck: ((WorkerDeadline) throws -> Void)? = nil,
        checkTarget: (WorkerDeadline) throws -> Void
    ) throws -> MessagesReplyComposerAXOutcome {
        // Once database identity fails, cleanup cannot regain authority over this draft.
        var failedTargetCheck = false
        func recheck(_ check: () throws -> Void) throws {
            guard !failedTargetCheck else { throw MessagesReplyComposerAXError.targetDrift }
            do { try check() }
            catch { failedTargetCheck = true; throw error }
        }
        do {
            return try executeSend(
                request, deadline: deadline, bindingCheck: bindingCheck,
                validateForDispatch: { limit in
                    if let dispatchTargetCheck {
                        try recheck { try dispatchTargetCheck(limit) }
                    } else {
                        try recheck { try checkTarget(limit) }
                    }
                },
                checkTarget: { limit in try recheck { try checkTarget(limit) } }
            )
        } catch let error as ReplyAttachmentOwnershipFailure { return .refused(error.detail) }
        catch _ as ReplyComposerOwnershipReason { return .refused(MessagesReplyComposerAXError.replyComposerOwnershipDrift.description) }
        catch let error as MessagesReplyComposerStagedAXFailure { return .failed(error.detail) }
        catch let error as MessagesReplyComposerStagedTargetDrift { return .refused(error.detail) }
        catch let error as MessagesReplyComposerAXError {
            switch error {
            case .axFailure, .deadlineExpired: return .failed(error.description)
            default: return .refused(error.description)
            }
        } catch let error as MessagesAXNavigationError {
            let mapped = Self.replyError(from: error)
            switch mapped {
            case .axFailure, .deadlineExpired: return .failed(mapped.description)
            default: return .refused(mapped.description)
            }
        } catch _ as MessagesAXRouteDrift {
            return .refused(MessagesReplyComposerAXError.targetDrift.description)
        } catch {
            return .failed(MessagesReplyComposerAXError.axFailure.description)
        }
    }

    package func preflightNoUnsafeReplyState(_ request: MessagesReplyComposerProbeRequest, deadline: WorkerDeadline) throws -> String? {
        _ = try captureStartingDraftSafetyState(request, deadline: deadline)
        return nil
    }

    package func captureStartingDraftSafetyState(_ request: MessagesReplyComposerProbeRequest, deadline: WorkerDeadline) throws -> MessagesReplyComposerStartingState {
        try checkMessagesAXDeadline(deadline)
        guard driver.checkAccessibilityTrusted(prompt: false) else { throw MessagesReplyComposerAXError.accessibilityDenied }
        let normalPlaceholders = try driver.normalComposePlaceholders(deadline: deadline)
        let replyDescription = try driver.replyTranscriptDescription(deadline: deadline)
        let process = try driver.canonicalMessagesProcess(deadline: deadline)
        let snapshot = try navigator.captureWindowTranscript(process: process, deadline: deadline)
        guard try replyComposer(in: snapshot.window, replyDescription: replyDescription, deadline: deadline) == nil else {
            throw MessagesReplyComposerAXError.replyComposerExisting
        }
        let draft = try cleanNormalComposerProof(in: snapshot.window, normalPlaceholders: normalPlaceholders, deadline: deadline)
        try checkMessagesAXDeadline(deadline)
        return MessagesReplyComposerStartingState(process: process, window: snapshot.window, transcript: snapshot.transcript,
                                                  normalBody: draft.body, normalDraft: draft.evidence)
    }

    package func captureCleanReplyState(_ request: MessagesReplyComposerProbeRequest, deadline: WorkerDeadline) throws -> MessagesReplyComposerCleanState {
        try checkMessagesAXDeadline(deadline)
        guard driver.checkAccessibilityTrusted(prompt: false) else { throw MessagesReplyComposerAXError.accessibilityDenied }
        let normalPlaceholders = try driver.normalComposePlaceholders(deadline: deadline)
        let replyDescription = try driver.replyTranscriptDescription(deadline: deadline)
        let process = try driver.canonicalMessagesProcess(deadline: deadline)
        let snapshot = try navigator.captureWindowTranscript(process: process, deadline: deadline)
        guard try replyComposer(in: snapshot.window, replyDescription: replyDescription, deadline: deadline) == nil else {
            throw MessagesReplyComposerAXError.replyComposerExisting
        }
        let draft = try cleanNormalComposerProof(in: snapshot.window, normalPlaceholders: normalPlaceholders, deadline: deadline)
        try checkMessagesAXDeadline(deadline)
        return MessagesReplyComposerCleanState(process: process, window: snapshot.window, transcript: snapshot.transcript,
                                               normalBody: draft.body, normalDraft: draft.evidence)
    }

    private func restoredFocus(_ body: any MessagesAXElement, _ process: MessagesAXProcess, _ deadline: WorkerDeadline) throws -> Bool {
        try body.focused(deadline: deadline) == true &&
            driver.focusedElement(in: process, deadline: deadline)?.sameIdentity(as: body) == true
    }

    package func verifyCleanReplyState(_ request: MessagesReplyComposerProbeRequest, original: MessagesReplyComposerStartingState, deadline: WorkerDeadline) throws -> String {
        let current = try captureCleanReplyState(request, deadline: deadline)
        guard current.process.identity == original.process.identity,
              current.window.sameIdentity(as: original.window),
              current.transcript.sameIdentity(as: original.transcript),
              current.normalBody.sameIdentity(as: original.normalBody),
              try restoredFocus(current.normalBody, current.process, deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard current.normalDraft == original.normalDraft else {
            throw MessagesReplyComposerAXError.replyComposerOriginalDraftDrift
        }
        return MessagesReplyComposerProbeDetail.verified
    }

    package func verifyNoUnsafeReplyState(_ request: MessagesReplyComposerProbeRequest, deadline: WorkerDeadline) throws -> String? {
        _ = try captureStartingDraftSafetyState(request, deadline: deadline)
        return nil
    }

    private static func replyError(from error: MessagesAXNavigationError) -> MessagesReplyComposerAXError {
        switch error {
        case .deadlineExpired: return .deadlineExpired
        case .targetDrift, .ambiguousSelectedMessage: return .targetDrift
        case .unknownAXValue: return .unknownAXValue
        case .traversalLimit: return .traversalLimit
        case .axFailure: return .axFailure
        }
    }

    private static func replyError(from error: MessagesAXRouteDrift) -> MessagesReplyComposerAXError {
        switch error.reason {
        case .relationshipCountChanged, .windowMismatch, .missingTranscript, .missingRetainedTarget,
             .replacedTranscript, .retainedTargetActionMissing, nil:
            return .targetDrift
        }
    }

    private func execute(_ request: MessagesReplyComposerProbeRequest, deadline: WorkerDeadline) throws -> MessagesReplyComposerAXOutcome {
        if request.phase == "replyAttachmentDraftInspect" { return try executeAttachmentDraftInspect(request, deadline: deadline) }
        var stage = MessagesReplyComposerAXStage.preflight
        do {
            try checkMessagesAXDeadline(deadline)
            guard driver.checkAccessibilityTrusted(prompt: false) else { return .refused(MessagesReplyComposerAXError.accessibilityDenied.description) }
            let titles = try driver.replyActionTitles(deadline: deadline)
            guard !titles.isEmpty else { throw MessagesReplyComposerAXError.unknownAXValue }
            let normalPlaceholders = try driver.normalComposePlaceholders(deadline: deadline)
            let replyDescription = try driver.replyTranscriptDescription(deadline: deadline)
            let targetURL = try NativeMessagesURL.message(messageGUID: request.messageGUID,
                                                          nativePartIndex: request.nativePartIndex,
                                                          nativePartGUID: request.nativePartGUID)
            let process = try openForReply(url: targetURL, normalPlaceholders: normalPlaceholders,
                                           replyDescription: replyDescription, stage: &stage, deadline: deadline)
            stage = .postOpenSafety
            try refuseUnsafeExistingState(process: process, normalPlaceholders: normalPlaceholders,
                                          replyDescription: replyDescription, deadline: deadline)
            stage = .initialRoute
            let route = try navigator.captureInitialRoute(process: process, isTargetEligible: { element, deadline in
                try replyAction(on: element, titles: titles, deadline: deadline) != nil
            }, deadline: deadline)
            stage = .routeRevalidation
            try navigator.revalidate(route, isTargetEligible: { element, deadline in
                try replyAction(on: element, titles: titles, deadline: deadline) != nil
            }, deadline: deadline)
            guard try replyComposer(in: route.window, replyDescription: replyDescription, deadline: deadline) == nil else {
                throw MessagesReplyComposerAXError.replyComposerExisting
            }
            let originalDraft = try cleanNormalComposerProof(in: route.window, normalPlaceholders: normalPlaceholders, deadline: deadline)
            stage = .replyOpen
            guard let action = try replyAction(on: route.selected, titles: titles, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyActionUnavailable
            }
            try checkMessagesAXDeadline(deadline)
            try route.selected.performAction(named: action, deadline: deadline)
            try checkMessagesAXDeadline(deadline)
            stage = .composerReadiness
            let composer = try waitForOwnedComposer(route: route, titles: titles,
                                                    replyDescription: replyDescription, deadline: deadline)
            try validateOwnedComposer(composer, deadline: deadline)
            guard try bodyHasNoLocalAttachmentEvidence(in: composer.body, window: route.window, transcript: route.transcript, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
            }
            stage = .cleanup
            let currentComposer = try revalidateOwnedComposer(route: route, original: composer, titles: titles,
                                                              replyDescription: replyDescription, deadline: deadline)
            guard try attachmentFree(currentComposer.body, route, deadline) else {
                throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
            }
            guard try currentComposer.transcript.actions(deadline: deadline).contains("AXCancel") else {
                throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable
            }
            let finalComposer = try revalidateOwnedComposer(route: route, original: composer, titles: titles,
                                                            replyDescription: replyDescription, deadline: deadline)
            guard try bodyHasNoLocalAttachmentEvidence(in: finalComposer.body, window: route.window, transcript: route.transcript, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
            }
            guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            let finalEvidence = try finalComposer.body.bodyValueEvidence(deadline: deadline)
            guard finalEvidence.provenEmpty else {
                throw finalEvidence.characterCount == nil ? MessagesReplyComposerAXError.replyComposerEvidenceUnavailable : MessagesReplyComposerAXError.replyComposerNotEmpty
            }
            guard finalEvidence == composer.evidence else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            try checkMessagesAXDeadline(deadline)
            try finalComposer.transcript.performAction(named: "AXCancel", deadline: deadline)
            stage = .verification
            try verifyCleanup(route: route, titles: titles, replyDescription: replyDescription,
                              originalDraft: originalDraft, normalPlaceholders: normalPlaceholders,
                              deadline: deadline)
            return .ack(MessagesReplyComposerProbeDetail.verified)
        } catch let error as MessagesAXNavigationError {
            switch error {
            case .deadlineExpired:
                throw MessagesReplyComposerAXError.deadlineExpired
            case .axFailure:
                throw MessagesReplyComposerStagedAXFailure(stage: stage)
            case .targetDrift, .ambiguousSelectedMessage:
                throw MessagesReplyComposerStagedTargetDrift(stage: stage)
            case .unknownAXValue, .traversalLimit:
                throw Self.replyError(from: error)
            }
        } catch let error as MessagesReactionAXError {
            try Self.throwReplyCommonReactionError(error, stage: stage)
        } catch MessagesReplyComposerAXError.axFailure {
            throw MessagesReplyComposerStagedAXFailure(stage: stage)
        } catch MessagesReplyComposerAXError.targetDrift {
            throw MessagesReplyComposerStagedTargetDrift(stage: stage)
        } catch let error as MessagesAXRouteDrift {
            // Retain only allowlisted, value-free readiness detail for the
            // no-send probe. Public send and attachment inspection stay unchanged.
            throw MessagesReplyComposerStagedTargetDrift(stage: stage, reason: error.reason)
        }
    }



    private func executeAttachmentDraftInspect(_ request: MessagesReplyComposerProbeRequest, deadline: WorkerDeadline) throws -> MessagesReplyComposerAXOutcome {
        guard let attachment = request.attachmentDraft else { throw MessagesReplyComposerAXError.invalidPayload }
        // The old diagnostic requires conditional clipboard takeover, which
        // AppKit does not offer. Only injected test backends can exercise it.
        let clipboard = clipboardFactory()
        guard !(clipboard.backend is LiveMessagesClipboardBackend), let pasteKeyResolver else {
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
        var stage = MessagesReplyComposerAXStage.preflight
        var clipboardOwnerCount: Int?
        var originalClipboard: MessagesClipboardSnapshot?
        var publishedURL: URL?
        var activeClipboard: (any MessagesClipboarding)?
        do {
            let copyURL = try validateReplyAttachmentDraftCopy(attachment, deadline: deadline)
            try checkMessagesAXDeadline(deadline)
            guard driver.checkAccessibilityTrusted(prompt: false) else { return .refused(MessagesReplyComposerAXError.accessibilityDenied.description) }
            let titles = try driver.replyActionTitles(deadline: deadline)
            guard !titles.isEmpty else { throw MessagesReplyComposerAXError.unknownAXValue }
            let normalPlaceholders = try driver.normalComposePlaceholders(deadline: deadline)
            let replyDescription = try driver.replyTranscriptDescription(deadline: deadline)
            let targetURL = try NativeMessagesURL.message(messageGUID: request.messageGUID,
                                                          nativePartIndex: request.nativePartIndex,
                                                          nativePartGUID: request.nativePartGUID)
            let process = try openForReply(url: targetURL, normalPlaceholders: normalPlaceholders,
                                           replyDescription: replyDescription, stage: &stage, deadline: deadline)
            stage = .postOpenSafety
            try refuseUnsafeExistingState(process: process, normalPlaceholders: normalPlaceholders,
                                          replyDescription: replyDescription, deadline: deadline)
            stage = .initialRoute
            let route = try navigator.captureInitialRoute(process: process, isTargetEligible: { element, deadline in
                try replyAction(on: element, titles: titles, deadline: deadline) != nil
            }, deadline: deadline)
            stage = .routeRevalidation
            try navigator.revalidate(route, isTargetEligible: { element, deadline in
                try replyAction(on: element, titles: titles, deadline: deadline) != nil
            }, deadline: deadline)
            guard try replyComposer(in: route.window, replyDescription: replyDescription, deadline: deadline) == nil else {
                throw MessagesReplyComposerAXError.replyComposerExisting
            }
            let originalDraft = try cleanNormalComposerProof(in: route.window, normalPlaceholders: normalPlaceholders, deadline: deadline)
            stage = .replyOpen
            guard let action = try replyAction(on: route.selected, titles: titles, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyActionUnavailable
            }
            try route.selected.performAction(named: action, deadline: deadline)
            stage = .composerReadiness
            let composer = try waitForOwnedComposer(route: route, titles: titles,
                                                    replyDescription: replyDescription, deadline: deadline)
            try validateOwnedComposer(composer, deadline: deadline)
            guard try bodyHasNoLocalAttachmentEvidence(in: composer.body, window: route.window, transcript: route.transcript, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
            }
            guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            activeClipboard = clipboard
            let layoutBefore = try pasteKeyResolver.resolvePasteKey(deadline: deadline)
            try layoutBefore.validateCharacterKey()
            try pasteKeyResolver.verifyPasteCommand(pid: route.process.identity.pid, keyCode: layoutBefore.keyCode,
                                                    requireEnabled: false, deadline: deadline)
            let originalSnapshot = try clipboard.emptySnapshot(deadline: deadline)
            originalClipboard = originalSnapshot
            let cleared = try clipboard.claimEmptyClipboard(expectedCount: originalSnapshot.changeCount, deadline: deadline)
            clipboardOwnerCount = cleared
            try clipboard.verifyEmpty(ownerCount: cleared, deadline: deadline)
            publishedURL = copyURL
            do {
                let published = try clipboard.publishAndVerifyFileURL(copyURL, ownerCount: cleared, deadline: deadline)
                clipboardOwnerCount = published
            } catch {
                if (try? clipboard.verifyOwnedPayload(ownerCount: cleared, url: copyURL, deadline: deadline)) != nil {
                    clipboardOwnerCount = cleared
                }
                throw error
            }
            try pasteKeyResolver.verifyPasteCommand(pid: route.process.identity.pid, keyCode: layoutBefore.keyCode,
                                                    requireEnabled: true, deadline: deadline)
            let layoutAfter = try pasteKeyResolver.resolvePasteKey(deadline: deadline)
            guard layoutAfter == layoutBefore else { throw MessagesReplyComposerAXError.replyAttachmentLayoutDrift }
            _ = try validateReplyAttachmentDraftCopy(attachment, deadline: deadline)
            let finalComposer = try revalidateOwnedComposer(route: route, original: composer, titles: titles,
                                                            replyDescription: replyDescription, deadline: deadline)
            guard try bodyHasNoLocalAttachmentEvidence(in: finalComposer.body, window: route.window, transcript: route.transcript, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
            }
            guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            try validateAppRootFocus(route: route, composer: finalComposer, deadline: deadline)
            let finalEvidence = try finalComposer.body.bodyValueEvidence(deadline: deadline)
            guard finalEvidence.provenEmpty, finalEvidence == composer.evidence else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            guard let ownerCount = clipboardOwnerCount else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
            try clipboard.verifyOwnedPayload(ownerCount: ownerCount, url: copyURL, deadline: deadline)
            try layoutBefore.validateCharacterKey()
            guard try pasteKeyResolver.matchesCurrentLayout(layoutBefore, deadline: deadline) else {
                throw ReplyError.replyAttachmentLayoutDrift
            }
            // Inspection only. Paste and this ownership check are separate
            // calls. A later clipboard change can still reach the draft.
            try clipboard.verifyOwnedPayload(ownerCount: ownerCount, url: copyURL, deadline: deadline)
            guard try pasteKeyResolver.matchesCurrentLayout(layoutBefore, deadline: deadline) else {
                throw ReplyError.replyAttachmentLayoutDrift
            }
            guard clipboard.backend.changeCount == ownerCount else {
                throw ReplyError.replyAttachmentClipboardDrift
            }
            try sendPasteKey(route.process.identity.pid, layoutBefore.keyCode, deadline)
            let afterPaste = try retainedOwnedComposer(route: route, original: composer, titles: titles,
                                                       replyDescription: replyDescription, deadline: deadline)
            guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            _ = try validateReplyAttachmentDraftCopy(attachment, deadline: deadline)
            guard try afterPaste.transcript.actions(deadline: deadline).contains("AXCancel") else {
                throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable
            }
            try validateExactAttachmentDraft(in: afterPaste.body, route: route, expectedCopyPath: copyURL.path, deadline: deadline)
            guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            try afterPaste.transcript.performAction(named: "AXCancel", deadline: deadline)
            stage = .verification
            try verifyCleanup(route: route, titles: titles, replyDescription: replyDescription,
                              originalDraft: originalDraft, normalPlaceholders: normalPlaceholders, deadline: deadline)
            try restoreClipboardIfOwned(clipboard: clipboard, original: originalClipboard, ownerCount: clipboardOwnerCount, url: publishedURL, deadline: deadline)
            return .ack(MessagesReplyComposerProbeDetail.attachmentDraftVerified)
        } catch let error as MessagesAXNavigationError {
            if let activeClipboard { try? restoreClipboardIfOwned(clipboard: activeClipboard, original: originalClipboard, ownerCount: clipboardOwnerCount, url: publishedURL, deadline: deadline) }
            switch error {
            case .deadlineExpired: throw MessagesReplyComposerAXError.deadlineExpired
            case .axFailure: throw MessagesReplyComposerStagedAXFailure(stage: stage)
            case .targetDrift, .ambiguousSelectedMessage: throw MessagesReplyComposerStagedTargetDrift(stage: stage)
            case .unknownAXValue, .traversalLimit: throw Self.replyError(from: error)
            }
        } catch let error as MessagesReactionAXError {
            if let activeClipboard { try? restoreClipboardIfOwned(clipboard: activeClipboard, original: originalClipboard, ownerCount: clipboardOwnerCount, url: publishedURL, deadline: deadline) }
            try Self.throwReplyCommonReactionError(error, stage: stage)
        } catch MessagesReplyComposerAXError.axFailure {
            if let activeClipboard { try? restoreClipboardIfOwned(clipboard: activeClipboard, original: originalClipboard, ownerCount: clipboardOwnerCount, url: publishedURL, deadline: deadline) }
            throw MessagesReplyComposerStagedAXFailure(stage: stage)
        } catch MessagesReplyComposerAXError.targetDrift {
            if let activeClipboard { try? restoreClipboardIfOwned(clipboard: activeClipboard, original: originalClipboard, ownerCount: clipboardOwnerCount, url: publishedURL, deadline: deadline) }
            throw MessagesReplyComposerStagedTargetDrift(stage: stage)
        } catch _ as MessagesAXRouteDrift {
            if let activeClipboard { try? restoreClipboardIfOwned(clipboard: activeClipboard, original: originalClipboard, ownerCount: clipboardOwnerCount, url: publishedURL, deadline: deadline) }
            throw MessagesReplyComposerStagedTargetDrift(stage: stage)
        } catch {
            if let activeClipboard { try? restoreClipboardIfOwned(clipboard: activeClipboard, original: originalClipboard, ownerCount: clipboardOwnerCount, url: publishedURL, deadline: deadline) }
            throw error
        }
    }

    private func restoreClipboardIfOwned(clipboard: any MessagesClipboarding, original: MessagesClipboardSnapshot?, ownerCount: Int?, url: URL?, deadline: WorkerDeadline) throws {
        guard let original, let ownerCount else { return }
        guard clipboard.backend.changeCount == ownerCount else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        if try !clipboard.backend.isEmptyWithoutReadingContents(deadline: deadline) {
            guard let url else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
            try clipboard.verifyOwnedPayload(ownerCount: ownerCount, url: url, deadline: deadline)
        }
        try clipboard.restore(original, ownerCount: ownerCount, deadline: deadline)
    }

    private func validateExactAttachmentDraft(in body: any MessagesAXElement, route: MessagesAXRoute,
                                              expectedCopyPath: String, deadline: WorkerDeadline) throws {
        let children = try body.children(limit: 16, deadline: deadline)
        let linked = try body.linkedElements(limit: max(0, 16 - children.count), deadline: deadline)
        let candidates = try (children + linked).filter { element in
            guard let owner = try element.window(deadline: deadline), owner.sameIdentity(as: route.window) else {
                throw MessagesAXRouteDrift(.windowMismatch)
            }
            guard try element.processIdentifier(deadline: deadline) == route.process.identity.pid else {
                throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
            }
            let role = try element.role(deadline: deadline)
            let identifier = try element.identifier(deadline: deadline)?.lowercased()
            return role == "AXImage" || identifier?.contains("attachment") == true || identifier?.contains("filetransfer") == true
        }
        guard candidates.count == 1, let candidate = candidates.first else {
            throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
        }
        let snapshot = try body.bodyTextSnapshot(deadline: deadline)
        if !snapshot.text.isEmpty {
            guard snapshot.text.unicodeScalars.allSatisfy({ $0.value == 0xfffc }) else {
                throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
            }
        }
        guard try Self.identifiesPrivateCopy(candidate, path: expectedCopyPath, deadline: deadline) else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
    }

    static func identifiesPrivateCopy(_ candidate: any MessagesAXElement, path: String, deadline: WorkerDeadline) throws -> Bool {
        try privateCopyAttribute(candidate, path: path, deadline: deadline) != nil
    }

    private static func privateCopyAttribute(_ candidate: any MessagesAXElement, path: String,
                                             deadline: WorkerDeadline, batched: Bool = false) throws -> String? {
        let aliases: [String: String]?
        if batched {
            guard let reader = candidate as? any MessagesReplyFileAliasReading else {
                throw ReplyError.replyAttachmentDraftUnverified
            }
            aliases = try reader.replyFileAliases(deadline: deadline)
        } else {
            aliases = nil
        }
        func rawValue(_ name: String) throws -> String? {
            if let aliases { return aliases[name] }
            return try candidate.stringAttribute(named: name, deadline: deadline)
        }
        var identified: String?
        for name in ["AXURL", "AXDocument"] {
            if let raw = try rawValue(name), !raw.isEmpty {
                guard let url = URL(string: raw), url.isFileURL,
                      url.host == nil || url.host == "" || url.host == "localhost",
                      url.user == nil, url.password == nil, url.port == nil, url.query == nil,
                      url.fragment == nil, url.path.utf8.elementsEqual(path.utf8),
                      url.standardizedFileURL.path.utf8.elementsEqual(path.utf8) else {
                    throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
                }
                if aliases == nil {
                    guard let observed = try candidate.fileURLAttribute(named: name, deadline: deadline),
                          observed.path.utf8.elementsEqual(path.utf8) else {
                        throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
                    }
                }
                identified = identified ?? name
            } else if aliases == nil, try candidate.fileURLAttribute(named: name, deadline: deadline) != nil {
                throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
            }
        }
        for name in ["AXPath", "AXFilePath"] {
            guard let value = try rawValue(name), !value.isEmpty else { continue }
            guard value.hasPrefix("/"), value.utf8.elementsEqual(path.utf8) else {
                throw ReplyError.replyAttachmentDraftUnverified
            }
            identified = identified ?? name
        }
        return identified
    }

    private func bubbleDigest(_ element: any MessagesAXElement, deadline: WorkerDeadline) throws -> String? {
        guard let text = try element.axValue(deadline: deadline), (1...4096).contains(text.utf8.count) else { return nil }
        return try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: text).value
    }

    private func targetBubbles(in transcript: any MessagesAXElement, window: any MessagesAXElement,
                              digests: Set<String>, observeEdges: ((any MessagesAXElement, [any MessagesAXElement], [any MessagesAXElement]) -> Void)? = nil,
                              observeOther: ((any MessagesAXElement, String?) -> Void)? = nil,
                              deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        try navigator.collect(from: transcript, window: window, traversalPolicy: .childrenOnly, observeEdges: observeEdges, deadline: deadline) { element, role, id in
            guard role == "AXTextArea", id == "CKBalloonTextView" else { return false }
            let digest = try bubbleDigest(element, deadline: deadline)
            if let digest, digests.contains(digest) { return true }
            observeOther?(element, digest)
            return false
        }
    }

    private func directActionBubble(_ route: MessagesAXRoute, digest: String, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        let parts = try navigator.collect(from: route.selected, window: route.window, traversalPolicy: .childrenOnly,
                                          deadline: deadline) { _, role, identifier in
            role == "AXImage" || role == "AXTextArea" || identifier == "CKBalloonTextView" ||
                identifier?.localizedCaseInsensitiveContains("filetransfer") == true ||
                identifier?.localizedCaseInsensitiveContains("attachment") == true
        }
        guard parts.count == 1, let part = parts.first, try part.role(deadline: deadline) == "AXTextArea",
              try part.identifier(deadline: deadline) == "CKBalloonTextView", try bubbleDigest(part, deadline: deadline) == digest else {
            throw ReplyError.targetDrift
        }
        return part
    }

    private func witnessedRootRoute(process: MessagesAXProcess, digest: String, titles: [String],
                                deadline: WorkerDeadline) throws -> MessagesAXRoute {
        let main = try navigator.captureWindowTranscript(process: process, deadline: deadline)
        let roots = try targetBubbles(in: main.transcript, window: main.window, digests: [digest], deadline: deadline)
        guard roots.count == 1, let root = roots.first,
              try replyAction(on: root, titles: titles, deadline: deadline) != nil else { throw ReplyError.targetDrift }
        let route = MessagesAXRoute(process: process, window: main.window, transcript: main.transcript, selected: root)
        try route.proveDescendant(root, of: main.transcript, deadline: deadline)
        return route
    }

    // Once a target observation fails, later reads cannot authorize draft cleanup.
    private final class PanelTargetValidity {
        private var valid = true
        func check<T>(_ observe: () throws -> T) throws -> T {
            guard valid else { throw ReplyError.targetDrift }
            do { return try observe() }
            catch { valid = false; throw error }
        }
    }

    private struct RetainedReplyBubble {
        let validity: PanelTargetValidity
        let originalDirectBubble: (any MessagesAXElement)?
        let element: any MessagesAXElement
        let digest: String
    }

    // Match the selected direct part, or the root and previous reply for a witnessed thread.
    private func checkReplyTargetBubbles(
        _ request: MessagesReplySendRequest,
        route: MessagesAXRoute,
        composer: ComposerSurface,
        matching retained: [RetainedReplyBubble]? = nil,
        originalDirectBubble: (any MessagesAXElement)? = nil,
        deadline: WorkerDeadline
    ) throws -> [RetainedReplyBubble] {
        let validity = retained?.first?.validity ?? PanelTargetValidity()
        return try validity.check {
            var expected: Set = [request.directPartDigest ?? request.expectedBodySHA256]
            if let witness = request.threadWitness {
                guard expected.insert(witness.childDigest).inserted else { throw ReplyError.targetDrift }
            }
            var edges: [(element: any MessagesAXElement, children: [any MessagesAXElement])] = []
            var others: [(element: any MessagesAXElement, digest: String?)] = []
            let bubbles = try targetBubbles(in: composer.transcript, window: route.window, digests: expected,
                observeEdges: { element, children, _ in edges.append((element, children)) },
                observeOther: { element, digest in others.append((element, digest)) }, deadline: deadline)
            guard bubbles.count == expected.count else {
                throw ReplyError.targetDrift
            }
            var remaining = expected
            let observed = try bubbles.map { bubble in
                try route.proveDescendant(bubble, of: composer.transcript, deadline: deadline)
                guard let current = try bubbleDigest(bubble, deadline: deadline), remaining.remove(current) != nil else {
                    throw ReplyError.targetDrift
                }
                return RetainedReplyBubble(validity: validity, originalDirectBubble: originalDirectBubble ?? retained?.first?.originalDirectBubble,
                                          element: bubble, digest: current)
            }
            if let retained {
                guard retained.count == observed.count, retained.allSatisfy({ original in
                    observed.contains { current in
                        current.digest == original.digest && (current.element.sameIdentity(as: original.element) ||
                            original.originalDirectBubble?.sameIdentity(as: current.element) == true)
                    }
                }) else { throw ReplyError.targetDrift }
            }
            for other in others {
                guard try bubbleDigest(other.element, deadline: deadline) == other.digest else { throw ReplyError.targetDrift }
            }
            for edge in edges {
                try checkMessagesAXDeadline(deadline)
                guard try sameChain(edge.element.children(limit: maxChildren, deadline: deadline), edge.children) else {
                    throw ReplyError.targetDrift
                }
            }
            return observed
        }
    }

    private func recheckRetainedReplyBubbles(_ bubbles: [RetainedReplyBubble], in composer: ComposerSurface,
                                     route: MessagesAXRoute, deadline: WorkerDeadline) throws {
        guard let validity = bubbles.first?.validity else { return }
        try validity.check {
            for bubble in bubbles {
                try route.proveDescendant(bubble.element, of: composer.transcript, deadline: deadline)
                guard try bubbleDigest(bubble.element, deadline: deadline) == bubble.digest else {
                    throw ReplyError.targetDrift
                }
            }
        }
    }

    private func executeSend(_ request: MessagesReplySendRequest, deadline: WorkerDeadline, bindingCheck: ((WorkerDeadline) throws -> Void)?,
                             validateForDispatch: (WorkerDeadline) throws -> Void, checkTarget: (WorkerDeadline) throws -> Void) throws -> MessagesReplyComposerAXOutcome {
        func validateTarget() throws { try checkTarget(deadline) }
        var stage = MessagesReplyComposerAXStage.preflight
        do {
            try checkMessagesAXDeadline(deadline)
            guard driver.checkAccessibilityTrusted(prompt: false) else { return .refused(MessagesReplyComposerAXError.accessibilityDenied.description) }
            let titles = try driver.replyActionTitles(deadline: deadline)
            guard !titles.isEmpty else { throw MessagesReplyComposerAXError.unknownAXValue }
            let normalPlaceholders = try driver.normalComposePlaceholders(deadline: deadline)
            let replyDescription = try driver.replyTranscriptDescription(deadline: deadline)
            try validateForDispatch(deadline)
            let targetURL = try NativeMessagesURL.message(messageGUID: request.messageGUID,
                                                          nativePartIndex: request.nativePartIndex,
                                                          nativePartGUID: request.nativePartGUID)
            let process = try openForReply(url: targetURL, normalPlaceholders: normalPlaceholders,
                                           replyDescription: replyDescription, stage: &stage, deadline: deadline)
            // A full uniqueness scan can itself take seconds. Finish it
            // before starting the single, nonrenewable UI traversal budget.
            if request.threadWitness == nil { try validateForDispatch(deadline) } else { try validateTarget() }
            stage = .postOpenSafety
            // The deep link may replace the conversation's view while its AX
            // attributes are being read. Repeat only a failed read, before Reply.
            let navigationSettles = deadline.capped(millisecondsFromNow: 1_500)
            while true {
                do {
                    try checkMessagesAXDeadline(navigationSettles)
                    try refuseUnsafeExistingState(process: process, normalPlaceholders: normalPlaceholders,
                                                  replyDescription: replyDescription, deadline: navigationSettles)
                    try checkMessagesAXDeadline(navigationSettles)
                    break
                } catch MessagesAXNavigationError.axFailure where !navigationSettles.expired {
                    readinessPause(min(50_000_000, navigationSettles.remainingNanoseconds))
                }
            }
            stage = .initialRoute
            let route: MessagesAXRoute
            var originalDirectBubble: (any MessagesAXElement)?
            if request.threadWitness != nil {
                route = try witnessedRootRoute(process: process, digest: request.expectedBodySHA256, titles: titles, deadline: navigationSettles)
                stage = .routeRevalidation
                try bindingCheck?(navigationSettles)
                let current = try witnessedRootRoute(process: process, digest: request.expectedBodySHA256, titles: titles, deadline: navigationSettles)
                guard current.window.sameIdentity(as: route.window), current.transcript.sameIdentity(as: route.transcript),
                      current.selected.sameIdentity(as: route.selected) else { throw ReplyError.targetDrift }
            } else {
                route = try navigator.captureInitialRoute(process: process, isTargetEligible: { element, deadline in
                    try replyAction(on: element, titles: titles, deadline: navigationSettles) != nil
                }, deadline: navigationSettles)
                let digest = request.directPartDigest ?? request.expectedBodySHA256
                originalDirectBubble = try directActionBubble(route, digest: digest, deadline: navigationSettles)
                stage = .routeRevalidation
                try bindingCheck?(navigationSettles)
                try navigator.revalidate(route, isTargetEligible: { element, deadline in
                    try replyAction(on: element, titles: titles, deadline: navigationSettles) != nil
                }, deadline: navigationSettles)
            }
            guard try replyComposer(in: route.window, replyDescription: replyDescription, deadline: navigationSettles) == nil else {
                throw MessagesReplyComposerAXError.replyComposerExisting
            }
            let servicePlaceholder = try driver.iMessageComposePlaceholder(deadline: navigationSettles)
            let originalDraft = try cleanNormalComposerProof(in: route.window, normalPlaceholders: [servicePlaceholder], deadline: navigationSettles)
            if request.attachmentDraft != nil { _ = try clipboardFactory().emptySnapshot(deadline: navigationSettles) }
            stage = .replyOpen
            guard let action = try replyAction(on: route.selected, titles: titles, deadline: navigationSettles) else {
                throw MessagesReplyComposerAXError.replyActionUnavailable
            }
            if let originalDirectBubble {
                let current = try directActionBubble(route, digest: request.directPartDigest ?? request.expectedBodySHA256, deadline: navigationSettles)
                guard current.sameIdentity(as: originalDirectBubble) else { throw MessagesReplyComposerAXError.targetDrift }
            }
            try confirmStore(navigationSettles)
            try checkMessagesAXDeadline(navigationSettles)
            try route.selected.performAction(named: action, latestStart: navigationSettles, deadline: deadline)
            stage = .composerReadiness
            let composer = try waitForOwnedComposer(route: route, titles: titles, replyDescription: replyDescription, deadline: deadline)
            try validateReplyService(composer, titles: titles, deadline: deadline)
            let openedBubbles = try checkReplyTargetBubbles(request, route: route, composer: composer, originalDirectBubble: originalDirectBubble, deadline: deadline)
            try validateOwnedComposer(composer, deadline: deadline)
            guard try attachmentFree(composer.body, route, deadline),
                  try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
            }
            stage = .cleanup
            if let attachmentDraft = request.attachmentDraft {
                return try executeAttachmentSendAfterComposerOpen(attachmentDraft, request: request, openedBubbles: openedBubbles, bindingCheck: bindingCheck, route: route, composer: composer,
                                                                  titles: titles, replyDescription: replyDescription,
                                                                  originalDraft: originalDraft, normalPlaceholders: normalPlaceholders,
                                                                  stage: &stage, deadline: deadline, validateForDispatch: validateForDispatch, checkTarget: checkTarget)
            }
            guard let text = request.text else { throw MessagesReplyComposerAXError.invalidPayload }
            let ownership = try captureReplyComposerOwnership(route: route, composer: composer, titles: titles, deadline: deadline)
            if request.threadWitness == nil { try validateForDispatch(deadline) } else { try validateTarget() }
            let empty = try revalidateOwnedComposer(route: route, original: composer, titles: titles,
                                                   replyDescription: replyDescription, deadline: deadline)
            let bubblesBeforeInsert = try checkReplyTargetBubbles(request, route: route, composer: empty, matching: openedBubbles, deadline: deadline)
            if request.threadWitness != nil,
               try !attachmentFree(empty.body, route, deadline) {
                throw ReplyError.replyComposerAttachmentEvidence
            }
            if !bubblesBeforeInsert.isEmpty {
                try validateReplyComposerOwnership(ownership, in: route.window, route: route, composer: empty, titles: titles, deadline: deadline)
            }
            try recheckRetainedReplyBubblesAndAttachmentEvidence(bubblesBeforeInsert, in: empty, route: route, deadline: deadline)
            try checkStoreBeforeSend(deadline)
            let insertBy = try validateTextDraftForMutation(empty, titles: titles, expectedText: nil, ownership: ownership, route: route,
                                             deadline: deadline, mismatch: .replyComposerNotEmpty) {
                _ = try checkReplyTargetBubbles(request, route: route, composer: empty, matching: bubblesBeforeInsert, deadline: deadline)
            }
            try confirmStore(insertBy)
            try validateFinalAppFocus(route: route, composer: empty, deadline: insertBy)
            try confirmStore(insertBy)
            try checkMessagesAXDeadline(insertBy)
            try empty.body.setValue(text, latestStart: insertBy, deadline: deadline)
            let inserted = try revalidateComposerWithExpectedText(route: route, original: composer, expectedText: text,
                                                                  titles: titles, replyDescription: replyDescription, composerOwnership: ownership, deadline: deadline)
            guard try inserted.transcript.actions(deadline: deadline).contains("AXCancel") else {
                throw ReplyError.replyComposerCleanupUnavailable
            }
            try validateForDispatch(deadline)
            let finalComposer = try revalidateComposerWithExpectedText(route: route, original: composer, expectedText: text,
                                                                       titles: titles, replyDescription: replyDescription, composerOwnership: ownership, deadline: deadline)
            let bubbles = try checkReplyTargetBubbles(request, route: route, composer: finalComposer, matching: openedBubbles, deadline: deadline)
            guard try bodyHasNoLocalAttachmentEvidence(in: finalComposer.body, window: route.window, transcript: route.transcript, deadline: deadline) else {
                throw ReplyError.replyComposerAttachmentEvidence
            }
            guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw ReplyError.replyComposerOwnershipDrift
            }
            try validateAppRootFocus(route: route, composer: finalComposer, deadline: deadline)
            if !bubbles.isEmpty {
                guard try attachmentFree(finalComposer.body, route, deadline) else {
                    throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
                }
                try recheckRetainedReplyBubblesAndAttachmentEvidence(bubbles, in: finalComposer, route: route, deadline: deadline)
            }
            try checkStoreBeforeSend(deadline)
            let sendBy = try validateTextDraftForMutation(finalComposer, titles: titles, expectedText: text, ownership: ownership, route: route,
                                             deadline: deadline, mismatch: .replyComposerTextMismatch) {
                _ = try checkReplyTargetBubbles(request, route: route, composer: finalComposer, matching: bubbles, deadline: deadline)
            }
            // Return is posted to the process, so its focused field must
            // still be the one whose text and ownership were verified.
            try confirmStore(sendBy)
            try validateFinalAppFocus(route: route, composer: finalComposer, deadline: sendBy)
            try confirmStore(sendBy)
            try checkMessagesAXDeadline(sendBy)
            stage = .verification
            onSendStarted()
            try checkMessagesAXDeadline(sendBy)
            try sendReturnKey(pid_t(route.process.identity.pid), sendBy)
            return try verifyAfterSend(request: request, sentBubbles: bubbles, bindingCheck: bindingCheck, route: route, originalComposer: composer, titles: titles,
                                       replyDescription: replyDescription, originalDraft: originalDraft,
                                       normalPlaceholders: normalPlaceholders, composerOwnership: ownership, deadline: deadline, validateForDispatch: validateForDispatch, checkTarget: checkTarget)
        } catch let error as MessagesAXNavigationError {
            switch error {
            case .deadlineExpired: throw MessagesReplyComposerAXError.deadlineExpired
            case .axFailure: throw MessagesReplyComposerStagedAXFailure(stage: stage)
            case .targetDrift, .ambiguousSelectedMessage: throw MessagesReplyComposerStagedTargetDrift(stage: stage)
            case .unknownAXValue, .traversalLimit: throw Self.replyError(from: error)
            }
        } catch let error as MessagesReactionAXError {
            try Self.throwReplyCommonReactionError(error, stage: stage)
        } catch MessagesReplyComposerAXError.axFailure {
            throw MessagesReplyComposerStagedAXFailure(stage: stage)
        } catch MessagesReplyComposerAXError.targetDrift {
            throw MessagesReplyComposerStagedTargetDrift(stage: stage)
        } catch let error as MessagesAXRouteDrift {
            throw MessagesReplyComposerStagedTargetDrift(stage: stage, reason: stage == .verification ? error.reason : nil)
        }
    }


    private func executeAttachmentSendAfterComposerOpen(_ attachment: MessagesReplyAttachmentDraftEvidence,
                                                        request: MessagesReplySendRequest, openedBubbles: [RetainedReplyBubble],
                                                        bindingCheck: ((WorkerDeadline) throws -> Void)?,
                                                        route: MessagesAXRoute, composer: ComposerSurface,
                                                        titles: [String], replyDescription: String?,
                                                        originalDraft: NormalComposerProof, normalPlaceholders: [String],
                                                        stage: inout MessagesReplyComposerAXStage,
                                                        deadline: WorkerDeadline, validateForDispatch: (WorkerDeadline) throws -> Void,
                                                        checkTarget: (WorkerDeadline) throws -> Void) throws -> MessagesReplyComposerAXOutcome {
        func validateTarget() throws { try checkTarget(deadline) }
        var ownershipPhase = ReplyAttachmentOwnershipFailure.Phase.beforeChooser
        var postChooserReason = ReplyComposerOwnershipReason.retainedPanel
        let operationDeadline = deadline
        do {
            // Recheck the saved thread before opening the chooser and before accepting the file.
            if request.threadWitness != nil, let bindingCheck {
                try bindingCheck(deadline)
            } else {
                try validateTarget()
            }
            let emptyComposer = try revalidateOwnedComposer(route: route, original: composer, titles: titles,
                                                            replyDescription: replyDescription, deadline: deadline)
            let ownership = try captureReplyComposerOwnership(route: route, composer: emptyComposer,
                                                                    titles: titles, deadline: deadline)
            let copyURL = try validateReplyAttachmentDraftCopy(attachment, deadline: deadline)
            try validateForDispatch(deadline)
            try validateComposerParentChains(ownership, route: route, composer: emptyComposer, deadline: deadline)
            _ = try checkReplyTargetBubbles(request, route: route, composer: emptyComposer, matching: openedBubbles, deadline: deadline)
            guard try bodyHasNoLocalAttachmentEvidence(in: emptyComposer.body, window: route.window, transcript: route.transcript, deadline: deadline),
                  try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
            }
            func confirmFile() throws {
                try validatePublishedReplyAttachmentName(directoryURL: copyURL.deletingLastPathComponent(),
                    basename: attachment.copyBasename, evidence: attachment)
            }
            try confirmFile()
            try confirmStore(deadline)
            try chooseAttachment(copyURL, route, emptyComposer.transcript, emptyComposer.body, deadline, onChooserActionMaySubmit, {
                try validateForDispatch(deadline)
                _ = try checkReplyTargetBubbles(request, route: route, composer: emptyComposer, matching: openedBubbles, deadline: deadline)
                try validateComposerParentChains(ownership, route: route, composer: emptyComposer, chooserIsOpen: true, deadline: deadline)
                guard try attachmentFree(emptyComposer.body, route, deadline),
                      try emptyComposer.body.bodyTextSnapshot(deadline: deadline).text.isEmpty else {
                    throw ReplyError.replyComposerNotEmpty
                }
                try recheckRetainedReplyBubbles(openedBubbles, in: emptyComposer, route: route, deadline: deadline)
                _ = try requireEmptyDraftRelationships(in: emptyComposer, route: route, deadline: deadline)
                _ = try validateReplyAttachmentDraftCopy(attachment, deadline: deadline)
                _ = try clipboardFactory().emptySnapshot(deadline: deadline)
            }, { phase in
                if phase == .open {
                    try driver.verifyChooserBuild(route.process.identity)
                    try confirmFile()
                    _ = try clipboardFactory().emptySnapshot(deadline: deadline)
                    try confirmStore(deadline)
                    return
                }
                try recheckCapturedParentEdges(ownership, route: route, deadline: deadline)
                try requireEmptyDraftRelationships(in: emptyComposer, route: route, deadline: deadline)
                guard try emptyComposer.body.bodyTextSnapshot(deadline: deadline).provenEmpty else {
                    throw ReplyError.replyComposerNotEmpty
                }
                let evidence = try emptyComposer.body.bodyValueEvidence(deadline: deadline)
                guard evidence.provenEmpty else { throw ReplyError.replyComposerNotEmpty }
                try validateReplyPlaceholder(evidence.placeholder, titles: titles, deadline: deadline)
                try requireEmptyDraftRelationships(in: emptyComposer, route: route, deadline: deadline)
                try confirmStore(deadline)
                // Open can submit directly on an unqualified Messages version.
                // Treat errors beyond this point as uncertain even before the Send action.
                onChooserActionMaySubmit()
            })
            ownershipPhase = .afterOpen
            let afterOpen = try retainedOwnedComposer(route: route, original: composer, titles: titles,
                                                       replyDescription: replyDescription, composerOwnership: ownership,
                                                       deadline: deadline)
            guard try afterOpen.transcript.actions(deadline: deadline).contains("AXCancel") else {
                throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable
            }
            let stagedDraft = try validateAttachmentDraftReadyForSend(in: afterOpen, route: route, copyPath: attachment.copyPath, hasThreadWitness: request.threadWitness != nil, deadline: deadline)
            guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                throw ReplyComposerOwnershipReason.modalPresent
            }
            postChooserReason = .fieldFocus
            try validateAppRootFocus(route: route, composer: afterOpen, deadline: deadline)
            _ = try validateReplyAttachmentDraftCopy(attachment, deadline: operationDeadline)
            ownershipPhase = .beforeSend
            try validateForDispatch(operationDeadline)
            let sendCommand = try attachmentSendCommand(in: route.process, deadline: operationDeadline)
            let pressDeadline = try validateAttachmentBeforeSendMessage(
                attachment, stagedDraft: stagedDraft, request: request, openedBubbles: openedBubbles,
                ownership: ownership, route: route, composer: composer, titles: titles,
                replyDescription: replyDescription, sendCommand: sendCommand, deadline: operationDeadline)
            try checkStoreBeforeSend(pressDeadline)
            try checkMessagesAXDeadline(pressDeadline)
            try validateFinalAppFocus(route: route, composer: composer, deadline: pressDeadline, requireSystem: true)
            // Rebind after focus. Finish UI checks with focus again, then
            // veto late commits within the same 20 ms start budget.
            try driver.verifyChooserBuild(route.process.identity)
            try checkStoreBeforeSend(pressDeadline)
            try confirmFile()
            _ = try clipboardFactory().emptySnapshot(deadline: pressDeadline)
            try validateFinalAppFocus(route: route, composer: composer, deadline: pressDeadline, requireSystem: true)
            _ = try clipboardFactory().emptySnapshot(deadline: pressDeadline)
            try confirmStore(pressDeadline)
            try checkMessagesAXDeadline(pressDeadline)
            stage = .verification
            ownershipPhase = .sendStarted
            try checkMessagesAXDeadline(pressDeadline)
            onSendStarted()
            try checkMessagesAXDeadline(pressDeadline)
            try sendCommand.performAction(named: kAXPressAction, latestStart: pressDeadline, deadline: operationDeadline)
            ownershipPhase = .afterSend
            return try verifyAfterSend(request: request, sentBubbles: openedBubbles, bindingCheck: bindingCheck, route: route, originalComposer: composer, titles: titles,
                                       replyDescription: replyDescription, originalDraft: originalDraft,
                                       normalPlaceholders: normalPlaceholders, composerOwnership: ownership, deadline: operationDeadline, validateForDispatch: validateForDispatch, checkTarget: checkTarget)
        } catch let primaryError {
            // Never cancel after a file handoff failure. A fresh empty field
            // cannot restore trust in a draft or target we already refused.
            if let reason = primaryError as? ReplyComposerOwnershipReason {
                throw ReplyAttachmentOwnershipFailure(phase: ownershipPhase, reason: reason)
            }
            if let error = primaryError as? MessagesReplyComposerAXError, error == .replyComposerOwnershipDrift {
                throw ReplyAttachmentOwnershipFailure(phase: ownershipPhase, reason: ownershipPhase == .afterOpen ? postChooserReason : .other)
            }
            throw primaryError
        }
    }

    private typealias AttachmentDraftRelationships = (children: [any MessagesAXElement], links: [any MessagesAXElement], marker: (any MessagesAXElement)?, file: (any MessagesAXElement)?, identified: Bool, fileTranscript: (any MessagesAXElement)?)

    private func validateInlineAttachmentParent(_ marker: any MessagesAXElement, body: any MessagesAXElement,
                                                route: MessagesAXRoute, deadline: WorkerDeadline) throws {
        guard let parent = try marker.parent(deadline: deadline) else { return }
        if parent.sameIdentity(as: body) { return }
        // A chooser attachment is an attributed character of the field. On
        // macOS the image can be a sibling of the field in its composer group.
        guard try parent.role(deadline: deadline) == kAXGroupRole,
              try body.parent(deadline: deadline)?.sameIdentity(as: parent) == true,
              try parent.window(deadline: deadline)?.sameIdentity(as: route.window) == true,
              try parent.processIdentifier(deadline: deadline) == route.process.identity.pid else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
    }

    private func checkCaption(_ snapshot: MessagesAXBodyTextSnapshot, _ evidence: MessagesAXBodyValueEvidence) throws {
        guard evidence.characterCount == snapshot.utf16Count,
              allowedAttachmentDraftMarkers.contains(where: { $0.utf8.elementsEqual(snapshot.text.utf8) }) else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        switch evidence.valueKind {
        case .string(snapshot.utf16Count), .attributedString(snapshot.utf16Count): break
        default:
            throw ReplyError.replyAttachmentDraftUnverified
        }
    }

    private func validateAttachmentDraftReadyForSend(in composer: ComposerSurface, route: MessagesAXRoute, copyPath: String,
                                                     hasThreadWitness: Bool, deadline: WorkerDeadline) throws -> AttachmentDraftRelationships {
        guard !allowedAttachmentDraftMarkers.isEmpty else { throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified }
        let snapshot = try composer.body.bodyTextSnapshot(deadline: deadline)
        try checkCaption(snapshot, composer.evidence)
        // The owned reply body may link to the transcript. A file must be a
        // child or the attachment at the body’s single object character.
        let children = try composer.body.children(limit: 16, deadline: deadline)
        let linked = try composer.body.linkedElements(limit: max(0, 16 - children.count), deadline: deadline)
        var file: (any MessagesAXElement)?
        for element in children + linked {
            guard let owner = try element.window(deadline: deadline), owner.sameIdentity(as: route.window) else {
                throw MessagesAXRouteDrift(.windowMismatch)
            }
            guard try element.processIdentifier(deadline: deadline) == route.process.identity.pid else {
                throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
            }
            let role = try element.role(deadline: deadline)
            let identifier = try element.identifier(deadline: deadline)?.lowercased()
            if role == "AXImage" || identifier?.contains("attachment") == true || identifier?.contains("filetransfer") == true {
                guard file == nil, children.contains(where: { $0.sameIdentity(as: element) }),
                      !linked.contains(where: { $0.sameIdentity(as: element) }) else { throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified }
                guard let parent = try element.parent(deadline: deadline), parent.sameIdentity(as: composer.body) else {
                    throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
                }
                file = element
            } else {
                guard (role == "AXGroup" || role == "AXCollection"), identifier == "transcriptcollectionview",
                      element.sameIdentity(as: route.transcript) || element.sameIdentity(as: composer.transcript) else {
                    throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
                }
            }
        }
        let marker = try (composer.body as? any MessagesDraftMarkerReading)?.attachmentAtDraftMarker(deadline: deadline)
        if let marker {
            guard try marker.role(deadline: deadline) == "AXImage",
                  try marker.processIdentifier(deadline: deadline) == route.process.identity.pid,
                  let owner = try marker.window(deadline: deadline), owner.sameIdentity(as: route.window),
                  !marker.sameIdentity(as: composer.body),
                  file.map({ $0.sameIdentity(as: marker) }) ?? true else {
                throw ReplyError.replyAttachmentDraftUnverified
            }
            try validateInlineAttachmentParent(marker, body: composer.body, route: route, deadline: deadline)
            file = marker
        }
        guard let file else { throw ReplyError.replyAttachmentDraftUnverified }
        let leaf = try inspectAttachmentLeaf(file, path: copyPath, bodyLinks: marker == nil ? [] : linked, deadline: deadline)
        // The witnessed reply field can expose its image only through the
        // attributed character. In this mode both link lists and the field’s
        // child list are empty. The exact marker must still survive until Send Message.
        if marker != nil, (leaf.transcript == nil) != linked.isEmpty {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        let witnessedEmbeddedMarker = hasThreadWitness && marker != nil && children.isEmpty && linked.isEmpty
        let identifiedChild = marker == nil && leaf.identified
        guard identifiedChild || (marker != nil && leaf.transcript != nil) || witnessedEmbeddedMarker else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        return (children, linked, marker, file, leaf.identified, leaf.transcript)
    }

    private func inspectAttachmentLeaf(_ file: any MessagesAXElement, path: String, bodyLinks: [any MessagesAXElement],
                                       batched: Bool = false,
                                       deadline: WorkerDeadline) throws -> (identified: Bool, transcript: (any MessagesAXElement)?, attribute: String?) {
        let attribute = try Self.privateCopyAttribute(file, path: path, deadline: deadline, batched: batched)
        guard try file.relationshipCount(.children, limit: 1, deadline: deadline) == .available(0),
              try file.children(limit: 1, deadline: deadline).isEmpty else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        // Messages can link the embedded image to the same transcript as the body.
        // The caller already verified each body link's window, process and identity.
        let links = try file.linkedElements(limit: 2, deadline: deadline)
        guard links.count <= 1,
              try file.relationshipCount(.linkedElements, limit: 2, deadline: deadline) == .available(links.count),
              links.allSatisfy({ link in bodyLinks.contains { link.sameIdentity(as: $0) } }) else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        return (attribute != nil, links.first, attribute)
    }

    private struct ComposerSurface {
        let transcript: any MessagesAXElement
        let body: any MessagesAXElement
        let evidence: MessagesAXBodyValueEvidence
    }

    private struct NormalComposerProof {
        let body: any MessagesAXElement
        let evidence: MessagesAXBodyValueEvidence
    }

    private func openForReply(url: URL, normalPlaceholders: [String], replyDescription: String?,
                              stage: inout MessagesReplyComposerAXStage, deadline: WorkerDeadline) throws -> MessagesAXProcess {
        stage = .open
        return try driver.openMessages(url: url, deadline: deadline) { process in
            stage = .preflight
            let windows = try refuseUnsafeExistingState(process: process, normalPlaceholders: normalPlaceholders,
                                                        replyDescription: replyDescription, deadline: deadline)
            stage = .open
            return windows
        }
    }

    @discardableResult
    private func refuseUnsafeExistingState(process: MessagesAXProcess, normalPlaceholders: [String],
                                          replyDescription: String?, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        let snapshot: (direct: [any MessagesAXElement], conversation: [any MessagesAXElement])
        do {
            snapshot = try navigator.conversationWindowSnapshot(process: process, deadline: deadline)
        } catch is MessagesAXRouteDrift {
            throw MessagesReplyComposerAXError.replyComposerAmbiguous
        }
        for window in snapshot.conversation {
            guard try window.role(deadline: deadline) == "AXWindow",
                  try window.processIdentifier(deadline: deadline) == process.identity.pid,
                  let parent = try window.parent(deadline: deadline), parent.sameIdentity(as: process.root) else {
                throw MessagesReplyComposerAXError.replyComposerAmbiguous
            }
            if try replyComposer(in: window, replyDescription: replyDescription, deadline: deadline) != nil {
                throw MessagesReplyComposerAXError.replyComposerExisting
            }
            try refuseUnsafeNormalComposerState(in: window, normalPlaceholders: normalPlaceholders, deadline: deadline)
            guard try hasNoLocalModalEvidence(in: window, window: window, deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
        }
        return snapshot.direct
    }

    private func refuseUnsafeNormalComposerState(in window: any MessagesAXElement, normalPlaceholders: [String], deadline: WorkerDeadline) throws {
        let fields = try bodyFields(in: window, window: window, deadline: deadline)
        guard fields.count <= 1 else { throw MessagesReplyComposerAXError.replyComposerAmbiguous }
        guard let body = fields.first else { return }
        _ = try cleanNormalComposerProof(body: body, in: window, normalPlaceholders: normalPlaceholders, deadline: deadline)
    }

    private func replyAction(on element: any MessagesAXElement, titles: [String], deadline: WorkerDeadline) throws -> String? {
        let matches = try element.actions(deadline: deadline).filter { action in
            titles.contains { MessagesReactionAXAutomation.matchesAction(action, title: $0) }
        }
        guard matches.count <= 1 else { throw MessagesReplyComposerAXError.unknownAXValue }
        return matches.first
    }

    private func cleanNormalComposerProof(in window: any MessagesAXElement, normalPlaceholders: [String], deadline: WorkerDeadline) throws -> NormalComposerProof {
        let fields = try bodyFields(in: window, window: window, deadline: deadline)
        guard fields.count == 1, let body = fields.first else { throw MessagesReplyComposerAXError.replyComposerAmbiguous }
        return try cleanNormalComposerProof(body: body, in: window, normalPlaceholders: normalPlaceholders, deadline: deadline)
    }

    private func cleanNormalComposerProof(body: any MessagesAXElement, in window: any MessagesAXElement,
                                          normalPlaceholders: [String], deadline: WorkerDeadline) throws -> NormalComposerProof {
        guard try body.enabled(deadline: deadline) == true,
              try body.valueSettable(deadline: deadline) == true,
              try body.focused(deadline: deadline) == true else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        let evidence = try body.bodyValueEvidence(deadline: deadline)
        guard let placeholder = evidence.placeholder,
              normalPlaceholders.contains(where: { $0.utf8.elementsEqual(placeholder.utf8) }) else {
            throw MessagesReplyComposerAXError.replyComposerOriginalDraftDrift
        }
        guard evidence.provenEmpty else {
            throw evidence.characterCount == nil ? MessagesReplyComposerAXError.replyComposerEvidenceUnavailable : MessagesReplyComposerAXError.replyComposerNotEmpty
        }
        guard try bodyHasNoLocalAttachmentEvidence(in: body, window: window, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
        }
        guard try hasNoLocalModalEvidence(in: window, window: window, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        let fresh = try body.bodyValueEvidence(deadline: deadline)
        guard let freshPlaceholder = fresh.placeholder,
              normalPlaceholders.contains(where: { $0.utf8.elementsEqual(freshPlaceholder.utf8) }) else {
            throw MessagesReplyComposerAXError.replyComposerOriginalDraftDrift
        }
        guard fresh.provenEmpty else {
            throw fresh.characterCount == nil ? MessagesReplyComposerAXError.replyComposerEvidenceUnavailable : MessagesReplyComposerAXError.replyComposerNotEmpty
        }
        return NormalComposerProof(body: body, evidence: fresh)
    }

    private func waitForOwnedComposer(route: MessagesAXRoute, titles: [String], replyDescription: String?, deadline: WorkerDeadline) throws -> ComposerSurface {
        let started = readinessNow()
        let cap: UInt64 = 1_500_000_000
        for attempt in 0...30 {
            try checkMessagesAXDeadline(deadline)
            if let composer = try currentOwnedComposer(route: route, titles: titles, replyDescription: replyDescription, deadline: deadline) {
                return composer
            }
            guard attempt < 30 else { throw MessagesReplyComposerAXError.replyComposerEvidenceUnavailable }
            let now = readinessNow()
            guard now >= started, now - started < cap else { throw MessagesReplyComposerAXError.replyComposerEvidenceUnavailable }
            readinessPause(min(50_000_000, cap - (now - started), deadline.remainingNanoseconds))
        }
        throw MessagesReplyComposerAXError.replyComposerEvidenceUnavailable
    }

    private func currentOwnedComposer(route: MessagesAXRoute, titles: [String], replyDescription: String?, deadline: WorkerDeadline) throws -> ComposerSurface? {
        let window = try retainedWindow(route: route, deadline: deadline)
        return try replyComposer(in: window, replyDescription: replyDescription, deadline: deadline)
    }

    private func revalidateOwnedComposer(route: MessagesAXRoute, original: ComposerSurface, titles: [String], replyDescription: String?, deadline: WorkerDeadline) throws -> ComposerSurface {
        guard try driver.messagesProcessIsFrontmost(route.process, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        let current = try currentOwnedComposer(route: route, titles: titles, replyDescription: replyDescription, deadline: deadline)
        guard let current,
              current.transcript.sameIdentity(as: original.transcript),
              current.body.sameIdentity(as: original.body) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        try validateOwnedComposer(current, deadline: deadline)
        guard current.evidence == original.evidence else {
            throw current.evidence.provenEmpty ? MessagesReplyComposerAXError.replyComposerOwnershipDrift : MessagesReplyComposerAXError.replyComposerNotEmpty
        }
        guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        return current
    }

    private func retainedWindow(route: MessagesAXRoute, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        try navigator.checkProcess(route.process, deadline: deadline)
        return try navigator.uniqueCurrentWindow(route, deadline: deadline)
    }

    private func restoredMainTranscriptIsPresent(in window: any MessagesAXElement, route: MessagesAXRoute, deadline: WorkerDeadline) throws -> Bool {
        let transcripts = try navigator.collect(from: window, window: window, deadline: deadline) { _, role, identifier in
            (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView"
        }
        let retained = transcripts.filter { $0.sameIdentity(as: route.transcript) }
        guard retained.count <= 1 else { throw MessagesReplyComposerAXError.replyComposerOwnershipDrift }
        guard retained.count == 1 else {
            guard transcripts.count <= 1 else { throw MessagesReplyComposerAXError.replyComposerOwnershipDrift }
            return false
        }
        guard transcripts.count == 1 else { throw MessagesReplyComposerAXError.replyComposerOwnershipDrift }
        return true
    }

    private func replyComposer(in window: any MessagesAXElement, replyDescription: String?, deadline: WorkerDeadline) throws -> ComposerSurface? {
        guard let replyDescription else { throw MessagesReplyComposerAXError.replyComposerEvidenceUnavailable }
        let transcripts = try navigator.collect(from: window, window: window, deadline: deadline) { element, role, identifier in
            guard (role == "AXGroup" || role == "AXCollection"), identifier == "TranscriptCollectionView" else { return false }
            return try element.axDescription(deadline: deadline)?.utf8.elementsEqual(replyDescription.utf8) ?? false
        }
        guard transcripts.count <= 1 else { throw MessagesReplyComposerAXError.replyComposerAmbiguous }
        guard let transcript = transcripts.first else { return nil }
        let fields = try bodyFields(in: window, window: window, deadline: deadline)
        guard fields.count == 1, let body = fields.first else { throw MessagesReplyComposerAXError.replyComposerAmbiguous }
        let evidence = try body.bodyValueEvidence(deadline: deadline)
        return ComposerSurface(transcript: transcript, body: body, evidence: evidence)
    }

    private func validateReplyService(_ composer: ComposerSurface, titles: [String], deadline: WorkerDeadline) throws {
        try validateReplyPlaceholder(composer.evidence.placeholder, titles: titles, deadline: deadline)
    }

    private func validateReplyPlaceholder(_ placeholder: String?, titles: [String], deadline: WorkerDeadline) throws {
        guard let placeholder, !placeholder.isEmpty else { return }
        if titles.contains(where: { $0.utf8.elementsEqual(placeholder.utf8) }) { return }
        guard try driver.iMessageComposePlaceholder(deadline: deadline).utf8.elementsEqual(placeholder.utf8) else {
            throw ReplyError.replyComposerOwnershipDrift
        }
    }

    private func validateOwnedComposerControls(_ composer: ComposerSurface, deadline: WorkerDeadline) throws {
        guard try composer.body.enabled(deadline: deadline) == true,
              try composer.body.valueSettable(deadline: deadline) == true,
              try composer.body.focused(deadline: deadline) == true else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
    }

    private func revalidateComposerWithExpectedText(route: MessagesAXRoute, original: ComposerSurface, expectedText: String,
                                                    titles: [String], replyDescription: String?, composerOwnership: ReplyComposerOwnership, deadline: WorkerDeadline) throws -> ComposerSurface {
        let current = try currentOwnedComposerAllowingText(route: route, titles: titles, replyDescription: replyDescription, composerOwnership: composerOwnership, deadline: deadline)
        guard let current, current.transcript.sameIdentity(as: original.transcript), current.body.sameIdentity(as: original.body) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        try validateOwnedComposerControls(current, deadline: deadline)
        guard try bodyHasNoLocalAttachmentEvidence(in: current.body, window: route.window, transcript: route.transcript, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
        }
        guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        let snapshot = try current.body.bodyTextSnapshot(deadline: deadline)
        guard snapshot.text.utf8.elementsEqual(expectedText.utf8) else {
            throw MessagesReplyComposerAXError.replyComposerTextMismatch
        }
        return current
    }

    private func currentOwnedComposerAllowingText(route: MessagesAXRoute, titles: [String], replyDescription: String?,
                                                  composerOwnership: ReplyComposerOwnership? = nil, deadline: WorkerDeadline) throws -> ComposerSurface? {
        let window = try retainedWindow(route: route, deadline: deadline)
        guard let composer = try replyComposer(in: window, replyDescription: replyDescription, deadline: deadline) else { return nil }
        guard !composer.transcript.sameIdentity(as: route.transcript) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        if let composerOwnership {
            try validateReplyService(composer, titles: titles, deadline: deadline)
            try validateReplyComposerOwnership(composerOwnership, in: window, route: route, composer: composer,
                                                     titles: titles, deadline: deadline)
        } else if try restoredMainTranscriptIsPresent(in: window, route: route, deadline: deadline) {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        return composer
    }

    private enum ReplyMainVisibility {
        case child, graphOnly, absent
    }

    // Captured only from the exact, newly opened, empty reply.
    // Parent chains are observed ownership evidence, not an atomic UI lock.
    private struct ReplyComposerOwnership {
        let bodyChain: [any MessagesAXElement]
        let replyChain: [any MessagesAXElement]
        let mainTranscript: any MessagesAXElement
        let initialMainVisibility: ReplyMainVisibility
    }

    private func composerParentChain(from element: any MessagesAXElement, route: MessagesAXRoute,
                                     chooserOwnership: ReplyComposerOwnership? = nil, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        var chain: [any MessagesAXElement] = []
        var next = element
        var observedHiddenEdge = false
        for _ in 0..<16 {
            try checkMessagesAXDeadline(deadline)
            guard !chain.contains(where: { $0.sameIdentity(as: next) }),
                  try next.processIdentifier(deadline: deadline) == route.process.identity.pid else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            chain.append(next)
            if next.sameIdentity(as: route.window) { return chain }
            guard let window = try next.window(deadline: deadline), window.sameIdentity(as: route.window),
                  let parent = try next.parent(deadline: deadline) else {
                throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
            }
            let children = try parent.children(limit: maxChildren, deadline: deadline)
            if children.isEmpty, let chooserOwnership, !observedHiddenEdge {
                // While the file sheet is open, Messages hides the children of
                // one group shared by the retained reply field and transcript.
                // Both upward links, both window identities and the complete
                // captured chains must still match. After Open all links must
                // once again be visible in both directions.
                func retainedEdge(in path: [any MessagesAXElement]) -> Bool {
                    zip(path, path.dropFirst()).contains { child, owner in
                        next.sameIdentity(as: child) && parent.sameIdentity(as: owner)
                    }
                }
                guard try next.role(deadline: deadline) == kAXGroupRole,
                      try parent.role(deadline: deadline) == kAXGroupRole,
                      try parent.relationshipCount(.children, limit: maxChildren, deadline: deadline) == .available(0),
                      retainedEdge(in: chooserOwnership.bodyChain), retainedEdge(in: chooserOwnership.replyChain) else {
                    throw ReplyError.replyComposerOwnershipDrift
                }
                observedHiddenEdge = true
            } else {
                guard children.count <= maxChildren, children.filter({ $0.sameIdentity(as: next) }).count == 1 else {
                    throw ReplyError.replyComposerOwnershipDrift
                }
            }
            next = parent
        }
        throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
    }

    private func sameChain(_ lhs: [any MessagesAXElement], _ rhs: [any MessagesAXElement]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.sameIdentity(as: $1) }
    }

    private func captureReplyComposerOwnership(route: MessagesAXRoute, composer: ComposerSurface,
                                                    titles: [String], deadline: WorkerDeadline) throws -> ReplyComposerOwnership {
        try validateOwnedComposer(composer, deadline: deadline)
        let bodyChain = try composerParentChain(from: composer.body, route: route, deadline: deadline)
        let replyChain = try composerParentChain(from: composer.transcript, route: route, deadline: deadline)
        let visibility = try validateReplyTranscripts(in: route.window, route: route, composer: composer,
                                                               titles: titles, deadline: deadline)
        let ownership = ReplyComposerOwnership(bodyChain: bodyChain, replyChain: replyChain,
                                                     mainTranscript: route.transcript, initialMainVisibility: visibility)
        try validateComposerParentChains(ownership, route: route, composer: composer, deadline: deadline)
        // Capture may span several AX reads; require the composer still be empty.
        guard try composer.body.bodyTextSnapshot(deadline: deadline).provenEmpty else {
            throw MessagesReplyComposerAXError.replyComposerNotEmpty
        }
        return ownership
    }

    private func validateComposerParentChains(_ ownership: ReplyComposerOwnership, route: MessagesAXRoute,
                                                composer: ComposerSurface, chooserIsOpen: Bool = false, deadline: WorkerDeadline) throws {
        guard ownership.mainTranscript.sameIdentity(as: route.transcript),
              sameChain(ownership.bodyChain, try composerParentChain(from: composer.body, route: route, chooserOwnership: chooserIsOpen ? ownership : nil, deadline: deadline)),
              sameChain(ownership.replyChain, try composerParentChain(from: composer.transcript, route: route, chooserOwnership: chooserIsOpen ? ownership : nil, deadline: deadline)) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
    }

    private func validateReplyComposerOwnership(_ ownership: ReplyComposerOwnership, in window: any MessagesAXElement,
                                                     route: MessagesAXRoute, composer: ComposerSurface, titles: [String],
                                                     deadline: WorkerDeadline) throws {
        try validateComposerParentChains(ownership, route: route, composer: composer, deadline: deadline)
        // Native Messages may change among all three visibility modes after text insertion or paste.
        // Every mode uses the same retained ancestry and current topology guards.
        _ = try validateReplyTranscripts(in: window, route: route, composer: composer,
                                                   titles: titles, deadline: deadline)
        try validateComposerParentChains(ownership, route: route, composer: composer, deadline: deadline)
    }

    private struct InconsistentReplyTranscriptRead: Error {}

    private func validateReplyTranscripts(in window: any MessagesAXElement, route: MessagesAXRoute,
                                                    composer: ComposerSurface, titles: [String],
                                                    deadline: WorkerDeadline) throws -> ReplyMainVisibility {
        // The link list and AX count are separate reads. If only their timing
        // disagrees, take one fresh, bounded observation before any mutation.
        do {
            return try observeReplyTranscripts(in: window, route: route, composer: composer, titles: titles, deadline: deadline)
        } catch is InconsistentReplyTranscriptRead {
            do {
                return try observeReplyTranscripts(in: window, route: route, composer: composer, titles: titles, deadline: deadline)
            } catch is InconsistentReplyTranscriptRead {
                throw ReplyComposerOwnershipReason.bodyMainLinkMissing
            }
        }
    }

    private func observeReplyTranscripts(in window: any MessagesAXElement, route: MessagesAXRoute,
                                                    composer: ComposerSurface, titles: [String],
                                                    deadline: WorkerDeadline) throws -> ReplyMainVisibility {
        let transcripts = try navigator.collect(from: window, window: window, deadline: deadline) { _, role, identifier in
            (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView"
        }
        guard (1...2).contains(transcripts.count) else { throw ReplyComposerOwnershipReason.transcriptCount }
        guard transcripts.filter({ $0.sameIdentity(as: composer.transcript) }).count == 1 else {
            throw ReplyComposerOwnershipReason.replyTranscript
        }
        for transcript in transcripts {
            guard try transcript.processIdentifier(deadline: deadline) == route.process.identity.pid else {
                throw ReplyComposerOwnershipReason.transcriptProcess
            }
            guard transcript.sameIdentity(as: composer.transcript) || transcript.sameIdentity(as: route.transcript) else {
                throw ReplyComposerOwnershipReason.mainTranscript
            }
        }
        let children = try navigator.collect(from: window, window: window, traversalPolicy: .childrenOnly,
                                             deadline: deadline) { element, role, identifier in
            element.sameIdentity(as: composer.body) ||
                ((role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView")
        }
        guard children.filter({ $0.sameIdentity(as: composer.body) }).count == 1,
              children.filter({ $0.sameIdentity(as: composer.transcript) }).count == 1 else {
            throw ReplyComposerOwnershipReason.replyTranscript
        }
        let childTranscripts = children.filter { !$0.sameIdentity(as: composer.body) }
        guard childTranscripts.allSatisfy({ child in transcripts.contains { $0.sameIdentity(as: child) } }) else {
            throw ReplyComposerOwnershipReason.childTranscriptDrift
        }
        let linked = try composer.body.linkedElements(limit: maxChildren, deadline: deadline)
        guard linked.count <= 1 else { throw ReplyComposerOwnershipReason.bodyMainLinkMissing }
        if let main = linked.first {
            guard main.sameIdentity(as: route.transcript),
                  try main.processIdentifier(deadline: deadline) == route.process.identity.pid,
                  let owner = try main.window(deadline: deadline), owner.sameIdentity(as: window) else {
                throw ReplyComposerOwnershipReason.bodyMainLinkMissing
            }
            guard transcripts.contains(where: { $0.sameIdentity(as: main) }) else { throw InconsistentReplyTranscriptRead() }
        }
        guard case .available(let count) = try composer.body.relationshipCount(.linkedElements, limit: maxChildren, deadline: deadline),
              (0...1).contains(count) else { throw ReplyComposerOwnershipReason.bodyMainLinkMissing }
        guard count == linked.count else { throw InconsistentReplyTranscriptRead() }
        guard childTranscripts.contains(where: { $0.sameIdentity(as: route.transcript) }) else {
            return transcripts.contains(where: { $0.sameIdentity(as: route.transcript) }) ? .graphOnly : .absent
        }
        let targets = try navigator.collect(from: route.transcript, window: window, deadline: deadline) { element, _, _ in
            element.sameIdentity(as: route.selected)
        }
        guard targets.count == 1, let target = targets.first else { throw ReplyComposerOwnershipReason.mainTargetMissing }
        guard try target.processIdentifier(deadline: deadline) == route.process.identity.pid else {
            throw ReplyComposerOwnershipReason.mainTargetProcess
        }
        guard try replyAction(on: target, titles: titles, deadline: deadline) != nil else {
            throw ReplyComposerOwnershipReason.mainTargetActionMissing
        }
        return .child
    }

    // Resolve the app's semantic Send Message command before the final draft and focus checks.
    // Plain Return can leave a file in the focused reply composer.
    private func attachmentSendCommand(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        let unavailable = ReplyError.replyComposerEvidenceUnavailable
        let bar = try driver.replyMenuBar(in: process, deadline: deadline)
        guard try bar.role(deadline: deadline) == kAXMenuBarRole else { throw unavailable }
        let edit = try bar.children(limit: 64, deadline: deadline).filter {
            try $0.identifier(deadline: deadline) == "com.apple.menu.edit" && $0.role(deadline: deadline) == kAXMenuBarItemRole
        }
        guard edit.count == 1 else { throw unavailable }
        let menus = try edit[0].children(limit: 1, deadline: deadline)
        guard menus.count == 1, try menus[0].role(deadline: deadline) == kAXMenuRole else { throw unavailable }
        let commands = try menus[0].children(limit: 128, deadline: deadline).filter {
            try $0.identifier(deadline: deadline) == "send_message" && $0.role(deadline: deadline) == kAXMenuItemRole
        }
        guard commands.count == 1, try commands[0].processIdentifier(deadline: deadline) == process.identity.pid,
              try commands[0].enabled(deadline: deadline) == true,
              try commands[0].actions(deadline: deadline).contains(kAXPressAction) else { throw unavailable }
        return commands[0]
    }

    private func validateAttachmentBeforeSendMessage(
        _ attachment: MessagesReplyAttachmentDraftEvidence,
        stagedDraft: AttachmentDraftRelationships,
        request: MessagesReplySendRequest,
        openedBubbles: [RetainedReplyBubble],
        ownership: ReplyComposerOwnership,
        route: MessagesAXRoute,
        composer: ComposerSurface,
        titles: [String],
        replyDescription: String?,
        sendCommand: any MessagesAXElement,
        deadline: WorkerDeadline
    ) throws -> WorkerDeadline {
        let current = try retainedOwnedComposer(route: route, original: composer, titles: titles,
                                                replyDescription: replyDescription, composerOwnership: ownership,
                                                deadline: deadline)
        _ = try validateReplyAttachmentDraftCopy(attachment, deadline: deadline)
        let bubbles = try checkReplyTargetBubbles(request, route: route, composer: current, matching: openedBubbles, deadline: deadline)
        guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        let draft = try validateAttachmentDraftReadyForSend(in: current, route: route, copyPath: attachment.copyPath, hasThreadWitness: request.threadWitness != nil, deadline: deadline)
        guard sameOptionalIdentity(draft.marker, stagedDraft.marker), draft.identified == stagedDraft.identified,
              sameOptionalIdentity(draft.fileTranscript, stagedDraft.fileTranscript),
              draft.children.elementsEqual(stagedDraft.children, by: { $0.sameIdentity(as: $1) }),
              draft.links.elementsEqual(stagedDraft.links, by: { $0.sameIdentity(as: $1) }) else {
            throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
        }
        try validateComposerParentChains(ownership, route: route, composer: current, deadline: deadline)
        try validateOwnedComposerControls(current, deadline: deadline)
        // Finish process/window traversal BEFORE the last focus read. There is no
        // atomic AX/key-event transaction; persisted target verification is required.
        _ = try retainedWindow(route: route, deadline: deadline)
        func sameOptionalIdentity(_ lhs: (any MessagesAXElement)?, _ rhs: (any MessagesAXElement)?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case let (left?, right?): return left.sameIdentity(as: right)
            default: return false
            }
        }
        func recheckDraftElements(deadline: WorkerDeadline) throws {
            let marker = try (current.body as? any MessagesDraftMarkerReading)?.attachmentAtDraftMarker(deadline: deadline)
            guard sameOptionalIdentity(marker, draft.marker) else { throw ReplyError.replyAttachmentDraftUnverified }
            if let marker {
                try validateInlineAttachmentParent(marker, body: current.body, route: route, deadline: deadline)
                guard try marker.processIdentifier(deadline: deadline) == route.process.identity.pid,
                      let owner = try marker.window(deadline: deadline), owner.sameIdentity(as: route.window) else {
                    throw ReplyError.replyAttachmentDraftUnverified
                }
            }
            if let file = draft.file, draft.children.contains(where: { $0.sameIdentity(as: file) }) {
                guard let parent = try file.parent(deadline: deadline), parent.sameIdentity(as: current.body) else {
                    throw ReplyError.replyAttachmentDraftUnverified
                }
            }
            guard try current.body.relationshipCount(.children, limit: 16, deadline: deadline) == .available(draft.children.count),
                  try current.body.relationshipCount(.linkedElements, limit: 16, deadline: deadline) == .available(draft.links.count),
                  try current.body.children(limit: 16, deadline: deadline).elementsEqual(draft.children, by: { $0.sameIdentity(as: $1) }),
                  try current.body.linkedElements(limit: 16 - draft.children.count, deadline: deadline).elementsEqual(draft.links, by: { $0.sameIdentity(as: $1) }) else {
                throw ReplyError.replyAttachmentDraftUnverified
            }
        }
        try recheckDraftElements(deadline: deadline)
        guard try driver.messagesProcessIsFrontmost(route.process, deadline: deadline),
              let focused = try driver.focusedElement(in: route.process, deadline: deadline),
              focused.sameIdentity(as: current.body),
              try focused.processIdentifier(deadline: deadline) == route.process.identity.pid,
              let window = try focused.window(deadline: deadline), window.sameIdentity(as: route.window) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        // A local text read is still necessary: focus lookup itself may race
        // with typing. This does not walk children, links, or parent chains.
        let finalSnapshot = try current.body.bodyTextSnapshot(deadline: deadline)
        guard allowedAttachmentDraftMarkers.contains(where: { $0.utf8.elementsEqual(finalSnapshot.text.utf8) }) else {
            throw MessagesReplyComposerAXError.replyAttachmentDraftUnverified
        }
        if let file = draft.file {
            let leaf = try inspectAttachmentLeaf(file, path: attachment.copyPath, bodyLinks: draft.marker == nil ? [] : draft.links, deadline: deadline)
            guard leaf.identified == draft.identified, sameOptionalIdentity(leaf.transcript, draft.fileTranscript) else {
                throw ReplyError.replyAttachmentDraftUnverified
            }
        }
        try recheckDraftElements(deadline: deadline)
        // Messages exposes the saved thread, body and attachment through
        // separate AX reads. Finish the thread proof, then the caption and
        // attachment identity and exposed-path checks before checking the retained window, ancestry, focus and deadline.
        _ = try checkReplyTargetBubbles(request, route: route, composer: current, matching: bubbles, deadline: deadline)
        let bodyAtDispatch = try current.body.bodyTextSnapshot(deadline: deadline)
        guard bodyAtDispatch.text.utf8.elementsEqual(finalSnapshot.text.utf8) else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        try recheckDraftElements(deadline: deadline)
        guard let file = draft.file else { throw ReplyError.replyAttachmentDraftUnverified }
        try checkStoreBeforeSend(deadline)
        let leaf = try inspectAttachmentLeaf(file, path: attachment.copyPath, bodyLinks: draft.marker == nil ? [] : draft.links, deadline: deadline)
        guard leaf.identified == draft.identified, sameOptionalIdentity(leaf.transcript, draft.fileTranscript) else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        try recheckRetainedReplyBubbles(bubbles, in: current, route: route, deadline: deadline)
        // A menu lookup can outlive a draft observation. Re-resolve the
        // retained command before the short, non-renewable dispatch window.
        let currentCommand = try attachmentSendCommand(in: route.process, deadline: deadline)
        guard currentCommand.sameIdentity(as: sendCommand) else {
            throw ReplyError.replyComposerEvidenceUnavailable
        }
        // Resolving the menu can take long enough for another bubble to
        // match the same root or witness. Include siblings in this check.
        _ = try checkReplyTargetBubbles(request, route: route, composer: current, matching: bubbles, deadline: deadline)
        let pressDeadline = actionStartDeadline(deadline)
        try recheckRetainedReplyBubbles(bubbles, in: current, route: route, deadline: pressDeadline)
        let evidence = try current.body.bodyValueEvidence(deadline: pressDeadline)
        try validateReplyPlaceholder(evidence.placeholder, titles: titles, deadline: pressDeadline)
        let caption = try current.body.bodyTextSnapshot(deadline: pressDeadline)
        try checkCaption(caption, evidence)
        guard caption.text.utf8.elementsEqual(finalSnapshot.text.utf8) else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        let finalLeaf = try inspectAttachmentLeaf(file, path: attachment.copyPath,
                                                  bodyLinks: draft.marker == nil ? [] : draft.links,
                                                  batched: true, deadline: pressDeadline)
        guard finalLeaf.attribute == leaf.attribute,
              sameOptionalIdentity(finalLeaf.transcript, leaf.transcript) else {
            throw ReplyError.replyAttachmentDraftUnverified
        }
        // The bidirectional graph check has already run. Re-read the exact
        // AXParent edges and window without starting a new window traversal.
        try recheckDraftElements(deadline: pressDeadline)
        try recheckCapturedParentEdges(ownership, route: route, deadline: pressDeadline)
        _ = try clipboardFactory().emptySnapshot(deadline: pressDeadline)
        try validateFinalAppFocus(route: route, composer: current, deadline: pressDeadline, requireSystem: true)
        try checkMessagesAXDeadline(pressDeadline)
        return pressDeadline
    }

    private func recheckCapturedParentEdges(_ ownership: ReplyComposerOwnership, route: MessagesAXRoute,
                                            deadline: WorkerDeadline) throws {
        for chain in [ownership.bodyChain, ownership.replyChain] {
            for (child, parent) in zip(chain, chain.dropFirst()) {
                try checkMessagesAXDeadline(deadline)
                guard let liveParent = try child.parent(deadline: deadline), liveParent.sameIdentity(as: parent),
                      let window = try child.window(deadline: deadline), window.sameIdentity(as: route.window) else {
                    throw ReplyError.replyComposerOwnershipDrift
                }
            }
        }
    }

    private func retainedOwnedComposer(route: MessagesAXRoute, original: ComposerSurface, titles: [String],
                                       replyDescription: String?, composerOwnership: ReplyComposerOwnership? = nil,
                                       deadline: WorkerDeadline) throws -> ComposerSurface {
        guard try driver.messagesProcessIsFrontmost(route.process, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard let current = try currentOwnedComposerAllowingText(route: route, titles: titles,
                                                                replyDescription: replyDescription,
                                                                composerOwnership: composerOwnership,
                                                                deadline: deadline),
              current.transcript.sameIdentity(as: original.transcript),
              current.body.sameIdentity(as: original.body) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        return current
    }

    private func validateAppRootFocus(route: MessagesAXRoute, composer: ComposerSurface, deadline: WorkerDeadline) throws {
        let window = try retainedWindow(route: route, deadline: deadline)
        guard window.sameIdentity(as: route.window) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard let bodyWindow = try composer.body.window(deadline: deadline), bodyWindow.sameIdentity(as: route.window) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard try driver.messagesProcessIsFrontmost(route.process, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard let focused = try driver.focusedElement(in: route.process, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard try focused.processIdentifier(deadline: deadline) == route.process.identity.pid else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard let focusedWindow = try focused.window(deadline: deadline), focusedWindow.sameIdentity(as: route.window) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard focused.sameIdentity(as: composer.body) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        _ = try retainedWindow(route: route, deadline: deadline)
        guard try driver.messagesProcessIsFrontmost(route.process, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        try validateOwnedComposerControls(composer, deadline: deadline)
        try validateFinalAppFocus(route: route, composer: composer, deadline: deadline)
    }

    private func checkWindowBeforeCleanup(route: MessagesAXRoute, composer: ComposerSurface, ownership: ReplyComposerOwnership,
                                          matching bubbles: [RetainedReplyBubble], deadline: WorkerDeadline) throws {
        guard let validity = bubbles.first?.validity else { throw ReplyError.targetDrift }
        try validity.check {
            // The draft has already been traversed. Require that it still has no children
            // while checking the rest of the window for a competing panel or modal.
            // A witness can be nested below an unchanged transcript. Record the
            // edges actually traversed, including links and initially empty lists.
            var edges: [(element: any MessagesAXElement, children: [any MessagesAXElement], links: [any MessagesAXElement])] = []
            var seen = Set<String>()
            var otherBalloons: [(element: any MessagesAXElement, digest: String?)] = []
            let unsafe = try navigator.collect(from: route.window, requiringChildless: composer.body,
                                               observeEdges: { node, children, links in edges.append((node, children, links)) },
                                               deadline: deadline) { element, role, identifier in
                if !bubbles.isEmpty, role == "AXTextArea", identifier == "CKBalloonTextView" {
                    if let retained = bubbles.first(where: { $0.element.sameIdentity(as: element) }) {
                        try route.proveDescendant(element, of: composer.transcript, deadline: deadline)
                        guard try bubbleDigest(element, deadline: deadline) == retained.digest,
                              seen.insert(retained.digest).inserted else { throw ReplyError.targetDrift }
                    } else {
                        let digest = try bubbleDigest(element, deadline: deadline)
                        otherBalloons.append((element, digest))
                        if let digest, bubbles.contains(where: { $0.digest == digest }) {
                            try route.proveDescendant(element, of: route.transcript, deadline: deadline)
                        }
                    }
                }
                if role == "AXSheet" || role == "AXDialog" { return true }
                if try element.subrole(deadline: deadline) == "AXDialog" { return true }
                if role == "AXTextField" && identifier == "messageBodyField" {
                    return !element.sameIdentity(as: composer.body)
                }
                if (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView" {
                    return !element.sameIdentity(as: composer.transcript) && !element.sameIdentity(as: route.transcript)
                }
                return false
            }
            guard edges.contains(where: { $0.element.sameIdentity(as: composer.body) }) else {
                throw ReplyError.replyComposerOwnershipDrift
            }
            for chain in [ownership.bodyChain, ownership.replyChain] {
                for (child, parent) in zip(chain, chain.dropFirst()) {
                    guard let edge = edges.first(where: { $0.element.sameIdentity(as: parent) }),
                          edge.children.filter({ $0.sameIdentity(as: child) }).count == 1 else {
                        throw ReplyError.replyComposerOwnershipDrift
                    }
                }
            }
            guard try composer.body.relationshipCount(.children, limit: 1, deadline: deadline) == .available(0),
                  try composer.body.children(limit: 1, deadline: deadline).isEmpty else {
                throw ReplyError.replyComposerOwnershipDrift
            }
            for bubble in bubbles {
                guard try bubbleDigest(bubble.element, deadline: deadline) == bubble.digest else {
                    throw ReplyError.targetDrift
                }
            }
            for other in otherBalloons {
                guard try bubbleDigest(other.element, deadline: deadline) == other.digest else {
                    throw ReplyError.targetDrift
                }
            }
            for edge in edges {
                try checkMessagesAXDeadline(deadline)
                if !edge.element.sameIdentity(as: composer.body) {
                    let children = try edge.element.children(limit: maxChildren, deadline: deadline)
                    guard sameChain(children, edge.children) else { throw ReplyError.replyComposerOwnershipDrift }
                }
                let links = try edge.element.linkedElements(limit: maxChildren - edge.children.count, deadline: deadline)
                guard sameChain(links, edge.links) else { throw ReplyError.replyComposerOwnershipDrift }
            }
            guard seen.count == bubbles.count else { throw ReplyError.targetDrift }
            guard unsafe.isEmpty else { throw ReplyError.replyComposerOwnershipDrift }
        }
    }

    private func validateFinalAppFocus(route: MessagesAXRoute, composer: ComposerSurface, deadline: WorkerDeadline,
                                       requireSystem: Bool = false) throws {
        guard try driver.messagesProcessIsFrontmost(route.process, deadline: deadline),
              try !requireSystem || driver.focusedElement(deadline: deadline)?.sameIdentity(as: composer.body) == true,
              let finalFocus = try driver.focusedElement(in: route.process, deadline: deadline),
              finalFocus.sameIdentity(as: composer.body) else {
            // Keep process replacement distinct from a field losing focus.
            try navigator.checkProcess(route.process, deadline: deadline)
            throw ReplyError.replyComposerOwnershipDrift
        }
    }

    private func finalOwnedEmptyComposerForCancel(route: MessagesAXRoute, original: ComposerSurface, titles: [String],
                                                  replyDescription: String?, composerOwnership: ReplyComposerOwnership? = nil,
                                                  deadline: WorkerDeadline) throws -> ComposerSurface {
        let current = try retainedOwnedComposer(route: route, original: original, titles: titles,
                                                replyDescription: replyDescription, composerOwnership: composerOwnership, deadline: deadline)
        guard current.evidence.provenEmpty else { throw MessagesReplyComposerAXError.replyComposerPossibleDraftRemains }
        try validateOwnedComposerControls(current, deadline: deadline)
        guard try bodyHasNoLocalAttachmentEvidence(in: current.body, window: route.window, transcript: route.transcript, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
        }
        guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        let snapshot = try current.body.bodyTextSnapshot(deadline: deadline)
        guard snapshot.provenEmpty else {
            throw MessagesReplyComposerAXError.replyComposerPossibleDraftRemains
        }
        return current
    }

    private func validateTextDraftForMutation(
        _ composer: ComposerSurface,
        titles: [String],
        expectedText: String?,
        ownership: ReplyComposerOwnership,
        route: MessagesAXRoute,
        deadline: WorkerDeadline,
        mismatch: MessagesReplyComposerAXError = .replyComposerPossibleDraftRemains,
        validatePanel: () throws -> Void
    ) throws -> WorkerDeadline {
        _ = try retainedWindow(route: route, deadline: deadline)
        try validateComposerParentChains(ownership, route: route, composer: composer, deadline: deadline)
        let snapshot = try composer.body.bodyTextSnapshot(deadline: deadline)
        let matches = expectedText.map { snapshot.text.utf8.elementsEqual($0.utf8) } ?? snapshot.provenEmpty
        guard matches else { throw mismatch }
        try requireEmptyDraftRelationships(in: composer, route: route, deadline: deadline)
        try recheckCapturedParentEdges(ownership, route: route, deadline: deadline)
        let finalSnapshot = try composer.body.bodyTextSnapshot(deadline: deadline)
        guard finalSnapshot.text.utf8.elementsEqual(snapshot.text.utf8), finalSnapshot.characterCount == snapshot.characterCount else {
            throw mismatch
        }
        try requireEmptyDraftRelationships(in: composer, route: route, deadline: deadline)
        try validatePanel()
        try recheckCapturedParentEdges(ownership, route: route, deadline: deadline)
        try validateFinalAppFocus(route: route, composer: composer, deadline: deadline)
        guard let field = composer.body as? any MessagesReplyFieldReading,
              let parent = ownership.bodyChain.dropFirst().first else {
            throw ReplyError.replyComposerOwnershipDrift
        }
        let linkedTranscript = try requireEmptyDraftRelationships(in: composer, route: route, fieldReadFollows: true, deadline: deadline)
        let start = actionStartDeadline(deadline)
        let boundary = try field.replyFieldText(parent: parent, window: route.window, linkedTranscript: linkedTranscript, deadline: start)
        try validateReplyPlaceholder(boundary.placeholder, titles: titles, deadline: start)
        guard boundary.text.utf8.elementsEqual(finalSnapshot.text.utf8) else { throw mismatch }
        return start
    }

    private func verifyAfterSend(
        request: MessagesReplySendRequest,
        sentBubbles: [RetainedReplyBubble],
        bindingCheck: ((WorkerDeadline) throws -> Void)?,
        route: MessagesAXRoute,
        originalComposer: ComposerSurface,
        titles: [String],
        replyDescription: String?,
        originalDraft: NormalComposerProof,
        normalPlaceholders: [String],
        composerOwnership: ReplyComposerOwnership,
        deadline operationDeadline: WorkerDeadline,
        validateForDispatch: (WorkerDeadline) throws -> Void,
        checkTarget: (WorkerDeadline) throws -> Void
    ) throws -> MessagesReplyComposerAXOutcome {
        // One observation budget covers every AX read, including fallback
        // and recovery from a changing child count. Never renew it on drift.
        let deadline = operationDeadline.capped(millisecondsFromNow: 1_500)
        func validateRetainedPanel() throws {
            // Only witnessed checks reserve a row for dispatch. After Return a DM
            // without a witness must still prove the displayed part is unique.
            if request.threadWitness == nil { try validateForDispatch(deadline) }
            else { try checkTarget(deadline) }
        }
        do {
            var cancelCompleted = false
            do {
                return try observeAfterSend(request: request, sentBubbles: sentBubbles, route: route, originalComposer: originalComposer, titles: titles,
                    replyDescription: replyDescription, originalDraft: originalDraft, normalPlaceholders: normalPlaceholders,
                    composerOwnership: composerOwnership, deadline: deadline, cancelCompleted: &cancelCompleted, validateTarget: validateRetainedPanel)
            } catch let drift as MessagesAXRouteDrift where drift.reason == .relationshipCountChanged {
                // Messages can replace the reply panel between reading a child count and reading its children.
                // After Return, a fresh observation may prove complete restoration; it must never repeat a key or cancel.
                if let bindingCheck { try bindingCheck(deadline) } else { try checkTarget(deadline) }
                try verifyCleanup(route: route, titles: titles, replyDescription: replyDescription, originalDraft: originalDraft,
                                  normalPlaceholders: normalPlaceholders, waitForRestoredFocus: true, deadline: deadline)
                return .ack(cancelCompleted ? MessagesReplySendACKDetail.retainedEmptyCancelledVerified : MessagesReplySendACKDetail.alreadyRestoredVerified)
            }
        } catch ReplyError.deadlineExpired where !operationDeadline.expired {
            throw ReplyError.replyComposerCleanupFailed
        } catch MessagesAXNavigationError.deadlineExpired where !operationDeadline.expired {
            throw ReplyError.replyComposerCleanupFailed
        }
    }

    private func observeAfterSend(request: MessagesReplySendRequest, sentBubbles: [RetainedReplyBubble], route: MessagesAXRoute, originalComposer: ComposerSurface, titles: [String], replyDescription: String?,
                                 originalDraft: NormalComposerProof, normalPlaceholders: [String],
                                 composerOwnership: ReplyComposerOwnership, deadline: WorkerDeadline,
                                 cancelCompleted: inout Bool, validateTarget: () throws -> Void) throws -> MessagesReplyComposerAXOutcome {
        let started = readinessNow()
        let cap: UInt64 = 1_500_000_000
        var cancellationDisallowed = false
        for attempt in 0...30 {
            try checkMessagesAXDeadline(deadline)
            do {
                try verifyCleanup(route: route, titles: titles, replyDescription: replyDescription,
                                  originalDraft: originalDraft, normalPlaceholders: normalPlaceholders, waitForRestoredFocus: true, deadline: deadline,
                                  allowGroupFallback: request.threadWitness.map { $0.directChat == nil } == true) { panel in
                    // Restoration can still succeed on its own. Never cancel after
                    // observing another draft or losing the original panel.
                    guard let panel else {
                        cancellationDisallowed = true
                        return
                    }
                    if request.threadWitness.map({ $0.directChat == nil }) == true {
                        do { _ = try requireEmptyDraftRelationships(in: panel, route: route, deadline: deadline) }
                        catch { cancellationDisallowed = true }
                        if try panel.body.focused(deadline: deadline) != true { cancellationDisallowed = true }
                        do { try validateFinalAppFocus(route: route, composer: panel, deadline: deadline) }
                        catch ReplyError.replyComposerOwnershipDrift { cancellationDisallowed = true }
                    }
                    if !panel.evidence.provenEmpty ||
                        !panel.body.sameIdentity(as: originalComposer.body) ||
                        !panel.transcript.sameIdentity(as: originalComposer.transcript) {
                        cancellationDisallowed = true
                    }
                }
                return .ack(MessagesReplySendACKDetail.alreadyRestoredVerified)
            } catch MessagesReplyComposerAXError.replyComposerCleanupFailed {
            }
            let window = try retainedWindow(route: route, deadline: deadline)
            if let composer = try replyComposer(in: window, replyDescription: replyDescription, deadline: deadline) {
                guard composer.transcript.sameIdentity(as: originalComposer.transcript),
                      composer.body.sameIdentity(as: originalComposer.body) else {
                    throw MessagesReplyComposerAXError.replyComposerCleanupFailed
                }
                if !composer.evidence.provenEmpty { cancellationDisallowed = true }
                try validateOwnedComposerControls(composer, deadline: deadline)
                guard try attachmentFree(composer.body, route, deadline) else {
                    throw MessagesReplyComposerAXError.replyComposerAttachmentEvidence
                }
                guard try hasNoLocalModalEvidence(in: route.window, window: route.window, deadline: deadline) else {
                    throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
                }
                let snapshot = try composer.body.bodyTextSnapshot(deadline: deadline)
                if snapshot.provenEmpty {
                    guard !cancellationDisallowed else {
                        throw ReplyError.replyComposerPossibleDraftRemains
                    }
                    // AXCancel is separate from the empty-field read. In a DM
                    // leave the panel intact, even if it looks empty right now.
                    guard let witness = request.threadWitness, witness.directChat == nil else {
                        throw ReplyError.replyComposerCleanupFailed
                    }
                    let retained = try retainedOwnedComposer(route: route, original: originalComposer, titles: titles,
                                                            replyDescription: replyDescription, composerOwnership: composerOwnership, deadline: deadline)
                    guard retained.evidence.provenEmpty else {
                        throw ReplyError.replyComposerPossibleDraftRemains
                    }
                    guard try retained.transcript.actions(deadline: deadline).contains("AXCancel") else {
                        throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable
                    }
                    try validateTarget()
                    let bubbles = try checkReplyTargetBubbles(request, route: route, composer: composer, matching: sentBubbles, deadline: deadline)

                    let empty = try finalOwnedEmptyComposerForCancel(route: route, original: originalComposer, titles: titles,
                                                                     replyDescription: replyDescription, composerOwnership: composerOwnership, deadline: deadline)
                    if !bubbles.isEmpty {
                        guard try attachmentFree(empty.body, route, deadline) else {
                            throw ReplyError.replyComposerPossibleDraftRemains
                        }
                        try recheckRetainedReplyBubblesAndAttachmentEvidence(bubbles, in: empty, route: route, deadline: deadline)
                    }
                    let cancelBy = try validateTextDraftForMutation(empty, titles: titles, expectedText: nil, ownership: composerOwnership, route: route, deadline: deadline) {
                        try checkWindowBeforeCleanup(route: route, composer: empty, ownership: composerOwnership, matching: bubbles, deadline: deadline)
                    }
                    try confirmStore(cancelBy)
                    try validateFinalAppFocus(route: route, composer: empty, deadline: cancelBy)
                    try confirmStore(cancelBy)
                    do {
                        try empty.transcript.performAction(named: "AXCancel", latestStart: cancelBy, deadline: deadline)
                    } catch let drift as MessagesAXRouteDrift where drift.reason == .relationshipCountChanged {
                        throw ReplyError.replyComposerCleanupFailed
                    }
                    cancelCompleted = true
                    try verifyCleanup(route: route, titles: titles, replyDescription: replyDescription,
                                      originalDraft: originalDraft, normalPlaceholders: normalPlaceholders, waitForRestoredFocus: true, deadline: deadline)
                    return .ack(MessagesReplySendACKDetail.retainedEmptyCancelledVerified)
                }
            }
            // The fallback saw a nonempty or missing panel. Even if the
            // original reappears empty, only spontaneous restoration is safe.
            cancellationDisallowed = true
            guard attempt < 30 else {
                throw MessagesReplyComposerAXError.replyComposerPossibleDraftRemains
            }
            let now = readinessNow()
            guard now >= started, now - started < cap else {
                throw MessagesReplyComposerAXError.replyComposerPossibleDraftRemains
            }
            readinessPause(min(50_000_000, cap - (now - started), deadline.remainingNanoseconds))
        }
        throw cancellationDisallowed ? MessagesReplyComposerAXError.replyComposerPossibleDraftRemains : MessagesReplyComposerAXError.replyComposerCleanupFailed
    }

    private func bodyFields(in root: any MessagesAXElement, window: any MessagesAXElement, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        try navigator.collect(from: root, window: window, deadline: deadline) { _, role, identifier in
            role == "AXTextField" && identifier == "messageBodyField"
        }
    }

    private func validateOwnedComposer(_ composer: ComposerSurface, deadline: WorkerDeadline) throws {
        guard try composer.body.enabled(deadline: deadline) == true,
              try composer.body.valueSettable(deadline: deadline) == true,
              try composer.body.focused(deadline: deadline) == true else {
            throw MessagesReplyComposerAXError.replyComposerOwnershipDrift
        }
        guard composer.evidence.provenEmpty else {
            throw composer.evidence.characterCount == nil ? MessagesReplyComposerAXError.replyComposerEvidenceUnavailable : MessagesReplyComposerAXError.replyComposerNotEmpty
        }
    }

    private func recheckRetainedReplyBubblesAndAttachmentEvidence(_ bubbles: [RetainedReplyBubble], in composer: ComposerSurface,
                                                         route: MessagesAXRoute, deadline: WorkerDeadline) throws {
        guard !bubbles.isEmpty else { return }
        try recheckRetainedReplyBubbles(bubbles, in: composer, route: route, deadline: deadline)
        try requireEmptyDraftRelationships(in: composer, route: route, deadline: deadline)
    }

    @discardableResult
    private func requireEmptyDraftRelationships(in composer: ComposerSurface, route: MessagesAXRoute, fieldReadFollows: Bool = false, deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        // The full attachment traversal preceded the bubble reads. Check the draft
        // relationships without starting another traversal of the draft.
        guard case .available(let count) = try composer.body.relationshipCount(.linkedElements, limit: 1, deadline: deadline),
              (0...1).contains(count) else { throw ReplyError.replyComposerAttachmentEvidence }
        let links = try composer.body.linkedElements(limit: 1, deadline: deadline)
        guard links.count == count, links.allSatisfy({ $0.sameIdentity(as: route.transcript) }) else {
            throw ReplyError.replyComposerAttachmentEvidence
        }
        guard try composer.body.relationshipCount(.children, limit: maxChildren, deadline: deadline) == .available(0),
              try fieldReadFollows || composer.body.children(limit: 1, deadline: deadline).isEmpty else {
            throw ReplyError.replyComposerAttachmentEvidence
        }
        return links.first
    }

    private func attachmentFree(_ body: any MessagesAXElement, _ route: MessagesAXRoute, _ deadline: WorkerDeadline) throws -> Bool {
        try bodyHasNoLocalAttachmentEvidence(in: body, window: route.window, transcript: route.transcript, deadline: deadline)
    }

    private func bodyHasNoLocalAttachmentEvidence(in body: any MessagesAXElement, window: any MessagesAXElement,
                                                  transcript: (any MessagesAXElement)? = nil, deadline: WorkerDeadline) throws -> Bool {
        let children = try body.children(limit: maxChildren, deadline: deadline)
        guard children.count <= maxChildren else { throw MessagesAXNavigationError.traversalLimit }
        for child in children {
            guard let owner = try child.window(deadline: deadline), owner.sameIdentity(as: window) else {
                throw MessagesAXRouteDrift(.windowMismatch)
            }
        }
        // An unrecognized draft child may itself contain a staged attachment.
        guard children.isEmpty else { return false }
        let linked = try body.linkedElements(limit: maxChildren, deadline: deadline)
        guard !linked.isEmpty else { return true }
        guard linked.count == 1, let link = linked.first else { return false }
        guard let owner = try link.window(deadline: deadline), owner.sameIdentity(as: window) else {
            throw MessagesAXRouteDrift(.windowMismatch)
        }
        if let transcript { return link.sameIdentity(as: transcript) }
        // Pre-navigation normal composers have no retained route yet.
        let transcripts = try navigator.collect(from: window, window: window, traversalPolicy: .childrenOnly,
                                                deadline: deadline) { _, role, identifier in
            (role == "AXGroup" || role == "AXCollection") && identifier == "TranscriptCollectionView"
        }
        return transcripts.count == 1 && transcripts[0].sameIdentity(as: link)
    }

    private func hasNoLocalModalEvidence(in root: any MessagesAXElement, window: any MessagesAXElement, deadline: WorkerDeadline) throws -> Bool {
        let matches = try navigator.collect(from: root, window: window, deadline: deadline) { element, role, _ in
            if role == "AXSheet" || role == "AXDialog" { return true }
            return try element.subrole(deadline: deadline) == "AXDialog"
        }
        return matches.isEmpty
    }

    private func verifyCleanup(route: MessagesAXRoute, titles: [String], replyDescription: String?, originalDraft: NormalComposerProof,
                               normalPlaceholders: [String], waitForRestoredFocus: Bool = false, deadline: WorkerDeadline,
                               allowGroupFallback: Bool = false, observePanel: (ComposerSurface?) throws -> Void = { _ in }) throws {
        let started = readinessNow()
        let cap: UInt64 = 1_500_000_000
        var waitingForFocus = false
        for attempt in 0...30 {
            try checkMessagesAXDeadline(deadline)
            let window = try retainedWindow(route: route, deadline: deadline)
            let panel = try replyComposer(in: window, replyDescription: replyDescription, deadline: deadline)
            try observePanel(panel)
            // Preserve time for the fresh store check and a single guarded
            // cancellation. The caller retains any earlier veto.
            if allowGroupFallback, panel?.evidence.provenEmpty == true {
                let now = readinessNow()
                if attempt >= 2 || now < started || now - started >= 100_000_000 {
                    throw MessagesReplyComposerAXError.replyComposerCleanupFailed
                }
            }
            if panel == nil, try restoredMainTranscriptIsPresent(in: window, route: route, deadline: deadline) {
                let fields = try bodyFields(in: window, window: window, deadline: deadline)
                guard fields.count == 1, let body = fields.first else { throw ReplyError.replyComposerAmbiguous }
                guard body.sameIdentity(as: originalDraft.body) else { throw ReplyError.replyComposerOriginalDraftDrift }
                if try !waitForRestoredFocus || restoredFocus(body, route.process, deadline) {
                    let fresh = try cleanNormalComposerProof(body: body, in: window, normalPlaceholders: normalPlaceholders, deadline: deadline)
                    guard fresh.evidence == originalDraft.evidence else { throw ReplyError.replyComposerOriginalDraftDrift }
                    if try !waitForRestoredFocus || restoredFocus(body, route.process, deadline) { return }
                }
                // Restoration started. Observe only, even if an overlay reappears.
                waitingForFocus = true
            } else if waitingForFocus {
                throw ReplyError.replyComposerOwnershipDrift
            }
            let now = readinessNow()
            guard attempt < 30, now >= started, now - started < cap else {
                throw waitingForFocus ? MessagesReplyComposerAXError.replyComposerOwnershipDrift : .replyComposerCleanupFailed
            }
            // Leave room for the checked group fallback in the same budget.
            let pause: UInt64 = waitForRestoredFocus && panel != nil ? 25_000_000 : 50_000_000
            readinessPause(min(pause, cap - (now - started), deadline.remainingNanoseconds))
        }
        throw MessagesReplyComposerAXError.replyComposerCleanupFailed
    }
}
