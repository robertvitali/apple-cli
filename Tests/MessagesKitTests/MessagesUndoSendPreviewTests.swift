import ArgumentParser
import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite struct MessagesUndoSendPreviewTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_010)

    private func fixture(text: String = "apple-cli-test text", indexSeparator: Bool = true,
                         encoding: ChatFixture.UTF16Encoding? = nil) throws -> ChatFixture {
        let fx = try ChatFixture(utf16Encoding: encoding)
        let value = NSMutableAttributedString(string: text + " \u{fffc}")
        value.addAttribute(.init("__kIMMessagePartAttributeName"), value: NSNumber(value: 0),
                           range: NSRange(location: 0, length: text.utf16.count + (indexSeparator ? 1 : 0)))
        value.addAttribute(.init("__kIMMessagePartAttributeName"), value: NSNumber(value: 1),
                           range: NSRange(location: text.utf16.count + 1, length: 1))
        value.addAttribute(.init("__kIMFileTransferGUIDAttributeName"), value: "a10",
                           range: NSRange(location: text.utf16.count + 1, length: 1))
        try fx.insertMessage(rowid: 60, guid: "synthetic-preview", attributedBody:
            NSArchiver.archivedData(withRootObject: value), chatRowid: 3,
            date: 800_000_000_000_000_000, cacheHasAttachments: true)
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER;
            ALTER TABLE message ADD COLUMN date_edited INTEGER;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET is_from_me=1,is_sent=1,date_edited=0,date_retracted=0 WHERE ROWID=60;
            INSERT INTO message_attachment_join VALUES(60,10);
            UPDATE attachment SET filename='/synthetic/apple-cli-test-file.txt' WHERE ROWID=10;
            """)
        return fx
    }

    private func targetSnapshot(_ fx: ChatFixture, part: Int = 0) throws -> MessagesUndoSendTargetSnapshot.Snapshot {
        try MessagesUndoSendTargetSnapshot.read(databasePath: fx.path, chat: .rowid(3), message: .rowid(60),
            partIndex: part, deadline: .millisecondsFromNow(5000), now: { now })
    }

    private func read(_ fx: ChatFixture, part: Int = 0, sandbox: Bool = true,
                      recipient: String = "+12125550100", prefix: String = "apple-cli-test",
                      execute: Bool = false) throws -> MessagesUndoSendTargetSnapshot.Snapshot {
        try MessagesUndoSendPreview.read(databasePath: fx.path, chat: .rowid(3), message: .rowid(60),
            partIndex: part, gate: .init(willExecute: execute, sandboxActive: sandbox,
                sandboxPrefix: prefix, allowedRecipients: [recipient]),
            deadline: .millisecondsFromNow(5000), now: { now })
    }

    @Test(arguments: [43, 45], ["fixture;B", ";B", "fixture;", "one;+;two", ";"])
    func refusesChatIdentifierThatLosesBytesAtDispatch(_ style: Int, _ identifier: String) throws {
        let db = try fixture()
        try db.exec("UPDATE chat SET style=\(style), chat_identifier='\(identifier)' WHERE ROWID=3")
        #expect(throws: MessagesUndoSendPreview.Failure.rejected(.ambiguousChatIdentifier, sandboxDenied: false)) {
            try read(db, sandbox: false)
        }
        // A fullwidth semicolon survives the registry handoff as literal UTF-8.
        try db.exec("UPDATE chat SET chat_identifier='fixture；B' WHERE ROWID=3")
        #expect(try read(db, sandbox: false).part.observation.identity.chatStyle == Int64(style))
    }

    @Test(arguments: ["SMS", "RCS", "imessage", "iMessage ", ""])
    func refusesConflictingStoredChatService(_ service: String) throws {
        let db = try fixture()
        try db.exec("UPDATE chat SET service_name='iMessage' WHERE ROWID=3")
        let before = try read(db)
        try db.exec("UPDATE chat SET service_name='\(service)' WHERE ROWID=3")
        #expect(throws: MessagesUndoSendPreview.Failure.rejected(.unsupportedService, sandboxDenied: false)) {
            try read(db)
        }
        let after = try MessagesUndoSendPostSnapshot.read(databasePath: db.path,
            chat: .rowid(3), message: .rowid(60), deadline: .millisecondsFromNow(5000))
        #expect(try MessagesUndoSendTransition.assess(before: before, after: after,
            deadline: .millisecondsFromNow(5000)) == .unverified(.identity))
    }

    @Test(arguments: ["chat_identifier", "account", "account_guid"])
    func routeDriftRefusesRevalidationAndRetractionEvidence(_ field: String) throws {
        let db = try fixture()
        try db.exec("ALTER TABLE message ADD account; ALTER TABLE message ADD account_guid;")
        let table = field == "chat_identifier" ? "chat" : "message"
        let row = field == "chat_identifier" ? 3 : 60
        let update = "UPDATE \(table) SET \(field)="
        let whereRow = " WHERE ROWID=\(row)"
        try db.exec(update + "CAST(x'c3a9' AS TEXT)" + whereRow)
        let before = try read(db)
        #expect(try MessagesUndoSendRevalidation.matches(before, read(db)))
        try db.exec(update + "CAST(x'65cc81' AS TEXT)" + whereRow)
        #expect(try !MessagesUndoSendRevalidation.matches(before, read(db)))
        let after = try MessagesUndoSendPostSnapshot.read(databasePath: db.path,
            chat: .rowid(3), message: .rowid(60), deadline: .millisecondsFromNow(5000))
        #expect(try MessagesUndoSendTransition.assess(before: before, after: after,
                deadline: .millisecondsFromNow(5000)) == .unverified(.identity))
        try db.exec(update + "NULL" + whereRow)
        #expect(try !MessagesUndoSendRevalidation.matches(before, read(db)))
        try db.exec(update + "x'c3a9'" + whereRow)
        #expect(throws: (any Error).self) { try read(db) }
    }

    @Test(arguments: [0, 1], [false, true])
    func verifiesPersistedSubjectOnlyWithBoundNativeOwnership(_ selected: Int, reversed: Bool) throws {
        let fx = try fixture()
        // With indices 1 then 0, Messages puts the subject in a separate native item.
        let indices = reversed ? [1, 0] : [0, 1]
        let carriesSubject = !reversed && selected == 0
        let marker: [String: Any] = [
            "rp": [selected], "otr": [String(indices[0]): ["lo": 0, "le": 1], String(indices[1]): ["lo": 1, "le": 1]]
        ]
        let metadata = try PropertyListSerialization.data(fromPropertyList: marker, format: .binary, options: 0)
        func body(_ text: String, indices: [Int]) -> String {
            let value = NSMutableAttributedString(string: text)
            for (offset, index) in indices.enumerated() {
                value.addAttribute(.init("__kIMMessagePartAttributeName"), value: NSNumber(value: index),
                                   range: NSRange(location: offset, length: 1))
            }
            return NSArchiver.archivedData(withRootObject: value).map { String(format: "%02x", $0) }.joined()
        }
        // One subject uses decomposed UTF-8. Its composed spelling must not compare equal.
        try fx.exec("""
            DELETE FROM message_attachment_join WHERE message_id=60;
            UPDATE message SET subject=CAST(X'65cc81' AS TEXT),text=NULL,
                attributedBody=X'\(body("AB", indices: indices))' WHERE ROWID=60;
            """)
        let before = try read(fx, part: selected, sandbox: false)
        let original = Data([0x65, 0xcc, 0x81])
        #expect(before.part.observation.subjectUTF8 == .value(original))
        let address = "p:\(selected)/synthetic-preview"
        let observed = MessagesUndoSendTransition.NativeSubjectObservation(
            partGUID: address, messageSubjectUTF8: original, hasSubject: carriesSubject)
        let deadline = WorkerDeadline.millisecondsFromNow(5000)
        try fx.exec("""
            UPDATE message SET message_summary_info=X'\(metadata.map { String(format: "%02x", $0) }.joined())',
                date_edited=date+1, attributedBody=X'\(body(selected == indices[0] ? "B" : "A", indices: [1 - selected]))'
                WHERE ROWID=60;
            """)
        for (sql, succeeds) in [("NULL", carriesSubject), ("CAST(X'65cc81' AS TEXT)", !carriesSubject),
                                ("CAST(X'c3a9' AS TEXT)", false), ("''", false), ("X'65cc81'", false),
                                ("CAST(X'ff' AS TEXT)", false)] {
            try fx.exec("UPDATE message SET subject=\(sql) WHERE ROWID=60")
            let after = try MessagesUndoSendPostSnapshot.read(databasePath: fx.path, chat: .rowid(3),
                message: .rowid(60), deadline: deadline)
            let result = try MessagesUndoSendTransition.assess(before: before, after: after,
                nativeSubject: observed, deadline: deadline)
            #expect(result == (succeeds ? .verified : .unverified(.subject)))
            #expect(try MessagesUndoSendTransition.assess(before: before, after: after,
                deadline: deadline) == .unverified(.subject))
            for stale in [
                MessagesUndoSendTransition.NativeSubjectObservation(partGUID: "p:\(1 - selected)/synthetic-preview",
                    messageSubjectUTF8: original, hasSubject: carriesSubject),
                .init(partGUID: address, messageSubjectUTF8: Data(), hasSubject: carriesSubject)
            ] {
                #expect(try MessagesUndoSendTransition.assess(before: before, after: after,
                    nativeSubject: stale, deadline: deadline) == .unverified(.subject))
            }
        }
    }

    @Test func revalidatesExactSubjectBytesAndRefusesInvalidStorage() throws {
        let fx = try fixture()
        let absent = try read(fx)
        try fx.exec("UPDATE message SET subject='' WHERE ROWID=60")
        let empty = try read(fx)
        #expect(empty.part.observation.subjectUTF8 == .value(Data()))
        #expect(!MessagesUndoSendRevalidation.matches(absent, empty))
        try fx.exec("UPDATE message SET subject=CAST(X'65cc81' AS TEXT) WHERE ROWID=60")
        let decomposed = try read(fx)
        try fx.exec("UPDATE message SET subject=CAST(X'c3a9' AS TEXT) WHERE ROWID=60")
        #expect(try !MessagesUndoSendRevalidation.matches(decomposed, read(fx)))
        for invalid in ["X'41'", "CAST(X'ff' AS TEXT)"] {
            try fx.exec("UPDATE message SET subject=\(invalid) WHERE ROWID=60")
            #expect(throws: MessagesUndoSendPreview.Failure.rejected(.invalidSubject, sandboxDenied: false)) { try read(fx) }
        }
        try fx.exec("ALTER TABLE message DROP COLUMN subject")
        #expect(throws: MessagesUndoSendObservation.Failure.unsupportedSchema) { try read(fx) }
        try fx.exec("ALTER TABLE message ADD COLUMN subject TEXT GENERATED ALWAYS AS ('') VIRTUAL")
        #expect(throws: MessagesUndoSendObservation.Failure.unsupportedSchema) { try read(fx) }
    }

    @Test(arguments: [0, 1], [
        "schedule_type=2, schedule_state=2",
        "schedule_type=NULL", "schedule_state=NULL",
        "schedule_type=-1", "schedule_state=-1",
        "schedule_type=4294967298, schedule_state=2", "schedule_state=4",
        "schedule_state=2.5", "schedule_type='unexpected'"
    ])
    func refusesScheduledCancellationOrUnknownRoute(part: Int, assignment: String) throws {
        let fx = try fixture()
        try fx.exec("UPDATE message SET \(assignment) WHERE ROWID=60")
        #expect(throws: MessagesUndoSendPreview.Failure.rejected(.unsupportedSchedule, sandboxDenied: false)) {
            try read(fx, part: part)
        }
    }

    @Test(arguments: ["schedule_type", "schedule_state"])
    func refusesMissingOrGeneratedScheduleEvidence(_ field: String) throws {
        let fx = try fixture()
        try fx.exec("ALTER TABLE message DROP COLUMN \(field)")
        #expect(throws: MessagesUndoSendObservation.Failure.unsupportedSchema) { try read(fx) }
        try fx.exec("ALTER TABLE message ADD COLUMN \(field) INTEGER GENERATED ALWAYS AS (0) VIRTUAL")
        #expect(throws: MessagesUndoSendObservation.Failure.unsupportedSchema) { try read(fx) }
    }

    @Test func bindsScheduleEvidenceAcrossFreshReads() throws {
        let fx = try fixture()
        let ordinary = try read(fx)
        try fx.exec("UPDATE message SET schedule_type=2, schedule_state=3 WHERE ROWID=60")
        let previouslyScheduled = try read(fx)
        #expect(!MessagesUndoSendRevalidation.matches(ordinary, previouslyScheduled))
        #expect(MessagesUndoSendRevalidation.matches(previouslyScheduled, previouslyScheduled))
        let after = try MessagesUndoSendPostSnapshot.read(databasePath: fx.path,
            chat: .rowid(3), message: .rowid(60), deadline: .millisecondsFromNow(5000))
        #expect(try MessagesUndoSendTransition.assess(before: ordinary, after: after,
            deadline: .millisecondsFromNow(5000)) == .unverified(.storage))
    }

    @Test func attachmentTableWithNamesakeTriggerPreservesExactPart() throws {
        let fx = try fixture()
        try fx.exec("CREATE TRIGGER attachment AFTER DELETE ON attachment BEGIN SELECT 1; END")
        let capture = try read(fx, part: 1)
        #expect(capture.part.observation.identity.messageRowid == 60)
        #expect(capture.part.selectedPart.index == 1)
        #expect(capture.selectedAttachment?.guid == Data("a10".utf8))
    }

    @Test(arguments: [0, 1]) func acceptsLabeledExactParts(_ part: Int) throws {
        let fx = try fixture()
        let capture = try read(fx, part: part)
        #expect(capture.part.observation.identity.messageRowid == 60)
        #expect(capture.part.selectedPart.index == part)
    }

    @Test(arguments: [0, 2])
    func refusesRepeatedNativeTargetEvenWhenFragmentsFormSandboxLabel(_ repeated: Int) throws {
        let fx = try fixture()
        let body = NSMutableAttributedString(string: "")
        for (index, text) in [(repeated, "apple-"), (1, "apple-cli-test neighbor"), (repeated, "cli-test tail")] {
            body.append(NSAttributedString(string: text, attributes: [
                .init("__kIMMessagePartAttributeName"): NSNumber(value: index)
            ]))
        }
        let archive = NSArchiver.archivedData(withRootObject: body)
        let hex = archive.map { String(format: "%02x", $0) }.joined()
        try fx.exec("""
            DELETE FROM message_attachment_join WHERE message_id=60;
            UPDATE message SET attributedBody=X'\(hex)', text=NULL WHERE ROWID=60;
            """)
        try storeSummary(["otr": [String(repeated): ["lo": 0, "le": 6], "1": ["lo": 6, "le": 23]]], in: fx)
        for sandbox in [true, false] {
            #expect(throws: MessagesUndoSendPart.Failure.invalidMapping) {
                try read(fx, part: repeated, sandbox: sandbox)
            }
            let raw = try targetSnapshot(fx, part: 1)
            #expect(raw.part.selectedTextFragments == ["apple-cli-test neighbor"])
            #expect(!MessagesUndoSendRevalidation.matches(raw, raw))
            for execute in [false, true] {
                #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) {
                    try read(fx, part: 1, sandbox: sandbox, execute: execute)
                }
            }
        }
    }

    @Test(arguments: ["\u{feff}B", "B\u{feff}C", "B"])
    func projectedTextMustSurviveStrictNativeDecoding(_ survivor: String) throws {
        let fx = try fixture()
        let label = "apple-cli-test text"
        let body = NSMutableAttributedString(string: label + survivor)
        let key = NSAttributedString.Key("__kIMMessagePartAttributeName")
        body.addAttribute(key, value: NSNumber(value: 0), range: NSRange(location: 0, length: label.utf16.count))
        body.addAttribute(key, value: NSNumber(value: 1),
                          range: NSRange(location: label.utf16.count, length: survivor.utf16.count))
        let data = NSArchiver.archivedData(withRootObject: body)
        let hex = data.map { String(format: "%02x", $0) }.joined()
        try fx.exec("DELETE FROM message_attachment_join WHERE message_id=60")
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)', text=NULL WHERE rowid=60")
        let expected = survivor.unicodeScalars.first?.value != 0xfeff
        let before = try targetSnapshot(fx)
        let fresh = try targetSnapshot(fx)
        #expect(MessagesUndoSendRevalidation.matches(before, fresh) == expected)
        for execute in [false, true] {
            if expected {
                #expect(try read(fx, execute: execute).part.selectedPart.index == 0)
            } else {
                #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) {
                    try read(fx, execute: execute)
                }
            }
        }
    }

    @Test func soleNonzeroPartCannotLeaveUnmappedTextAfterRetraction() throws {
        let fx = try fixture()
        let label = "apple-cli-test text"
        let value = NSMutableAttributedString(string: label + " trailing")
        value.addAttribute(.init("__kIMMessagePartAttributeName"), value: NSNumber(value: 1),
                           range: NSRange(location: 0, length: label.utf16.count))
        let data = NSArchiver.archivedData(withRootObject: value)
        let hex = data.map { String(format: "%02x", $0) }.joined()
        try fx.exec("DELETE FROM message_attachment_join WHERE message_id=60")
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)', text=NULL WHERE rowid=60")
        let raw = try targetSnapshot(fx, part: 1)
        #expect(!MessagesUndoSendRevalidation.matches(raw, raw))
        for execute in [false, true] {
            #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) {
                try read(fx, part: 1, execute: execute)
            }
        }
    }

    @Test func unreadableRetainedAttributesRefusePreparationInBothPostures() throws {
        let fx = try fixture()
        let valid = NSMutableAttributedString(string: "apple-cli-test text")
        let full = NSRange(location: 0, length: valid.length)
        valid.addAttributes([.init("__kIMMessagePartAttributeName"): NSNumber(value: 0),
                             .init("synthetic-opaque-a"): "first", .init("synthetic-opaque-b"): "second"], range: full)
        var data = NSArchiver.archivedData(withRootObject: valid)
        let field = try #require(data.range(of: Data("synthetic-opaque-b".utf8)))
        data.replaceSubrange(field, with: Data("synthetic-opaque-a".utf8))
        let hex = data.map { String(format: "%02x", $0) }.joined()
        try fx.exec("DELETE FROM message_attachment_join WHERE message_id=60")
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)', text=NULL WHERE rowid=60")
        let raw = try targetSnapshot(fx)
        #expect(raw.part.selectedPart.index == 0)
        #expect(!MessagesUndoSendRevalidation.matches(raw, raw))
        for execute in [false, true] {
            #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) { try read(fx, execute: execute) }
        }
    }

    @Test func refusesPartZeroWhenAnUnindexedSeparatorSharesItsNativeAddress() throws {
        let fx = try fixture(indexSeparator: false)
        #expect(throws: MessagesUndoSendPart.Failure.invalidMapping) { try read(fx, part: 0) }
        #expect(try read(fx, part: 1).selectedAttachment?.rowid == 10)
    }

    @Test func fileCannotBorrowTextOrDirectoryLabel() throws {
        let fx = try fixture()
        try fx.exec("UPDATE attachment SET filename='/apple-cli-test-folder/unlabeled.txt' WHERE ROWID=10")
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx, part: 1) }
        #expect(try read(fx).part.selectedPart.index == 0)
    }

    @Test(arguments: ["/private/unlabeled\0/apple-cli-test-file", "/private/apple-cli-test-file\0more",
                      "/private/apple-cli-test-dir/", "/private/apple-cli-test-dir//"])
    func malformedPathCannotAuthorizeAttachment(_ path: String) throws {
        let fx = try fixture()
        let hex = path.utf8.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE attachment SET filename=CAST(X'\(hex)' AS TEXT) WHERE ROWID=10")
        for execute in [false, true] {
            #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) {
                try read(fx, part: 1, execute: execute)
            }
        }
        #expect(try read(fx).part.selectedPart.index == 0)
    }

    @Test(arguments: [".", ".."])
    func directoryReferencesCannotServeAsFileLabels(_ component: String) throws {
        let fx = try fixture()
        try fx.exec("UPDATE attachment SET filename='/private/\(component)' WHERE ROWID=10")
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) {
            try read(fx, part: 1, prefix: ".")
        }
    }

    @Test func attachmentLabelUsesExactPOSIXLeaf() throws {
        let fx = try fixture()
        for path in ["apple-cli-test-file", "~/Library/Messages/Attachments/apple-cli-test-file"] {
            try fx.exec("UPDATE attachment SET filename='\(path)' WHERE ROWID=10")
            #expect(try read(fx, part: 1).selectedAttachment?.rowid == 10)
        }
        // A combining mark after the slash is the first scalar of the leaf.
        try fx.exec("UPDATE attachment SET filename='apple-cli-test-dir/\u{0301}file' WHERE ROWID=10")
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx, part: 1) }
        #expect(try read(fx, part: 1, prefix: "\u{0301}file").selectedAttachment?.rowid == 10)
    }

    @Test func textCannotBorrowFileLabel() throws {
        let fx = try fixture(text: "unlabeled")
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx) }
        #expect(try read(fx, part: 1).part.selectedPart.index == 1)
    }

    @Test(arguments: ["", "() - .", "other@example.com", "+12125550101", "@example.com"])
    func refusesMissingInvalidOrDifferentRecipient(_ recipient: String) throws {
        let fx = try fixture()
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx, recipient: recipient) }
    }

    @Test(arguments: [
        ("\u{0085}+12125550100", "+12125550100"),
        ("+12125550100", "+12125550100\n"),
        ("user\u{0080}@example.com", "user\u{0080}@example.com")
    ])
    func controlCharactersCannotAuthorizeEitherPart(_ participant: String, _ allowed: String) throws {
        let fx = try fixture()
        let hex = participant.utf8.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE handle SET id=CAST(X'\(hex)' AS TEXT) WHERE ROWID=1")
        for part in [0, 1] {
            let args = try MessagesUndoSendArguments.parse(["--chat-rowid", "3", "--message-rowid", "60",
                                                           "--part-index", String(part)])
            for execute in [false, true] {
                let gate = MessagesWriteGuard.Gate(willExecute: execute, sandboxActive: true, allowedRecipients: [allowed])
                do {
                    _ = try args.resolve(databasePath: fx.path, gate: gate, now: { now })
                    Issue.record("control-bearing recipient passed the Undo Send preview")
                } catch let error as AppleError {
                    #expect(error.type == AppleErrorType.safetyViolation)
                    #expect(error.sandbox == true)
                }
            }
        }
    }

    @Test func generatedOwnershipCannotMakeAnIncomingMessageEligible() throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE message RENAME COLUMN is_from_me TO stored_owner;
            UPDATE message SET stored_owner=0 WHERE ROWID=60;
            ALTER TABLE message ADD COLUMN is_from_me INTEGER GENERATED ALWAYS AS (1) VIRTUAL;
            """)
        #expect(throws: MessagesUndoSendObservation.Failure.unsupportedSchema) {
            try read(fx)
        }
        #expect(throws: MessagesUndoSendObservation.Failure.unsupportedSchema) {
            try MessagesUndoSendPostSnapshot.read(databasePath: fx.path, chat: .rowid(3),
                message: .rowid(60), deadline: .millisecondsFromNow(5000))
        }
    }

    @Test func generatedRecipientCannotAuthorizeAnotherHandle() throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE handle RENAME COLUMN id TO stored_address;
            UPDATE handle SET stored_address='+12125550199' WHERE ROWID=1;
            ALTER TABLE handle ADD COLUMN id TEXT GENERATED ALWAYS AS ('+12125550100') VIRTUAL;
            """)
        #expect(throws: MessagesUndoSendIdentity.Failure.unsupportedSchema) {
            try read(fx)
        }
    }

    @Test func unrelatedGeneratedColumnsPreserveEligibility() throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE handle ADD COLUMN extra TEXT GENERATED ALWAYS AS (id) VIRTUAL;
            ALTER TABLE message ADD COLUMN extra INTEGER GENERATED ALWAYS AS (is_from_me) VIRTUAL;
            """)
        #expect(try read(fx).part.selectedPart.index == 0)
    }

    private func storeSummary(_ value: [String: Any], in fx: ChatFixture) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        let hex = data.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET message_summary_info=X'\(hex)' WHERE rowid=60")
    }

    private var originalRanges: [String: [String: Int]] {
        let textLength = "apple-cli-test text ".utf16.count
        return ["0": ["lo": 0, "le": textLength], "1": ["lo": textLength, "le": 1]]
    }

    @Test func editedPreparationRequiresCompleteOriginalPartRanges() throws {
        let fx = try fixture()
        try fx.exec("UPDATE message SET date_edited=date+1 WHERE rowid=60")
        let summaries: [[String: Any]?] = [
            nil, [:], ["otr": ["0": ["lo": 0, "le": 1]]],
            ["otr": ["0": ["lo": 0, "le": 2], "1": ["lo": 1, "le": 2]]],
            ["otr": originalRanges, "ep": [2]], ["otr": originalRanges, "opaque": Double.infinity],
            ["otr": originalRanges, "ep": [0]]
        ]
        for (index, summary) in summaries.enumerated() {
            if let summary { try storeSummary(summary, in: fx) }
            let expected = index == summaries.count - 1
            let baseline = try targetSnapshot(fx)
            #expect(MessagesUndoSendRevalidation.matches(baseline, baseline) == expected)
            for execute in [false, true] {
                if expected {
                    #expect(try read(fx, execute: execute).part.selectedPart.index == 0)
                } else {
                    #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) {
                        try read(fx, execute: execute)
                    }
                }
            }
        }
    }

    @Test func preparationRequiresVerifiableBaselineTimestamps() throws {
        let fx = try fixture()
        try storeSummary(["otr": originalRanges], in: fx)
        let cases: [(edited: String, retracted: String, eligible: Bool)] = [
            ("0", "0", true), ("800000001000000000", "0", true),
            ("NULL", "0", false), ("'bad'", "0", false), ("1.5", "0", false),
            ("-1", "0", false), ("800000001", "0", false),
            ("799999999000000000", "0", false),
            ("0", "1", false), ("0", "NULL", false), ("0", "X'30'", false)
        ]
        for sample in cases {
            try fx.exec("UPDATE message SET date_edited=\(sample.edited),date_retracted=\(sample.retracted) WHERE rowid=60")
            let raw = try targetSnapshot(fx)
            #expect(MessagesUndoSendRevalidation.matches(raw, raw) == sample.eligible)
            for execute in [false, true] {
                if sample.eligible {
                    #expect(try read(fx, execute: execute).part.selectedPart.index == 0)
                } else {
                    #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) {
                        try read(fx, execute: execute)
                    }
                }
            }
        }
    }

    @Test func futureEditCannotEstablishPreparationEligibility() throws {
        let fx = try fixture()
        try storeSummary(["otr": originalRanges], in: fx)
        try fx.exec("UPDATE message SET date_edited=800000011000000000 WHERE rowid=60")
        for execute in [false, true] {
            #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) {
                try read(fx, execute: execute)
            }
        }
    }

    @Test func reservesBothPostSummaryDecodesBeforeAcceptingMetadata() throws {
        let fx = try fixture()
        let part = try targetSnapshot(fx).part
        var bytes = NativeEditContextDecoder.Budget()
        bytes.plist.remainingBytes = 2 * 1_048_576
        var visits = NativeEditContextDecoder.Budget()
        visits.plist.remainingVisits = 2 * 16_384
        try storeSummary(["fixture": Data(repeating: 1, count: 32)], in: fx)
        let retained = try targetSnapshot(fx).part
        for var budget in [bytes, visits] {
            let ready = try MessagesUndoSendSummaryTransition.canVerifyRetraction(retained,
                budget: &budget, checkpoint: {})
            #expect(!ready)
        }
        var standard = NativeEditContextDecoder.Budget()
        #expect(try MessagesUndoSendSummaryTransition.canVerifyRetraction(part,
            budget: &standard, checkpoint: {}))
    }

    @Test func acceptsFormattedAllowedPhone() throws {
        let fx = try fixture()
        #expect(try read(fx, recipient: "+1 (212) 555-0100").part.selectedPart.index == 0)
    }

    @Test(arguments: ["59", "60", "60.5", "'60junk'", "X'3630'"])
    func rechecksConversationMembershipAfterDispatch(_ messageID: String) throws {
        let fx = try fixture()
        let before = try read(fx)
        try fx.exec("INSERT INTO chat_message_join VALUES(1,\(messageID))")
        let after = try MessagesUndoSendPostSnapshot.read(databasePath: fx.path, chat: .rowid(3),
            message: .rowid(60), deadline: .millisecondsFromNow(5000))
        let result = try MessagesUndoSendTransition.assess(before: before, after: after,
            deadline: .millisecondsFromNow(5000))
        let unrelated = messageID == "59"
        #expect(result == (unrelated ? .unverified(.unchanged) : .unverified(.membership)))
        let fresh = try targetSnapshot(fx)
        #expect(MessagesUndoSendRevalidation.matches(before, fresh) == unrelated)
    }

    @Test(arguments: [false, true])
    func sharedMessageCannotQualifyForExecutionOrVerification(switchOtherChat: Bool) throws {
        let fx = try fixture()
        try fx.exec("INSERT INTO chat_message_join VALUES(1,60)")
        let before = try targetSnapshot(fx)
        if switchOtherChat {
            try fx.exec("UPDATE chat_message_join SET chat_id=2 WHERE chat_id=1 AND message_id=60")
        }
        for execute in [false, true] {
            #expect(throws: MessagesUndoSendTargetSnapshot.Failure.ineligible) {
                try read(fx, sandbox: false, execute: execute)
            }
        }
        let fresh = try targetSnapshot(fx)
        #expect(!MessagesUndoSendRevalidation.matches(before, fresh))
        let after = try MessagesUndoSendPostSnapshot.read(databasePath: fx.path,
            chat: .rowid(3), message: .rowid(60), deadline: .millisecondsFromNow(5000))
        #expect(try MessagesUndoSendTransition.assess(before: before, after: after,
            deadline: .millisecondsFromNow(5000)) == .unverified(.membership))
    }

    @Test(arguments: ["60", "'60junk'", "60.5"])
    func sandboxRequiresExclusiveConversationMembership(otherMessageID: String) throws {
        let fx = try fixture()
        // Another chat's unrelated message does not affect the chosen target.
        try fx.exec("INSERT INTO chat_message_join VALUES(1,59)")
        for part in [0, 1] {
            #expect(try read(fx, part: part).part.selectedPart.index == part)
        }

        try fx.exec("INSERT INTO chat_message_join VALUES(1,\(otherMessageID))")
        for part in [0, 1] {
            let args = try MessagesUndoSendArguments.parse([
                "--chat-guid", "iMessage;-;+12125550100", "--message-guid", "synthetic-preview",
                "--part-index", String(part)
            ])
            for execute in [false, true] {
                let gate = MessagesWriteGuard.Gate(willExecute: execute, sandboxActive: true,
                                                    allowedRecipients: ["+12125550100"])
                do {
                    _ = try args.resolve(databasePath: fx.path, gate: gate, now: { now })
                    Issue.record("sandbox accepted a message with another possible conversation membership")
                } catch let error as AppleError {
                    #expect(error.type == AppleErrorType.safetyViolation)
                    #expect(error.sandbox == true)
                }
            }
            #expect(try targetSnapshot(fx, part: part).part.selectedPart.index == part)
        }
    }

    @Test(arguments: ["participant", "chat", "message", "both", "second conversation"])
    func nativeNumericMembershipCannotHideAnExtraEdge(_ edge: String) throws {
        let fx = try fixture()
        // BLOB affinity preserves the storage class of each inserted key.
        try fx.exec("""
            ALTER TABLE chat_message_join RENAME TO original_messages;
            CREATE TABLE chat_message_join(chat_id BLOB, message_id BLOB);
            INSERT INTO chat_message_join SELECT chat_id,message_id FROM original_messages;
            ALTER TABLE chat_handle_join RENAME TO original_handles;
            CREATE TABLE chat_handle_join(chat_id BLOB, handle_id BLOB);
            INSERT INTO chat_handle_join SELECT chat_id,handle_id FROM original_handles;
            INSERT INTO chat_message_join VALUES('2e2', '2e2');
            INSERT INTO chat_handle_join VALUES('2e2', 2);
            """)
        #expect(try read(fx).part.selectedPart.index == 0)
        switch edge {
        case "participant": try fx.exec("INSERT INTO chat_handle_join VALUES('.3e1', 2)")
        case "chat": try fx.exec("INSERT INTO chat_message_join VALUES('.3e1', 60)")
        case "message": try fx.exec("INSERT INTO chat_message_join VALUES(3, '6e1')")
        case "both": try fx.exec("INSERT INTO chat_message_join VALUES('.3e1', '6e1')")
        default: try fx.exec("INSERT INTO chat_message_join VALUES(1, '6e1')")
        }

        for part in [0, 1] {
            if edge == "second conversation" {
                #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx, part: part) }
                #expect(try targetSnapshot(fx, part: part).part.selectedPart.index == part)
            } else {
                #expect(throws: MessagesUndoSendIdentity.Failure.invalidTarget) { try read(fx, part: part) }
                #expect(throws: MessagesUndoSendIdentity.Failure.invalidTarget) {
                    try MessagesUndoSendPostSnapshot.read(databasePath: fx.path, chat: .rowid(3),
                        message: .rowid(60), deadline: .millisecondsFromNow(5000))
                }
            }
        }
    }

    @Test func sandboxCannotBeBypassedByExecutionPosture() throws {
        let fx = try fixture(text: "unlabeled")
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx, execute: true) }
        #expect(try read(fx, sandbox: false).part.selectedPart.index == 0)
    }

    @Test func refusesGroupAndEmptyPrefix() throws {
        let fx = try fixture()
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx, prefix: "") }
        try fx.exec("UPDATE chat SET style=43 WHERE ROWID=3")
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) { try read(fx) }
    }

    @Test func cancellationPrecedesDatabaseAccess() throws {
        #expect(throws: WorkerProtocolError.cancelled) {
            try MessagesUndoSendPreview.read(databasePath: "/not-a-database", chat: .rowid(3),
                message: .rowid(60), partIndex: 0,
                gate: .init(willExecute: false, sandboxActive: true, allowedRecipients: []),
                deadline: .millisecondsFromNow(5000), isCancelled: { true })
        }
    }

    @Test(arguments: [0, 1]) func argumentResolutionPreservesDatabaseAndExactPart(_ index: Int) throws {
        let fx = try fixture()
        let before = try Data(contentsOf: URL(fileURLWithPath: fx.path))
        let arguments = try MessagesUndoSendArguments.parse([
            "--chat-guid", "iMessage;-;+12125550100", "--message-guid", "synthetic-preview",
            "--part-index", String(index)])
        let capture = try arguments.resolve(databasePath: fx.path,
            gate: .init(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550100"]),
            now: { now })
        #expect(capture.part.observation.identity.chatRowid == 3)
        #expect(capture.part.observation.identity.messageRowid == 60)
        #expect(capture.part.selectedPart.index == index)
        #expect((capture.selectedAttachment != nil) == (index == 1))
        #expect(try Data(contentsOf: URL(fileURLWithPath: fx.path)) == before)
    }

    @Test func argumentBoundaryPreservesSandboxErrorMetadata() throws {
        let fx = try fixture()
        let arguments = try MessagesUndoSendArguments.parse([
            "--chat-rowid", "3", "--message-rowid", "60", "--part-index", "0"])
        do {
            _ = try arguments.resolve(databasePath: fx.path,
                gate: .init(willExecute: false, sandboxActive: true, allowedRecipients: ["+12125550101"]),
                now: { now })
            Issue.record("unauthorized recipient passed the argument boundary")
        } catch let error as AppleError {
            #expect(error.type == "safety_violation")
            #expect(error.sandbox == true)
            #expect(!error.message.contains("+12125550100"))
            #expect(!error.message.contains(fx.path))
        }
    }

    @Test func argumentBoundaryDistinguishesMissingAndExpiredTargets() throws {
        let fx = try fixture()
        for (id, time, expectedCode) in [(Int64(999), now, Int32(65)),
                                        (Int64(60), now.addingTimeInterval(120), Int32(64))] {
            let arguments = try MessagesUndoSendArguments.parse([
                "--chat-rowid", "3", "--message-rowid", String(id), "--part-index", "0"])
            do {
                _ = try arguments.resolve(databasePath: fx.path,
                    gate: .init(willExecute: false, sandboxActive: false, allowedRecipients: []), now: { time })
                Issue.record("invalid target passed the argument boundary")
            } catch let error as AppleError {
                #expect(error.exitCode == expectedCode)
                #expect(error.sandbox == nil)
                #expect(!error.message.contains(fx.path))
            }
        }
    }

    @Test func disjointEditedPartCannotProduceVerifiedRetraction() throws {
        let fx = try fixture()
        func setBody(_ text: String, indices: [Int], edit: Int) throws {
            let body = NSMutableAttributedString(string: text)
            for (offset, index) in indices.enumerated() {
                body.addAttribute(.init("__kIMMessagePartAttributeName"), value: NSNumber(value: index),
                                  range: NSRange(location: offset, length: 1))
            }
            let hex = NSArchiver.archivedData(withRootObject: body).map { String(format: "%02x", $0) }.joined()
            try fx.exec("UPDATE message SET attributedBody=X'\(hex)', text=NULL, date_edited=date+\(edit) WHERE ROWID=60")
        }
        try fx.exec("DELETE FROM message_attachment_join WHERE message_id=60")
        let ranges = ["2": ["lo": 0, "le": 1], "1": ["lo": 1, "le": 1]]
        try setBody("ABA", indices: [2, 1, 2], edit: 1)
        try storeSummary(["otr": ranges, "ep": [2]], in: fx)
        let before = try targetSnapshot(fx, part: 2)
        #expect(!before.canVerifyBaseline)
        try setBody("B", indices: [1], edit: 2)
        try storeSummary(["otr": ranges, "ep": [2], "rp": [2]], in: fx)
        let after = try MessagesUndoSendPostSnapshot.read(databasePath: fx.path, chat: .rowid(3),
            message: .rowid(60), deadline: .millisecondsFromNow(5000))
        let result = try MessagesUndoSendTransition.assess(before: before, after: after,
            deadline: .millisecondsFromNow(5000))
        #expect(result == .unverified(.metadata))
    }

    @Test(arguments: [false, true])
    func numericOwnerExhaustionIsDistinctFromAbsence(byGUID: Bool) throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE chat RENAME TO original_chat;
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, guid, style INTEGER);
            INSERT INTO chat(ROWID,guid,style) SELECT ROWID,guid,style FROM original_chat;
            UPDATE chat SET guid='123' WHERE ROWID=3;
            CREATE INDEX test_chat_guid ON chat(guid);
            """)
        let args = try MessagesUndoSendArguments.parse([
            byGUID ? "--chat-guid" : "--chat-rowid", byGUID ? "123" : "3",
            "--message-rowid", "60", "--part-index", "1"])
        let gate = MessagesWriteGuard.Gate(willExecute: false, sandboxActive: false, allowedRecipients: [])
        #expect(try args.resolve(databasePath: fx.path, gate: gate, now: { now }).part.selectedPart.index == 1)
        try fx.exec("""
            WITH RECURSIVE series(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM series WHERE i<33)
            INSERT INTO chat(guid) SELECT 123.0 + i * 1e-12 FROM series;
            """)
        do {
            _ = try args.resolve(databasePath: fx.path, gate: gate, now: { now })
            Issue.record("exhausted lookup accepted")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.validation)
            #expect(error.message.contains("candidate limit"))
        }
    }

    @Test func eligibilityIsRecheckedAfterPolicyReads() throws {
        let fx = try fixture()
        var observations = 0
        #expect(throws: MessagesUndoSendPreview.Failure.rejected(.expired, sandboxDenied: false)) {
            try MessagesUndoSendPreview.read(databasePath: fx.path, chat: .rowid(3), message: .rowid(60),
                partIndex: 1, gate: .init(willExecute: false, sandboxActive: true,
                    allowedRecipients: ["+12125550100"]), deadline: .millisecondsFromNow(5000), now: {
                    observations += 1
                    return observations == 1 ? now : now.addingTimeInterval(120)
                })
        }
        #expect(observations == 2)
    }

    @Test(arguments: [
        "INSERT INTO chat_message_join VALUES(1,CAST('6e1' AS BLOB))",
        "INSERT INTO chat_handle_join VALUES(CAST('3e0' AS BLOB),1)",
        "INSERT INTO chat_message_join VALUES(3,'6e1')",
        "INSERT INTO chat_message_join VALUES(1,'6e1')",
        "INSERT INTO chat_handle_join VALUES('.3e1',1)",
        "INSERT INTO message_attachment_join VALUES('6e1',10)",
        "INSERT INTO message_attachment_join VALUES(CAST('6e1' AS BLOB),10)",
        "INSERT INTO message_attachment_join VALUES(60,'1e1')",
        "INSERT INTO message_attachment_join VALUES(60,10)"
    ])
    func refusesAliasedOrDuplicateMembership(_ sql: String) throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE chat_message_join RENAME TO original_messages;
            CREATE TABLE chat_message_join(chat_id BLOB, message_id BLOB);
            INSERT INTO chat_message_join SELECT * FROM original_messages;
            ALTER TABLE chat_handle_join RENAME TO original_handles;
            CREATE TABLE chat_handle_join(chat_id BLOB, handle_id BLOB);
            INSERT INTO chat_handle_join SELECT * FROM original_handles;
            ALTER TABLE message_attachment_join RENAME TO original_attachments;
            CREATE TABLE message_attachment_join(message_id BLOB, attachment_id BLOB);
            INSERT INTO message_attachment_join SELECT * FROM original_attachments;
            INSERT INTO message_attachment_join VALUES('2e2',10);
            """)
        #expect(try read(fx, part: 1).selectedAttachment?.rowid == 10)
        try fx.exec(sql)
        for sandbox in [false, true] {
            #expect(throws: (any Error).self) {
                try read(fx, part: 1, sandbox: sandbox)
            }
        }
    }

    @Test(arguments: [
        ("chat", "iMessage;-;+12125550100"),
        ("message", "synthetic-preview"),
        ("attachment", "a10")
    ])
    func shadowedRowidCannotConcealDuplicateGUID(_ table: String, _ guid: String) throws {
        let fx = try fixture()
        try fx.exec("""
            ALTER TABLE \(table) RENAME COLUMN ROWID TO physical_id;
            ALTER TABLE \(table) ADD COLUMN ROWID INTEGER;
            UPDATE \(table) SET ROWID=_rowid_;
            """)
        #expect(try read(fx, part: 1).selectedAttachment?.rowid == 10)
        try fx.exec("INSERT INTO \(table)(ROWID,guid) VALUES(NULL,'\(guid)')")
        #expect(throws: (any Error).self) {
            try read(fx, part: 1, sandbox: false)
        }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian])
    func preservesExactAttachmentIdentityAndLabelInUTF16(_ encoding: ChatFixture.UTF16Encoding) throws {
        let fx = try fixture(encoding: encoding)
        let leaf = "apple-cli-test-cafe\u{0301}.txt"
        try fx.exec("UPDATE attachment SET filename='/synthetic/\(leaf)' WHERE ROWID=10")
        let capture = try read(fx, part: 1, prefix: leaf)
        #expect(capture.selectedAttachment?.rowid == 10)
        #expect(capture.selectedAttachment?.guid == Data("a10".utf8))
        #expect(throws: MessagesUndoSendPreview.Failure.sandboxViolation) {
            try read(fx, part: 1, prefix: "apple-cli-test-caf\u{00e9}.txt")
        }
    }
}
