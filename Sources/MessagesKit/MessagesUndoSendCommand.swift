import ArgumentParser
import AppleKit
import Foundation

struct MessagesUndoSend: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "undo-send",
        abstract: "Inspect a message part or undo a recent, own, single-part text iMessage.",
        discussion: """
        Specify the exact conversation, message and native part. Use --dry-run to check stored eligibility only.
        Use --execute within two minutes on unedited plain text at part 0. Requires English Messages, Accessibility,
        one main window and no draft. Leave Messages untouched during the operation. The separate window and
        visible text cannot prove message identity. A UI change can retract the wrong message. Check the saved
        result and automation status on failure. Never retry an uncertain action.
        """
    )

    @OptionGroup var global: GlobalOptions
    @OptionGroup var args: MessagesUndoSendArguments

    struct Output: Encodable {
        let chat_rowid: Int64
        let message_rowid: Int64
        let native_part: Int
        let part_kind: String
        let stored_eligible = true
        let execution_available: Bool
        let operation_id: UUID?
        let verification: String?
        let executed: Bool
        let dry_run: Bool

        let sandboxActive: Bool

        private enum CodingKeys: String, CodingKey {
            case chat_rowid, message_rowid, native_part, part_kind
            case stored_eligible, dry_run, executed, execution_available, operation_id, verification
        }
    }

    func inspect(dependencies: MessagesCommandDependencies, databasePath: String,
                 now: () -> Date = Date.init) throws -> Output {
        guard global.dryRun else {
            throw AppleError.validation(
                "Pass --dry-run to inspect stored eligibility or --execute to attempt Undo Send."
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
            execution_available: (try? MessagesUndoSendRestrictions.check(snapshot)) != nil,
            operation_id: nil, verification: nil, executed: false, dry_run: true,
            sandboxActive: gate.sandboxActive
        )
    }

    func run() throws {
        try run(dependencies: .live, databasePath: ChatDB.defaultPath())
    }

    func run(dependencies: MessagesCommandDependencies, databasePath: String,
             now: @escaping () -> Date = Date.init) throws {
        try runGuarded(tool: tool) {
            if global.execute && !global.dryRun {
                let result = try execute(dependencies: dependencies, databasePath: databasePath, now: now)
                try emitWrite(global, result, sandboxActive: result.sandboxActive) { result.verification ?? "" }
                return
            }
            let result = try inspect(
                dependencies: dependencies, databasePath: databasePath, now: now
            )
            try emitWrite(global, result, sandboxActive: result.sandboxActive) {
                """
                [dry-run] Chat \(result.chat_rowid), message \(result.message_rowid), native part \(result.native_part) (\(result.part_kind)).
                Stored eligibility satisfied. \(result.execution_available ? "UI verification still required." : "Execution unavailable.") No action performed.
                """
            }
        }
    }
}
