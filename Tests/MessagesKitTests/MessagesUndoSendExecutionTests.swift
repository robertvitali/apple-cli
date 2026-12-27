import ArgumentParser
import Foundation
import SQLite3
import Testing
@testable import AppleKit
@testable import MessagesKit

@Suite struct MessagesUndoSendExecutionTests {
    private let sent: Int64 = 800_000_000_000_000_000
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_010)
    private let text = "apple-cli-test this is a test please ignore"

    private func archive(_ text: String, part: Int = 0) -> Data {
        let body = NSMutableAttributedString(string: text)
        body.addAttribute(.init("__kIMMessagePartAttributeName"),
                          value: NSNumber(value: part),
                          range: NSRange(location: 0, length: body.length))
        return NSArchiver.archivedData(withRootObject: body)
    }

    private func fixture(body: String? = nil, part: Int = 0) throws -> ChatFixture {
        let fx = try ChatFixture()
        try fx.insertMessage(rowid: 60, guid: "synthetic-undo",
            attributedBody: archive(body ?? text, part: part),
            chatRowid: 3, date: sent, cacheHasAttachments: false)
        try fx.insertMessage(rowid: 61, guid: "synthetic-neighbor",
            attributedBody: archive("another synthetic message"),
            chatRowid: 1, date: sent - 1_000_000_000)
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1;
            ALTER TABLE message ADD COLUMN date_edited INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET date=799000000000000000+ROWID WHERE ROWID NOT IN (60,61);
            UPDATE message SET is_from_me=1,text=NULL,error=0,schedule_type=0,
                schedule_state=0,subject=NULL WHERE ROWID IN (60,61);
            """)
        return fx
    }

    private func withoutSendDependencies(
        _ dependencies: MessagesCommandDependencies
    ) -> MessagesCommandDependencies {
        var deps = dependencies
        deps.performSend = { _ in
            Issue.record("Undo Send invoked the send dependency")
            throw WorkerProtocolError.malformedFrame
        }
        deps.captureReplyCleanState = { _, _ in
            Issue.record("Undo Send invoked composer automation")
            throw WorkerProtocolError.malformedFrame
        }
        return deps
    }

    private func prohibitedAutomation(
        allowedRecipients: [String] = ["+12125550100"]
    ) -> MessagesCommandDependencies {
        var deps = withoutSendDependencies(.fixture(launchObservedWorker: { _ in
            Issue.record("Unapproved Undo Send reached worker handoff")
            return .verificationFailed
        }, allowedRecipients: allowedRecipients))
        deps.messagesAutomationStateRoot = {
            Issue.record("Unapproved Undo Send accessed automation state")
            throw WorkerProtocolError.malformedFrame
        }
        return deps
    }

    private func run(
        _ fx: ChatFixture, flags: [String], part: Int = 0,
        includeChat: Bool = true, dependencies: MessagesCommandDependencies
    ) throws -> (envelope: [String: Any], code: Int32?) {
        let selectors = includeChat ? ["--chat-rowid", "3"] : []
        let parsed = try MessagesCommand.parseAsRoot(
            ["undo-send", "--message-rowid", "60", "--part-index", String(part)]
                + selectors + flags)
        let command = try #require(parsed as? MessagesUndoSend)
        let stdout = MemoryOutputSink()
        var code: Int32?
        do {
            try Output.withStreams(CLIStreams(stdout: stdout, stderr: MemoryOutputSink())) {
                try command.run(dependencies: dependencies, databasePath: fx.path, now: { now })
            }
        } catch let exit as ExitCode {
            code = exit.rawValue
        }
        return (try #require(JSONSerialization.jsonObject(with: stdout.data) as? [String: Any]), code)
    }

    private func expectRefusal(
        _ fx: ChatFixture, flags: [String] = ["--execute"], part: Int = 0,
        includeChat: Bool = true, dependencies: MessagesCommandDependencies,
        code: Int32 = AppleExit.usage, type: String = AppleErrorType.validation,
        reason: String
    ) throws {
        let url = URL(fileURLWithPath: fx.path)
        let before = try Data(contentsOf: url)
        let result = try run(fx, flags: flags, part: part,
                             includeChat: includeChat, dependencies: dependencies)
        #expect(result.code == code)
        #expect(result.envelope["ok"] as? Bool == false)
        let error = try #require(result.envelope["error"] as? [String: Any])
        #expect(error["type"] as? String == type)
        #expect((error["message"] as? String)?.contains(reason) == true)
        if type == AppleErrorType.safetyViolation {
            #expect(error["sandbox"] as? Bool == true)
        }
        #expect(try Data(contentsOf: url) == before)
    }

    private final class LaunchCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.withLock { count += 1 }
        }

        var value: Int {
            lock.withLock { count }
        }
    }

    enum Evidence: CaseIterable, Sendable {
        case verified, unchanged, missingMarker, failedResponse, wrongDetail, neighborDrift
    }

    @Test(arguments: Evidence.allCases)
    func executionRequiresPositiveAcknowledgementAndIndependentSavedEvidence(
        evidence: Evidence
    ) throws {
        let fx = try fixture()
        let path = fx.path
        let marker: [String: Any] = [
            "rp": [0],
            "otr": ["0": ["lo": 0, "le": text.utf16.count]]
        ]
        let bytes = try PropertyListSerialization.data(
            fromPropertyList: marker, format: .binary, options: 0)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let summary = evidence == .missingMarker ? "NULL" : "X'\(hex)'"
        let retraction = """
            UPDATE message SET text=NULL,attributedBody=NULL,
                date_edited=\(sent + 1),message_summary_info=\(summary)
            WHERE ROWID=60
            """

        let operationID = UUID()
        let launches = LaunchCount()
        let deps = withoutSendDependencies(.fixture(launchObservedWorker: { action in
            launches.increment()
            let resolved = try action.resolve()
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })

            #expect(resolved.command.name == "messages.undo-send")
            let request = try MessagesUndoSendRequest.decode(resolved.command.payload)
            #expect(request.chatRowID == 3)
            #expect(request.messageRowID == 60)
            #expect(request.partIndex == 0)
            #expect(try action.preflight(resolved, context) == .requiresMutation)

            if evidence != .unchanged {
                try executeSyntheticSQL(path: path, sql: retraction)
            }
            if evidence == .neighborDrift {
                try executeSyntheticSQL(path: path,
                    sql: "UPDATE message SET date_edited=date+1 WHERE ROWID=61")
            }

            let response = WorkerResponse(
                schemaVersion: 1, operationID: operationID, nonce: operationID,
                category: evidence == .failedResponse ? .failed : .ack,
                detail: evidence == .wrongDetail ? "synthetic-ack" : "undo-send-persisted-verified")

            let cancelled = WorkerObservedContext(deadline: action.deadline, isCancelled: { true })
            #expect(try action.verify(resolved, response, cancelled) == nil)
            let expired = WorkerObservedContext(deadline: .millisecondsFromNow(0), isCancelled: { false })
            #expect(try action.verify(resolved, response, expired) == nil)

            if let verification = try action.verify(resolved, response, context) {
                return .observedState(operationID: operationID, verification: verification)
            }
            return .verificationFailed
        }))

        let result = try run(fx, flags: ["--execute"], dependencies: deps)
        #expect(launches.value == 1)

        if evidence == .verified {
            #expect(result.code == nil)
            #expect(result.envelope["ok"] as? Bool == true)
            let data = try #require(result.envelope["data"] as? [String: Any])
            #expect(data["chat_rowid"] as? Int64 == 3)
            #expect(data["message_rowid"] as? Int64 == 60)
            #expect(data["native_part"] as? Int == 0)
            #expect(data["part_kind"] as? String == "text")
            #expect(data["executed"] as? Bool == true)
            #expect(data["dry_run"] as? Bool == false)
            #expect(data["execution_available"] as? Bool == true)
            #expect(data["operation_id"] as? String == operationID.uuidString)
            #expect((data["verification"] as? String)?.contains("saved retraction") == true)
        } else {
            #expect(result.code == AppleExit.upstream)
            #expect(result.envelope["ok"] as? Bool == false)
            let error = try #require(result.envelope["error"] as? [String: Any])
            let message = try #require(error["message"] as? String)
            #expect(message.contains("may have occurred"))
            #expect(message.contains("automation status"))
            #expect(message.contains("Do not retry"))
        }
    }

    @Test func requestDecoderRejectsNoncanonicalAndInvalidBindings() throws {
        let fx = try fixture()
        let snapshot = try MessagesUndoSendPreview.read(
            databasePath: fx.path, chat: .rowid(3), message: .rowid(60),
            partIndex: 0,
            gate: .init(willExecute: true, sandboxActive: false, allowedRecipients: []),
            deadline: .millisecondsFromNow(5000), now: { now })
        let neighbors = try MessagesUndoSendNeighbors.digest(
            databasePath: fx.path, baseline: snapshot,
            deadline: .millisecondsFromNow(5000), isCancelled: { false })
        let request = try MessagesUndoSendRequest(snapshot, neighbors: neighbors)
        let encoded = try request.encoded()
        let canonical = String(decoding: encoded, as: UTF8.self)

        let decoded = try MessagesUndoSendRequest.decode(encoded)
        #expect(try decoded.matches(snapshot))
        #expect(try decoded.encoded() == encoded)

        let invalid = [
            canonical + " ",
            String(canonical.dropLast()) + ",\"unknown\":true}",
            String(canonical.dropLast()) + ",\"version\":1}",
            canonical.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
            canonical.replacingOccurrences(of: "\"chatRowID\":3", with: "\"chatRowID\":0"),
            canonical.replacingOccurrences(of: "\"messageRowID\":60", with: "\"messageRowID\":-1"),
            canonical.replacingOccurrences(of: "\"partIndex\":0", with: "\"partIndex\":1"),
            canonical.replacingOccurrences(
                of: "\"baselineDigest\":\"\(request.baselineDigest.base64EncodedString())\"",
                with: "\"baselineDigest\":\"AA==\""),
            canonical.replacingOccurrences(
                of: "\"neighbors\":\"\(neighbors.base64EncodedString())\"", with: "\"neighbors\":\"\"")
        ]
        for value in invalid {
            #expect(value != canonical)
            #expect(throws: (any Error).self) {
                try MessagesUndoSendRequest.decode(Data(value.utf8))
            }
        }
        #expect(throws: (any Error).self) {
            try MessagesUndoSendRequest.decode(nil)
        }
        #expect(throws: (any Error).self) {
            try MessagesUndoSendRequest.decode(Data(repeating: 0x20, count: 513))
        }
    }

    @Test(arguments: [
        ("is_from_me=0", "own sent"),
        ("is_sent=0", "own sent"),
        ("error=1", "unconfirmed send state"),
        ("service='SMS'", "requires iMessage"),
        ("schedule_type=2,schedule_state=2", "schedule"),
        ("schedule_type=1", "single unedited plain text"),
        ("subject='synthetic subject'", "single unedited plain text"),
        ("date_edited=800000000000000001", "ineligible"),
        ("date=799999880000000000", "expired")
    ])
    func ineligibleMessagesNeverReachAutomation(update: String, reason: String) throws {
        let fx = try fixture()
        try fx.exec("UPDATE message SET \(update) WHERE ROWID=60")
        try expectRefusal(fx, dependencies: prohibitedAutomation(), reason: reason)
    }

    @Test(arguments: [
        ("   ", 0),
        (String(repeating: "a", count: 2049), 0),
        ("synthetic nonzero part", 1)
    ])
    func unsupportedNativeTextNeverReachesAutomation(body: String, part: Int) throws {
        let fx = try fixture(body: body, part: part)
        try expectRefusal(fx, part: part, dependencies: prohibitedAutomation(),
                          reason: "single unedited plain text")
    }

    @Test(arguments: MessagesUndoSendStage.allCases)
    func commandReportsOnlyKnownWorkerStages(stage: MessagesUndoSendStage) throws {
        let fx = try fixture()
        let deps = withoutSendDependencies(.fixture(launchObservedWorker: { _ in
            .childRefusedOrFailed(stage.rawValue)
        }))
        let result = try run(fx, flags: ["--execute"], dependencies: deps)
        let error = try #require(result.envelope["error"] as? [String: Any])
        let message = try #require(error["message"] as? String)
        #expect(message.contains(stage.rawValue))
        #expect(message.contains("automation status"))
        #expect(message.contains("may have occurred") == [.dispatch, .cleanup, .persistence].contains(stage))
    }

    @Test func pristineMetadataIsBoundButHistoryIsRejected() throws {
        let fx = try fixture()
        func withSummary(_ fields: [String: Any]) throws -> MessagesUndoSendTargetSnapshot.Snapshot {
            let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
            let hex = data.map { String(format: "%02x", $0) }.joined()
            try fx.exec("UPDATE message SET message_summary_info=X'\(hex)' WHERE ROWID=60")
            return try MessagesUndoSendPreview.read(databasePath: fx.path, chat: .rowid(3),
                message: .rowid(60), partIndex: 0,
                gate: .init(willExecute: true, sandboxActive: false, allowedRecipients: []),
                deadline: .millisecondsFromNow(5000), now: { now })
        }
        let first = try withSummary(["synthetic": 1])
        let request = try MessagesUndoSendRequest(first, neighbors: Data(repeating: 1, count: 32))
        #expect(try !request.matches(withSummary(["synthetic": 2])))
        let history = try withSummary(["ep": [Int]()])
        #expect(throws: AppleError.self) { try MessagesUndoSendRestrictions.check(history) }
    }

    @Test func contradictoryNeighborRefusesBeforeHandoff() throws {
        let fx = try fixture()
        try fx.exec("UPDATE message SET text='\(text)' WHERE ROWID=61")
        try expectRefusal(fx, dependencies: prohibitedAutomation(), code: AppleExit.upstream,
                          type: AppleErrorType.upstream, reason: "unique recent text")
    }

    @Test func duplicateRecentTextAcrossConversationsRefusesBeforeAutomation() throws {
        let fx = try fixture()
        try fx.exec("""
            UPDATE message SET attributedBody=(SELECT attributedBody FROM message WHERE ROWID=60)
            WHERE ROWID=61
            """)
        try expectRefusal(fx, dependencies: prohibitedAutomation(), reason: "matching text")
    }

    @Test func executionRequiresExplicitPermissionAndConversationSelector() throws {
        let fx = try fixture()
        let deps = prohibitedAutomation()
        try expectRefusal(fx, flags: [], dependencies: deps, reason: "--dry-run")
        try expectRefusal(fx, includeChat: false, dependencies: deps, reason: "--chat-rowid")

        var disabled = deps
        disabled.resolveGate = { _ in
            .init(willExecute: false, sandboxActive: false, allowedRecipients: [])
        }
        try expectRefusal(fx, dependencies: disabled, reason: "Execution disabled")

        let before = try Data(contentsOf: URL(fileURLWithPath: fx.path))
        for flags in [["--dry-run", "--execute"], ["--execute", "--dry-run"]] {
            let result = try run(fx, flags: flags, dependencies: deps)
            #expect(result.code == nil)
            #expect(result.envelope["ok"] as? Bool == true)
            let data = try #require(result.envelope["data"] as? [String: Any])
            #expect(data["dry_run"] as? Bool == true)
            #expect(data["executed"] as? Bool == false)
            #expect(data["execution_available"] as? Bool == true)
            #expect(data["operation_id"] == nil)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: fx.path)) == before)
    }

    @Test func sandboxRefusesUnauthorizedRecipientGroupAndUnlabeledMessage() throws {
        let fx = try fixture()
        let flags = ["--execute", "--test-mode"]

        try expectRefusal(fx, flags: flags,
            dependencies: prohibitedAutomation(allowedRecipients: ["+12125550109"]),
            code: AppleExit.permissionDenied, type: AppleErrorType.safetyViolation,
            reason: "direct recipient")

        try fx.exec("UPDATE chat SET style=43 WHERE ROWID=3")
        try expectRefusal(fx, flags: flags, dependencies: prohibitedAutomation(),
            code: AppleExit.permissionDenied, type: AppleErrorType.safetyViolation,
            reason: "direct recipient")

        let unlabeled = try fixture(body: "synthetic unlabeled message")
        try expectRefusal(unlabeled, flags: flags, dependencies: prohibitedAutomation(),
            code: AppleExit.permissionDenied, type: AppleErrorType.safetyViolation,
            reason: "labeled part")
    }
}

private func executeSyntheticSQL(path: String, sql: String) throws {
    var database: OpaquePointer?
    let opened = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
    defer { sqlite3_close(database) }
    try #require(opened == SQLITE_OK)
    try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
}
