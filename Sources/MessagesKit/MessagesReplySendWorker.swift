import Foundation
import AppleKit

enum MessagesReplySendACKDetail {
    static let alreadyRestoredVerified = "reply-send-already-restored-clean-verified"
    static let retainedEmptyCancelledVerified = "reply-send-empty-owned-composer-closed-verified"
    static let verificationSource = "ui_clean_state_and_database_correspondence"
    static let attachmentVerificationSource = "ui_clean_state_database_correspondence_and_attachment_content"

    static func isVerified(_ detail: String?) -> Bool {
        detail == alreadyRestoredVerified || detail == retainedEmptyCancelledVerified
    }
}

private struct ReplyPayloadKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// A saved child reply used to identify the panel in a group or a witnessed DM.
struct ReplyThreadWitness: Codable, Equatable, Sendable {
    let childRowID: Int64
    let childGUID: String
    let childIsFromMe: Bool
    let childDigest: String
    // Earlier worker frames carried only group witnesses. Omit this field for them.
    let directChat: Bool?

    init(childRowID: Int64, childGUID: String, childIsFromMe: Bool, childDigest: String, directChat: Bool? = nil) {
        self.childRowID = childRowID
        self.childGUID = childGUID
        self.childIsFromMe = childIsFromMe
        self.childDigest = childDigest
        self.directChat = directChat
    }

    private enum CodingKeys: String, CodingKey {
        case childRowID, childGUID, childIsFromMe, childDigest, directChat
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: ReplyPayloadKey.self)
        guard fields.allKeys.allSatisfy({ CodingKeys(rawValue: $0.stringValue) != nil }) else {
            throw MessagesReplyComposerAXError.invalidPayload
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(childRowID: values.decode(Int64.self, forKey: .childRowID),
                      childGUID: values.decode(String.self, forKey: .childGUID),
                      childIsFromMe: values.decode(Bool.self, forKey: .childIsFromMe),
                      childDigest: values.decode(String.self, forKey: .childDigest),
                      directChat: values.decodeIfPresent(Bool.self, forKey: .directChat))
    }

    /// Native text parts may join discontiguous ranges in display order. Accept a
    /// possible match even when other stored bytes intervene, so ambiguity refuses.
    static func couldDisplay(_ literal: Data, in stored: Data) -> Bool {
        guard !literal.isEmpty, stored.count >= literal.count else { return false }
        return literal.withUnsafeBytes { (needle: UnsafeRawBufferPointer) in
            stored.withUnsafeBytes { (haystack: UnsafeRawBufferPointer) in
                var index = 0
                for byte in haystack where byte == needle[index] {
                    index += 1
                    if index == needle.count { return true }
                }
                return false
            }
        }
    }
}

struct MessagesReplySendRequest: Codable, Equatable, Sendable {
    struct PayloadTooLarge: Error {}

    let chatGUID: String
    let messageGUID: String
    let nativePartIndex: Int
    let nativePartGUID: String?
    let explicitPart: Bool
    let expectedAttachmentGUID: String?
    let directPartDigest: String?
    let directPartRange: NativeMessageParts.UTF16Range?
    let expectedChatRowID: Int64
    let expectedMessageRowID: Int64
    let highwater: Int64
    let expectedParticipantHandles: [String]
    let threadWitness: ReplyThreadWitness?
    let expectedIsFromMe: Bool
    let expectedThreadRelationshipSHA256: String?
    let expectedBodySHA256: String
    let expectedBodyUTF8Length: Int
    let requiredBodyPrefix: String
    let sandboxPrefix: String?
    let text: String?
    let attachmentDraft: MessagesReplyAttachmentDraftEvidence?

    enum CodingKeys: String, CodingKey {
        case chatGUID = "chat_guid"
        case messageGUID = "message_guid"
        case nativePartIndex = "native_part_index"
        case nativePartGUID = "native_part_guid"
        case explicitPart = "explicit_part"
        case expectedAttachmentGUID = "expected_attachment_guid"
        case directPartDigest = "direct_part_digest"
        case directPartRange = "direct_part_range"
        case expectedChatRowID = "expected_chat_rowid"
        case highwater
        case expectedMessageRowID = "expected_message_rowid"
        case expectedParticipantHandles = "expected_participant_handles"
        case threadWitness = "group_witness"
        case expectedIsFromMe = "expected_is_from_me"
        case expectedThreadRelationshipSHA256 = "expected_thread_relationship_sha256"
        case expectedBodySHA256 = "expected_body_sha256"
        case expectedBodyUTF8Length = "expected_body_utf8_length"
        case requiredBodyPrefix = "required_body_prefix"
        case sandboxPrefix = "sandbox_prefix"
        case text
        case attachmentDraft = "attachment_draft"
    }

    init(chatGUID: String,
         messageGUID: String,
         nativePartIndex: Int,
         nativePartGUID: String?,
         expectedChatRowID: Int64,
         expectedMessageRowID: Int64, highwater: Int64,
         expectedParticipantHandles: [String],
         expectedIsFromMe: Bool,
         expectedBodySHA256: String,
         expectedBodyUTF8Length: Int,
         requiredBodyPrefix: String,
         text: String?,
         attachmentDraft: MessagesReplyAttachmentDraftEvidence? = nil,
         expectedThreadRelationshipSHA256: String? = nil,
         explicitPart: Bool = true, expectedAttachmentGUID: String? = nil, directPartDigest: String? = nil, directPartRange: NativeMessageParts.UTF16Range? = nil,
         sandboxPrefix: String? = nil, threadWitness: ReplyThreadWitness? = nil) throws {
        guard !chatGUID.isEmpty, chatGUID.utf8.count <= 512, !chatGUID.utf8.contains(0),
              expectedChatRowID > 0, expectedMessageRowID > 0, highwater >= expectedMessageRowID,
              !expectedParticipantHandles.isEmpty, expectedParticipantHandles.count <= 32,
              expectedParticipantHandles.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 }),
              expectedBodySHA256.hasPrefix("sha256:"), expectedBodySHA256.utf8.count == 71,
              expectedBodyUTF8Length > 0, expectedBodyUTF8Length <= 4096,
              requiredBodyPrefix == TestMode.canonicalSandboxPrefix
        else { throw MessagesReplyComposerAXError.invalidPayload }
        if let guid = expectedAttachmentGUID, guid.isEmpty || guid.utf8.count > 512 {
            throw MessagesReplyComposerAXError.invalidPayload
        }
        if let sandboxPrefix {
            guard !sandboxPrefix.isEmpty, sandboxPrefix.utf8.count <= 512,
                  !sandboxPrefix.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
                throw MessagesReplyComposerAXError.invalidPayload
            }
        }
        if let threadWitness {
            guard (threadWitness.directChat == true ? expectedParticipantHandles.count == 1 : sandboxPrefix == nil),
                  threadWitness.directChat != false, explicitPart, expectedThreadRelationshipSHA256 == nil,
                  threadWitness.childRowID > 0, threadWitness.childRowID <= highwater, threadWitness.childRowID != expectedMessageRowID,
                  !threadWitness.childGUID.isEmpty, threadWitness.childGUID.utf8.count <= 512,
                  !threadWitness.childGUID.utf8.contains(0), !threadWitness.childGUID.utf8.elementsEqual(messageGUID.utf8),
                  threadWitness.childDigest.hasPrefix("sha256:"), threadWitness.childDigest.utf8.count == 71,
                  threadWitness.childDigest != expectedBodySHA256 else { throw MessagesReplyComposerAXError.invalidPayload }
        }
        self.threadWitness = threadWitness
        self.sandboxPrefix = sandboxPrefix
        self.explicitPart = explicitPart
        if let directPartDigest {
            guard threadWitness == nil, directPartDigest.hasPrefix("sha256:"), directPartDigest.utf8.count == 71,
                  directPartDigest.utf8.dropFirst(7).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw MessagesReplyComposerAXError.invalidPayload
            }
        }
        if let span = directPartRange {
            guard threadWitness == nil, span.location >= 0, span.length > 0,
                  span.length <= expectedBodyUTF8Length, span.location <= expectedBodyUTF8Length - span.length else {
                throw MessagesReplyComposerAXError.invalidPayload
            }
        }
        self.directPartRange = directPartRange
        self.directPartDigest = directPartDigest
        self.expectedAttachmentGUID = expectedAttachmentGUID
        if let digest = expectedThreadRelationshipSHA256 {
            guard digest.hasPrefix("sha256:"), digest.utf8.count == 71,
                  digest.utf8.dropFirst(7).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw MessagesReplyComposerAXError.invalidPayload
            }
        }
        switch (text, attachmentDraft) {
        case (.some(let value), nil):
            guard !value.isEmpty, value.utf8.count <= 2048,
                  !value.unicodeScalars.contains("\u{FFFC}") else { throw MessagesReplyComposerAXError.invalidPayload }
        case (nil, .some):
            break
        default:
            throw MessagesReplyComposerAXError.invalidPayload
        }
        try NativeMessagesURL.validate(messageGUID: messageGUID, nativePartIndex: nativePartIndex, nativePartGUID: nativePartGUID)
        self.chatGUID = chatGUID
        self.messageGUID = messageGUID
        self.nativePartIndex = nativePartIndex
        self.nativePartGUID = nativePartGUID
        self.expectedChatRowID = expectedChatRowID
        self.highwater = highwater
        self.expectedMessageRowID = expectedMessageRowID
        self.expectedParticipantHandles = expectedParticipantHandles
        self.expectedIsFromMe = expectedIsFromMe
        self.expectedThreadRelationshipSHA256 = expectedThreadRelationshipSHA256
        self.expectedBodySHA256 = expectedBodySHA256
        self.expectedBodyUTF8Length = expectedBodyUTF8Length
        self.requiredBodyPrefix = requiredBodyPrefix
        self.text = text
        self.attachmentDraft = attachmentDraft
        _ = try workerPayloadData()
    }

    init(from decoder: any Decoder) throws {
        // Ignoring a newer sender's target constraints can broaden a reply.
        let fields = try decoder.container(keyedBy: ReplyPayloadKey.self)
        guard fields.allKeys.allSatisfy({ CodingKeys(rawValue: $0.stringValue) != nil }) else {
            throw MessagesReplyComposerAXError.invalidPayload
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var span: NativeMessageParts.UTF16Range?
        if let values = try c.decodeIfPresent([Int].self, forKey: .directPartRange) {
            guard values.count == 2 else { throw MessagesReplyComposerAXError.invalidPayload }
            span = .init(location: values[0], length: values[1])
        }
        try self.init(chatGUID: c.decode(String.self, forKey: .chatGUID),
                      messageGUID: c.decode(String.self, forKey: .messageGUID),
                      nativePartIndex: c.decode(Int.self, forKey: .nativePartIndex),
                      nativePartGUID: c.decodeIfPresent(String.self, forKey: .nativePartGUID),
                      expectedChatRowID: c.decode(Int64.self, forKey: .expectedChatRowID),
                      expectedMessageRowID: c.decode(Int64.self, forKey: .expectedMessageRowID),
                      highwater: c.decode(Int64.self, forKey: .highwater),
                      expectedParticipantHandles: c.decode([String].self, forKey: .expectedParticipantHandles),
                      expectedIsFromMe: c.decode(Bool.self, forKey: .expectedIsFromMe),
                      expectedBodySHA256: c.decode(String.self, forKey: .expectedBodySHA256),
                      expectedBodyUTF8Length: c.decode(Int.self, forKey: .expectedBodyUTF8Length),
                      requiredBodyPrefix: c.decode(String.self, forKey: .requiredBodyPrefix),
                      text: c.decodeIfPresent(String.self, forKey: .text),
                      attachmentDraft: c.decodeIfPresent(MessagesReplyAttachmentDraftEvidence.self, forKey: .attachmentDraft),
                      expectedThreadRelationshipSHA256: c.decodeIfPresent(String.self, forKey: .expectedThreadRelationshipSHA256),
                      explicitPart: c.decodeIfPresent(Bool.self, forKey: .explicitPart) ?? false,
                      expectedAttachmentGUID: c.decodeIfPresent(String.self, forKey: .expectedAttachmentGUID),
                      directPartDigest: c.decodeIfPresent(String.self, forKey: .directPartDigest),
                      directPartRange: span,
                      sandboxPrefix: c.decodeIfPresent(String.self, forKey: .sandboxPrefix),
                      threadWitness: c.decodeIfPresent(ReplyThreadWitness.self, forKey: .threadWitness))
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(chatGUID, forKey: .chatGUID)
        try c.encode(messageGUID, forKey: .messageGUID)
        try c.encode(nativePartIndex, forKey: .nativePartIndex)
        try c.encodeIfPresent(nativePartGUID, forKey: .nativePartGUID)
        if explicitPart { try c.encode(true, forKey: .explicitPart) }
        try c.encodeIfPresent(expectedAttachmentGUID, forKey: .expectedAttachmentGUID)
        try c.encodeIfPresent(directPartDigest, forKey: .directPartDigest)
        if let span = directPartRange {
            try c.encode([span.location, span.length], forKey: .directPartRange)
        }
        try c.encode(expectedChatRowID, forKey: .expectedChatRowID)
        try c.encode(highwater, forKey: .highwater)
        try c.encode(expectedMessageRowID, forKey: .expectedMessageRowID)
        try c.encode(expectedParticipantHandles, forKey: .expectedParticipantHandles)
        try c.encodeIfPresent(threadWitness, forKey: .threadWitness)
        try c.encode(expectedIsFromMe, forKey: .expectedIsFromMe)
        try c.encodeIfPresent(expectedThreadRelationshipSHA256, forKey: .expectedThreadRelationshipSHA256)
        try c.encode(expectedBodySHA256, forKey: .expectedBodySHA256)
        try c.encode(expectedBodyUTF8Length, forKey: .expectedBodyUTF8Length)
        try c.encode(requiredBodyPrefix, forKey: .requiredBodyPrefix)
        try c.encodeIfPresent(sandboxPrefix, forKey: .sandboxPrefix)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(attachmentDraft, forKey: .attachmentDraft)
    }

    func workerPayloadData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 4096 else { throw PayloadTooLarge() }
        return data
    }

    func probeRequest() throws -> MessagesReplyComposerProbeRequest {
        try MessagesReplyComposerProbeRequest(chatGUID: chatGUID,
                                             messageGUID: messageGUID,
                                             nativePartIndex: nativePartIndex,
                                             nativePartGUID: nativePartGUID,
                                             expectedChatRowID: expectedChatRowID,
                                             expectedMessageRowID: expectedMessageRowID,
                                             expectedParticipantHandles: expectedParticipantHandles,
                                             expectedIsFromMe: expectedIsFromMe,
                                             expectedBodySHA256: expectedBodySHA256,
                                             expectedBodyUTF8Length: expectedBodyUTF8Length,
                                             requiredBodyPrefix: requiredBodyPrefix)
    }
}

struct MessagesReplySendWorkerRegistry: WorkerOperationRegistry, @unchecked Sendable {
    private let driver: any MessagesReplyComposerAXDriving

    init(driver: any MessagesReplyComposerAXDriving = LiveMessagesReplyComposerAXDriver()) {
        self.driver = driver
    }

    func operation(for command: WorkerCommand) -> (any WorkerOperation)? {
        guard command.name == "messages.reply.send",
              let payload = command.payload, payload.count <= 4096,
              let decoded = try? JSONDecoder().decode(MessagesReplySendRequest.self, from: payload), decoded.explicitPart
        else { return nil }
        return MessagesReplySendWorkerOperation(payload: decoded, driver: driver)
    }
}

struct MessagesWorkerRegistry: WorkerOperationRegistry, @unchecked Sendable {
    private let reaction: MessagesReactionWorkerRegistry
    private let reply: MessagesReplySendWorkerRegistry
    private let attachment = MessagesAttachmentRetrievalWorkerRegistry()
    private let edit = MessagesEditWorkerRegistry()
    private let undoSend = MessagesUndoSendWorkerRegistry()

    init(reactionDriver: any MessagesReactionAXDriving = LiveMessagesReactionAXDriver(),
         replyDriver: any MessagesReplyComposerAXDriving = LiveMessagesReplyComposerAXDriver()) {
        self.reaction = MessagesReactionWorkerRegistry(driver: reactionDriver)
        self.reply = MessagesReplySendWorkerRegistry(driver: replyDriver)
    }

    func operation(for command: WorkerCommand) -> (any WorkerOperation)? {
        if command.name == "messages.notify-anyway" { return MessagesNotifyAnywayWorker.operation(for: command) }
        if command.name == "messages.state" { return MessagesStateWorker.operation(for: command) }
        if command.name == "messages.typing" { return MessagesTypingWorker.operation(for: command) }
        if command.name == "messages.undo-send" { return undoSend.operation(for: command) }
        return reaction.operation(for: command) ?? reply.operation(for: command) ?? attachment.operation(for: command) ?? edit.operation(for: command)
            ?? MessagesConversationWorker.operation(for: command)
    }
}

private struct MessagesReplySendWorkerOperation: WorkerOperation, @unchecked Sendable {
    let payload: MessagesReplySendRequest
    let driver: any MessagesReplyComposerAXDriving

    func run(_ request: WorkerRequest, deadline: WorkerDeadline) throws -> WorkerOperationResult {
        let target = MessagesReplyWorkerTarget(databasePath: ChatDB.defaultPath())
        let store = ReplyDispatchObservation()
        var failurePrefix = "reply-pre-return:"
        let automation = MessagesReplyComposerAXAutomation(driver: driver,
            onChooserActionMaySubmit: { failurePrefix = "reply-post-chooser:" },
            confirmStore: { try store.confirmUnchanged(target.databasePath, $0) },
            checkStoreBeforeSend: { limit in
                try store.checkBeforeSend(target: target, request: payload, deadline: limit)
            },
            onSendStarted: {
                store.markSendStarted()
                failurePrefix = "reply-post-return:"
            })
        let outcome = try automation.send(payload, deadline: deadline, bindingCheck: { bound in
            try target.validate(payload, deadline: bound, checkingBindingOnly: true, replyDispatch: store)
        }, dispatchTargetCheck: { limit in
            try target.validate(payload, deadline: limit, reservingReplySlot: true, replyDispatch: store)
        }) { checkDeadline in
            try target.validate(payload, deadline: checkDeadline, replyDispatch: store)
        }
        switch outcome {
        case .ack(let detail): return WorkerOperationResult(.ack, detail: detail)
        case .refused(let detail): return .refused(failurePrefix + detail)
        case .failed(let detail): return .failed(failurePrefix + detail)
        }
    }
}
