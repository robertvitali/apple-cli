import AppleKit
import Foundation
import Testing
import TestSupport
@testable import MessagesKit

private struct CreationWorkerFixture {
    let db: ChatFixture
    let baseline: MessagesConversationBaseline.Snapshot
    let payload: MessagesConversationRequest
    init(text: String = "apple-cli-test creation", recipients: [String] = ["+12125550100"],
         seed: (ChatFixture) throws -> Void = { _ in }) throws {
        db = try ChatFixture()
        try db.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER;")
        try seed(db)
        let result = try MessagesConversationPlan.build(inputs: recipients, message: text,
            service: "imessage", gate: .init(willExecute: true, sandboxActive: false,
                sandboxPrefix: "apple-cli-test", allowedRecipients: []), deadline: .millisecondsFromNow(5000), loadContacts: { [] })
        guard case .ready(let plan) = result else { throw WorkerProtocolError.malformedFrame }
        baseline = try MessagesConversationBaseline.read(databasePath: db.path,
            recipients: plan.recipients.map(\.candidate.address), deadline: .millisecondsFromNow(5000))
        payload = try MessagesConversationRequest(plan: plan, baseline: baseline)
    }
    func envelope() throws -> MessagesConversationNativeEnvelope {
        let text = payload.initialText
        return try .init(recipientAddresses: payload.recipients, service: payload.service,
                         body: MessagesAXBodyTextSnapshot(text: text, characterCount: text.utf16.count))
    }

    func route(_ guid: String = "iMessage;-;+12125550100") throws -> MessagesConversationWorkerSequence.Route {
        .init(guid: guid, envelope: try envelope())
    }

    func composer(_ guid: String = "iMessage;-;+12125550100",
                  send: @escaping () throws -> Void) throws -> MessagesConversationWorkerSequence.PreparedComposer {
        .init(staged: try route(guid), readRoute: { try route(guid) }, send: { _, _, _ in try send() })
    }

    func currentBaseline(_ deadline: WorkerDeadline) throws -> MessagesConversationBaseline.Snapshot {
        try MessagesConversationBaseline.read(databasePath: db.path, recipients: baseline.requestedRecipients,
                                              deadline: deadline)
    }
    func send(chat: Int = 3) throws {
        try db.exec("""
            INSERT INTO message(ROWID,guid,text,is_from_me,is_sent,error,service)
            VALUES(60,'synthetic-created-message','apple-cli-test creation',1,1,0,'iMessage');
            INSERT INTO chat_message_join VALUES(\(chat),60);
            """)
    }
    func observe(_ before: MessagesConversationBaseline.Snapshot, _ deadline: WorkerDeadline) throws -> MessagesConversationVerification.Evidence? {
        try MessagesConversationVerification.read(databasePath: db.path, baseline: before,
            initialText: payload.initialText, deadline: deadline)
    }
}

@Suite("Conversation creation journal binding")
struct MessagesConversationBindingTests {
    private let scratch = ScratchDirs("conversation-binding")

    @Test func distinctOperationAndCommandUseOneValidatedPayload() throws {
        let fx = try CreationWorkerFixture(), binding = try MessagesConversationBinding(fx.payload)
        let resolved = try binding.resolvedAction()
        #expect(resolved.command.name == "messages.conversations.create")
        #expect(resolved.command.payload == (try fx.payload.workerPayloadData()))
        #expect(resolved.journalRequest.operationType.rawValue == "conversationCreate")
        #expect(resolved.journalRequest.partDigest == nil)
        #expect(resolved.journalRequest.minimumEvidence.targetLength == resolved.command.payload?.count)
    }

    @Test func payloadChangesChangeJournalBinding() throws {
        let a = try CreationWorkerFixture(), b = try CreationWorkerFixture(text: "apple-cli-test different")
        let first = try MessagesConversationBinding(a.payload), second = try MessagesConversationBinding(b.payload)
        #expect(first.target.minimumEvidence != second.target.minimumEvidence)
        #expect(first.target.messageDigest != second.target.messageDigest)
        #expect(first.target.conversationDigest == second.target.conversationDigest)
    }

    @Test func journalRoundTripRetainsOnlyDigestsAndLength() throws {
        let fx = try CreationWorkerFixture(), action = try MessagesConversationBinding(fx.payload).resolvedAction()
        let root = try scratch.directory().appendingPathComponent("journal").path
        let operationID = try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(5000)) {
            try $0.begin(action.journalRequest)
        }
        try AppleAutomationJournal.withLockedJournal(root: root, deadline: .millisecondsFromNow(5000)) { lease in
            let pending = try #require(try lease.loadSnapshot().pending)
            #expect(pending.operationID == operationID)
            #expect(pending.operationType.rawValue == "conversationCreate")
            #expect(pending.minimumEvidence == action.journalRequest.minimumEvidence)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(AppleAutomationJournal.stateFileName))
        let text = String(decoding: data, as: UTF8.self)
        for raw in ["+12125550100", fx.payload.initialText, "iMessage;-;"] { #expect(!text.contains(raw)) }
    }

    @Test func malformedOptionalDigestPreservesOtherWorkerResponses() throws {
        for detail in ["edit-persisted-verified", "conversation-create-persisted-verified"] {
            let original = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
                                          category: .ack, detail: detail)
            let data = try JSONEncoder().encode(original)
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for invalid: Any in ["private-text", String(repeating: "a", count: 64), 42, NSNull()] as [Any] {
                object["conversationResultDigest"] = invalid
                let bytes = try JSONSerialization.data(withJSONObject: object)
                let decoded = try JSONDecoder().decode(WorkerResponse.self, from: bytes)
                #expect(decoded == original)
                #expect(decoded.conversationResultDigest == nil)
            }
        }
    }

    @Test func wireAllowsOnlyClosedCreationResultStrings() {
        for detail in ["conversation-create-preflight-refused", "conversation-create-unverified", "conversation-create-persisted-verified"] {
            #expect(WorkerOperationResult(.failed, detail: detail).detail == detail)
            #expect(WorkerOperationResult(.failed, detail: detail + ":private").detail == nil)
            #expect(WorkerOperationResult(.failed, detail: detail + "\n").detail == nil)
        }
    }
}

@Suite("Conversation creation one-send worker sequence")
struct MessagesConversationWorkerTests {
    @Test func oneSendRequiresFreshBaselineAndPersistedEvidence() throws {
        let fx = try CreationWorkerFixture()
        var reads = 0, sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: { deadline in
                reads += 1; return try fx.currentBaseline(deadline)
            }, prepare: { _, _ in
                try fx.composer { sends += 1; try fx.send() }
            }, verify: { before, deadline in
                observations += 1; return try fx.observe(before, deadline)
            }, pause: { _ in })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(result.category == .ack)
        #expect(result.detail == "conversation-create-persisted-verified")
        let observed = try #require(try fx.observe(fx.baseline, .millisecondsFromNow(5000)))
        #expect(result.conversationResultDigest == (try observed.resultDigest()))
        #expect(sends == 1 && reads == 1 && observations == 1)
    }

    @Test(arguments: [1, 2, 3])
    func groupSendRequiresEveryRequestedRecipientInPersistedChat(resolvedCount: Int) throws {
        let requested = ["+12125550100", "+12125550101", "+12125550102"]
        let fx = try CreationWorkerFixture(recipients: requested)
        try fx.db.exec("UPDATE handle SET service='iMessage' WHERE ROWID=2")
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                try fx.db.exec("""
                    INSERT INTO chat(ROWID,guid,style,service_name)
                    VALUES(70,'synthetic-routed-chat',43,'iMessage');
                    INSERT INTO chat_handle_join VALUES(70,1),(70,2),(70,3);
                    """)
                return try fx.composer("synthetic-routed-chat") {
                    sends += 1
                    // Simulate route narrowing inside the native handoff.
                    try fx.db.exec("""
                        UPDATE chat SET style=\(resolvedCount == 1 ? 45 : 43) WHERE ROWID=70;
                        DELETE FROM chat_handle_join WHERE chat_id=70 AND handle_id>\(resolvedCount);
                        """)
                    try fx.send(chat: 70)
                }
            }, verify: { before, deadline in
                observations += 1
                return try fx.observe(before, deadline)
            }, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(sends == 1 && observations == 1)
        if resolvedCount == requested.count {
            #expect(result.category == .ack)
            #expect(result.conversationResultDigest != nil)
        } else {
            #expect(result.detail == "conversation-create-unverified")
            #expect(result.conversationResultDigest == nil)
        }
    }

    @Test(arguments: [false, true], ["sibling", "guid", "member", "service", "message"])
    func changeDuringNativeReadVetoesSend(group: Bool, change: String) throws {
        let fx = try CreationWorkerFixture(recipients: group ? ["+12125550101", "+12125550102"] : ["+12125550100"])
        let prior = try #require(fx.baseline.matchingConversations.first)
        var sends = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                let route = try fx.route(prior.guid)
                return .init(staged: route, readRoute: {
                    let id = prior.rowid
                    switch change {
                    case "sibling":
                        try fx.db.exec("""
                            INSERT INTO chat(ROWID,guid,style,service_name)
                            VALUES(70,'synthetic-sibling',\(prior.style),'iMessage');
                            INSERT INTO chat_handle_join SELECT 70,handle_id FROM chat_handle_join WHERE chat_id=\(id);
                            """)
                    case "guid": try fx.db.exec("UPDATE chat SET guid='changed' WHERE ROWID=\(id)")
                    case "member": try fx.db.exec("UPDATE handle SET id='+12125550198' WHERE ROWID=\(group ? 2 : 1)")
                    case "service": try fx.db.exec("UPDATE chat SET service_name='RCS' WHERE ROWID=\(id)")
                    default: try fx.send(chat: Int(id))
                    }
                    // The UI still reports its previous route.
                    return route
                }, send: { _, _, _ in sends += 1 })
            }, verify: fx.observe, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(result.category == .failed)
        #expect(sends == 0)
        #expect(result.conversationResultDigest == nil)
    }

    @Test(arguments: ["no-row", "wrong-guid", "stale-service", "late-switch", "late-body", "late-store", "cancel"])
    func requiresStableStagedAndFinalRoute(_ fault: String) throws {
        let fx = try CreationWorkerFixture()
        var sends = 0, reads = 0, cancelled = false
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                let normal = try fx.route()
                let changed = try fx.route("synthetic-other")
                let bad = MessagesConversationWorkerSequence.Route(guid: normal.guid,
                    envelope: .init(recipientAddresses: fx.payload.recipients, service: "SMS", body: normal.envelope.body))
                let staged = fault == "no-row" ? changed : (fault == "stale-service" ? bad : normal)
                return .init(staged: staged, readRoute: {
                    reads += 1
                    if fault == "wrong-guid" || (reads == 2 && fault == "late-switch") { return changed }
                    if reads == 2 && fault == "late-body" {
                        return .init(guid: normal.guid, envelope: .init(recipientAddresses: fx.payload.recipients,
                                                                      service: "iMessage", body: nil))
                    }
                    if reads == 2 && fault == "late-store" {
                        try fx.db.exec("UPDATE chat SET service_name='SMS' WHERE ROWID=3")
                    }
                    if reads == 2 && fault == "cancel" { cancelled = true }
                    return normal
                }, send: { _, _, _ in sends += 1 })
            }, verify: fx.observe, isCancelled: { cancelled }, pause: { _ in throw WorkerProtocolError.cancelled })
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .failed)
        #expect(sends == 0)
        #expect(reads == (fault == "stale-service" ? 0 : ["wrong-guid", "no-row"].contains(fault) ? 1 : 2))
    }

    @Test(arguments: ["reuse", "new", "two-new", "different-receipt"])
    func groupRequiresExactStagedConversation(_ scenario: String) throws {
        let fx = try CreationWorkerFixture(recipients: ["+12125550101", "+12125550102"])
        var sends = 0
        func add(_ id: Int) throws {
            try fx.db.exec("""
                INSERT INTO chat(ROWID,guid,style,service_name) VALUES(\(id),'synthetic-\(id)',43,'iMessage');
                INSERT INTO chat_handle_join VALUES(\(id),2),(\(id),3);
                """)
        }
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                try add(70)
                if scenario == "two-new" { try add(71) }
                let route = try fx.route(scenario == "reuse" ? "iMessage;+;chat999" : "synthetic-70")
                return .init(staged: route, readRoute: { route }, send: { chat, request, deadline in
                    #expect(chat.rowid == 70 && chat.guid == "synthetic-70")
                    #expect(request.initialText == fx.payload.initialText)
                    #expect(!deadline.expired)
                    sends += 1
                    // The original group has exactly the same roster.
                    try fx.send(chat: scenario == "different-receipt" ? 1 : 70)
                })
            }, verify: fx.observe, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(sends == (["reuse", "two-new"].contains(scenario) ? 0 : 1))
        #expect(result.category == (scenario == "new" ? .ack : .failed))
        #expect((result.conversationResultDigest != nil) == (scenario == "new"))
    }

    private static func addSecondDM(_ db: ChatFixture) throws {
        try db.exec("""
            INSERT INTO chat(ROWID,guid,style,service_name) VALUES(70,'second-dm',45,'iMessage');
            INSERT INTO chat_handle_join VALUES(70,1);
            """)
    }

    @Test func ambiguousDMRefusedEvenWithMatchingRequest() throws {
        let fx = try CreationWorkerFixture(seed: Self.addSecondDM)
        #expect(fx.baseline.matchingConversations.count == 2)
        #expect(try fx.payload.matches(fx.baseline))
        var preparations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline, prepare: { _, _ in
                preparations += 1
                throw WorkerProtocolError.cancelled
            }, verify: fx.observe)
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .refused)
        #expect(preparations == 0)
    }

    @Test(arguments: ["missing", "second-dm", "changed-prior", "two-new", "unchanged-group"])
    func destinationAfterPreparation(_ scenario: String) throws {
        let group = !["missing", "second-dm"].contains(scenario)
        let fx = try CreationWorkerFixture(recipients: group ? ["+12125550101", "+12125550102"] : ["+12125550100"])
        let prior = try #require(fx.baseline.matchingConversations.first)
        var reads = 0, sends = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline, prepare: { _, _ in
                // All store changes precede the observer. The native reads agree.
                let guid: String
                switch scenario {
                case "missing":
                    try fx.db.exec("DELETE FROM chat_handle_join WHERE chat_id=3")
                    guid = prior.guid
                case "second-dm":
                    try Self.addSecondDM(fx.db)
                    guid = "second-dm"
                case "unchanged-group":
                    guid = prior.guid
                default:
                    if scenario == "changed-prior" {
                        try fx.db.exec("UPDATE chat SET guid='changed-prior' WHERE ROWID=1")
                    } else {
                        try fx.db.exec("""
                            INSERT INTO chat(ROWID,guid,style,service_name) VALUES(70,'other-new',43,'iMessage');
                            INSERT INTO chat_handle_join VALUES(70,2),(70,3);
                            """)
                    }
                    try fx.db.exec("""
                        INSERT INTO chat(ROWID,guid,style,service_name) VALUES(71,'latest',43,'iMessage');
                        INSERT INTO chat_handle_join VALUES(71,2),(71,3);
                        """)
                    guid = "latest"
                }
                let route = try fx.route(guid)
                return .init(staged: route, readRoute: { reads += 1; return route }, send: { chat, _, _ in
                    sends += 1
                    #expect(chat.hasSameIdentity(as: prior))
                    try fx.send(chat: Int(chat.rowid))
                })
            }, verify: fx.observe, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        let reuse = scenario == "unchanged-group"
        #expect(reads == (reuse ? 2 : 1))
        #expect(sends == (reuse ? 1 : 0))
        #expect(result.category == (reuse ? .ack : .failed))
        #expect((result.conversationResultDigest != nil) == reuse)
    }

    @Test func liveRegistryOnlyAdmitsAValidatedCreationPayload() throws {
        let fx = try CreationWorkerFixture()
        let command = try MessagesConversationBinding(fx.payload).command
        #expect(MessagesWorkerRegistry().operation(for: command) != nil)
        let malformed = try WorkerCommand(name: command.name, payload: Data("{}".utf8))
        #expect(MessagesWorkerRegistry().operation(for: malformed) == nil)
        #expect(throws: (any Error).self) {
            try MessagesCommand.parseAsRoot(["conversations", "create", "--recipient", "+12125550100",
                                             "--service", "imessage", "--message", "apple-cli-test creation"])
        }
    }

    @Test func staleInitialBaselinePreventsPreparation() throws {
        let fx = try CreationWorkerFixture()
        try fx.db.exec("INSERT INTO message(ROWID,guid) VALUES(99,'synthetic-concurrent');")
        var preparations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in preparations += 1; throw WorkerProtocolError.cancelled }, verify: fx.observe, pause: { _ in })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(result.category == .refused)
        #expect(result.detail == "conversation-create-preflight-refused")
        #expect(preparations == 0)
    }

    @Test func newConversationDuringPreparationUsesOriginalBaseline() throws {
        let fx = try CreationWorkerFixture(recipients: ["+12125550199"])
        var sends = 0
        var observation: MessagesConversationVerification.Observation?
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                try fx.db.exec("""
                    INSERT INTO handle(ROWID,id) VALUES(99,'+12125550199');
                    INSERT INTO chat(ROWID,guid,style,service_name) VALUES(70,'synthetic-new-dm',45,'iMessage');
                    INSERT INTO chat_handle_join VALUES(70,99);
                    """)
                return try fx.composer("synthetic-new-dm") { sends += 1; try fx.send(chat: 70) }
            }, verify: { before, deadline in
                let evidence = try fx.observe(before, deadline); observation = evidence?.observation; return evidence
            }, pause: { _ in })
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .ack)
        #expect(sends == 1)
        #expect(observation == .firstObservedAfterBaseline)
    }

    @Test func cancellationDuringPreparationPreventsSend() throws {
        let fx = try CreationWorkerFixture()
        var sends = 0, cancelled = false
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in cancelled = true; return try fx.composer { sends += 1 } },
            verify: fx.observe, isCancelled: { cancelled }, pause: { _ in })
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .failed)
        #expect(sends == 0)
    }

    @Test(arguments: ["recipient", "service", "body", "cancel", "unavailable"])
    func freshComposerEvidenceIsRequiredBeforeSend(_ condition: String) throws {
        let fx = try CreationWorkerFixture()
        var cancelled = false
        var events: [String] = []
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                events.append("prepare")
                return .init(staged: try fx.route(), readRoute: {
                    events.append("read")
                    if condition == "unavailable" { throw MessagesAXNavigationError.targetDrift }
                    if condition == "cancel" { cancelled = true }
                    let expected = try fx.envelope()
                    return .init(guid: "iMessage;-;+12125550100", envelope: .init(
                        recipientAddresses: condition == "recipient" ? ["+12125550199"] : expected.recipientAddresses,
                        service: condition == "service" ? "SMS" : expected.service,
                        body: condition == "body" ? nil : expected.body))
                }, send: { _, _, _ in events.append("send") })
            }, verify: { _, _ in events.append("verify"); return nil },
            isCancelled: { cancelled }, pause: { _ in })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(result.detail == "conversation-create-unverified")
        #expect(events == ["prepare", "read"])
    }

    @Test(arguments: [false, true])
    func expiryDuringPreparationOrEnvelopeReadPreventsSend(duringEnvelopeRead: Bool) throws {
        let fx = try CreationWorkerFixture()
        var events: [String] = []
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: { _ in fx.baseline },
            prepare: { _, deadline in
                func waitForExpiry() {
                    while !deadline.expired {
                        Thread.sleep(forTimeInterval: Double(deadline.remainingNanoseconds) / 1_000_000_000)
                    }
                }
                events.append("prepare")
                if !duringEnvelopeRead { waitForExpiry() }
                return .init(staged: try fx.route(), readRoute: {
                    events.append("read")
                    if duringEnvelopeRead { waitForExpiry() }
                    return try fx.route()
                }, send: { _, _, _ in events.append("send") })
            }, verify: { _, _ in events.append("verify"); return nil })
        let result = sequence.run(deadline: .millisecondsFromNow(1000))
        #expect(result.category == .failed)
        #expect(result.detail == "conversation-create-unverified")
        #expect(events == (duringEnvelopeRead ? ["prepare", "read"] : ["prepare"]))
    }

    @Test func throwingSendIsNeverRepeatedOrConvertedToSuccess() throws {
        let fx = try CreationWorkerFixture()
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                try fx.composer { sends += 1; try fx.send(); throw WorkerProtocolError.deadlineExpired }
            }, verify: { before, deadline in observations += 1; return try fx.observe(before, deadline) }, pause: { _ in })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(result.category == .failed)
        #expect(result.detail == "conversation-create-unverified")
        #expect(sends == 1 && observations == 0)
    }

    @Test func delayedPersistenceRepeatsOnlyReadObservation() throws {
        let fx = try CreationWorkerFixture()
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in try fx.composer { sends += 1 } }, verify: { before, deadline in
                observations += 1
                if observations == 3 { try fx.send() }
                return try fx.observe(before, deadline)
            }, pause: { _ in })
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .ack)
        #expect(sends == 1 && observations == 3)
    }

    @Test func observationLimitLeavesUnverifiedAndNeverResends() throws {
        let fx = try CreationWorkerFixture()
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in try fx.composer { sends += 1 } }, verify: { _, _ in
                observations += 1; return nil
            }, pause: { _ in })
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .failed)
        #expect(sends == 1 && observations == 60)
    }

    @Test func cancelledOrExpiredPreflightDoesNotReadOrPrepare() throws {
        let fx = try CreationWorkerFixture()
        for cancelled in [false, true] {
            var reads = 0, preparations = 0
            let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
                readBaseline: { deadline in reads += 1; return try fx.currentBaseline(deadline) },
                prepare: { _, _ in preparations += 1; throw WorkerProtocolError.cancelled }, verify: fx.observe,
                isCancelled: { cancelled }, pause: { _ in })
            #expect(sequence.run(deadline: .millisecondsFromNow(cancelled ? 5000 : 0)).category == .refused)
            #expect(reads == 0 && preparations == 0)
        }
    }

    @Test func cancellationAfterSendDoesNotAcknowledgeOrRetry() throws {
        let fx = try CreationWorkerFixture()
        var cancelled = false, sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in try fx.composer { sends += 1; try fx.send(); cancelled = true } },
            verify: { before, deadline in observations += 1; return try fx.observe(before, deadline) },
            isCancelled: { cancelled }, pause: { _ in })
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .failed)
        #expect(sends == 1 && observations == 0)
    }

    @Test func ambiguousPersistenceIsTerminalForThisAttempt() throws {
        let fx = try CreationWorkerFixture()
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in try fx.composer { sends += 1 } }, verify: { _, _ in
                observations += 1; throw MessagesConversationVerification.Failure.ambiguous
            }, pause: { _ in })
        #expect(sequence.run(deadline: .millisecondsFromNow(5000)).category == .failed)
        #expect(sends == 1 && observations == 1)
    }
}

extension MessagesConversationWorkerTests {
    @Test(arguments: [false, true], ["success", "wrong-roster", "duplicate-chat", "throw"])
    func recipientOnlyCreationRequiresExactPersistence(group: Bool, outcome: String) throws {
        let recipients = group ? ["+12125550198", "+12125550199"] : ["+12125550199"]
        let fx = try CreationWorkerFixture(recipients: recipients, seed: { db in
            try db.exec("""
                INSERT INTO handle(ROWID,id,service)
                VALUES(98,'+12125550198','iMessage'),(99,'+12125550199','iMessage');
                """)
        })
        try #require(fx.baseline.matchingConversations.isEmpty)
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                let route = MessagesConversationWorkerSequence.Route(guid: nil, envelope: try fx.envelope())
                return .init(staged: route, readRoute: { route }, sendToRecipients: { destination, request, _ in
                    sends += 1
                    #expect(destination == nil)
                    #expect(request.recipients == recipients)
                    #expect(request.initialText == fx.payload.initialText)
                    #expect(request.service == "iMessage")
                    let member = outcome == "wrong-roster" ? 1 : 99
                    let joins = group ? "(70,98),(70,\(member))" : "(70,\(member))"
                    try fx.db.exec("""
                        INSERT INTO chat(ROWID,guid,style,service_name)
                        VALUES(70,'synthetic-new-chat',\(group ? 43 : 45),'iMessage');
                        INSERT INTO chat_handle_join VALUES \(joins);
                        """)
                    if outcome == "duplicate-chat" {
                        try fx.db.exec("""
                            INSERT INTO chat(ROWID,guid,style,service_name)
                            VALUES(71,'synthetic-second-chat',\(group ? 43 : 45),'iMessage');
                            INSERT INTO chat_handle_join SELECT 71,handle_id FROM chat_handle_join WHERE chat_id=70;
                            """)
                    }
                    try fx.send(chat: 70)
                    if outcome == "throw" { throw WorkerProtocolError.deadlineExpired }
                })
            }, verify: { before, deadline in
                observations += 1
                return try fx.observe(before, deadline)
            }, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        let observed = try fx.observe(fx.baseline, .millisecondsFromNow(5000))
        #expect(sends == 1)
        #expect(observations == (outcome == "throw" ? 0 : 1))
        if outcome == "wrong-roster" {
            #expect(observed == nil)
        } else {
            let evidence = try #require(observed)
            #expect(evidence.conversation.rowid == 70)
            #expect(evidence.conversation.guid == "synthetic-new-chat")
            #expect(evidence.conversation.recipients.map(\.canonical) == recipients)
            #expect(evidence.messageRowid == 60)
            #expect(evidence.messageGUID == "synthetic-created-message")
            #expect(evidence.observation == .firstObservedAfterBaseline)
            #expect(evidence.creationAttribution == "unproven")
            if outcome == "success" {
                #expect(result.conversationResultDigest == (try evidence.resultDigest()))
            }
        }
        #expect(result.category == (outcome == "success" ? .ack : .failed))
        #expect((result.conversationResultDigest != nil) == (outcome == "success"))
    }

    @Test(arguments: [false, true])
    func recipientOnlyReuseRequiresUniqueExistingDM(group: Bool) throws {
        let fx = try CreationWorkerFixture(
            recipients: group ? ["+12125550101", "+12125550102"] : ["+12125550100"])
        try #require(fx.baseline.matchingConversations.count == 1)
        let prior = try #require(fx.baseline.matchingConversations.first)
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                let route = MessagesConversationWorkerSequence.Route(guid: nil, envelope: try fx.envelope())
                return .init(staged: route, readRoute: { route }, sendToRecipients: { destination, _, _ in
                    sends += 1
                    #expect(destination == nil)
                    try fx.send(chat: Int(prior.rowid))
                })
            }, verify: { before, deadline in
                observations += 1
                return try fx.observe(before, deadline)
            }, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(sends == (group ? 0 : 1))
        #expect(observations == (group ? 0 : 1))
        if group {
            #expect(result.category == .failed)
            #expect(result.conversationResultDigest == nil)
        } else {
            let evidence = try #require(try fx.observe(fx.baseline, .millisecondsFromNow(5000)))
            #expect(evidence.conversation.hasSameIdentity(as: prior))
            #expect(evidence.messageRowid == 60)
            #expect(evidence.messageGUID == "synthetic-created-message")
            #expect(evidence.observation == .presentAtBaseline)
            #expect(result.category == .ack)
            #expect(result.conversationResultDigest == (try evidence.resultDigest()))
        }
    }

    @Test(arguments: ["message", "guid", "roster", "second-dm", "native-roster", "route-switch"])
    func recipientOnlyRouteRefusesDriftBeforeSend(_ fault: String) throws {
        let fx = try CreationWorkerFixture()
        var sends = 0, reads = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                switch fault {
                case "message":
                    try fx.db.exec("INSERT INTO message(ROWID,guid) VALUES(99,'synthetic-concurrent')")
                case "guid":
                    try fx.db.exec("UPDATE chat SET guid='synthetic-changed' WHERE ROWID=3")
                case "roster":
                    try fx.db.exec("UPDATE handle SET id='+12125550199' WHERE ROWID=1")
                case "second-dm":
                    try Self.addSecondDM(fx.db)
                default:
                    break
                }
                let route = MessagesConversationWorkerSequence.Route(guid: nil, envelope: try fx.envelope())
                return .init(staged: route, readRoute: {
                    reads += 1
                    if reads == 2 && fault == "native-roster" {
                        return .init(guid: nil, envelope: .init(
                            recipientAddresses: ["+12125550199"],
                            service: route.envelope.service, body: route.envelope.body))
                    }
                    if reads == 2 && fault == "route-switch" { return try fx.route() }
                    return route
                }, sendToRecipients: { _, _, _ in sends += 1 })
            }, verify: { before, deadline in
                observations += 1
                return try fx.observe(before, deadline)
            }, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        #expect(result.category == .failed)
        #expect(result.conversationResultDigest == nil)
        #expect(sends == 0 && observations == 0)
    }

    @Test func recipientOnlyNewGroupRefusesUnestablishedConversationIdentity() throws {
        let fx = try CreationWorkerFixture(recipients: ["+12125550100", "+12125550101"])
        try #require(fx.baseline.matchingConversations.isEmpty)
        var sends = 0, observations = 0
        let sequence = MessagesConversationWorkerSequence(payload: fx.payload, databasePath: fx.db.path,
            readBaseline: fx.currentBaseline,
            prepare: { _, _ in
                let route = MessagesConversationWorkerSequence.Route(guid: nil, envelope: try fx.envelope())
                return .init(staged: route, readRoute: { route }, sendToRecipients: { destination, _, _ in
                    sends += 1
                    #expect(destination == nil)
                    try fx.db.exec("INSERT INTO chat_handle_join VALUES(2,1),(2,2)")
                    try fx.send(chat: 2)
                })
            }, verify: { before, deadline in
                observations += 1
                return try fx.observe(before, deadline)
            }, pause: { _ in throw WorkerProtocolError.cancelled })
        let result = sequence.run(deadline: .millisecondsFromNow(5000))
        let evidence = try #require(try fx.observe(fx.baseline, .millisecondsFromNow(5000)))
        #expect(evidence.conversation.rowid == 2)
        #expect(evidence.observation == .unestablished)
        #expect(result.category == .failed)
        #expect(result.conversationResultDigest == nil)
        #expect(sends == 1 && observations == 1)
    }
}
