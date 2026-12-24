enum ConversationSuggestion {
    static func matches(_ description: String, phone: String) -> Bool {
        guard canonicalPhone(phone) != nil,
              let fields = fields(description, count: 4),
              fields[2].elementsEqual("mobile".utf8),
              fields[3].elementsEqual("iMessage".utf8) else {
            return false
        }

        if fields[1].elementsEqual(phone.utf8) {
            return true
        }

        // Accept the observed national format only for a complete NANP number.
        guard phone.hasPrefix("+1"), phone.utf8.count == 12 else {
            return false
        }

        let digits = phone.dropFirst(2)
        let national = "(\(digits.prefix(3))) \(digits.dropFirst(3).prefix(3))-\(digits.suffix(4))"

        return fields[1].elementsEqual(national.utf8)
            || fields[1].elementsEqual(("\u{200E}" + national).utf8)
    }

    static func tokenPhone(_ description: String) throws -> String {
        guard let fields = fields(description, count: 2),
              let phone = canonicalPhone(String(decoding: fields[1], as: UTF8.self)) else {
            throw MessagesAXNavigationError.targetDrift
        }
        return phone
    }

    private static func canonicalPhone(_ raw: String) -> String? {
        guard let address = try? MessagesConversationAddress.parse(raw),
              address.kind == .phone,
              address.canonical == raw else {
            return nil
        }
        return address.canonical
    }

    private static func fields(
        _ description: String,
        count: Int
    ) -> [ArraySlice<UInt8>]? {
        let bytes = Array(description.utf8.prefix(513))
        guard bytes.count <= 512 else { return nil }

        // Parse literal ASCII delimiters without Unicode normalization.
        let parts = bytes.split(separator: 44, omittingEmptySubsequences: false)
        guard parts.count == count,
              isName(parts[0]),
              parts.dropFirst().allSatisfy({ $0.first == 32 }) else {
            return nil
        }

        return [parts[0]] + parts.dropFirst().map { $0.dropFirst() }
    }

    private static func isName(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard let first = bytes.first, let last = bytes.last,
              first != 32, last != 32,
              bytes.contains(where: isLetter) else {
            return false
        }

        return bytes.allSatisfy { byte in
            isLetter(byte) || byte == 32 || byte == 39
                || byte == 45 || byte == 46
        }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }
}
