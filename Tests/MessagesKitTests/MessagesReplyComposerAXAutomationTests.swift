import Foundation
import CoreFoundation
import AppKit
import SQLite3
import Testing
import TestSupport
@testable import AppleKit
@testable import MessagesKit

private var fileUnverified: MessagesReplyComposerAXOutcome { .refused("reply-attachment-draft-unverified") }
private var restoredAck: MessagesReplyComposerAXOutcome { .ack(SendDetail.alreadyRestoredVerified) }
private typealias Driver = FakeReplyDriver
private typealias Node = FakeReplyNode
private typealias Composer = MessagesReplyComposerAXAutomation
private typealias Deadline = WorkerDeadline
private typealias SendDetail = MessagesReplySendACKDetail
private typealias AXFailure = MessagesReplyComposerAXError
private func attachmentNode() -> Node {
    Node(roleValue: "AXImage", identifierValue: "attachment")
}

private func fiveSec() -> Deadline { .millisecondsFromNow(5_000) }

@Suite("Messages reply composer probe AX automation")
struct MessagesReplyComposerAXAutomationTests {

    @Test func verifiedChooserBuildRequiresBothIdentities() {
        #expect(MessagesReplyChooserBuild.supportsStaging(osBuild: "26B131", messagesBuild: "1491.200.101.1.4"))
        #expect(!MessagesReplyChooserBuild.supportsStaging(osBuild: "26B132", messagesBuild: "1491.200.101.1.4"))
        #expect(!MessagesReplyChooserBuild.supportsStaging(osBuild: "26B131", messagesBuild: "1491.200.101.1.5"))
        #expect(!MessagesReplyChooserBuild.supportsStaging(osBuild: nil, messagesBuild: nil))
    }

    @Test(arguments: [false, true], [1, 2])
    func buildDriftRefusesOpenOrSend(group: Bool, check: Int) throws {
        let (_, payload) = try groupCase(file: true)
        let input = group ? payload : try sendRequest(attachmentDraft: payload.attachmentDraft)
        let result = try mockFile(input: input, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
            driver.buildMismatch = check
        }) { _ in }
        #expect(result.opens == check - 1 && result.presses == 0)
    }

    @Test(arguments: [true, false])
    func folderReadCannotRedirectReturn(duringVeto: Bool) throws {
        var focused = true, keys = 0
        #expect(throws: AXFailure.targetDrift) {
            try postReplyChooserKeyPair(deadline: fiveSec(), beforePosting: { focused = !duringVeto }, confirm: {
                try verifyReplyChooserFolder("dir", focus: {
                    if !focused { throw AXFailure.targetDrift }
                }, value: { focused = false; return "dir" })
            }, down: { keys += 1 }, up: { keys += 1 })
        }
        #expect(keys == 0)
    }

    @Test func folderReturnChecksFocusLast() throws {
        var steps = ""
        try postReplyChooserKeyPair(deadline: fiveSec(), beforePosting: { steps += "veto " }, confirm: {
            try verifyReplyChooserFolder("dir", focus: { steps += "focus " }, value: { steps += "path "; return "dir" })
        }, down: { steps += "down " }, up: { steps += "up" })
        #expect(steps == "veto focus path focus down up")
    }

    @Test func sameFieldPathChangeDuringSheetWalkRefusesConfirmation() throws {
        var path = "/tmp/first"
        try verifyReplyChooserFolder(path, focus: {}, value: { path })
        #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
            try verifyReplyChooserFolder("/tmp/first", focus: { path = "/tmp/second" }, value: { path })
        }
    }

    @Test func folderPathIsWrittenOnlyToItsIdentifiedAndFocusedField() throws {
        var writes = 0
        for (identified, app, system) in [(2, 1, 1), (1, 2, 2), (1, 1, 2)] {
            #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
                try writeReplyChooserFolder(retained: 1, identified: identified, applicationFocus: app, systemFocus: system) {
                    writes += 1
                }
            }
        }
        #expect(writes == 0)
        try writeReplyChooserFolder(retained: 1, identified: 1, applicationFocus: 1, systemFocus: 1) { writes += 1 }
        #expect(writes == 1)
    }

    @Test func delayedPathFieldMustRemainUnique() throws {
        var field: Int?
        #expect(try replyPathField([], retained: &field) == nil)
        #expect(try replyPathField([1], retained: &field) == 1)
        for changed in [[], [2], [1, 2]] {
            #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
                _ = try replyPathField(changed, retained: &field)
            }
        }
    }

    @Test func onlyTheActiveColumnMaySelectTheReplyFile() {
        let folder = URL(fileURLWithPath: "/tmp/staged", isDirectory: true)
        let fixture = folder.appendingPathComponent("fixture.txt")
        let separate = folder.appendingPathComponent("other.txt")
        #expect(replyChooserColumnURLsMatch([folder, fixture], file: fixture))
        let ancestor = folder.deletingLastPathComponent()
        #expect(replyChooserColumnURLsMatch([ancestor, folder, fixture], file: fixture))
        #expect(!replyChooserColumnURLsMatch([folder, ancestor, fixture], file: fixture))
        #expect(!replyChooserColumnURLsMatch([folder, folder, fixture], file: fixture))
        #expect(!replyChooserColumnURLsMatch([fixture, separate], file: fixture))
        #expect(!replyChooserColumnURLsMatch([separate, fixture], file: fixture))
        #expect(!replyChooserColumnURLsMatch([fixture, fixture], file: fixture))
    }

    @Test func detachedChooserListCannotAuthorizeOpen() {
        let retained = MessagesReplyChooserFileRow(list: 1, row: 2, file: 3)
        let replacement = MessagesReplyChooserFileRow(list: 4, row: 2, file: 3)
        #expect(retained.permitsOpen(current: retained, selected: [2]))
        #expect(!retained.permitsOpen(current: nil, selected: [2]))
        #expect(!retained.permitsOpen(current: replacement, selected: [2]))
        #expect(!retained.permitsOpen(current: retained, selected: [2, 5]))
    }

    @Test(arguments: ["changed-row", "changed-url", "multiple", "unchanged", "detach", "deselect", "url", "late-url"])
    func chooserRechecksFileAfterSheetInspection(change: String) {
        let retained = MessagesReplyChooserFileRow(list: 1, row: 2, file: 3)
        var selection = [2]
        #expect(retained.permitsOpen(current: retained, selected: selection))
        var active = true, sameURL = true, resolved = false
        let matches = retained.stillSelected(activeRow: {
            if change == "deselect" { selection = [4] }
            resolved = true
            if change == "url" { sameURL = false }
            return active ? retained : nil
        }, exactURL: { file in
            if change == "changed-row" { selection = [4] }
            if change == "multiple" { selection.append(4) }
            return sameURL && file == 3 && change != "changed-url"
        }, selectedRows: { list in
            #expect(list == 1)
            if change == "detach" { active = false }
            if resolved && change == "late-url" { sameURL = false }
            return selection
        })
        #expect(matches == (change == "unchanged"))
    }

    @Test(arguments: ["column", "row", "file"])
    func detachedChooserSelectionCannotOpenEvenIfTheOldElementsStillAnswer(change: String) throws {
        let retained = MessagesReplyChooserFileRow(list: 1, row: 2, file: 3)
        let replacement = MessagesReplyChooserFileRow(list: change == "column" ? 4 : 1,
                                                      row: change == "row" ? 5 : 2,
                                                      file: change == "file" ? 6 : 3)
        let result = try mockFile(configure: { driver, _ in
            driver.finalChooserSelection = {
                retained.stillSelected(activeRow: { replacement }, exactURL: { $0 == 3 }, selectedRows: { _ in [2] })
            }
        }) { _ in }
        #expect(result.opens == 0 && result.presses == 0)
    }

    @Test func chooserStopsOnFirstFocusMismatchAfterDismissal() throws {
        var reads = 0
        func focus() -> Bool { reads += 1; return reads > 1 }
        #expect(try !replyChooserRestored(sheets: [1], original: 1, focus: focus))
        for replacement in [[2], [1, 2]] {
            #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
                _ = try replyChooserRestored(sheets: replacement, original: 1, focus: focus)
            }
        }
        #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
            _ = try replyChooserRestored(sheets: [], original: 1, focus: focus)
        }
        #expect(reads == 1)
    }

    @Test func chooserRequiresOriginalFieldInBothFocusReads() {
        let replyField = 1, otherComposerField = 2
        #expect(replyChooserFocusMatches(field: replyField, application: replyField, system: replyField))
        #expect(!replyChooserFocusMatches(field: replyField, application: replyField, system: nil))
        #expect(!replyChooserFocusMatches(field: replyField, application: otherComposerField, system: otherComposerField))
        #expect(!replyChooserFocusMatches(field: replyField, application: replyField, system: otherComposerField))
    }

    @Test func clipboardCopiedAfterOpenStopsFileSend() throws {
        var clipboard: FakeMessagesClipboard?
        let result = try mockFile(configure: { _, board in
            clipboard = board
        }, beforePress: { _ in
            clipboard?.metadataIsEmpty = false
        }) { _ in }
        #expect(result.presses == 0)
        #expect(result.clipboard.metadataIsEmpty == false)
        #expect(result.clipboard.publicationOptions.isEmpty)
        #expect(result.clipboard.readCount == 0)
    }

    private let scratch = ScratchDirs("reply-composer-probe")

    private func request(phase: String = "replyInspect",
                         participantHandles: [String] = ["+12125550100"],
                         isFromMe: Bool = false,
                         body: String = "apple-cli-test target",
                         requiredBodyPrefix: String = "apple-cli-test") throws -> MessagesReplyComposerProbeRequest {
        try MessagesReplyComposerProbeRequest(chatGUID: "iMessage;-;+12125550100",
                                             messageGUID: "message-guid",
                                             nativePartIndex: 2,
                                             nativePartGUID: "p:2/message-guid",
                                             phase: phase,
                                             expectedChatRowID: 3,
                                             expectedMessageRowID: 70,
                                             expectedParticipantHandles: participantHandles,
                                             expectedIsFromMe: isFromMe,
                                             expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: body).value,
                                             expectedBodyUTF8Length: body.utf8.count,
                                             requiredBodyPrefix: requiredBodyPrefix)
    }


    private func testAX(_ driver: Driver,
                              onReturn: @escaping () throws -> Void) -> Composer {
        Composer(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in try onReturn() })
    }

    private func sendRequest(
        messageGUID: String = "message-guid",
        text: String = "apple-cli-test reply",
        handles: [String] = ["+12125550100"],
        witness: ReplyThreadWitness? = nil,
        directPartDigest: String? = nil,
        directPartRange: NativeMessageParts.UTF16Range? = nil,
        body: String = "apple-cli-test target",
        attachmentDraft: MessagesReplyAttachmentDraftEvidence? = nil
    ) throws -> MessagesReplySendRequest {
        try MessagesReplySendRequest(chatGUID: "iMessage;-;+12125550100",
                                     messageGUID: messageGUID,
                                     nativePartIndex: 2,
                                     nativePartGUID: "p:2/\(messageGUID)",
                                     expectedChatRowID: 3,
                                     expectedMessageRowID: 70, highwater: max(70, witness?.childRowID ?? 0),
                                     expectedParticipantHandles: handles,
                                     expectedIsFromMe: false,
                                     expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: body).value,
                                     expectedBodyUTF8Length: body.utf8.count,
                                     requiredBodyPrefix: "apple-cli-test",
                                     text: attachmentDraft == nil ? text : nil,
                                     attachmentDraft: attachmentDraft, directPartDigest: directPartDigest, directPartRange: directPartRange, threadWitness: witness)
    }

    @Test(arguments: [false, true], ["replace", "extra", "unnamed", "other"])
    func directSendRefusesUnrelatedOrAmbiguousPartBeforeDraft(file: Bool, layout: String) throws {
        func selectUnrelatedBubble(_ driver: Driver) {
            let id = layout == "unnamed" ? nil : layout == "other" ? "Other" : "CKBalloonTextView"
            let bubble = Node(roleValue: "AXTextArea", identifierValue: id)
            bubble.bubbleText = "unrelated conversation target"
            bubble.parentNode = driver.message
            if layout != "replace" { driver.message.staticChildren.append(bubble) }
            else { driver.message.staticChildren = [bubble] }
        }
        if file {
            let result = try mockFile(configure: { driver, _ in
                selectUnrelatedBubble(driver)
            }) { _ in }
            #expect(result.opens == 0 && result.presses == 0)
            #expect(result.driver.message.performed.isEmpty)
        } else {
            let driver = FakeReplyDriver()
            selectUnrelatedBubble(driver)
            var returns = 0
            _ = try testAX(driver) { returns += 1 }.send(sendRequest(), deadline: fiveSec())
            #expect(returns == 0)
            #expect(driver.message.performed.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func witnessedFileSubmitsOnceInDirectAndGroupThreads(direct: Bool) throws {
        let witness = try ReplyThreadWitness(childRowID: 71, childGUID: "child-guid", childIsFromMe: false,
            childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "previous group reply").value,
            directChat: direct ? true : nil)
        let request = try sendRequest(witness: witness, attachmentDraft: attachmentDraftPayload().1)
        let result = try mockFile(input: request, configure: { driver, _ in
            _ = addPanel(in: driver)
        }) { _ in }
        #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        #expect(result.driver.openCount == 1)
        #expect(result.opens == 1 && result.presses == 1)
        #expect(result.clipboard.current.items == result.clipboard.original.items)
    }

    @Test(arguments: ["root-K", "root-\u{212A}"])
    func threadWitnessComparesGUIDBytes(childGUID: String) throws {
        let root = "root-K"
        let witness = try ReplyThreadWitness(childRowID: 71, childGUID: childGUID, childIsFromMe: false,
            childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "existing child").value)
        if root.utf8.elementsEqual(childGUID.utf8) {
            #expect(throws: AXFailure.invalidPayload) {
                try sendRequest(messageGUID: root, witness: witness)
            }
        } else {
            let request = try sendRequest(messageGUID: root, witness: witness)
            #expect(request.threadWitness?.childGUID.utf8.elementsEqual(childGUID.utf8) == true)
        }
    }

    private func dbFixture(encoding: ChatFixture.UTF16Encoding? = nil, selectedText: String = "apple-cli-test target") throws -> ChatFixture {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1")
        let text = "apple-cli-test target"
        try fx.insertMessage(rowid: 70, guid: "message-guid", text: text,
                             attributedBody: replyNativeArchive(text, [(replyNativePartKey, NSNumber(value: 2), replyRange(text, selectedText))]),
                             chatRowid: 3, date: fx.base + 10)
        return fx
    }

    @Test func oneReplyActionInspectsCleansAndAcks() throws {
        let driver = FakeReplyDriver()
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .ack(MessagesReplyComposerProbeDetail.verified))
        #expect(driver.message.performed == ["Name:Reply\nTarget:0x0\nSelector:(null)"])
        #expect(driver.replyTranscript.performed == ["AXCancel"])
        #expect(driver.replyVisible == false)
    }


    @Test func sendInsertsExactTextAndAcknowledgesAlreadyRestoredWithoutCancel() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
            driver.replyVisible = false
        }).send(sendRequest(text: "apple-cli-test cafe\u{0301}"), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .ack(MessagesReplySendACKDetail.alreadyRestoredVerified))
        #expect(returnPresses == 1)
        #expect(driver.replyBody.bodyText == "apple-cli-test cafe\u{0301}")
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: [false, true])
    func sendTextRetainsExactMainTranscriptAfterInsertion(retainEmptyReply: Bool) throws {
        let driver = FakeReplyDriver()
        driver.replyBody.onSetValue = { [driver] _ in
            driver.replyWindowChildrenOverride = { [driver] in
                [driver.mainTranscript, driver.replyTranscript, driver.replyBody]
            }
        }
        var returnPresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, deadline in
            returnPresses += 1
            if retainEmptyReply {
                try driver.replyBody.setValue("", deadline: deadline)
            } else {
                driver.replyVisible = false
            }
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(returnPresses == 1)
        if retainEmptyReply {
            #expect(outcome == .refused("reply-composer-cleanup-failed"))
        } else {
            #expect(outcome == .ack(SendDetail.alreadyRestoredVerified))
        }
        #expect(driver.replyVisible == retainEmptyReply)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: [true, false], ["missing", "other", "false"])
    func postSendWaitsForOriginalComposerFocusWithoutRepeatingReturn(focusReturns: Bool, state: String) throws {
        let driver = FakeReplyDriver()
        var presses = 0, starts = 0
        let automation = Composer(driver: driver, readinessPause: { _ in
            if presses == 1 && focusReturns {
                driver.normalBody.focusedValue = true
                driver.appFocusedOverride = nil
            }
        }, onSendStarted: { starts += 1 }, sendReturnKey: { _, _ in
            presses += 1
            driver.replyVisible = false
            driver.normalBody.focusedValue = state == "missing" ? nil : state == "other"
            if state == "other" { driver.appFocusedOverride = driver.replyBody }
        })
        let outcome = try automation.send(sendRequest(), deadline: fiveSec())
        if focusReturns { #expect(driver.normalBody.focusedValue == true && driver.appFocusedOverride == nil) }
        #expect(outcome == (focusReturns ? restoredAck
                                         : .refused("reply-composer-ownership-drift")))
        #expect(starts == 1 && presses == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: [false, true])
    func focusLossDuringRestoredDraftReadVetoesAck(parent: Bool) throws {
        let driver = Driver()
        var presses = 0, reads = 0
        func arm() {
            driver.normalBody.onBodyEvidenceRead = {
                reads += 1
                if reads == 2 { driver.appFocusedOverride = driver.replyBody }
            }
        }
        defer { driver.normalBody.onBodyEvidenceRead = nil }
        let worker = testAX(driver) {
            presses += 1
            driver.replyVisible = false
            arm()
        }
        if parent {
            let state = try worker.captureStartingDraftSafetyState(request(), deadline: fiveSec())
            arm()
            #expect(throws: AXFailure.replyComposerOwnershipDrift) {
                _ = try worker.verifyCleanReplyState(request(), original: state, deadline: fiveSec())
            }
        } else {
            let result = try worker.send(sendRequest(), deadline: fiveSec())
            #expect(result == .refused("reply-composer-ownership-drift"))
        }
        #expect(reads >= 2 && presses == (parent ? 0 : 1))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func clipboardSnapshotStopsBeforeReadingANewOwner() throws {
        let clipboard = FakeMessagesClipboard()
        let deadline = fiveSec()
        #expect(throws: Error.self) { _ = try clipboard.snapshot(ownerCount: clipboard.changeCount + 1, deadline: deadline) }
        #expect(clipboard.readCount == 0)
        clipboard.mutateOnNextRead = true
        #expect(throws: Error.self) { _ = try clipboard.snapshot(ownerCount: clipboard.changeCount, deadline: deadline) }
        #expect(clipboard.readCount == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func retainedDirectPanelSkipsCleanupScan(file: Bool, witnessed: Bool) throws {
        let witness = try ReplyThreadWitness(childRowID: 71, childGUID: "child-guid", childIsFromMe: false,
            childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "previous group reply").value,
            directChat: true)
        let request = try sendRequest(witness: witnessed ? witness : nil,
                                      attachmentDraft: file ? attachmentDraftPayload().1 : nil)
        var submissions = 0, cleanupScans = 0
        if file {
            let result = try mockFile(retainEmptyAfterSend: true, input: request, configure: { driver, _ in
                if witnessed { _ = addPanel(in: driver) }
            }, fullDatabaseCheck: {
                if submissions > 0 { cleanupScans += 1 }
            }, afterPress: { _ in submissions += 1 }) { _ in }
            #expect(result.presses == 1)
            #expect(result.driver.noPanelAction && result.driver.replyVisible)
            #expect(result.outcome == .refused("reply-composer-cleanup-failed"))
        } else {
            let driver = FakeReplyDriver()
            if witnessed { _ = addPanel(in: driver) }
            let automation = testAX(driver) {
                submissions += 1
                driver.replyBody.applyBodyText("")
            }
            let result = try automation.send(request, deadline: fiveSec()) {
                if submissions > 0 { cleanupScans += 1 }
            }
            #expect(driver.noPanelAction && driver.replyVisible)
            #expect(result == .refused("reply-composer-cleanup-failed"))
        }
        #expect(submissions == 1 && cleanupScans == 0)
    }

    @Test func directSendLeavesRetainedEmptyComposerOpen() throws {
        let driver = FakeReplyDriver()
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, deadline in
            try driver.replyBody.setValue("", deadline: deadline)
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-cleanup-failed"))
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible)
    }

    @Test(arguments: ["replacement-main", "third-transcript", "missing-target", "foreign-target", "missing-action", "reparent-body", "reparent-reply"])
    func sendTextPreservesDraftWhenRetainedOwnershipChanges(kind: String) throws {
        let driver = FakeReplyDriver()
        let replacement = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView")
        let container = FakeReplyNode(roleValue: "AXGroup")
        driver.replyBody.onSetValue = { [driver] value in
            guard !value.isEmpty else { return }
            var children = [driver.mainTranscript, driver.replyTranscript, driver.replyBody]
            switch kind {
            case "replacement-main": children[0] = replacement
            case "third-transcript": children.append(replacement)
            case "missing-target": driver.mainTranscript.staticChildren = []
            case "foreign-target": driver.message.processIdentifierValue = 999
            case "missing-action": driver.message.actionNames = []
            case "reparent-body":
                container.staticChildren = [driver.replyBody]
                children[2] = container
            default:
                container.staticChildren = [driver.replyTranscript]
                children[1] = container
            }
            driver.replyWindowChildrenOverride = { children }
        }
        var returnPresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test reply")
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendTextPreservesInsertedDraftWithMainTranscriptRetained() throws {
        let driver = FakeReplyDriver()
        driver.replyBody.onSetValue = { [driver] value in
            driver.replyWindowChildrenOverride = { [driver] in
                [driver.mainTranscript, driver.replyTranscript, driver.replyBody]
            }
            if !value.isEmpty { driver.loseAppFocusForOneRead() }
        }
        var returnPresses = 0
        let outcome = try testAX(driver, onReturn: {
            returnPresses += 1
        }).send(sendRequest(), deadline: fiveSec())
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test reply")
        #expect(driver.noPanelAction)
        #expect(driver.replyVisible)
    }

    @Test func failedInsertionDoesNotReacquireCleanupAuthority() throws {
        let driver = FakeReplyDriver()
        let bubble = try #require(driver.replyTranscript.staticChildren.first)
        var reads = 0, returns = 0
        driver.replyBody.onSetValue = { value in
            if !value.isEmpty {
                bubble.onBubble = { reads += 1 }
                throw AXFailure.axFailure
            }
        }
        _ = try testAX(driver) { returns += 1 }.send(sendRequest(), deadline: fiveSec())
        #expect(returns == 0 && driver.replyBody.bodyText.isEmpty)
        #expect(reads == 0 && driver.noPanelAction && driver.replyVisible)
    }

    @Test func sendPostDispatchEmptyCancelRefusesIfBodyChangesDuringActionRead() throws {
        let driver = FakeReplyDriver()
        let (_, group) = try groupCase(file: false)
        _ = addPanel(in: driver)
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { [driver] _, deadline in
            try driver.replyBody.setValue("", deadline: deadline)
            driver.replyTranscript.onActionsRead = { [driver] in
                driver.replyBody.applyBodyText("apple-cli-test changed")
            }
        }).send(group, deadline: fiveSec())
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
        #expect(driver.noPanelAction)
        #expect(driver.replyVisible == true)
        #expect(driver.replyBody.bodyText == "apple-cli-test changed")
    }



    @Test func sendPostDispatchEmptyCancelRefusesIfAttachmentAppearsDuringActionRead() throws {
        let driver = FakeReplyDriver()
        let (_, group) = try groupCase(file: false)
        _ = addPanel(in: driver)
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { [driver] _, deadline in
            try driver.replyBody.setValue("", deadline: deadline)
            driver.replyTranscript.onActionsRead = { [driver] in
                driver.replyBody.staticChildren.append(FakeReplyNode(roleValue: "AXImage"))
            }
        }).send(group, deadline: fiveSec())
        #expect(outcome == .refused("reply-composer-attachment-evidence"))
        #expect(driver.noPanelAction)
        #expect(driver.replyVisible == true)
    }

    @Test func sendPostDispatchEmptyCancelRefusesIfModalAppearsDuringActionRead() throws {
        let driver = FakeReplyDriver()
        let (_, group) = try groupCase(file: false)
        _ = addPanel(in: driver)
        let modal = FakeReplyNode(roleValue: "AXSheet")
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { [driver] _, deadline in
            try driver.replyBody.setValue("", deadline: deadline)
            driver.replyTranscript.onActionsRead = { [driver] in
                driver.extraWindowChildren = [modal]
            }
        }).send(group, deadline: fiveSec())
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(driver.noPanelAction)
        #expect(driver.replyVisible == true)
    }

    @Test func sendPostDispatchEmptyCancelRefusesIfBodyChangesDuringFinalControlRead() throws {
        let driver = FakeReplyDriver()
        let (_, group) = try groupCase(file: false)
        _ = addPanel(in: driver)
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { [driver] _, deadline in
            try driver.replyBody.setValue("", deadline: deadline)
            driver.replyTranscript.onActionsRead = { [driver] in
                driver.replyBody.onControlRead = { [driver] in
                    driver.replyBody.applyBodyText("apple-cli-test changed")
                }
            }
        }).send(group, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
        #expect(driver.replyBody.bodyText == "apple-cli-test changed")
    }

    @Test func directSendPreservesPanelAfterTransientTextClears() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        var pauses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { [driver] _ in
            pauses += 1
            if pauses == 1 { driver.replyBody.applyBodyText("") }
        }, sendReturnKey: { [driver] _, _ in
            returnPresses += 1
            driver.replyBody.applyBodyText("apple-cli-test transient")
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
        #expect(returnPresses == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible)
    }

    @Test func sendBoundsPersistentRetainedComposerTextAfterOneReturnWithoutClearing() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { [driver] _, _ in
            returnPresses += 1
            driver.replyBody.applyBodyText("apple-cli-test persistent")
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
        #expect(returnPresses == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
        #expect(driver.replyBody.bodyText == "apple-cli-test persistent")
    }

    @Test func sendRefusesWrongAppRootFocusBeforeReturnAndPreservesComposer() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.appFocusedOverride = driver.message
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText.isEmpty)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test func sendAllowsSystemFocusMismatchWhenAppRootFocusIsExactBody() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.focusedOverride = driver.message
        driver.appFocusedOverride = driver.replyBody
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { [driver] _, _ in
            returnPresses += 1
            driver.replyVisible = false
            driver.appFocusedOverride = driver.normalBody
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .ack(MessagesReplySendACKDetail.alreadyRestoredVerified))
        #expect(returnPresses == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesMissingAppRootFocusBeforeReturnAndPreservesComposer() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.appFocusAvailable = false
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText.isEmpty)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendMapsAppRootFocusAXFailureToCleanupStage() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.appFocusError = MessagesReactionAXError.axFailure
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesWrongAppRootFocusedBodyBeforeReturnAndPreservesComposer() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.appFocusedOverride = driver.message
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText.isEmpty)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesAppRootFocusedElementWithWrongPIDBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        let foreign = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
        foreign.processIdentifierValue = 999
        foreign.parentNode = driver.window
        driver.appFocusedOverride = foreign
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesAppRootFocusedElementWithWrongWindowBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        let otherWindow = FakeReplyNode(roleValue: "AXWindow")
        let foreign = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
        foreign.parentNode = otherWindow
        driver.appFocusedOverride = foreign
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesPreFocusFrontmostDriftBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.frontmostResults = [false]
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesPostFocusFrontmostDriftBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.frontmostResults = [true, false]
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesFocusDriftDuringFinalAttachmentScanBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        var afterPreSendActionRead = false
        var attachmentReadsAfterAction = 0
        driver.replyTranscript.onActionsRead = { afterPreSendActionRead = true }
        driver.replyBody.onLinkedElementsRead = { [driver] in
            guard afterPreSendActionRead, driver.replyBody.bodyText == sendRequestText else { return }
            attachmentReadsAfterAction += 1
            if attachmentReadsAfterAction == 6 { driver.appFocusedOverride = driver.message }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesFocusDriftDuringFinalModalScanBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        var afterPreSendActionRead = false
        var windowReadsAfterAction = 0
        driver.replyTranscript.onActionsRead = { afterPreSendActionRead = true }
        driver.window.onChildrenRead = { [driver] in
            guard afterPreSendActionRead, driver.replyVisible, driver.replyBody.bodyText == sendRequestText else { return }
            windowReadsAfterAction += 1
            if windowReadsAfterAction == 5 { driver.appFocusedOverride = driver.message }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesProcessDriftAfterAppRootFocusBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.onAppFocusRead = { [weak driver] in driver?.processAvailable = false }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: [false, true], ["focus", "ancestry"])
    func textInsertionRequiresFocusAndAncestryAfterTheFinalEmptyBodyRead(group: Bool, drift: String) throws {
        let driver = FakeReplyDriver()
        let witness = try witnessPair()
        if group { _ = addPanel(in: driver) }
        var writes = 0, returns = 0, changed = false
        driver.replyBody.onSetValue = { _ in writes += 1 }
        _ = try testAX(driver) { returns += 1 }.send(sendRequest(witness: group ? witness : nil),
            deadline: fiveSec()) {
                if driver.replyVisible {
                    driver.replyBody.onSnapshot = {
                        changed = true
                        if drift == "focus" { driver.appFocusedOverride = driver.normalBody }
                        else { driver.replyBody.parentOverride = { driver.normalBody } }
                    }
                }
            }
        #expect(changed && writes == 0 && returns == 0 && driver.replyBody.bodyText.isEmpty)
    }

    @Test(arguments: [false, true])
    func directRefusalPreservesMatchingTextBeforeConfirmedInsertion(writeUncertain: Bool) throws {
        let driver = FakeReplyDriver()
        let request = try sendRequest()
        let text = try #require(request.text)
        var clears = 0, returns = 0
        driver.replyBody.onSetValue = { value in
            if value.isEmpty { clears += 1 }
            if writeUncertain && value == text {
                driver.replyBody.applyBodyText(text)
                throw MessagesAXNavigationError.axFailure
            }
        }
        let result = try testAX(driver) { returns += 1 }.send(request, deadline: fiveSec()) {
            if !writeUncertain && driver.replyVisible { driver.replyBody.applyBodyText(text) }
        }
        #expect(clears == 0 && returns == 0 && driver.replyBody.bodyText == text)
        #expect(driver.replyTranscript.performed.isEmpty)
        if writeUncertain {
            #expect(result == .failed("ax-failure-cleanup"))
        } else {
            #expect(result == .refused("reply-composer-not-empty"))
        }
    }

    @Test(arguments: [false, true], ["focus", "ancestry"])
    func textReturnRefusesFocusOrAncestryChangeDuringFinalBodySnapshot(group: Bool, drift: String) throws {
        let driver = FakeReplyDriver()
        let witness = try witnessPair()
        if group { _ = addPanel(in: driver) }
        var changed = false, returns = 0
        driver.onAppFocusRead = {
            driver.replyBody.onSnapshot = {
                driver.normalBody.applyBodyText("operator draft")
                if drift == "focus" { driver.appFocusedOverride = driver.normalBody }
                else { driver.replyBody.parentOverride = { driver.normalBody } }
                changed = true
            }
        }
        let outcome = try testAX(driver) { returns += 1 }.send(sendRequest(witness: group ? witness : nil),
            deadline: fiveSec())
        #expect(changed && returns == 0)
        #expect(driver.normalBody.bodyText == "operator draft")
        guard case .refused = outcome else { Issue.record("Changed focus must refuse"); return }
    }

    @Test(arguments: [false, true].flatMap { group in [false, true].flatMap { before in ["parent", "focus"].map { (group, before, $0) } } })
    func textMutationStopsOnObservedChangeAndChecksFocusLast(group: Bool, beforeInsertion: Bool, lastRead: String) throws {
        let witness = try witnessPair()
        var baselineReads = 0
        for inject in [false, true] {
            let driver = FakeReplyDriver()
            if group { _ = addPanel(in: driver) }
            var reads = 0, returns = 0, writes = 0
            let observe = {
                if driver.replyVisible, returns == 0, beforeInsertion ? writes == 0 : writes == 1 {
                    reads += 1
                    if inject && reads == baselineReads { driver.replyBody.applyBodyText("operator draft") }
                }
            }
            if lastRead == "focus" { driver.onAppFocusRead = observe }
            else {
                driver.replyBody.parentOverride = {
                    observe()
                    return driver.replyBody.parentNode
                }
            }
            driver.replyBody.onSetValue = { _ in writes += 1 }
            _ = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                actionStartDeadline: { $0 }, sendReturnKey: { _, _ in returns += 1; driver.replyVisible = false }).send(
                    sendRequest(witness: group ? witness : nil), deadline: fiveSec())
            if inject {
                // A final focus read cannot atomically protect the text too.
                // Typing then can be overwritten at insertion or sent at Return.
                let lateTyping = lastRead == "focus"
                #expect(returns == (lateTyping ? 1 : 0))
                #expect(writes == (beforeInsertion && !lateTyping ? 0 : 1))
                let expected = beforeInsertion && lateTyping ? "apple-cli-test reply" : "operator draft"
                #expect(driver.replyBody.bodyText == expected)
            } else {
                #expect(reads > 0 && returns == 1 && writes == 1)
                baselineReads = reads
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func textMutationRefusesDuplicateIntroducedBeforeFinalPanelScan(group: Bool, beforeInsertion: Bool) throws {
        let witness = try witnessPair()
        var readsAtFinalPanelScan = 0
        for inject in [false, true] {
            let driver = FakeReplyDriver()
            if group { _ = addPanel(in: driver) }
            var reads = 0, writes = 0, returns = 0, changed = false
            func observing() -> Bool {
                driver.replyVisible && returns == 0 && writes == (beforeInsertion ? 0 : 1)
            }
            driver.replyTranscript.dynamicChildren = {
                if !inject && observing() { readsAtFinalPanelScan = reads }
                return driver.replyTranscript.staticChildren
            }
            driver.replyBody.parentOverride = {
                if observing() {
                    reads += 1
                    if inject && reads == readsAtFinalPanelScan {
                        let bubble = Node(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
                        bubble.bubbleText = "apple-cli-test target"
                        bubble.windowOverride = driver.window
                        bubble.parentNode = driver.replyTranscript
                        driver.replyTranscript.staticChildren.append(bubble)
                        changed = true
                    }
                }
                return driver.replyBody.parentNode
            }
            driver.replyBody.onSetValue = { _ in writes += 1 }
            _ = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                actionStartDeadline: { $0 }, sendReturnKey: { _, _ in returns += 1; driver.replyVisible = false }).send(
                    sendRequest(witness: group ? witness : nil), deadline: fiveSec())
            if inject {
                #expect(changed && returns == 0 && writes == (beforeInsertion ? 0 : 1))
            } else {
                #expect(readsAtFinalPanelScan > 0 && returns == 1 && writes == 1)
            }
        }
    }

    @Test func textReturnRefusesFocusChangeDuringFinalControlsCheck() throws {
        let driver = FakeReplyDriver()
        var changed = false, returns = 0
        driver.onAppFocusRead = {
            driver.replyBody.onControlRead = {
                driver.appFocusedOverride = driver.normalBody
                changed = true
            }
        }
        let outcome = try testAX(driver) { returns += 1 }.send(sendRequest(), deadline: fiveSec())
        #expect(changed && returns == 0)
        guard case .refused = outcome else { Issue.record("Changed focus must refuse"); return }
    }

    @Test func sendRefusesLaunchIdentityDriftAfterAppRootFocusBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.onAppFocusRead = { [weak driver] in
            guard let driver else { return }
            driver.identity = MessagesAXProcessIdentity(pid: 123, bundleURL: URL(fileURLWithPath: "/System/Applications/Messages.app"), launchDate: Date(timeIntervalSince1970: 2))
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRefusesRootDriftAfterAppRootFocusBeforeReturn() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.onAppFocusRead = { [weak driver] in
            driver?.canonicalRootOverride = FakeReplyNode(roleValue: "AXApplication")
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendMapsAppRootCommonFocusedDeadlineToDeadlineFailure() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.appFocusError = MessagesReactionAXError.deadlineExpired
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("deadline-expired"))
        #expect(returnPresses == 0)
    }

    @Test func sendMapsForeignFrontmostTargetDriftToVerificationStageRefusal() throws {
        let driver = FakeReplyDriver()
        let (_, request) = try groupCase(file: false)
        _ = addPanel(in: driver)
        var returnPresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { [driver] _, deadline in
            returnPresses += 1
            try driver.replyBody.setValue("", deadline: deadline)
            driver.frontmostError = MessagesReactionAXError.targetDrift
        }).send(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-verification"))
        #expect(returnPresses == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: ["windows", "graph"])
    func sendReportsPostReturnWindowDriftWithoutRetryingOrClearing(source: String) throws {
        let driver = FakeReplyDriver()
        var sends = 0
        var clears = 0
        driver.replyBody.onSetValue = { if $0.isEmpty { clears += 1 } }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            sends += 1
            if source == "windows" {
                driver.root.dynamicChildren = { [driver] in [driver.window, FakeReplyNode(roleValue: "AXWindow")] }
            } else {
                driver.replyBody.windowOverride = FakeReplyNode(roleValue: "AXWindow")
            }
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-verification-window-mismatch"))
        #expect(sends == 1)
        #expect(clears == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
        driver.root.dynamicChildren = nil
    }

    @Test(arguments: [false, true])
    func textFailureNeverRewritesInsertedOrReplacementDraft(replaced: Bool) throws {
        let driver = FakeReplyDriver()
        var writes: [String] = []
        var returns = 0
        driver.replyBody.onSetValue = { [weak driver] value in
            writes.append(value)
            driver?.onAppFocusRead = { [weak driver] in
                if replaced { driver?.replyBody.applyBodyText("operator draft") }
                driver?.appFocusAvailable = false
                driver?.onAppFocusRead = nil
            }
        }
        let outcome = try testAX(driver) { returns += 1 }.send(sendRequest(), deadline: fiveSec())
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(writes == ["apple-cli-test reply"] && returns == 0)
        #expect(driver.replyBody.bodyText == (replaced ? "operator draft" : "apple-cli-test reply"))
        #expect(driver.noPanelAction && driver.replyVisible)
    }

    @Test func directSendLeavesEmptyComposerWhenInsertionThrows() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.replyBody.onSetValue = { value in
            if !value.isEmpty { throw MessagesReplyComposerAXError.axFailure }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText.isEmpty)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible)
    }

    @Test func failedDirectInsertionNeverQueriesCancelAction() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.replyBody.onSetValue = { value in
            if !value.isEmpty {
                driver.replyBody.applyBodyText("apple-cli-test changed")
                throw AXFailure.axFailure
            }
        }
        driver.replyTranscript.onActionsRead = {
            Issue.record("Unexpected cancellation probe")
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test changed")
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test(arguments: ["control", "window", "attachment", "modal"])
    func failedReplyPreservesDraftWithoutCleanup(change: String) throws {
        let driver = FakeReplyDriver()
        var writes = 0, returns = 0
        var injected = false
        driver.replyBody.onSetValue = { [weak driver] _ in
            writes += 1
            driver?.onAppFocusRead = { [weak driver] in
                guard let driver else { return }
                injected = true
                driver.onAppFocusRead = nil
                driver.appFocusAvailable = false
                switch change {
                case "control": driver.appFocusedOverride = driver.message
                case "window": driver.replyBody.windowOverride = Node(roleValue: "AXWindow")
                case "attachment": driver.replyBody.staticChildren.append(Node(roleValue: "AXImage"))
                default: driver.extraWindowChildren = [Node(roleValue: "AXSheet")]
                }
            }
        }
        _ = try testAX(driver) { returns += 1 }.send(sendRequest(), deadline: fiveSec())
        #expect(injected && writes == 1 && returns == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test reply")
        #expect(driver.noPanelAction && driver.replyVisible)
    }

    @Test func failedInsertionSkipsFurtherControlReads() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.replyBody.onSetValue = { [unowned driver] value in
            if !value.isEmpty {
                driver.replyBody.applyBodyText("apple-cli-test changed")
                driver.replyBody.onControlRead = { Issue.record("Unexpected post-failure inspection") }
                throw AXFailure.axFailure
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test changed")
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test func failedInsertionSkipsFurtherModalReads() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.replyBody.onSetValue = { [unowned driver] value in
            if !value.isEmpty {
                driver.replyBody.applyBodyText("apple-cli-test changed")
                driver.window.onChildrenRead = { Issue.record("Unexpected post-failure inspection") }
                throw MessagesReplyComposerAXError.axFailure
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test changed")
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test(arguments: ["reparent", "sheet", "duplicate", "replacement"])
    func failedDirectInsertionPreservesChangedPanel(change: String) throws {
        let driver = FakeReplyDriver()
        var writes = 0, checksAfterFailure = 0, sends = 0
        driver.replyBody.onSetValue = { value in
            writes += 1
            driver.replyBody.applyBodyText("operator draft")
            if change == "sheet" {
                driver.extraWindowChildren.append(Node(roleValue: "AXSheet"))
            } else if change == "reparent" {
                changeAttachmentAncestry(driver, kind: "reply-parent")
            } else {
                let retained = try #require(driver.replyTranscript.staticChildren.first)
                let other = Node(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
                other.bubbleText = retained.bubbleText
                other.windowOverride = driver.window
                other.parentNode = driver.replyTranscript
                if change == "duplicate" { driver.replyTranscript.staticChildren.append(other) }
                else { driver.replyTranscript.staticChildren = [other] }
            }
            throw MessagesReplyComposerAXError.axFailure
        }
        let automation = testAX(driver) { sends += 1 }
        let outcome = try automation.send(sendRequest(), deadline: fiveSec()) { _ in
            if writes > 0 { checksAfterFailure += 1 }
        }
        #expect(writes == 1 && sends == 0 && checksAfterFailure == 0)
        #expect(driver.replyTranscript.performed.isEmpty && driver.replyVisible)
        #expect(driver.replyBody.bodyText == "operator draft")
        #expect(outcome == .failed("ax-failure-cleanup"))
    }

    @Test(arguments: ["parent", "link"])
    func failedDirectInsertionNeverRevisitsOwnership(read: String) throws {
        let driver = FakeReplyDriver()
        var reads = 0, writes = 0, sends = 0
        driver.replyBody.onSetValue = { _ in
            writes += 1
            if read == "link" { driver.replyBody.onLinkedElementsRead = { reads += 1 } }
            else { driver.replyBody.parentOverride = { reads += 1; return driver.replyBody.parentNode } }
            throw AXFailure.axFailure
        }
        _ = try testAX(driver) { sends += 1 }.send(sendRequest(), deadline: fiveSec())
        #expect(writes == 1 && sends == 0 && reads == 0)
        #expect(driver.noPanelAction && driver.replyVisible)
    }


    @Test func failedInsertionPreservesPanelOnAttachment() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.replyBody.onSetValue = { [driver] value in
            if !value.isEmpty {
                driver.replyBody.staticChildren.append(FakeReplyNode(roleValue: "AXImage"))
                throw MessagesReplyComposerAXError.axFailure
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test func failedInsertionPreservesPanelOnModal() throws {
        let driver = FakeReplyDriver()
        let modal = FakeReplyNode(roleValue: "AXSheet")
        var returnPresses = 0
        driver.replyBody.onSetValue = { [driver] value in
            if !value.isEmpty {
                driver.extraWindowChildren = [modal]
                throw MessagesReplyComposerAXError.axFailure
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test func directSendDoesNotAttemptCancelAfterFocusLoss() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.loseAppFocusForOneRead()
        driver.replyTranscript.onAction = { name in
            guard name == "AXCancel" else { throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable }
            throw MessagesReplyComposerAXError.axFailure
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(returnPresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test func sendLeavesPartialInsertedTextUntouchedWhenInsertionThrows() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        driver.replyBody.onSetValue = { value in
            if !value.isEmpty {
                driver.replyBody.applyBodyText("apple-cli-test partial")
                throw MessagesReplyComposerAXError.axFailure
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
        #expect(returnPresses == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test partial")
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test(arguments: [false, true])
    func directWorkerRefusesHiddenAttachment(file: Bool) throws {
        let fx = try dbFixture()
        try fx.addThreadOriginatorColumns()
        let request = try sendRequest(attachmentDraft: groupCase(file: file).1.attachmentDraft)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec())
        try fx.exec("INSERT INTO message_attachment_join VALUES(70,900)")
        expectTargetDrift(worker, request)
    }

    @Test func directWorkerRefusesShiftedNativeRangeWithIdenticalVisibleText() throws {
        let fx = try dbFixture()
        try fx.addThreadOriginatorColumns()
        let body = "abababa"
        func writeSpan(at offset: Int) throws {
            let archive = replyNativeArchive(body, [(replyNativePartKey, NSNumber(value: 2), NSRange(location: offset, length: 5))])
            let hex = archive.map { String(format: "%02X", $0) }.joined()
            try fx.exec("UPDATE message SET text='abababa', attributedBody=X'\(hex)' WHERE _rowid_=70")
        }
        try writeSpan(at: 0)
        let request = try sendRequest(directPartDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "ababa").value,
                                      directPartRange: .init(location: 0, length: 5), body: body)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec(), checkingBindingOnly: true)
        try writeSpan(at: 2)
        for dispatch in [false, true] {
            #expect(throws: AXFailure.targetDrift) {
                try worker.validate(request, deadline: fiveSec(), reservingReplySlot: dispatch)
            }
        }
    }

    @Test func directBindingReadRefusesReassignedPartBeforeAnyDispatchScan() throws {
        let fx = try dbFixture(selectedText: "target")
        try fx.addThreadOriginatorColumns()
        let request = try sendRequest(directPartDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "target").value,
                                      directPartRange: .init(location: 15, length: 6))
        let target = self.target(in: fx)
        try target.validate(request, deadline: fiveSec(), checkingBindingOnly: true)
        let body = "apple-cli-test target"
        let archive = replyNativeArchive(body, [(replyNativePartKey, NSNumber(value: 2), replyRange(body, "apple-cli-test"))])
        let hex = archive.map { String(format: "%02X", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)' WHERE _rowid_=70")
        #expect(throws: AXFailure.targetDrift) {
            try target.validate(request, deadline: fiveSec(), checkingBindingOnly: true)
        }
    }

    @Test(arguments: ["different", "same", "opaque"])
    func directDispatchBindsVisiblePartAgainstOtherConversations(_ other: String) throws {
        let fx = try dbFixture(selectedText: "target")
        try fx.addThreadOriginatorColumns()
        let unrelated = "decoded body"
        let validArchive = replyNativeArchive(unrelated, [(replyNativePartKey, NSNumber(value: 0), NSRange(location: 0, length: unrelated.utf16.count))])
        let hex = validArchive.map { String(format: "%02X", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)' WHERE _rowid_=3")
        let request = try sendRequest(directPartDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "target").value,
                                      directPartRange: .init(location: 15, length: 6))
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec(), reservingReplySlot: true)
        try fx.exec("INSERT INTO message(_rowid_,guid,text) VALUES(125,'other-chat-message','distinct conversation')")
        try fx.exec("INSERT INTO chat_message_join(chat_id,message_id) VALUES(1,125)")
        if other == "same" { try fx.exec("UPDATE message SET text='apple-cli-test target' WHERE _rowid_=125") }
        if other == "opaque" { try fx.exec("UPDATE message SET attributedBody=X'FF' WHERE _rowid_=125") }
        if other == "different" {
            try worker.validate(request, deadline: fiveSec(), reservingReplySlot: true)
        } else {
            #expect(throws: other == "opaque" ? AXFailure.unknownArchive : .targetDrift) {
                try worker.validate(request, deadline: fiveSec(), reservingReplySlot: true)
            }
        }
    }

    @Test func brokenStreamStopsWitnessScan() throws {
        let (fx, request) = try groupCase(file: false)
        try fx.exec("INSERT INTO message(guid,attributedBody) VALUES('broken',X'040B73747265616D7479706564')")
        #expect(throws: AXFailure.unreadableStream) {
            try target(in: fx).validate(request, deadline: fiveSec())
        }
    }

    @Test(arguments: [false, true])
    func directReplyChecksPanelTargetAgainBeforeReturn(transient: Bool) throws {
        let driver = FakeReplyDriver()
        let panel = try #require(driver.replyTranscript.staticChildren.first)
        driver.replyBody.onSetValue = { text in
            guard !text.isEmpty else { return }
            var firstRead = true
            panel.onBubble = {
                panel.bubbleText = firstRead || !transient ? "different target after insertion" : "apple-cli-test target"
                firstRead = false
            }
        }
        var returns = 0
        _ = try testAX(driver) { returns += 1 }.send(sendRequest(), deadline: fiveSec())
        #expect(returns == 0)
        #expect(driver.replyBody.bodyText == "apple-cli-test reply")
        #expect(driver.replyVisible && driver.noPanelAction)
    }

    @Test func changedTargetAfterTextInsertionRefusesReturn() throws {
        let fx = try dbFixture()
        try fx.addThreadOriginatorColumns()
        let driver = FakeReplyDriver()
        var returns = 0
        driver.replyBody.onSetValue = { value in
            if !value.isEmpty { try fx.exec("UPDATE message SET guid='changed-guid' WHERE ROWID=70") }
        }
        let request = try sendRequest()
        let deadline = WorkerDeadline.millisecondsFromNow(5_000)
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
            sendReturnKey: { _, _ in returns += 1; driver.replyVisible = false })
            .send(request, deadline: deadline) {
                try MessagesReplyWorkerTarget(databasePath: fx.path).validate(request, deadline: deadline)
            }
        #expect(driver.replyBody.bodyText == "apple-cli-test reply")
        #expect(returns == 0)
        if case .refused = outcome {} else { Issue.record("expected refusal after target drift") }
    }

    @Test func changedTargetAfterReturnLeavesEmptyComposerUntouched() throws {
        let (fx, request) = try groupCase(file: false)
        let driver = FakeReplyDriver()
        _ = addPanel(in: driver)
        let deadline = WorkerDeadline.millisecondsFromNow(5_000)
        var returns = 0
        let automation = MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
            sendReturnKey: { _, deadline in
                returns += 1
                try driver.replyBody.setValue("", deadline: deadline)
                try fx.exec("UPDATE message SET guid='changed-guid' WHERE ROWID=70")
            })
        let outcome = try automation.send(request, deadline: deadline) {
            try MessagesReplyWorkerTarget(databasePath: fx.path).validate(request, deadline: deadline)
        }
        #expect(outcome == .refused("target-drift-verification"))
        #expect(returns == 1)
        #expect(driver.replyVisible)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: [false, true])
    func directFileChecksForNewCompetingTextBeforeChooserOpen(duplicate: Bool) throws {
        let (fixture, _) = try groupCase(file: false)
        try fixture.exec("UPDATE chat_message_join SET chat_id=3 WHERE message_id=70")
        let (_, attachment) = try attachmentDraftPayload()
        let request = try sendRequest(attachmentDraft: attachment)
        let target = self.target(in: fixture)
        let result = try mockFile(databasePath: fixture.path, dispatchCheck: { limit in
            try target.validate(request, deadline: limit, reservingReplySlot: true)
        }, input: request, configure: { driver, clipboard in
            driver.onChooser = {
                guard duplicate else { return }
                do { try fixture.insertMessage(rowid: 99, guid: "competing-dm-part", text: "apple-cli-test target", chatRowid: 1) }
                catch { Issue.record("Could not insert competing part") }
            }
        }) { _ in }
        #expect(result.clipboard.current.items == result.clipboard.original.items)
        #expect(result.opens == (duplicate ? 0 : 1) && result.presses == (duplicate ? 0 : 1))
        if duplicate {
            guard case .refused = result.outcome else { Issue.record("Ambiguous direct file reply accepted"); return }
        } else { #expect(result.outcome == restoredAck) }
    }

    @Test func directAttachmentRefusesMembershipDriftBeforeChooserOpen() throws {
        let (fx, _) = try groupCase(file: false)
        try fx.exec("UPDATE chat_message_join SET chat_id=3 WHERE message_id=70")
        var membershipChanged = false
        let result = try mockFile(databasePath: fx.path, configure: { driver, _ in
            driver.onChooser = {
                do {
                    try fx.exec("INSERT INTO chat_message_join(chat_id,message_id) VALUES(1,70)")
                    membershipChanged = true
                } catch { Issue.record("Fixture could not change membership") }
            }
        }) { _ in }
        #expect(membershipChanged)
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.current.items == result.clipboard.original.items)
        guard case .refused = result.outcome else { Issue.record("Changed target must refuse chooser Open"); return }
    }

    @Test func changedTargetAfterFileSelectionRefusesSend() throws {
        let (fixture, group) = try groupCase(file: true)
        let request = try witnessedDirectRequest(fixture: fixture, original: group)
        var changed = false
        let result = try mockFile(databasePath: fixture.path, input: request,
            configure: { driver, _ in _ = addPanel(in: driver) }) { _ in
            do {
                try fixture.exec("UPDATE message SET guid='changed-guid' WHERE ROWID=70")
                changed = true
            } catch { Issue.record("Synthetic target update failed") }
        }
        #expect(changed && result.opens == 1 && result.presses == 0)
        guard case .refused = result.outcome else { Issue.record("Expected refusal after target drift"); return }
    }

    @Test func combinedWorkerRegistryAcceptsReplySendButNotInspectCommand() throws {
        let registry = MessagesWorkerRegistry(replyDriver: FakeReplyDriver())
        let payload = try sendRequest().workerPayloadData()
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.send", payload: payload)) != nil)
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.inspect", payload: try request().workerPayloadData())) == nil)
    }

    @Test(arguments: [false, true])
    func sendRegistryRequiresAnExplicitPart(omit: Bool) throws {
        var wire = try #require(JSONSerialization.jsonObject(with: sendRequest().workerPayloadData()) as? [String: Any])
        if omit { wire.removeValue(forKey: "explicit_part") }
        else { wire["explicit_part"] = false }
        let data = try JSONSerialization.data(withJSONObject: wire)
        let registry = MessagesWorkerRegistry(replyDriver: FakeReplyDriver())
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.send", payload: data)) == nil)
    }

    @Test(arguments: [false, true])
    func textRequestWithEmbeddedAttachmentMarkerCannotReachSend(group: Bool) throws {
        let text = "a\u{fffc}b"
        let driver = FakeReplyDriver()
        driver.replyBody.applyBodyText(text)
        driver.replyBody.staticChildren = []
        driver.replyBody.staticLinked = []
        driver.replyBody.embeddedAttachment = Node(roleValue: "AXImage")
        let request = try group ? groupCase(file: false).1 : sendRequest()
        let original = try request.workerPayloadData()
        #expect(try JSONDecoder().decode(MessagesReplySendRequest.self, from: original) == request)
        var wire = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        wire["text"] = text
        let command = try WorkerCommand(name: "messages.reply.send", payload: JSONSerialization.data(withJSONObject: wire))
        #expect(MessagesWorkerRegistry(replyDriver: driver).operation(for: command) == nil)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func sendRequestPreservesRootEncodingAndRoundTripsRelationshipDigest() throws {
        let original = try sendRequest().workerPayloadData()
        var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        #expect(object["expected_thread_relationship_sha256"] == nil)
        let root = try JSONDecoder().decode(MessagesReplySendRequest.self, from: original)
        #expect(try root.workerPayloadData() == original)
        let digest = "sha256:" + String(repeating: "a", count: 64)
        object["expected_thread_relationship_sha256"] = digest
        let nested = try JSONDecoder().decode(MessagesReplySendRequest.self,
                                              from: JSONSerialization.data(withJSONObject: object))
        #expect(nested.expectedThreadRelationshipSHA256 == digest)
        #expect(try JSONDecoder().decode(MessagesReplySendRequest.self, from: nested.workerPayloadData()) == nested)
        #expect(try nested.probeRequest().expectedIsFromMe == nested.expectedIsFromMe)
    }

    @Test(arguments: ["", "sha256:", "sha256:" + String(repeating: "z", count: 64),
                      "sha256:" + String(repeating: "A", count: 64),
                      "sha256:" + String(repeating: "a", count: 65)])
    func sendRequestRejectsMalformedRelationshipDigest(digest: String) throws {
        var object = try #require(JSONSerialization.jsonObject(with: sendRequest().workerPayloadData()) as? [String: Any])
        object["expected_thread_relationship_sha256"] = digest
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: Error.self) { _ = try JSONDecoder().decode(MessagesReplySendRequest.self, from: data) }
        #expect(MessagesWorkerRegistry(replyDriver: FakeReplyDriver())
            .operation(for: try WorkerCommand(name: "messages.reply.send", payload: data)) == nil)
    }


    @Test(arguments: [false, true])
    func sendRegistryRefusesUnknownThreadConstraint(file: Bool) throws {
        let payload = try sendRequest(attachmentDraft: file ? attachmentDraftPayload().1 : nil).workerPayloadData()
        let registry = MessagesWorkerRegistry(replyDriver: FakeReplyDriver())
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.send", payload: payload)) != nil)
        var object = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let digest = try AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "existing reply").value
        object["future_thread_constraint"] = ["childRowID": 71, "childGUID": "child-guid",
                                   "childIsFromMe": false, "childDigest": digest, "directChat": true] as [String: Any]
        let constrained = try JSONSerialization.data(withJSONObject: object)
        try #require(constrained.count <= 4096)
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.send", payload: constrained)) == nil)
    }

    @Test func sendRegistryRefusesUnknownNestedWitnessConstraint() throws {
        let (_, request) = try groupCase(file: false)
        let registry = MessagesWorkerRegistry(replyDriver: FakeReplyDriver())
        var object = try #require(JSONSerialization.jsonObject(with: request.workerPayloadData()) as? [String: Any])
        var witness = try #require(object["group_witness"] as? [String: Any])
        witness.removeValue(forKey: "directChat")
        object["group_witness"] = witness
        let legacy = try JSONSerialization.data(withJSONObject: object)
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.send", payload: legacy)) != nil)
        witness["future_constraint"] = true
        object["group_witness"] = witness
        let constrained = try JSONSerialization.data(withJSONObject: object)
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.send", payload: constrained)) == nil)
    }

    @Test func sendDoesNotRetryOrClearTextWhenReturnDispatchThrows() throws {
        let driver = FakeReplyDriver()
        var returnPresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
            throw MessagesReplyComposerAXError.axFailure
        }).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-verification"))
        #expect(returnPresses == 1)
        #expect(driver.replyBody.bodyText == "apple-cli-test reply")
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(driver.replyVisible == true)
    }

    @Test func sendLeavesNonemptyComposerUnchangedAfterReturnDispatch() throws {
        let driver = FakeReplyDriver()
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in })
            .send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
        #expect(driver.replyBody.bodyText == "apple-cli-test reply")
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func bodyTextSnapshotRequiresUTF16CountConsistency() throws {
        #expect(throws: Error.self) {
            _ = try MessagesAXBodyTextSnapshot(text: "apple-cli-test 😊", characterCount: "apple-cli-test 😊".count)
        }
        let snapshot = try MessagesAXBodyTextSnapshot(text: "apple-cli-test 😊", characterCount: "apple-cli-test 😊".utf16.count)
        #expect(snapshot.utf16Count == "apple-cli-test 😊".utf16.count)
    }

    @Test func unavailableBodyEvidenceIsNotEmptyComposerProof() throws {
        let driver = FakeReplyDriver()
        driver.replyBody.bodyEvidence = .init(valueKind: .noValue, characterCount: nil, placeholder: "Reply")
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-evidence-unavailable"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func nonemptyComposerIsRefusedBeforeCleanup() throws {
        let driver = FakeReplyDriver()
        driver.replyBody.bodyEvidence = .init(valueKind: .attributedString(1), characterCount: 1, placeholder: "Reply")
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-not-empty"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func duplicateReplyActionsAreUnknownEvidence() throws {
        let driver = FakeReplyDriver()
        driver.message.actionNames.append("Name:Reply\nTarget:0x1\nSelector:(null)")
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("unknown-ax-value"))
        #expect(driver.message.performed.isEmpty)
    }

    @Test func replyActionMatcherAcceptsOnlyExactLocalizedEllipsisBoundary() throws {
        var strings = MessagesChatKitLocalizedStrings.live()
        strings.replyTitle = { $0 == "balloon.message.reply" ? "Répondre" : nil }
        let titles = try strings.resolveReplyTitles(deadline: .millisecondsFromNow(5_000))
        func matches(_ name: String) -> Bool {
            titles.contains { MessagesReactionAXAutomation.matchesAction(name, title: $0) }
        }
        #expect(matches("Name:Répondre"))
        #expect(matches("Name:Répondre\nTarget:0x0"))
        #expect(matches("Name:Répondre…"))
        #expect(matches("Name:Répondre…\nTarget:0x0"))

        #expect(!matches("Name:Répondre..."))
        #expect(!matches("Name:Répondre……"))
        #expect(!matches("Name:Répondre… details"))
        #expect(!matches("Name:Répondre later"))
        #expect(!matches("Name:Répondre.\nTarget:0x0"))
    }

    @Test(arguments: [["Odpovědět", "Odpověď…"], ["Antworten", "Antworten …"], ["回覆", "回覆⋯"], ["תגובה", "תשובה…"]])
    func replyUsesInstalledMacTitleThroughComposerInspection(_ pair: [String]) throws {
        let driver = FakeReplyDriver()
        var strings = MessagesChatKitLocalizedStrings.live()
        strings.replyTitle = { ["balloon.message.reply": pair[0], "balloon.message.reply.macOS": pair[1]][$0] }
        driver.replyTitles = try strings.resolveReplyTitles(deadline: .millisecondsFromNow(5_000))
        let action = "Name:\(pair[1])\nTarget:0x0\nSelector:(null)"
        driver.message.actionNames = ["Name:\(pair[0])…", action, "Name:\(pair[1])…", "Name:\(pair[1]) details"]
        driver.message.onAction = { [weak driver] name in
            guard name == action else { throw MessagesReplyComposerAXError.replyActionUnavailable }
            driver?.replyVisible = true
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .ack(MessagesReplyComposerProbeDetail.verified))
        #expect(driver.message.performed == [action])
        #expect(driver.replyTranscript.performed == ["AXCancel"])
    }

    @Test func preexistingReplySurfaceIsRefusedBeforeAction() throws {
        let driver = FakeReplyDriver()
        driver.replyVisible = true
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-existing"))
        #expect(driver.message.performed.isEmpty)
    }

    @Test func cleanupRequiresRetainedCancelAction() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.actionNames = []
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-cleanup-unavailable"))
        #expect(driver.replyVisible == true)
    }

    @Test func cleanupMustRemoveReplySurface() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.onAction = { _ in }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-cleanup-failed"))
        #expect(driver.replyVisible == true)
    }

    @Test func bodyMutationDuringFinalAttachmentReadIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        var reads = 0
        driver.replyBody.onLinkedElementsRead = { [weak driver] in
            reads += 1
            if reads >= 2 {
                driver?.replyBody.bodyEvidence = .init(valueKind: .string(1), characterCount: 1, placeholder: "Reply")
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-not-empty"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func bodyMutationDuringCancelActionReadIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.onActionsRead = { [weak driver] in
            driver?.replyBody.bodyEvidence = .init(valueKind: .string(1), characterCount: 1, placeholder: "Reply")
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-not-empty"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func bodyMutationDuringFinalControlReadIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.onActionsRead = { [weak driver] in
            driver?.replyBody.onControlRead = { [weak driver] in
                driver?.replyBody.bodyEvidence = .init(valueKind: .string(1), characterCount: 1, placeholder: "Reply")
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-not-empty"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func attachmentAddedDuringCancelActionReadIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.onActionsRead = { [weak driver] in
            driver?.replyBody.staticChildren.append(FakeReplyNode(roleValue: "AXImage"))
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-attachment-evidence"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func modalAddedDuringCancelActionReadIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        let modal = FakeReplyNode(roleValue: "AXSheet")
        driver.replyTranscript.onActionsRead = { [weak driver] in
            driver?.extraWindowChildren = [modal]
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func attachmentAddedDuringFinalControlReadIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.onActionsRead = { [weak driver] in
            driver?.replyBody.onControlRead = { [weak driver] in
                driver?.replyBody.staticChildren.append(FakeReplyNode(roleValue: "AXImage"))
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-attachment-evidence"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func modalAddedDuringFinalControlReadIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        let modal = FakeReplyNode(roleValue: "AXSheet")
        driver.replyTranscript.onActionsRead = { [weak driver] in
            driver?.replyBody.onControlRead = { [weak driver] in
                driver?.extraWindowChildren = [modal]
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func normalComposerRequiresKnownPlaceholderBeforeClear() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        driver.normalBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: nil)
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(throws: Error.self) {
            _ = try action.verify(resolved, response, context)
        }
    }

    @Test(arguments: [false, true])
    func sendRefusesTextMessageComposerBeforePayloadInsertion(file: Bool) throws {
        let driver = FakeReplyDriver()
        driver.normalBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "Text Message")
        let request = file ? try sendRequest(attachmentDraft: attachmentDraftPayload().1) : try sendRequest()
        var chooserCalls = 0, menuPresses = 0
        driver.sendMessage.onAction = { _ in menuPresses += 1 }
        var inserted = false
        var pasted = false
        var sent = false
        driver.replyBody.onSetValue = { _ in inserted = true }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            chooseAttachment: { _, _, _, _, _, _, _, _ in
                                                                chooserCalls += 1
                                                            },
                                                            sendReturnKey: { _, _ in sent = true },
                                                            sendPasteKey: { _, _, _ in pasted = true })
            .send(request, deadline: fiveSec())
        #expect(outcome == .refused("reply-composer-original-draft-drift"))
        #expect(chooserCalls == 0 && menuPresses == 0 && !inserted && !pasted && !sent)
        #expect(driver.message.performed.isEmpty)
    }

    @Test func normalComposerRequiresKnownPlaceholderDuringPreflight() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        driver.normalBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: nil)
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(throws: Error.self) {
            _ = try action.preflight(resolved, context)
        }
    }

    @Test(arguments: ["clean", "draft", "attachment", "modal", "unknown-overlay", "not-frontmost"])
    func sharingAffordancePreservesComposerSafety(state: String) throws {
        let driver = FakeReplyDriver()
        driver.window.identifierValue = "SceneWindow"
        driver.window.subroleValue = "AXStandardWindow"
        let overlay = FakeReplyNode(roleValue: "AXWindow", focusedValue: false)
        overlay.subroleValue = "AXDialog"
        overlay.mainValue = false
        let button = FakeReplyNode(roleValue: "AXButton")
        button.titleValue = "WindowSharingSessionButton"
        button.windowUnavailable = true
        overlay.staticChildren = [button]
        driver.root.dynamicChildren = { [weak driver] in driver.map { [$0.window, overlay] } ?? [] }
        switch state {
        case "draft": driver.normalBody.applyBodyText("apple-cli-test existing draft")
        case "attachment": driver.normalBody.staticChildren = [FakeReplyNode(roleValue: "AXImage")]
        case "modal": driver.extraWindowChildren = [FakeReplyNode(roleValue: "AXSheet")]
        case "unknown-overlay": button.titleValue = "Continue"
        case "not-frontmost": driver.frontmostResults = [false]
        default: break
        }
        var returnPresses = 0
        let automation = MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in
            returnPresses += 1
        })
        let outcome = try state == "not-frontmost"
            ? automation.send(sendRequest(), deadline: .millisecondsFromNow(5_000))
            : automation.inspect(request(), deadline: .millisecondsFromNow(5_000))
        if state == "clean" {
            #expect(outcome == .ack(MessagesReplyComposerProbeDetail.verified))
            #expect(driver.message.performed.count == 1)
        } else {
            #expect(outcome != .ack(MessagesReplyComposerProbeDetail.verified))
            if state == "not-frontmost" {
                #expect(outcome == .refused("reply-composer-ownership-drift"))
                #expect(driver.replyTranscript.performed.isEmpty)
            } else {
                #expect(driver.message.performed.isEmpty)
            }
        }
        #expect(returnPresses == 0)
        #expect(overlay.performed.isEmpty)
        #expect(button.performed.isEmpty)
    }

    @Test func postCancelNormalComposerAttachmentDriftIsRefused() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.onAction = { [weak driver] name in
            guard name == "AXCancel" else { throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable }
            driver?.replyVisible = false
            driver?.normalBody.staticChildren.append(FakeReplyNode(roleValue: "AXImage"))
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-attachment-evidence"))
    }

    @Test func postCancelNormalComposerControlDriftIsRefused() throws {
        let driver = FakeReplyDriver()
        driver.normalBody.enabledValue = true
        driver.normalBody.focusedValue = true
        driver.normalBody.settableValue = true
        driver.replyTranscript.onAction = { [weak driver] name in
            guard name == "AXCancel" else { throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable }
            driver?.replyVisible = false
            driver?.normalBody.enabledValue = false
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
    }

    @Test func postCancelModalDriftIsRefused() throws {
        let driver = FakeReplyDriver()
        let modal = FakeReplyNode(roleValue: "AXSheet")
        driver.replyTranscript.onAction = { [weak driver] name in
            guard name == "AXCancel" else { throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable }
            guard let driver else { return }
            driver.replyVisible = false
            driver.extraWindowChildren = [modal]
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
    }

    @Test func localAttachmentEvidenceRefusesAutomaticCleanup() throws {
        let driver = FakeReplyDriver()
        driver.replyBody.staticChildren.append(FakeReplyNode(roleValue: "AXImage"))
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-attachment-evidence"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func unresolvedRunningApplicationBlocksReplyInspectionAndSend() throws {
        let driver = FakeReplyDriver()
        driver.lookupFailure = .targetDrift
        let automation = MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        #expect(try automation.inspect(request(), deadline: .millisecondsFromNow(5_000)) == .refused("target-drift-open"))
        #expect(try automation.send(sendRequest(), deadline: .millisecondsFromNow(5_000), validateTarget: {}) == .refused("target-drift-open"))
        #expect(driver.openCount == 0)
        #expect(driver.message.performed.isEmpty)
    }

    @Test(arguments: ["appeared", "replaced", "gone", "foreign-pid", "foreign-parent"])
    func preopenWindowChangeRefusesNavigation(_ change: String) throws {
        let driver = FakeReplyDriver()
        let replacement = FakeReplyNode(roleValue: "AXWindow")
        if change == "appeared" {
            var reads = 0
            driver.root.dynamicChildren = {
                reads += 1
                return reads == 1 ? [] : [replacement]
            }
        } else if change == "foreign-pid" {
            driver.window.processIdentifierValue = 456
        } else if change == "foreign-parent" {
            driver.window.parentOverride = { replacement }
        } else {
            driver.normalBody.onBodyEvidenceRead = {
                driver.root.dynamicChildren = { change == "replaced" ? [replacement] : [] }
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        let detail = change.hasPrefix("foreign-") ? "reply-composer-ambiguous" : "target-drift-open"
        #expect(outcome == .refused(detail))
        #expect(driver.openCount == 0)
    }

    @Test func preopenDraftStateRefusesBeforeNativeOpen() throws {
        let driver = FakeReplyDriver()
        driver.normalBody.bodyEvidence = .init(valueKind: .string(5), characterCount: 5, placeholder: "iMessage")
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-not-empty"))
        #expect(driver.openCount == 0)
    }

    @Test func replyInspectReportsInitialRouteTargetDriftStage() throws {
        let driver = FakeReplyDriver()
        driver.message.selectedValue = false
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-initial-route"))
    }

    @Test func slowRouteRevalidationDoesNotOpenReply() throws {
        let driver = FakeReplyDriver()
        var reads = 0
        driver.message.onActionsRead = {
            reads += 1
            if reads == 2 { Thread.sleep(forTimeInterval: 1.55) }
        }
        _ = try testAX(driver) { Issue.record("Unexpected Return") }.send(sendRequest(), deadline: fiveSec())
        #expect(reads >= 2 && driver.message.performed.isEmpty)
    }

    @Test(arguments: [false, true])
    func directNavigationRefusesNewCompetingTextBeforeReply(late: Bool) throws {
        let (fx, _) = try groupCase(file: false)
        try fx.exec("UPDATE chat_message_join SET chat_id=3 WHERE message_id=70")
        let request = try sendRequest()
        let target = self.target(in: fx)
        let driver = FakeReplyDriver()
        var writer: OpaquePointer?
        try #require(sqlite3_open(fx.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        try #require(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; SELECT count(*) FROM message", nil, nil, nil) == SQLITE_OK)
        let store = ReplyDispatchObservation()
        var changed = false
        func duplicate() {
            do {
                try fx.insertMessage(rowid: 90, guid: "competing", text: "apple-cli-test target", chatRowid: 1)
                changed = true
            } catch { Issue.record("Fixture write failed") }
        }
        driver.onOpen = { if !late { duplicate() } }
        let ax = MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
            confirmStore: { try store.confirmUnchanged(fx.path, $0) },
            sendReturnKey: { _, _ in Issue.record("Unexpected Return") })
        _ = try ax.send(request, deadline: fiveSec(), bindingCheck: { _ in
            if late && !changed { duplicate() }
        }, dispatchTargetCheck: {
            try target.validate(request, deadline: $0, reservingReplySlot: true, replyDispatch: store)
        }) { try target.validate(request, deadline: $0) }
        #expect(changed && driver.message.performed.isEmpty)
    }

    @Test func navigationSafetyUsesTheSettleDeadline() throws {
        let driver = FakeReplyDriver()
        let operation = fiveSec()
        var firstRead: Deadline?
        driver.onOpen = {
            driver.normalBody.onBodyEvidenceDeadline = { if firstRead == nil { firstRead = $0 } }
        }
        _ = try testAX(driver) { driver.replyVisible = false }.send(sendRequest(), deadline: operation)
        let limit = try #require(firstRead)
        #expect(limit.uptimeNanoseconds < operation.uptimeNanoseconds)
        #expect(limit.remainingNanoseconds <= 1_500_000_000)
    }

    @Test func replyInspectReportsPostOpenSafetyAXFailureStage() throws {
        let driver = FakeReplyDriver()
        driver.onOpen = { driver.root.onChildrenRead = { throw MessagesAXNavigationError.axFailure } }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-post-open-safety"))
    }

    @Test func replyInspectReportsRouteRevalidationTargetDriftStage() throws {
        let driver = FakeReplyDriver()
        driver.message.selectedValues = [true, false]
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-route-revalidation"))
    }

    @Test func replyInspectReportsReplyOpenAXFailureStage() throws {
        let driver = FakeReplyDriver()
        driver.message.onAction = { _ in throw MessagesAXNavigationError.axFailure }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-reply-open"))
    }

    @Test func replyInspectReportsComposerReadinessAXFailureStage() throws {
        let driver = FakeReplyDriver()
        driver.message.onAction = { [weak driver] _ in
            driver?.replyVisible = true
            driver?.replyTranscript.onChildrenRead = { throw MessagesAXNavigationError.axFailure }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-composer-readiness"))
    }

    @Test(arguments: ["window-mismatch", "relationship-count-changed"])
    func replyInspectPreservesReadinessDriftReason(reason: String) throws {
        let driver = FakeReplyDriver()
        var sends = 0
        var pastes = 0
        var writes = 0
        driver.replyBody.onSetValue = { _ in writes += 1 }
        driver.message.onAction = { [weak driver] _ in
            guard let driver else { return }
            driver.replyVisible = true
            if reason == "window-mismatch" {
                driver.replyTranscript.windowOverride = FakeReplyNode(roleValue: "AXWindow")
            } else {
                driver.replyTranscript.onChildrenRead = {
                    throw MessagesAXRouteDrift(.relationshipCountChanged)
                }
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(
            driver: driver, readinessPause: { _ in },
            sendReturnKey: { _, _ in sends += 1 },
            sendPasteKey: { _, _, _ in pastes += 1 }
        ).inspect(request(), deadline: .millisecondsFromNow(5_000))
        let detail = "target-drift-composer-readiness-\(reason)"
        #expect(outcome == .refused(detail))
        #expect(WorkerOperationResult(.refused, detail: detail).detail == detail)
        #expect(WorkerOperationResult(.refused, detail: detail + "-untrusted").detail == nil)
        #expect(driver.message.performed.count == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(sends == 0 && pastes == 0 && writes == 0)
    }

    @Test(arguments: ["process", "unrecognized-route-reason"])
    func replyInspectKeepsUnclassifiedReadinessDriftGeneric(kind: String) throws {
        let driver = FakeReplyDriver()
        driver.message.onAction = { [weak driver] _ in
            guard let driver else { return }
            driver.replyVisible = true
            if kind == "process" {
                driver.identity = MessagesAXProcessIdentity(
                    pid: 456, bundleURL: driver.identity.bundleURL,
                    launchDate: driver.identity.launchDate
                )
            } else {
                driver.replyTranscript.onChildrenRead = {
                    throw MessagesAXRouteDrift(.missingTranscript)
                }
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-composer-readiness"))
        #expect(driver.message.performed.count == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: [MessagesAXRouteDriftReason.windowMismatch, .relationshipCountChanged])
    func replySendKeepsExistingReadinessDriftDetail(reason: MessagesAXRouteDriftReason) throws {
        let driver = FakeReplyDriver()
        var sends = 0
        driver.message.onAction = { [weak driver] _ in
            driver?.replyVisible = true
            driver?.replyTranscript.onChildrenRead = { throw MessagesAXRouteDrift(reason) }
        }
        let outcome = try MessagesReplyComposerAXAutomation(
            driver: driver, readinessPause: { _ in }, sendReturnKey: { _, _ in sends += 1 }
        ).send(sendRequest(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("target-drift-composer-readiness"))
        #expect(driver.message.performed.count == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(sends == 0)
    }

    @Test func replyInspectReportsCleanupAXFailureStage() throws {
        let driver = FakeReplyDriver()
        driver.replyTranscript.onAction = { _ in throw MessagesAXNavigationError.axFailure }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .failed("ax-failure-cleanup"))
    }

    @Test func bodyChangeDuringInspectionIsRefusedBeforeCancel() throws {
        let driver = FakeReplyDriver()
        driver.replyBody.bodyEvidenceSequence = [
            .init(valueKind: .noValue, characterCount: 0, placeholder: "Reply"),
            .init(valueKind: .string(1), characterCount: 1, placeholder: "Reply")
        ]
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-not-empty"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func composerReplacementDuringInspectionIsRefusedAsAmbiguousBeforeCancel() throws {
        let driver = FakeReplyDriver()
        let replacement = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
        replacement.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "Reply")
        var reads = 0
        driver.replyTranscript.dynamicChildren = { [weak driver] in
            reads += 1
            guard let driver else { return [] }
            return reads >= 5 ? [replacement] : [driver.replyBody]
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ambiguous"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }


    @Test func replyComposerRefusesMultipleWindowWideBodiesBeforeCancel() throws {
        let driver = FakeReplyDriver()
        let extraBody = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
        extraBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "Reply")
        driver.message.onAction = { [weak driver] name in
            guard MessagesReactionAXAutomation.matchesAction(name, title: "Reply") else { throw MessagesReplyComposerAXError.replyActionUnavailable }
            driver?.replyVisible = true
            driver?.extraWindowChildren = [extraBody]
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ambiguous"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }


    @Test func replyComposerRefusesZeroWindowWideBodiesBeforeCancel() throws {
        let driver = FakeReplyDriver()
        driver.message.onAction = { [weak driver] name in
            guard MessagesReactionAXAutomation.matchesAction(name, title: "Reply") else { throw MessagesReplyComposerAXError.replyActionUnavailable }
            guard let driver else { return }
            driver.replyVisible = true
            driver.replyWindowChildrenOverride = { [weak driver] in driver.map { [$0.replyTranscript] } ?? [] }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ambiguous"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func replyComposerReplacementBodyAfterInitialCaptureIsOwnershipDriftBeforeCancel() throws {
        let driver = FakeReplyDriver()
        let replacement = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
        replacement.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "Reply")
        var evidenceReads = 0
        driver.replyBody.onBodyEvidenceRead = { [weak driver] in
            evidenceReads += 1
            if evidenceReads == 1 { driver?.replyBodyOverride = replacement }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func replyComposerReplacementTranscriptAfterInitialCaptureIsOwnershipDriftBeforeCancel() throws {
        let driver = FakeReplyDriver()
        let replacement = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView", descriptionValue: "Reply transcript", actionNames: ["AXCancel"])
        var attachmentReads = 0
        driver.replyBody.onLinkedElementsRead = { [weak driver] in
            attachmentReads += 1
            if attachmentReads == 1 { driver?.replyTranscriptOverride = replacement }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(replacement.performed.isEmpty)
    }

    @Test func replyComposerEnabledDriftDuringRevalidationRefusesBeforeCancel() throws {
        try expectReplyBodyControlDriftBeforeCancel { $0.replyBody.enabledValue = false }
    }

    @Test func replyComposerSettableDriftDuringRevalidationRefusesBeforeCancel() throws {
        try expectReplyBodyControlDriftBeforeCancel { $0.replyBody.settableValue = false }
    }

    @Test func replyComposerFocusedDriftDuringRevalidationRefusesBeforeCancel() throws {
        try expectReplyBodyControlDriftBeforeCancel { $0.replyBody.focusedValue = false }
    }

    private func expectReplyBodyControlDriftBeforeCancel(_ mutate: @escaping (FakeReplyDriver) -> Void) throws {
        let driver = FakeReplyDriver()
        var attachmentReads = 0
        driver.replyBody.onLinkedElementsRead = { [weak driver] in
            attachmentReads += 1
            guard attachmentReads == 1, let driver else { return }
            mutate(driver)
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func postCancelRequiresRestoredMainTranscriptIdentity() throws {
        let driver = FakeReplyDriver()
        let replacementMain = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView", descriptionValue: "Messages")
        replacementMain.staticChildren = [driver.message]
        driver.replyTranscript.onAction = { [weak driver] name in
            guard name == "AXCancel" else { throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable }
            guard let driver else { return }
            driver.replyVisible = false
            driver.mainTranscriptOverride = replacementMain
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
            .inspect(request(), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-cleanup-failed"))
    }

    @Test func workerRegistryAcceptsOnlyInspectCommandWithReplyInspectPayload() throws {
        let driver = FakeReplyDriver()
        let registry = MessagesReplyComposerProbeWorkerRegistry(driver: driver)
        let payload = try request().workerPayloadData()
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.inspect", payload: payload)) != nil)
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.send", payload: payload)) == nil)
        let invalid = try JSONEncoder().encode(MessagesReplyComposerProbeRequestFixture(chatGUID: "iMessage;-;+12125550100", messageGUID: "message-guid", nativePartIndex: 2, nativePartGUID: "p:2/message-guid", phase: "replySend", expectedChatRowID: 3, expectedMessageRowID: 70, expectedParticipantHandles: ["+12125550100"], expectedIsFromMe: false, expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "apple-cli-test target").value, expectedBodyUTF8Length: "apple-cli-test target".utf8.count, requiredBodyPrefix: "apple-cli-test"))
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.inspect", payload: invalid)) == nil)
        let missingPhase = try JSONEncoder().encode(MessagesReplyComposerProbeRequestFixtureWithoutPhase(chatGUID: "iMessage;-;+12125550100", messageGUID: "message-guid", nativePartIndex: 2, nativePartGUID: "p:2/message-guid", expectedChatRowID: 3, expectedMessageRowID: 70, expectedParticipantHandles: ["+12125550100"], expectedIsFromMe: false, expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "apple-cli-test target").value, expectedBodyUTF8Length: "apple-cli-test target".utf8.count, requiredBodyPrefix: "apple-cli-test"))
        #expect(registry.operation(for: try WorkerCommand(name: "messages.reply.inspect", payload: missingPhase)) == nil)
    }

    @Test func parentJournalUsesReplySendWithReplyInspectEvidence() throws {
        let payload = try request().workerPayloadData()
        let journal = try MessagesReplyComposerProbeParent.journalRequest(for: request(), payloadData: payload)
        #expect(journal.operationType == .replySend)
        #expect(journal.minimumEvidence.targetLength != payload.count)
        let tampered = try MessagesReplyComposerProbeParent.journalRequest(
            for: request(participantHandles: ["+12125550199"]),
            payloadData: payload
        )
        #expect(tampered.minimumEvidence.targetHash != journal.minimumEvidence.targetHash)
    }

    @Test func parentPayloadFileRequiresPrivateOutsideRepoFile() throws {
        let payload = try request().workerPayloadData()
        let dir = try scratch.directory()
        let file = dir.appendingPathComponent("reply-probe-input.json")
        FileManager.default.createFile(atPath: file.path, contents: payload)
        chmod(file.path, 0o600)
        #expect(try MessagesReplyComposerProbeParent.payloadData(fromFile: file.path, repoRoot: FileManager.default.currentDirectoryPath) == payload)
        chmod(file.path, 0o644)
        #expect(throws: Error.self) {
            _ = try MessagesReplyComposerProbeParent.payloadData(fromFile: file.path, repoRoot: FileManager.default.currentDirectoryPath)
        }
    }

    @Test func composerProbeRejectsUnlabeledNativeTargetBeforeInspectingUI() throws {
        let fx = try dbFixture()
        let ordinary = "ordinary target"
        let archive = replyNativeArchive(ordinary, [
            (replyNativePartKey, NSNumber(value: 2), replyRange(ordinary, "target")),
        ])
        let hex = archive.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(hex)' WHERE ROWID=70")
        let path = fx.path, home = fx.homePath
        let driver = FakeReplyDriver()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path, payloadData: try request().workerPayloadData(),
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: path, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: home) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        #expect(throws: MessagesReplyComposerParentError.fixtureUnlabeled) { try action.resolve() }
        #expect(driver.message.performed.isEmpty)
    }

    @Test func parentObservedActionVerifiesFreshDBBeforeClear() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        #expect(resolved.command.name == "messages.reply.inspect")
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        try fx.exec("UPDATE message SET text='changed target' WHERE ROWID=70;")
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(throws: Error.self) {
            _ = try action.verify(resolved, response, context)
        }
    }

    @Test func parentPreflightRefusesUnsafeComposerByThrowing() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        driver.replyVisible = true
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(throws: Error.self) {
            _ = try action.preflight(resolved, context)
        }
    }

    @Test func parentPreflightAllowsNoSelectedReplyTargetWhenDraftIsClean() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        driver.message.selectedValue = false
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
    }

    @Test func parentProbeRefusesDisjointOccurrencesWithOnePartIndex() throws {
        let fx = try ChatFixture()
        let text = "apple-cli-test target"
        let archive = replyNativeArchive(text, [
            (replyNativePartKey, NSNumber(value: 2), replyRange(text, "apple")),
            (replyNativePartKey, NSNumber(value: 2), replyRange(text, "target"))
        ])
        try fx.insertMessage(rowid: 70, guid: "message-guid", text: text,
                             attributedBody: archive, chatRowid: 3, date: fx.base + 10)
        let dbPath = fx.path, homePath = fx.homePath
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path, payloadData: request().workerPayloadData(),
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: FakeReplyDriver(), readinessPause: { _ in })
        )
        #expect(throws: MessagesReplyComposerParentError.nativePartDrift) { try action.resolve() }
    }

    @Test func parentResolveBindsExpectedParticipantAndNativePart() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let payload = try request(participantHandles: ["+12125550199"]).workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: FakeReplyDriver(), readinessPause: { _ in })
        )
        #expect(throws: Error.self) {
            _ = try action.resolve()
        }
    }

    @Test func parentVerifyRequiresFreshCanonicalRouteBeforeClear() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        driver.processAvailable = false
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(throws: Error.self) {
            _ = try action.verify(resolved, response, context)
        }
    }

    @Test func parentVerifyDoesNotRequireSelectedReplyTargetAfterAck() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        driver.message.selectedValue = false
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(try action.verify(resolved, response, context) == MessagesReplyComposerProbeDetail.verified)
    }

    @Test func parentVerifyAllowsAmbiguousSelectedReplyTargetsAfterAck() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        driver.mainTranscript.staticChildren.append(FakeReplyNode(roleValue: "AXGroup", selectedValue: true, actionNames: ["Name:Reply\nTarget:0x1\nSelector:(null)"]))
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(try action.verify(resolved, response, context) == MessagesReplyComposerProbeDetail.verified)
    }

    @Test func parentVerifyRequiresSameNormalBodyIdentityAfterAck() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        let replacement = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
        replacement.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "iMessage")
        driver.normalBodyOverride = replacement
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(throws: Error.self) {
            _ = try action.verify(resolved, response, context)
        }
    }

    @Test func parentVerifyRequiresCleanNormalComposerBeforeClear() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let payload = try request().workerPayloadData()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        driver.normalBody.staticChildren.append(FakeReplyNode(roleValue: "AXImage"))
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(throws: Error.self) {
            _ = try action.verify(resolved, response, context)
        }
    }



    @Test func attachmentDraftPreparationCreatesBoundedOwnedCopyPayload() throws {
        let sourceDir = try scratch.directory()
        let source = sourceDir.appendingPathComponent("apple-cli-test source.txt")
        let bytes = Data("apple-cli-test attachment".utf8)
        FileManager.default.createFile(atPath: source.path, contents: bytes)
        chmod(source.path, 0o600)
        let copyRoot = try scratch.directory()
        let payload = try MessagesReplyComposerProbeParent.payloadDataForAttachmentDraft(base: request(), rawFilePath: source.path,
                                                                                        scratchRoot: copyRoot.path,
                                                                                        repoRoot: FileManager.default.currentDirectoryPath,
                                                                                        deadline: .millisecondsFromNow(5_000))
        let decoded = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        #expect(decoded.phase == "replyAttachmentDraftInspect")
        let attachment = try #require(decoded.attachmentDraft)
        #expect(attachment.copyPath.hasPrefix(copyRoot.path))
        #expect(URL(fileURLWithPath: attachment.copyPath).lastPathComponent == source.lastPathComponent)
        #expect(attachment.copySize == bytes.count)
        #expect(try Data(contentsOf: URL(fileURLWithPath: attachment.copyPath)) == bytes)
        var st = stat()
        #expect(stat(attachment.copyPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        #expect(payload.count <= 4096)
        #expect(MessagesReplyComposerProbeWorkerRegistry(driver: FakeReplyDriver()).operation(for: try WorkerCommand(name: "messages.reply.inspect", payload: payload)) != nil)
        #expect(MessagesWorkerRegistry().operation(for: try WorkerCommand(name: "messages.reply.inspect", payload: payload)) == nil)
        #expect(WorkerOperationResult(.ack, detail: MessagesReplyComposerProbeDetail.attachmentDraftVerified).detail == MessagesReplyComposerProbeDetail.attachmentDraftVerified)
    }

    @Test func attachmentDraftPreparationUsesSharedTwentyFiveMiBLimit() throws {
        let sourceDir = try scratch.directory()
        let source = sourceDir.appendingPathComponent("apple-cli-test-large.bin")
        let bytes = Data(repeating: 0x41, count: 70_000)
        FileManager.default.createFile(atPath: source.path, contents: bytes)
        chmod(source.path, 0o600)
        let payload = try MessagesReplyComposerProbeParent.payloadDataForAttachmentDraft(base: request(), rawFilePath: source.path,
                                                                                        scratchRoot: try scratch.directory().path,
                                                                                        repoRoot: FileManager.default.currentDirectoryPath,
                                                                                        deadline: .millisecondsFromNow(5_000))
        let decoded = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let attachment = try #require(decoded.attachmentDraft)
        #expect(attachment.copySize == bytes.count)
        #expect(try Data(contentsOf: URL(fileURLWithPath: attachment.copyPath)).count == bytes.count)
    }

    @Test func fileSendRequiresConfiguredNativeMarkerShape() throws {
        let driver = FakeReplyDriver()
        let (_, attachment) = try attachmentDraftPayload()
        let request = try sendRequest(attachmentDraft: attachment)
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var opens = 0
        var returnPresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(
            driver: driver, readinessPause: { _ in },
            chooseAttachment: { _, _, _, _, _, _, beforeOpen, recheckDraft in
                try beforeOpen()
                try recheckDraft(.draft)
                opens += 1
                driver.mainTranscript.parentNode = driver.window
                driver.replyBody.staticLinked = [driver.mainTranscript]
                let node = FakeReplyNode(roleValue: "AXImage", identifierValue: "attachment")
                node.stringAttributes["AXPath"] = attachment.copyPath
                driver.replyBody.staticChildren = [node]
                driver.replyBody.applyBodyText("\u{fffc}")
            },
            sendReturnKey: { _, _ in returnPresses += 1 },
            clipboardFactory: { clipboard },
            pasteKeyResolver: FakePasteKeyResolver([evidence, evidence, evidence, evidence]))
            .send(request, deadline: fiveSec())
        #expect(outcome == fileUnverified)
        #expect(opens == 1)
        #expect(returnPresses == 0)
        #expect(driver.sendMessage.performed.isEmpty)
        #expect(driver.noPanelAction)
        #expect(clipboard.restoredSnapshots.isEmpty && clipboard.original.items == clipboard.current.items)
    }

    @Test(arguments: [false, true])
    func chooserAndSendThreadChecksUseOriginalDeadline(expire: Bool) throws {
        let deadline = WorkerDeadline.millisecondsFromNow(1500)
        var opening = false, sending = false
        var checkedBeforeChooser = false, checkedBeforeSend = false
        let result = try mockFile(operationDeadline: deadline, dispatchCheck: { limit in
            if sending {
                #expect(limit == deadline)
                if expire && !checkedBeforeSend {
                    Thread.sleep(forTimeInterval: Double(limit.remainingNanoseconds) / 1e9 + 0.001)
                }
                checkedBeforeSend = true
                try checkMessagesAXDeadline(limit)
            } else if opening {
                #expect(limit == deadline)
                checkedBeforeChooser = true
            }
        }, configure: { driver, clipboard in
            driver.onChooser = { opening = true }
        }, beforePress: { _ in sending = true }) { _ in }
        #expect(checkedBeforeChooser && checkedBeforeSend && result.opens == 1)
        #expect(result.presses == (expire ? 0 : 1))
        #expect(result.clipboard.current.items == result.clipboard.original.items)
    }

    @Test func fileChooserStopsOnExpiredDeadline() throws {
        let request = try sendRequest(attachmentDraft: attachmentDraftPayload().1)
        let deadline = WorkerDeadline.millisecondsFromNow(1500)
        var crossedCutoff = false
        let result = try mockFile(operationDeadline: deadline, input: request,
            configure: { driver, clipboard in
                driver.onChooser = {
                    guard !crossedCutoff else { return }
                    Thread.sleep(forTimeInterval: Double(deadline.remainingNanoseconds) / 1e9 + 0.001)
                    crossedCutoff = deadline.expired
                }
            }) { _ in }
        #expect(crossedCutoff && deadline.expired)
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.original.items == result.clipboard.current.items)
    }

    @Test func fileReplyOpensChooserOnceAndPressesSendMessageOnce() throws {
        let driver = FakeReplyDriver()
        let (_, attachment) = try attachmentDraftPayload()
        let request = try sendRequest(attachmentDraft: attachment)
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var opens = 0
        driver.sendMessage.onAction = { [weak driver] _ in driver?.replyVisible = false }
        let outcome = try MessagesReplyComposerAXAutomation(
            driver: driver, readinessPause: { _ in },
            chooseAttachment: { _, _, _, _, _, _, beforeOpen, recheckDraft in
                try beforeOpen()
                try recheckDraft(.draft)
                opens += 1
                driver.mainTranscript.parentNode = driver.window
                driver.replyBody.staticLinked = [driver.mainTranscript]
                let node = FakeReplyNode(roleValue: "AXImage", identifierValue: "attachment")
                node.stringAttributes["AXPath"] = attachment.copyPath
                driver.replyBody.staticChildren = [node]
                driver.replyBody.applyBodyText("\u{fffc}")
            },
            sendReturnKey: { _, _ in Issue.record("Unexpected Return for a file reply") },
            clipboardFactory: { clipboard },
            pasteKeyResolver: FakePasteKeyResolver([evidence, evidence, evidence, evidence]),
            allowedAttachmentDraftMarkers: ["\u{fffc}"])
            .send(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .ack(MessagesReplySendACKDetail.alreadyRestoredVerified))
        #expect(opens == 1)
        #expect(driver.sendMessage.performed == ["AXPress"])
        #expect(clipboard.restoredSnapshots.isEmpty && clipboard.original.items == clipboard.current.items)
    }

    @Test(arguments: [false, true])
    func directAttachmentPreservesMarkerOnlyDraftWithoutSending(retainedMainPresent: Bool) throws {
        let result = try mockFile(identifyCopy: false) { driver in
            if retainedMainPresent { driver.extraWindowChildren = [driver.mainTranscript] }
        }
        #expect(result.outcome == .refused("reply-attachment-draft-unverified"))
        #expect(result.clipboard.publicationOptions.isEmpty)
        #expect(result.opens == 1)
        #expect(result.presses == 0 && result.driver.replyVisible)
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: ["hidden", "foreign", "conflict", "changed"])
    func directAttachmentRequiresConsistentCopyIdentity(_ variant: String) throws {
        let result = try mockFile(beforePress: { driver in
            if variant == "changed" { driver.replyBody.staticChildren.first?.stringAttributes["AXPath"] = "/other/file" }
        }) { driver in
            let file = driver.replyBody.staticChildren.first
            switch variant {
            case "hidden": file?.stringAttributes = [:]
            case "foreign": file?.stringAttributes = ["AXURL": "file://foreign.invalid/example"]
            case "conflict": file?.stringAttributes["AXPath"] = "/other/file"
            default: break
            }
        }
        #expect(result.outcome == .refused("reply-attachment-draft-unverified"))
        #expect(result.presses == 0 && result.driver.replyVisible && result.driver.noPanelAction)
        #expect(result.opens == 1)
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: ["replacement-main", "third-transcript", "missing-target", "replaced-target", "foreign-target", "missing-action"])
    func sendAttachmentRefusesUnownedTranscriptStructure(kind: String) throws {
        let result = try mockFile { driver in
            driver.extraWindowChildren = [driver.mainTranscript]
            driver.replyBody.staticLinked = [driver.mainTranscript]
            switch kind {
            case "missing-action": driver.message.actionNames = []
            case "replacement-main":
                driver.extraWindowChildren = [FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView", descriptionValue: "Messages")]
                driver.replyBody.staticLinked = driver.extraWindowChildren
            case "third-transcript":
                driver.extraWindowChildren.append(FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView"))
            case "missing-target": driver.mainTranscript.staticChildren = []
            case "replaced-target":
                driver.mainTranscript.staticChildren = [FakeReplyNode(roleValue: "AXGroup", selectedValue: true, actionNames: driver.message.actionNames)]
            default: driver.message.processIdentifierValue = 456
            }
        }
        let reason: String
        switch kind {
        case "replacement-main": reason = "main-transcript"
        case "third-transcript": reason = "transcript-count"
        case "foreign-target": reason = "main-target-process"
        case "missing-action": reason = "main-target-action-missing"
        default: reason = "main-target-missing"
        }
        #expect(result.outcome == .refused("reply-attachment-ownership-after-paste-\(reason)"))
        #expect(result.presses == 0)
        #expect(result.driver.noPanelAction)
    }

    @Test(arguments: ["", "\u{fffc}", "\u{fffc}\nextra", "\u{fffc}\u{fffc}\n", "\n\u{fffc}\n"])
    func sendAttachmentRefusesUnexpectedNativeMarker(text: String) throws {
        let result = try mockFile { driver in driver.replyBody.applyBodyText(text) }
        #expect(result.outcome == .refused("reply-attachment-draft-unverified"))
        #expect(result.presses == 0)
    }

    @Test(arguments: [false, true])
    func attachmentRetainedAncestryAcceptsAbsentBodyLink(mainInGraph: Bool) throws {
        let result = try mockFile { driver in
            driver.mainTranscript.parentNode = driver.window
            driver.mainTranscript.staticChildren = []
            driver.replyTranscript.staticLinked = mainInGraph ? [driver.mainTranscript] : []
            driver.replyBody.staticLinked = []
        }
        #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        #expect(result.opens == 1)
        #expect(result.presses == 1)
        #expect(result.clipboard.untouched)
    }

    @Test func attachmentAbsentLinkDoesNotRepeatOpenOrSend() throws {
        var pauses = 0
        let result = try mockFile(readinessPause: { _, _ in pauses += 1 }) { driver in
            driver.mainTranscript.staticChildren = []
            driver.replyTranscript.staticLinked = [driver.mainTranscript]
            driver.replyBody.staticLinked = []
        }
        #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        #expect(pauses == 0)
        #expect(result.opens == 1)
        #expect(result.presses == 1)
    }

    @Test func attachmentRechecksInconsistentLinkCountBeforeSendWithoutRepeatingOpen() throws {
        let result = try mockFile(beforePress: { driver in
            driver.replyBody.linkedCountSequence = [.available(0)]
        }) { driver in
            driver.replyBody.staticLinked = [driver.mainTranscript]
        }
        #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        #expect(result.opens == 1)
        #expect(result.presses == 1)
    }

    @Test(arguments: [MessagesAXRelationshipCount.unsupported, .noValue, .available(1)])
    func attachmentRequiresKnownEmptyRelationship(count: MessagesAXRelationshipCount) throws {
        let result = try mockFile { driver in
            driver.mainTranscript.staticChildren = []
            driver.replyTranscript.staticLinked = [driver.mainTranscript]
            driver.replyBody.staticLinked = []
            driver.replyBody.linkedCountOverride = count
        }
        #expect(result.outcome == .refused("reply-attachment-ownership-after-paste-body-main-link-missing"))
        #expect(result.opens == 1)
        #expect(result.presses == 0)
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: ["body-parent", "reply-parent", "cycle", "depth", "foreign-parent", "foreign-window", "duplicate-child"], [false, true])
    func attachmentRefusesAncestryDrift(kind: String, beforeSendMessage: Bool) throws {
        let result = try mockFile(beforePress: beforeSendMessage ? { driver in
            changeAttachmentAncestry(driver, kind: kind)
        } : nil) { driver in
            if !beforeSendMessage { changeAttachmentAncestry(driver, kind: kind) }
        }
        guard case .refused = result.outcome else { Issue.record("Changed ancestry must refuse"); return }
        #expect(result.opens == 1)
        #expect(result.presses == 0)
        #expect(result.driver.replyTranscript.performed.isEmpty)
        #expect(result.driver.replyBody.bodyText == "\u{fffc}\n")
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: ["cycle", "depth", "foreign-parent", "foreign-window", "duplicate-child"])
    func attachmentRejectsInvalidInitialAncestryBeforeChooserOpen(kind: String) throws {
        let result = try mockFile(configure: { driver, _ in
            driver.message.onAction = { _ in
                driver.replyVisible = true
                changeAttachmentAncestry(driver, kind: kind)
            }
        }) { _ in }
        guard case .refused = result.outcome else { Issue.record("Invalid initial ancestry must refuse"); return }
        #expect(result.opens == 0)
        #expect(result.presses == 0)
        #expect(result.clipboard.current == result.clipboard.original)
        #expect(result.clipboard.restoredSnapshots.isEmpty)
    }

    @Test(arguments: ["process", "window", "focus", "modal", "text", "foreign-link", "extra-link", "ax-error"], [false, true])
    func attachmentRefusesObservedDrift(kind: String, beforeSendMessage: Bool) throws {
        let change: (FakeReplyDriver) -> Void = { driver in
            switch kind {
            case "process":
                driver.identity = MessagesAXProcessIdentity(pid: 456, bundleURL: driver.identity.bundleURL,
                                                            launchDate: driver.identity.launchDate)
            case "window": driver.root.dynamicChildren = { [FakeReplyNode(roleValue: "AXWindow")] }
            case "focus": driver.appFocusedOverride = driver.normalBody
            case "modal": driver.extraWindowChildren = [FakeReplyNode(roleValue: "AXSheet")]
            case "text": driver.replyBody.applyBodyText("replacement draft")
            case "foreign-link":
                let foreign = FakeReplyNode(roleValue: "AXGroup")
                foreign.parentNode = driver.window
                driver.replyBody.staticLinked = [foreign]
            case "extra-link": driver.replyBody.staticLinked = [driver.mainTranscript, driver.replyTranscript]
            default: driver.replyBody.onChildrenRead = { throw MessagesAXNavigationError.unknownAXValue }
            }
        }
        let result = try mockFile(beforePress: beforeSendMessage ? change : nil) { driver in
            if !beforeSendMessage { change(driver) }
        }
        guard case .refused = result.outcome else { Issue.record("Changed ownership must refuse"); return }
        #expect(result.opens == 1)
        #expect(result.presses == 0)
        #expect(result.driver.replyTranscript.performed.isEmpty)
        #expect(result.driver.replyBody.bodyText == (kind == "text" ? "replacement draft" : "\u{fffc}\n"))
    }

    @Test func commonSinglePartArchiveMatchesTheGeneralDecoder() throws {
        // Immutable NSString "X" with __kIMMessagePartAttributeName = 0.
        let golden = try #require(Data(base64Encoded:
            "BAtzdHJlYW10eXBlZIHoA4QBQISEhBJOU0F0dHJpYnV0ZWRTdHJpbmcAhIQITlNPYmplY3QAhZK" +
            "EhIQITlNTdHJpbmcBlIQBKwFYhoQCaUkBAZKEhIQMTlNEaWN0aW9uYXJ5AJSEAWkBkoSWlh1fX2" +
            "tJTU1lc3NhZ2VQYXJ0QXR0cmlidXRlTmFtZYaShISECE5TTnVtYmVyAISEB05TVmFsdWUAlIQBK" +
            "oSZmQCGhoY="))
        let bodyStart = 74
        func countBytes(_ count: Int) -> Data {
            if count < 128 { return Data([UInt8(count)]) }
            return Data([0x81, UInt8(truncatingIfNeeded: count), UInt8(count >> 8)])
        }
        func archive(_ text: String) -> Data {
            var data = Data(golden.prefix(bodyStart - 1))
            data += countBytes(text.utf8.count)
            data += Data(text.utf8)
            data += golden[(bodyStart + 1)..<(bodyStart + 7)]
            data += countBytes(text.utf16.count)
            data += golden.suffix(from: bodyStart + 8)
            return data
        }
        for text in ["X", "e\u{301}🪁", String(repeating: "é", count: 127), String(repeating: "a", count: 128)] {
            let data = archive(text)
            #expect(NativeMessageParts.structurallyVerifiedText(data, limits: .default) == text)
            #expect(NativeMessageParts.structurallyVerifiedText(data) == text)
            let slice = (Data([0xff]) + data).dropFirst()
            #expect(NativeMessageParts.structurallyVerifiedText(slice) == text)
        }
        for index in golden.indices {
            var changed = golden
            changed[index] ^= 0x80
            #expect(NativeMessageParts.structurallyVerifiedText(changed) ==
                    NativeMessageParts.structurallyVerifiedText(changed, limits: .default))
        }
        for invalid in [golden.dropLast(), golden + Data([0x86]), archive("\u{feff}X")] {
            #expect(NativeMessageParts.structurallyVerifiedText(invalid) ==
                    NativeMessageParts.structurallyVerifiedText(invalid, limits: .default))
        }
        #expect(NativeMessageParts.structurallyVerifiedText(golden, limits: .init(maxObjects: 1)) == nil)
    }

    @Test func groupArchiveChecksTheCompleteTypedStream() throws {
        let text = "unrelated body"
        let range = NSRange(location: 0, length: text.utf16.count)
        let archive = replyNativeArchive(text, [(.init("metadata"), [NSNumber(value: true), "note"] as NSArray, range)])
        #expect(NativeMessageParts.structurallyVerifiedText(archive) == text)
        #expect(NativeMessageParts.structurallyVerifiedText(archive.dropLast()) == nil)
        #expect(NativeMessageParts.structurallyVerifiedText(archive + Data([0x86])) == nil)
        // Pin the archived char representation. Foundation can intern a numerically
        // equal integer from another attributed string during parallel tests.
        let invalidPart = try #require(Data(base64Encoded:
            "BAtzdHJlYW10eXBlZIHoA4QBQISEhBlOU011dGFibGVBdHRyaWJ1dGVkU3RyaW5nAISEEk5TQXR0cmli" +
            "dXRlZFN0cmluZwCEhAhOU09iamVjdACFkoSEhA9OU011dGFibGVTdHJpbmcBhIQITlNTdHJpbmcBlYQB" +
            "Kw51bnJlbGF0ZWQgYm9keYaEAmlJAQ6ShISEDE5TRGljdGlvbmFyeQCVhAFpAZKEmJgdX19rSU1NZXNz" +
            "YWdlUGFydEF0dHJpYnV0ZU5hbWWGkoSEhAhOU051bWJlcgCEhAdOU1ZhbHVlAJWEASqEhAFjnwGGhoY="))
        #expect(NativeMessageParts.structurallyVerifiedText(invalidPart) == nil)
    }

    @Test(arguments: ["reversed", "missing-child-link", "siblings", "nested-competitor", "duplicate-storage", "multipart-root", "unreferenced", "separated", "unknown-archive", "truncated-archive", "blob-multipart-le", "blob-multipart-be", "split-owner-le", "split-owner-be"], [false, true])
    func groupWorkerRefusesCompetingRolesBeforeOpeningUI(_ layout: String, _ file: Bool) throws {
        let encoding: ChatFixture.UTF16Encoding? = switch layout {
        case "blob-multipart-le", "split-owner-le": .littleEndian
        case "blob-multipart-be", "split-owner-be": .bigEndian
        default: nil
        }
        let (fx, request) = try groupCase(file: file, encoding: encoding)
        let worker = target(in: fx)
        try worker.validate(request, deadline: .millisecondsFromNow(30_000))
        let root = switch layout {
        case "separated": "apple-cli-test (other part)target previous (another part)group reply"
        case "reversed": "previous group reply"
        case "missing-child-link": "apple-cli-test target"
        case "multipart-root", "unreferenced": "apple-cli-test target previous group reply"
        default: "a different root"
        }
        try fx.insertMessage(rowid: 80, guid: "other-root", text: root, chatRowid: 2)
        if layout == "unknown-archive" {
            try fx.exec("UPDATE message SET attributedBody=X'00FF' WHERE ROWID=80")
        }
        if layout == "truncated-archive" {
            let corrupt = replyNativeArchive(root).dropLast().map { String(format: "%02x", $0) }.joined()
            try fx.exec("UPDATE message SET attributedBody=X'\(corrupt)' WHERE ROWID=80")
        }
        if !["unreferenced", "unknown-archive", "truncated-archive", "separated"].contains(layout) {
            let child = switch layout {
            case "missing-child-link", "duplicate-storage", "split-owner-le", "split-owner-be": "previous group reply"
            case "multipart-root", "blob-multipart-le", "blob-multipart-be": "unrelated reply"
            default: "apple-cli-test target"
            }
            try fx.insertMessage(rowid: 81, guid: "other-child", text: child, chatRowid: 2)
            if layout != "missing-child-link" {
                try fx.setThreadOriginator(rowid: 81, guidSQL: "'other-root'", partSQL: "'2:0'")
            }
        }
        if encoding != nil {
            // UTF-8 "other-root" bytes in a UTF-16 store.
            let alternate = layout.hasPrefix("split-owner") ? "apple-cli-test target" : "apple-cli-test target previous group reply"
            try fx.exec("INSERT INTO message(ROWID,guid,text) VALUES(82,X'6F746865722D726F6F74','\(alternate)')")
        }
        if layout == "duplicate-storage" {
            try fx.exec("INSERT INTO message(ROWID,guid,text) VALUES(82,CAST('other-root' AS BLOB),'apple-cli-test target')")
        }
        if layout == "nested-competitor" {
            try fx.exec("UPDATE message SET text='apple-cli-test target' WHERE ROWID=80; UPDATE message SET text='intermediate reply' WHERE ROWID=81")
            try fx.insertMessage(rowid: 82, guid: "nested-child", text: "previous group reply", chatRowid: 2)
            try fx.setThreadOriginator(rowid: 82, guidSQL: "'other-child'", partSQL: "'2:0'")
        }
        if layout == "siblings" {
            try fx.insertMessage(rowid: 82, guid: "other-sibling", text: "previous group reply", chatRowid: 2)
            try fx.setThreadOriginator(rowid: 82, guidSQL: "'other-root'", partSQL: "'2:0'")
        }
        let driver = FakeReplyDriver()
        var writes = 0, pastes = 0, sends = 0
        driver.replyBody.onSetValue = { _ in writes += 1 }
        let deadline = fiveSec()
        let result = try Composer(driver: driver,
            sendReturnKey: { _, _ in sends += 1 }, sendPasteKey: { _, _, _ in pastes += 1 })
            .send(request, deadline: deadline) { try worker.validate(request, deadline: deadline) }
        let reason = switch layout {
        case "unknown-archive": "reply-composer-archive-format"
        case "truncated-archive": "reply-composer-archive-typedstream"
        default: "target-drift-preflight"
        }
        #expect(result == .refused(reason))
        #expect(driver.openCount == 0)
        #expect(writes == 0 && pastes == 0 && sends == 0)
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian], ["dm-root", "dm-roster", "root", "witness", "roster", "competitor"])
    func ambiguousUTF16JoinStopsReplyBeforeOpening(_ encoding: ChatFixture.UTF16Encoding, _ edge: String) throws {
        let fixture: ChatFixture
        let request: MessagesReplySendRequest
        if edge.hasPrefix("dm-") {
            fixture = try dbFixture(encoding: encoding)
            try fixture.addThreadOriginatorColumns()
            request = try sendRequest()
        } else {
            (fixture, request) = try groupCase(file: false, encoding: encoding)
        }
        let target = self.target(in: fixture)
        try target.validate(request, deadline: fiveSec())
        switch edge {
        case "root", "dm-root": try fixture.exec("INSERT INTO chat_message_join VALUES(2,X'3730')")
        case "witness": try fixture.exec("INSERT INTO chat_message_join VALUES(2,X'3731')")
        case "roster": try fixture.exec("INSERT INTO chat_handle_join VALUES(X'31',1)")
        case "dm-roster": try fixture.exec("INSERT INTO chat_handle_join VALUES(X'33',1)")
        case "competitor":
            try fixture.insertMessage(rowid: 80, guid: "other-root", text: "apple-cli-test target", chatRowid: 2)
            try fixture.insertMessage(rowid: 81, guid: "other-child", text: "previous group reply", chatRowid: 3)
            try fixture.exec("INSERT INTO chat_message_join VALUES(3,X'3830')")
        default: Issue.record("Unknown fixture"); return
        }
        let driver = FakeReplyDriver()
        var returns = 0
        let result = try MessagesReplyComposerAXAutomation(driver: driver, sendReturnKey: { _, _ in returns += 1 })
            .send(request, deadline: fiveSec()) { try target.validate(request, deadline: $0) }
        #expect(driver.openCount == 0 && returns == 0)
        #expect(result == .refused("target-drift-preflight"))
    }

    @Test(arguments: ["apple-cli-test target", "previous group reply"])
    func oneSidedCandidateRequiresAnExistingChat(_ bubble: String) throws {
        let (fx, request) = try groupCase(file: false)
        try fx.insertMessage(rowid: 80, guid: "other-candidate", text: bubble, chatRowid: 2)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec())
        try fx.exec("UPDATE chat_message_join SET chat_id=9999 WHERE message_id=80")
        let driver = FakeReplyDriver()
        var returns = 0
        let outcome = try testAX(driver) { returns += 1 }
            .send(request, deadline: fiveSec()) { try worker.validate(request, deadline: $0) }
        #expect(outcome == .refused("target-drift-preflight"))
        #expect(driver.openCount == 0 && returns == 0)
    }

    @Test func unlinkedWitnessTextsInDifferentChatsDoNotCompete() throws {
        let (fx, request) = try groupCase(file: true)
        try fx.insertMessage(rowid: 80, guid: "other-root", text: "apple-cli-test target", chatRowid: 2)
        try fx.insertMessage(rowid: 81, guid: "unlinked-child", text: "previous group reply", chatRowid: 3)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec())
        try fx.exec("UPDATE chat_message_join SET chat_id=1 WHERE message_id=81")
        expectTargetDrift(worker, request)
        try fx.exec("UPDATE chat_message_join SET chat_id=9999 WHERE message_id=81")
        let driver = FakeReplyDriver()
        var returns = 0
        let result = try MessagesReplyComposerAXAutomation(driver: driver, sendReturnKey: { _, _ in returns += 1 })
            .send(request, deadline: fiveSec()) { try worker.validate(request, deadline: $0) }
        #expect(result == .refused("target-drift-preflight"))
        #expect(driver.openCount == 0 && returns == 0)
    }

    @Test func workerReportsExpiredDatabaseBudgetWhileActionIsLive() throws {
        let (fixture, request) = try groupCase(file: false)
        let worker = target(in: fixture)
        let actionDeadline = Deadline.millisecondsFromNow(30_000)
        #expect(throws: AXFailure.deadlineExpired) {
            try worker.validate(request, deadline: actionDeadline, maximumReadSeconds: 0.000000001)
        }
        #expect(!actionDeadline.expired)
        try worker.validate(request, deadline: actionDeadline)
    }

    @Test(arguments: [false, true])
    func groupWorkerDistinguishesWholeTextFromJoinedPartRanges(split: Bool) throws {
        let (fx, request) = try groupCase(file: false)
        let text = "apple-cli-test [gap]target previous [gap]group reply"
        let spans: [(NSAttributedString.Key, Any, NSRange)]
        if split {
            spans = [("apple-cli-test ", 0), ("target", 0), ("previous ", 1), ("group reply", 1)].map {
                (replyNativePartKey, NSNumber(value: $0.1), replyRange(text, $0.0))
            }
        } else {
            spans = [(replyNativePartKey, NSNumber(value: 0), replyRange(text, text))]
        }
        let archive = replyNativeArchive(text, spans)
        try fx.insertMessage(rowid: 80, guid: "unreferenced-message", text: text, attributedBody: archive, chatRowid: 2)
        let worker = target(in: fx)
        if split {
            #expect(throws: AXFailure.targetDrift) {
                try worker.validate(request, deadline: .millisecondsFromNow(30_000))
            }
        } else {
            try worker.validate(request, deadline: .millisecondsFromNow(30_000))
        }
    }

    @Test(arguments: [ChatFixture.UTF16Encoding.littleEndian, .bigEndian], [false, true])
    func groupWorkerRefusesMalformedCompetingUTF16(_ encoding: ChatFixture.UTF16Encoding, malformedParent: Bool) throws {
        let (fx, request) = try groupCase(file: false, encoding: encoding)
        let worker = target(in: fx)
        try worker.validate(request, deadline: .millisecondsFromNow(30_000))
        let bytes = encoding == .littleEndian ? "00D8" : "D800"
        if malformedParent {
            try fx.exec("INSERT INTO message(guid,text) VALUES('�','different root')")
            try fx.exec("INSERT INTO message(guid,text,thread_originator_guid) VALUES('other-child','previous group reply',CAST(X'\(bytes)' AS TEXT))")
        } else {
            try fx.exec("INSERT INTO message(guid,text) VALUES('malformed-other',CAST(X'\(bytes)' AS TEXT))")
        }
        #expect(throws: AXFailure.targetDrift) {
            try worker.validate(request, deadline: .millisecondsFromNow(30_000))
        }
    }

    @Test func groupWorkerRefusesSingleIndexWithUnmappedRootText() throws {
        let (fx, request) = try groupCase(file: false)
        let body = "apple-cli-test target"
        let partial = replyNativeArchive(body, [(replyNativePartKey, NSNumber(value: 2), replyRange(body, "target"))])
        let bytes = partial.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(bytes)' WHERE ROWID=70")
        #expect(throws: AXFailure.targetDrift) {
            try self.target(in: fx).validate(request, deadline: fiveSec())
        }
    }

    @Test func groupWorkerBindsRootTextToTheNativeArchive() throws {
        let (fx, request) = try groupCase(file: false)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec())
        let other = "changed archive alone"
        let archive = NSArchiver.archivedData(withRootObject: NSAttributedString(string: other,
            attributes: [NSAttributedString.Key("__kIMMessagePartAttributeName"): NSNumber(value: 2)]))
        let bytes = archive.map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(bytes)' WHERE ROWID=70")
        expectTargetDrift(worker, request)
    }

    @Test func groupWorkerRefusesChangedWitnessAuthorship() throws {
        let (fx, request) = try groupCase(file: false)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec())
        try fx.exec("UPDATE message SET is_from_me=1 WHERE ROWID=71")
        expectTargetDrift(worker, request)
    }

    @Test(arguments: ["is_sent", "error", "total_bytes"])
    func changedReceiptSchemaVetoesDispatch(_ column: String) throws {
        let file = column == "total_bytes"
        let (fx, request) = try groupCase(file: file)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec())
        let table = file ? "attachment" : "message"
        try fx.exec("ALTER TABLE \(table) RENAME COLUMN \(column) TO missing")
        #expect(throws: AXFailure.targetDrift) {
            try worker.validate(request, deadline: fiveSec(), checkingBindingOnly: true)
        }
    }

    private func expectTargetDrift(_ worker: MessagesReplyWorkerTarget, _ request: MessagesReplySendRequest,
                                   at location: SourceLocation = #_sourceLocation) {
        #expect(throws: AXFailure.targetDrift, sourceLocation: location) {
            try worker.validate(request, deadline: fiveSec())
        }
    }

    private func target(in fx: ChatFixture) -> MessagesReplyWorkerTarget {
        MessagesReplyWorkerTarget(databasePath: fx.path)
    }

    @Test(arguments: [true, false], ["", "\u{301}"])
    func markerAloneVetoesReply(witness: Bool, suffix: String) throws {
        let body = "apple-cli-test target\u{fffc}" + suffix
        let (fx, group) = try groupCase(file: false, root: body)
        if !witness {
            try fx.exec("UPDATE chat_message_join SET chat_id=3 WHERE message_id=70")
        }
        let request = witness ? group : try sendRequest(body: body)
        #expect(throws: AXFailure.targetDrift) {
            try target(in: fx).validate(request, deadline: fiveSec())
        }
    }

    @Test func groupWorkerRefusesAnAttachmentEdgeAddedToATextRoot() throws {
        let (fx, request) = try groupCase(file: false)
        let worker = target(in: fx)
        try worker.validate(request, deadline: fiveSec())
        try fx.exec("INSERT INTO message_attachment_join VALUES(70,900)")
        expectTargetDrift(worker, request)
    }

    @Test func groupWorkerAcceptsPlainTextWitnessAndRefusesReplacedRow() throws {
        let (fx, request) = try groupCase(file: false)
        let worker = target(in: fx)
        try fx.exec("UPDATE message SET attributedBody=NULL WHERE ROWID=71")
        try worker.validate(request, deadline: fiveSec())
        try fx.exec("UPDATE message SET ROWID=72 WHERE ROWID=71; UPDATE chat_message_join SET message_id=72 WHERE message_id=71")
        expectTargetDrift(worker, request)
    }

    @Test func groupWorkerReportsStoreCapacityForOversizedValues() throws {
        let (fixture, request) = try groupCase(file: false)
        let worker = target(in: fixture)
        try worker.validate(request, deadline: fiveSec())
        try fixture.exec("INSERT INTO message(guid,text,attributedBody) VALUES('oversized','unrelated',zeroblob(2097153))")
        #expect(throws: AXFailure.replyStoreCapacity) {
            try worker.validate(request, deadline: fiveSec())
        }
    }

    @Test(arguments: [false, true])
    func groupWorkerRechecksTheStoreWideReplyLimit(file: Bool) throws {
        let (fx, request) = try groupCase(file: file)
        try fx.exec("""
            WITH RECURSIVE series(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM series WHERE i<32767)
            INSERT INTO message(guid,text,thread_originator_guid,thread_originator_part)
            SELECT 'filler-'||i,'unrelated','elsewhere','0' FROM series
            """)
        let worker = target(in: fx)
        try worker.validate(request, deadline: .millisecondsFromNow(30_000))
        #expect(throws: AXFailure.replyStoreCapacity) {
            try worker.validate(request, deadline: .millisecondsFromNow(30_000), reservingReplySlot: true)
        }
        try fx.exec("INSERT INTO message(guid,text,thread_originator_guid) VALUES('new-outgoing','sent reply','message-guid')")
        try worker.validate(request, deadline: .millisecondsFromNow(30_000), checkingBindingOnly: true)
        #expect(throws: AXFailure.replyStoreCapacity) { try worker.validate(request, deadline: .millisecondsFromNow(30_000)) }
    }

    @Test(arguments: [32767, 32768])
    func groupReturnReservesOneLinkedRowForRetainedPanel(_ initialRows: Int) throws {
        let (fx, request) = try groupCase(file: false)
        try fx.exec("""
            WITH RECURSIVE series(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM series WHERE i<\(initialRows - 1))
            INSERT INTO message(guid,text,thread_originator_guid,thread_originator_part)
            SELECT 'filler-'||i,'unrelated','elsewhere','0' FROM series
            """)
        let driver = FakeReplyDriver()
        _ = addPanel(in: driver)
        let target = target(in: fx)
        var returns = 0, elapsed: UInt64 = 0
        let deadline = WorkerDeadline.millisecondsFromNow(30_000)
        var insertions = 0
        driver.replyBody.onSetValue = { _ in insertions += 1 }
        let result = try Composer(driver: driver, readinessNow: { elapsed }, readinessPause: { elapsed += $0 },
            sendReturnKey: { _, _ in
                returns += 1
                try fx.exec("INSERT INTO message(guid,text,thread_originator_guid) VALUES('new-outgoing','reply','message-guid')")
                driver.replyBody.applyBodyText("")
            }).send(request, deadline: deadline, dispatchTargetCheck: { limit in
                try target.validate(request, deadline: limit, reservingReplySlot: true)
            }) { limit in
                if returns > 0 {
                    #expect(elapsed == 50_000_000)
                    #expect(limit.uptimeNanoseconds < deadline.uptimeNanoseconds)
                    try target.validate(request, deadline: limit)
                }
            }
        if initialRows == 32767 {
            #expect(returns == 1 && driver.replyTranscript.performed == ["AXCancel"])
            #expect(result == .ack(SendDetail.retainedEmptyCancelledVerified))
        } else {
            #expect(returns == 0 && driver.noPanelAction)
            #expect(insertions == 0 && !driver.replyVisible)
            #expect(result == .refused("reply-store-capacity-exhausted"))
        }
    }

    @Test(arguments: [false, true], [70, 71])
    func witnessedDirectReplyRefusesServiceDriftBeforeSubmission(file: Bool, changedRow: Int) throws {
        let (fixture, original) = try groupCase(file: file)
        let request = try witnessedDirectRequest(fixture: fixture, original: original)
        let target = self.target(in: fixture)
        try target.validate(request, deadline: fiveSec())
        try fixture.exec("UPDATE message SET service='SMS' WHERE ROWID=\(changedRow)")
        let driver = FakeReplyDriver()
        var returns = 0
        let automation = testAX(driver) { returns += 1 }
        let outcome = try automation.send(request, deadline: fiveSec()) {
            try target.validate(request, deadline: fiveSec())
        }
        guard case .refused = outcome else { Issue.record("Expected service mismatch refusal"); return }
        #expect(outcome == .refused("target-drift-preflight"))
        #expect(driver.openCount == 0)
        #expect(driver.sendMessage.performed.isEmpty)
        #expect(returns == 0)
    }

    private func witnessedDirectRequest(fixture: ChatFixture, original: MessagesReplySendRequest) throws -> MessagesReplySendRequest {
        try fixture.exec("UPDATE chat_message_join SET chat_id=3 WHERE message_id IN (70,71)")
        let witness = try #require(original.threadWitness)
        return try MessagesReplySendRequest(chatGUID: "iMessage;-;+12125550100", messageGUID: original.messageGUID,
            nativePartIndex: original.nativePartIndex, nativePartGUID: original.nativePartGUID,
            expectedChatRowID: 3, expectedMessageRowID: original.expectedMessageRowID, highwater: original.highwater,
            expectedParticipantHandles: ["+12125550100"], expectedIsFromMe: original.expectedIsFromMe,
            expectedBodySHA256: original.expectedBodySHA256, expectedBodyUTF8Length: original.expectedBodyUTF8Length,
            requiredBodyPrefix: original.requiredBodyPrefix, text: original.text, attachmentDraft: original.attachmentDraft,
            threadWitness: .init(childRowID: witness.childRowID, childGUID: witness.childGUID,
                                childIsFromMe: witness.childIsFromMe, childDigest: witness.childDigest, directChat: true))
    }

    private func groupCase(file: Bool, root: String = "apple-cli-test target", encoding: ChatFixture.UTF16Encoding? = nil, text: String = "reply") throws -> (ChatFixture, MessagesReplySendRequest) {
        let fx = try ChatFixture(utf16Encoding: encoding)
        try fx.addThreadOriginatorColumns()
        try fx.exec("ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1")
        let child = "previous group reply"
        func archive(_ text: String) -> Data {
            NSArchiver.archivedData(withRootObject: NSAttributedString(string: text,
                attributes: [NSAttributedString.Key("__kIMMessagePartAttributeName"): NSNumber(value: 2)]))
        }
        // The shared history fixture contains a partial legacy blob. Give its unrelated
        // message a complete native archive so ambiguity tests start with a valid store.
        let legacyBody = archive("decoded body").map { String(format: "%02x", $0) }.joined()
        try fx.exec("UPDATE message SET attributedBody=X'\(legacyBody)' WHERE ROWID=3")
        try fx.insertMessage(rowid: 70, guid: "message-guid", text: root, attributedBody: archive(root), chatRowid: 1)
        try fx.insertMessage(rowid: 71, guid: "child-guid", text: child, attributedBody: archive(child), chatRowid: 1)
        try fx.setThreadOriginator(rowid: 71, guidSQL: "'message-guid'", partSQL: "'2:0'")
        let attachment = file ? try attachmentDraftPayload().1 : nil
        let request = try MessagesReplySendRequest(chatGUID: "iMessage;+;chat999", messageGUID: "message-guid",
            nativePartIndex: 2, nativePartGUID: "p:2/message-guid", expectedChatRowID: 1, expectedMessageRowID: 70, highwater: 71,
            expectedParticipantHandles: ["+12125550101", "+12125550102"], expectedIsFromMe: false,
            expectedBodySHA256: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: root).value,
            expectedBodyUTF8Length: root.utf8.count, requiredBodyPrefix: "apple-cli-test", text: file ? nil : text,
            attachmentDraft: attachment, threadWitness: .init(childRowID: 71, childGUID: "child-guid", childIsFromMe: false,
                childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: child).value))
        return (fx, request)
    }

    private func witnessPair() throws -> ReplyThreadWitness {
        try ReplyThreadWitness(childRowID: 71, childGUID: "child-guid", childIsFromMe: false,
                               childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "previous group reply").value)
    }

    private func addPanel(in driver: Driver, variant: String = "exact") -> Node {
        func bubble(_ text: String) -> Node {
            let node = Node(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
            node.bubbleText = text
            node.windowOverride = driver.window
            return node
        }
        let body = "apple-cli-test target", child = "previous group reply"
        let root = bubble(body)
        root.actionNames = driver.message.actionNames
        root.onAction = driver.message.onAction
        driver.mainTranscript.staticChildren = [root]
        root.parentNode = driver.mainTranscript
        let shownRoot = bubble(body), prior = bubble(child)
        var visible = [shownRoot]
        if variant != "missing" { visible.append(prior) }
        if variant == "duplicate" { visible.append(bubble(child)) }
        if variant == "alternating" {
            var showRoot = false
            driver.replyTranscript.dynamicChildren = {
                showRoot.toggle()
                return [showRoot ? shownRoot : prior]
            }
        }
        driver.replyTranscript.staticChildren = visible
        for node in visible { node.parentNode = driver.replyTranscript }
        return prior
    }

    @Test(arguments: ["restored", "ambiguous-row", "changed-panel"])
    func groupSendDoesNotRepeatReturnOrCancelWithAmbiguousSavedReply(variant: String) throws {
        let retained = variant != "restored"
        let text = variant == "changed-panel" ? "outgoing reply" : "quoting previous group reply"
        let (fx, request) = try groupCase(file: false, text: text)
        let target = self.target(in: fx)
        let driver = FakeReplyDriver()
        let witness = addPanel(in: driver)
        let deadline = WorkerDeadline.millisecondsFromNow(30_000)
        var returns = 0, fullChecksAfterReturn = 0, bindingsBeforeReply = 0, bindingsAfterReturn = 0
        let outcome = try testAX(driver) {
            returns += 1
            try fx.insertMessage(rowid: 72, guid: "saved-reply", text: text, chatRowid: 1)
            try fx.setThreadOriginator(rowid: 72, guidSQL: "'message-guid'", partSQL: "'2:0'")
            if variant == "changed-panel" { witness.bubbleText = "different text" }
            driver.replyBody.applyBodyText("")
            driver.replyVisible = retained
        }.send(request, deadline: deadline, bindingCheck: { bound in
                if returns == 0 {
                    #expect(driver.message.performed.isEmpty)
                    #expect(bound.uptimeNanoseconds < deadline.uptimeNanoseconds)
                    bindingsBeforeReply += 1
                } else {
                    bindingsAfterReturn += 1
                }
                try target.validate(request, deadline: bound, checkingBindingOnly: true)
            }) {
                if returns > 0 { fullChecksAfterReturn += 1 }
                try target.validate(request, deadline: deadline)
            }
        #expect(returns == 1 && bindingsBeforeReply == 1 && bindingsAfterReturn == 0)
        #expect(fullChecksAfterReturn == (retained ? 1 : 0))
        #expect(driver.noPanelAction)
        if retained {
            #expect(outcome == .refused("target-drift-verification"))
        } else {
            #expect(outcome == .ack(SendDetail.alreadyRestoredVerified))
        }
    }

    @Test func groupTextRechecksWitnessAfterComposerRevalidation() throws {
        let driver = FakeReplyDriver()
        let witness = addPanel(in: driver)
        let request = try sendRequest(witness: witnessPair())
        var writes = 0, returns = 0, changed = false
        driver.replyBody.onSetValue = { _ in writes += 1 }
        let outcome = try testAX(driver) { returns += 1 }.send(request, deadline: fiveSec()) {
                if driver.replyVisible {
                    driver.window.onChildrenRead = {
                        changed = true
                        witness.bubbleText = "another group reply"
                    }
                }
            }
        #expect(changed)
        #expect(writes == 0 && returns == 0)
        #expect(driver.replyBody.bodyText.isEmpty && driver.noPanelAction)
        guard case .refused = outcome else { Issue.record("A changed witness must refuse"); return }
    }

    @Test(arguments: [false, true])
    func groupPanelTraversalPreservesConcurrentDraft(afterReturn: Bool) throws {
        let driver = FakeReplyDriver()
        let prior = addPanel(in: driver)
        let draft = "a concurrent draft"
        let request = try sendRequest(witness: witnessPair())
        var writes = 0, returns = 0, checks = 0
        driver.replyBody.onSetValue = { _ in writes += 1 }
        let arm = { prior.onBubble = { driver.replyBody.applyBodyText(draft) } }
        _ = try testAX(driver) {
            returns += 1
            driver.replyBody.applyBodyText("")
            arm()
        }.send(request, deadline: fiveSec()) {
                checks += 1
                if !afterReturn && driver.replyVisible { arm() }
            }
        #expect(checks > 0)
        #expect(writes == (afterReturn ? 1 : 0))
        #expect(returns == (afterReturn ? 1 : 0))
        #expect(driver.replyBody.bodyText == draft)
        #expect(driver.noPanelAction)
    }

    @Test(arguments: [false, true])
    func groupPreservesPanelWhenSameTextWitnessIsReplaced(afterReturn: Bool) throws {
        let driver = FakeReplyDriver()
        let prior = addPanel(in: driver)
        let request = try sendRequest(witness: witnessPair())
        func replaceWitness() {
            let replacement = Node(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
            replacement.bubbleText = prior.bubbleText
            replacement.windowOverride = driver.window
            replacement.parentNode = driver.replyTranscript
            driver.replyTranscript.staticChildren = driver.replyTranscript.staticChildren.map { $0 === prior ? replacement : $0 }
        }
        var returns = 0
        driver.replyBody.onSetValue = { _ in if !afterReturn { replaceWitness() } }
        let result = try testAX(driver) {
            returns += 1
            if afterReturn { replaceWitness() }
            driver.replyBody.applyBodyText("")
        }.send(request, deadline: fiveSec()) {}
        #expect(returns == (afterReturn ? 1 : 0))
        #expect(driver.noPanelAction && driver.replyVisible)
        guard case .refused = result else { Issue.record("A replacement witness must prevent the next action"); return }
    }

    @Test(arguments: [false, true])
    func afterCancelCountChangeKeepsCancellationReceipt(uncertainCancel: Bool) throws {
        var reads = 0
        let (_, group) = try groupCase(file: true)
        let result = try mockFile(retainEmptyAfterSend: true, input: group,
            configure: { driver, _ in _ = addPanel(in: driver) }) { driver in
            driver.replyTranscript.onAction = { name in
                #expect(name == "AXCancel")
                driver.replyVisible = false
                if uncertainCancel { throw MessagesAXRouteDrift(.relationshipCountChanged) }
                driver.window.onChildrenRead = {
                    reads += 1
                    if reads == 1 { throw MessagesAXRouteDrift(.relationshipCountChanged) }
                }
            }
        }
        #expect(result.presses == 1 && result.opens == 1)
        #expect(result.driver.replyTranscript.performed == ["AXCancel"])
        if uncertainCancel {
            guard case .refused = result.outcome else { Issue.record("Uncertain cancellation must refuse"); return }
        } else {
            #expect(reads > 1)
            #expect(result.outcome == .ack(SendDetail.retainedEmptyCancelledVerified))
        }
    }

    @Test(arguments: [false, true])
    func groupTextPreservesAttachmentAppearingDuringFinalPanelCheck(beforeInsert: Bool) throws {
        let driver = FakeReplyDriver()
        let prior = addPanel(in: driver)
        let request = try sendRequest(witness: witnessPair())
        let file = FakeReplyNode(roleValue: "AXImage")
        file.windowOverride = driver.window
        let arm = { prior.onBubble = { driver.replyBody.staticChildren = [file] } }
        var writes = 0, returns = 0
        driver.replyBody.onSetValue = { _ in writes += 1; arm() }
        let outcome = try testAX(driver) { returns += 1 }.send(request, deadline: fiveSec()) {
                if beforeInsert && driver.replyVisible { arm() }
            }
        #expect(writes == (beforeInsert ? 0 : 1))
        #expect(returns == 0 && driver.noPanelAction)
        #expect(driver.replyBody.staticChildren.first === file)
        #expect(outcome == .refused("reply-composer-attachment-evidence"))
    }

    @Test(arguments: [false, true])
    func groupFileSendsIdentifiedChildOrLinkedEmbeddedImageOnce(visibleAttachment: Bool) throws {
        let witness = try witnessPair()
        let result = try mockFile(witness: witness,
            configure: { driver, _ in _ = addPanel(in: driver) }) { driver in
                if !visibleAttachment {
                    let file = FakeReplyNode(roleValue: "AXImage")
                    file.windowOverride = driver.window
                    driver.replyBody.staticChildren = []
                    driver.replyBody.embeddedAttachment = file
                    file.staticLinked = [driver.mainTranscript]
                }
            }
        #expect(result.opens == 1 && result.presses == 1)
        #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        #expect(result.clipboard.current.items == result.clipboard.original.items)
    }

    @Test(arguments: [false, true])
    func groupPreservesNestedDraftAttachmentBeforeReturnOrCancel(afterReturn: Bool) throws {
        let driver = FakeReplyDriver()
        _ = addPanel(in: driver)
        let container = FakeReplyNode(roleValue: "AXGroup")
        container.windowOverride = driver.window
        container.staticChildren = [Node(roleValue: "AXImage")]
        let request = try sendRequest(witness: witnessPair())
        var returns = 0
        driver.replyBody.onSetValue = { _ in if !afterReturn { driver.replyBody.staticChildren = [container] } }
        let result = try testAX(driver) {
            returns += 1
            driver.replyBody.applyBodyText("")
            driver.replyBody.staticChildren = [container]
        }.send(request, deadline: fiveSec())
        #expect(returns == (afterReturn ? 1 : 0))
        #expect(driver.replyBody.staticChildren.first === container && driver.noPanelAction)
        guard case .refused = result else { Issue.record("Nested draft attachment must refuse"); return }
    }

    @Test(arguments: ["insert", "return", "cancel"],
          ["child", "missing-count", "unsupported-count", "count-disagreement", "count-disagreement-during-text", "nested-duplicate", "link", "child-during-text", "ancestry-during-text"])
    func groupDetectsAttachmentDuringLastWitnessOrTextRead(_ phase: String, _ evidence: String) throws {
        var baselineReads = 0
        for inject in [false, true] {
            let driver = FakeReplyDriver()
            let prior = addPanel(in: driver)
            let file = FakeReplyNode(roleValue: "AXImage")
            file.windowOverride = driver.window
            let request = try sendRequest(witness: witnessPair())
            let nested = Node(roleValue: "AXGroup")
            if evidence == "nested-duplicate" { driver.replyTranscript.staticChildren.insert(nested, at: 0) }
            var writes = 0, returns = 0, reads = 0
            let observe = {
                let current = returns > 0 ? "cancel" : (writes > 0 ? "return" : "insert")
                if current == phase && driver.noPanelAction {
                    reads += 1
                    if inject && reads == baselineReads {
                        if evidence == "nested-duplicate" {
                            let duplicate = FakeReplyNode(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
                            duplicate.bubbleText = prior.bubbleText
                            duplicate.windowOverride = driver.window
                            nested.staticChildren = [duplicate]
                        } else if evidence == "ancestry-during-text" {
                            driver.replyBody.parentOverride = { driver.normalBody }
                        } else if evidence == "link" {
                            driver.replyBody.staticLinked = [file]
                        } else {
                            driver.replyBody.staticChildren = [file]
                            if evidence.hasPrefix("count-disagreement") { driver.replyBody.childCountOverride = .available(0) }
                            if evidence == "missing-count" { driver.replyBody.childCountOverride = .noValue }
                            if evidence == "unsupported-count" { driver.replyBody.childCountOverride = .unsupported }
                        }
                    }
                }
            }
            if evidence.hasSuffix("-during-text") { driver.replyBody.onSnapshot = observe }
            else { prior.onBubble = observe }
            driver.replyBody.onSetValue = { _ in writes += 1 }
            let outcome = try testAX(driver) { returns += 1; driver.replyBody.applyBodyText("") }
                .send(request, deadline: fiveSec())
            if inject {
                if evidence == "nested-duplicate" {
                    #expect(nested.staticChildren.count == 1)
                } else if evidence == "ancestry-during-text" {
                    #expect(driver.replyBody.parentOverride?() === driver.normalBody)
                } else {
                    #expect((evidence == "link" ? driver.replyBody.staticLinked : driver.replyBody.staticChildren).first === file)
                }
                #expect(writes == (phase == "insert" ? 0 : 1))
                #expect(returns == (phase == "cancel" ? 1 : 0))
                #expect(driver.noPanelAction)
                guard case .refused = outcome else { Issue.record("Late attachment must preserve the draft"); return }
            } else {
                #expect(writes == 1 && returns == 1 && reads > 0)
                #expect(driver.replyTranscript.performed == ["AXCancel"])
                baselineReads = reads
            }
        }
    }

    @Test func groupChooserStopsOnClipboardObservationTimeout() throws {
        let witness = try witnessPair()
        let result = try mockFile(witness: witness, configure: { driver, clipboard in
            _ = addPanel(in: driver)
            driver.onChooser = {
                clipboard.onEmptyCheck = { throw AXFailure.deadlineExpired }
            }
        }) { _ in }
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.current == result.clipboard.original && result.clipboard.restoredSnapshots.isEmpty)
    }

    @Test(arguments: [MessagesAXRelationshipCount.noValue, .unsupported])
    func groupFilePreservesUnverifiedDraftBeforeOpen(_ unavailable: MessagesAXRelationshipCount) throws {
        let witness = try witnessPair()
        let result = try mockFile(witness: witness, configure: { driver, clipboard in
            let prior = addPanel(in: driver)
            driver.onChooser = {
                prior.onBubble = { driver.replyBody.childCountOverride = unavailable }
            }
        }) { _ in }
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.driver.noPanelAction)
        #expect(result.clipboard.restoredSnapshots.isEmpty)
        guard case .refused = result.outcome else { Issue.record("Unverified group draft must refuse file submission"); return }
    }

    @Test(arguments: ["child", "link", "count-unavailable"])
    func groupFilePreservesDraftChangedDuringLastWitnessRead(_ change: String) throws {
        let witness = try witnessPair()
        var baselineReads = 0
        for inject in [false, true] {
            var prior: Node?
            var reads = 0
            let result = try mockFile(witness: witness,
                configure: { driver, _ in prior = addPanel(in: driver) },
                beforePress: { driver in
                    prior?.onBubble = {
                        guard driver.replyVisible else { return }
                        reads += 1
                        if inject && reads == baselineReads {
                            let extra = Node(roleValue: "AXImage")
                            extra.windowOverride = driver.window
                            switch change {
                            case "child": driver.replyBody.staticChildren = [extra]
                            case "link": driver.replyBody.staticLinked = [extra]
                            default: driver.replyBody.childCountOverride = .unsupported
                            }
                        }
                    }
                }) { _ in }
            #expect(result.opens == 1 && result.driver.noPanelAction)
            if inject {
                #expect(reads == baselineReads && result.presses == 0)
                #expect(result.outcome == fileUnverified)
            } else {
                #expect(reads > 0 && result.presses == 1)
                #expect(result.outcome == restoredAck)
                baselineReads = reads
            }
        }
    }

    @Test(arguments: ["file-path", "replacement"])
    func identifiedFileChangeDuringLastWitnessReadStopsSend(_ change: String) throws {
        let (_, attachment) = try attachmentDraftPayload()
        let witness = try witnessPair()
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        var lastRead = 0
        for inject in [false, true] {
            var reads = 0
            var dispatched = false
            var retainedWitness: FakeReplyNode?
            let file = attachmentNode()
            let result = try mockFile(input: request, configure: { driver, _ in
                retainedWitness = addPanel(in: driver)
            }, beforePress: { driver in
                retainedWitness?.onBubble = {
                    guard !dispatched else { return }
                    reads += 1
                    guard inject && reads == lastRead else { return }
                    if change == "file-path" {
                        file.stringAttributes["AXPath"] = "/other/file"
                    } else {
                        let replacement = attachmentNode()
                        replacement.windowOverride = driver.window
                        driver.replyBody.staticChildren = [replacement]
                    }
                }
            }, afterPress: { _ in dispatched = true }) { driver in
                file.windowOverride = driver.window
                file.stringAttributes["AXPath"] = attachment.copyPath
                driver.replyBody.staticChildren = [file]
            }
            if inject {
                #expect(reads == lastRead && result.presses == 0)
                #expect(result.outcome == fileUnverified)
            } else {
                #expect(reads > 0 && result.presses == 1)
                lastRead = reads
            }
        }
    }

    @Test(arguments: [false, true])
    func retainedDirectPanelStaysOpenEvenWithDuplicateTextAfterReturn(introduceDuplicate: Bool) throws {
        let (fixture, _) = try groupCase(file: false)
        try fixture.exec("UPDATE chat_message_join SET chat_id=3 WHERE message_id=70")
        let request = try sendRequest()
        let target = self.target(in: fixture)
        let deadline = fiveSec()
        let driver = FakeReplyDriver()
        var returns = 0
        let automation = testAX(driver) {
            returns += 1
            driver.replyBody.applyBodyText("")
            if introduceDuplicate {
                try fixture.insertMessage(rowid: 90, guid: "competing-root", text: "apple-cli-test target", chatRowid: 1)
            }
        }
        let result = try automation.send(request, deadline: deadline, bindingCheck: { limit in
            try target.validate(request, deadline: limit, checkingBindingOnly: true)
        }, dispatchTargetCheck: { limit in
            try target.validate(request, deadline: limit, reservingReplySlot: true)
        }) { limit in try target.validate(request, deadline: limit) }
        #expect(returns == 1)
        if introduceDuplicate {
            #expect(driver.noPanelAction && driver.replyVisible)
            guard case .refused = result else { Issue.record("Expected unverified DM cleanup"); return }
        } else {
            #expect(result == .refused("reply-composer-cleanup-failed"))
            #expect(driver.noPanelAction)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func textReturnRequiresTheSameFocusedFieldAfterItsFinalRead(group: Bool, fieldAlsoUnfocused: Bool) throws {
        let driver = FakeReplyDriver()
        let witness = group ? try witnessPair() : nil
        if group { _ = addPanel(in: driver) }
        var returns = 0, switched = false
        driver.replyBody.onSetValue = { value in
            guard !value.isEmpty else { return }
            driver.replyBody.onFieldRead = {
                switched = true
                driver.normalBody.applyBodyText("other unsent draft")
                driver.appFocusedOverride = driver.normalBody
                if fieldAlsoUnfocused { driver.replyBody.focusedValue = false }
            }
        }
        let result = try testAX(driver) { returns += 1 }.send(sendRequest(witness: witness), deadline: fiveSec())
        #expect(switched && returns == 0 && driver.normalBody.bodyText == "other unsent draft")
        guard case .refused = result else { Issue.record("Sent Return to a different composer"); return }
    }

    @Test func groupCleanupLeavesPanelWhenFinalEmptyReadLosesFocus() throws {
        let witness = try witnessPair()
        let driver = FakeReplyDriver()
        _ = addPanel(in: driver)
        var returns = 0
        let outcome = try testAX(driver) {
            returns += 1
            driver.replyBody.applyBodyText("")
            driver.replyBody.onSnapshot = { driver.appFocusedOverride = driver.normalBody }
        }.send(sendRequest(witness: witness), deadline: fiveSec())
        #expect(returns == 1 && driver.noPanelAction && driver.replyVisible)
        #expect(outcome == .refused("reply-composer-ownership-drift"))
    }

    @Test(arguments: ["transcript", "duplicate-bubble", "nested-duplicate", "changed-witness-text", "sibling-text"])
    func groupCleanupPreservesPanelWhenAnotherTargetAppearsDuringFinalWitnessRead(_ change: String) throws {
        let witness = try witnessPair()
        var finalRead = 0
        for inject in [false, true] {
            let driver = FakeReplyDriver()
            let prior = addPanel(in: driver)
            let sibling = FakeReplyNode(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
            if change == "sibling-text" {
                sibling.bubbleText = "another existing bubble"
                sibling.windowOverride = driver.window
                sibling.parentNode = driver.replyTranscript
                driver.replyTranscript.staticChildren.insert(sibling, at: 0)
            }
            let parent: Node
            if change == "nested-duplicate" {
                parent = Node(roleValue: "AXGroup", staticChildren: [prior])
                parent.parentNode = driver.replyTranscript
                parent.windowOverride = driver.window
                prior.parentNode = parent
                driver.replyTranscript.staticChildren = driver.replyTranscript.staticChildren.map { $0 === prior ? parent : $0 }
            } else { parent = driver.replyTranscript }
            var reads = 0, returns = 0
            let outcome = try testAX(driver) {
                returns += 1
                driver.replyBody.applyBodyText("")
                prior.onBubble = {
                    guard driver.noPanelAction else { return }
                    reads += 1
                    if inject && reads == finalRead {
                        let extra = Node(roleValue: "AXCollection", identifierValue: "TranscriptCollectionView")
                        extra.windowOverride = driver.window
                        if change == "transcript" {
                            driver.extraWindowChildren.append(extra)
                        } else if change == "sibling-text" {
                            sibling.bubbleText = prior.bubbleText
                        } else if change == "changed-witness-text" {
                            prior.bubbleText = "different thread witness"
                        } else {
                            let duplicate = FakeReplyNode(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
                            duplicate.bubbleText = prior.bubbleText
                            duplicate.windowOverride = driver.window
                            duplicate.parentNode = parent
                            parent.staticChildren.append(duplicate)
                        }
                    }
                }
            }.send(sendRequest(witness: witness), deadline: fiveSec())
            #expect(returns == 1)
            if inject {
                #expect(reads == finalRead && driver.noPanelAction && driver.replyVisible)
                guard case .refused = outcome else { Issue.record("Competing transcript accepted"); return }
            } else {
                #expect(reads > 0 && driver.replyTranscript.performed == ["AXCancel"])
                finalRead = reads
            }
        }
    }

    @Test(arguments: [false, true])
    func groupCleanupRequiresVisibleDraftAndConsistentEmptyChildList(detach: Bool) throws {
        let driver = FakeReplyDriver()
        let prior = addPanel(in: driver)
        let witness = try witnessPair()
        var returns = 0
        let outcome = try testAX(driver) {
            returns += 1
            driver.replyBody.applyBodyText("")
            prior.onBubble = {
                if detach {
                    driver.replyWindowChildrenOverride = { [driver.replyTranscript] }
                    driver.replyBody.parentOverride = { driver.window }
                    driver.appFocusedOverride = driver.replyBody
                } else {
                    driver.replyBody.staticChildren = [Node(roleValue: "AXImage")]
                    driver.replyBody.childCountOverride = .available(0)
                }
            }
        }.send(sendRequest(witness: witness), deadline: fiveSec())
        #expect(returns == 1 && driver.replyVisible && driver.noPanelAction)
        guard case .refused = outcome else { Issue.record("Unsafe cleanup succeeded"); return }
    }

    @Test func groupCleanupRequiresChildBacklinkForTheReplyTranscript() throws {
        let driver = FakeReplyDriver()
        let prior = addPanel(in: driver)
        let witness = try witnessPair()
        var returns = 0
        let outcome = try testAX(driver) {
            returns += 1
            driver.replyBody.applyBodyText("")
            prior.onBubble = {
                driver.replyWindowChildrenOverride = { [driver.replyBody] }
                driver.window.staticLinked = [driver.replyTranscript]
                driver.replyTranscript.parentOverride = { driver.window }
                driver.appFocusedOverride = driver.replyBody
            }
        }.send(sendRequest(witness: witness), deadline: fiveSec())
        #expect(returns == 1 && driver.replyVisible && driver.noPanelAction)
        guard case .refused = outcome else { Issue.record("Link-only reply transcript accepted for cleanup"); return }
    }

    @Test func groupCleanupRefusesWitnessChangeDuringFinalAttachmentRead() throws {
        let witness = try witnessPair()
        var baselineReads = 0
        for injectDrift in [false, true] {
            var reads = 0, sends = 0
            let driver = FakeReplyDriver()
            let prior = addPanel(in: driver)
            let outcome = try testAX(driver) {
                sends += 1
                driver.replyBody.applyBodyText("")
                driver.replyBody.onChildrenRead = {
                    guard driver.noPanelAction else { return }
                    reads += 1
                    if injectDrift && reads == baselineReads { prior.bubbleText = "another reply" }
                }
            }.send(sendRequest(witness: witness), deadline: fiveSec())
            #expect(sends == 1)
            if injectDrift {
                #expect(reads == baselineReads && driver.noPanelAction)
                guard case .refused = outcome else { Issue.record("Changed witness must refuse cleanup"); return }
            } else {
                #expect(driver.replyTranscript.performed == ["AXCancel"])
                #expect(reads > 0)
                baselineReads = reads
            }
        }
    }

    @Test func chooserStopsOnWitnessDriftWithoutWritingClipboard() throws {
        let witness = try witnessPair()
        let result = try mockFile(witness: witness, configure: { driver, clipboard in
            let prior = addPanel(in: driver)
            driver.onChooser = {
                prior.bubbleText = "a different witness"
                clipboard.writeSucceeds = false
            }
        }) { _ in }
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.outcome == .refused("target-drift-cleanup"))
        #expect(result.clipboard.current == result.clipboard.original && result.clipboard.publicationOptions.isEmpty)
    }

    @Test(arguments: ["draft", "file", "witness", "witness-during-inspection", "clipboard", "send-disabled", "send-focus"])
    func groupFileRefusesDraftOrTargetDriftAtTheChooser(_ variant: String) throws {
        let witness = try witnessPair()
        let userClipboard = [[MessagesClipboardRepresentation(type: "public.utf8-plain-text", data: Data("operator copy".utf8))]]
        let result = try mockFile(witness: witness, configure: { driver, clipboard in
            let prior = addPanel(in: driver)
            driver.onChooser = {
                if variant == "send-focus" {
                    driver.afterOpen = { driver.appFocusedOverride = driver.normalBody }
                } else if variant == "witness-during-inspection" {
                    prior.onBubble = {
                        driver.replyBody.onChildrenRead = { prior.bubbleText = "different witness" }
                    }
                } else if variant == "clipboard" {
                    prior.onBubble = {
                        clipboard.current = MessagesClipboardSnapshot(changeCount: clipboard.changeCount + 1, items: userClipboard)
                    }
                } else if variant == "send-disabled" {
                    driver.afterOpen = { driver.sendMessage.enabledValue = false }
                } else if variant == "file" {
                    let file = FakeReplyNode(roleValue: "AXImage")
                    file.windowOverride = driver.window
                    prior.onBubble = { driver.replyBody.staticChildren = [file] }
                } else if variant == "draft" {
                    prior.onBubble = { driver.replyBody.applyBodyText("concurrent draft") }
                } else {
                    prior.bubbleText = "another reply"
                }
            }
        }) { _ in }
        if variant == "file" { #expect(result.driver.replyBody.staticChildren.count == 1) }
        if variant == "draft" {
            #expect(result.driver.replyBody.bodyText == "concurrent draft")
            #expect(result.driver.noPanelAction)
        }
        guard case .refused = result.outcome else { Issue.record("Group draft or witness drift must refuse"); return }
        #expect(result.opens == (variant.hasPrefix("send-") ? 1 : 0) && result.presses == 0)
        if variant == "clipboard" {
            #expect(result.clipboard.current.items == userClipboard && result.clipboard.restoredSnapshots.isEmpty)
        } else {
            #expect(result.clipboard.untouched)
        }
    }

    @Test func groupReplyTextAndRosterShareTheWorkerFrameBudget() throws {
        let witness = try witnessPair()
        let text = String(repeating: "t", count: 2048)
        let handles = (0..<32).map { "member\($0)" + String(repeating: "x", count: 42) + "@example.invalid" }
        #expect(try sendRequest(text: text, handles: Array(handles.prefix(2)), witness: witness).workerPayloadData().count <= 4096)
        #expect(throws: MessagesReplySendRequest.PayloadTooLarge.self) {
            try sendRequest(text: String(repeating: "\"", count: 2048), witness: witness)
        }
        #expect(throws: MessagesReplySendRequest.PayloadTooLarge.self) {
            try sendRequest(text: text, handles: handles, witness: witness)
        }
    }

    @Test(arguments: [false, true])
    func groupTextRefusesWitnessChangedDuringAttachmentInspection(beforeReturn: Bool) throws {
        let driver = FakeReplyDriver()
        let prior = addPanel(in: driver)
        let witness = try witnessPair()
        var writes = 0, returns = 0, changed = false
        func arm() {
            prior.onBubble = {
                driver.replyBody.onChildrenRead = {
                    prior.bubbleText = "different witness"
                    changed = true
                }
            }
        }
        driver.replyBody.onSetValue = { _ in
            writes += 1
            if beforeReturn { arm() }
        }
        let outcome = try testAX(driver) { returns += 1 }.send(sendRequest(witness: witness), deadline: fiveSec()) {
                if driver.replyVisible && !beforeReturn { arm() }
            }
        #expect(changed && writes == (beforeReturn ? 1 : 0) && returns == 0)
        guard case .refused = outcome else { Issue.record("Changed witness must refuse"); return }
    }

    @Test(arguments: [false, true])
    func chooserPreservesClipboardChangedDuringFinalBodyRead(group: Bool) throws {
        let witness = try witnessPair()
        let replacement = [[MessagesClipboardRepresentation(type: "public.utf8-plain-text", data: Data("operator copy".utf8))]]
        let result = try mockFile(witness: group ? witness : nil,
            configure: { driver, clipboard in
                if group { _ = addPanel(in: driver) }
                driver.onChooser = {
                    driver.replyBody.onSnapshot = {
                            clipboard.current = MessagesClipboardSnapshot(changeCount: clipboard.changeCount + 1, items: replacement)
                    }
                }
            }) { _ in }
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.current.items == replacement && result.clipboard.restoredSnapshots.isEmpty)
        guard case .refused = result.outcome else { Issue.record("Changed clipboard must refuse"); return }
    }

    @Test(arguments: [false, true])
    func fileChooserRefusesLostRelationshipEvidence(group: Bool) throws {
        let witness = try witnessPair()
        let result = try mockFile(witness: group ? witness : nil, configure: { driver, clipboard in
            if group { _ = addPanel(in: driver) }
            driver.onChooser = {
                driver.replyBody.onChildrenRead = { driver.replyBody.childCountOverride = .unsupported }
            }
        }) { _ in }
        #expect(result.driver.replyBody.childCountOverride == .unsupported)
        guard case .refused = result.outcome else { Issue.record("Unverified attachment relationships must refuse Open"); return }
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: ["group-witness", "direct-draft", "direct-unavailable-children", "group-foreign-link", "direct-child", "group-child", "direct-ancestry", "group-ancestry", "direct-duplicate", "group-duplicate"])
    func chooserChecksDraftAndTargetBeforeOpen(_ variant: String) throws {
        let witness = try witnessPair()
        var changed = false
        let result = try mockFile(witness: variant.hasPrefix("group-") ? witness : nil,
            configure: { driver, clipboard in
                let prior = variant.hasPrefix("group-") ? addPanel(in: driver) : nil
                driver.onChooser = {
                        changed = true
                        switch variant {
                        case "direct-child", "group-child":
                            let child = Node(roleValue: "AXGroup")
                            child.windowOverride = driver.window
                            child.staticChildren = [Node(roleValue: "AXImage")]
                            driver.replyBody.staticChildren = [child]
                        case "direct-duplicate", "group-duplicate":
                            let duplicate = FakeReplyNode(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
                            duplicate.bubbleText = driver.replyTranscript.staticChildren.first?.bubbleText
                            duplicate.windowOverride = driver.window
                            duplicate.parentNode = driver.replyTranscript
                            driver.replyTranscript.staticChildren.append(duplicate)
                        case "group-witness": prior?.bubbleText = "different witness"
                        case "direct-ancestry", "group-ancestry":
                            driver.replyBody.parentOverride = { driver.normalBody }
                        case "group-foreign-link": driver.replyBody.staticLinked = [driver.normalBody]
                        case "direct-draft": driver.replyBody.applyBodyText("operator draft")
                        default: driver.replyBody.childCountOverride = .unsupported
                        }
                }
            }) { _ in }
        #expect(changed && result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.untouched)
        if variant == "direct-draft" { #expect(result.driver.replyBody.bodyText == "operator draft") }
        guard case .refused = result.outcome else { Issue.record("Late change must refuse"); return }
    }

    @Test(arguments: ["exact", "missing", "duplicate", "alternating", "changed-before-return"])
    func groupSendRequiresBothBubblesInTheOwnedReplyPanel(_ variant: String) throws {
        let driver = FakeReplyDriver()
        let child = "previous group reply"
        let prior = addPanel(in: driver, variant: variant)
        var writes = 0, sends = 0
        driver.replyBody.onSetValue = { _ in
            writes += 1
            if variant == "changed-before-return" { prior.bubbleText = "different message" }
        }
        let request = try sendRequest(witness: .init(childRowID: 71, childGUID: "child-guid", childIsFromMe: false,
            childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: child).value))
        let outcome = try testAX(driver) { sends += 1; driver.replyVisible = false }.send(request, deadline: fiveSec())
        #expect(sends == (variant == "exact" ? 1 : 0))
        if variant == "exact" { #expect(outcome == restoredAck) }
        if ["missing", "duplicate", "alternating"].contains(variant) {
            #expect(writes == 0)
            #expect(outcome == .refused("target-drift-composer-readiness"))
            #expect(driver.replyVisible)
            #expect(driver.noPanelAction)
            #expect(driver.normalBody.bodyText.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func attachmentRechecksRestorationAfterChangingChildCount(persistent: Bool) throws {
        var reads = 0
        let result = try mockFile(afterPress: { driver in
            driver.window.onChildrenRead = {
                reads += 1
                if persistent || reads == 1 { throw MessagesAXRouteDrift(.relationshipCountChanged) }
            }
        }) { _ in }
        #expect(reads >= 2)
        #expect(result.opens == 1)
        #expect(result.presses == 1)
        #expect(result.driver.noPanelAction)
        let expected: MessagesReplyComposerAXOutcome = persistent
            ? .refused("target-drift-verification-relationship-count-changed")
            : restoredAck
        #expect(result.outcome == expected)
    }

    @Test(arguments: [false, true])
    func fileSendRefusesFocusChangeDuringFinalBodySnapshot(group: Bool) throws {
        let witness = try witnessPair()
        var changed = false
        let result = try mockFile(witness: group ? witness : nil, configure: { driver, clipboard in
            if group { _ = addPanel(in: driver) }
            driver.afterOpen = {
                driver.onAppFocusRead = {
                    driver.replyBody.onSnapshot = {
                        driver.normalBody.applyBodyText("operator draft")
                        driver.appFocusedOverride = driver.normalBody
                        changed = true
                    }
                }
            }
        }) { _ in }
        #expect(changed && result.opens == 1 && result.presses == 0)
        #expect(result.driver.normalBody.bodyText == "operator draft")
        guard case .refused = result.outcome else { Issue.record("Changed focus must refuse"); return }
    }

    @Test(arguments: [false, true])
    func attachmentWrapperWithConflictingChildRefusesHandoff(group: Bool) throws {
        let witness = group ? try witnessPair() : nil
        let attachment = try attachmentDraftPayload().1
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        let result = try mockFile(input: request, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }) { driver in
            let other = Node(roleValue: "AXImage", identifierValue: "filetransfer")
            other.stringAttributes["AXPath"] = "/different/file"
            let wrapper = Node(roleValue: "AXGroup", identifierValue: "attachment", staticChildren: [other])
            wrapper.windowOverride = driver.window
            wrapper.stringAttributes["AXPath"] = attachment.copyPath
            driver.replyBody.staticChildren = [wrapper]
        }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.outcome == fileUnverified)
    }

    @Test(arguments: [false, true])
    func childBackedFileRequiresMatchingParent(group: Bool) throws {
        let witness = group ? try witnessPair() : nil
        let attachment = try attachmentDraftPayload().1
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        let result = try mockFile(input: request, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }) { driver in
            let file = Node(roleValue: "AXImage", identifierValue: "filetransfer")
            file.windowOverride = driver.window
            file.parentOverride = { driver.normalBody }
            file.stringAttributes["AXPath"] = attachment.copyPath
            driver.replyBody.staticChildren = [file]
        }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.outcome == fileUnverified)
    }

    @Test(arguments: [5_500, 6_900])
    func groupFileChecksDeadlineBeforeSend(millisecondsPerCheck: Int) throws {
        let witness = try witnessPair()
        var simulatedMilliseconds = 0
        let result = try mockFile(witness: witness, configure: { driver, _ in
            _ = addPanel(in: driver)
        }, fullDatabaseCheck: {
            simulatedMilliseconds += millisecondsPerCheck
            guard simulatedMilliseconds < 30_000 else { throw AXFailure.deadlineExpired }
        }) { _ in }
        #expect(simulatedMilliseconds == 5 * millisecondsPerCheck)
        #expect(result.presses == (millisecondsPerCheck == 5_500 ? 1 : 0))
        #expect(result.opens == 1)
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: [true, false], ["duplicate", "snapshot", "capacity", "timeout", "stable"])
    func witnessedFileProvesUniqueThreadAtChooserOpen(direct: Bool, variant: String) throws {
        let (fixture, group) = try groupCase(file: true)
        let request = try direct ? witnessedDirectRequest(fixture: fixture, original: group) : group
        let target = self.target(in: fixture)
        var published = false
        let result = try mockFile(databasePath: fixture.path, dispatchCheck: { deadline in
            if published && variant == "timeout" { throw AXFailure.deadlineExpired }
            try target.validate(request, deadline: deadline, reservingReplySlot: true)
        }, input: request, configure: { driver, clipboard in
            _ = addPanel(in: driver)
            func addCompetingThread() {
                do {
                    try fixture.insertMessage(rowid: 80, guid: "other-root", text: "apple-cli-test target", chatRowid: 2)
                    try fixture.insertMessage(rowid: 81, guid: "other-child", text: "previous group reply", chatRowid: 2)
                    try fixture.setThreadOriginator(rowid: 81, guidSQL: "'other-root'", partSQL: "'2:0'")
                } catch { Issue.record("Could not insert the competing thread") }
            }
            if variant == "snapshot" || variant == "capacity" {
                clipboard.onEmptyCheck = {
                    clipboard.onEmptyCheck = nil
                    if variant == "capacity" {
                        try fixture.exec("""
                            WITH RECURSIVE series(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM series WHERE i<32767)
                            INSERT INTO message(guid,text,thread_originator_guid,thread_originator_part)
                            SELECT 'filler-'||i,'unrelated','elsewhere','0' FROM series
                            """)
                    } else { addCompetingThread() }
                }
            }
            driver.onChooser = {
                published = true
                if variant == "duplicate" { addCompetingThread() }
            }
        }) { _ in }
        #expect(published == (!["snapshot", "capacity"].contains(variant)))
        #expect(result.opens == (variant == "stable" ? 1 : 0))
        #expect(result.presses == (variant == "stable" ? 1 : 0))
        #expect(result.clipboard.restoredSnapshots.isEmpty && result.clipboard.publicationOptions.isEmpty)
        #expect(result.clipboard.current == result.clipboard.original)
    }

    @Test(arguments: [true, false])
    func groupFileRefusesContradictoryPathBeforeSend(beforeSendMessage: Bool) throws {
        let witness = try witnessPair()
        let attachment = try attachmentDraftPayload().1
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        var changedBeforePress = false
        let result = try mockFile(input: request, configure: { driver, _ in
            _ = addPanel(in: driver)
        }, beforePress: { driver in
            if beforeSendMessage, let file = driver.replyBody.staticChildren.first {
                file.stringAttributes["AXPath"] = "/another/file"
                changedBeforePress = true
            }
        }) { driver in
            let file = attachmentNode()
            file.windowOverride = driver.window
            file.stringAttributes["AXPath"] = beforeSendMessage ? attachment.copyPath : "/another/file"
            driver.replyBody.staticChildren = [file]
        }
        #expect(changedBeforePress == beforeSendMessage)
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.outcome == fileUnverified)
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: ["AXURL", "AXDocument"], [true, false])
    func nativeURLAndPathMustAgreeBeforeDirectFileSend(_ name: String, rawVisible: Bool) throws {
        let result = try mockFile { driver in
            guard let file = driver.replyBody.staticChildren.first, let raw = file.stringAttributes["AXURL"],
                  let exact = URL(string: raw) else { Issue.record("Missing fixture copy"); return }
            file.stringAttributes = ["AXPath": exact.path]
            let foreign = URL(fileURLWithPath: "/another/file")
            file.rawURLVisible = rawVisible
            file.fileURLAttributes[name] = foreign
        }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.outcome == fileUnverified)
        #expect(result.driver.replyVisible && result.driver.noPanelAction)
    }

    @Test(arguments: [false, true])
    func replacedAttachmentDuringFinalMarkerReadRefusesHandoff(group: Bool) throws {
        let witness = group ? try witnessPair() : nil
        let attachment = try attachmentDraftPayload().1
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        var replaced = false
        var original: Node?
        let result = try mockFile(input: request, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }, beforePress: { driver in
            driver.onAppFocusRead = {
                driver.replyBody.onSnapshot = {
                    guard !replaced else { return }
                    original = driver.replyBody.staticChildren.first
                    let replacement = attachmentNode()
                    replacement.windowOverride = driver.window
                    replacement.stringAttributes["AXPath"] = "/other/file"
                    driver.replyBody.staticChildren = [replacement]
                    replaced = true
                }
            }
        }) { driver in
            if group {
                let file = attachmentNode()
                file.stringAttributes["AXURL"] = URL(fileURLWithPath: attachment.copyPath).absoluteString
                file.windowOverride = driver.window
                driver.replyBody.staticChildren = [file]
            }
        }
        #expect(original?.stringAttributes["AXURL"] != nil)
        #expect(replaced && result.opens == 1 && result.presses == 0)
        #expect(result.outcome == fileUnverified)
    }

    @Test(arguments: [false, true])
    func fileSendRefusesDuplicateTargetAddedDuringAttachmentInspection(group: Bool) throws {
        let witness = group ? try witnessPair() : nil
        var injected = false
        let result = try mockFile(witness: witness, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }, beforePress: { driver in
            driver.onAppFocusRead = {
                driver.replyBody.staticChildren.first?.onFilePathRead = {
                    guard !injected else { return }
                    let duplicate = FakeReplyNode(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
                    duplicate.bubbleText = "apple-cli-test target"
                    duplicate.windowOverride = driver.window
                    driver.replyTranscript.staticChildren.append(duplicate)
                    injected = true
                }
            }
        }) { _ in }
        #expect(injected && result.opens == 1 && result.presses == 0)
        #expect(result.driver.replyBody.staticChildren.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func identifiedFileSendsOnceUnlessTextChangesDuringAttachmentCheck(group: Bool, injectText: Bool) throws {
        let (_, attachment) = try attachmentDraftPayload()
        let witness = try witnessPair()
        let req = try sendRequest(witness: group ? witness : nil, attachmentDraft: attachment)
        var changed = false
        let result = try mockFile(retainEmptyAfterSend: group, input: req, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }, beforePress: { driver in
            guard injectText else { return }
            driver.replyBody.onSnapshot = {
                driver.replyBody.onLinkedElementsRead = {
                    driver.replyBody.applyBodyText("unexpected text")
                    changed = true
                }
            }
        }) { driver in
            let file = attachmentNode()
            file.windowOverride = driver.window
            file.stringAttributes["AXURL"] = URL(fileURLWithPath: attachment.copyPath).absoluteString
            driver.replyBody.staticChildren = [file]
        }
        #expect(changed == injectText)
        #expect(result.opens == 1 && result.presses == (injectText ? 0 : 1))
        #expect(result.clipboard.current.items == result.clipboard.original.items)
        let cleanACK = group ? SendDetail.retainedEmptyCancelledVerified : SendDetail.alreadyRestoredVerified
        #expect(result.outcome == (injectText ? fileUnverified : .ack(cleanACK)))
    }

    @Test(arguments: ["exact", "identified-without-links", "hidden", "foreign", "competing", "replaced", "wrong-role"])
    func attributedFileMarkerRequiresTheSameIdentifiedLeaf(variant: String) throws {
        let (_, file) = try attachmentDraftPayload()
        let request = try sendRequest(attachmentDraft: file)
        var replaced = false
        let result = try mockFile(input: request, beforePress: { driver in
            if variant == "replaced" {
                let other = Node(roleValue: "AXImage")
                other.windowOverride = driver.window
                other.stringAttributes["AXPath"] = file.copyPath
                other.staticLinked = driver.replyBody.staticLinked
                driver.replyBody.embeddedAttachment = other
                replaced = true
            }
        }) { driver in
            let leaf = Node(roleValue: variant == "wrong-role" ? "AXTextArea" : "AXImage")
            leaf.windowOverride = driver.window
            if variant != "hidden" { leaf.stringAttributes["AXPath"] = variant == "foreign" ? "/other/file" : file.copyPath }
            if variant == "exact" || variant == "replaced" { leaf.staticLinked = driver.replyBody.staticLinked }
            if variant == "identified-without-links" { driver.replyBody.staticLinked = [] }
            driver.replyBody.embeddedAttachment = leaf
            if variant != "competing" { driver.replyBody.staticChildren = [] }
        }
        #expect(replaced == (variant == "replaced"))
        #expect(result.opens == 1 && result.presses == (variant == "exact" ? 1 : 0))
        if variant == "exact" { #expect(result.outcome == restoredAck) }
        if ["identified-without-links", "hidden", "foreign", "competing", "replaced", "wrong-role"].contains(variant) { #expect(result.outcome == fileUnverified) }
    }

    @Test(arguments: [false, true])
    func witnessedDirectFileRequiresPositiveAttachmentEvidence(identified: Bool) throws {
        let witness = try ReplyThreadWitness(childRowID: 71, childGUID: "child-guid", childIsFromMe: false,
            childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "previous group reply").value, directChat: true)
        let file = try attachmentDraftPayload().1
        let request = try sendRequest(witness: witness, attachmentDraft: file)
        let result = try mockFile(input: request, configure: { driver, _ in
            _ = addPanel(in: driver)
            driver.message.selectedValue = false
        }) { driver in
            let leaf = attachmentNode()
            leaf.windowOverride = driver.window
            if identified { leaf.stringAttributes["AXPath"] = file.copyPath }
            driver.replyBody.staticChildren = [leaf]
        }
        #expect(result.opens == 1 && result.presses == (identified ? 1 : 0))
        #expect(result.outcome == (identified ? restoredAck : fileUnverified))
    }

    @Test(arguments: [false, true], ["same-transcript", "unrelated", "duplicate", "detached", "child-group", "child-image", "marker-only", "unlinked", "identified-field-link-only", "owned-without-links", "replaced-without-links", "foreign-marker-parent", "late-foreign-marker-parent", "same-composer-group", "different-composer-group"])
    func embeddedFileMarkerMayLinkOnlyToTheRetainedBodyTranscript(group: Bool, variant: String) throws {
        let witness = try ReplyThreadWitness(childRowID: 71, childGUID: "child-guid", childIsFromMe: false,
            childDigest: AppleAutomationJournal.targetDigest(forOpaqueIdentifier: "previous group reply").value,
            directChat: group ? nil : true)
        let attachment = try attachmentDraftPayload().1
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        let result = try mockFile(input: request, configure: { driver, _ in
            _ = addPanel(in: driver)
            driver.message.selectedValue = false
            if variant.hasSuffix("composer-group") { changeAttachmentAncestry(driver, kind: "body-parent") }
        }, beforePress: { driver in
            if variant == "replaced-without-links" {
                let replacement = Node(roleValue: "AXImage")
                replacement.windowOverride = driver.window
                driver.replyBody.embeddedAttachment = replacement
            }
            if variant == "detached" { driver.replyBody.embeddedAttachment?.staticLinked = [] }
            if variant == "late-foreign-marker-parent" {
                driver.replyBody.embeddedAttachment?.parentOverride = { driver.normalBody }
            }
        }) { driver in
            let childOnly = variant.hasPrefix("child-")
            let image = Node(roleValue: variant == "child-group" ? "AXGroup" : "AXImage", identifierValue: "attachment")
            image.windowOverride = driver.window
            driver.replyBody.staticChildren = childOnly ? [image] : []
            let noLinks = ["owned-without-links", "replaced-without-links", "foreign-marker-parent", "late-foreign-marker-parent"].contains(variant)
            driver.replyBody.staticLinked = noLinks || variant.hasSuffix("composer-group") ? [] : [driver.mainTranscript]
            driver.replyBody.embeddedAttachment = childOnly || variant == "marker-only" ? nil : image
            switch variant {
            case "unrelated": image.staticLinked = [driver.replyTranscript]
            case "duplicate": image.staticLinked = [driver.mainTranscript, driver.mainTranscript]
            case "identified-field-link-only":
                image.stringAttributes["AXPath"] = attachment.copyPath
                image.staticLinked = []
            case "same-composer-group":
                image.parentOverride = { driver.replyBody.parentNode }
            case "different-composer-group":
                let foreignGroup = Node(roleValue: "AXGroup")
                foreignGroup.windowOverride = driver.window
                image.parentOverride = { foreignGroup }
            case "foreign-marker-parent":
                image.parentOverride = { driver.normalBody }
            case "unlinked", "owned-without-links", "replaced-without-links", "late-foreign-marker-parent": image.staticLinked = []
            default: image.staticLinked = [driver.mainTranscript]
            }
        }
        #expect(result.opens == 1)
        #expect(result.presses == (["same-transcript", "owned-without-links", "same-composer-group"].contains(variant) ? 1 : 0))
        if variant.hasSuffix("foreign-marker-parent") {
            #expect(result.driver.replyBody.embeddedAttachment != nil && result.driver.noPanelAction)
        }
    }

    @Test func directTextPreservesAttachmentAddedDuringFinalBodyRead() throws {
        var baseline = 0
        for inject in [false, true] {
            let driver = Driver()
            let file = Node(roleValue: "AXImage")
            file.windowOverride = driver.window
            var reads = 0, returns = 0
            driver.replyBody.onSnapshot = {
                if returns == 0 && driver.replyBody.bodyText == "apple-cli-test reply" {
                    reads += 1
                    if inject && reads == baseline { driver.replyBody.staticChildren = [file] }
                }
            }
            let result = try testAX(driver) { returns += 1; driver.replyVisible = false }
                .send(sendRequest(), deadline: fiveSec())
            if inject {
                #expect(returns == 0 && driver.replyBody.staticChildren.first === file)
                #expect(driver.replyBody.bodyText == "apple-cli-test reply" && driver.noPanelAction)
                #expect(result == .refused("reply-composer-attachment-evidence"))
            } else {
                #expect(returns == 1 && reads > 0)
                baseline = reads
            }
        }
    }

    @Test(arguments: [false, true], ["identified-path", "hidden-path", "identified-replacement", "hidden-replacement", "identified-conflict"])
    func lastFileMarkerReadCannotHideChangedAttachment(group: Bool, variant: String) throws {
        let initiallyIdentified = variant.hasPrefix("identified")
        let (_, attachment) = try attachmentDraftPayload()
        let witness = try witnessPair()
        let request = try sendRequest(witness: group ? witness : nil, attachmentDraft: attachment)
        var baseline = 0
        for inject in [false, true] {
            var reads = 0, dispatched = false
            let result = try mockFile(input: request, configure: { driver, _ in
                if group { _ = addPanel(in: driver) }
            }, beforePress: { driver in
                driver.replyBody.onSnapshot = {
                    if !dispatched {
                        reads += 1
                        if inject && reads == baseline {
                            if variant == "identified-conflict" {
                                driver.replyBody.staticChildren.first?.stringAttributes["AXFilePath"] = "/other/file"
                            } else if variant.hasSuffix("replacement") {
                                let replacement = attachmentNode()
                                replacement.windowOverride = driver.window
                                driver.replyBody.staticChildren = [replacement]
                            } else {
                                driver.replyBody.staticChildren.first?.stringAttributes["AXPath"] = "/other/file"
                            }
                        }
                    }
                }
            }, afterPress: { _ in dispatched = true }) { driver in
                let file = attachmentNode()
                file.windowOverride = driver.window
                if variant == "identified-conflict" {
                    file.stringAttributes["AXURL"] = URL(fileURLWithPath: attachment.copyPath).absoluteString
                } else if initiallyIdentified { file.stringAttributes["AXPath"] = attachment.copyPath } else {
                    driver.replyBody.embeddedAttachment = file
                    driver.replyBody.staticLinked = [driver.mainTranscript]
                    file.staticLinked = [driver.mainTranscript]
                }
                driver.replyBody.staticChildren = [file]
            }
            if inject {
                #expect(reads >= baseline && result.presses == 0 && result.opens == 1)
                #expect(result.outcome == fileUnverified)
            } else {
                baseline = reads
                #expect(reads > 0 && result.opens == 1 && result.presses == 1)
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func detachedFileStillAnsweringItsPathCannotAuthorizeSendOrStage(group: Bool, identified: Bool) throws {
        let (_, attachment) = try attachmentDraftPayload()
        let witness = try witnessPair()
        let request = try sendRequest(witness: group ? witness : nil, attachmentDraft: attachment)
        var lastRead = 0
        for inject in [false, true] {
            var reads = 0
            var dispatched = false
            let file = attachmentNode()
            let result = try mockFile(input: request, configure: { driver, _ in
                if group { _ = addPanel(in: driver) }
            }, beforePress: { driver in
                file.onFilePathRead = {
                    guard !dispatched else { return }
                    reads += 1
                    if inject && reads == lastRead {
                        let replacement = attachmentNode()
                        replacement.windowOverride = driver.window
                        driver.replyBody.staticChildren = [replacement]
                    }
                }
            }, afterPress: { _ in dispatched = true }) { driver in
                file.windowOverride = driver.window
                if identified { file.stringAttributes["AXPath"] = attachment.copyPath } else {
                    driver.replyBody.embeddedAttachment = file
                    driver.replyBody.staticLinked = [driver.mainTranscript]
                    file.staticLinked = [driver.mainTranscript]
                }
                driver.replyBody.staticChildren = [file]
            }
            if inject {
                #expect(reads == lastRead && result.presses == 0)
                #expect(result.outcome == fileUnverified)
            } else {
                #expect(reads > 0 && result.presses == 1)
                lastRead = reads
            }
        }
    }

    @Test(arguments: ["caption", "witness", "path", "unchanged"])
    func fileReplyRechecksDraftAndWitnessAfterOutgoingRead(_ change: String) throws {
        let (_, request) = try groupCase(file: true)
        var retained: Node?
        var field: Node?
        var checks = 0
        let result = try mockFile(input: request, configure: { driver, _ in
            retained = addPanel(in: driver)
            field = driver.replyBody
        }, checkStoreBeforeSend: { _ in
            checks += 1
            if change == "path" {
                let attachment = field?.staticChildren.first ?? field?.embeddedAttachment
                #expect(attachment != nil)
                attachment?.stringAttributes["AXFilePath"] = "/other/file"
            }
            if change == "caption" { field?.applyBodyText("unexpected caption") }
            if change == "witness" { retained?.bubbleText = "changed reply" }
        }, mutateAfterChooserOpen: { _ in })
        #expect(checks == (change == "unchanged" ? 3 : 1))
        #expect(result.presses == (change == "unchanged" ? 1 : 0))
    }

    @Test(arguments: ["caption-before-final-check", "caption-during-last-individual-path-read", "witness"], [false, true])
    func replyDispatchOrdersCaptionFileAndWitnessChecks(change: String, identified: Bool) throws {
        let (_, attachment) = try attachmentDraftPayload()
        let witness = try witnessPair()
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        var lastRead = 0
        for inject in [false, true] {
            var reads = 0, dispatched = false
            var retainedWitness: FakeReplyNode?
            let file = attachmentNode()
            let result = try mockFile(input: request, configure: { driver, _ in
                retainedWitness = addPanel(in: driver)
            }, beforePress: { driver in
                file.onFilePathRead = {
                    guard !dispatched else { return }
                    reads += 1
                    let injectAt = change == "caption-before-final-check" ? lastRead - 1 : lastRead
                    if inject && reads == injectAt {
                        if change == "witness" { retainedWitness?.bubbleText = "other saved reply" }
                        else { driver.replyBody.applyBodyText("unexpected text") }
                    }
                }
            }, afterPress: { _ in dispatched = true }) { driver in
                file.windowOverride = driver.window
                if identified { file.stringAttributes["AXPath"] = attachment.copyPath } else {
                    driver.replyBody.embeddedAttachment = file
                    driver.replyBody.staticLinked = [driver.mainTranscript]
                    file.staticLinked = [driver.mainTranscript]
                }
                driver.replyBody.staticChildren = [file]
            }
            if !inject {
                #expect(reads >= 2 && result.presses == 1)
                lastRead = reads
            } else {
                #expect(result.presses == 0)
                guard case .refused(let reason) = result.outcome else {
                    Issue.record("Expected refusal, got \(result.outcome)")
                    continue
                }
                if change == "witness" { #expect(reason.hasPrefix("target-drift")) }
                else { #expect(reason == "reply-attachment-draft-unverified") }
            }
        }
    }

    @Test(arguments: [false, true], ["focus", "link", "ancestry"])
    func fileChooserRefusesDriftBeforeConfirmation(group: Bool, drift: String) throws {
        let witness = try witnessPair()
        var changed = false
        let result = try mockFile(witness: group ? witness : nil, configure: { driver, clipboard in
            if group { _ = addPanel(in: driver) }
            driver.afterOpen = {
                    changed = true
                    if drift == "focus" { driver.appFocusedOverride = driver.normalBody }
                    else if drift == "link" { driver.replyBody.staticLinked = [driver.normalBody] }
                    else { changeAttachmentAncestry(driver, kind: "body-parent") }
            }
        }) { _ in }
        #expect(changed && result.opens == 1 && result.presses == 0)
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: [false, true])
    func fileChooserPreservesConcurrentDraftText(group: Bool) throws {
        let witness = try witnessPair()
        let result = try mockFile(witness: group ? witness : nil, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }) { driver in driver.replyBody.applyBodyText("operator draft\u{fffc}\n") }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.driver.replyBody.bodyText == "operator draft\u{fffc}\n")
        #expect(result.driver.noPanelAction && result.clipboard.current == result.clipboard.original)
    }

    @Test(arguments: [false, true])
    func fileChooserPreservesAttachmentAddedDuringFinalEmptyBodyRead(group: Bool) throws {
        let (_, attachment) = try attachmentDraftPayload()
        let witness = try witnessPair()
        let req = try sendRequest(witness: group ? witness : nil, attachmentDraft: attachment)
        var baseline = 0
        for inject in [false, true] {
            var reads = 0, chooserOpened = false
            let other = Node(roleValue: "AXImage")
            let result = try mockFile(input: req, configure: { driver, clipboard in
                if group { _ = addPanel(in: driver) }
                other.windowOverride = driver.window
                driver.onChooser = {
                    driver.replyBody.onSnapshot = {
                        if !chooserOpened {
                            reads += 1
                            if inject && reads == baseline {
                                driver.replyBody.childCountOverride = .available(0)
                                driver.replyBody.staticChildren = [other]
                            }
                        }
                    }
                }
            }) { _ in chooserOpened = true }
            if inject {
                #expect(result.opens == 0 && result.presses == 0)
                #expect(result.driver.replyBody.staticChildren.first === other)
                #expect(result.clipboard.current.items == result.clipboard.original.items)
            } else {
                baseline = reads
                #expect(reads > 0 && result.opens == 1)
            }
        }
    }

    @Test func directFileRefusesPathChangedDuringFinalMarkerRead() throws {
        var changed = false
        let result = try mockFile(beforePress: { driver in
            driver.onAppFocusRead = {
                driver.replyBody.onSnapshot = {
                    driver.replyBody.staticChildren.first?.stringAttributes["AXFilePath"] = "/another/file"
                    changed = true
                }
            }
        }) { _ in }
        #expect(changed && result.presses == 0 && result.opens == 1)
        #expect(result.outcome == fileUnverified)
    }

    @Test func directFileRefusesReplacedAttachmentWithUnchangedMarkerBeforeSendMessage() throws {
        var replaced = false
        let result = try mockFile(configure: { driver, clipboard in
            driver.afterOpen = {
                driver.replyBody.onSnapshot = {
                    driver.replyBody.onControlRead = {
                        let replacement = attachmentNode()
                        replacement.windowOverride = driver.window
                        driver.replyBody.staticChildren = [replacement]
                        replaced = true
                        driver.replyBody.onControlRead = nil
                        driver.replyBody.onSnapshot = nil
                    }
                }
            }
        }) { _ in }
        #expect(replaced && result.opens == 1 && result.presses == 0)
        #expect(result.outcome == fileUnverified)
    }

    @Test func chooserRefusesDisabledSendCommandAfterStaging() throws {
        let result = try mockFile { driver in driver.sendMessage.enabledValue = false }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.clipboard.current == result.clipboard.original)
        guard case .refused = result.outcome else { Issue.record("Disabled Send command must stop confirmation"); return }
    }

    @Test(arguments: [false, true], ["before", "draft", "row"])
    func fileChooserRefusesChangedPrivateCopyBeforeOpen(witnessed: Bool, phase: String) throws {
        let attachment = try attachmentDraftPayload().1
        let witness = witnessed ? try witnessPair() : nil
        let request = try sendRequest(witness: witness, attachmentDraft: attachment)
        var changed = false
        func changeTestFile() {
            do {
                try Data("changed test fixture".utf8).write(to: URL(fileURLWithPath: attachment.copyPath))
                changed = true
            } catch { Issue.record("Could not change synthetic copy") }
        }
        let result = try mockFile(input: request, configure: { driver, _ in
            if witnessed { _ = addPanel(in: driver) }
            if phase == "row" {
                driver.confirmChooserRow = {
                    let url = URL(fileURLWithPath: attachment.copyPath)
                    try Data(contentsOf: url).write(to: url, options: .atomic)
                    changed = true
                    return true
                }
                return
            }
            driver.onChooser = {
                if phase == "draft" {
                    driver.replyBody.onSnapshot = {
                        driver.replyBody.onSnapshot = nil
                        changeTestFile()
                    }
                } else { changeTestFile() }
            }
        }) { _ in }
        #expect(changed)
        #expect(result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.untouched)
    }

    @Test func groupFileRefusesRosterChangeBeforeChooserOpen() throws {
        let (fixture, request) = try groupCase(file: true)
        var changed = false
        let result = try mockFile(databasePath: fixture.path, input: request, configure: { driver, clipboard in
            _ = addPanel(in: driver)
            driver.onChooser = {
                do {
                    try fixture.exec("UPDATE handle SET id = '+12125550104' WHERE id = '+12125550102'")
                    changed = true
                } catch { Issue.record("Could not change fixture roster") }
            }
        }) { _ in }
        #expect(changed && result.opens == 0 && result.presses == 0)
        #expect(result.clipboard.untouched)
        guard case .refused = result.outcome else { Issue.record("Changed group roster must prevent file submission"); return }
    }

    @Test(arguments: [false, true])
    func directFileRequiresSameAttachmentBeforeSend(replace: Bool) throws {
        let (_, attachment) = try attachmentDraftPayload()
        let request = try sendRequest(attachmentDraft: attachment)
        let stagedFile = attachmentNode()
        let replacement = attachmentNode()
        for leaf in [stagedFile, replacement] { leaf.stringAttributes["AXPath"] = attachment.copyPath }
        var restored = 0
        let result = try mockFile(input: request, configure: { driver, clipboard in
            driver.afterOpen = {
                restored += 1
                if replace {
                    replacement.windowOverride = driver.window
                    driver.replyBody.staticChildren = [replacement]
                }
            }
        }) { driver in
            stagedFile.windowOverride = driver.window
            driver.replyBody.staticChildren = [stagedFile]
        }
        #expect(restored == 1 && result.opens == 1)
        #expect(result.presses == (replace ? 0 : 1))
        if replace {
            #expect(result.driver.noPanelAction)
            #expect(result.driver.replyBody.staticChildren.count == 1 && result.driver.replyBody.staticChildren.first === replacement)
            #expect(result.outcome == fileUnverified)
        } else {
            #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        }
    }

    @Test func attachmentFinalFocusReadFollowsAllGraphTraversal() throws {
        var finalFocusRead = false
        let result = try mockFile(configure: { driver, clipboard in
            driver.afterOpen = {
                driver.onAppFocusRead = {
                    finalFocusRead = true
                    driver.window.onChildrenRead = {
                        Issue.record("Graph traversal after the final focus read")
                        throw MessagesAXNavigationError.unknownAXValue
                    }
                }
            }
        }, afterPress: { driver in
            driver.window.onChildrenRead = nil
            driver.onAppFocusRead = nil
        }) { _ in }
        #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        #expect(finalFocusRead)
        #expect(result.presses == 1)
    }

    @Test(arguments: ["missing-target", "missing-action", "moved-target"])
    func sendAttachmentAcceptsLinkedOnlyMainWithoutHistoricalTargetProof(kind: String) throws {
        let result = try mockFile { driver in
            driver.mainTranscript.parentNode = driver.window
            driver.replyBody.staticLinked = [driver.mainTranscript]
            if kind == "missing-action" { driver.message.actionNames = [] }
            else {
                driver.mainTranscript.staticChildren = []
                if kind == "moved-target" { driver.replyTranscript.staticChildren = [driver.message] }
            }
        }
        #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        #expect(result.opens == 1)
        #expect(result.presses == 1)
        #expect(result.driver.noPanelAction)
        #expect(result.driver.replyBody.bodyText == "\u{fffc}\n")
        #expect(result.clipboard.untouched)
    }

    @Test(arguments: ["replacement-main", "linked-third", "linked-reply", "contradictory-child-scan"])
    func sendAttachmentRefusesUnprovenLinkedOnlyTopology(kind: String) throws {
        let result = try mockFile { driver in
            driver.mainTranscript.parentNode = driver.window
            driver.mainTranscript.staticChildren = []
            driver.replyBody.staticLinked = [driver.mainTranscript]
            switch kind {
            case "replacement-main":
                let replacement = Node(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView", descriptionValue: "Messages")
                replacement.parentNode = driver.window
                driver.replyBody.staticLinked = [replacement]
            case "linked-third":
                let third = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView")
                third.parentNode = driver.window
                driver.mainTranscript.staticLinked = [third]
            case "linked-reply":
                driver.replyTranscript.parentNode = driver.window
                driver.replyWindowChildrenOverride = { [driver.replyBody] }
                driver.window.staticLinked = [driver.replyTranscript]
            default:
                // The first two scans discover the composer and body. Change the
                // child tree during the following full-graph ownership scan.
                var mainReads = 0
                driver.mainTranscript.onChildrenRead = {
                    mainReads += 1
                    if mainReads == 3 {
                        driver.extraWindowChildren = [Node(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView")]
                    }
                }
            }
        }
        let reason: String
        switch kind {
        case "linked-third": reason = "transcript-count"
        case "linked-reply": reason = "retained-panel"
        case "contradictory-child-scan": reason = "child-transcript-drift"
        default: reason = "main-transcript"
        }
        #expect(result.outcome == .refused("reply-attachment-ownership-after-paste-\(reason)"))
        #expect(result.presses == 0)
        #expect(result.driver.noPanelAction)
        #expect(result.driver.replyBody.bodyText == "\u{fffc}\n")
    }

    @Test(arguments: ["reply", "body"], [false, true])
    func sendAttachmentRefusesCapturedIdentityReplacement(kind: String, beforeSendMessage: Bool) throws {
        let result = try mockFile { driver in
            driver.mainTranscript.parentNode = driver.window
            driver.mainTranscript.staticChildren = []
            driver.replyBody.staticLinked = [driver.mainTranscript]
            let replace = {
                if kind == "reply" {
                    driver.replyTranscriptOverride = Node(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView",
                                                                   descriptionValue: "Reply transcript", actionNames: ["AXCancel"])
                } else {
                    let body = Node(roleValue: "AXTextField", identifierValue: "messageBodyField",
                                             enabledValue: true, focusedValue: true, settableValue: true)
                    body.bodyEvidence = driver.replyBody.bodyEvidence
                    body.bodyText = driver.replyBody.bodyText
                    body.staticLinked = [driver.mainTranscript]
                    driver.replyBodyOverride = body
                }
            }
            if beforeSendMessage { driver.onAppFocusRead = replace }
            else { replace() }
        }
        let phase = beforeSendMessage ? "before-return" : "after-paste"
        let reason = beforeSendMessage ? "other" : "retained-panel"
        #expect(result.outcome == .refused("reply-attachment-ownership-\(phase)-\(reason)"))
        #expect(result.presses == 0)
        #expect(result.driver.noPanelAction)
        #expect(result.driver.replyTranscriptOverride?.performed.isEmpty ?? true)
        #expect(result.driver.replyBody.bodyText == "\u{fffc}\n")
    }

    @Test(arguments: ["retained-main", "linked-third"])
    func sendAttachmentRechecksTopologyBeforeSendMessage(kind: String) throws {
        let result = try mockFile { driver in
            driver.mainTranscript.parentNode = driver.window
            driver.mainTranscript.staticChildren = []
            driver.replyBody.staticLinked = [driver.mainTranscript]
            driver.onAppFocusRead = {
                switch kind {
                case "retained-main": driver.extraWindowChildren = [driver.mainTranscript]
                default:
                    let third = Node(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView")
                    third.parentNode = driver.window
                    driver.mainTranscript.staticLinked = [third]
                }
            }
        }
        let reason = kind == "retained-main" ? "main-target-missing" : "transcript-count"
        #expect(result.outcome == .refused("reply-attachment-ownership-before-return-\(reason)"))
        #expect(result.presses == 0)
        #expect(result.driver.noPanelAction)
        #expect(result.driver.replyBody.bodyText == "\u{fffc}\n")
    }

    @Test func directAttachmentLeavesLinkedOnlyRetainedPanelOpen() throws {
        let result = try mockFile(retainEmptyAfterSend: true) { driver in
            driver.mainTranscript.parentNode = driver.window
            driver.mainTranscript.staticChildren = []
            driver.replyBody.staticLinked = [driver.mainTranscript]
        }
        #expect(result.outcome == .refused("reply-composer-cleanup-failed"))
        #expect(result.presses == 1)
        #expect(result.driver.noPanelAction)
        #expect(result.driver.replyVisible)
    }

    @Test(arguments: ["nonempty", "replaced-reply", "replaced-body"])
    func sendAttachmentProtectsLinkedOnlyComposerAfterSendMessage(kind: String) throws {
        let result = try mockFile(retainEmptyAfterSend: true, afterPress: { driver in
            switch kind {
            case "nonempty": driver.replyBody.applyBodyText("apple-cli-test changed")
            case "replaced-reply":
                driver.replyTranscriptOverride = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView",
                                                               descriptionValue: "Reply transcript", actionNames: ["AXCancel"])
            default:
                let body = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField",
                                         enabledValue: true, focusedValue: true, settableValue: true)
                body.bodyEvidence = driver.replyBody.bodyEvidence
                body.staticLinked = [driver.mainTranscript]
                driver.replyBodyOverride = body
            }
        }) { driver in
            driver.mainTranscript.parentNode = driver.window
            driver.mainTranscript.staticChildren = []
            driver.replyBody.staticLinked = [driver.mainTranscript]
        }
        let reason = kind == "nonempty" ? "reply-composer-possible-draft-remains" : "reply-composer-cleanup-failed"
        #expect(result.outcome == .refused(reason))
        #expect(result.presses == 1)
        #expect(result.driver.replyTranscript.performed.isEmpty)
        #expect(result.driver.replyTranscriptOverride?.performed.isEmpty ?? true)
        #expect(result.driver.replyVisible)
        if kind == "nonempty" { #expect(result.driver.replyBody.bodyText == "apple-cli-test changed") }
    }

    @Test func attachmentOwnershipDiagnosticDistinguishesFinalValidation() throws {
        let driver = FakeReplyDriver()
        let (_, attachment) = try attachmentDraftPayload()
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var sends = 0
        let outcome = try MessagesReplyComposerAXAutomation(
            driver: driver, readinessPause: { _ in },
            chooseAttachment: { _, _, _, _, _, _, beforeOpen, recheckDraft in
                try beforeOpen()
                try recheckDraft(.draft)
                let file = attachmentNode()
                file.windowOverride = driver.window
                file.stringAttributes["AXPath"] = attachment.copyPath
                driver.replyBody.staticChildren = [file]
                driver.extraWindowChildren = [driver.mainTranscript]
                driver.replyBody.staticLinked = [driver.mainTranscript]
                driver.replyBody.applyBodyText("\u{fffc}\n")
                driver.onAppFocusRead = { driver.message.actionNames = [] }
            },
            sendReturnKey: { _, _ in sends += 1 },
            clipboardFactory: { clipboard },
            pasteKeyResolver: FakePasteKeyResolver([evidence, evidence, evidence, evidence]))
            .send(sendRequest(attachmentDraft: attachment), deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-ownership-before-return-main-target-action-missing"))
        #expect(sends == 0)
        #expect(driver.sendMessage.performed.isEmpty)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test(arguments: ["main", "reply", "foreign-process", "foreign-window", "unknown-transcript", "two-attachments"])
    func sendAttachmentValidatesExposedBodyReferences(kind: String) throws {
        let result = try mockFile { driver in
            driver.extraWindowChildren = [driver.mainTranscript]
            switch kind {
            case "main": driver.replyBody.staticLinked = [driver.mainTranscript]
            case "reply": driver.replyBody.staticLinked = [driver.replyTranscript]
            case "two-attachments":
                driver.replyBody.staticChildren = [FakeReplyNode(roleValue: "AXImage"), FakeReplyNode(roleValue: "AXImage")]
            default:
                let link = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView")
                if kind == "foreign-window" {
                    let owner = FakeReplyNode(roleValue: "AXWindow")
                    driver.extraWindowChildren.append(owner)
                    link.parentNode = owner
                } else {
                    link.parentNode = driver.window
                }
                if kind == "foreign-process" { link.processIdentifierValue = 456 }
                driver.replyBody.staticLinked = [link]
            }
        }
        #expect(result.presses == (kind == "main" ? 1 : 0))
        if kind == "main" {
            #expect(result.outcome == .ack(SendDetail.alreadyRestoredVerified))
        }
    }

    @Test func fileReplyPreservesDraftWhenModalAppearsAfterOpen() throws {
        let result = try mockFile { driver in
            driver.extraWindowChildren = [Node(roleValue: "AXSheet")]
        }
        #expect(result.outcome == .refused("reply-attachment-ownership-after-paste-modal-present"))
        #expect(result.presses == 0)
        #expect(result.driver.noPanelAction)
    }

    @Test(arguments: [false, true])
    func sendAttachmentPreservesNonemptyDraftOnFailure(beforeOpen: Bool) throws {
        let marker = "\u{fffc}\n"
        let result = try mockFile(identifyCopy: false, configure: { driver, _ in
            if beforeOpen { driver.onChooser = { driver.replyBody.applyBodyText(marker) } }
        }) { _ in }
        #expect(result.opens == (beforeOpen ? 0 : 1))
        #expect(result.presses == 0 && result.driver.noPanelAction)
        #expect(result.driver.replyBody.bodyText == marker)
    }

    @Test(arguments: [false, true], [UInt16(36), 76, 48, 51, 53, 123])
    func injectedChooserSkipsPasteResolutionAndSubmissionReturn(group: Bool, code: UInt16) throws {
        let witness = try witnessPair()
        let key = MessagesPasteKeyEvidence(inputSourceID: "fixture", layoutSHA256: "fixture", keyboardType: 40, keyCode: code)
        let resolver = FakePasteKeyResolver([key])
        resolver.onResolve = { Issue.record("File chooser requested a Paste key") }
        let result = try mockFile(witness: group ? witness : nil, keyResolver: resolver,
            configure: { driver, _ in
                if group { _ = addPanel(in: driver) }
            }) { _ in }
        #expect(result.opens == 1 && result.presses == 1)
        #expect(result.clipboard.current == result.clipboard.original && result.clipboard.publicationOptions.isEmpty)
    }

    @Test(arguments: [false, true])
    func chooserRefusesMissingSendActionAfterSelection(moveComposer: Bool) throws {
        let result = try mockFile { driver in
            driver.sendMessage.actionNames = []
            if moveComposer { changeAttachmentAncestry(driver, kind: "reply-parent") }
        }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.driver.noPanelAction)
        guard case .refused = result.outcome else { Issue.record("Unavailable Send must leave the draft in place"); return }
    }

    @Test(arguments: ["shared", "competing-child", "reparented", "still-hidden", "field-only"])
    func fileChooserRequiresTheSameSharedGroupToReappear(_ variant: String) throws {
        let inside = Node(roleValue: "AXGroup")
        let outside = Node(roleValue: "AXGroup", staticChildren: [inside])
        let other = Node(roleValue: "AXGroup")
        let result = try mockFile(configure: { driver, _ in
            let shared = variant != "field-only"
            inside.staticChildren = shared ? [driver.replyBody, driver.replyTranscript] : [driver.replyBody]
            driver.replyWindowChildrenOverride = { shared ? [outside] : [outside, driver.replyTranscript] }
            driver.onChooser = {
                outside.staticChildren = variant == "competing-child" ? [other] : []
                if variant == "reparented" { inside.parentOverride = { other } }
            }
        }, mutateAfterChooserOpen: { driver in
            #expect(driver.replyVisible)
            if variant != "still-hidden" { outside.staticChildren = [inside] }
        })
        #expect(result.opens == (["shared", "still-hidden"].contains(variant) ? 1 : 0))
        #expect(result.presses == (variant == "shared" ? 1 : 0))
        #expect(result.clipboard.current == result.clipboard.original)
    }

    @Test(arguments: ["body-parent", "reply-parent"])
    func fileChooserRefusesReparentingBeforeOpen(_ drift: String) throws {
        var changed = false
        let result = try mockFile(configure: { driver, _ in
            driver.onChooser = {
                changed = true
                changeAttachmentAncestry(driver, kind: drift)
            }
        }) { _ in }
        #expect(changed && result.opens == 0 && result.presses == 0)
        #expect(result.driver.noPanelAction)
        #expect(result.clipboard.current == result.clipboard.original && result.clipboard.publicationOptions.isEmpty)
        guard case .refused = result.outcome else { Issue.record("Reparented draft must refuse Open"); return }
    }

    @Test func attachmentSendMessageRefusesReparentingDuringLastDraftRead() throws {
        var finalRead = 0
        for inject in [false, true] {
            var reads = 0
            let result = try mockFile(beforePress: { driver in
                driver.replyBody.onSnapshot = {
                    reads += 1
                    if inject && reads == finalRead {
                        changeAttachmentAncestry(driver, kind: "body-parent")
                        let movedParent = Node(roleValue: "AXGroup")
                        driver.replyBody.parentOverride = { movedParent }
                    }
                }
            }) { _ in }
            #expect(result.opens == 1)
            if inject {
                #expect(reads == finalRead && result.presses == 0 && result.driver.noPanelAction)
                guard case .refused = result.outcome else { Issue.record("Send Message accepted a moved composer"); return }
            } else {
                #expect(reads > 0 && result.presses == 1)
                finalRead = reads
            }
        }
    }

    @Test func fileChooserNeverClearsTheClipboard() throws {
        let result = try mockFile(configure: { _, clipboard in
            clipboard.throwOnReadAfterNextClear = true
            clipboard.writeSucceeds = false
        }) { _ in }
        #expect(result.opens == 1 && result.presses == 1)
        #expect(result.clipboard.current == result.clipboard.original)
        #expect(result.clipboard.publicationOptions.isEmpty && result.clipboard.restoredSnapshots.isEmpty)
    }

    @Test(arguments: ["\u{fffc}\nuser text", "\u{fffc}\u{fffc}\n"])
    func sendAttachmentPreservesDraftChangedDuringFinalFocusCheck(text: String) throws {
        let result = try mockFile { driver in
            var focusReadsAfterOpen = 0
            driver.onAppFocusRead = {
                focusReadsAfterOpen += 1
                if focusReadsAfterOpen == 2 { driver.replyBody.applyBodyText(text) }
            }
        }
        #expect(result.outcome == fileUnverified)
        #expect(result.presses == 0)
        #expect(result.driver.noPanelAction)
        #expect(result.driver.replyBody.bodyText == text)
    }

    @Test func retainedPanelReparentedDuringPostSendMessageTargetCheckStaysOpen() throws {
        var returnedDriver: Driver?
        var moved = false
        let (_, request) = try groupCase(file: true)
        let result = try mockFile(retainEmptyAfterSend: true, input: request, configure: { driver, _ in
            _ = addPanel(in: driver)
        }, fullDatabaseCheck: {
            guard let driver = returnedDriver, !moved else { return }
            changeAttachmentAncestry(driver, kind: "reply-parent")
            moved = true
        }, afterPress: { returnedDriver = $0 }) { _ in }
        #expect(moved && result.presses == 1)
        #expect(result.driver.replyVisible && result.driver.noPanelAction)
        guard case .refused = result.outcome else { Issue.record("Reparented reply panel was accepted"); return }
    }

    @Test func directAttachmentLeavesRetainedPanelWithOriginalMainOpen() throws {
        let result = try mockFile(retainEmptyAfterSend: true) { driver in
            driver.extraWindowChildren = [driver.mainTranscript]
            driver.replyTranscript.onAction = { [weak driver] name in
                guard name == "AXCancel", let driver else { throw AXFailure.replyComposerCleanupUnavailable }
                driver.replyVisible = false
                driver.extraWindowChildren = []
            }
        }
        #expect(result.outcome == .refused("reply-composer-cleanup-failed"))
        #expect(result.presses == 1)
        #expect(result.driver.noPanelAction)
    }

    @Test(arguments: [false, true])
    func fileReplyPressesEnabledSendMessageOnce(enabled: Bool) throws {
        let result = try mockFile(configure: { driver, _ in
            driver.sendMessage.enabledValue = enabled
        }, mutateAfterChooserOpen: { _ in })
        #expect(result.driver.sendMessage.performed == (enabled ? ["AXPress"] : []))
        #expect(result.presses == (enabled ? 1 : 0))
    }

    @Test func chooserOnlyFallsBackForAnUnsupportedSelectionAttribute() throws {
        let absent = try replyChooserSelectionValue(status: .attributeUnsupported, value: nil)
        #expect(absent == nil)
        let rows = try replyChooserSelectionValue(status: .success, value: [] as CFArray)
        #expect(try decodeReplyChooserSelection(rows).isEmpty)
        for status in [AXError.noValue, .success, .cannotComplete] {
            #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
                try replyChooserSelectionValue(status: status, value: nil)
            }
        }
    }

    @Test func chooserKeyPairStopsAfterNotificationIfDeadlineExpired() throws {
        var events: [String] = []
        #expect(throws: MessagesAXNavigationError.deadlineExpired) {
            try postReplyChooserKeyPair(deadline: .millisecondsFromNow(0),
                beforePosting: { events.append("notify") },
                down: { events.append("down") }, up: { events.append("up") })
        }
        #expect(throws: AXFailure.targetDrift) {
            try postReplyChooserKeyPair(deadline: fiveSec(), beforePosting: { throw AXFailure.targetDrift },
                down: { events.append("down") }, up: { events.append("up") })
        }
        #expect(events == ["notify"])
        try postReplyChooserKeyPair(deadline: fiveSec(), beforePosting: {},
            down: { events.append("down") }, up: { events.append("up") })
        #expect(events == ["notify", "down", "up"])
    }

    @Test func chooserRefusesConflictingSelectedChildrenAndRows() throws {
        #expect(try reconciledReplyChooserRows(children: nil, rows: [2]) == [2])
        #expect(try reconciledReplyChooserRows(children: [2], rows: nil) == [2])
        #expect(try reconciledReplyChooserRows(children: [2], rows: [2]) == [2])
        for (children, rows) in [([], [2]), ([2], []), ([1], [2])] {
            #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
                try reconciledReplyChooserRows(children: children, rows: rows)
            }
        }
    }

    @Test(arguments: [false, true])
    func chooserRequiresTheSelectedRowWithoutRepeatingSelection(sticks: Bool) throws {
        let retained = MessagesReplyChooserFileRow(list: 1, row: 2, file: 3)
        var selected: [Int] = []
        var requests = 0
        selectReplyChooserRowIfNeeded(2, selectedRows: { selected }, recheck: {}) {
            requests += 1
            if sticks { selected = [2] }
        }
        #expect(requests == 1)
        #expect(retained.permitsOpen(current: retained, selected: selected) == sticks)
    }

    @Test(arguments: ["disabled", "replaced", "no-press"])
    func fileSendRevalidatesTheMenuCommandAfterDraftInspection(change: String) throws {
        var changed = false
        let result = try mockFile { driver in
            driver.sendMessage.onActionsRead = { [weak driver] in
                guard let driver else { return }
                driver.sendMessage.onActionsRead = nil
                driver.replyBody.onSnapshot = { [weak driver] in
                    guard let driver, !changed else { return }
                    changed = true
                    switch change {
                    case "disabled": driver.sendMessage.enabledValue = false
                    case "replaced":
                        driver.replacementCommand = Node(roleValue: "AXMenuItem", identifierValue: "send_message",
                                                                  enabledValue: true, actionNames: ["AXPress"])
                    default: driver.sendMessage.actionNames = []
                    }
                }
            }
        }
        #expect(changed && result.presses == 0)
        #expect(result.driver.sendMessage.performed.isEmpty)
        #expect(result.driver.replacementCommand?.performed.isEmpty != false)
        #expect(!result.driver.replyBody.bodyText.isEmpty)
        guard case .refused = result.outcome else { Issue.record("Accepted a changed Send Message command"); return }
    }

    @Test(arguments: [false, true], [false, true])
    func attachmentDuringTextDispatch(group: Bool, afterFieldRead: Bool) throws {
        let driver = FakeReplyDriver()
        let witness = group ? try witnessPair() : nil
        if group { _ = addPanel(in: driver) }
        var returns = 0, injected = false
        let insert = {
            driver.replyBody.staticChildren = [Node(roleValue: "AXImage")]
            injected = true
        }
        defer { driver.replyBody.onSetValue = nil; driver.replyBody.onFieldRead = nil; driver.onAppFocusRead = nil }
        driver.replyBody.onSetValue = { value in
            guard !value.isEmpty else { return }
            driver.replyBody.onFieldRead = {
                if afterFieldRead { driver.onAppFocusRead = insert }
                else { insert() }
            }
        }
        _ = try testAX(driver) { returns += 1; driver.replyVisible = false }.send(
                sendRequest(witness: witness), deadline: fiveSec())
        #expect(injected)
        // The fake counts dispatch only. It cannot demonstrate a saved attachment.
        #expect(returns == (afterFieldRead ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func directReplyNeverCancelsAfterFailureOrSubmission(afterSend: Bool) throws {
        let driver = FakeReplyDriver()
        var returns = 0, changed = false
        if !afterSend {
            driver.replyBody.onSetValue = { value in
                if !value.isEmpty { throw AXFailure.axFailure }
            }
        }
        driver.replyTranscript.beforeAction = { [weak driver] _ in
            changed = true
            driver?.replyBody.applyBodyText("operator draft")
        }
        _ = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
            sendReturnKey: { _, deadline in
                returns += 1
                try driver.replyBody.setValue("", deadline: deadline)
            }).send(sendRequest(), deadline: fiveSec())
        #expect(returns == (afterSend ? 1 : 0))
        #expect(!changed && driver.noPanelAction && driver.replyVisible)
    }

    @Test(arguments: [false, true])
    func groupCleanupRemembersAbsenceOnlyOnFallbackRead(restores: Bool) throws {
        let driver = FakeReplyDriver()
        let (_, request) = try groupCase(file: false)
        _ = addPanel(in: driver)
        var submissions = 0, polls = 0, reappeared = false
        var observedLimits: [Deadline] = []
        let operation = fiveSec()
        let outcome = try Composer(driver: driver, readinessNow: { 0 }, readinessPause: { _ in
            if polls == 3 && !reappeared {
                reappeared = true
                driver.replyWindowChildrenOverride = nil
                if restores { driver.replyVisible = false }
            }
        }, sendReturnKey: { _, _ in
            submissions += 1
            driver.replyBody.applyBodyText("")
            driver.replyBody.onBodyEvidenceDeadline = { observedLimits.append($0) }
            driver.replyBody.onBodyEvidenceRead = {
                polls += 1
                // The last restoration sample saw this empty panel. Only
                // the separate fallback lookup should see it missing.
                if polls == 3 { driver.replyWindowChildrenOverride = { [] } }
            }
        }).send(request, deadline: operation)
        let first = try #require(observedLimits.first)
        #expect(first.uptimeNanoseconds < operation.uptimeNanoseconds)
        #expect(first.remainingNanoseconds <= 1_500_000_000)
        #expect(observedLimits.count >= 3 && observedLimits.allSatisfy { $0 == first })
        #expect(submissions == 1 && reappeared && driver.noPanelAction)
        if restores {
            #expect(outcome == .ack(SendDetail.alreadyRestoredVerified))
        } else {
            #expect(driver.replyVisible)
            #expect(outcome == .refused("reply-composer-possible-draft-remains"))
        }
    }

    @Test(arguments: [false, true])
    func groupCleanupUsesOneDeadlineForDatabaseAndPanel(file: Bool) throws {
        let (_, group) = try groupCase(file: file)
        let operation = fiveSec()
        var panel: Deadline?, database: Deadline?
        var clock: UInt64 = 0, pauses = 0
        func submitted(_ driver: Driver) {
            driver.replyBody.applyBodyText("")
            driver.replyBody.onBodyEvidenceDeadline = { panel = $0; clock += 120_000_000 }
        }
        if file {
            let result = try mockFile(retainEmptyAfterSend: true, operationDeadline: operation,
                input: group, configure: { driver, _ in _ = addPanel(in: driver) },
                targetDeadline: { if panel != nil { database = $0 } }, afterPress: submitted) { _ in }
            #expect(result.presses == 1)
        } else {
            let driver = FakeReplyDriver()
            _ = addPanel(in: driver)
            var sends = 0
            _ = try Composer(driver: driver, readinessNow: { clock }, readinessPause: { _ in
                if panel != nil && database == nil { pauses += 1 }
            }, sendReturnKey: { _, _ in
                sends += 1
                submitted(driver)
            }).send(group, deadline: operation) { if panel != nil { database = $0 } }
            #expect(sends == 1)
        }
        let observed = try #require(panel)
        #expect(observed.uptimeNanoseconds < operation.uptimeNanoseconds)
        #expect(database == observed)
        #expect(pauses == 0)
    }

    @Test func groupFileCleanupCannotCancelReappearingPanelAfterFallback() throws {
        var polls = 0, reappeared = false
        let (_, group) = try groupCase(file: true)
        let result = try mockFile(retainEmptyAfterSend: true, input: group,
            configure: { driver, _ in _ = addPanel(in: driver) },
            readinessNow: { 0 },
            readinessPause: { driver, _ in
                if polls == 3 && !reappeared {
                    reappeared = true
                    driver.replyWindowChildrenOverride = nil
                }
            }, afterPress: { driver in
                driver.replyBody.onBodyEvidenceRead = { [weak driver] in
                    polls += 1
                    if polls == 3 { driver?.replyWindowChildrenOverride = { [] } }
                }
            }) { _ in }
        #expect(result.presses == 1 && result.opens == 1)
        #expect(reappeared && result.driver.replyVisible && result.driver.noPanelAction)
        #expect(result.outcome == .refused("reply-composer-possible-draft-remains"))
    }

    @Test func groupCleanupCannotCancelPanelAfterOneMissingObservation() throws {
        let driver = FakeReplyDriver()
        let (_, request) = try groupCase(file: false)
        _ = addPanel(in: driver)
        var submissions = 0, reappeared = false
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in
            if submissions == 1 && !reappeared {
                reappeared = true
                driver.replyWindowChildrenOverride = nil
            }
        }, sendReturnKey: { _, _ in
            submissions += 1
            driver.replyBody.applyBodyText("")
            driver.replyWindowChildrenOverride = { [] }
        }).send(request, deadline: fiveSec())
        #expect(submissions == 1 && reappeared)
        #expect(driver.noPanelAction && driver.replyVisible)
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
    }

    @Test(arguments: ["app", "field", "draft", "child"])
    func groupCleanupRemembersDraftSeenOnlyDuringRestorationPoll(loss: String) throws {
        let driver = FakeReplyDriver()
        let (_, request) = try groupCase(file: false)
        _ = addPanel(in: driver)
        var submissions = 0, observed = false
        let outcome = try testAX(driver) {
            submissions += 1
            if loss == "child" {
                driver.replyBody.applyBodyText("")
                driver.replyBody.onBodyEvidenceRead = {
                    driver.replyBody.onBodyEvidenceRead = nil
                    driver.replyBody.staticChildren = [attachmentNode()]
                    driver.onAppFocusRead = {
                        observed = true
                        driver.replyBody.staticChildren = []
                        driver.onAppFocusRead = nil
                    }
                }
                return
            }
            if loss == "field" {
                driver.replyBody.applyBodyText("")
                driver.replyBody.focusedValue = false
                driver.onAppFocusRead = {
                    observed = true
                    driver.replyBody.focusedValue = true
                    driver.onAppFocusRead = nil
                }
                return
            }
            if loss == "app" {
                driver.replyBody.applyBodyText("")
                driver.onAppFocusRead = {
                    observed = true
                    driver.appFocusedOverride = driver.normalBody
                    driver.onAppFocusRead = {
                        driver.appFocusedOverride = nil
                        driver.onAppFocusRead = nil
                    }
                }
                return
            }
            driver.replyBody.applyBodyText("a different draft")
            driver.replyBody.onBodyEvidenceRead = {
                driver.replyBody.onBodyEvidenceRead = nil
                observed = true
                driver.replyBody.applyBodyText("")
            }
        }.send(request, deadline: fiveSec())
        #expect(submissions == 1 && observed)
        #expect(driver.noPanelAction && driver.replyVisible)
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
    }

    @Test(arguments: [false, true])
    func retainedDraftCannotRegainCancellationAfterUnexpectedText(group: Bool) throws {
        let driver = FakeReplyDriver()
        let (_, groupRequest) = try groupCase(file: false)
        if group { _ = addPanel(in: driver) }
        var submitted = false, observedDraft = false, becameEmpty = false
        driver.replyBody.onSnapshot = { if submitted { observedDraft = true } }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in
            if observedDraft {
                becameEmpty = true
                driver.replyBody.applyBodyText("")
            }
        }, sendReturnKey: { _, _ in
            submitted = true
            driver.replyBody.applyBodyText("another draft")
        }).send(group ? groupRequest : sendRequest(), deadline: fiveSec())
        #expect(submitted && becameEmpty)
        #expect(driver.noPanelAction && driver.replyVisible)
        #expect(outcome == .refused("reply-composer-possible-draft-remains"))
    }

    @Test(arguments: [false, true])
    func witnessedDirectReplyLeavesEmptyPanelOpen(file: Bool) throws {
        let (fixture, group) = try groupCase(file: file)
        let request = try witnessedDirectRequest(fixture: fixture, original: group)
        if file {
            let result = try mockFile(retainEmptyAfterSend: true, input: request,
                configure: { driver, _ in _ = addPanel(in: driver) }) { _ in }
            #expect(result.opens == 1 && result.presses == 1)
            #expect(result.driver.noPanelAction && result.driver.replyVisible)
            #expect(result.outcome == .refused("reply-composer-cleanup-failed"))
        } else {
            let driver = FakeReplyDriver()
            _ = addPanel(in: driver)
            var returns = 0
            let outcome = try testAX(driver) {
                returns += 1
                driver.replyBody.applyBodyText("")
            }.send(request, deadline: fiveSec())
            #expect(returns == 1 && driver.noPanelAction && driver.replyVisible)
            #expect(outcome == .refused("reply-composer-cleanup-failed"))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func textReplyRefusesServiceChangeInFinalFieldRead(group: Bool, beforeInsertion: Bool) throws {
        let (_, groupRequest) = try groupCase(file: false)
        let driver = FakeReplyDriver()
        if group { _ = addPanel(in: driver) }
        var writes = 0, sends = 0, changed = false
        driver.replyBody.onSetValue = { _ in writes += 1 }
        driver.replyBody.onFieldRead = { [weak driver] in
            guard let body = driver?.replyBody, beforeInsertion == body.bodyText.isEmpty else { return }
            changed = true
            body.bodyEvidence = .init(valueKind: body.bodyEvidence.valueKind,
                                      characterCount: body.bodyEvidence.characterCount, placeholder: "Text Message")
        }
        _ = try testAX(driver) { sends += 1 }
            .send(group ? groupRequest : sendRequest(), deadline: fiveSec())
        #expect(changed && writes == (beforeInsertion ? 0 : 1))
        #expect(sends == 0 && driver.noPanelAction)
    }

    @Test(arguments: [false, true], ["service", "duplicate", "changed-sibling"])
    func fileRefusesCompetingPanelEvidenceDuringMenuLookup(group: Bool, change: String) throws {
        let (_, request) = try groupCase(file: true)
        let payload = group ? request : try sendRequest(attachmentDraft: request.attachmentDraft)
        var reads = 0
        let result = try mockFile(input: payload, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
            let sibling = FakeReplyNode(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
            sibling.parentNode = driver.replyTranscript
            sibling.windowOverride = driver.window
            sibling.bubbleText = "unrelated bubble"
            if change == "changed-sibling" { driver.replyTranscript.staticChildren.append(sibling) }
            driver.sendMessage.onActionsRead = { [weak driver] in
                reads += 1
                guard reads == 2, let driver else { return }
                if change == "service" {
                    let body = driver.replyBody
                    body.bodyEvidence = .init(valueKind: body.bodyEvidence.valueKind,
                                              characterCount: body.bodyEvidence.characterCount, placeholder: "Text Message")
                } else {
                    sibling.bubbleText = group ? "previous group reply" : "apple-cli-test target"
                    if change == "duplicate" { driver.replyTranscript.staticChildren.append(sibling) }
                }
            }
        }) { _ in }
        #expect(reads == 2 && result.opens == 1)
        #expect(result.presses == 0 && result.driver.noPanelAction)
    }

    @Test func fileRefusesWitnessChangeDuringMenuLookup() throws {
        let (_, request) = try groupCase(file: true)
        var reads = 0
        let result = try mockFile(input: request, configure: { driver, _ in
            let witness = addPanel(in: driver)
            driver.sendMessage.onActionsRead = {
                reads += 1
                if reads == 2 { witness.bubbleText = "another witness" }
            }
        }) { _ in }
        #expect(reads == 2 && result.opens == 1 && result.presses == 0)
        #expect(!result.driver.replyBody.bodyText.isEmpty)
    }

    @Test func transientDraftBeforeInsertionPreventsCleanup() throws {
        let driver = FakeReplyDriver()
        driver.replyBody.transientFieldText = "operator draft"
        var writes = 0, returns = 0
        driver.replyBody.onSetValue = { _ in writes += 1 }
        _ = try testAX(driver) { returns += 1 }
            .send(sendRequest(), deadline: fiveSec())
        #expect(driver.replyBody.transientFieldText == nil && driver.replyBody.bodyText.isEmpty)
        #expect(writes == 0 && returns == 0)
        #expect(driver.noPanelAction && driver.replyVisible)
    }

    @Test(arguments: [1, 2, 3])
    func failedFileVetoLeavesEmptyPanelOpen(failingCheck: Int) throws {
        var field: Node?
        var checks = 0
        let result = try mockFile(filePressBudgetMS: 3_000, configure: { driver, _ in
            field = driver.replyBody
        }, checkStoreBeforeSend: { _ in
            checks += 1
            if checks == failingCheck {
                field?.staticChildren = []
                field?.staticLinked = []
                field?.applyBodyText("")
                throw AXFailure.targetDrift
            }
        }) { _ in }
        #expect(checks == failingCheck && result.opens == 1)
        #expect(result.presses == 0 && result.driver.replyBody.bodyText.isEmpty)
        #expect(result.driver.noPanelAction && result.driver.replyVisible)
    }

    @Test(arguments: [false, true], ["path", "child", "caption", "leaf-child", "leaf-link", "count", "kind"])
    func fileReplyRefusesDriftDuringMenuRevalidation(group: Bool, change: String) throws {
        let (_, request) = try groupCase(file: true)
        let attachment = try #require(request.attachmentDraft)
        let payload = group ? request : try sendRequest(attachmentDraft: attachment)
        var reads = 0
        let file = attachmentNode()
        file.stringAttributes["AXPath"] = attachment.copyPath
        let result = try mockFile(input: payload, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
            driver.sendMessage.onActionsRead = { [weak driver] in
                reads += 1
                guard reads == 2, let driver else { return }
                switch change {
                case "path": file.stringAttributes["AXPath"] = "/other/test.txt"
                case "caption": driver.replyBody.applyBodyText("unexpected caption")
                case "count", "kind":
                    driver.replyBody.bodyEvidence = .init(valueKind: change == "count" ? .string(0) : .noValue,
                                                         characterCount: change == "count" ? 5 : 0, placeholder: "Reply")
                case "leaf-child": file.staticChildren = [Node(roleValue: "AXImage")]
                case "leaf-link": file.staticLinked = [Node(roleValue: "AXGroup")]
                default: driver.replyBody.staticChildren = [Node(roleValue: "AXImage")]
                }
            }
        }) { driver in
            file.windowOverride = driver.window
            driver.replyBody.staticChildren = [file]
        }
        #expect(reads == 2 && result.opens == 1)
        #expect(result.presses == 0)
        #expect(result.outcome == fileUnverified)
    }

    @Test(arguments: [MessagesAXNavigationError.deadlineExpired, .targetDrift])
    func chooserRequiresCurrentOwnershipBeforeSelection(_ failure: MessagesAXNavigationError) {
        var expired = false
        var selectionWrites = 0
        #expect(throws: failure) {
            try selectReplyChooserRowIfNeeded(2, selectedRows: {
                expired = true
                return [1]
            }, recheck: {
                if expired { throw failure }
            }, select: { selectionWrites += 1 })
        }
        #expect(selectionWrites == 0)
    }

    @Test func chooserReadDeadlineBoundsNestedReadsAndRestoresActionBudget() throws {
        let action = Deadline.millisecondsFromNow(30_000)
        let reads = ReplyChooserReadDeadline(action)
        try reads.observe(milliseconds: 3_000) {
            let outer = reads.current
            #expect(outer.remainingNanoseconds <= 3_000_000_000)
            try reads.observe(milliseconds: 10_000) { #expect(reads.current == outer) }
            #expect(throws: MessagesAXNavigationError.deadlineExpired) {
                try reads.observe(milliseconds: 0) { Issue.record("Expired observation ran") }
            }
            #expect(reads.current == outer)
        }
        #expect(reads.current == action)
    }

    @Test(arguments: ["stable", "database", "field", "cleanup", "insert-focus", "return-focus", "cancel-focus"])
    func groupRosterCommitVetoesReturnOrCleanup(_ change: String) throws {
        let (fx, request) = try groupCase(file: false)
        defer { withExtendedLifetime(fx) {} }
        var db: OpaquePointer?
        try #require(sqlite3_open(fx.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "PRAGMA journal_mode=WAL; SELECT count(*) FROM message", nil, nil, nil) == SQLITE_OK)
        let driver = FakeReplyDriver()
        _ = addPanel(in: driver)
        let target = self.target(in: fx)
        let store = ReplyDispatchObservation()
        var inserted = false, scanned = false, returns = 0
        var committed = false
        func mutate() {
            guard !committed else { return }
            committed = sqlite3_exec(db, "DELETE FROM chat_handle_join WHERE chat_id=1", nil, nil, nil) == SQLITE_OK && sqlite3_changes(db) > 0
        }
        driver.replyBody.onSetValue = { _ in inserted = true }
        driver.replyBody.onFieldRead = { if scanned && change == "field" { mutate() } }
        let ax = MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
            confirmStore: { limit in
                try store.confirmUnchanged(fx.path, limit)
                let phase = returns > 0 ? "cancel" : inserted ? "return" : "insert"
                if driver.replyVisible && change == phase + "-focus" {
                    driver.onAppFocusRead = mutate
                }
            },
            checkStoreBeforeSend: { try store.checkBeforeSend(target: target, request: request, deadline: $0) },
            onSendStarted: store.markSendStarted,
            sendReturnKey: { _, _ in
                returns += 1
                driver.replyBody.applyBodyText("")
                if change == "cleanup" { driver.replyBody.onFieldRead = mutate }
            })
        _ = try ax.send(request, deadline: fiveSec(), dispatchTargetCheck: { limit in
            try target.validate(request, deadline: limit, reservingReplySlot: true, replyDispatch: store) {
                guard inserted else { return }
                scanned = true
                if change == "database" { mutate() }
            }
        }) { try target.validate(request, deadline: $0, replyDispatch: store) }
        #expect(scanned == (change != "insert-focus"))
        #expect(committed == (change != "stable"))
        if change == "insert-focus" { #expect(!inserted) }
        #expect(returns == (["stable", "cleanup", "cancel-focus"].contains(change) ? 1 : 0))
        #expect(driver.replyTranscript.performed == (change == "stable" ? ["AXCancel"] : []))
    }

    @Test(arguments: [false, true], ["incoming", "updated", "unchanged", "open", "open-focus", "replace"])
    func fileRefusesWALChangeDuringSendLookup(direct: Bool, change: String) throws {
        let (fixture, group) = try groupCase(file: true)
        let request = direct ? try witnessedDirectRequest(fixture: fixture, original: group) : group
        var writer: OpaquePointer?
        try #require(sqlite3_open(fixture.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        try #require(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; SELECT count(*) FROM message", nil, nil, nil) == SQLITE_OK)
        defer { withExtendedLifetime(fixture) {} }
        let observation = ReplyDispatchObservation()
        let target = self.target(in: fixture)
        let sql = """
            BEGIN;
            INSERT INTO message(ROWID,guid,text,attributedBody,is_from_me,service)
              SELECT 700,'other-root',text,attributedBody,0,'iMessage' FROM message WHERE ROWID=70;
            INSERT INTO message(ROWID,guid,text,attributedBody,is_from_me,service,thread_originator_guid,thread_originator_part)
              SELECT 701,'other-child',text,attributedBody,0,'iMessage','other-root',thread_originator_part FROM message WHERE ROWID=71;
            INSERT INTO chat_message_join(chat_id,message_id) VALUES(1,700),(1,701);
            COMMIT;
            """
        var lookups = 0, refused = false, replaced = false
        let result = try mockFile(filePressBudgetMS: 3000, input: request, configure: { driver, _ in
            _ = addPanel(in: driver)
            if change == "open-focus" {
                var reads = 0
                driver.checkChooserFocus = {
                    reads += 1
                    if reads == 2 { try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK) }
                }
            } else if change == "open" {
                driver.confirmChooserRow = {
                    try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
                    return true
                }
            }
            driver.sendMessage.onActionsRead = {
                lookups += 1
                guard lookups == 2, change != "unchanged", change != "replace" else { return }
                let mutation = change == "incoming" ? sql : "UPDATE message SET text='changed' WHERE ROWID=1"
                #expect(sqlite3_exec(writer, mutation, nil, nil, nil) == SQLITE_OK)
                #expect(sqlite3_changes(writer) > 0)
            }
        }, fullDatabaseCheck: {
            try target.validate(request, deadline: fiveSec(), reservingReplySlot: true, replyDispatch: observation)
        }, confirmStore: { deadline in
            do {
                try observation.confirmUnchanged(fixture.path, deadline) {
                    guard change == "replace", lookups >= 2 else { return }
                    let path = fixture.path
                    try FileManager.default.moveItem(atPath: path, toPath: path + ".old")
                    try Data().write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
                    replaced = true
                }
            } catch { refused = true; throw error }
        }, checkStoreBeforeSend: { deadline in
            do { try observation.checkBeforeSend(target: target, request: request, deadline: deadline) }
            catch AXFailure.targetDrift {
                refused = true
                throw AXFailure.targetDrift
            }
        }) { _ in }
        if change.hasPrefix("open") { #expect(result.opens == 0) }
        else { #expect(lookups >= 2 && result.opens == 1) }
        #expect(replaced == (change == "replace"))
        #expect(refused == (change != "unchanged"))
        #expect(result.presses == (change == "unchanged" ? 1 : 0))
        #expect(result.driver.noPanelAction)
    }

    @Test(arguments: [false, true])
    func interveningSendVetoesNavigation(direct: Bool) throws {
        let (db, group) = try groupCase(file: true)
        let input = direct ? try witnessedDirectRequest(fixture: db, original: group) : group
        let request = try JSONDecoder().decode(MessagesReplySendRequest.self, from: input.workerPayloadData())
        let target = self.target(in: db)
        try target.validate(request, deadline: fiveSec())
        try db.exec("INSERT INTO message(ROWID,guid,is_from_me) VALUES(700,'intervening',1)")
        let result = try mockFile(dispatchCheck: {
            try target.validate(request, deadline: $0, reservingReplySlot: true, replyDispatch: ReplyDispatchObservation())
        }, input: request) { _ in }
        #expect(result.driver.openCount == 0 && result.opens == 0 && result.presses == 0)
    }

    @Test func chooserDoesNotSubmitAgainWhenAnOutgoingReplyAppearsAfterOpen() throws {
        let (fixture, request) = try groupCase(file: true)
        let target = self.target(in: fixture)
        let observation = ReplyDispatchObservation()
        let result = try mockFile(input: request, configure: { driver, _ in
            _ = addPanel(in: driver)
        }, fullDatabaseCheck: {
            try target.validate(request, deadline: fiveSec(), replyDispatch: observation)
        }) { _ in
            do {
                try fixture.exec("INSERT INTO message(ROWID,guid,is_from_me,thread_originator_guid,thread_originator_part) VALUES(700,'chooser-outgoing',1,'message-guid','2:0')")
            } catch { Issue.record("Could not insert the synthetic outgoing reply") }
        }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(!result.driver.replyBody.bodyText.isEmpty)
    }

    @Test(arguments: ["none", "late-after-read", "final-focus", "last-copy", "snapshot", "late-witness", "shadowed-rowid", "clipboard", "focus", "roster", "slow-veto"], [false, true])
    func fileSendChecksACommitHiddenByTheEarlierSnapshot(_ timing: String, direct: Bool) throws {
        let (fixture, group) = try groupCase(file: true)
        let request = direct ? try witnessedDirectRequest(fixture: fixture, original: group) : group
        // Keep the writer open so the read-only connection sees a live WAL.
        var writer: OpaquePointer?
        try #require(sqlite3_open(fixture.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        try #require(sqlite3_exec(writer, "PRAGMA journal_mode=WAL; SELECT count(*) FROM message", nil, nil, nil) == SQLITE_OK)
        let observation = ReplyDispatchObservation()
        var opened = false
        var committed = false
        var boundaryChecks = 0
        var refusedDrift = false
        var successfulVetoReads = 0
        var pressLimit: Deadline?
        var witness: Node?
        func commitOutgoing() throws {
            let sql = "INSERT INTO message(ROWID,guid,is_from_me) VALUES(700,'chooser-late-outgoing',1)"
            try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
            committed = true
        }
        let result = try mockFile(filePressBudgetMS: timing == "slow-veto" ? 20 : (timing == "late-after-read" ? 500 : 3_000),
            input: request, configure: { driver, clipboard in
            if timing == "clipboard" || timing == "last-copy" {
                clipboard.onEmptyCheck = {
                    if boundaryChecks == (timing == "clipboard" ? 1 : 3) && !committed { try commitOutgoing() }
                }
            }
            if ["focus", "final-focus", "roster"].contains(timing) {
                driver.onAppFocusRead = {
                    guard boundaryChecks == (timing == "final-focus" ? 2 : 1), !committed else { return }
                    do {
                        if timing == "roster" {
                            let sql = "INSERT INTO chat_handle_join(chat_id,handle_id) VALUES(\(request.expectedChatRowID),99999)"
                            try #require(sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK)
                            committed = true
                        } else { try commitOutgoing() }
                    } catch { Issue.record("Could not commit during final focus read") }
                }
            }
            witness = addPanel(in: driver)
        }, fullDatabaseCheck: {
            let limits = SQLiteReadTransaction.Limits(timeout: 3, rows: 8, bytes: 2 << 20, valueBytes: 2 << 20)
            try observation.beginUniquenessCheck(path: fixture.path, deadline: .millisecondsFromNow(3_000))
            try SQLiteReader.withBoundedReadTransaction(path: fixture.path, limits: limits) { pinned in
                try observation.check(in: pinned, after: request.highwater)
                if opened && (timing == "snapshot" || timing == "shadowed-rowid") && !committed {
                    if timing == "shadowed-rowid" {
                        try #require(sqlite3_exec(writer, "ALTER TABLE message ADD COLUMN _rowid_ INTEGER", nil, nil, nil) == SQLITE_OK)
                    }
                    try commitOutgoing()
                    try observation.check(in: pinned, after: request.highwater)
                }
            }
        }, confirmStore: { limit in
            guard boundaryChecks == 3 else { return }
            do { try observation.confirmUnchanged(fixture.path, limit) }
            catch AXFailure.targetDrift {
                refusedDrift = true
                throw AXFailure.targetDrift
            }
        }, checkStoreBeforeSend: { limit in
            boundaryChecks += 1
            if boundaryChecks == 2 { pressLimit = limit }
            if timing == "slow-veto" && boundaryChecks == 2 {
                #expect(limit.remainingNanoseconds <= 20_000_000)
                Thread.sleep(forTimeInterval: 0.025)
                return
            }
            // Isolate SQLite drift from scheduler delays. Exercise the short
            // dispatch deadline separately in the slow-veto case.
            do {
                try observation.checkBeforeSend(target: .init(databasePath: fixture.path), request: request,
                                                deadline: .millisecondsFromNow(3_000))
                successfulVetoReads += 1
                if timing == "late-after-read" && boundaryChecks == 3 {
                    Thread.sleep(forTimeInterval: 0.525)
                }
            } catch AXFailure.targetDrift {
                refusedDrift = true
                throw AXFailure.targetDrift
            }
        }, beforePress: { _ in
            if timing == "late-witness" {
                witness?.onBubble = {
                    guard !committed else { return }
                    do { try commitOutgoing() }
                    catch { Issue.record("Could not commit the synthetic outgoing row") }
                }
            }
        }, mutateAfterChooserOpen: { _ in opened = true })
        #expect(committed == (!["none", "slow-veto", "late-after-read"].contains(timing)), "Outcome: \(result.outcome)")
        #expect(refusedDrift == committed)
        #expect(result.opens == 1)
        switch timing {
        case "none", "late-after-read", "final-focus", "last-copy": #expect(boundaryChecks == 3)
        case "clipboard", "focus", "roster", "slow-veto": #expect(boundaryChecks == 2)
        default: #expect(boundaryChecks == 1)
        }
        if committed || timing == "slow-veto" {
            #expect(result.presses == 0)
            #expect(!result.driver.replyBody.bodyText.isEmpty)
        } else {
            // Successful SQLite reads do not guarantee time remains to press.
            // A busy host can exhaust the real start budget during a read.
            #expect(successfulVetoReads == 3)
            if timing == "late-after-read" {
                #expect(pressLimit?.expired == true)
                #expect(result.outcome == .failed("deadline-expired"))
                #expect(result.presses == 0)
                #expect(!result.driver.replyBody.bodyText.isEmpty)
            } else {
                #expect(result.presses == 1)
            }
        }
    }

    @Test(arguments: [1, 2])
    func unwitnessedFileVetoSeesCommitDuringFocus(afterRead: Int) throws {
        let (fixture, group) = try groupCase(file: true)
        _ = try witnessedDirectRequest(fixture: fixture, original: group)
        let request = try sendRequest(attachmentDraft: group.attachmentDraft)
        let target = self.target(in: fixture)
        let observation = ReplyDispatchObservation()
        var checks = 0, inserted = false, refusedDrift = false
        let result = try mockFile(filePressBudgetMS: 3_000, input: request, configure: { driver, _ in
            driver.onAppFocusRead = {
                guard checks == afterRead, !inserted else { return }
                do {
                    try fixture.exec("INSERT INTO message(ROWID,guid,is_from_me) VALUES(700,'dm-post-open',1)")
                    inserted = true
                } catch { Issue.record("Failed to add outgoing DM row") }
            }
        }, fullDatabaseCheck: {
            try target.validate(request, deadline: .millisecondsFromNow(3000), reservingReplySlot: true, replyDispatch: observation)
        }, checkStoreBeforeSend: { _ in
            checks += 1
            do {
                try observation.checkBeforeSend(target: target, request: request, deadline: .millisecondsFromNow(3_000))
            } catch AXFailure.targetDrift {
                refusedDrift = true
                throw AXFailure.targetDrift
            }
        }) { _ in }
        #expect(inserted && refusedDrift && checks == afterRead + 1 && result.opens == 1)
        #expect(result.presses == 0 && !result.driver.replyBody.bodyText.isEmpty)
    }

    @Test(arguments: [false, true])
    func fileRejectsConflictingAliasDuringFinalBatch(group: Bool) throws {
        let (_, attachment) = try attachmentDraftPayload()
        let witness = try witnessPair()
        let request = try sendRequest(witness: group ? witness : nil, attachmentDraft: attachment)
        var reached = false
        let file = attachmentNode()
        let result = try mockFile(input: request, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }) { driver in
            file.windowOverride = driver.window
            file.stringAttributes["AXPath"] = attachment.copyPath
            file.onFileAliasBatch = { [weak file] in
                reached = true
                file?.stringAttributes["AXDocument"] = "file:///unexpected.txt"
            }
            driver.replyBody.staticChildren = [file]
        }
        #expect(reached && result.presses == 0)
        #expect(result.outcome == fileUnverified)
    }

    @Test(arguments: [false, true])
    func fileRefusesFocusSwitchDuringPenultimateDatabaseCheck(group: Bool) throws {
        let (_, groupRequest) = try groupCase(file: true)
        var checks = 0
        var owner: Driver?
        let result = try mockFile(input: group ? groupRequest : nil,
            configure: { driver, _ in
                owner = driver
                if group { _ = addPanel(in: driver) }
            }, checkStoreBeforeSend: { _ in
                checks += 1
                if checks == 2, let owner {
                    owner.normalBody.applyBodyText("another draft")
                    owner.appFocusedOverride = owner.normalBody
                }
            }) { _ in }
        #expect(checks == 2 && result.presses == 0)
        #expect(result.driver.normalBody.bodyText == "another draft")
        #expect(!result.driver.replyBody.bodyText.isEmpty)
    }

    @Test func groupCleanupRejectsFocusSwitchDuringLastFieldRead() throws {
        let (_, request) = try groupCase(file: false)
        let driver = FakeReplyDriver()
        _ = addPanel(in: driver)
        var changed = false
        _ = try testAX(driver) {
            driver.replyBody.applyBodyText("")
            driver.replyBody.onFieldRead = { [weak driver] in
                driver?.appFocusedOverride = driver?.normalBody
                changed = true
            }
        }.send(request, deadline: fiveSec())
        #expect(changed && driver.noPanelAction)
    }

    @Test(arguments: [false, true])
    func groupMutationHonorsFieldStartDeadline(insert: Bool) throws {
        let (_, request) = try groupCase(file: false)
        let driver = FakeReplyDriver()
        _ = addPanel(in: driver)
        var reached = false
        let operation = fiveSec()
        let delay: (Deadline) throws -> Void = { limit in
            reached = true
            Thread.sleep(forTimeInterval: 0.025)
            #expect(limit.expired && !operation.expired)
            try checkMessagesAXDeadline(limit)
        }
        if insert { driver.replyBody.beforeAction = delay }
        else { driver.replyTranscript.beforeAction = delay }
        var sends = 0, writes = 0
        driver.replyBody.onSetValue = { _ in writes += 1 }
        _ = try testAX(driver) { sends += 1; driver.replyBody.applyBodyText("") }.send(request, deadline: operation)
        #expect(reached && driver.noPanelAction)
        #expect(writes == (insert ? 0 : 1) && sends == writes)
    }

    @Test func sendActionHonorsShortStartDeadline() throws {
        var reached = false
        let operation = fiveSec()
        let result = try mockFile(filePressBudgetMS: 20, operationDeadline: operation, configure: { driver, _ in
            driver.sendMessage.beforeAction = { limit in
                reached = true
                Thread.sleep(forTimeInterval: 0.025)
                #expect(limit.expired && !operation.expired)
                try checkMessagesAXDeadline(limit)
            }
        }) { _ in }
        #expect(reached && result.presses == 0)
        #expect(!result.driver.replyBody.bodyText.isEmpty)
    }

    @Test func fileSendStopsAfterInFlightDraftReadOutlastsDeadline() throws {
        let deadline = WorkerDeadline.millisecondsFromNow(1_500)
        var delayed = false
        let result = try mockFile(operationDeadline: deadline, beforePress: { driver in
            driver.replyBody.onSnapshot = {
                guard !delayed else { return }
                delayed = true
                Thread.sleep(forTimeInterval: Double(deadline.remainingNanoseconds) / 1e9 + 0.05)
            }
        }) { _ in }
        #expect(delayed && deadline.expired)
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.driver.replyVisible && !result.driver.replyBody.bodyText.isEmpty)
    }

    @Test func fileSendStopsWhenDeadlineExpiresDuringSendNotification() throws {
        let deadline = WorkerDeadline.millisecondsFromNow(1_500)
        var observed = false
        let result = try mockFile(operationDeadline: deadline, onSendStarted: {
            observed = true
            Thread.sleep(forTimeInterval: Double(deadline.remainingNanoseconds) / 1e9 + 0.01)
        }) { _ in }
        #expect(observed && result.opens == 1 && result.presses == 0)
        #expect(!result.driver.replyBody.bodyText.isEmpty)
    }

    @Test func copyDuringFinalStoreCheckStopsFileSend() throws {
        var checks = 0
        var board: FakeMessagesClipboard?
        let copy = MessagesClipboardSnapshot(changeCount: 7, items: [[.init(type: "public.data", data: Data([1]))]])
        let result = try mockFile(configure: { _, clipboard in board = clipboard },
            checkStoreBeforeSend: { _ in
                checks += 1
                if checks == 3 { board?.current = copy }
            }) { _ in }
        #expect(checks == 3 && result.presses == 0)
        #expect(board?.current == copy && board?.publicationOptions.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func fileVetoesMissingSystemFocusAndLateCopy(group: Bool) throws {
        let (_, payload) = try groupCase(file: true)
        let input = group ? payload : try sendRequest(attachmentDraft: payload.attachmentDraft)
        let missing = try mockFile(input: input, systemFocus: .cannotComplete, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }) { _ in }
        #expect(missing.opens == 1 && missing.presses == 0)
        var reads = 0
        let detached = try mockFile(input: input, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }, restored: { reads += 1; return reads > 1 }) { _ in }
        #expect(reads == 1 && detached.presses == 0)
        var boundary = 0
        let changed = try mockFile(input: input, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
        }, checkStoreBeforeSend: { _ in boundary += 1 }) { driver in
            driver.onAppFocusRead = { if boundary == 2 { driver.focusedOverride = driver.normalBody } }
        }
        #expect(boundary == 3 && changed.presses == 0)
        var checks = 0
        let result = try mockFile(input: input, configure: { driver, clipboard in
            if group { _ = addPanel(in: driver) }
            driver.onAppFocusRead = { if checks == 3 { clipboard.metadataIsEmpty = false } }
        }, checkStoreBeforeSend: { _ in checks += 1 }) { _ in }
        #expect(result.clipboard.metadataIsEmpty == false && result.presses == 0)
    }

    @Test(arguments: [0, 1, 2])
    func clipboardFocusSwitchBeforeAndAfterFinalFocus(_ sample: Int) throws {
        var checks = 0, reads = 0
        let result = try mockFile(configure: { driver, clipboard in
            driver.afterOpen = {
                clipboard.onEmptyCheck = {
                    if checks == 3 { reads += 1 }
                    guard sample == reads else { return }
                    driver.normalBody.applyBodyText("personal draft")
                    driver.appFocusedOverride = driver.normalBody
                }
            }
        }, checkStoreBeforeSend: { _ in checks += 1 }) { _ in }
        // The second sample follows the last AX call. No further focus proof is possible.
        #expect(result.opens == 1 && result.presses == (sample == 2 ? 1 : 0))
        #expect(result.driver.normalBody.bodyText == "personal draft")
    }

    @Test func chooserRefusesUnderlyingOpenWhenNestedSheetOwnsFocus() {
        let parents = ["nested-field": "nested", "nested": "open", "file-row": "open"]
        let roles = ["nested": "AXSheet", "open": "AXSheet"]
        var presses = 0
        for focus in ["nested-field", "file-row"] {
            if replyChooserFocusIsInSheet(focus, sheet: "open", role: { roles[$0] ?? "AXGroup" },
                                         parent: { parents[$0] }) {
                presses += 1
            }
            #expect(presses == (focus == "nested-field" ? 0 : 1))
        }
    }

    @Test(arguments: ["passive", "focused", "file-url", "other-outline", "file-role"])
    func chooserRequiresPositiveEvidenceForPassiveSidebarSelection(_ variant: String) {
        let roles = ["AXRow", "AXCell", "AXImage", variant == "file-role" ? "AXLink" : "AXStaticText"]
        #expect(replyChooserHasPassiveSidebarHighlight(role: "AXOutline",
            identifier: variant == "other-outline" ? "other" : "_NS:8", selectionRoles: roles,
            containsFileURL: variant == "file-url", containsFocus: variant == "focused") == (variant == "passive"))
    }

    @Test func chooserRejectsMalformedSelectionEvidence() throws {
        #expect(try decodeReplyChooserSelection([] as NSArray).isEmpty)
        #expect(try decodeReplyChooserSelection(nil, columnContainer: true).isEmpty)
        #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
            try decodeReplyChooserSelection(Array(repeating: AXUIElementCreateSystemWide(), count: 257) as NSArray)
        }
        var opens = 0
        #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
            if try decodeReplyChooserSelection(nil).isEmpty { opens += 1 }
        }
        #expect(opens == 0)
        #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
            try decodeReplyChooserSelection("unavailable" as NSString)
        }
        #expect(throws: AXFailure.replyAttachmentLayoutDrift) {
            try decodeReplyChooserSelection(["unavailable"] as NSArray)
        }
    }

    private func mockFile(
        retainEmptyAfterSend: Bool = false,
        filePressBudgetMS: UInt64 = 3_000,
        operationDeadline: Deadline? = nil,
        onSendStarted: @escaping () -> Void = {},
        identifyCopy: Bool = true,
        witness: ReplyThreadWitness? = nil,
        databasePath: String? = nil,
        dispatchCheck: ((Deadline) throws -> Void)? = nil,
        input: MessagesReplySendRequest? = nil,
        systemFocus: AXError = .success,
        keyResolver: FakePasteKeyResolver? = nil,
        configure: ((Driver, FakeMessagesClipboard) -> Void)? = nil,
        fullDatabaseCheck: (() throws -> Void)? = nil,
        confirmStore: @escaping (Deadline) throws -> Void = { _ in },
        checkStoreBeforeSend: @escaping (Deadline) throws -> Void = { _ in },
        beforePress: ((Driver) -> Void)? = nil,
        targetDeadline: ((Deadline) -> Void)? = nil,
        readinessNow: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        readinessPause: ((Driver, UInt64) -> Void)? = nil,
        afterPress: ((Driver) -> Void)? = nil,
        restored: @escaping () -> Bool = { true },
        mutateAfterChooserOpen: (Driver) -> Void) throws ->
        (outcome: MessagesReplyComposerAXOutcome, opens: Int, presses: Int, driver: Driver, clipboard: FakeMessagesClipboard) {
        let driver = FakeReplyDriver()
        let request = try input ?? sendRequest(witness: witness, attachmentDraft: attachmentDraftPayload().1)
        let clipboard = FakeMessagesClipboard()
        configure?(driver, clipboard)
        var opens = 0
        var presses = 0
        var staged = false
        let deadline = operationDeadline ?? fiveSec()
        let outcome = try withoutActuallyEscaping(mutateAfterChooserOpen) { mutate in
            defer { driver.sendMessage.onAction = nil }
            driver.sendMessage.onAction = { _ in
                presses += 1
                driver.replyBody.staticChildren = []
                if retainEmptyAfterSend {
                    driver.replyBody.applyBodyText("")
                } else {
                    driver.replyVisible = false
                    driver.extraWindowChildren = []
                }
                afterPress?(driver)
            }
            return try Composer(
                driver: driver, readinessNow: readinessNow,
                readinessPause: { readinessPause?(driver, $0) },
                chooseAttachment: { _, _, transcript, field, _, _, beforeOpen, recheckDraft in
                    #expect(field.sameIdentity(as: driver.replyBody))
                    #expect(transcript.sameIdentity(as: driver.replyTranscript))
                    driver.onChooser?()
                    try beforeOpen()
                    driver.duringChooserResolution?()
                    try pressReplyChooserOpen(
                        recheckDraft: recheckDraft, requireSheetFocus: driver.checkChooserFocus,
                        selectionMatches: driver.finalChooserSelection, confirmRow: driver.confirmChooserRow,
                        confirmButton: driver.currentOpen
                    ) { opens += 1 }
                    driver.replyBody.applyBodyText(driver.replyBody.bodyText + "\u{fffc}\n")
                    driver.mainTranscript.parentNode = driver.window
                    driver.replyBody.staticLinked = [driver.mainTranscript]
                    if identifyCopy, let attachment = request.attachmentDraft {
                        let file = Node(roleValue: "AXImage", identifierValue: "attachment")
                        file.windowOverride = driver.window
                        file.stringAttributes["AXURL"] = URL(fileURLWithPath: attachment.copyPath).absoluteString
                        driver.replyBody.staticChildren = [file]
                    }
                    mutate(driver)
                    if systemFocus != .success { try allowReplyFocusFallback(systemFocus, requireSystem: true) }
                    try requireRestoredReplyPanel(restored)
                    staged = true
                },
                confirmStore: confirmStore, checkStoreBeforeSend: checkStoreBeforeSend,
                actionStartDeadline: { $0.capped(millisecondsFromNow: filePressBudgetMS) },
                onSendStarted: onSendStarted,
                sendReturnKey: { _, _ in
                    Issue.record("File replies must not post Return")
                },
                clipboardFactory: { clipboard },
                pasteKeyResolver: keyResolver ?? FakePasteKeyResolver([]),
                sendPasteKey: { _, _, _ in
                    Issue.record("File replies must not post Paste")
                })

                .send(request, deadline: deadline, bindingCheck: { bound in
                    if let databasePath { try MessagesReplyWorkerTarget(databasePath: databasePath).validate(request, deadline: bound, checkingBindingOnly: true) }
                }, dispatchTargetCheck: { limit in
                    if staged {
                        staged = false
                        driver.afterOpen?()
                        beforePress?(driver)
                    }
                    if let dispatchCheck { try dispatchCheck(limit) }
                    else if let databasePath {
                        try MessagesReplyWorkerTarget(databasePath: databasePath).validate(request, deadline: limit, reservingReplySlot: true)
                    } else { try fullDatabaseCheck?() }
                }) { checkDeadline in
                    targetDeadline?(checkDeadline)
                    try fullDatabaseCheck?()
                    if let databasePath { try MessagesReplyWorkerTarget(databasePath: databasePath).validate(request, deadline: checkDeadline) }
                }
        }
        return (outcome, opens, presses, driver, clipboard)
    }

    @Test func attachmentDraftInspectPastesOneCommandVAndCancelsExactOwnedDraft() throws {
        let driver = FakeReplyDriver()
        let (payload, attachment) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let resolver = FakePasteKeyResolver([MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9),
                                             MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)])
        var pastePresses: [(pid_t, UInt16)] = []
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: resolver,
                                                            sendPasteKey: { pid, key, _ in
                                                                pastePresses.append((pid, key))
                                                                let node = FakeReplyNode(roleValue: "AXImage", identifierValue: "attachment")
                                                                node.stringAttributes["AXURL"] = URL(fileURLWithPath: attachment.copyPath).absoluteString
                                                                driver.replyBody.staticChildren = [node]
                                                                driver.replyBody.applyBodyText("\u{fffc}")
                                                            }).inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .ack(MessagesReplyComposerProbeDetail.attachmentDraftVerified))
        #expect(pastePresses.count == 1)
        #expect(pastePresses.first?.0 == driver.identity.pid)
        #expect(pastePresses.first?.1 == 9)
        #expect(driver.replyTranscript.performed == ["AXCancel"])
        #expect(clipboard.restoredSnapshots.map(\.items) == [clipboard.original.items])
    }

    @Test func attachmentDraftInspectRefusesWeakAttachmentIdentityWithoutCancel() throws {
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        let resolver = FakePasteKeyResolver([evidence, evidence])
        var pastePresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: resolver,
                                                            sendPasteKey: { _, _, _ in
                                                                pastePresses += 1
                                                                let node = FakeReplyNode(roleValue: "AXImage", identifierValue: "attachment")
                                                                node.stringAttributes["AXTitle"] = "apple-cli-test-source.txt"
                                                                driver.replyBody.staticChildren = [node]
                                                                driver.replyBody.applyBodyText("\u{fffc}")
                                                            }).inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-draft-unverified"))
        #expect(pastePresses == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
        #expect(clipboard.restoredSnapshots.map(\.items) == [clipboard.original.items])
    }

    @Test(arguments: [0, 1, 2])
    func attachmentDraftInspectRejectsLayoutOrClipboardOwnerChange(ownerChangeAt: Int) throws {
        let changeOwner = ownerChangeAt > 0
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let first = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64),
                                             keyboardType: 40, keyCode: 9)
        let resolver = FakePasteKeyResolver([first, first])
        var reads = 0, presses = 0
        resolver.onResolve = { reads += 1 }
        clipboard.beforeOwnedItemEnumeration = {
            if !changeOwner && reads == 2 { resolver.useChangedLayout = true }
        }
        if changeOwner {
            var checks = 0
            resolver.duringLayoutCheck = {
                checks += 1
                guard checks == ownerChangeAt else { return }
                clipboard.current = .init(changeCount: clipboard.changeCount + 1, items: [])
            }
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
            clipboardFactory: { clipboard }, pasteKeyResolver: resolver,
            sendPasteKey: { _, _, _ in presses += 1 }).inspect(request, deadline: fiveSec())
        #expect(resolver.useChangedLayout == !changeOwner && presses == 0)
        #expect(outcome == .refused(changeOwner ? "reply-attachment-clipboard-drift" : "reply-attachment-layout-drift"))
        #expect(driver.noPanelAction)
    }

    @Test func attachmentDraftInspectRefusesLayoutDriftBeforePaste() throws {
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let first = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        let second = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "b", count: 64), keyboardType: 40, keyCode: 9)
        var pastePresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([first, second]),
                                                            sendPasteKey: { _, _, _ in pastePresses += 1 })
            .inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-layout-drift"))
        #expect(pastePresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func attachmentDraftInspectRefusesClipboardDriftBeforePaste() throws {
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        clipboard.mutateAfterPublish = true
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var pastePresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence, evidence]),
                                                            sendPasteKey: { _, _, _ in pastePresses += 1 })
            .inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-clipboard-drift"))
        #expect(pastePresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }


    @Test func attachmentDraftInspectRestoresOwnedEmptyClipboardWhenPublishFails() throws {
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        clipboard.publishSucceeds = false
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var pastePresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence]),
                                                            sendPasteKey: { _, _, _ in pastePresses += 1 })
            .inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-clipboard-drift"))
        #expect(pastePresses == 0)
        #expect(clipboard.restoredSnapshots.map(\.items) == [clipboard.original.items])
    }


    @Test func attachmentDraftInspectRefusesLateClipboardDriftAfterUIProofWithZeroPaste() throws {
        let driver = FakeReplyDriver()
        let (payload, attachment) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var armed = false
        driver.replyBody.onBodyEvidenceRead = {
            guard !armed, clipboard.current.isExactFileURLPayload(URL(fileURLWithPath: attachment.copyPath)) else { return }
            armed = true
            clipboard.mutateOnNextRead = true
        }
        var pastePresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence, evidence]),
                                                            sendPasteKey: { _, _, _ in pastePresses += 1 })
            .inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-clipboard-drift"))
        #expect(pastePresses == 0)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func attachmentDraftInspectRefusesNonfileURLEvenWhenPathMatches() throws {
        let driver = FakeReplyDriver()
        let (payload, attachment) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var pastePresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence, evidence]),
                                                            sendPasteKey: { _, _, _ in
                                                                pastePresses += 1
                                                                let node = FakeReplyNode(roleValue: "AXImage", identifierValue: "attachment")
                                                                node.stringAttributes["AXURL"] = "https://example.com\(attachment.copyPath)"
                                                                driver.replyBody.staticChildren = [node]
                                                                driver.replyBody.applyBodyText("\u{fffc}")
                                                            }).inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-draft-unverified"))
        #expect(pastePresses == 1)
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func attachmentDraftCopyValidationRejectsStatDriftAndCleanupPreservesUnexpectedDirectoryContent() throws {
        let (_, drifted) = try attachmentDraftPayload()
        chmod(drifted.copyPath, 0o644)
        #expect(throws: Error.self) {
            _ = try validateReplyAttachmentDraftCopy(drifted, deadline: .millisecondsFromNow(5_000))
        }
        let (_, attachment) = try attachmentDraftPayload()
        let extra = URL(fileURLWithPath: attachment.directoryPath, isDirectory: true).appendingPathComponent("unexpected.txt")
        FileManager.default.createFile(atPath: extra.path, contents: Data("unexpected".utf8))
        #expect(throws: Error.self) {
            _ = try removeReplyAttachmentDraftCopyIfOwned(attachment, deadline: .millisecondsFromNow(5_000))
        }
        #expect(FileManager.default.fileExists(atPath: extra.path))
    }

    @Test func attachmentDraftClipboardSnapshotRefusesUnstableOrMissingRepresentations() throws {
        let clipboard = FakeMessagesClipboard()
        clipboard.mutateOnNextRead = true
        #expect(throws: Error.self) {
            _ = try clipboard.snapshot(deadline: .millisecondsFromNow(5_000))
        }
        let failing = FakeMessagesClipboard()
        failing.throwOnRead = true
        #expect(throws: Error.self) {
            _ = try failing.snapshot(deadline: .millisecondsFromNow(5_000))
        }
    }

    @Test func parentObservedActionRequiresFinalCopyProofAndCleansOnlyAfterVerifiedAck() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let (payload, attachment) = try attachmentDraftPayload()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        try Data("tampered".utf8).write(to: URL(fileURLWithPath: attachment.copyPath))
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.attachmentDraftVerified)
        #expect(throws: Error.self) {
            _ = try action.verify(resolved, response, context)
        }
        #expect(FileManager.default.fileExists(atPath: attachment.copyPath))
    }


    @Test func attachmentProbePrivateClassifierOnlyCompletesExactObservedAttachmentState() throws {
        let (payload, _) = try attachmentDraftPayload()
        let prepared = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let id = UUID()
        let removed = MessagesReplyAttachmentProbeCleanupEvidence(disposition: "removed", copyAbsent: true, directoryAbsent: true)
        let success = MessagesReplyAttachmentProbePrivateEntrypoint.classify(
            observed: .observedState(operationID: id, verification: MessagesReplyComposerProbeDetail.attachmentDraftVerified),
            prepared: prepared, payloadData: payload, cleanup: removed)
        #expect(success.exitCode == 0)
        #expect(success.result.outcome == "completed")
        #expect(success.result.category == "ack")
        #expect(success.result.detail == MessagesReplyComposerProbeDetail.attachmentDraftVerified)
        #expect(success.result.phase == "replyAttachmentDraftInspect")
        #expect(success.result.workerCommand == "messages.reply.inspect")
        #expect(success.result.observedState == "observedState")
        #expect(success.result.operationID == id)
        let failures: [WorkerObservedOutcome?] = [
            nil,
            .alreadyInDesiredState("verified"),
            .observedState(operationID: UUID(), verification: MessagesReplyComposerProbeDetail.verified),
            .spawnOrSetupFailedBeforeRequest("setup"),
            .requestNotSent("not-sent"),
            .childRefusedOrFailed("refused"),
            .cancelled,
            .verificationFailed,
            .timedOut,
            .protocolViolation("bad")
        ]
        for failure in failures {
            let classified = MessagesReplyAttachmentProbePrivateEntrypoint.classify(observed: failure, prepared: prepared,
                                                                                    payloadData: payload, cleanup: removed)
            #expect(classified.exitCode != 0)
            #expect(classified.result.outcome == "refused")
        }
    }

    @Test func attachmentDraftInspectRestoresOwnedEmptyClipboardWhenClearVerificationThrows() throws {
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        clipboard.throwOnReadAfterNextClear = true
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var pastePresses = 0
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence]),
                                                            sendPasteKey: { _, _, _ in pastePresses += 1 })
            .inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-clipboard-drift"))
        #expect(pastePresses == 0)
        #expect(clipboard.restoredSnapshots.map(\.items) == [clipboard.original.items])
    }

    @Test func attachmentDraftClipboardNilItemsRequireIndependentEmptyProof() throws {
        let clipboard = FakeMessagesClipboard()
        clipboard.returnNilItems = true
        #expect(throws: Error.self) {
            _ = try clipboard.snapshot(deadline: .millisecondsFromNow(5_000))
        }
        clipboard.emptyTypesWhenNilItems = true
        #expect(try clipboard.snapshot(deadline: .millisecondsFromNow(5_000)).items.isEmpty)
        let count = try clipboard.clearContentsReturningCount(expectedCount: clipboard.original.changeCount, deadline: .millisecondsFromNow(5_000))
        try clipboard.verifyEmpty(ownerCount: count, deadline: .millisecondsFromNow(5_000))
    }

    @Test func attachmentDraftInspectRestoresOwnedPayloadClipboardWhenPublishThrows() throws {
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        clipboard.publishThrows = true
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence]),
                                                            sendPasteKey: { _, _, _ in })
            .inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-attachment-clipboard-drift"))
        #expect(clipboard.restoredSnapshots.map(\.items) == [clipboard.original.items])
    }

    @Test func attachmentDraftInspectAcceptsTypedFileURLAttribute() throws {
        let driver = FakeReplyDriver()
        let (payload, attachment) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence, evidence]),
                                                            sendPasteKey: { _, _, _ in
                                                                let node = FakeReplyNode(roleValue: "AXImage", identifierValue: "attachment")
                                                                node.fileURLAttributes["AXURL"] = URL(fileURLWithPath: attachment.copyPath)
                                                                driver.replyBody.staticChildren = [node]
                                                                driver.replyBody.applyBodyText("\u{fffc}")
                                                            }).inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .ack(MessagesReplyComposerProbeDetail.attachmentDraftVerified))
        #expect(driver.replyTranscript.performed == ["AXCancel"])
    }

    @Test func attachmentDraftInspectRefusesModalDriftDuringAttachmentCancelProof() throws {
        let driver = FakeReplyDriver()
        let (payload, attachment) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let clipboard = FakeMessagesClipboard()
        let evidence = MessagesPasteKeyEvidence(inputSourceID: "source", layoutSHA256: "sha256:" + String(repeating: "a", count: 64), keyboardType: 40, keyCode: 9)
        var afterPaste = false
        driver.replyBody.onChildrenRead = {
            guard afterPaste else { return }
            driver.extraWindowChildren.append(FakeReplyNode(roleValue: "AXSheet", identifierValue: nil))
        }
        let outcome = try MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in },
                                                            clipboardFactory: { clipboard }, pasteKeyResolver: FakePasteKeyResolver([evidence, evidence]),
                                                            sendPasteKey: { _, _, _ in
                                                                afterPaste = true
                                                                let node = FakeReplyNode(roleValue: "AXImage", identifierValue: "attachment")
                                                                node.stringAttributes["AXURL"] = URL(fileURLWithPath: attachment.copyPath).absoluteString
                                                                driver.replyBody.staticChildren = [node]
                                                                driver.replyBody.applyBodyText("\u{fffc}")
                                                            }).inspect(request, deadline: .millisecondsFromNow(5_000))
        #expect(outcome == .refused("reply-composer-ownership-drift"))
        #expect(driver.replyTranscript.performed.isEmpty)
    }

    @Test func attachmentDraftEvidenceDecodeValidatesNestedStatAndPathBounds() throws {
        let (_, attachment) = try attachmentDraftPayload()
        let encoded = try JSONEncoder().encode(attachment)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["copy_size"] = 70_000
        let oversized = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: Error.self) {
            _ = try JSONDecoder().decode(MessagesReplyAttachmentDraftEvidence.self, from: oversized)
        }
        var nested = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var copyStat = try #require(nested["copy_stat"] as? [String: Any])
        copyStat["mode"] = 0o644
        nested["copy_stat"] = copyStat
        let badStat = try JSONSerialization.data(withJSONObject: nested)
        #expect(throws: Error.self) {
            _ = try JSONDecoder().decode(MessagesReplyAttachmentDraftEvidence.self, from: badStat)
        }
    }


    @Test func attachmentDraftPayloadCleansOwnedCopyWhenPreparedPayloadExceedsBound() throws {
        let sourceDir = try scratch.directory()
        let source = sourceDir.appendingPathComponent("apple-cli-test-source.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("apple-cli-test attachment".utf8))
        chmod(source.path, 0o600)
        var failingRoot: URL?
        for width in 1...120 {
            let handles = (0..<32).map { "fixture\($0)" + String(repeating: "x", count: width) + "@example.com" }
            guard let candidate = try? request(participantHandles: handles),
                  (try? candidate.workerPayloadData()) != nil else { continue }
            let attemptRoot = try scratch.directory()
            do {
                let payload = try MessagesReplyComposerProbeParent.payloadDataForAttachmentDraft(base: candidate, rawFilePath: source.path,
                                                                                                 scratchRoot: attemptRoot.path,
                                                                                                 repoRoot: FileManager.default.currentDirectoryPath,
                                                                                                 deadline: .millisecondsFromNow(5_000))
                let decoded = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
                if let attachment = decoded.attachmentDraft {
                    _ = try removeReplyAttachmentDraftCopyIfOwned(attachment, deadline: .millisecondsFromNow(5_000))
                }
            } catch {
                failingRoot = attemptRoot
                break
            }
        }
        let root = try #require(failingRoot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func attachmentDraftPreparationHonorsExpiredDeadlineBeforeCopy() throws {
        let sourceDir = try scratch.directory()
        let source = sourceDir.appendingPathComponent("apple-cli-test-source.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("apple-cli-test attachment".utf8))
        chmod(source.path, 0o600)
        let copyRoot = try scratch.directory()
        #expect(throws: Error.self) {
            _ = try MessagesReplyComposerProbeParent.payloadDataForAttachmentDraft(base: request(), rawFilePath: source.path,
                                                                                  scratchRoot: copyRoot.path,
                                                                                  repoRoot: FileManager.default.currentDirectoryPath,
                                                                                  deadline: .millisecondsFromNow(0))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: copyRoot.path).isEmpty)
    }

    @Test func attachmentDraftLiveCFURLConversionPreservesFileIdentity() throws {
        let url = URL(fileURLWithPath: "/tmp/apple-cli-test file.bin")
        #expect(try LiveAXElement.checkedFileURL(url as CFURL) == url)
        #expect(try LiveAXElement.checkedFileURL(url.absoluteString as CFString) == url)
        for raw in [URL(string: "https://example.com/file")! as CFURL,
                               "/tmp/apple-cli-test file.bin" as CFString,
                               NSNumber(value: 7),
                               ("file:///" + String(repeating: "a", count: 2048)) as CFString] as [CFTypeRef] {
            #expect(throws: Error.self) { _ = try LiveAXElement.checkedFileURL(raw) }
        }
    }

    @Test func attachmentDraftClipboardProviderBoundsAndMissingDataRefuse() throws {
        let type = NSPasteboard.PasteboardType.string
        func read(_ types: [[NSPasteboard.PasteboardType]]?, declared: [NSPasteboard.PasteboardType]? = nil,
                  bytes: Data? = Data([1])) throws -> [[MessagesClipboardRepresentation]] {
            try LiveMessagesClipboardBackend.readRepresentations(itemTypes: types, declaredTypes: declared,
                                                                   deadline: .millisecondsFromNow(5_000)) { _, _ in bytes }
        }
        #expect(try read(nil, declared: []).isEmpty)
        for declared in [nil, [type]] as [[NSPasteboard.PasteboardType]?] {
            #expect(throws: Error.self) { _ = try read(nil, declared: declared) }
        }
        #expect(throws: Error.self) { _ = try read([[type]], bytes: nil) }
        #expect(throws: Error.self) { _ = try read(Array(repeating: [type], count: 9)) }
        #expect(throws: Error.self) { _ = try read([Array(repeating: type, count: 33)]) }
        #expect(throws: Error.self) { _ = try read([[type]], bytes: Data(repeating: 0, count: 65_537)) }
        #expect(throws: Error.self) { _ = try read(Array(repeating: [type], count: 5), bytes: Data(repeating: 0, count: 65_536)) }
        #expect(try read(Array(repeating: [type], count: 4), bytes: Data(repeating: 0, count: 65_536)).count == 4)
        #expect(throws: Error.self) {
            _ = try LiveMessagesClipboardBackend.readRepresentations(itemTypes: [[type]], declaredTypes: nil,
                                                                      deadline: .millisecondsFromNow(5_000)) { _, _ in
                throw MessagesReplyComposerAXError.invalidPayload
            }
        }
    }

    @Test(arguments: ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                      "com.agilebits.onepassword", "de.petermaurer.TransientPasteboardType",
                      "com.typeit4me.clipping", "Pasteboard generator type"], [false, true])
    func protectedClipboardStopsFileSendBeforeReadingAnyRepresentation(_ marker: String, _ boardOnly: Bool) throws {
        var providerReads = 0
        let result = try mockFile(configure: { _, clipboard in
            clipboard.metadataIsEmpty = false
            clipboard.readOverride = { deadline in
                let type = NSPasteboard.PasteboardType(marker)
                let types: [[NSPasteboard.PasteboardType]] = boardOnly ? [[.string]] : [[.string], [.string, type]]
                return try LiveMessagesClipboardBackend.readRepresentations(itemTypes: types,
                    declaredTypes: boardOnly ? [.string, type] : nil, deadline: deadline) { _, _ in
                    providerReads += 1
                    return Data([1])
                }
            }
        }, mutateAfterChooserOpen: { _ in })
        #expect(providerReads == 0 && result.clipboard.publicationOptions.isEmpty)
        #expect(result.clipboard.restoredSnapshots.isEmpty && result.clipboard.current == result.clipboard.original)
        #expect(result.opens == 0 && result.presses == 0)
        if case .ack = result.outcome { Issue.record("A protected clipboard allowed a send acknowledgement") }
    }

    @Test func replyFieldRequiresMatchingCharacterCountForUnavailableValue() throws {
        var error = AXError.noValue
        let missing = try #require(AXValueCreate(.axError, &error))
        #expect(try LiveAXElement.checkedReplyFieldText(value: missing, count: NSNumber(value: 0)) == "")
        for count: AnyObject in [NSNumber(value: 1), missing, kCFBooleanFalse as AnyObject] {
            #expect(throws: MessagesAXNavigationError.unknownAXValue) {
                try LiveAXElement.checkedReplyFieldText(value: missing, count: count)
            }
        }
        #expect(try LiveAXElement.checkedReplyFieldText(value: "📎" as NSString, count: NSNumber(value: 2)) == "📎")
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedReplyFieldText(value: "📎" as NSString, count: NSNumber(value: 1))
        }
    }

    @Test(arguments: [false, true])
    func textReplyRefusesDifferentServiceOnOpenOrAfterInsertion(afterInsertion: Bool) throws {
        let driver = FakeReplyDriver()
        if afterInsertion {
            driver.replyBody.onSetValue = { value in
                driver.replyBody.bodyEvidence = .init(valueKind: .string(value.utf16.count),
                    characterCount: value.utf16.count, placeholder: "Text Message")
            }
        } else {
            driver.replyBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "RCS")
        }
        var returns = 0
        let outcome = try testAX(driver) { returns += 1 }.send(sendRequest(), deadline: fiveSec())
        #expect(returns == 0)
        guard case .refused = outcome else { Issue.record("An incompatible service must refuse Send"); return }
    }

    @Test(arguments: [false, true])
    func explicitTextMessageReplyFieldStopsSubmission(afterOpen: Bool) throws {
        let result = try mockFile(configure: { driver, _ in
            if !afterOpen {
                driver.replyBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "Text Message")
            }
        }) { driver in
            driver.replyBody.bodyEvidence = .init(valueKind: .attributedString(2), characterCount: 2, placeholder: "Text Message")
        }
        #expect(result.opens == (afterOpen ? 1 : 0) && result.presses == 0)
        if afterOpen { #expect(!result.driver.replyBody.bodyText.isEmpty) }
    }

    @Test(arguments: [false, true])
    func chooserDraftMarkerRejectsContradictoryObservedLengths(wrongCount: Bool) throws {
        let result = try mockFile { driver in
            driver.replyBody.bodyEvidence = .init(valueKind: .attributedString(wrongCount ? 2 : 4),
                                                  characterCount: wrongCount ? 4 : 2, placeholder: "Reply")
        }
        #expect(result.opens == 1 && result.presses == 0 && !result.driver.replyBody.bodyText.isEmpty)
        #expect(result.outcome == fileUnverified)
    }

    @Test(arguments: [false, true], [false, true])
    func fileReplyLeavesNonemptyClipboardUntouched(group: Bool, lateCopy: Bool) throws {
        let witness = try witnessPair()
        let privateItem = MessagesClipboardRepresentation(type: "public.data", data: Data("keep clipboard".utf8))
        let snapshot = MessagesClipboardSnapshot(changeCount: 1, items: [[privateItem]])
        var panelOpenWhenCopied: Bool?
        let result = try mockFile(witness: group ? witness : nil, configure: { driver, clipboard in
            if group { _ = addPanel(in: driver) }
            var checks = 0
            clipboard.onEmptyCheck = {
                checks += 1
                if checks == (lateCopy ? 2 : 1) {
                    panelOpenWhenCopied = driver.replyVisible
                    clipboard.current = snapshot
                }
            }
        }) { _ in }
        #expect(result.outcome == .refused("reply-attachment-clipboard-not-empty"))
        #expect(panelOpenWhenCopied == lateCopy)
        if !lateCopy { #expect(!result.driver.replyVisible) }
        #expect(result.clipboard.current == snapshot && result.clipboard.publicationOptions.isEmpty)
        #expect(result.clipboard.readCount == 0 && result.opens == 0 && result.presses == 0)
    }

    @Test(arguments: [false, true], [0, 1, 2])
    func fileChooserRefusesMovedTranscriptBeforeOpen(group: Bool, phase: Int) throws {
        let witness = try witnessPair()
        let result = try mockFile(witness: group ? witness : nil, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
            func move() { driver.replyTranscript.parentOverride = { driver.normalBody } }
            var reads = 0
            if phase > 0 { driver.confirmChooserRow = {
                reads += 1
                if reads == phase { move() }
                return true
            } }
            else { driver.onChooser = move }
        }) { _ in }
        #expect(result.clipboard.publicationOptions.isEmpty && result.opens == 0 && result.presses == 0)
        #expect(result.driver.replyBody.bodyText.isEmpty && result.clipboard.current.items.isEmpty)
    }

    @Test(arguments: [false, true])
    func chooserPreservesClipboardItemCopiedWhileSelectingFile(late: Bool) throws {
        let item = MessagesClipboardRepresentation(type: "public.data", data: Data("keep new owner".utf8))
        let replacement = MessagesClipboardSnapshot(changeCount: 99, items: [[item]])
        let result = try mockFile(configure: { driver, clipboard in
            if late { driver.confirmChooserRow = { clipboard.current = replacement; return true } }
            else { driver.onChooser = { clipboard.current = replacement } }
        }) { _ in }
        #expect(result.clipboard.readCount == 0 && result.clipboard.current == replacement)
        #expect(result.clipboard.publicationOptions.isEmpty && result.clipboard.restoredSnapshots.isEmpty)
        #expect(result.opens == 0 && result.presses == 0)
    }

    @Test(arguments: [false, true])
    func fileRefusesNonemptyEvidenceAfterFinalSnapshot(group: Bool) throws {
        let (_, request) = try groupCase(file: true)
        let input = group ? request : try sendRequest(attachmentDraft: request.attachmentDraft)
        var observed = false
        let result = try mockFile(input: input, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
            driver.confirmChooserRow = {
                driver.replyBody.onSnapshot = {
                    observed = true
                    driver.replyBody.bodyEvidence = .init(valueKind: .string(5), characterCount: 5, placeholder: "Reply")
                }
                return true
            }
        }) { _ in }
        #expect(observed && result.opens == 0 && result.presses == 0)
    }

    @Test(arguments: [1, 2, 3, 4, 5, 6, 7])
    func detachedActiveColumnDuringCoveredDraftCheckCannotOpen(_ phase: Int) throws {
        let original = MessagesReplyChooserFileRow(list: 1, row: 2, file: 3)
        var active = original, reads = 0
        let result = try mockFile(configure: { driver, _ in
            driver.currentOpen = {
                if phase == 7 { active = .init(list: 4, row: 5, file: 6) }
                return true
            }
            driver.checkChooserFocus = {
                if phase == 6 && reads == 5 { active = .init(list: 4, row: 5, file: 6) }
            }
            driver.finalChooserSelection = {
                reads += 1
                if reads == phase && phase < 6 {
                    driver.replyBody.onBodyEvidenceRead = { active = .init(list: 4, row: 5, file: 6) }
                }
                return original.stillSelected(activeRow: { active }, exactURL: { $0 == 3 }, selectedRows: { _ in [2] })
            }
            driver.confirmChooserRow = { true } // Detached objects still answer.
        }) { _ in }
        #expect(active != original && reads == min(phase + 1, 6))
        #expect(result.opens == 0 && result.presses == 0)
    }

    @Test(arguments: [false, true])
    func replacedOpenButtonStopsBeforePress(late: Bool) throws {
        var current = true, confirmed = false, vetoed = false
        let result = try mockFile(configure: { driver, _ in
            driver.currentOpen = {
                confirmed = true
                if late { driver.replyBody.onBodyEvidenceRead = { current = false } }
                else { current = false }
                return current
            }
            driver.finalChooserSelection = {
                // activeRow also verifies the original Open button.
                vetoed = !current
                return current
            }
        }) { _ in }
        #expect(confirmed && !current && vetoed == late)
        #expect(result.opens == 0 && result.presses == 0)
    }

    @Test func changedChooserRowAfterDraftCheckRefusesOpen() throws {
        var confirmed = false
        let result = try mockFile(configure: { driver, _ in
            driver.confirmChooserRow = { confirmed = true; return false }
        }) { _ in }
        #expect(confirmed && result.opens == 0 && result.presses == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func chooserLosingFocusDuringSelectionCheckNeverOpens(group: Bool, late: Bool) throws {
        let (_, request) = try groupCase(file: true)
        let payload = group ? request : try sendRequest(attachmentDraft: request.attachmentDraft)
        var selected = false, checks = 0
        let result = try mockFile(input: payload, configure: { driver, _ in
            if group { _ = addPanel(in: driver) }
            driver.finalChooserSelection = { selected = !late; return true }
            driver.currentOpen = {
                if late { driver.replyBody.onBodyEvidenceRead = { selected = true } }
                return true
            }
            driver.checkChooserFocus = {
                checks += 1
                if selected { throw AXFailure.replyAttachmentLayoutDrift }
            }
        }) { _ in }
        #expect(selected && checks == (late ? 3 : 2))
        #expect(result.opens == 0 && result.presses == 0)
    }

    @Test(arguments: [false, true], ["text", "attachment", "service"])
    func chooserRefusesChangedDraftDuringRowResolution(group: Bool, change: String) throws {
        let (_, request) = try groupCase(file: true)
        let payload = group ? request : try sendRequest(attachmentDraft: request.attachmentDraft)
        for phase in 0...7 {
            var changed = false, checks = 0
            let result = try mockFile(input: payload, configure: { driver, _ in
                if group { _ = addPanel(in: driver) }
                let changeDraft = { [weak driver] in
                    guard let body = driver?.replyBody else { return }
                    changed = true
                    switch change {
                    case "text": body.applyBodyText("other draft")
                    case "service": body.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "Text Message")
                    default: body.staticChildren = [Node(roleValue: "AXImage")]
                    }
                }
                if phase == 7 {
                    driver.currentOpen = { changeDraft(); return true }
                } else if phase == 6 {
                    driver.checkChooserFocus = {
                        checks += 1
                        if checks == 2 { changeDraft() }
                    }
                } else if phase == 3 || phase == 5 {
                    driver.confirmChooserRow = {
                        checks += 1
                        if checks == (phase == 3 ? 1 : 2) { changeDraft() }
                        return true
                    }
                } else if phase > 0 {
                    driver.finalChooserSelection = {
                        checks += 1
                        if checks == phase { changeDraft() }
                        return true
                    }
                } else {
                    driver.duringChooserResolution = changeDraft
                }
            }) { _ in }
            #expect(changed && result.opens == 0 && result.presses == 0)
            #expect(result.driver.noPanelAction)
            if change == "text" { #expect(result.driver.replyBody.bodyText == "other draft") }
            if change == "attachment" { #expect(result.driver.replyBody.staticChildren.count == 1) }
        }
    }

    @Test func emptyDraftAfterChooserOpenStopsSubmission() throws {
        let result = try mockFile { driver in
            driver.replyBody.staticChildren = []
            driver.replyBody.applyBodyText("")
        }
        #expect(result.opens == 1 && result.presses == 0)
        #expect(result.clipboard.current.items.isEmpty && result.clipboard.readCount == 0)
        #expect(result.driver.noPanelAction && result.driver.replyVisible)
        guard case .refused = result.outcome else { Issue.record("An empty draft after Open must stop Send"); return }
    }

    @Test(arguments: [false, true])
    func chooserIgnoresPasteCommandAvailability(pasteInitiallyAvailable: Bool) throws {
        let resolver = FakePasteKeyResolver([])
        resolver.pasteCommandMatches = pasteInitiallyAvailable
        resolver.onPasteCommandCheck = { _ in Issue.record("File chooser looked up the Paste command") }
        let result = try mockFile(keyResolver: resolver, configure: { driver, _ in
            driver.onChooser = { resolver.pasteCommandMatches = false }
        }) { _ in }
        #expect(result.opens == 1 && result.presses == 1)
        #expect(result.clipboard.publicationOptions.isEmpty && result.clipboard.current == result.clipboard.original)
    }

    @Test(arguments: [false, true])
    func uncapturedDeclaredClipboardTypeStopsFileReply(partiallyRepresented: Bool) throws {
        var providerReads = 0
        let result = try mockFile(configure: { _, clipboard in
            clipboard.metadataIsEmpty = false
            clipboard.readOverride = { deadline in
                let types: [[NSPasteboard.PasteboardType]] = partiallyRepresented ? [[.string]] : []
                let declared: [NSPasteboard.PasteboardType] = partiallyRepresented ? [.string, .png] : [.string]
                return try LiveMessagesClipboardBackend.readRepresentations(itemTypes: types,
                    declaredTypes: declared, deadline: deadline) { _, _ in
                    providerReads += 1
                    return Data([1])
                }
            }
        }) { _ in }
        #expect(providerReads == 0 && result.clipboard.publicationOptions.isEmpty)
        #expect(result.clipboard.current == result.clipboard.original && result.clipboard.restoredSnapshots.isEmpty)
        #expect(result.opens == 0 && result.presses == 0)
        guard case .refused = result.outcome else { Issue.record("Incomplete clipboard snapshot must refuse"); return }
    }

    @Test func retainedNativeFileItemDoesNotReadAReplacementOwnersProvider() throws {
        final class Provider: NSObject, NSPasteboardItemDataProvider {
            let bytes = Data("file:///tmp/new-owner-fixture".utf8)
            var calls = 0
            func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
                calls += 1
                item.setData(bytes, forType: type)
            }
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.prepareForNewContents(with: .currentHostOnly)
        let original = Data("file:///tmp/old-owner-fixture".utf8)
        #expect(board.setData(original, forType: .fileURL))
        let retained = try #require(board.pasteboardItems?.first)
        let claimed = board.changeCount
        let provider = Provider()
        let replacement = NSPasteboardItem()
        #expect(replacement.setDataProvider(provider, forTypes: [.fileURL]))
        board.prepareForNewContents(with: .currentHostOnly)
        #expect(board.writeObjects([replacement]) && board.changeCount != claimed)
        let calls = provider.calls
        let stale = retained.data(forType: .fileURL)
        #expect((stale == nil || stale == original) && provider.calls == calls)
        let current = try #require(board.pasteboardItems?.first)
        #expect(current.data(forType: .fileURL) == provider.bytes && provider.calls == calls + 1)
    }

    @Test func liveInspectionRefusesAttachmentBeforeNavigation() throws {
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let request = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        let automation = Composer(driver: driver,
            sendPasteKey: { _, _, _ in Issue.record("Unexpected Paste") })
        let outcome = try automation.inspect(request, deadline: fiveSec())
        #expect(outcome == .refused("reply-attachment-clipboard-drift"))
        #expect(driver.openCount == 0)
    }

    @Test func privatePasteboardRefusesBoardOnlyAliasesAndPreservesContents() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let backend = LiveMessagesClipboardBackend(pasteboard: board)
        let deadline = fiveSec()
        board.clearContents()
        #expect(try backend.isEmptyWithoutReadingContents(deadline: deadline))
        for (type, bytes) in [(NSPasteboard.PasteboardType.string, Data("synthetic plain text".utf8)),
                              (.fileURL, Data(URL(fileURLWithPath: "/tmp/synthetic file").absoluteString.utf8))] {
            board.prepareForNewContents(with: .currentHostOnly)
            #expect(board.setData(bytes, forType: type))
            let countBefore = board.changeCount
            #expect(try !backend.isEmptyWithoutReadingContents(deadline: deadline))
            #expect(board.changeCount == countBefore && board.data(forType: type) == bytes)
            let targetURL = URL(fileURLWithPath: "/tmp/synthetic file")
            #expect(try backend.ownedFileURLMatches(targetURL, changeCount: countBefore, deadline: deadline) == (type == .fileURL))
            #expect(try !backend.ownedFileURLMatches(targetURL, changeCount: countBefore - 1, deadline: deadline))
            let types = try #require(board.types)
            let original = types.map { board.data(forType: $0) }
            let captured = Set(board.pasteboardItems?.flatMap(\.types) ?? [])
            if !types.allSatisfy(captured.contains) {
                #expect(throws: AXFailure.replyAttachmentClipboardDrift) {
                    _ = try backend.readItems(deadline: deadline)
                }
                #expect(board.changeCount == countBefore)
                #expect(board.types == types && types.map { board.data(forType: $0) } == original)
            }
            let items = [[MessagesClipboardRepresentation(type: type.rawValue, data: bytes)]]
            let count = try backend.prepareForNewContents(with: .currentHostOnly, deadline: deadline)
            #expect(try backend.writeItems(items, ownerCount: count, deadline: deadline))
            #expect(board.types == types && types.map { board.data(forType: $0) } == original)
        }
    }

    @Test func inconsistentBoardAliasRefusesSnapshot() throws {
        let alias = NSPasteboard.PasteboardType("NSStringPboardType")
        var reads = 0
        #expect(throws: AXFailure.replyAttachmentClipboardDrift) {
            _ = try LiveMessagesClipboardBackend.readRepresentations(itemTypes: [[.string]],
                declaredTypes: [.string, alias], deadline: fiveSec()) { _, _ in
                    reads += 1
                    return Data("captured".utf8)
                }
        }
        #expect(reads == 0)
    }

    @Test func attachmentDraftRestorationAcceptsOwnedNonemptyClipboardWithoutWriteCountAdvance() throws {
        let clipboard = FakeMessagesClipboard(nonempty: true)
        try clipboard.restore(clipboard.original, ownerCount: clipboard.original.changeCount, deadline: .millisecondsFromNow(5_000))
        #expect(clipboard.current.items == clipboard.original.items)
        #expect(clipboard.current.changeCount == clipboard.original.changeCount + 1)
        #expect(clipboard.restoredSnapshots.count == 1)
    }

    @Test func anotherClipboardOwnerSurvivesClearPublishAndRestore() throws {
        let clipboard = FakeMessagesClipboard()
        let original = clipboard.original
        let replacement = MessagesClipboardSnapshot(changeCount: original.changeCount + 1,
            items: [[MessagesClipboardRepresentation(type: "public.utf8-plain-text", data: Data("another app".utf8))]])
        clipboard.current = replacement
        let deadline = WorkerDeadline.millisecondsFromNow(5_000)
        #expect(throws: MessagesReplyComposerAXError.replyAttachmentClipboardDrift) {
            _ = try clipboard.clearContentsReturningCount(expectedCount: original.changeCount, deadline: deadline)
        }
        #expect(clipboard.current == replacement)
        #expect(throws: MessagesReplyComposerAXError.replyAttachmentClipboardDrift) {
            _ = try clipboard.publishAndVerifyFileURL(URL(fileURLWithPath: "/tmp/apple-cli-test.bin"),
                                                      ownerCount: original.changeCount, deadline: deadline)
        }
        #expect(clipboard.current == replacement)
        #expect(throws: MessagesReplyComposerAXError.replyAttachmentClipboardDrift) {
            try clipboard.restore(original, ownerCount: original.changeCount, deadline: deadline)
        }
        #expect(clipboard.current == replacement)
    }

    @Test func attachmentDraftPublishRejectsExternalClipboardCountDrift() throws {
        let clipboard = FakeMessagesClipboard()
        let cleared = try clipboard.clearAndVerifyEmpty(deadline: .millisecondsFromNow(5_000))
        clipboard.mutateAfterPublish = true
        #expect(throws: Error.self) {
            _ = try clipboard.publishAndVerifyFileURL(URL(fileURLWithPath: "/tmp/apple-cli-test.bin"), ownerCount: cleared, deadline: .millisecondsFromNow(5_000))
        }
    }

    @Test func attachmentDraftRestorationRefusesPartialWriteCountAndContentFailures() throws {
        for failure in 0..<3 {
            let clipboard = FakeMessagesClipboard(nonempty: true)
            if failure == 0 { clipboard.writeSucceeds = false }
            if failure == 1 { clipboard.mutateAfterWrite = true }
            if failure == 2 { clipboard.externalChangeCountAfterWrite = true }
            #expect(throws: Error.self) { try clipboard.restore(clipboard.original, ownerCount: clipboard.original.changeCount, deadline: .millisecondsFromNow(5_000)) }
            #expect(clipboard.restoredSnapshots.count == 1)
            #expect(clipboard.current.changeCount > clipboard.original.changeCount)
        }
    }

    @Test func attachmentDraftExpiryBeforeClipboardOperationsDoesNotWrite() throws {
        let clipboard = FakeMessagesClipboard()
        let expired = WorkerDeadline.millisecondsFromNow(0)
        #expect(throws: Error.self) { _ = try clipboard.snapshot(deadline: expired) }
        #expect(throws: Error.self) { _ = try clipboard.clearContentsReturningCount(expectedCount: clipboard.original.changeCount, deadline: expired) }
        #expect(throws: Error.self) { _ = try clipboard.publishAndVerifyFileURL(URL(fileURLWithPath: "/tmp/apple-cli-test.bin"), ownerCount: 1, deadline: expired) }
        #expect(throws: Error.self) { try clipboard.restore(clipboard.original, ownerCount: clipboard.original.changeCount, deadline: expired) }
        #expect(clipboard.current == clipboard.original)
        #expect(clipboard.restoredSnapshots.isEmpty)
    }

    @Test func attachmentDraftCleanupDistinguishesNoHandoffFromUncertainOutcomes() throws {
        let cases: [(Bool, WorkerObservedOutcome?, Bool)] = [
            (false, nil, true), (true, .requestNotSent("refused"), true),
            (true, .spawnOrSetupFailedBeforeRequest("spawn"), true),
            (true, nil, false), (true, .cancelled, false), (true, .timedOut, false),
            (true, .verificationFailed, false), (true, .childRefusedOrFailed("child"), false),
            (true, .protocolViolation("binding"), false)
        ]
        for (started, outcome, shouldRemove) in cases {
            let (_, attachment) = try attachmentDraftPayload()
            try MessagesReplyAttachmentProbePrivateEntrypoint.cleanupBeforeHandoffIfProven(attachment, launchStarted: started,
                                                                                           outcome: outcome, deadline: .millisecondsFromNow(5_000))
            #expect(FileManager.default.fileExists(atPath: attachment.copyPath) == !shouldRemove)
            #expect(FileManager.default.fileExists(atPath: attachment.directoryPath) == !shouldRemove)
        }
    }

    @Test func attachmentDraftDecodeRefusesWrongTypesPathsHashesAndTimestamps() throws {
        let (_, attachment) = try attachmentDraftPayload()
        let original = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(attachment)) as? [String: Any])
        for (key, value) in [("copy_size", "1"), ("copy_size", true),
                                           ("copy_path", String(repeating: "x", count: 1025)),
                                           ("copy_path", "relative.bin"),
                                           ("copy_sha256", "sha256:" + String(repeating: "z", count: 64)),
                                           ("directory_stat", NSNull())] as [(String, Any)] {
            var malformed = original
            malformed[key] = value
            let data = try JSONSerialization.data(withJSONObject: malformed)
            #expect(throws: Error.self) { _ = try JSONDecoder().decode(MessagesReplyAttachmentDraftEvidence.self, from: data) }
        }
        var malformed = original
        var copyStat = try #require(malformed["copy_stat"] as? [String: Any])
        copyStat["mtime_nsec"] = 1_000_000_000
        malformed["copy_stat"] = copyStat
        let data = try JSONSerialization.data(withJSONObject: malformed)
        #expect(throws: Error.self) { _ = try JSONDecoder().decode(MessagesReplyAttachmentDraftEvidence.self, from: data) }
    }

    @Test func publishedNameMustStillIdentifyTheHashedFixture() throws {
        let original = try attachmentDraftPayload().1
        let other = try attachmentDraftPayload().1
        let originalDirectory = URL(fileURLWithPath: original.directoryPath, isDirectory: true)
        try validatePublishedReplyAttachmentName(directoryURL: originalDirectory,
                                                basename: original.copyBasename, evidence: original)
        #expect(throws: AXFailure.invalidPayload) {
            try validatePublishedReplyAttachmentName(directoryURL: URL(fileURLWithPath: other.directoryPath),
                                                    basename: other.copyBasename, evidence: original)
        }
        #expect(throws: AXFailure.invalidPayload) {
            try validatePublishedReplyAttachmentName(directoryURL: originalDirectory,
                                                    basename: "unrelated.txt", evidence: original)
        }
    }

    private func attachmentDraftPayload() throws -> (Data, MessagesReplyAttachmentDraftEvidence) {
        let sourceDir = try scratch.directory()
        let source = sourceDir.appendingPathComponent("apple-cli-test-source.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("apple-cli-test attachment".utf8))
        chmod(source.path, 0o600)
        let payload = try MessagesReplyComposerProbeParent.payloadDataForAttachmentDraft(base: request(), rawFilePath: source.path,
                                                                                        scratchRoot: try scratch.directory().path,
                                                                                        repoRoot: FileManager.default.currentDirectoryPath,
                                                                                        deadline: .millisecondsFromNow(5_000))
        let decoded = try JSONDecoder().decode(MessagesReplyComposerProbeRequest.self, from: payload)
        return (payload, try #require(decoded.attachmentDraft))
    }



    @Test func parentObservedActionVerifiesAttachmentDraftDetailAndFreshUI() throws {
        let fx = try dbFixture()
        let dbPath = fx.path
        let homePath = fx.homePath
        let driver = FakeReplyDriver()
        let (payload, _) = try attachmentDraftPayload()
        let action = try MessagesReplyComposerProbeParent.observedAction(
            stateRoot: try scratch.directory().path,
            payloadData: payload,
            deadline: .millisecondsFromNow(5_000),
            makeChatDB: { try ChatDB(path: dbPath, book: AddressBook(), copyToTemp: false, homeDirectoryForTilde: homePath) },
            automation: MessagesReplyComposerAXAutomation(driver: driver, readinessPause: { _ in })
        )
        let resolved = try action.resolve()
        let context = WorkerObservedContext(deadline: action.deadline, isCancelled: { false })
        #expect(try action.preflight(resolved, context) == .requiresMutation)
        let wrong = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.verified)
        #expect(try action.verify(resolved, wrong, context) == nil)
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: .ack, detail: MessagesReplyComposerProbeDetail.attachmentDraftVerified)
        #expect(try action.verify(resolved, response, context) == MessagesReplyComposerProbeDetail.attachmentDraftVerified)
    }

    @Test func requestRequiresFixedAppleCliTestPrefix() throws {
        #expect(throws: Error.self) {
            _ = try request(requiredBodyPrefix: "synthetic-test")
        }
    }

    @Test func bodyEvidenceRequiresExactIntegerCharacterCount() throws {
        #expect(MessagesAXBodyValueEvidence(valueKind: .noValue, characterCount: 0, placeholder: nil).provenEmpty)
        #expect(!MessagesAXBodyValueEvidence(valueKind: .noValue, characterCount: nil, placeholder: nil).provenEmpty)
        var double = 0.5
        let number = CFNumberCreate(nil, .doubleType, &double)!
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try LiveAXElement.checkedInteger(number, limit: 10)
        }
        var integer: Int64 = 0
        let integerNumber = CFNumberCreate(nil, .sInt64Type, &integer)!
        #expect(try LiveAXElement.checkedInteger(integerNumber, limit: 10) == 0)
    }
}

private struct MessagesReplyComposerProbeRequestFixture: Encodable {
    let chatGUID: String
    let messageGUID: String
    let nativePartIndex: Int
    let nativePartGUID: String?
    let phase: String
    let expectedChatRowID: Int64
    let expectedMessageRowID: Int64
    let expectedParticipantHandles: [String]
    let expectedIsFromMe: Bool
    let expectedBodySHA256: String
    let expectedBodyUTF8Length: Int
    let requiredBodyPrefix: String
    enum CodingKeys: String, CodingKey { case chatGUID = "chat_guid", messageGUID = "message_guid", nativePartIndex = "native_part_index", nativePartGUID = "native_part_guid", phase, expectedChatRowID = "expected_chat_rowid", expectedMessageRowID = "expected_message_rowid", expectedParticipantHandles = "expected_participant_handles", expectedIsFromMe = "expected_is_from_me", expectedBodySHA256 = "expected_body_sha256", expectedBodyUTF8Length = "expected_body_utf8_length", requiredBodyPrefix = "required_body_prefix" }
}

private struct MessagesReplyComposerProbeRequestFixtureWithoutPhase: Encodable {
    let chatGUID: String
    let messageGUID: String
    let nativePartIndex: Int
    let nativePartGUID: String?
    let expectedChatRowID: Int64
    let expectedMessageRowID: Int64
    let expectedParticipantHandles: [String]
    let expectedIsFromMe: Bool
    let expectedBodySHA256: String
    let expectedBodyUTF8Length: Int
    let requiredBodyPrefix: String
    enum CodingKeys: String, CodingKey { case chatGUID = "chat_guid", messageGUID = "message_guid", nativePartIndex = "native_part_index", nativePartGUID = "native_part_guid", expectedChatRowID = "expected_chat_rowid", expectedMessageRowID = "expected_message_rowid", expectedParticipantHandles = "expected_participant_handles", expectedIsFromMe = "expected_is_from_me", expectedBodySHA256 = "expected_body_sha256", expectedBodyUTF8Length = "expected_body_utf8_length", requiredBodyPrefix = "required_body_prefix" }
}

private let sendRequestText = "apple-cli-test reply"

private let replyNativePartKey = NSAttributedString.Key("__kIMMessagePartAttributeName")

private func replyNativeArchive(_ text: String, _ attributes: [(NSAttributedString.Key, Any, NSRange)] = []) -> Data {
    let value = NSMutableAttributedString(string: text)
    for (key, object, range) in attributes {
        value.addAttribute(key, value: object, range: range)
    }
    return NSArchiver.archivedData(withRootObject: value)
}

private func replyRange(_ text: String, _ needle: String) -> NSRange {
    let range = (text as NSString).range(of: needle)
    precondition(range.location != NSNotFound)
    return range
}

private func changeAttachmentAncestry(_ driver: FakeReplyDriver, kind: String) {
    let target = kind == "reply-parent" ? driver.replyTranscript : driver.replyBody
    if kind == "duplicate-child" {
        driver.replyWindowChildrenOverride = { [driver.replyTranscript, driver.replyBody, driver.replyBody] }
        return
    }
    let container = FakeReplyNode(roleValue: "AXGroup", staticChildren: [target])
    container.parentNode = driver.window
    target.windowOverride = driver.window
    if kind == "foreign-window" { target.windowOverride = FakeReplyNode(roleValue: "AXWindow") }
    if kind == "foreign-parent" { container.processIdentifierValue = 456 }
    if kind == "cycle" {
        target.parentOverride = { target }
        target.staticChildren = [target]
        return
    }
    var outer = container
    if kind == "depth" {
        for _ in 0..<16 {
            let parent = FakeReplyNode(roleValue: "AXGroup", staticChildren: [outer])
            outer.parentNode = parent
            outer = parent
        }
    }
    let rootContainer = outer
    rootContainer.parentNode = driver.window
    driver.replyWindowChildrenOverride = {
        kind == "reply-parent" ? [rootContainer, driver.replyBody] : [driver.replyTranscript, rootContainer]
    }
}

private final class FakeReplyDriver: MessagesReplyComposerAXDriving {
    var noPanelAction: Bool { replyTranscript.performed.isEmpty }
    var onChooser: (() -> Void)?
    var duringChooserResolution: (() -> Void)?
    var buildMismatch = 0
    func verifyChooserBuild(_ identity: MessagesAXProcessIdentity) throws {
        buildMismatch -= 1
        if buildMismatch == 0 { throw AXFailure.replyAttachmentChooserBuildUnverified }
    }
    var currentOpen: () -> Bool = { true }
    var checkChooserFocus: () throws -> Void = {}
    var finalChooserSelection: () -> Bool = { true }
    var confirmChooserRow: () throws -> Bool = { true }
    var afterOpen: (() -> Void)?
    var replacementCommand: Node?
    let sendMessage = Node(roleValue: "AXMenuItem", identifierValue: "send_message",
                                    enabledValue: true, actionNames: ["AXPress"])
    func replyMenuBar(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> any MessagesAXElement {
        let menu = Node(roleValue: "AXMenu", staticChildren: [replacementCommand ?? sendMessage])
        let edit = Node(roleValue: "AXMenuBarItem", identifierValue: "com.apple.menu.edit", staticChildren: [menu])
        return Node(roleValue: "AXMenuBar", staticChildren: [edit])
    }
    let root = FakeReplyNode(roleValue: "AXApplication")
    let window = FakeReplyNode(roleValue: "AXWindow")
    let mainTranscript = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView", descriptionValue: "Messages")
    var mainTranscriptOverride: FakeReplyNode?
    let message = FakeReplyNode(roleValue: "AXGroup", selectedValue: true, actionNames: ["Name:Reply\nTarget:0x0\nSelector:(null)"])
    let normalBody = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
    var normalBodyOverride: FakeReplyNode?
    let replyTranscript = FakeReplyNode(roleValue: "AXGroup", identifierValue: "TranscriptCollectionView", descriptionValue: "Reply transcript", actionNames: ["AXCancel"])
    var replyTranscriptOverride: FakeReplyNode?
    let replyBody = FakeReplyNode(roleValue: "AXTextField", identifierValue: "messageBodyField", enabledValue: true, focusedValue: true, settableValue: true)
    var replyBodyOverride: FakeReplyNode?
    var replyVisible = false
    var replyWindowChildrenOverride: (() -> [FakeReplyNode])?
    var extraWindowChildren: [FakeReplyNode] = []
    var trusted = true
    var lookupFailure: MessagesReactionAXError?
    var processAvailable = true
    var openCount = 0
    var onOpen: (() -> Void)?
    var focusedOverride: FakeReplyNode?
    var appFocusedOverride: FakeReplyNode?
    var appFocusAvailable = true
    var appFocusError: Error?
    var onAppFocusRead: (() -> Void)?
    var frontmostResults: [Bool] = []
    var frontmostError: Error?
    var focusedElementError: Error?
    var identity = MessagesAXProcessIdentity(pid: 123, bundleURL: URL(fileURLWithPath: "/System/Applications/Messages.app"), launchDate: Date(timeIntervalSince1970: 1))
    var canonicalRootOverride: FakeReplyNode?

    init() {
        root.dynamicChildren = { [weak self] in self.map { [$0.window] } ?? [] }
        window.dynamicChildren = { [weak self] in
            guard let self else { return [] }
            let normalBody = self.normalBodyOverride ?? self.normalBody
            let mainTranscript = self.mainTranscriptOverride ?? self.mainTranscript
            let replyTranscript = self.replyTranscriptOverride ?? self.replyTranscript
            let replyBody = self.replyBodyOverride ?? self.replyBody
            let base = self.replyVisible ? (self.replyWindowChildrenOverride?() ?? [replyTranscript, replyBody]) : [mainTranscript, normalBody]
            return base + self.extraWindowChildren
        }
        mainTranscript.staticChildren = [message]
        let selectedBubble = Node(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
        selectedBubble.bubbleText = "apple-cli-test target"
        message.staticChildren = [selectedBubble]
        let panelBubble = Node(roleValue: "AXTextArea", identifierValue: "CKBalloonTextView")
        panelBubble.bubbleText = selectedBubble.bubbleText
        replyTranscript.staticChildren = [panelBubble]
        message.onAction = { [weak self] name in
            guard MessagesReactionAXAutomation.matchesAction(name, title: "Reply") else { throw MessagesReplyComposerAXError.replyActionUnavailable }
            self?.replyVisible = true
        }
        replyTranscript.onAction = { [weak self] name in
            guard name == "AXCancel" else { throw MessagesReplyComposerAXError.replyComposerCleanupUnavailable }
            self?.replyVisible = false
        }
        normalBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "iMessage")
        replyBody.bodyEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: "Reply")
    }

    func checkAccessibilityTrusted(prompt: Bool) -> Bool { trusted }
    func openMessages(url: URL, deadline: WorkerDeadline) throws -> MessagesAXProcess {
        openCount += 1
        onOpen?()
        return process
    }
    func openMessages(url: URL, deadline: WorkerDeadline,
                      inspectExisting: (MessagesAXProcess) throws -> [any MessagesAXElement]) throws -> MessagesAXProcess {
        if let lookupFailure { throw lookupFailure }
        if processAvailable {
            let windows = try inspectExisting(process)
            try LiveMessagesReactionAXDriver.checkWindowsBeforeOpen(root: root, inspected: windows, deadline: deadline)
        }
        return try openMessages(url: url, deadline: deadline)
    }
    func canonicalMessagesProcess(deadline: WorkerDeadline) throws -> MessagesAXProcess {
        guard processAvailable else { throw MessagesReplyComposerAXError.axFailure }
        return process
    }
    func messagesProcessIsFrontmost(_ process: MessagesAXProcess, deadline: WorkerDeadline) throws -> Bool {
        if let frontmostError { throw frontmostError }
        if !frontmostResults.isEmpty { return frontmostResults.removeFirst() }
        return process.identity == identity
    }
    func focusedElement(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        if let focusedElementError { throw focusedElementError }
        return focusedOverride ?? (replyVisible ? replyBody : normalBody)
    }
    func loseAppFocusForOneRead() {
        onAppFocusRead = { [weak self] in
            self?.appFocusAvailable = false
            self?.onAppFocusRead = { [weak self] in
                self?.appFocusAvailable = true
                self?.onAppFocusRead = nil
            }
        }
    }
    func focusedElement(in process: MessagesAXProcess, deadline: WorkerDeadline) throws -> (any MessagesAXElement)? {
        if let appFocusError { throw appFocusError }
        onAppFocusRead?()
        guard appFocusAvailable else { return nil }
        return appFocusedOverride ?? (replyVisible ? replyBody : normalBody)
    }
    var replyTitles = ["Reply", "Reply…"]
    func replyActionTitles(deadline: WorkerDeadline) throws -> [String] { replyTitles }
    func normalComposePlaceholders(deadline: WorkerDeadline) throws -> [String] { ["iMessage", "Text Message"] }
    func iMessageComposePlaceholder(deadline: WorkerDeadline) throws -> String { "iMessage" }
    func replyTranscriptDescription(deadline: WorkerDeadline) throws -> String? { "Reply transcript" }
    private var process: MessagesAXProcess { MessagesAXProcess(identity: identity, root: canonicalRootOverride ?? root) }
}

private final class FakeReplyNode: MessagesAXElement, MessagesReplyFieldReading, MessagesDraftMarkerReading, MessagesReplyFileAliasReading {
    var embeddedAttachment: Node?
    func attachmentAtDraftMarker(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { embeddedAttachment }

    let roleValue: String
    var identifierValue: String?
    var subroleValue: String?
    var titleValue: String?
    var mainValue: Bool?
    var windowUnavailable = false
    var windowOverride: FakeReplyNode?
    var parentOverride: (() -> FakeReplyNode?)?
    let descriptionValue: String?
    var selectedValue: Bool?
    var selectedValues: [Bool?] = []
    var enabledValue: Bool?
    var focusedValue: Bool?
    var settableValue: Bool?
    var actionNames: [String]
    var performed: [String] = []
    var staticChildren: [FakeReplyNode]
    var dynamicChildren: (() -> [FakeReplyNode])?
    var bodyEvidence: MessagesAXBodyValueEvidence = .init(valueKind: .noValue, characterCount: 0, placeholder: nil)
    var bodyEvidenceSequence: [MessagesAXBodyValueEvidence] = []
    var bodyText: String = ""
    var onChildrenRead: (() throws -> Void)?
    var staticLinked: [FakeReplyNode] = []
    var onLinkedElementsRead: (() -> Void)?
    var linkedCountSequence: [MessagesAXRelationshipCount] = []
    var childCountOverride: MessagesAXRelationshipCount?
    var linkedCountOverride: MessagesAXRelationshipCount?
    var onActionsRead: (() -> Void)?
    var onSnapshot: (() -> Void)?
    var onBodyEvidenceRead: (() -> Void)?
    var onBodyEvidenceDeadline: ((WorkerDeadline) -> Void)?
    var onControlRead: (() -> Void)?
    var onAction: ((String) throws -> Void)?
    var onSetValue: ((String) throws -> Void)?
    weak var parentNode: FakeReplyNode?
    var processIdentifierValue: Int32? = 123

    init(roleValue: String, identifierValue: String? = nil, descriptionValue: String? = nil,
         selectedValue: Bool? = nil, enabledValue: Bool? = nil, focusedValue: Bool? = nil,
         settableValue: Bool? = nil, actionNames: [String] = [], staticChildren: [FakeReplyNode] = []) {
        self.roleValue = roleValue
        self.identifierValue = identifierValue
        self.descriptionValue = descriptionValue
        self.selectedValue = selectedValue
        self.enabledValue = enabledValue
        self.focusedValue = focusedValue
        self.settableValue = settableValue
        self.actionNames = actionNames
        self.staticChildren = staticChildren
    }

    func sameIdentity(as other: any MessagesAXElement) -> Bool { (other as? FakeReplyNode) === self }
    func role(deadline: WorkerDeadline) throws -> String { roleValue }
    func identifier(deadline: WorkerDeadline) throws -> String? { identifierValue }
    func axDescription(deadline: WorkerDeadline) throws -> String? { descriptionValue }
    var bubbleText: String?
    var onBubble: (() -> Void)?
    func axValue(deadline: WorkerDeadline) throws -> String? {
        onBubble?()
        return bubbleText
    }
    func candidateValueText(deadline: WorkerDeadline) throws -> String? { nil }
    func axTitle(deadline: WorkerDeadline) throws -> String? { titleValue }
    var stringAttributes: [String: String] = [:]
    var fileURLAttributes: [String: URL] = [:]
    var rawURLVisible = true
    var onFileAliasBatch: (() -> Void)?
    func replyFileAliases(deadline: WorkerDeadline) throws -> [String: String] {
        onFileAliasBatch?()
        var result = stringAttributes
        for (key, url) in fileURLAttributes where result[key] == nil && rawURLVisible {
            result[key] = url.absoluteString
        }
        return result
    }
    var onFilePathRead: (() -> Void)?
    func stringAttribute(named name: String, deadline: WorkerDeadline) throws -> String? {
        if name == "AXFilePath" { onFilePathRead?() }
        return stringAttributes[name] ?? (rawURLVisible ? fileURLAttributes[name]?.absoluteString : nil)
    }
    func fileURLAttribute(named name: String, deadline: WorkerDeadline) throws -> URL? {
        if let url = fileURLAttributes[name] { return try LiveAXElement.checkedFileURL(url as CFURL) }
        guard let value = stringAttributes[name], !value.isEmpty else { return nil }
        if value.hasPrefix("/") { return URL(fileURLWithPath: value).standardizedFileURL }
        guard let url = URL(string: value), url.isFileURL else { throw MessagesAXNavigationError.unknownAXValue }
        return url.standardizedFileURL
    }
    func subrole(deadline: WorkerDeadline) throws -> String? { subroleValue }
    func mainWindow(deadline: WorkerDeadline) throws -> Bool? { mainValue }
    func enabled(deadline: WorkerDeadline) throws -> Bool? {
        onControlRead?()
        return enabledValue
    }
    func selected(deadline: WorkerDeadline) throws -> Bool? {
        if !selectedValues.isEmpty { return selectedValues.removeFirst() }
        return selectedValue
    }
    func window(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { windowUnavailable ? nil : (windowOverride ?? rootWindow()) }
    func directWindows(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { try children(limit: limit, deadline: deadline) }
    func parent(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { parentOverride?() ?? parentNode }
    func processIdentifier(deadline: WorkerDeadline) throws -> Int32? { processIdentifierValue }
    func valueSettable(deadline: WorkerDeadline) throws -> Bool? {
        onControlRead?()
        return settableValue
    }
    func actions(deadline: WorkerDeadline) throws -> [String] {
        onActionsRead?()
        return actionNames
    }
    func children(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        try onChildrenRead?()
        let nodes = dynamicChildren?() ?? staticChildren
        for node in nodes { node.parentNode = self }
        guard nodes.count <= limit else { throw MessagesAXNavigationError.traversalLimit }
        return nodes
    }
    func relationshipCount(_ attribute: MessagesAXRelationshipAttribute, limit: Int,
                           deadline: WorkerDeadline) throws -> MessagesAXRelationshipCount {
        switch attribute {
        case .children:
            if let childCountOverride { return childCountOverride }
            let count = (dynamicChildren?() ?? staticChildren).count
            guard count <= limit else { throw MessagesAXNavigationError.traversalLimit }
            return .available(count)
        case .linkedElements:
            if !linkedCountSequence.isEmpty { return linkedCountSequence.removeFirst() }
            return try linkedCountOverride ?? .available(linkedElements(limit: limit, deadline: deadline).count)
        }
    }
    func childrenInNavigationOrder(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement]? { nil }
    func linkedElements(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        onLinkedElementsRead?()
        guard staticLinked.count <= limit else { throw MessagesAXNavigationError.traversalLimit }
        return staticLinked
    }
    func setValue(_ value: String, deadline: WorkerDeadline) throws {
        try beforeAction?(deadline)
        try onSetValue?(value)
        applyBodyText(value)
    }
    func applyBodyText(_ value: String) {
        bodyText = value
        bodyEvidence = .init(valueKind: value.isEmpty ? .noValue : .string(value.utf16.count),
                             characterCount: value.utf16.count, placeholder: bodyEvidence.placeholder)
    }
    func focused(deadline: WorkerDeadline) throws -> Bool? {
        onControlRead?()
        return focusedValue
    }
    func bodyValueEvidence(deadline: WorkerDeadline) throws -> MessagesAXBodyValueEvidence {
        let evidence = bodyEvidenceSequence.isEmpty ? bodyEvidence : bodyEvidenceSequence.removeFirst()
        onBodyEvidenceDeadline?(deadline)
        onBodyEvidenceRead?()
        return evidence
    }
    var onFieldRead: (() -> Void)?
    var transientFieldText: String?
    func replyFieldText(parent: any MessagesAXElement, window: any MessagesAXElement, linkedTranscript: (any MessagesAXElement)?,
                        deadline: WorkerDeadline) throws -> (text: String, placeholder: String?) {
        onSnapshot?()
        onFieldRead?()
        if let value = transientFieldText { transientFieldText = nil; return (value, bodyEvidence.placeholder) }
        guard focusedValue == true, let observedParent = try self.parent(deadline: deadline), observedParent.sameIdentity(as: parent),
              let observedWindow = try self.window(deadline: deadline), observedWindow.sameIdentity(as: window) else {
            throw AXFailure.replyComposerOwnershipDrift
        }
        guard (dynamicChildren?() ?? staticChildren).isEmpty else { throw AXFailure.replyComposerAttachmentEvidence }
        if let linkedTranscript {
            guard staticLinked.count == 1, staticLinked[0].sameIdentity(as: linkedTranscript) else {
                throw AXFailure.replyComposerAttachmentEvidence
            }
        } else if !staticLinked.isEmpty { throw AXFailure.replyComposerAttachmentEvidence }
        return (bodyText, bodyEvidence.placeholder)
    }
    func bodyTextSnapshot(deadline: WorkerDeadline) throws -> MessagesAXBodyTextSnapshot {
        onSnapshot?()
        return try MessagesAXBodyTextSnapshot(text: bodyText, characterCount: bodyText.utf16.count)
    }
    var beforeAction: ((WorkerDeadline) throws -> Void)?
    func performAction(named name: String, deadline: WorkerDeadline) throws {
        try beforeAction?(deadline)
        performed.append(name)
        try onAction?(name)
    }

    private func rootWindow() -> FakeReplyNode? {
        var node: FakeReplyNode? = self
        var visited: Set<ObjectIdentifier> = []
        while let current = node {
            guard visited.insert(ObjectIdentifier(current)).inserted else { return nil }
            if current.roleValue == "AXWindow" { return current }
            node = current.parentNode
        }
        return nil
    }
}

private final class FakeMessagesClipboard: MessagesClipboarding, MessagesClipboardBackend {
    let original: MessagesClipboardSnapshot
    var current: MessagesClipboardSnapshot
    var restoredSnapshots: [MessagesClipboardSnapshot] = []
    var untouched: Bool { restoredSnapshots.isEmpty && current.items == original.items }
    var mutateAfterPublish = false
    var publishSucceeds = true
    var publishThrows = false
    var mutateOnNextRead = false
    var throwOnRead = false
    var throwOnReadAfterNextClear = false
    private var throwOnReadAfterClearIsArmed = false
    var returnNilItems = false
    var emptyTypesWhenNilItems = false
    var writeSucceeds = true
    var mutateAfterWrite = false
    var externalChangeCountAfterWrite = false
    var readCount = 0
    var readOverride: ((WorkerDeadline) throws -> [[MessagesClipboardRepresentation]])?
    var minimumRemainingForRead: UInt64 = 0
    var onPublish: (() -> Void)?
    var onRestore: (() -> Void)?

    init(nonempty: Bool = false) {
        let items = nonempty ? [[MessagesClipboardRepresentation(type: "public.utf8-plain-text", data: Data("original".utf8))]] : []
        original = MessagesClipboardSnapshot(changeCount: 1, items: items)
        current = original
    }

    var onEmptyCheck: (() throws -> Void)?
    var metadataIsEmpty: Bool?
    func isEmptyWithoutReadingContents(deadline: WorkerDeadline) throws -> Bool {
        try checkMessagesAXDeadline(deadline)
        try onEmptyCheck?()
        if throwOnReadAfterClearIsArmed {
            throwOnReadAfterClearIsArmed = false
            throw AXFailure.replyAttachmentClipboardDrift
        }
        return metadataIsEmpty ?? current.items.isEmpty
    }

    var beforeOwnedItemEnumeration: (() -> Void)?
    func ownedFileURLMatches(_ url: URL, changeCount expected: Int, deadline: WorkerDeadline) throws -> Bool {
        beforeOwnedItemEnumeration?()
        guard changeCount == expected else { return false }
        let items = try readItems(deadline: deadline)
        return changeCount == expected && MessagesClipboardSnapshot(changeCount: expected, items: items).isExactFileURLPayload(url)
    }

    var backend: any MessagesClipboardBackend { self }
    var changeCount: Int { current.changeCount }

    func readItems(deadline: WorkerDeadline) throws -> [[MessagesClipboardRepresentation]] {
        guard deadline.remainingNanoseconds >= minimumRemainingForRead else { throw AXFailure.deadlineExpired }
        if let readOverride { return try readOverride(deadline) }
        if throwOnRead { throw MessagesReplyComposerAXError.invalidPayload }
        if returnNilItems {
            guard emptyTypesWhenNilItems else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
            readCount += 1
            return []
        }
        readCount += 1
        if throwOnReadAfterClearIsArmed {
            throwOnReadAfterClearIsArmed = false
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
        if mutateOnNextRead {
            mutateOnNextRead = false
            current = MessagesClipboardSnapshot(changeCount: current.changeCount + 1, items: current.items)
        }
        return current.items
    }

    var publicationOptions: [NSPasteboard.ContentsOptions] = []

    func prepareForNewContents(with options: NSPasteboard.ContentsOptions, deadline: WorkerDeadline) throws -> Int {
        let restoringEmpty = original.items.isEmpty && !publicationOptions.isEmpty
        publicationOptions.append(options)
        current = MessagesClipboardSnapshot(changeCount: current.changeCount + 1, items: [])
        if restoringEmpty {
            restoredSnapshots.append(current)
            onRestore?()
            if !writeSucceeds { throw AXFailure.replyAttachmentClipboardDrift }
        }
        if throwOnReadAfterNextClear {
            throwOnReadAfterNextClear = false
            throwOnReadAfterClearIsArmed = true
        }
        return current.changeCount
    }

    func publishFileURLData(_ data: Data, deadline: WorkerDeadline) throws -> Bool {
        onPublish?()
        let count = current.changeCount + (mutateAfterPublish ? 1 : 0)
        current = MessagesClipboardSnapshot(changeCount: count, items: [[MessagesClipboardRepresentation(type: NSPasteboard.PasteboardType.fileURL.rawValue, data: data)]])
        if publishThrows { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        return publishSucceeds
    }

    func writeItems(_ items: [[MessagesClipboardRepresentation]], ownerCount: Int, deadline: WorkerDeadline) throws -> Bool {
        guard current.changeCount == ownerCount else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        restoredSnapshots.append(MessagesClipboardSnapshot(changeCount: current.changeCount, items: items))
        let restored = mutateAfterWrite ? [[MessagesClipboardRepresentation(type: "public.utf8-plain-text", data: Data("drift".utf8))]] : items
        current = MessagesClipboardSnapshot(changeCount: current.changeCount + (externalChangeCountAfterWrite ? 1 : 0), items: restored)
        onRestore?()
        return writeSucceeds
    }
}


private final class FakePasteKeyResolver: MessagesPasteKeyResolving, @unchecked Sendable {
    var pasteCommandMatches = true
    var onPasteCommandCheck: ((Bool) -> Void)?
    func verifyPasteCommand(pid: pid_t, keyCode: UInt16, requireEnabled: Bool, deadline: WorkerDeadline) throws {
        onPasteCommandCheck?(requireEnabled)
        if !pasteCommandMatches { throw AXFailure.replyAttachmentLayoutDrift }
    }

    private var values: [MessagesPasteKeyEvidence]
    var useChangedLayout = false
    var onResolve: (() -> Void)?

    init(_ values: [MessagesPasteKeyEvidence]) { self.values = values }

    func matchesCurrentLayout(_ evidence: MessagesPasteKeyEvidence, deadline: WorkerDeadline) throws -> Bool {
        duringLayoutCheck?()
        return !useChangedLayout
    }
    var duringLayoutCheck: (() -> Void)?

    func resolvePasteKey(deadline: WorkerDeadline) throws -> MessagesPasteKeyEvidence {
        guard !values.isEmpty else { throw MessagesReplyComposerAXError.replyComposerEvidenceUnavailable }
        onResolve?()
        let value = values.removeFirst()
        if useChangedLayout {
            return MessagesPasteKeyEvidence(inputSourceID: "changed", layoutSHA256: value.layoutSHA256,
                                            keyboardType: value.keyboardType, keyCode: value.keyCode)
        }
        return value
    }
}


// AX-only fixtures operate on an in-memory UI. Database boundary cases supply the actual validator.
private extension Composer {
    func send(_ request: MessagesReplySendRequest, deadline: WorkerDeadline) throws -> MessagesReplyComposerAXOutcome {
        try send(request, deadline: deadline, checkTarget: { _ in })
    }

    func send(_ request: MessagesReplySendRequest, deadline: WorkerDeadline, bindingCheck: ((WorkerDeadline) throws -> Void)? = nil,
              dispatchTargetCheck: ((WorkerDeadline) throws -> Void)? = nil, validateTarget: () throws -> Void) throws -> MessagesReplyComposerAXOutcome {
        try send(request, deadline: deadline, bindingCheck: bindingCheck, dispatchTargetCheck: dispatchTargetCheck,
                 checkTarget: { _ in try validateTarget() })
    }
}

struct MessagesTypingAXTests {
    private func scene() -> Driver {
        let driver = Driver()
        driver.message.identifierValue = "Sticker"
        let panel = Node(roleValue: "AXGroup", staticChildren: [driver.mainTranscript, driver.normalBody])
        driver.window.dynamicChildren = { [panel] in [panel] }
        driver.normalBody.staticLinked = [driver.mainTranscript]
        return driver
    }

    @Test(arguments: ["clear", "text", "focus", "attachment", "bubble", "service", "window", "panel"])
    func typingRetainsOwnershipBeforeCleanup(change: String) throws {
        let driver = scene()
        let view = try MessagesTypingAX.capture(text: "apple-cli-test target", driver: driver, deadline: fiveSec()) { _, _, _ in true }
        var writes: [String] = []
        let session = MessagesTypingLifetime(stopped: { false }, check: { expected, deadline in
            try view.recheck(driver, deadline)
            try view.requireDraft(expected, driver: driver, deadline: deadline)
        }, write: { value, latestStart, deadline in
            writes.append(value)
            try view.field.setValue(value, latestStart: latestStart, deadline: deadline)
            guard !value.isEmpty else { return }
            switch change {
            case "text": driver.normalBody.applyBodyText("keep this draft")
            case "focus": driver.appFocusedOverride = driver.replyBody
            case "attachment": driver.normalBody.staticChildren = [attachmentNode()]
            case "bubble": driver.message.staticChildren.first?.bubbleText = "another conversation"
            case "service": driver.normalBody.bodyEvidence = .init(valueKind: .string(1), characterCount: 1, placeholder: "Text Message")
            case "window": driver.processAvailable = false
            case "panel": driver.window.dynamicChildren = { [driver] in [driver.mainTranscript, driver.replyBody] }
            default: break
            }
        }, now: { writes.isEmpty ? 0 : 1_000_000_000 })
        if change == "clear" {
            #expect(try session.run(seconds: 1, deadline: .millisecondsFromNow(15_000)) == .cleared)
            #expect(writes == [" ", ""])
        } else {
            #expect(throws: (any Error).self) { try session.run(seconds: 1, deadline: .millisecondsFromNow(15_000)) }
            #expect(writes == [" "])
            if change == "text" { #expect(driver.normalBody.bodyText == "keep this draft") }
        }
        #expect(driver.openCount == 0)
        #expect(driver.sendMessage.performed.isEmpty)
    }

    @Test(arguments: ["messageBodyField", "CKBalloonTextView"])
    func hiddenAnchorOrFieldRefusesTyping(identifier: String) {
        let driver = scene()
        #expect(throws: MessagesAXNavigationError.self) {
            try MessagesTypingAX.capture(text: "apple-cli-test target", driver: driver, deadline: fiveSec()) {
                node, _, deadline in try node.identifier(deadline: deadline) != identifier
            }
        }
        #expect(driver.normalBody.bodyText.isEmpty)
    }

    @Test func typingReplacementPrecedesHitTestTimeout() throws {
        let driver = scene()
        var timedOut = false
        let view = try MessagesTypingAX.capture(text: "apple-cli-test target", driver: driver, deadline: fiveSec()) { _, _, _ in
            if timedOut { throw MessagesAXNavigationError.axFailure }
            return true
        }
        let replacement = Node(roleValue: "AXTextField")
        replacement.identifierValue = "messageBodyField"
        let changed = Node(roleValue: "AXGroup", staticChildren: [driver.mainTranscript, replacement])
        driver.window.dynamicChildren = { [changed] in [changed] }
        timedOut = true
        #expect(throws: MessagesAXNavigationError.targetDrift) { try view.recheck(driver, fiveSec()) }
    }

    @Test func typingRefusesPriorDraftBeforeMutation() throws {
        let driver = scene()
        driver.normalBody.applyBodyText("private draft")
        let view = try MessagesTypingAX.capture(text: "apple-cli-test target", driver: driver, deadline: fiveSec()) { _, _, _ in true }
        #expect(throws: (any Error).self) { try view.requireDraft("", driver: driver, deadline: fiveSec()) }
        #expect(driver.normalBody.bodyText == "private draft")
    }
}
