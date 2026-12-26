import ArgumentParser
import Foundation
import SQLite3
import Testing
@testable import AppleKit
@testable import MessagesKit

@Suite struct MessagesEditCommandTests {
    private var now: Date { Date(timeIntervalSince1970: 800_000_002 + MessageTime.appleUnixOffset) }
    private func fixture(original: String = "apple-cli-test original",
                         encoding: ChatFixture.UTF16Encoding? = nil) throws -> ChatFixture {
        let fx = try ChatFixture(utf16Encoding: encoding)
        let body = NSMutableAttributedString(string: original)
        body.addAttribute(NSAttributedString.Key("__kIMMessagePartAttributeName"), value: NSNumber(value: 0),
                          range: NSRange(location: 0, length: body.length))
        try fx.insertMessage(rowid: 60, guid: "synthetic-edit", attributedBody: NSArchiver.archivedData(withRootObject: body),
            chatRowid: 3, date: 800_000_000_000_000_000)
        let summary = try PropertyListSerialization.data(fromPropertyList: [String: String](), format: .binary, options: 0)
        let hex = summary.map { String(format: "%02x", $0) }.joined()
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER;
            ALTER TABLE message ADD COLUMN date_edited INTEGER;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET is_from_me=1,is_sent=1,date_edited=0,date_retracted=0,message_summary_info=X'\(hex)' WHERE ROWID=60;
            """)
        return fx
    }
    private func command(_ extra: [String] = [], replacement: String = "apple-cli-test replacement") throws -> MessagesEdit {
        try MessagesEdit.parse(["--chat-rowid", "3", "--message-rowid", "60", "--part-index", "0", "--replacement-text", replacement] + extra)
    }
    private var gate: MessagesWriteGuard.Gate { .init(willExecute: false, sandboxActive: false, allowedRecipients: []) }

    @Test func registeredCommandKeepsTextOutputFlagDistinct() throws {
        let parsed = try MessagesCommand.parseAsRoot(["edit", "--chat-rowid", "3", "--message-rowid", "60",
            "--part-index", "0", "--replacement-text", "synthetic replacement", "--dry-run", "--text"])
        let command = try #require(parsed as? MessagesEdit)
        #expect(command.text == "synthetic replacement")
    }

    @Test func oversizedOriginalRefusesBeforeWorkerHandoff() throws {
        for original in [String(repeating: "a", count: 4097), String(repeating: "é", count: 2049)] {
            let fx = try fixture(original: original)
            #expect(throws: (any Error).self) {
                try command().resolve(databasePath: fx.path, gate: gate, now: now)
            }
            let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { _ in
                Issue.record("oversized original reached worker handoff")
                return .childRefusedOrFailed("synthetic-refusal")
            })
            let result = try run(fx, flags: ["--experimental-ui-handoff"], dependencies: deps)
            #expect(result.0["ok"] as? Bool == false)
            let error = try #require(result.0["error"] as? [String: Any])
            #expect((error["message"] as? String)?.contains("4,096-byte") == true)
        }
    }

    @Test func previewResolvesExactPartAndReplacement() throws {
        let fx = try fixture()
        let value = try command().resolve(databasePath: fx.path, gate: gate, now: now)
        #expect(value.snapshot.partText == "apple-cli-test original")
        #expect(value.request.replacement == "apple-cli-test replacement")
        #expect(value.request.messageRowid == 60)
    }

    @Test func refusesAmbiguityExpiryAndUnauthorizedSandboxEdits() throws {
        let fx = try fixture()
        #expect(throws: (any Error).self) {
            try command(["--message-guid", "synthetic-edit"]).resolve(databasePath: fx.path, gate: gate, now: now)
        }
        #expect(throws: (any Error).self) {
            try command().resolve(databasePath: fx.path, gate: gate, now: now.addingTimeInterval(900))
        }
        let allowed = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550100"])
        _ = try command().resolve(databasePath: fx.path, gate: allowed, now: now)
        #expect(throws: (any Error).self) {
            try command(replacement: "removed label").resolve(databasePath: fx.path, gate: allowed, now: now)
        }
        let denied = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550109"])
        #expect(throws: (any Error).self) {
            try command().resolve(databasePath: fx.path, gate: denied, now: now)
        }
    }

    @Test(arguments: [
        ("\u{0085}+12125550100", "+12125550100"),
        ("+12125550100", "+12125550100\n"),
        ("user\u{0080}@example.com", "user\u{0080}@example.com")
    ])
    func sandboxRefusesControlCharactersInEitherRecipient(_ participant: String, _ allowed: String) throws {
        let fx = try fixture()
        let hex = participant.utf8.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE handle SET id=CAST(X'\(hex)' AS TEXT) WHERE ROWID=1")
        let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { _ in
            Issue.record("unauthorized sandbox edit reached the worker")
            return .childRefusedOrFailed("unexpected")
        }, allowedRecipients: [allowed])
        for mode in ["--dry-run", "--execute"] {
            let (output, code) = try run(fx, flags: [mode, "--test-mode", "--experimental-ui-handoff"], dependencies: deps)
            #expect(code == AppleExit.permissionDenied)
            let error = output["error"] as? [String: Any]
            #expect(error?["type"] as? String == AppleErrorType.safetyViolation)
            #expect(error?["sandbox"] as? Bool == true)
        }
    }

    private func run(_ fx: ChatFixture, flags: [String], dependencies: MessagesCommandDependencies) throws -> ([String: Any], Int32?) {
        let stdout = MemoryOutputSink(), stderr = MemoryOutputSink()
        var code: Int32?
        do {
            try Output.withStreams(CLIStreams(stdout: stdout, stderr: stderr)) {
                try command(flags).run(dependencies: dependencies, databasePath: fx.path, now: { now })
            }
        } catch let exit as ExitCode { code = exit.rawValue }
        return (try #require(JSONSerialization.jsonObject(with: stdout.data) as? [String: Any]), code)
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func editFailuresPreserveExitAndEnvelopeBeforeWorkerHandoff(encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try fixture(encoding: encoding)
        let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { _ in
            Issue.record("unverified edit reached the worker")
            throw WorkerProtocolError.malformedFrame
        })
        let selectors = [["--chat-rowid", "3", "--message-rowid", "60"],
                         ["--chat-guid", "iMessage;-;+12125550100", "--message-guid", "synthetic-edit"]]

        func verify(_ expectedCode: Int32, _ type: String, _ message: String,
                    cancelled: Bool = false) throws {
            for selector in selectors {
                for mode in ["--dry-run", "--execute"] {
                    let parsed = try MessagesCommand.parseAsRoot(["edit"] + selector + ["--part-index", "0",
                        "--replacement-text", "apple-cli-test replacement", "--experimental-ui-handoff", mode])
                    let edit = try #require(parsed as? MessagesEdit)
                    let stdout = MemoryOutputSink()
                    var exitCode: Int32?
                    do {
                        try Output.withStreams(CLIStreams(stdout: stdout, stderr: MemoryOutputSink())) {
                            try edit.run(dependencies: deps, databasePath: fx.path, now: { now },
                                         isCancelled: { cancelled })
                        }
                    } catch let exit as ExitCode { exitCode = exit.rawValue }
                    #expect(exitCode == expectedCode)
                    let result = try #require(JSONSerialization.jsonObject(with: stdout.data) as? [String: Any])
                    let error = try #require(result["error"] as? [String: Any])
                    #expect(result["ok"] as? Bool == false)
                    #expect(error["type"] as? String == type)
                    #expect(error["message"] as? String == message)
                }
            }
        }

        let limitMessage = "edit target could not be read and verified within its limits"
        try verify(AppleExit.upstream, AppleErrorType.upstream, limitMessage, cancelled: true)
        try fx.exec("INSERT INTO message(ROWID,guid) VALUES(61,CAST('synthetic-edit' AS BLOB))")
        try verify(AppleExit.usage, AppleErrorType.validation, "edit target must identify a valid own sent native text part")
        try fx.exec("DELETE FROM message WHERE ROWID=61")
        let malformed = encoding == .littleEndian ? "00D8" : "D800"
        try fx.exec("UPDATE handle SET id=CAST(X'\(malformed)' AS TEXT) WHERE ROWID=1")
        try verify(AppleExit.upstream, AppleErrorType.upstream, limitMessage)
        try fx.exec("DELETE FROM message WHERE ROWID=60")
        try verify(AppleExit.notFound, AppleErrorType.notFound, "edit target was not found")
    }

    @Test func dryRunPreviewsWithoutWorkerAndExecutionRequiresOptIn() throws {
        let fx = try fixture()
        let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { _ in
            Issue.record("dry run or missing opt-in launched worker")
            throw WorkerProtocolError.malformedFrame
        })
        let preview = try run(fx, flags: ["--dry-run", "--execute"], dependencies: deps)
        #expect(preview.1 == nil)
        #expect(preview.0["ok"] as? Bool == true)
        let data = try #require(preview.0["data"] as? [String: Any])
        #expect(data["dry_run"] as? Bool == true)
        #expect(data["previous_text"] as? String == "apple-cli-test original")
        #expect(data["replacement_text"] as? String == "apple-cli-test replacement")
        let refused = try run(fx, flags: [], dependencies: deps)
        #expect(refused.1 != nil)
        #expect(refused.0["ok"] as? Bool == false)
    }

    @Test func workerAcknowledgementAloneDoesNotProvePersistedEdit() throws {
        let fx = try fixture()
        let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            for detail in [nil, "edit-persisted-verified"] as [String?] {
                let id = UUID()
                let response = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id, category: .ack, detail: detail, editCompletionEvidence: WorkerEditCompletionEvidence("1|r|0|i70r00"))
                #expect(try action.verify(resolved, response, context) == nil)
            }
            return .verificationFailed
        })
        let result = try run(fx, flags: ["--experimental-ui-handoff"], dependencies: deps)
        #expect(result.1 != nil)
        #expect(result.0["ok"] as? Bool == false)
    }

    @Test(arguments: [false, true])
    func unverifiedEditReportsBoundedWorkerEvidenceAndRecovery(_ classified: Bool) throws {
        let fx = try fixture()
        let evidence = try #require(WorkerEditCompletionEvidence("1|n|0|",
            fieldObservation: classified ? .balloonTextArea : nil))
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .failed,
            detail: "edit-unverified:completion-field-role-changed:target-drift", editCompletionEvidence: evidence)
        let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { _ in .childRefusedOrFailed(response.failureReason) })
        let result = try run(fx, flags: ["--experimental-ui-handoff"], dependencies: deps)
        #expect(result.1 != nil && result.0["ok"] as? Bool == false)
        let error = try #require(result.0["error"] as? [String: Any])
        let message = try #require(error["message"] as? String)
        let field = classified ? "; edit-field=balloon-text-area" : ""
        #expect(message.hasSuffix("Detail: edit-unverified:completion-field-role-changed:target-drift; edit-completion=1|n|0|" + field))
        #expect(message.contains("may have occurred") && message.contains("automation status") && message.contains("recover before retrying"))
    }

    @Test func uncertainChildAndProtocolFailuresExplainRecovery() throws {
        let fx = try fixture()
        let outcomes: [WorkerObservedOutcome] = [
            .childRefusedOrFailed("edit-unverified"),
            .protocolViolation("synthetic-protocol-failure")
        ]
        for outcome in outcomes {
            let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { _ in outcome })
            let result = try run(fx, flags: ["--experimental-ui-handoff"], dependencies: deps)
            #expect(result.1 != nil)
            #expect(result.0["ok"] as? Bool == false)
            let error = try #require(result.0["error"] as? [String: Any])
            let message = try #require(error["message"] as? String)
            #expect(message.contains("may have occurred"))
            #expect(message.contains("automation status"))
            #expect(message.contains("recover before retrying"))
            #expect(message.contains("Detail:"))
        }
    }

    @Test(arguments: [false, true], [nil, .littleEndian, .bigEndian] as [ChatFixture.UTF16Encoding?])
    func verifiedPersistedTransitionProducesExecutedResult(_ includeTrace: Bool, encoding: ChatFixture.UTF16Encoding?) throws {
        let fx = try fixture(encoding: encoding), path = fx.path
        let deps = MessagesCommandDependencies.fixture(launchObservedWorker: { action in
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            #expect(try action.preflight(resolved, context) == .requiresMutation)
            try persistSyntheticEdit(path: path)
            let id = UUID()
            let response = WorkerResponse(schemaVersion: 1, operationID: id, nonce: id,
                category: .ack, detail: "edit-persisted-verified",
                editCompletionEvidence: includeTrace ? WorkerEditCompletionEvidence("1|r|0|i70r00") : nil)
            let cancelled = WorkerObservedContext(deadline: action.deadline, isCancelled: { true })
            #expect(try action.verify(resolved, response, cancelled) == nil)
            let expired = WorkerObservedContext(deadline: .millisecondsFromNow(0), isCancelled: { false })
            #expect(try action.verify(resolved, response, expired) == nil)
            let verification = try #require(try action.verify(resolved, response, context))
            return .observedState(operationID: id, verification: verification)
        })
        let result = try run(fx, flags: [includeTrace ? "--execute" : "--experimental-ui-handoff"], dependencies: deps)
        #expect(result.1 == nil)
        #expect(result.0["ok"] as? Bool == true)
        let data = try #require(result.0["data"] as? [String: Any])
        #expect(data["executed"] as? Bool == true)
        #expect(data["dry_run"] as? Bool == false)
        #expect(data["operation_id"] as? String != nil)
        let verification = try #require(data["verification"] as? String)
        #expect(verification.contains("Completion trace: 1|r|0|i70r00") == includeTrace)
    }

}


private func persistSyntheticEdit(path: String) throws {
    let old = "apple-cli-test original", new = "apple-cli-test replacement"
    let events: [[String: Any]] = [old, new].map {
        ["d": 800_000_001, "t": NSArchiver.archivedData(withRootObject: NSAttributedString(string: $0))]
    }
    let summary: [String: Any] = ["ep": [0], "otr": ["0": ["lo": 0, "le": old.utf16.count]], "ec": ["0": events]]
    let summaryBytes = try PropertyListSerialization.data(fromPropertyList: summary, format: .binary, options: 0)
    let body = NSMutableAttributedString(string: new)
    body.addAttribute(NSAttributedString.Key("__kIMMessagePartAttributeName"), value: NSNumber(value: 0),
        range: NSRange(location: 0, length: body.length))
    let bodyBytes = NSArchiver.archivedData(withRootObject: body)
    func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    var database: OpaquePointer?
    let opened = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
    defer { sqlite3_close(database) }
    try #require(opened == SQLITE_OK)
    let sql = "UPDATE message SET attributedBody=X'\(hex(bodyBytes))', date_edited=800000001, message_summary_info=X'\(hex(summaryBytes))' WHERE ROWID=60"
    try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
}
