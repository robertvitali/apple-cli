import Testing
@testable import MessagesKit

struct MessagesActivityIndicatorsTests {
    private typealias Indicators = MessagesActivityIndicators
    private let labels = Indicators.Labels(
        windowTitle: "Alice", generic: "Typing", unknownSender: "Someone is typing",
        named: "%@ is typing", quiet: "%@ has notifications silenced", button: "Notify Anyway")

    private func candidate(_ text: String, role: String = "AXGroup", row: Int = 0,
                           direct: Bool = true, identifier: String? = nil,
                           actions: [String] = []) -> Indicators.Candidate {
        .init(row: row, directRow: direct, role: role,
              identifier: identifier, actions: actions, text: text)
    }

    @Test func exactTypingDescriptions() {
        for text in ["Typing", "Someone is typing", "Alice is typing"] {
            #expect(Indicators.classify([candidate(text)], labels: labels).typing == "typing_label")
        }
        for text in ["Typing now", "Bob is typing", "typing"] {
            #expect(Indicators.classify([candidate(text)], labels: labels) == .unknown)
        }
    }

    @Test func ordinaryMessageAndAmbiguousTyping() {
        let label = candidate("Typing")
        #expect(Indicators.classify([candidate("Typing", identifier: "message-balloon")], labels: labels) == .unknown)
        #expect(Indicators.classify([candidate("Typing", actions: ["AXPress"])], labels: labels) == .unknown)
        #expect(Indicators.classify([candidate("Typing", direct: false)], labels: labels) == .unknown)
        #expect(Indicators.classify([label, candidate("Typing", row: 1)], labels: labels) == .unknown)
    }

    @Test func focusRequiresDistinctEvidence() {
        let quiet = candidate("Alice has notifications silenced", role: "AXStaticText", direct: false)
        let button = candidate("Notify Anyway", role: "AXButton", row: 1, direct: false, actions: ["AXPress"])
        #expect(Indicators.classify([quiet], labels: labels) == .unknown)
        #expect(Indicators.classify([button], labels: labels).focus == "notify_anyway_available")
        #expect(Indicators.classify([quiet, button], labels: labels).focus == "notifications_silenced")
        #expect(Indicators.classify([quiet, button, button], labels: labels) == .unknown)
        let sameRow = candidate("Notify Anyway", role: "AXButton", direct: false, actions: ["AXPress"])
        #expect(Indicators.classify([quiet, sameRow], labels: labels) == .unknown)
        #expect(Indicators.classify([candidate("Notify Anyway", role: "AXButton", direct: false)], labels: labels) == .unknown)
    }

    @Test func unsupportedResourcesAndAbsentIndicators() {
        #expect(Indicators.classify([], labels: labels) == .unknown)
        #expect(Indicators.classify([candidate("Typing")], labels: .init()) == .unknown)
        for template in ["%1$@ is typing", "%@ and %@ are typing", "%@"] {
            let unsupported = Indicators.Labels(windowTitle: "Alice", named: template)
            #expect(Indicators.classify([candidate("Alice is typing")], labels: unsupported) == .unknown)
        }
    }
}
