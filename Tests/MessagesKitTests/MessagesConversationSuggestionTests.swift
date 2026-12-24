import Testing
@testable import MessagesKit

struct MessagesConversationSuggestionTests {
    private let phone = "+12125550100"
    // A short, synthetic non-NANP identifier exercises international parsing only.
    private let international = "+99901"

    @Test(arguments: [
        "Alice Example, +12125550100, mobile, iMessage",
        "Alice Example, \u{200E}(212) 555-0100, mobile, iMessage",
        "Alice Example, (212) 555-0100, mobile, iMessage",
        "Alice O'Example-Smith, +12125550100, mobile, iMessage",
    ])
    func matchesIndividualSuggestion(_ description: String) {
        #expect(ConversationSuggestion.matches(description, phone: phone))
    }

    @Test func matchesInternationalSuggestion() {
        #expect(ConversationSuggestion.matches(
            "Alice Example, \(international), mobile, iMessage",
            phone: international
        ))
    }

    @Test(arguments: [
        "Alice Example, +12125550101, mobile, iMessage",
        "Alice Example, +1212555010, mobile, iMessage",
        "Alice Example, +121255501001, mobile, iMessage",
        "Alice Example, (212) 555-0101, mobile, iMessage",
        "Alice Example, 555-0100, mobile, iMessage",
        "Alice Example, alice@example.com, mobile, iMessage",
        "Alice Example, Bob Example",
        "Alice Example, Bob Example, +12125550100, mobile, iMessage",
        "Alice Example & Bob Example, +12125550100, mobile, iMessage",
        "Alice Example, +12125550100, mobile, SMS",
        "Alice Example, +12125550100, mobile, RCS",
        "Alice Example, +12125550100, mobile, Unknown",
        "Alice Example, +12125550100, mobile",
        "Alice Example, +12125550100, iMessage",
        "Alice Example, +12125550100, mobile, iMessage, extra",
        "Alice Example, +12125550100, mobile, iMessage ",
        "Alice Example, +12125550100, mobile, imessage",
        "Alice Example,  +12125550100, mobile, iMessage",
        "Alice Example, +12125550100, \u{200E}mobile, iMessage",
        "Alice Example, \u{200F}(212) 555-0100, mobile, iMessage",
        "Alice Example, \u{200E}\u{200E}(212) 555-0100, mobile, iMessage",
        "Alice Example, (212) 555-\u{200E}0100, mobile, iMessage",
        "Alice Example, +1212555010\u{FF10}, mobile, iMessage",
        "Alice\u{200B} Example, +12125550100, mobile, iMessage",
        "Alice\nExample, +12125550100, mobile, iMessage",
        ", +12125550100, mobile, iMessage",
        String(repeating: "A", count: 513)
            + ", +12125550100, mobile, iMessage",
    ])
    func rejectsInvalidSuggestion(_ description: String) {
        #expect(!ConversationSuggestion.matches(description, phone: phone))
    }

    @Test func rejectsNationalFormForInternationalNumber() {
        #expect(!ConversationSuggestion.matches(
            "Alice Example, (212) 555-0100, mobile, iMessage",
            phone: international
        ))
    }

    @Test func rejectsNoncanonicalExpectedPhone() {
        #expect(!ConversationSuggestion.matches(
            "Alice Example, (212) 555-0100, mobile, iMessage",
            phone: "+1 (212) 555-0100"
        ))
    }

    @Test func parsesSelectedTokens() throws {
        #expect(try ConversationSuggestion.tokenPhone(
            "Alice Example, +12125550100"
        ) == phone)

        #expect(try ConversationSuggestion.tokenPhone(
            "Alice Example, \(international)"
        ) == international)
    }

    @Test(arguments: [
        "Alice Example",
        ", +12125550100",
        "Alice Example,  +12125550100",
        "Alice Example, +12125550100 ",
        "Alice Example, +12125550100, mobile",
        "Alice Example, +12125550100, +12125550101",
        "Alice Example, Bob Example, +12125550100",
        "Alice Example & Bob Example, +12125550100",
        "Alice Example, alice@example.com",
        "Alice Example, (212) 555-0100",
        "Alice Example, +1 (212) 555-0100",
        "Alice Example, +12125550100 ext. 1",
        "Alice Example, +1",
        "Alice Example, \u{200E}+12125550100",
        "Alice Example, +1212555010\u{FF10}",
        "Alice Example, +12125550100\n",
        "Alice\u{200B} Example, +12125550100",
        String(repeating: "A", count: 513) + ", +12125550100",
    ])
    func rejectsInvalidToken(_ description: String) {
        do {
            _ = try ConversationSuggestion.tokenPhone(description)
            Issue.record("Expected targetDrift for invalid token")
        } catch MessagesAXNavigationError.targetDrift {
        } catch {
            Issue.record("Unexpected navigation error")
        }
    }
}
