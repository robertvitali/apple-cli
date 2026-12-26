import ArgumentParser
import AppleKit
import Foundation

struct MessagesUndoSend: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "undo-send",
        abstract: "Inspect one message part with --dry-run. Undo Send execution is unavailable.",
        discussion: "Requires --dry-run and exact conversation, message, and native part selectors. Undo Send execution is unavailable."
    )

    @OptionGroup var global: GlobalOptions
    @OptionGroup var args: MessagesUndoSendArguments

    struct Output: Encodable {
        let chat_rowid: Int64
        let message_rowid: Int64
        let native_part: Int
        let part_kind: String
        let stored_eligible = true
        let dry_run = true
        let executed = false
        let execution_available = false

        fileprivate let sandboxActive: Bool

        private enum CodingKeys: String, CodingKey {
            case chat_rowid, message_rowid, native_part, part_kind
            case stored_eligible, dry_run, executed, execution_available
        }
    }

    func inspect(dependencies: MessagesCommandDependencies, databasePath: String,
                 now: () -> Date = Date.init) throws -> Output {
        guard global.dryRun else {
            throw AppleError.validation(
                "Undo Send execution is unavailable. Pass --dry-run to inspect stored eligibility."
            )
        }

        let gate = try dependencies.resolveGate(global)
        let snapshot = try args.resolve(databasePath: databasePath, gate: gate, now: now)
        let identity = snapshot.part.observation.identity

        return Output(
            chat_rowid: identity.chatRowid,
            message_rowid: identity.messageRowid,
            native_part: snapshot.part.selectedPart.index,
            part_kind: snapshot.selectedAttachment == nil ? "text" : "attachment",
            sandboxActive: gate.sandboxActive
        )
    }

    func run() throws {
        try run(dependencies: .live, databasePath: ChatDB.defaultPath())
    }

    func run(dependencies: MessagesCommandDependencies, databasePath: String,
             now: () -> Date = Date.init) throws {
        try runGuarded(tool: tool) {
            let result = try inspect(
                dependencies: dependencies, databasePath: databasePath, now: now
            )
            try emitWrite(global, result, sandboxActive: result.sandboxActive) {
                """
                [dry-run] Chat \(result.chat_rowid), message \(result.message_rowid), native part \(result.native_part) (\(result.part_kind)).
                Stored eligibility satisfied. Execution unavailable. No action performed.
                """
            }
        }
    }
}
