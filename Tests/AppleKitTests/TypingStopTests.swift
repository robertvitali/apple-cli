import Darwin
import Foundation
import Testing
import TestSupport
@testable import AppleKit

@Suite("Typing stop control")
struct TypingStopTests {
    private typealias Journal = AppleAutomationJournal
    private let scratch = ScratchDirs("typing-stop")

    private func request(_ type: Journal.PendingOperation.OperationType = .typing) throws -> Journal.OperationRequest {
        let conversation = try Journal.targetDigest(forOpaqueIdentifier: "example-conversation")
        let session = try Journal.targetDigest(forOpaqueIdentifier: "example-session")
        return .init(operationType: type, conversationDigest: conversation, messageDigest: session,
                     partDigest: nil, minimumEvidence: .init(targetHash: session, targetLength: 15))
    }

    private func withOperation(_ type: Journal.PendingOperation.OperationType = .typing,
                               _ body: (String, Journal.JournalLease, UUID, Journal.TargetDigest, Journal.TargetDigest) throws -> Void) throws {
        let root = try scratch.directory().appendingPathComponent("journal").path
        let operation = try request(type)
        let session = try #require(operation.messageDigest)
        try Journal.withLockedJournal(root: root, deadline: .millisecondsFromNow(1_000)) { lease in
            try body(root, lease, lease.begin(operation), operation.conversationDigest, session)
        }
    }

    @Test func discoveryDoesNotCreateState() throws {
        let root = try scratch.directory().appendingPathComponent("journal").path
        let operation = try request()
        let session = try #require(operation.messageDigest)
        #expect(try Journal.typingOperation(root: root, conversation: operation.conversationDigest, session: session) == nil)
        #expect(!FileManager.default.fileExists(atPath: root))
        try #require(mkdir(root, 0o700) == 0)
        #expect(try Journal.typingOperation(root: root, conversation: operation.conversationDigest, session: session) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root).isEmpty)
        let alias = root + ".link"
        try #require(symlink(root, alias) == 0)
        #expect(throws: Journal.Error.self) {
            try Journal.typingOperation(root: alias, conversation: operation.conversationDigest, session: session)
        }
    }

    @Test func exactStopPreservesJournal() throws {
        try withOperation { root, lease, id, conversation, session in
            let token = try Journal.TypingStopToken(root: root, operationID: id)
            let other = try Journal.targetDigest(forOpaqueIdentifier: "other")
            let stateURL = URL(fileURLWithPath: root).appendingPathComponent(Journal.stateFileName)
            let original = try Data(contentsOf: stateURL)
            let names = try FileManager.default.contentsOfDirectory(atPath: root).sorted()
            #expect(try Journal.typingOperation(root: root, conversation: conversation, session: session) == id)
            #expect(try Journal.typingOperation(root: root, conversation: conversation, session: other) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root).sorted() == names)
            for (target, workerSession, operationID) in [(other, session, id), (conversation, other, id), (conversation, session, UUID())] {
                #expect(throws: Journal.Error.self) {
                    try Journal.requestTypingStop(root: root, conversation: target, session: workerSession, operationID: operationID)
                }
            }
            #expect(throws: Journal.Error.self) { try Journal.TypingStopToken(root: root, operationID: id) }
            #expect(try !token.stopped())
            try Journal.requestTypingStop(root: root, conversation: conversation, session: session, operationID: id)
            #expect(try token.stopped())
            try token.retire()
            #expect(try Data(contentsOf: stateURL) == original)
            #expect(try lease.loadSnapshot().pending?.operationID == id)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root).sorted() == [Journal.stateFileName, Journal.lockFileName].sorted())
        }
    }

    @Test(arguments: ["symlink", "file", "mode", "replacement", "nonempty"])
    func rejectsUnsafeToken(kind: String) throws {
        try withOperation { root, _, id, conversation, session in
            let token = try Journal.TypingStopToken(root: root, operationID: id)
            let path = root + "/.typing-stop." + id.uuidString
            let retained = path + ".retained"
            try #require(rename(path, retained) == 0)
            switch kind {
            case "symlink": try #require(symlink(retained, path) == 0)
            case "file": try Data().write(to: URL(fileURLWithPath: path))
            case "mode": try #require(mkdir(path, 0o755) == 0 && chmod(path, 0o755) == 0)
            default:
                try #require(mkdir(path, 0o700) == 0)
                if kind == "nonempty" { try Data().write(to: URL(fileURLWithPath: path + "/synthetic")) }
            }
            #expect(throws: Journal.Error.self) { try token.stopped() }
            #expect(throws: Journal.Error.self) { try token.retire() }
            #expect(throws: Journal.Error.self) {
                try Journal.requestTypingStop(root: root, conversation: conversation, session: session, operationID: id)
            }
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func staleStopCannotAffectNextOperation() throws {
        try withOperation { root, lease, id, conversation, session in
            let stale = try Journal.TypingStopToken(root: root, operationID: id)
            try lease.recordNoDeliveryBeforeHandoff(operationID: id)
            let nextID = try lease.begin(request())
            let next = try Journal.TypingStopToken(root: root, operationID: nextID)
            #expect(throws: Journal.Error.self) {
                try Journal.requestTypingStop(root: root, conversation: conversation, session: session, operationID: id)
            }
            #expect(try !stale.stopped())
            try stale.retire()
            #expect(try !next.stopped())
            try next.retire()
            #expect(try next.stopped())
        }
    }

    @Test func nonTypingPendingCannotBeStopped() throws {
        try withOperation(.reactionSet) { root, _, id, conversation, session in
            let active = try Journal.typingOperation(root: root, conversation: conversation, session: session)
            #expect(active == nil)
            #expect(throws: Journal.Error.self) {
                try Journal.requestTypingStop(root: root, conversation: conversation, session: session, operationID: id)
            }
        }
    }
}
