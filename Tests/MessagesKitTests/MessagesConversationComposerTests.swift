import ArgumentParser
import Foundation
import SQLite3
import Testing
@testable import AppleKit
@testable import MessagesKit

@Suite("Messages conversation composer")
struct MessagesConversationComposerTests {
    @Test(arguments: ["new-dm", "existing-dm", "new-group"])
    func commandVerifiesSavedConversationThroughWorker(scenario: String) throws {
        let fixture = try ChatFixture()
        try fixture.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER; UPDATE handle SET service='iMessage' WHERE ROWID=2;")
        let path = fixture.path
        let existing = scenario == "existing-dm"
        let group = scenario == "new-group"
        let recipients = existing ? ["+12125550100"] : group ? ["+12125550100", "+12125550101"] : ["+12125550101"]
        let arguments = ["create-conversation", "--execute", "--service", "imessage",
                         "--message", "apple-cli-test synthetic"] + recipients.flatMap { ["--recipient", $0] }
        let command = try #require(try MessagesCommand.parseAsRoot(arguments) as? MessagesConversationCreate)
        let dependencies = MessagesCommandDependencies.fixture(launchObservedWorker: { action in
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            let target = try action.resolve()
            #expect(try action.preflight(target, context) == .requiresMutation)
            let worker = try #require(MessagesWorkerRegistry().operation(for: target.command) as? MessagesConversationWorker)
            let driver = ConversationComposerDriver(recipients: recipients)
            var composer = driver.composer
            let press = composer.submit
            composer.submit = { process, deadline in
                try press(process, deadline)
                #expect(driver.submittedText == "apple-cli-test synthetic")
                var db: OpaquePointer?
                guard sqlite3_open(path, &db) == SQLITE_OK else { throw WorkerProtocolError.malformedFrame }
                defer { sqlite3_close(db) }
                let create = existing ? "" : """
                    INSERT INTO chat(ROWID,guid,style,service_name) VALUES(70,'synthetic-chat',\(group ? 43 : 45),'iMessage');
                    INSERT INTO chat_handle_join VALUES \(group ? "(70,1),(70,2)" : "(70,2)");
                    """
                let sql = """
                    BEGIN;
                    \(create)
                    INSERT INTO message(ROWID,guid,text,is_from_me,is_sent,error,service)
                    VALUES(60,'synthetic-outgoing','apple-cli-test synthetic',1,1,0,'iMessage');
                    INSERT INTO chat_message_join VALUES(\(existing ? 3 : 70),60);
                    COMMIT;
                    """
                #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            }
            let result = worker.run(databasePath: path, composer: composer, deadline: action.deadline)
            #expect(driver.returns == 1)
            #expect(result.category == .ack)
            let id = UUID()
            let response = WorkerResponse(schemaVersion: 1, operationID: id, nonce: UUID(),
                category: result.category, detail: result.detail, conversationResultDigest: result.conversationResultDigest)
            let verification = try #require(try action.verify(target, response, context))
            return .observedState(operationID: id, verification: verification)
        })
        let output = MemoryOutputSink()
        try Output.withStreams(CLIStreams(stdout: output, stderr: MemoryOutputSink())) {
            try command.run(dependencies: dependencies, databasePath: path, loadContacts: { _ in [] })
        }
        let root = try #require(JSONSerialization.jsonObject(with: output.data) as? [String: Any])
        let result = try #require(root["data"] as? [String: Any])
        #expect(result["executed"] as? Bool == true)
        #expect(result["message_rowid"] as? Int == 60)
        #expect(result["message_guid"] as? String == "synthetic-outgoing")
        #expect(result["chat_rowid"] as? Int == (existing ? 3 : 70))
        #expect(result["chat_guid"] as? String == (existing ? "iMessage;-;+12125550100" : "synthetic-chat"))
        #expect(result["conversation_observation"] as? String == (existing ? "present_at_baseline" : "first_observed_after_baseline"))
    }

    private func request(recipientCount: Int) throws -> MessagesConversationRequest {
        let recipients = Array(["+12125550100", "+12125550101"].prefix(recipientCount))
        let data = try JSONSerialization.data(withJSONObject: [
            "recipients": recipients,
            "initialText": "apple-cli-test hello",
            "service": "iMessage",
            "baselineSHA256": String(repeating: "0", count: 64)
        ])
        return try JSONDecoder().decode(MessagesConversationRequest.self, from: data)
    }

    @Test(arguments: [1, 2])
    func submitsVerifiedRecipientOnlyComposer(recipientCount: Int) throws {
        let payload = try request(recipientCount: recipientCount)
        let driver = ConversationComposerDriver(recipients: payload.recipients)
        let limit = WorkerDeadline.millisecondsFromNow(2_000)

        let prepared = try driver.composer.prepare(payload, deadline: limit)
        #expect(prepared.staged.guid == nil)
        try prepared.staged.envelope.validate(request: payload)

        let route = try prepared.readRoute()
        #expect(route.guid == nil)
        try route.envelope.validate(request: payload)

        #expect(driver.returns == 0)
        #expect(driver.effects.writes == [.init(field: ObjectIdentifier(driver.newBody), text: payload.initialText)])
        #expect(driver.composeCount == 1)
        #expect(driver.queries == payload.recipients)

        try prepared.send(nil, payload, limit)
        #expect(driver.returns == 1)
        #expect(driver.submittedText == payload.initialText)
        #expect(driver.effects.writes.count == 1)
        #expect(driver.effects.actions == 0)
        #expect(driver.originalBody.text == "")
    }

    enum UnsafeState: CaseIterable, Sendable {
        case originalDraft, openedDraft, originalReplyField, openedReplyField
        case originalAttachment, openedAttachment
        case wrongPhone, extraRecipient, duplicateRecipient, missingService
        case hiddenService, unresolvedToken, conflictingToken
        case staleSuggestion, changedQuery, duplicateSuggestion, wrongSuggestion, smsSuggestion, missingRecipient, pendingQuery, focusDrift

        var beforeOpen: Bool {
            switch self {
            case .originalDraft, .originalReplyField, .originalAttachment: true
            default: false
            }
        }
    }

    @Test(arguments: UnsafeState.allCases)
    func refusesUnsafeComposerBeforeWriting(state: UnsafeState) throws {
        let payload = try request(recipientCount: 2)
        let driver = ConversationComposerDriver(recipients: payload.recipients)

        switch state {
        case .originalDraft:
            driver.originalBody.text = "Existing draft"
        case .openedDraft:
            driver.newBody.text = "Existing draft"
        case .originalReplyField:
            driver.originalGroup.append(driver.replyField())
        case .openedReplyField:
            driver.bodyGroup.append(driver.replyField())
        case .originalAttachment:
            driver.originalBody.append(driver.node("AXGroup"))
        case .openedAttachment:
            driver.newBody.append(driver.node("AXGroup"))
        case .wrongPhone:
            driver.installTokens(["+12125550100", "+12125550102"])
        case .extraRecipient:
            driver.installTokens(payload.recipients + ["+12125550102"])
        case .duplicateRecipient:
            driver.installTokens(["+12125550100", "+12125550100"])
        case .hiddenService:
            driver.hiddenSuggestion = true
        case .unresolvedToken:
            driver.tokens[0].descriptionText = "Alice"
        case .conflictingToken:
            driver.tokens[0].resolvedURL = "tel:+12125550109"
        case .missingService:
            driver.newBody.placeholder = nil
        case .staleSuggestion:
            let results = driver.node("AXGroup", description: "Results")
            results.append(driver.node("AXButton", description: "Alice, +12125550100, mobile, iMessage"))
            driver.bodyGroup.append(results)
        case .changedQuery:
            driver.changedQuery = true
        case .duplicateSuggestion:
            driver.duplicateSuggestion = true
        case .wrongSuggestion:
            driver.suggestion = "Alice, +12125550102, mobile, iMessage"
        case .smsSuggestion:
            driver.suggestion = "Alice, +12125550100, mobile, SMS"
        case .missingRecipient:
            driver.installTokens(["+12125550100"])
        case .pendingQuery:
            driver.toField.text = "uncommitted"
        case .focusDrift:
            driver.loseFocus = true
        }

        let limit = WorkerDeadline.millisecondsFromNow(2_000)
        #expect(throws: (any Error).self) {
            _ = try driver.composer.prepare(payload, deadline: limit)
        }

        #expect(driver.effects.writes.isEmpty)
        #expect(driver.effects.actions == 0)
        #expect(driver.returns == 0)
        if state == .staleSuggestion { #expect(driver.queries.isEmpty) }
        if state == .changedQuery { #expect(driver.queries.count == 1) }
        if state.beforeOpen {
            #expect(driver.composeCount == 0)
            #expect(driver.focusRequests.isEmpty)
        } else {
            #expect(driver.composeCount == 1)
        }
        if state == .originalDraft {
            #expect(driver.originalBody.text == "Existing draft")
        }
        if state == .openedDraft {
            #expect(driver.newBody.text == "Existing draft")
        }
    }

    @Test(arguments: ["phone", "service", "results"])
    func finalDatabaseCheckCannotMaskComposerDrift(change: String) throws {
        let payload = try request(recipientCount: 2)
        let driver = ConversationComposerDriver(recipients: payload.recipients)
        let deadline = WorkerDeadline.millisecondsFromNow(2000)
        let prepared = try driver.composer.prepare(payload, deadline: deadline)
        var checked = false
        #expect(throws: (any Error).self) {
            try prepared.checkedSend(nil, payload, deadline) {
                checked = true
                switch change {
                case "phone": driver.tokens[1].descriptionText = "Bob, +12125550102"
                case "service": driver.newBody.placeholder = "Text Message"
                default: driver.bodyGroup.append(driver.node("AXGroup", description: "Results"))
                }
            }
        }
        #expect(checked)
        #expect(driver.returns == 0)
    }

    @Test func lingeringResultsBlockInsertion() throws {
        let payload = try request(recipientCount: 2)
        let driver = ConversationComposerDriver(recipients: payload.recipients)
        driver.retainFinalResults = true
        #expect(throws: (any Error).self) {
            _ = try driver.composer.prepare(payload, deadline: .millisecondsFromNow(2000))
        }
        #expect(driver.queries == payload.recipients)
        #expect(driver.effects.writes.isEmpty)
        #expect(driver.returns == 0)
    }

    enum Drift: CaseIterable, Sendable {
        case recipient, service, focus, text, lostAddress, hiddenLabel
    }

    @Test(arguments: Drift.allCases)
    func refusesDispatchAfterVerifiedInsertionWhenComposerChanges(drift: Drift) throws {
        let payload = try request(recipientCount: 2)
        let driver = ConversationComposerDriver(recipients: payload.recipients)
        let limit = WorkerDeadline.millisecondsFromNow(2_000)

        let prepared = try driver.composer.prepare(payload, deadline: limit)
        let route = try prepared.readRoute()
        try route.envelope.validate(request: payload)

        #expect(driver.effects.writes == [.init(field: ObjectIdentifier(driver.newBody), text: payload.initialText)])
        #expect(driver.returns == 0)

        switch drift {
        case .lostAddress: driver.tokens[0].descriptionText = nil
        case .hiddenLabel: driver.tokens[0].visible = false
        case .recipient:
            driver.tokens[0].descriptionText = "Alice, +12125550102"
        case .service:
            driver.newBody.placeholder = "Text Message"
        case .focus:
            driver.moveFocus(to: driver.toField)
        case .text:
            driver.newBody.text = "Replacement draft"
        }

        #expect(throws: (any Error).self) {
            try prepared.send(nil, payload, limit)
        }
        #expect(driver.returns == 0)
        #expect(driver.effects.writes == [.init(field: ObjectIdentifier(driver.newBody), text: payload.initialText)])
        #expect(driver.effects.actions == 0)
    }
}

private final class ConversationComposerEffects {
    struct Write: Equatable {
        let field: ObjectIdentifier
        let text: String
    }

    var writes: [Write] = []
    var actions = 0
}

private final class ConversationComposerDriver: MessagesReplyComposerAXDriving {
    let effects = ConversationComposerEffects()
    private let identity = MessagesAXProcessIdentity(
        pid: 123,
        bundleURL: URL(fileURLWithPath: "/Applications/Messages.app"),
        launchDate: Date(timeIntervalSince1970: 1_000)
    )

    private lazy var root = node("AXApplication")
    private lazy var scene = node("AXWindow", id: "SceneWindow")
    lazy var originalGroup = node("AXGroup")
    lazy var originalBody = bodyField()
    lazy var bodyGroup = node("AXGroup")
    lazy var newBody = bodyField()
    lazy var recipientGroup = node("AXGroup")
    lazy var toField = node("AXTextField", description: "To:", text: "")
    lazy var add = node("AXButton", id: "ComposeRecipientAddButton")
    lazy var compose = node("AXButton", id: "composeButton")
    var tokens: [ConversationComposerNode] = []
    var hiddenSuggestion = false
    var duplicateSuggestion = false
    var changedQuery = false
    var retainFinalResults = false
    var loseFocus = false
    var suggestion: String?

    private var focusNode: ConversationComposerNode?
    var composeCount = 0
    var queries: [String] = []
    var requestedCount = 0
    var focusRequests: [ObjectIdentifier] = []
    var returns = 0
    var submittedText: String?

    init(recipients: [String]) {
        root.replaceChildren([scene])
        scene.replaceChildren([originalGroup, compose])
        requestedCount = recipients.count
        compose.onPress = { [unowned self] in
            self.composeCount += 1
            self.scene.replaceChildren([self.bodyGroup, self.recipientGroup])
            self.moveFocus(to: self.loseFocus ? self.newBody : self.toField)
        }
        originalGroup.replaceChildren([originalBody])
        bodyGroup.replaceChildren([newBody])
        recipientGroup.replaceChildren([toField, add])
        installTokens(recipients)
        moveFocus(to: originalBody)
    }

    var composer: MessagesConversationComposer {
        MessagesConversationComposer(
            driver: self,
            focus: { field, deadline in
                try checkMessagesAXDeadline(deadline)
                guard let field = field as? ConversationComposerNode else {
                    throw MessagesAXNavigationError.targetDrift
                }
                self.focusRequests.append(ObjectIdentifier(field))
                self.moveFocus(to: field)
            },
            submit: { _, deadline in
                try checkMessagesAXDeadline(deadline)
                self.returns += 1
                self.submittedText = self.focusNode?.text
            },
            visible: { element, _, _ in (element as? ConversationComposerNode)?.visible == true },
            enterPhone: { phone, _, _ in self.search(phone) },
            pause: { _ in }
        )
    }

    func node(_ role: String, id: String? = nil, description: String? = nil,
              text: String? = nil, placeholder: String? = nil) -> ConversationComposerNode {
        ConversationComposerNode(role: role, id: id, description: description,
                                 text: text, placeholder: placeholder, effects: effects)
    }

    private func bodyField() -> ConversationComposerNode {
        node("AXTextField", id: "messageBodyField", text: "", placeholder: "iMessage")
    }

    func replyField() -> ConversationComposerNode {
        node("AXTextField", id: "replyBodyField", description: "Reply",
             text: "Existing reply", placeholder: "Reply")
    }

    func installTokens(_ recipients: [String]) {
        let names = ["Alice", "Bob", "Carol"]
        tokens = recipients.enumerated().map { index, recipient in
            node("AXPopUpButton", description: "\(names[index]), \(recipient)")
        }
    }

    func search(_ phone: String) {
        queries.append(phone)
        toField.text = (toField.text ?? "") + (changedQuery ? "+12125550102" : phone)
        let results = node("AXGroup", description: "Results")
        let label = suggestion ?? "Alice, \(phone), mobile, iMessage"
        let button = node("AXButton", description: label)
        button.visible = !hiddenSuggestion
        button.onPress = { [unowned self] in
            let count = self.queries.count
            let selected = count == self.requestedCount ? self.tokens : Array(self.tokens.prefix(count))
            self.toField.text = String(repeating: "\u{fffc}", count: selected.count)
            self.recipientGroup.replaceChildren([self.toField] + selected + [self.add])
            self.scene.replaceChildren([self.bodyGroup, self.recipientGroup])
            if self.retainFinalResults && count == self.requestedCount {
                self.bodyGroup.append(self.node("AXGroup", description: "Results"))
            }
            self.moveFocus(to: self.toField)
        }
        let other = node("AXButton", description: "Family, Group")
        results.replaceChildren([button, other])
        if duplicateSuggestion { results.append(node("AXButton", description: label)) }
        scene.replaceChildren([results])
    }

    func moveFocus(to field: ConversationComposerNode) {
        focusNode?.isFocused = false
        focusNode = field
        field.isFocused = true
    }

    private var process: MessagesAXProcess {
        MessagesAXProcess(identity: identity, root: root)
    }

    func checkAccessibilityTrusted(prompt: Bool) -> Bool { true }

    func openMessages(url: URL, deadline: WorkerDeadline) throws -> MessagesAXProcess {
        try checkMessagesAXDeadline(deadline)
        throw MessagesAXNavigationError.targetDrift
    }

    func openMessages(url: URL, deadline: WorkerDeadline,
                      inspectExisting: (MessagesAXProcess) throws -> [any MessagesAXElement]) throws -> MessagesAXProcess {
        _ = try inspectExisting(process)
        return try openMessages(url: url, deadline: deadline)
    }

    func canonicalMessagesProcess(deadline: WorkerDeadline) throws -> MessagesAXProcess { process }

    func messagesProcessIsFrontmost(_ process: MessagesAXProcess, deadline: WorkerDeadline) throws -> Bool {
        process.identity == identity
    }

    func focusedElement(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { focusNode }

    func focusedElement(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        focusNode
    }

    func verifyChooserBuild(_ identity: MessagesAXProcessIdentity) throws {
        throw MessagesAXNavigationError.axFailure
    }

    func replyMenuBar(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        throw MessagesAXNavigationError.axFailure
    }

    func replyActionTitles(deadline: WorkerDeadline) throws -> [String] { ["Reply", "Reply…"] }
    func normalComposePlaceholders(deadline: WorkerDeadline) throws -> [String] { ["iMessage", "Text Message"] }
    func iMessageComposePlaceholder(deadline: WorkerDeadline) throws -> String { "iMessage" }
    func replyTranscriptDescription(deadline: WorkerDeadline) throws -> String? { "Replies" }
}

private final class ConversationComposerNode: MessagesAXElement {
    let roleName: String
    let id: String?
    var descriptionText: String?
    var text: String?
    var placeholder: String?
    let effects: ConversationComposerEffects

    weak var parentNode: ConversationComposerNode?
    private(set) var nodes: [ConversationComposerNode] = []
    var isFocused = false
    var visible = true
    var resolvedURL: String?

    func stringAttribute(named name: String, deadline: WorkerDeadline) throws -> String? {
        name == "AXURL" ? resolvedURL : nil
    }

    init(role: String, id: String?, description: String?, text: String?,
         placeholder: String?, effects: ConversationComposerEffects) {
        roleName = role
        self.id = id
        descriptionText = description
        self.text = text
        self.placeholder = placeholder
        self.effects = effects
    }

    func replaceChildren(_ children: [ConversationComposerNode]) {
        for child in nodes { child.parentNode = nil }
        nodes = children
        for child in nodes { child.parentNode = self }
    }

    func append(_ child: ConversationComposerNode) {
        replaceChildren(nodes + [child])
    }

    func sameIdentity(as other: any MessagesAXElement) -> Bool {
        (other as? ConversationComposerNode) === self
    }

    func role(deadline: WorkerDeadline) throws -> String { roleName }
    func identifier(deadline: WorkerDeadline) throws -> String? { id }
    func axDescription(deadline: WorkerDeadline) throws -> String? { descriptionText }
    func axValue(deadline: WorkerDeadline) throws -> String? { text }
    func candidateValueText(deadline: WorkerDeadline) throws -> String? { text }
    func axTitle(deadline: WorkerDeadline) throws -> String? { nil }
    func subrole(deadline: WorkerDeadline) throws -> String? { roleName == "AXWindow" ? "AXStandardWindow" : nil }
    func enabled(deadline: WorkerDeadline) throws -> Bool? { true }
    func selected(deadline: WorkerDeadline) throws -> Bool? { nil }
    func processIdentifier(deadline: WorkerDeadline) throws -> Int32? { 123 }
    func valueSettable(deadline: WorkerDeadline) throws -> Bool? { roleName == "AXTextField" }
    func focused(deadline: WorkerDeadline) throws -> Bool? { isFocused }
    func mainWindow(deadline: WorkerDeadline) throws -> Bool? { roleName == "AXWindow" ? true : nil }
    func parent(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { parentNode }

    func window(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        if roleName == "AXWindow" { return self }
        return try parentNode?.window(deadline: deadline)
    }

    func directWindows(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        let windows = nodes.filter { $0.roleName == "AXWindow" }
        guard windows.count <= limit else { throw MessagesAXNavigationError.traversalLimit }
        return windows
    }

    func children(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        try checkMessagesAXDeadline(deadline)
        guard nodes.count <= limit else { throw MessagesAXNavigationError.traversalLimit }
        return nodes
    }

    func childrenInNavigationOrder(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement]? { nil }
    func linkedElements(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { [] }

    func relationshipCount(_ attribute: MessagesAXRelationshipAttribute, limit: Int,
                           deadline: WorkerDeadline) throws -> MessagesAXRelationshipCount {
        let count = attribute == .children ? nodes.count : 0
        guard count <= limit else { throw MessagesAXNavigationError.traversalLimit }
        return .available(count)
    }

    func bodyValueEvidence(deadline: WorkerDeadline) throws -> MessagesAXBodyValueEvidence {
        let count = text?.utf16.count ?? 0
        return MessagesAXBodyValueEvidence(
            valueKind: text == nil ? .noValue : .string(count),
            characterCount: count,
            placeholder: placeholder
        )
    }

    func bodyTextSnapshot(deadline: WorkerDeadline) throws -> MessagesAXBodyTextSnapshot {
        let value = text ?? ""
        return try MessagesAXBodyTextSnapshot(text: value, characterCount: value.utf16.count)
    }

    func setValue(_ value: String, deadline: WorkerDeadline) throws {
        try checkMessagesAXDeadline(deadline)
        effects.writes.append(.init(field: ObjectIdentifier(self), text: value))
        text = value
    }

    var onPress: (() -> Void)?
    func actions(deadline: WorkerDeadline) throws -> [String] { onPress == nil ? [] : ["AXPress"] }

    func performAction(named name: String, deadline: WorkerDeadline) throws {
        if name == "AXPress", let onPress { onPress(); return }
        effects.actions += 1
        throw MessagesAXNavigationError.axFailure
    }
}

extension MessagesConversationComposerTests {
    @Test(arguments: ["narrowed-dm", "transport-switch", "wrong-text"])
    func incorrectPersistedSendRequiresManualRecovery(outcome: String) throws {
        let fixture = try ChatFixture()
        try fixture.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER; UPDATE handle SET service='iMessage' WHERE ROWID=2;")
        let path = fixture.path
        let recipients = ["+12125550100", "+12125550101"]
        let text = "apple-cli-test synthetic"
        let baseline = try MessagesConversationBaseline.read(databasePath: path,
            recipients: recipients.map(MessagesConversationAddress.parse),
            deadline: .millisecondsFromNow(5000))
        try #require(baseline.matchingConversations.isEmpty)

        let arguments = ["create-conversation", "--execute", "--service", "imessage",
                         "--message", text] + recipients.flatMap { ["--recipient", $0] }
        let command = try #require(try MessagesCommand.parseAsRoot(arguments) as? MessagesConversationCreate)
        let dependencies = MessagesCommandDependencies.fixture(launchObservedWorker: { action in
            let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
            let target = try action.resolve()
            try #require(try action.preflight(target, context) == .requiresMutation)
            let worker = try #require(MessagesWorkerRegistry().operation(for: target.command) as? MessagesConversationWorker)
            let driver = ConversationComposerDriver(recipients: recipients)
            var composer = driver.composer
            let press = composer.submit
            composer.submit = { process, deadline in
                try press(process, deadline)
                #expect(driver.submittedText == text)
                var db: OpaquePointer?
                guard sqlite3_open(path, &db) == SQLITE_OK else { throw WorkerProtocolError.malformedFrame }
                defer { sqlite3_close(db) }

                let narrowed = outcome == "narrowed-dm"
                let service = outcome == "transport-switch" ? "SMS" : "iMessage"
                let savedText = outcome == "wrong-text" ? "apple-cli-test unexpected" : text
                let create = narrowed ? "" : """
                    INSERT INTO chat(ROWID,guid,style,service_name) VALUES(70,'synthetic-chat',43,'\(service)');
                    INSERT INTO chat_handle_join VALUES(70,1),(70,2);
                    """
                try #require(sqlite3_exec(db, """
                    BEGIN;
                    \(create)
                    INSERT INTO message(ROWID,guid,text,is_from_me,is_sent,error,service)
                    VALUES(60,'synthetic-outgoing','\(savedText)',1,1,0,'\(service)');
                    INSERT INTO chat_message_join VALUES(\(narrowed ? 3 : 70),60);
                    COMMIT;
                    """, nil, nil, nil) == SQLITE_OK)
            }

            let result = worker.run(databasePath: path, composer: composer, deadline: action.deadline)
            #expect(driver.returns == 1)
            try #require(result.category == .failed)
            #expect(result.conversationResultDigest == nil)
            return .childRefusedOrFailed(try #require(result.detail))
        })

        let output = MemoryOutputSink()
        var code: Int32?
        do {
            try Output.withStreams(CLIStreams(stdout: output, stderr: MemoryOutputSink())) {
                try command.run(dependencies: dependencies, databasePath: path, loadContacts: { _ in [] })
            }
        } catch let exit as ExitCode {
            code = exit.rawValue
        }
        let root = try #require(JSONSerialization.jsonObject(with: output.data) as? [String: Any])
        #expect(code != nil && code != 0)
        #expect(root["ok"] as? Bool == false)
        #expect(root["data"] == nil)
        let error = try #require(root["error"] as? [String: Any])
        let guidance = try #require(error["message"] as? String)
        #expect(guidance.contains("Undo Send"))
        #expect(guidance.contains("Do not resend"))
    }
}
