import ArgumentParser
import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite struct MessagesUndoSendArgumentsTests {
    private let gate = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: false, allowedRecipients: [])
    private let valid = ["--chat-rowid", "3", "--message-rowid", "60", "--part-index", "0"]

    private func error(_ arguments: [String], cancelled: Bool = false) throws -> AppleError {
        let parsed = try MessagesUndoSendArguments.parse(arguments)
        do {
            _ = try parsed.resolve(databasePath: "/synthetic-private-path/no-database",
                gate: gate, isCancelled: { cancelled })
            Issue.record("unexpectedly resolved absent database")
            throw CancellationError()
        } catch let error as AppleError { return error }
    }

    @Test(arguments: [
        [],
        ["--message-rowid", "60", "--part-index", "0"],
        ["--chat-rowid", "3", "--part-index", "0"],
        ["--chat-rowid", "3", "--message-rowid", "60"],
        ["--chat-rowid", "3", "--chat-guid", "synthetic-chat", "--message-rowid", "60", "--part-index", "0"],
        ["--chat-rowid", "3", "--message-rowid", "60", "--message-guid", "synthetic-message", "--part-index", "0"],
        ["--chat-rowid", "0", "--message-rowid", "60", "--part-index", "0"],
        ["--chat-rowid", "3", "--message-rowid=-1", "--part-index", "0"],
        ["--chat-rowid", "3", "--message-rowid", "60", "--part-index=-1"],
        ["--chat-rowid", "3", "--message-rowid", "60", "--part-index", "2147483648"]
    ]) func invalidSelectorsFailBeforeDatabase(_ args: [String]) throws {
        let value = try error(args)
        #expect(value.exitCode == 64)
        #expect(!value.message.contains("synthetic-private-path"))
    }

    @Test(arguments: ["", "synthetic\nmessage", String(repeating: "é", count: 257)])
    func invalidGUIDsFailBeforeDatabase(_ guid: String) throws {
        let value = try error(["--chat-rowid", "3", "--message-guid", guid, "--part-index", "0"])
        #expect(value.exitCode == 64)
        #expect(!value.message.contains(guid) || guid.isEmpty)
    }

    @Test func cancellationHasFixedPublicMessage() throws {
        let value = try error(valid, cancelled: true)
        #expect(value.message == "Undo Send preview was cancelled")
    }

    @Test func databaseErrorDoesNotDisclosePath() throws {
        let value = try error(valid)
        #expect(value.message == "Undo Send target could not be read and verified within its limits")
        #expect(value.sandbox == nil)
    }

    @Test func parsesBothExactGUIDSelectorsWithoutNormalization() throws {
        let value = try MessagesUndoSendArguments.parse(["--chat-guid", "synthetic-é",
            "--message-guid", "synthetic-e\u{301}", "--part-index", "2147483647"])
        #expect(value.chatGuid?.utf8.elementsEqual("synthetic-é".utf8) == true)
        #expect(value.messageGuid?.utf8.elementsEqual("synthetic-e\u{301}".utf8) == true)
        #expect(value.partIndex == Int(Int32.max))
    }
}
