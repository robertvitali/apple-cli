import AppleKit
import ArgumentParser
import Foundation

struct ReplyRead: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read",
        abstract: "Read one native reply thread by conversation, root message GUID and part."
    )
    @OptionGroup var global: GlobalOptions
    @Option(name: .long, help: "Exact conversation GUID.") var chatGuid: String
    @Option(name: .long, help: "Exact thread-root message GUID.") var rootGuid: String
    @Option(name: .long, help: "Native part index of the thread root (0–2147483647).") var partIndex: Int
    @Option(name: .long, help: "Return replies with local ROWIDs after this nonnegative value (default 0).") var afterRowid: Int64 = 0
    @Option(name: .long, help: "Maximum replies to return (1–100).") var limit: Int = 50

    func run() throws { try run(dependencies: .live) }

    func run(dependencies: MessagesCommandDependencies) throws {
        try runGuarded(tool: tool) {
            try ChatDB.validateThreadReadBounds(part: partIndex, after: afterRowid, limit: limit)
            let page = try dependencies.withReplyDatabase(book: AddressBook(), deadline: .millisecondsFromNow(5_000)) { db in
                try db.readReplyThread(chatGUID: chatGuid, rootGUID: rootGuid, part: partIndex, after: afterRowid, limit: limit)
            }
            try emit(global, page) {
                func describe(_ message: ThreadReadMessage) -> String {
                    let files = message.attachment_guids.map { "[attachment \($0)]" }
                    let joined = (message.join_only_attachment_guids ?? []).map { "[attachment join only \($0)]" }
                    let fields = [message.message_guid, message.body ?? "[body unavailable]"] + files + joined
                    var line = ""
                    for (index, field) in fields.enumerated() {
                        if index > 0 { line += "  " }
                        for character in field {
                            if character.isNewline { line += "\n    " }
                            else { line.append(character) }
                        }
                    }
                    return line
                }
                var lines = ["Root (part \(page.root_part))  " + describe(page.root)]
                for reply in page.replies { lines.append("Reply " + describe(reply)) }
                if let next = page.next_after_rowid { lines.append("Continue with --after-rowid \(next)") }
                return lines.joined(separator: "\n")
            }
        }
    }
}

struct ThreadReadMessage: Encodable {
    let message_rowid: Int64
    let message_guid: String
    let is_from_me: Bool
    let body: String?
    let attachment_guids: [String]
    let join_only_attachment_guids: [String]?
}

struct ThreadReadPage: Encodable {
    let chat_guid: String
    let root_part: Int
    let root: ThreadReadMessage
    let replies: [ThreadReadMessage]
    let next_after_rowid: Int64?
}
