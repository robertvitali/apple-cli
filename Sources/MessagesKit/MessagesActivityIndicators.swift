import Foundation
import AppleKit

enum MessagesActivityIndicators {
    struct Result: Equatable, Sendable {
        let typing: String
        let focus: String

        static let unknown = Result(typing: "unknown", focus: "unknown")
    }

    struct Labels {
        let typing: Set<String>
        let quiet: String?
        let button: String?

        init(windowTitle: String? = nil, generic: String? = nil,
             unknownSender: String? = nil, named: String? = nil,
             quiet: String? = nil, button: String? = nil) {
            func literal(_ value: String?) -> String? {
                guard let value, !value.isEmpty, !value.contains("%") else { return nil }
                return value
            }

            func render(_ template: String?) -> String? {
                guard let template, let windowTitle, !windowTitle.isEmpty else { return nil }
                let parts = template.components(separatedBy: "%@")
                guard parts.count == 2,
                      !parts.contains(where: { $0.contains("%") }),
                      parts.contains(where: { !$0.isEmpty }) else { return nil }
                return parts[0] + windowTitle + parts[1]
            }

            typing = Set([literal(generic), literal(unknownSender), render(named)].compactMap { $0 })
            self.quiet = render(quiet)
            self.button = literal(button)
        }
    }

    struct Candidate {
        let row: Int
        let directRow: Bool
        let role: String
        let identifier: String?
        let actions: [String]
        let text: String?
    }

    private static let rowRoles: Set<String> = ["AXGroup", "AXCell", "AXRow"]

    static func classify(_ candidates: [Candidate], labels: Labels) -> Result {
        let typing = candidates.filter {
            $0.directRow && rowRoles.contains($0.role) &&
            ($0.identifier ?? "").isEmpty && $0.actions.isEmpty &&
            $0.text.map { labels.typing.contains($0) } == true
        }
        let quiet = candidates.filter {
            !$0.directRow && $0.role == "AXStaticText" && $0.actions.isEmpty &&
            labels.quiet != nil && $0.text == labels.quiet
        }
        let buttons = candidates.filter {
            !$0.directRow && $0.role == "AXButton" && $0.actions.contains("AXPress") &&
            labels.button != nil && $0.text == labels.button
        }

        var focus = "unknown"
        if buttons.count == 1 {
            if quiet.isEmpty {
                focus = "notify_anyway_available"
            } else if quiet.count == 1 && quiet[0].row != buttons[0].row {
                focus = "notifications_silenced"
            }
        }
        return Result(typing: typing.count == 1 ? "typing_label" : "unknown", focus: focus)
    }

    private static func localizedBundle(_ path: String) -> Bundle? {
        guard let bundle = Bundle(path: path), let resources = bundle.resourceURL,
              let preferred = Locale.preferredLanguages.first else { return nil }

        let locale = Locale(identifier: preferred)
        var identifiers = [Locale.canonicalLanguageIdentifier(from: preferred)]
        // Language-only resources cover regional variants of that language.
        if let language = locale.language.languageCode?.identifier {
            if let script = locale.language.script?.identifier {
                identifiers.append(language + "-" + script)
            } else {
                identifiers.append(language)
            }
        }

        for identifier in identifiers {
            if let localization = bundle.localizations.first(where: {
                Locale.canonicalLanguageIdentifier(from: $0) == identifier
            }) {
                return Bundle(url: resources.appendingPathComponent("\(localization).lproj"))
            }
        }
        return nil
    }

    private static func localized(_ key: String, table: String, bundle: Bundle?) -> String? {
        guard let value = bundle?.localizedString(forKey: key, value: nil, table: table),
              !value.isEmpty, value != key else { return nil }
        return value
    }

    static func liveLabels(window: any MessagesAXElement, deadline: WorkerDeadline) throws -> Labels {
        try checkMessagesAXDeadline(deadline)
        let accessibility = localizedBundle(
            "/System/iOSSupport/System/Library/AccessibilityBundles/ChatKitFramework.axbundle")
        let chatKit = localizedBundle(
            "/System/iOSSupport/System/Library/PrivateFrameworks/ChatKit.framework")
        return Labels(
            windowTitle: try window.axTitle(deadline: deadline),
            generic: localized("contact.typing.message", table: "Accessibility", bundle: accessibility),
            unknownSender: localized("typing.message.bubble.text.unknown.sender", table: "Accessibility", bundle: accessibility),
            named: localized("contact.typing.message.with.name", table: "Accessibility", bundle: accessibility),
            quiet: localized("UNAVAILABILITY_INDICATOR_TITLE_FORMAT", table: "ChatKit", bundle: chatKit),
            button: localized("NOTIFY_ANYWAY_BUTTON_TITLE", table: "ChatKit", bundle: chatKit))
    }

    static func inspect(transcript: any MessagesAXElement, window: any MessagesAXElement, process: MessagesAXProcess,
                        deadline: WorkerDeadline) throws -> Result {
        let labels = try liveLabels(window: window, deadline: deadline)
        func prove(_ element: any MessagesAXElement, parent: any MessagesAXElement) throws {
            guard try element.parent(deadline: deadline)?.sameIdentity(as: parent) == true,
                  try element.window(deadline: deadline)?.sameIdentity(as: window) == true else {
                throw MessagesAXNavigationError.targetDrift
            }
        }

        // Inspect only the final ten entries of one bounded physical child snapshot.
        let rows = try transcript.children(limit: 256, deadline: deadline)
        var candidates: [Candidate] = []
        for (index, row) in rows.suffix(10).enumerated() {
            try checkMessagesAXDeadline(deadline)
            guard rows.filter({ $0.sameIdentity(as: row) }).count == 1 else {
                throw MessagesAXNavigationError.targetDrift
            }
            try prove(row, parent: transcript)
            let role = try row.role(deadline: deadline)
            guard rowRoles.contains(role),
                  (try row.identifier(deadline: deadline) ?? "").isEmpty,
                  try row.actions(deadline: deadline).isEmpty else { continue }

            let children = try row.children(limit: 256, deadline: deadline)
            guard let first = children.first else {
                guard try MessagesTypingAX.displayed(row, in: process, deadline: deadline) else { continue }
                candidates.append(Candidate(row: index, directRow: true, role: role,
                    identifier: nil, actions: [], text: try row.axDescription(deadline: deadline)))
                continue
            }

            guard children.filter({ $0.sameIdentity(as: first) }).count == 1 else {
                throw MessagesAXNavigationError.targetDrift
            }
            try prove(first, parent: row)
            let childRole = try first.role(deadline: deadline)
            let text: String?
            switch childRole {
            case "AXStaticText": text = try first.axDescription(deadline: deadline) ?? first.axValue(deadline: deadline)
            case "AXButton": text = try first.axDescription(deadline: deadline) ?? first.axTitle(deadline: deadline)
            default: continue
            }
            guard try MessagesTypingAX.displayed(first, in: process, deadline: deadline) else { continue }
            candidates.append(Candidate(row: index, directRow: false, role: childRole,
                identifier: nil, actions: try first.actions(deadline: deadline), text: text))
        }
        try checkMessagesAXDeadline(deadline)
        let final = try transcript.children(limit: 256, deadline: deadline)
        guard rows.count == final.count, zip(rows, final).allSatisfy({ $0.sameIdentity(as: $1) }) else {
            throw MessagesAXNavigationError.targetDrift
        }
        return classify(candidates, labels: labels)
    }
}
