import AppleKit
import ArgumentParser
import Foundation

/// Discovery is read-only. A caller retains the selected GUID and checks the roster again before use.
struct ResolveGroup: ParsableCommand {
    static let guidance = """
    Prefer a saved chat GUID. Otherwise match the whole name (case-insensitive) or full roster.

    Repeat --contact for full names or nicknames. Choose among phone numbers or iMessage emails with --handle.

    Names and rosters can repeat. Ask the operator to choose among matches, newest first. Recheck the saved GUID and full roster. Require data.status to be "matched". Stop on drift or ambiguity.

    Agents must leave live group tests to the operator. Eligible messages reply send calls send automatically.
    """
    static let configuration = CommandConfiguration(
        commandName: "resolve-group",
        abstract: "Identify an iMessage group by saved GUID, group name, or participant roster.",
        discussion: guidance
    )

    @OptionGroup var global: GlobalOptions
    @Option(help: "Saved conversation GUID to check.") var chatGuid: String?
    @Option(help: "Whole group display name, case-insensitive. Narrow matches with the full roster.") var groupName: String?
    @Option(help: "Whole Contacts name or nickname, case-insensitive. Repeat for each participant looked up in Contacts.") var contact: [String] = []
    @Option(help: "Exact participant phone number or iMessage email. Together, --handle and --contact must cover the full roster.") var handle: [String] = []

    struct ContactChoice: Encodable {
        let name: String
        let handles: [String]
    }
    struct Result: Encodable {
        let status: String
        let guidance: String
        let contacts: [ContactChoice]
        let candidates: [ChatDB.GroupCandidate]
    }

    func run() throws { try run(dependencies: .live) }

    func run(dependencies: MessagesCommandDependencies) throws {
        try runGuarded(tool: tool) {
            guard chatGuid != nil || groupName != nil || !contact.isEmpty || !handle.isEmpty else {
                throw AppleError.validation("pass --chat-guid, --group-name, or the full roster with --contact, --handle, or both")
            }
            guard chatGuid == nil || groupName == nil else {
                throw AppleError.validation("use --chat-guid without --group-name so a rename cannot change the destination")
            }
            if let chatGuid { _ = try validateOpaqueGUID(chatGuid, name: "chat-guid") }
            guard contact.count + handle.count <= 32 else { throw AppleError.validation("supply at most 32 participants") }
            for name in contact + [groupName].compactMap({ $0 }) {
                _ = try validateOpaqueGUID(name, name: "name")
                guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw AppleError.validation("empty name") }
            }
            guard handle.allSatisfy({ Send.isAllowlisted($0, among: [$0]) }) else {
                throw AppleError.validation("supply a phone number or email for each --handle")
            }
            let book = contact.isEmpty ? AddressBook() : dependencies.loadAddressBook()
            let lookup = contact.map { name in
                ContactChoice(name: name, handles: book.contacts.keys.filter { address in
                    [book.contacts[address], book.details[address]?.nickname].compactMap { $0 }.contains {
                        !$0.isEmpty && $0.caseInsensitiveCompare(name) == .orderedSame
                    }
                }.sorted())
            }
            let result: Result
            if lookup.contains(where: { $0.handles.isEmpty }) {
                result = Result(status: "contact_unresolved", guidance: "Check Contacts access or spelling, or supply the exact phone number or email with --handle.", contacts: lookup, candidates: [])
            } else if lookup.contains(where: { $0.handles.count > 1 }) {
                result = Result(status: "choose_address", guidance: "Replace each ambiguous --contact with the intended --handle and repeat the lookup.", contacts: lookup, candidates: [])
            } else {
                let handles = handle + lookup.flatMap(\.handles)
                guard handles.indices.allSatisfy({ i in !Send.isAllowlisted(handles[i], among: Array(handles.prefix(i))) }) else {
                    throw AppleError.validation("each participant must resolve to a different handle")
                }
                result = try dependencies.withReplyDatabase(book: book, deadline: .millisecondsFromNow(5_000)) { db in
                    let matches = try db.groupCandidates(guid: chatGuid, name: groupName, handles: handles)
                    var missingGUID = false
                    for candidate in matches {
                        if try !db.hasExactGroupAddress(candidate) { missingGUID = true }
                    }
                    if missingGUID {
                        return Result(status: "missing_guid", guidance: "A candidate has no usable chat GUID and cannot be selected for sending.", contacts: lookup, candidates: matches)
                    }
                    if matches.count == 1 {
                        return Result(status: "matched", guidance: "Keep this chat_guid and the participants listed in JSON output. Recheck both before sending to an exact thread.", contacts: lookup, candidates: matches)
                    }
                    if matches.isEmpty {
                        return Result(status: "no_match", guidance: "Stop. Verify the exact name or full roster. If a saved group's members changed, ask the user to select the destination again.", contacts: lookup, candidates: [])
                    }
                    return Result(status: "choose_chat", guidance: "Ask which group to use. Use last_activity only when the user chooses by recency. Repeat the lookup with the chosen chat GUID and its full roster. Before sending, verify that `status` is `matched`.", contacts: lookup, candidates: matches)
                }
            }
            try emit(global, result) {
                let records = [result.guidance] + result.contacts.map { "\($0.name): \($0.handles.joined(separator: ", "))" }
                    + result.candidates.map { "\($0.chat_guid ?? "(missing GUID)")  \($0.display_name ?? "(unnamed)")  \($0.last_activity.map { ISO8601DateFormatter().string(from: $0) } ?? "(no activity)")  \($0.participants.joined(separator: ", "))" }
                return records.map { record in
                    record.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: "\n    ")
                }.joined(separator: "\n")
            }
        }
    }
}
