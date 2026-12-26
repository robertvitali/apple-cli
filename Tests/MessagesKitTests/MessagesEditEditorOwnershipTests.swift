import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite struct MessagesEditEditorOwnershipTests {
    @Test(arguments: ["role", "identifier", "during-image-read"])
    func deferredPreviewRejectsChangedLink(_ fault: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let link = EditOwnershipNode(fault == "role" ? "AXLink" : "AXGroup", owner: fx.window)
        link.actionNames = ["Name:Edit"]
        link.settable = false
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        image.actionNames = []
        link.attach(image)
        var reads = 0
        var changed = false
        composer.onChildren = {
            reads += 1
            if reads == 2 { fx.target.attach(link) }
        }
        if fault == "during-image-read" {
            var imageReads = 0
            image.onRead = { attribute in
                guard attribute == "role" else { return }
                imageReads += 1
                if imageReads == 2 {
                    changed = true
                    link.roleName = "AXLink"
                }
            }
        } else {
            link.onChildren = {
                changed = true
                if fault == "role" { link.roleName = "AXGroup" }
                else { link.id = "messageBodyField" }
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(reads == 2 && changed && fx.opens == 0 && fx.target.writes == 0)
        #expect(fx.field.writes == 0 && fx.confirm.writes == 0 && fx.cancel.writes == 0 && image.writes == 0)
    }

    @Test(arguments: ["new", "new-detached", "detached", "stale-ancestry"])
    func deferredPreviewRequiresPhysicalTranscript(_ scenario: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let link = EditOwnershipNode("AXLink", owner: fx.window)
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        for node in [link, image] {
            node.settable = false
            node.actionNames = ["Name:Edit"]
            node.isSelected = false
        }
        link.attach(image)
        if !scenario.hasPrefix("new") { fx.target.attach(link) }
        var reads = 0
        composer.onChildren = {
            reads += 1
            guard reads == 4 else { return }
            if scenario.hasPrefix("new") { fx.target.attach(link) }
            if scenario != "new" { fx.panel.nodes = [] }
            if scenario == "detached" { fx.transcript.parentNode = nil }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
                validateTarget: {})
        }
        #expect(reads >= 4 && fx.opens == 0 && fx.target.writes == 0 && fx.field.writes == 0)
        #expect(fx.confirm.writes == 0 && fx.cancel.writes == 0 && composer.writes == 0 && image.writes == 0)
    }


    @Test(arguments: ["group", "button", "hidden-role", "unlinked", "navigation"])
    func classifiedPreviewCannotFallBackToOrdinaryAttachment(_ change: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let link = EditOwnershipNode("AXLink", owner: fx.window)
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        for node in [link, image] {
            node.settable = false
            node.actionNames = ["Name:Edit"]
        }
        link.attach(image)
        fx.target.attach(link)
        func drift() {
            link.nodes = []
            image.settable = true
            if change == "button" { image.roleName = "AXButton"; image.id = "Attachment" }
            if change == "hidden-role" { image.roleName = "AXGroup" }
            fx.target.attach(image)
        }
        if change == "navigation" {
            image.isSelected = false
            link.isSelected = false
            fx.onOpen = { drift() }
            #expect(throws: MessagesAXNavigationError.targetDrift) {
                try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                    expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
                    validateTarget: {})
            }
            #expect(fx.opens == 1 && image.settable == true && image.writes == 0)
            #expect(fx.target.writes == 0 && fx.field.writes == 0 && fx.confirm.writes == 0 && fx.cancel.writes == 0)
            return
        }
        let checker = try fx.checker
        var reads = 0
        if change == "unlinked" {
            try checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
            composer.links = []
            drift()
        } else {
            composer.onChildren = {
                reads += 1
                if reads == 2 { drift() }
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(image.settable == true && fx.opens == 0 && image.writes == 0 && composer.writes == 0)
    }


    @Test func freshLinkMembershipCannotEraseThePanelEdge() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        let link = EditOwnershipNode("AXLink", owner: fx.window)
        let area = EditOwnershipNode("AXTextArea", owner: fx.window)
        for item in [link, area] {
            item.settable = false
            item.actionNames = ["Name:Edit"]
            item.isSelected = false
        }
        fx.target.attach(link)
        link.attach(area)
        var injected = false
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
                validateTarget: {
                    guard !injected else { return }
                    injected = true
                    fx.panel.nodes.append(area)
                    link.onChildren = {
                        link.onChildren = nil
                        link.nodes = []
                        fx.panel.nodes.removeAll { $0 === area }
                    }
                })
        }
        #expect(injected && fx.opens == 0 && fx.target.writes == 0)
        #expect(fx.field.writes == 0 && fx.confirm.writes == 0 && fx.cancel.writes == 0)
    }

    @Test func retainedFileButtonUnderLinkStillRequiresMessageAction() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let link = EditOwnershipNode("AXLink", owner: fx.window)
        let button = EditOwnershipNode("AXButton", owner: fx.window)
        button.id = "Attachment"
        link.actionNames = ["Name:Edit"]
        link.attach(button)
        fx.target.attach(link)
        try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        var reads = 0
        composer.onChildren = {
            reads += 1
            guard reads == 2 else { return }
            button.roleName = "AXImage"
            button.onRead = { attr in
                if attr == "identifier" { button.roleName = "AXButton" }
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(reads >= 2)
        composer.onChildren = nil
        button.onRead = nil
        link.actionNames = []
        button.actionNames = []
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(fx.opens == 0 && composer.writes == 0 && link.writes == 0 && button.writes == 0)
    }


    @Test(arguments: ["valid", "writable", "unknown", "foreign-window", "foreign-process",
                      "missing-action", "wrong-link", "missing-parent", "composer-link", "composer-child",
                      "image-draft", "draft-text", "duplicate-transcript", "replaced-after-confirm",
                      "extra-parent", "extra-link-parent", "extra-transcript-parent", "lost-transcript-parent",
                      "temporary-edge", "writable-at-open", "writable-after-replace", "lost-action",
                      "missing-image-state", "writable-unlinked", "named-unlinked", "two-links", "writable-after-confirm"])
    func historicalLinkPreviewMustBeReadOnlyAndOwned(_ scenario: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let bubble = EditOwnershipNode("AXGroup", owner: fx.window)
        let link = EditOwnershipNode("AXLink", owner: fx.window)
        let area = EditOwnershipNode("AXTextArea", text: "Preview", owner: fx.window)
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        fx.transcript.attach(bubble)
        bubble.attach(link)
        link.attach(area)
        link.attach(image)
        for node in [bubble, link, area, image] {
            node.isSelected = false
            node.settable = false
            node.links = [composer]
        }
        for node in [link, area, image] { node.actionNames = ["Name:Edit"] }
        switch scenario {
        case "writable": area.settable = true
        case "unknown": area.settable = nil
        case "foreign-window": link.owner = fx.root
        case "foreign-process": bubble.pid += 1
        case "missing-action": link.actionNames = []
        case "wrong-link": link.roleName = "AXGroup"
        case "missing-parent": area.parentNode = nil
        case "composer-link": composer.links.append(area)
        case "composer-child": composer.nodes.append(link)
        case "image-draft": composer.attach(EditOwnershipNode("AXImage", owner: fx.window))
        case "draft-text": composer.text = "existing draft"
        case "extra-parent": fx.panel.nodes.append(area)
        case "extra-link-parent": fx.panel.nodes.append(link)
        case "extra-transcript-parent": fx.window.nodes.append(fx.transcript)
        case "lost-transcript-parent": fx.transcript.parentNode = nil
        case "temporary-edge":
            composer.nodes.append(area)
            area.onRead = { if $0 == "role" { composer.nodes = [] } }
        case "writable-at-open": fx.target.onPerform = { _ in fx.showEditor(); image.settable = true }
        case "writable-after-replace":
            fx.field.onSetValue = { fx.confirm.isEnabled = true; image.settable = true }
        case "lost-action": fx.target.onPerform = { _ in fx.showEditor(); image.actionNames = [] }
        case "missing-image-state": fx.target.onPerform = { _ in fx.showEditor(); image.settable = nil }
        case "writable-unlinked", "named-unlinked":
            composer.links = []
            fx.target.onPerform = { _ in
                fx.showEditor()
                area.settable = true
                if scenario == "named-unlinked" { area.id = "unclassified" }
            }
        case "two-links":
            let second = EditOwnershipNode("AXLink", owner: fx.window)
            second.isSelected = false
            second.settable = false
            second.actionNames = ["Name:Edit"]
            bubble.attach(second)
            area.onRead = { attr in
                guard attr == "role" else { return }
                area.onRead = nil
                link.nodes.removeAll { $0 === area }
                second.attach(area)
                second.onChildren = {
                    second.onChildren = nil
                    second.nodes = []
                    link.attach(area)
                }
            }
        case "writable-after-confirm":
            fx.confirm.onPerform = { _ in fx.hideEditor(); image.settable = true }
        case "duplicate-transcript":
            let other = EditOwnershipNode("AXCollection", owner: fx.window)
            other.id = "TranscriptCollectionView"
            fx.window.attach(other)
        case "replaced-after-confirm":
            fx.confirm.onPerform = { _ in fx.hideEditor(); area.settable = true }
        default: break
        }
        func run() throws {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
                validateTarget: {})
        }
        if scenario == "valid" { try run() }
        else { #expect(throws: (any Error).self) { try run() } }
        let confirmed = ["valid", "replaced-after-confirm", "writable-after-confirm"].contains(scenario)
        let replaced = confirmed || scenario == "writable-after-replace"
        let opened = replaced || ["writable-at-open", "lost-action", "missing-image-state", "writable-unlinked", "named-unlinked"].contains(scenario)
        #expect(fx.opens == (opened ? 1 : 0) && fx.target.writes == fx.opens)
        #expect(fx.field.writes == (replaced ? 1 : 0) && fx.confirm.writes == (confirmed ? 1 : 0))
        #expect(fx.cancel.writes == 0)
        #expect(composer.writes == 0 && area.writes == 0 && image.writes == 0 && link.writes == 0)
    }


    @Test(arguments: [false, true])
    func duplicateTranscriptRetainsScanDiagnostic(_ rescan: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        let other = EditOwnershipNode("AXCollection", owner: fx.window)
        other.id = "TranscriptCollectionView"
        fx.confirm.onPerform = { _ in
            if rescan {
                fx.field.onChildren = {
                    guard diagnostic.stage == .completionScan else { return }
                    fx.hideEditor()
                    fx.field.parentNode = nil
                }
            } else { fx.hideEditor() }
            fx.window.onRead = { attribute in
                guard attribute == "children", diagnostic.stage == (rescan ? .completionRescan : .completionScan) else { return }
                fx.window.onRead = nil
                fx.window.attach(other)
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage == (rescan ? .completionRescanPredicate : .completionScanPredicate))
        #expect(fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test func draftImageDisappearingDuringWindowScanStopsNavigation() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        let wrapper = EditOwnershipNode("AXGroup", owner: fx.window)
        composer.attach(wrapper)
        wrapper.attach(image)
        image.onRead = { if $0 == "role" { wrapper.nodes = [] } }
        #expect(throws: (any Error).self) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "changed", deadline: .millisecondsFromNow(5000),
                validateTarget: {})
        }
        #expect(wrapper.nodes.isEmpty)
        #expect(fx.opens == 0 && fx.target.writes == 0 && fx.field.writes == 0 && fx.confirm.writes == 0)
    }

    @Test(arguments: [false, true], ["linked-image", "detached-panel", "detached-transcript", "moved-transcript"])
    func anchorRecaptureRetainsPhysicalAndLinkedEvidence(_ rescan: Bool, _ fault: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        let other = EditOwnershipNode("AXGroup", owner: fx.window)
        fx.window.attach(other)
        var injected = false
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diagnostic, at: .completionAnchor) {
            if fault == "linked-image" {
                let image = EditOwnershipNode("AXImage", owner: fx.window)
                var reads = 0
                composer.onChildren = {
                    reads += 1
                    // The nested check has already seen an empty field. Only
                    // the enclosing window traversal will observe this link.
                    guard reads == 2 else { return }
                    composer.onChildren = nil
                    composer.links = [image]
                }
                image.onRead = { attribute in
                    if attribute == "role" {
                        injected = true
                        composer.links = []
                    }
                }
            } else {
                var reads = 0
                fx.transcript.onChildren = {
                    reads += 1
                    guard reads == 3 else { return }
                    injected = true
                    if fault == "detached-panel" {
                        fx.window.nodes.removeAll { $0 === fx.panel }
                        composer.links = [fx.panel]
                    } else {
                        fx.panel.nodes = []
                        if fault == "moved-transcript" { other.attach(fx.transcript) }
                        else { composer.links = [fx.transcript] }
                    }
                }
            }
        }
        #expect(throws: (any Error).self) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(injected)
        #expect(diagnostic.completionEvidence?.wire == (rescan ? "1|n|0|i70r00" : "1|n|0|i00"))
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }


    @Test(arguments: [false, true], ["missing", "competing"])
    func finalTranscriptReadRequiresAnchorAndNoCompetitor(_ rescan: Bool, _ fault: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var reads = 0
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diagnostic, at: .completionAnchor) {
            fx.transcript.onRead = { attr in
                guard attr == "children" else { return }
                reads += 1
                if reads == 4 {
                    if fault == "missing" { fx.transcript.nodes = [] }
                    else { fx.transcript.attach(EditOwnershipNode("AXGroup", owner: fx.window)) }
                }
            }
        }
        #expect(throws: (any Error).self) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(reads >= 4)
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: ["linked-only", "messageBodyField", "CKBalloonTextView"])
    func completionRefusesContradictionsBeforePause(_ fault: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        fx.confirm.onPerform = { _ in
            if fault == "linked-only" {
                fx.hideEditor()
                composer.links = [fx.cancel]
            } else {
                fx.field.id = fault
            }
        }
        var action = try fx.action
        var pauses = 0
        action.pause = { _ in pauses += 1; composer.links = []; fx.hideEditor() }
        #expect(throws: (any Error).self) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(pauses == 0)
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: ["window", "process", "image-process"])
    func transcriptImageRequiresLocalOwnership(_ fault: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let parent = EditOwnershipNode("AXGroup", owner: fx.window)
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        parent.actionNames = ["Name:Edit"]
        parent.attach(image)
        fx.transcript.attach(parent)
        if fault == "window" { parent.owner = fx.root }
        if fault == "process" { parent.pid += 1 }
        if fault == "image-process" { image.pid += 1 }
        #expect(throws: (any Error).self) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(fx.target.writes == 0 && image.writes == 0)
    }


    @Test(arguments: [false, true], [false, true])
    func nonretainedBalloonRequiresExactIdentifier(_ genuine: Bool, _ afterConfirmation: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let area = EditOwnershipNode("AXTextArea", text: "unrelated text", owner: fx.window)
        area.id = genuine ? "CKBalloonTextView" : "C\u{212A}BalloonTextView"
        area.isSelected = false
        let diagnostic = MessagesEditDiagnostic()
        func check() throws {
            if afterConfirmation {
                fx.confirm.onPerform = { _ in
                    fx.hideEditor()
                    // Exercise the control-scan diagnostic specifically. Pending
                    // anchor observations have their own disappearing-editor cases.
                    fx.window.onChildren = {
                        guard diagnostic.stage == .completionScan else { return }
                        fx.window.onChildren = nil
                        fx.target.attach(area)
                    }
                }
                try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                    deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
            } else {
                fx.target.attach(area)
                try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
            }
        }
        if genuine { try check() }
        else { #expect(throws: MessagesAXNavigationError.targetDrift) { try check() } }
        if afterConfirmation {
            #expect(diagnostic.completionEvidence?.wire == (genuine ? "1|i|0|i00" : "1|n|0|i01"))
        }
        #expect(area.text == "unrelated text" && area.writes == 0 && fx.cancel.writes == 0)
        let expectedWrites = afterConfirmation ? 1 : 0
        #expect(fx.confirm.writes == expectedWrites && fx.field.writes == expectedWrites && fx.target.writes == expectedWrites)
    }

    @Test(arguments: [false, true])
    func preNavigationWithoutTranscriptStillChecksDraftAttachments(_ hasAttachment: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        fx.panel.nodes = []
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.panel.attach(composer)
        if hasAttachment { composer.attach(EditOwnershipNode("AXImage", owner: fx.window)) }
        func check() throws {
            try fx.checker.requireInactive(process: fx.process, window: fx.window, deadline: .millisecondsFromNow(5000))
        }
        if hasAttachment { #expect(throws: MessagesAXNavigationError.targetDrift) { try check() } }
        else { try check() }
        #expect(composer.writes == 0 && fx.target.writes == 0)
    }

    @Test(arguments: ["transcript", "message", "multiple-links"])
    func transcriptLinksCannotHideAttachmentEvidence(_ path: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        composer.links = [fx.transcript]
        let attachment = EditOwnershipNode("AXImage", owner: fx.window)
        let source = path == "transcript" ? fx.transcript : fx.target
        if path == "multiple-links" {
            let relay = EditOwnershipNode("AXGroup", owner: fx.window)
            relay.links = [attachment]
            source.links = [relay]
        } else {
            source.links = [attachment]
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(composer.writes == 0 && attachment.writes == 0 && fx.target.writes == 0)
    }

    @Test(arguments: ["second-path", "contradictory-parent", "composer-in-transcript"])
    func transcriptChildOwnershipCannotMaskDraftEvidence(_ path: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        composer.links = [fx.transcript]
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        fx.target.attach(image)
        switch path {
        case "second-path":
            let relay = EditOwnershipNode("AXGroup", owner: fx.window)
            let second = EditOwnershipNode("AXGroup", owner: fx.window)
            relay.links = [second]
            second.links = [image]
            composer.links.append(relay)
        case "contradictory-parent":
            image.parentNode = composer
        default:
            let nested = EditOwnershipNode("AXTextField", owner: fx.window)
            nested.id = "messageBodyField"
            fx.target.attach(nested)
            nested.attach(image)
            fx.target.nodes.removeAll { $0 === image }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(composer.writes == 0 && image.writes == 0 && fx.target.writes == 0)
    }

    @Test(arguments: [false, true], ["parent", "label"])
    func detachedControlCannotHideContradictorySibling(_ detachedFirst: Bool, _ contradiction: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            let retained = detachedFirst ? [fx.confirm, fx.cancel] : [fx.cancel, fx.confirm]
            fx.panel.nodes = [fx.transcript] + retained
            fx.confirm.parentNode = nil
            if contradiction == "parent" { fx.cancel.parentNode = fx.group }
            else { fx.cancel.label = "unexpected" }
            retained.last?.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                fx.hideEditor()
            }
        }
        var action = try fx.action
        var pauses = 0
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage == .completionButtonIdentity)
        #expect(diagnostic.completionEvidence?.wire == "1|n|0|i60")
        #expect(pauses == 0)
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test func retainedCancelThroughLastObservationCannotCompleteEdit() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in fx.panel.nodes = [fx.transcript, fx.cancel] }
        var action = try fx.action
        var pauses = 0
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(pauses == 15)
        #expect(diagnostic.completionEvidence?.wire == "1|n|0|" + String(repeating: "i40", count: 16))
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: ["image", "attachment", "file"])
    func linkedTranscriptNeedsIndependentMessageEvidence(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let anonymous = EditOwnershipNode("AXGroup", owner: fx.window)
        let item = EditOwnershipNode(kind == "image" ? "AXImage" : "AXButton", owner: fx.window)
        if kind != "image" { item.id = kind == "file" ? "FileTransfer" : "Attachment" }
        anonymous.attach(item)
        fx.transcript.attach(anonymous)
        #expect(throws: (any Error).self) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(composer.writes == 0 && fx.target.writes == 0 && item.writes == 0)
    }

    @Test func emptyComposerTranscriptLinkDoesNotTreatSentImagesAsDraft() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        composer.links = [fx.transcript]
        fx.target.attach(EditOwnershipNode("AXImage", owner: fx.window))
        try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        #expect(composer.writes == 0)
        #expect(fx.target.writes == 0)
    }

    @Test(arguments: ["child", "linked"])
    func transcriptLinkDoesNotHideActualDraftAttachment(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        composer.links = [fx.transcript]
        let attachment = EditOwnershipNode("AXImage", owner: fx.window)
        if kind == "child" { composer.attach(attachment) }
        else { composer.links.append(attachment) }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(composer.writes == 0)
        #expect(attachment.writes == 0)
    }

    @Test(arguments: ["missing", "duplicate", "child-edge", "link-only"])
    func transcriptExclusionRequiresUniqueLinkedIdentity(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        composer.links = [fx.transcript]
        switch kind {
        case "missing": fx.transcript.id = "UnknownTranscript"
        case "link-only": fx.panel.nodes.removeAll { $0 === fx.transcript }
        case "duplicate":
            let duplicate = EditOwnershipNode("AXGroup", owner: fx.window)
            duplicate.id = "TranscriptCollectionView"
            fx.window.attach(duplicate)
        default:
            composer.nodes.append(fx.transcript)
            fx.target.attach(EditOwnershipNode("AXImage", owner: fx.window))
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(composer.writes == 0)
        #expect(fx.target.writes == 0)
    }

    @Test(arguments: ["pre-navigation", "substituted-transcript"])
    func transcriptExclusionRequiresRetainedRoute(_ scenario: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        if scenario == "pre-navigation" {
            composer.links = [fx.transcript]
            fx.target.attach(EditOwnershipNode("AXImage", owner: fx.window))
            #expect(throws: MessagesAXNavigationError.targetDrift) {
                try fx.checker.requireInactive(process: fx.process, window: fx.window, deadline: .millisecondsFromNow(5000))
            }
        } else {
            let substitute = EditOwnershipNode("AXCollection", owner: fx.window)
            substitute.id = "TranscriptCollectionView"
            fx.panel.nodes.removeAll { $0 === fx.transcript }
            fx.panel.attach(substitute)
            composer.links = [substitute]
            #expect(throws: MessagesAXNavigationError.targetDrift) {
                try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
            }
        }
        #expect(composer.writes == 0 && fx.target.writes == 0)
    }

    @Test(arguments: ["AXUnknown", "AXGroup"])
    func unexpectedComposerRoleRefusesBeforeOpeningEdit(_ role: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode(role, owner: fx.window)
        composer.id = "messageBodyField"
        composer.attach(EditOwnershipNode("AXImage", owner: fx.window))
        fx.panel.attach(composer)
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(fx.target.writes == 0 && fx.field.writes == 0 && fx.confirm.writes == 0 && fx.cancel.writes == 0)
    }

    @Test func inactiveDraftCheckUsesOneWindowChildScan() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        var windowReads = 0
        var transcriptReads = 0
        fx.window.onChildren = { windowReads += 1 }
        fx.transcript.onChildren = { transcriptReads += 1 }
        try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        #expect(windowReads == 1)
        // The first read identifies the transcript in the window. The fresh
        // composer scan inspects that transcript's children and outgoing links.
        #expect(transcriptReads == 2)
        #expect(composer.writes == 0)
    }

    @Test(arguments: ["transcript-missing", "transcript-foreign", "composer-missing", "composer-foreign"])
    func draftAttachmentScanPreservesWindowIdentity(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let missing = kind.hasSuffix("missing")
        if kind.hasPrefix("transcript") {
            fx.transcript.owner = missing ? nil : fx.root
        } else {
            composer.owner = missing ? nil : fx.root
            composer.attach(EditOwnershipNode("AXImage", owner: fx.window))
        }
        do {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
            Issue.record("Expected the missing or foreign window to be refused")
        } catch let error as MessagesAXNavigationError {
            #expect(missing)
            #expect(error == .unknownAXValue)
        } catch let error as MessagesAXRouteDrift {
            #expect(!missing)
            #expect(error.reason == .windowMismatch)
        }
        #expect(composer.writes == 0)
        #expect(fx.target.writes == 0)
    }

    @Test(arguments: [false, true])
    func completedEditIgnoresSentImageThroughComposerTranscriptLink(_ closing: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let sentImage = EditOwnershipNode("AXImage", owner: fx.window)
        sentImage.isSelected = false
        fx.target.attach(sentImage)
        let diagnostic = MessagesEditDiagnostic()
        var action = try fx.action
        var pauses = 0
        if closing { fx.confirm.onPerform = { _ in } }
        action.pause = { _ in pauses += 1; fx.hideEditor() }
        try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        #expect(diagnostic.completionEvidence?.wire == (closing ? "1|i|0|i70i00" : "1|i|0|i00"))
        #expect(pauses == (closing ? 1 : 0))
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
        #expect(composer.writes == 0)
        #expect(sentImage.writes == 0)
    }

    @Test func deferredAttachmentReadFailureKeepsCompletionPredicateStage() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let linked = EditOwnershipNode("AXGroup", owner: fx.window)
        composer.links.append(linked)
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            fx.hideEditor()
            linked.onRead = { read in
                if read == "role", diagnostic.stage == .completionScan {
                    throw MessagesAXNavigationError.axFailure
                }
            }
        }
        #expect(throws: MessagesAXNavigationError.axFailure) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage == .completionScanPredicate)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test func exactOwnedEditorCanBeRetainedAndRevalidated() throws {
        let fx = EditOwnershipFixture()
        let token = try fx.capture()
        try fx.checker.revalidate(token, route: fx.route, expectedText: "original", deadline: .millisecondsFromNow(5000))
        #expect(fx.field.writes == 0)
        #expect(fx.confirm.writes == 0)
    }

    @Test func windowWithoutAncestorWindowSupportsEditorTransition() throws {
        let fx = EditOwnershipFixture()
        fx.window.owner = nil
        fx.prepareAction()
        try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {})
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["window-process", "descendant-window", "foreign-descendant-window"])
    func windowTerminalDoesNotRelaxDescendantIdentity(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.window.owner = nil
        switch kind {
        case "window-process": fx.window.pid = 999
        case "descendant-window": fx.panel.owner = nil
        default: fx.panel.owner = fx.root
        }
        #expect(throws: (any Error).self) { try fx.capture() }
        #expect(fx.target.writes == 0)
        #expect(fx.field.writes == 0)
        #expect(fx.confirm.writes == 0)
    }

    @Test(arguments: ["transcript", "composer", "unrelated", "duplicate", "wrong-text", "wrong-process"])
    func refusesUnownedOrAmbiguousEditor(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        switch kind {
        case "transcript": fx.field.roleName = "AXTextArea"; fx.field.id = "CKBalloonTextView"
        case "composer": fx.field.id = "messageBodyField"
        case "unrelated": fx.panel.nodes.removeAll { $0 === fx.confirm }; fx.window.attach(fx.confirm)
        case "duplicate": fx.group.attach(EditOwnershipNode("AXTextField", text: "original", owner: fx.window))
        case "wrong-text": fx.field.text = "another message"
        default: fx.field.pid = 999
        }
        #expect(throws: (any Error).self) { try fx.capture() }
        #expect(fx.field.writes == 0)
    }

    @Test func replacingFieldAfterCaptureInvalidatesToken() throws {
        let fx = EditOwnershipFixture()
        let token = try fx.capture()
        fx.group.nodes.removeAll { $0 === fx.field }
        fx.group.attach(EditOwnershipNode("AXTextField", text: "original", owner: fx.window))
        #expect(throws: (any Error).self) {
            try fx.checker.revalidate(token, route: fx.route, expectedText: "original", deadline: .millisecondsFromNow(5000))
        }
    }

    @Test func preflightPreservesExistingEditorAndComposerDraft() throws {
        let fx = EditOwnershipFixture()
        #expect(throws: (any Error).self) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        fx.hideEditor()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        composer.text = "user draft"
        #expect(throws: (any Error).self) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(composer.writes == 0)
        #expect(fx.cancel.writes == 0)
    }

    @Test func emptySearchFieldIsAllowedButSearchTextIsPreserved() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let search = EditOwnershipNode("AXTextField", owner: fx.window)
        search.subroleName = "AXSearchField"
        fx.window.attach(search)
        try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        search.text = "synthetic search"
        #expect(throws: (any Error).self) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
        #expect(search.writes == 0)
    }

    @Test func cancelControlAloneIsNotAnActiveEditor() throws {
        let fx = EditOwnershipFixture()
        fx.hideEditor(); fx.panel.attach(fx.cancel)
        try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        fx.panel.attach(EditOwnershipNode("AXTextField", owner: fx.window))
        #expect(throws: (any Error).self) {
            try fx.checker.requireInactive(route: fx.route, deadline: .millisecondsFromNow(5000))
        }
    }


    @Test func confirmationReadinessWaitsWithoutRepeatingReplacement() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        fx.field.onSetValue = {}
        var polls = 0
        var action = try fx.action
        action.pause = { _ in polls += 1; fx.confirm.isEnabled = true }
        try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {})
        #expect(polls == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
    }

    @Test(arguments: ["container", "transcript", "panel", "confirm", "cancel", "enabled-before-replacement", "foreign-window"])
    func editorPhaseDriftStopsBeforeReplacement(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        fx.target.onPerform = { _ in
            fx.showEditor()
            switch kind {
            case "container": fx.transcript.nodes = []
            case "transcript": fx.panel.nodes.removeAll { $0 === fx.transcript }
            case "panel": fx.window.nodes = []
            case "confirm": fx.panel.attach(EditOwnershipNode("AXButton", label: "Send edit", owner: fx.window))
            case "cancel": fx.panel.attach(EditOwnershipNode("AXButton", label: "Cancel edit", owner: fx.window))
            case "enabled-before-replacement": fx.confirm.isEnabled = true
            default: fx.field.owner = fx.root
            }
        }
        #expect(throws: (any Error).self) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 0)
        #expect(fx.confirm.writes == 0)
        #expect(fx.cancel.writes == 0)
    }

    @Test func oversizedOriginalStopsBeforeOpeningEditor() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        #expect(throws: (any Error).self) {
            try fx.action.perform(route: fx.route, expectedText: String(repeating: "a", count: 4097),
                replacement: "replacement", deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(fx.target.writes == 0)
        #expect(fx.field.writes == 0)
        #expect(fx.confirm.writes == 0)
    }

    @Test func actionAssignsAndCommitsExactlyOnce() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        var checks = 0
        try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: { checks += 1 })
        #expect(checks == 3)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: [1, 2, 3])
    func competingSelectionStopsNextMutation(_ boundary: Int) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let competitor = EditOwnershipNode("AXGroup", owner: fx.window)
        competitor.actionNames = ["Name:Edit"]
        var checks = 0
        #expect(throws: MessagesAXNavigationError.ambiguousSelectedMessage) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {
                    checks += 1
                    if checks == boundary { fx.transcript.attach(competitor) }
                })
        }
        #expect(fx.target.writes == (boundary > 1 ? 1 : 0))
        #expect(fx.field.writes == (boundary > 2 ? 1 : 0))
        #expect(fx.confirm.writes == 0)
        #expect(competitor.writes == 0)
    }

    @Test(arguments: [2, 3], [false, true])
    func nestedCompetingSelectionStopsNextMutation(_ boundary: Int, _ removeOriginal: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let container = EditOwnershipNode("AXGroup", owner: fx.window)
        container.isSelected = false
        fx.transcript.nodes = []
        fx.transcript.attach(container)
        container.attach(fx.target)
        let competitor = EditOwnershipNode("AXGroup", owner: fx.window)
        competitor.actionNames = ["Name:Edit"]
        fx.target.onPerform = { _ in
            fx.showEditor()
            if removeOriginal { container.nodes.removeAll { $0 === fx.target } }
        }
        var checks = 0, polls = 0
        var action = try fx.action
        action.pause = { _ in polls += 1 }
        #expect(throws: MessagesAXNavigationError.ambiguousSelectedMessage) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {
                    checks += 1
                    if checks == boundary { container.attach(competitor) }
                })
        }
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == (boundary == 3 ? 1 : 0))
        #expect(fx.confirm.writes == 0)
        #expect(fx.cancel.writes == 0)
        #expect(competitor.writes == 0)
        #expect(polls == 0)
    }

    @Test(arguments: ["cleared", "removed", "retained"])
    func nestedOriginalSelectionTransitionRemainsSupported(_ transition: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let container = EditOwnershipNode("AXGroup", owner: fx.window)
        container.isSelected = false
        fx.transcript.nodes = []
        fx.transcript.attach(container)
        container.attach(fx.target)
        fx.target.onPerform = { _ in
            fx.showEditor()
            if transition == "removed" { container.nodes.removeAll { $0 === fx.target } }
            if transition == "retained" { fx.target.isSelected = true }
        }
        try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {})
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: [2, 3])
    func unknownNestedSelectionStopsNextMutation(_ boundary: Int) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let container = EditOwnershipNode("AXGroup", owner: fx.window)
        container.isSelected = false
        fx.transcript.nodes = []
        fx.transcript.attach(container)
        container.attach(fx.target)
        let competitor = EditOwnershipNode("AXGroup", owner: fx.window)
        competitor.actionNames = ["Name:Edit"]
        competitor.isSelected = false
        container.attach(competitor)
        var checks = 0, polls = 0
        var action = try fx.action
        action.pause = { _ in polls += 1 }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {
                    checks += 1
                    if checks == boundary { competitor.isSelected = nil }
                })
        }
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == (boundary == 3 ? 1 : 0))
        #expect(fx.confirm.writes == 0)
        #expect(fx.cancel.writes == 0)
        #expect(competitor.writes == 0)
        #expect(polls == 0)
    }

    @Test func inertNestedNodeMayOmitSelectionEvidence() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let inert = EditOwnershipNode("AXStaticText", owner: fx.window)
        inert.isSelected = nil
        inert.actionNames = []
        fx.target.attach(inert)
        try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {})
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(inert.writes == 0)
    }

    @Test func retainedEditorWithoutEditActionRemainsEligible() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        fx.target.onPerform = { _ in
            fx.target.actionNames = []
            fx.showEditor()
        }
        try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {})
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
    }

    @Test(arguments: ["appearance", "disappearance"])
    func explicitReadinessWaitsWithoutRepeatingActions(_ phase: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        if phase == "appearance" { fx.target.onPerform = { _ in } }
        else { fx.confirm.onPerform = { _ in } }
        var polls = 0
        var action = try fx.action
        action.pause = { _ in
            polls += 1
            if phase == "appearance" { fx.showEditor() }
            else { fx.hideEditor() }
        }
        try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {})
        #expect(polls == 1)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
    }

    @Test func transientEditorReplacementStopsWithoutPollingPastDrift() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let substitute = EditOwnershipNode("AXTextField", text: "replacement", owner: fx.window)
        fx.field.onSetValue = {
            fx.group.nodes.removeAll { $0 === fx.field }
            fx.group.attach(substitute)
        }
        var polls = 0
        var action = try fx.action
        action.pause = { _ in
            polls += 1
            fx.group.nodes.removeAll { $0 === substitute }
            fx.group.attach(fx.field)
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(polls == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 0)
    }

    @Test func expiryBeforeCommitNeverPressesOrCancels() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        var checks = 0
        #expect(throws: MessagesAXNavigationError.deadlineExpired) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {
                    checks += 1
                    if checks == 3 { throw MessagesAXNavigationError.deadlineExpired }
                })
        }
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 0)
        #expect(fx.cancel.writes == 0)
    }

    @Test func uncertainCommitIsNotRetried() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        fx.confirm.onPerform = { _ in throw MessagesAXNavigationError.axFailure }
        #expect(throws: MessagesAXNavigationError.axFailure) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test func oversizedOriginalStopsBeforeNavigation() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        #expect(throws: (any Error).self) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: String(repeating: "é", count: 2049), replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(fx.opens == 0)
        #expect(fx.target.writes == 0)
        #expect(fx.field.writes == 0)
        #expect(fx.confirm.writes == 0)
    }

    @Test func automationNavigatesOnceAfterPreflightThenCommits() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        var validations = 0
        try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
            expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
            validateTarget: { validations += 1 })
        #expect(fx.opens == 1)
        #expect(validations == 4)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
    }

    @Test(arguments: ["child-image", "linked-image", "nested-attachment", "filetransfer"])
    func attachmentOnlyDraftPreventsNavigation(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        let attachment = EditOwnershipNode(kind.contains("image") ? "AXImage" : "AXGroup", owner: fx.window)
        attachment.id = kind == "filetransfer" ? "FileTransfer" : "Attachment"
        if kind == "linked-image" {
            composer.links = [attachment]
        } else if kind == "nested-attachment" {
            let group = EditOwnershipNode("AXGroup", owner: fx.window)
            composer.attach(group); group.attach(attachment)
        } else {
            composer.attach(attachment)
        }
        #expect(throws: (any Error).self) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
                validateTarget: {})
        }
        #expect(fx.opens == 0)
        #expect(fx.target.writes == 0)
        #expect(fx.field.writes == 0)
        #expect(fx.confirm.writes == 0)
        #expect(composer.writes == 0)
        #expect(attachment.writes == 0)
    }

    @Test func automationPreservesDraftBeforeNavigation() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", text: "synthetic draft", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        #expect(throws: (any Error).self) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
                validateTarget: {})
        }
        #expect(fx.opens == 0)
        #expect(composer.text == "synthetic draft")
        #expect(composer.writes == 0)
        #expect(fx.target.writes == 0)
    }

    @Test func automationRechecksBaselineBeforeNavigation() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "replacement", deadline: .millisecondsFromNow(5000),
                validateTarget: { throw MessagesAXNavigationError.targetDrift })
        }
        #expect(fx.opens == 0)
        #expect(fx.target.writes == 0)
    }

    @Test(arguments: ["completion-wait", "completion-anchor", "completion-ownership", "completion-inactive"])
    func completionDiagnosticSeparatesWaitingFromDrift(_ expectedStage: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            switch expectedStage {
            case "completion-anchor": fx.target.parentNode = nil
            case "completion-ownership": fx.field.text = "unexpected replacement"
            case "completion-inactive":
                fx.hideEditor()
                let draft = EditOwnershipNode("AXTextField", text: "unrelated draft", owner: fx.window)
                draft.id = "messageBodyField"
                fx.panel.attach(draft)
            default: break // Confirmation returns, but the editor remains open.
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage.rawValue == expectedStage)
        #expect(pauses == (expectedStage == "completion-wait" ? 15 : 0))
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test func completionScanFailurePreservesErrorAndMutationCounts() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in fx.field.owner = nil }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage.rawValue == "completion-scan-window")
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["during-scan", "field-only", "confirm-only", "cancel-only", "disabled"])
    func closingEditorDoesNotRequireAnIntactActiveForm(_ transition: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            switch transition {
            case "during-scan":
                fx.field.onChildren = {
                    guard diagnostic.stage == .completionScan else { return }
                    fx.field.onChildren = nil
                    fx.hideEditor()
                }
            case "field-only": fx.panel.nodes = [fx.transcript, fx.group]
            case "confirm-only": fx.panel.nodes = [fx.transcript, fx.confirm]
            case "cancel-only": fx.panel.nodes = [fx.transcript, fx.cancel]
            default:
                fx.field.isEnabled = false
                fx.confirm.isEnabled = false
                fx.cancel.isEnabled = false
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1; fx.hideEditor() }
        try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
            deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        let mask = ["field-only": 1, "confirm-only": 2, "cancel-only": 4][transition] ?? 7
        #expect(diagnostic.completionEvidence?.wire == "1|i|0|i\(mask)0i00")
        #expect(pauses == 1)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["replacement", "duplicate", "foreign-control", "container", "transcript",
                      "panel", "process", "window", "selection", "unknown-read", "draft"])
    func closingEditorContradictionsRemainTerminal(_ kind: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        fx.confirm.onPerform = { _ in
            switch kind {
            case "replacement":
                fx.group.nodes = []
                fx.group.attach(EditOwnershipNode("AXTextField", text: "replacement", owner: fx.window))
            case "duplicate":
                fx.panel.attach(EditOwnershipNode("AXButton", label: "Send edit", owner: fx.window))
            case "foreign-control":
                fx.panel.nodes.removeAll { $0 === fx.confirm }
                fx.window.attach(fx.confirm)
            case "container": fx.transcript.nodes = []
            case "transcript": fx.panel.nodes.removeAll { $0 === fx.transcript }
            case "panel": fx.window.nodes = []
            case "process": fx.field.pid = 999
            case "window": fx.field.owner = fx.root
            case "selection":
                let other = EditOwnershipNode("AXGroup", owner: fx.window)
                other.actionNames = ["Name:Edit"]
                fx.transcript.attach(other)
            case "unknown-read": fx.field.onChildren = { throw MessagesAXNavigationError.axFailure }
            default:
                let draft = EditOwnershipNode("AXTextField", text: "unrelated draft", owner: fx.window)
                draft.id = "messageBodyField"
                fx.panel.attach(draft)
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: (any Error).self) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true])
    func completionInterruptionNeverRepeatsMutation(_ cancellation: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        fx.confirm.onPerform = { _ in }
        var action = try fx.action
        action.pause = { _ in
            if cancellation { throw CancellationError() }
            throw MessagesAXNavigationError.deadlineExpired
        }
        #expect(throws: (any Error).self) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {})
        }
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["completion-control-process", "completion-control-enabled",
                      "completion-rescan", "completion-field-identity", "completion-button-identity"])
    func closingDiagnosticIdentifiesPredicateWithoutChangingMutationCounts(_ expected: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            switch expected {
            case "completion-control-process": fx.confirm.pid = 999
            case "completion-control-enabled": fx.confirm.enabledUnavailable = true
            case "completion-rescan": fx.confirm.parentNode = nil
            case "completion-field-identity":
                // Preserve coverage of drift after the scan has accepted the role.
                fx.field.onChildren = {
                    guard diagnostic.stage == .completionScan else { return }
                    fx.field.onChildren = nil
                    fx.field.roleName = "AXTextArea"
                }
            default: fx.confirm.label = "unexpected control"
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage.rawValue == expected)
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test func observedForeignControlCannotDisappearIntoSuccessfulClosure() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var foreignObservations = 0
        var closures = 0
        fx.confirm.onPerform = { _ in
            let foreign = EditOwnershipNode("AXButton", label: "Send edit", owner: fx.window)
            foreign.onRead = { read in
                if read == "predicate", diagnostic.stage == .completionScan { foreignObservations += 1 }
            }
            fx.window.onRead = { attribute in
                guard attribute == "children", diagnostic.stage == .completionScan else { return }
                fx.window.onRead = nil
                fx.panel.attach(foreign)
            }
            fx.confirm.parentNode = nil
            fx.field.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                fx.field.onChildren = nil
                closures += 1
                fx.hideEditor()
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.completionEvidence?.wire == "1|n|0|i71")
        #expect(foreignObservations == 1)
        #expect(closures == 1)
        #expect(diagnostic.stage == .completionControlParent)
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["panel", "window", "link", "absent"])
    func detachedHostCannotHideInPreviewMembership(_ listing: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        composer.links = [fx.transcript]
        fx.window.attach(composer)
        let link = EditOwnershipNode("AXLink", owner: fx.window)
        let image = EditOwnershipNode("AXImage", owner: fx.window)
        for node in [link, image] {
            node.settable = false
            node.actionNames = ["Name:Edit"]
            node.isSelected = false
        }
        link.attach(image)
        fx.target.attach(link)
        var reads = 0
        var injected = false
        fx.confirm.onPerform = { _ in
            fx.panel.nodes = [fx.transcript, fx.group]
            fx.field.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                fx.field.onChildren = nil
                fx.hideEditor()
                fx.group.parentNode = nil
                fx.group.nodes = []
                composer.onChildren = {
                    guard diagnostic.stage == .completionAnchor,
                          diagnostic.completionEvidence?.wire == "1|n|0|i10r00" else { return }
                    reads += 1
                    // Inject only during the last linked walk of the final anchor.
                    guard reads == 6, listing != "absent" else { return }
                    let owner = listing == "window" ? fx.window : (listing == "link" ? link : fx.panel)
                    owner.onRead = { attribute in
                        guard attribute == "children" else { return }
                        owner.onRead = nil
                        injected = true
                        owner.attach(fx.group)
                        owner.onChildren = {
                            owner.onChildren = nil
                            owner.nodes.removeAll { $0 === fx.group }
                            fx.group.parentNode = nil
                        }
                    }
                }
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        let perform = {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        if listing == "absent" {
            try perform()
            #expect(diagnostic.completionEvidence?.wire == "1|r|0|i10r00")
        } else {
            #expect(throws: MessagesAXNavigationError.targetDrift, performing: perform)
            #expect(injected && diagnostic.completionEvidence?.wire == "1|n|0|i10r00")
        }
        #expect(reads == 6)
        #expect(pauses == 0)
        #expect(fx.target.writes == 1 && fx.field.writes == 1)
        #expect(fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: ["closed", "bad-parent", "host-role", "field-role",
                      "host-process", "host-window", "wrong-text", "partial", "read-error", "sibling", "draft",
                      "misplaced-host", "rescan-role", "rescan-parent", "late-role", "anchor-role"])
    func detachedFieldHostRequiresFreshCompleteDisappearance(_ transition: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var detachments = 0
        var rescanReads = 0
        fx.confirm.onPerform = { _ in
            fx.panel.nodes = [fx.transcript, fx.group]
            if transition == "misplaced-host" {
                fx.panel.nodes = [fx.transcript]
                // Wrong physical listing despite a correct parent attribute.
                fx.window.nodes.append(fx.group)
            }
            if transition == "sibling" { fx.panel.nodes.append(fx.cancel) }
            fx.confirm.parentNode = nil
            if transition != "sibling" { fx.cancel.parentNode = nil }
            fx.field.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                fx.field.onChildren = nil
                detachments += 1
                fx.hideEditor()
                fx.window.nodes.removeAll { $0 === fx.group }
                fx.group.parentNode = nil
                switch transition {
                case "bad-parent": fx.group.parentNode = fx.target
                case "host-role": fx.group.roleName = "AXButton"
                case "field-role": fx.field.roleName = "AXTextArea"
                case "host-process": fx.group.pid = 999
                case "host-window": fx.group.owner = fx.root
                case "draft":
                    let draft = EditOwnershipNode("AXTextField", text: "new draft", owner: fx.window)
                    draft.id = "messageBodyField"
                    fx.panel.attach(draft)
                case "wrong-text": fx.field.text = "unexpected replacement"
                case "rescan-role", "rescan-parent", "late-role", "anchor-role":
                    let stage: MessagesEditDiagnostic.Stage = switch transition {
                    case "anchor-role": .completionAnchor
                    case "late-role": .completionInactive
                    default: .completionRescan
                    }
                    fx.window.onRead = { attribute in
                        guard diagnostic.stage == stage, attribute == "children" else { return }
                        fx.window.onRead = nil
                        rescanReads += 1
                        fx.group.nodes = []
                        if transition == "rescan-parent" {
                            fx.window.attach(fx.group)
                        } else {
                            fx.group.roleName = "AXButton"
                            fx.panel.attach(fx.group)
                        }
                    }
                case "partial", "read-error":
                    fx.window.onRead = { attribute in
                        guard diagnostic.stage == .completionRescan, attribute == "predicate" else { return }
                        fx.window.onRead = nil
                        rescanReads += 1
                        if transition == "read-error" { throw MessagesAXNavigationError.axFailure }
                        fx.panel.attach(fx.group)
                    }
                default: break
                }
            }
        }
        var pauses = 0
        var checks = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        let perform = {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: { checks += 1 }, diagnostic: diagnostic)
        }
        switch transition {
        case "closed":
            try perform()
            #expect(diagnostic.completionEvidence?.wire == "1|r|0|i10r00")
        case "sibling", "draft", "rescan-role", "rescan-parent", "anchor-role", "late-role":
            #expect(throws: MessagesAXNavigationError.targetDrift, performing: perform)
            #expect(diagnostic.completionEvidence?.wire.hasPrefix("1|n|0|") == true)
        case "partial":
            #expect(throws: MessagesAXNavigationError.targetDrift, performing: perform)
            #expect(diagnostic.completionEvidence?.wire == "1|n|0|i10r10")
        case "read-error":
            #expect(throws: MessagesAXNavigationError.axFailure, performing: perform)
            #expect(diagnostic.stage == .completionRescanPredicate)
            #expect(diagnostic.completionEvidence?.wire == "1|n|0|i10")
        default:
            #expect(throws: MessagesAXNavigationError.targetDrift, performing: perform)
            #expect(diagnostic.completionEvidence?.wire == "1|n|0|i10")
        }
        #expect(detachments == 1)
        let injected = ["partial", "read-error", "rescan-role", "rescan-parent", "anchor-role", "late-role"]
        #expect(rescanReads == (injected.contains(transition) ? 1 : 0))
        #expect(fx.field.parentNode === fx.group)
        #expect(checks == 3 && pauses == 0)
        #expect(fx.target.writes == 1 && fx.field.writes == 1)
        #expect(fx.confirm.writes == 1 && fx.cancel.writes == 0 && fx.group.writes == 0)
    }

    @Test(arguments: ["closed", "orphan", "partial", "foreign", "draft", "anchor", "read-error", "cancelled", "deadline"])
    func missingParentRequiresFreshCompleteDisappearance(_ transition: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            fx.field.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                fx.field.onChildren = nil
                if transition != "orphan" { fx.hideEditor() }
                fx.field.parentNode = nil
                fx.confirm.parentNode = nil
                fx.cancel.parentNode = nil
                switch transition {
                case "partial": fx.panel.attach(fx.cancel)
                case "foreign": fx.panel.attach(EditOwnershipNode("AXButton", label: "Send edit", owner: fx.window))
                case "draft":
                    let draft = EditOwnershipNode("AXTextField", text: "unrelated draft", owner: fx.window)
                    draft.id = "messageBodyField"
                    fx.panel.attach(draft)
                case "anchor": fx.target.parentNode = nil
                case "read-error": fx.window.onChildren = { throw MessagesAXNavigationError.axFailure }
                case "cancelled": fx.window.onChildren = { throw CancellationError() }
                case "deadline": fx.window.onChildren = { throw MessagesAXNavigationError.deadlineExpired }
                default: break
                }
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        let perform = {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        switch transition {
        case "closed": try perform()
        case "read-error": #expect(throws: MessagesAXNavigationError.axFailure, performing: perform)
        case "cancelled": #expect(throws: CancellationError.self, performing: perform)
        case "deadline": #expect(throws: MessagesAXNavigationError.deadlineExpired, performing: perform)
        default: #expect(throws: MessagesAXNavigationError.targetDrift, performing: perform)
        }
        if transition == "anchor" { #expect(diagnostic.stage == .completionAnchor) }
        if transition == "partial" {
            #expect(diagnostic.stage.rawValue == "completion-rescan")
            #expect(diagnostic.completionEvidence?.wire == "1|n|0|i70r40")
        }
        if transition == "closed" {
            #expect(diagnostic.completionEvidence?.wire == "1|r|0|i70r00")
        } else {
            #expect(diagnostic.completionEvidence?.wire.hasPrefix("1|n|0|") == true)
        }
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true])
    func anchorRoleContradictionSurvivesImmediateDetachment(_ beforeRescan: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var sawRole = false
        func presentContradiction() {
            fx.field.roleName = "AXTextArea"
            fx.field.onRead = { attribute in
                guard attribute == "identifier", diagnostic.stage == .completionAnchor else { return }
                sawRole = true
                fx.field.onRead = nil
                fx.hideEditor()
                fx.field.parentNode = nil
                fx.confirm.parentNode = nil
                fx.cancel.parentNode = nil
            }
        }
        fx.confirm.onPerform = { _ in
            if beforeRescan {
                fx.field.onChildren = {
                    guard diagnostic.stage == .completionScan else { return }
                    fx.field.onChildren = nil
                    fx.cancel.parentNode = nil
                    fx.window.onRead = { attribute in
                        guard attribute == "role", diagnostic.stage == .completionAnchor else { return }
                        fx.window.onRead = nil
                        presentContradiction()
                    }
                }
            } else { presentContradiction() }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(sawRole && diagnostic.stage == .completionFieldRoleChanged)
        #expect(fx.confirm.writes == 1 && fx.field.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: ["field", "confirm", "cancel"], ["AXTextArea", "AXUnknown"])
    func observedRoleContradictionCannotBecomeSuccessfulClosure(_ retained: String, _ observedRole: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            let node = retained == "field" ? fx.field : retained == "confirm" ? fx.confirm : fx.cancel
            node.roleName = observedRole
            node.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                node.onChildren = nil
                fx.hideEditor()
                fx.field.parentNode = nil
                fx.confirm.parentNode = nil
                fx.cancel.parentNode = nil
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage.rawValue == "completion-\(retained)-role-\(observedRole == "AXUnknown" ? "unknown" : "changed")")
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["field", "confirm", "cancel"], ["AXTextArea", "AXUnknown"])
    func freshRescanRejectsRetainedRoleContradiction(_ retained: String, _ observedRole: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var injections = 0
        fx.confirm.onPerform = { _ in
            fx.field.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                fx.field.onChildren = nil
                fx.hideEditor()
                fx.field.parentNode = nil
                fx.confirm.parentNode = nil
                fx.cancel.parentNode = nil
                // Window predicate was already read in scan one; anchors do not read it.
                fx.window.onRead = { attribute in
                    guard attribute == "predicate" else { return }
                    fx.window.onRead = nil
                    injections += 1
                    let node = retained == "field" ? fx.field : retained == "confirm" ? fx.confirm : fx.cancel
                    node.roleName = observedRole
                    if retained == "field" {
                        fx.panel.attach(fx.group)
                        fx.group.nodes = []
                        fx.group.attach(node)
                    } else {
                        fx.panel.attach(node)
                    }
                }
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(injections == 1)
        #expect(diagnostic.stage.rawValue == "completion-\(retained)-role-\(observedRole == "AXUnknown" ? "unknown" : "changed")")
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["CKBalloonTextView", "messageBodyField", "CKBalloonTextView", "private-value"])
    func changedFieldIdentifierIsBoundedFailureEvidence(_ identifier: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            fx.hideEditor()
            fx.field.roleName = "AXTextArea"
            fx.field.isSelected = false
            fx.field.id = identifier
            fx.panel.attach(fx.field)
        }
        let action = try fx.action
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        let detail = diagnostic.detail(MessagesAXNavigationError.targetDrift)
        let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
            category: .failed, detail: detail, editCompletionEvidence: diagnostic.completionEvidence)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? [String: Any])
        let expected: String?
        if identifier.utf8.elementsEqual("CKBalloonTextView".utf8) { expected = "balloon-text-area" }
        else if identifier == "messageBodyField" { expected = "composer-text-area" }
        else { expected = nil }
        #expect(object["editFieldObservation"] as? String == expected)
        #expect(response.detail == "edit-unverified:completion-field-role-changed:target-drift")
        #expect(response.editCompletionEvidence?.wire == "1|n|0|")
        #expect(response.failureReason == detail + "; edit-completion=1|n|0|" + (expected.map { "; edit-field=" + $0 } ?? ""))
        let writes: [Int] = [fx.target.writes, fx.field.writes, fx.confirm.writes, fx.cancel.writes]
        #expect(writes == [1, 1, 1, 0])
    }

    @Test(arguments: [false, true], ["field", "cancel", "unlabelled cancel"])
    func reappearingControlCannotConfirmInactivity(_ rescan: Bool, _ control: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diagnostic) {
            if control != "field" {
                if control == "unlabelled cancel" { fx.cancel.label = nil }
                fx.panel.attach(fx.cancel)
            } else {
                fx.field.roleName = "AXTextArea"
                fx.field.id = "CKBalloonTextView"
                fx.field.isSelected = false
                fx.target.attach(fx.field)
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.completionEvidence?.wire == (rescan ? "1|n|0|i70r00" : "1|n|0|i00"))
        #expect(fx.confirm.writes == 1 && fx.field.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func finalAnchorScanRejectsReattachedUnlabelledCancel(_ rescan: Bool, _ duringParentCheck: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var injections = 0
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diagnostic, at: .completionAnchor) {
            func reattach() {
                injections += 1
                fx.cancel.label = nil
                fx.panel.attach(fx.cancel)
            }
            if duringParentCheck {
                // The transcript scan reads the panel first; descendant proof reads it again.
                var panelReads = 0
                fx.panel.onRead = { attribute in
                    guard attribute == "children" else { return }
                    panelReads += 1
                    if panelReads == 2 {
                        fx.panel.onRead = nil
                        reattach()
                    }
                }
            } else {
                reattach()
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(injections == 1 && diagnostic.stage == .completionAnchor)
        #expect(diagnostic.completionEvidence?.wire == (rescan ? "1|n|0|i70r00" : "1|n|0|i00"))
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func finalAnchorRefusesForeignEditor(_ rescan: Bool, _ duringParentCheck: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var appeared = false
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diagnostic, at: .completionAnchor) {
            func openEditor() {
                appeared = true
                fx.panel.attach(EditOwnershipNode("AXTextArea", owner: fx.window))
            }
            if duringParentCheck {
                var reads = 0
                fx.panel.onRead = { attribute in
                    guard attribute == "children" else { return }
                    reads += 1
                    if reads == 2 { fx.panel.onRead = nil; openEditor() }
                }
            } else {
                openEditor()
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(appeared && diagnostic.stage == .completionAnchor)
        #expect(fx.confirm.writes == 1 && fx.field.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true])
    func finalAnchorRechecksNestedComposerAttachments(_ rescan: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let wrapper = EditOwnershipNode("AXGroup", owner: fx.window)
        let composer = EditOwnershipNode("AXTextArea", owner: fx.window)
        composer.id = "messageBodyField"
        wrapper.attach(composer)
        fx.window.attach(wrapper)
        let diagnostic = MessagesEditDiagnostic()
        var inserted = false
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diagnostic, at: .completionAnchor) {
            var reads = 0
            composer.onChildren = {
                reads += 1
                if reads == 2 {
                    composer.onChildren = nil
                    composer.attach(EditOwnershipNode("AXImage", owner: fx.window))
                    inserted = true
                }
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(inserted && diagnostic.stage == .completionAnchor)
        #expect(fx.confirm.writes == 1 && fx.field.writes == 1 && fx.cancel.writes == 0)
    }

    @Test func deferredComposerWalkRejectsChangedRetainedRole() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diag = MessagesEditDiagnostic()
        let composer = EditOwnershipNode("AXTextArea", owner: fx.window)
        composer.id = "messageBodyField"
        var roles = 0
        var detached = false
        fx.confirm.onPerform = { _ in
            fx.window.attach(composer)
            composer.links = [fx.field]
            fx.field.onRead = { attribute in
                guard diag.stage == .completionScan else { return }
                if attribute == "role" {
                    roles += 1
                    if roles == 2 { fx.field.roleName = "AXTextArea" }
                }
                if attribute == "identifier", roles == 2, !detached {
                    detached = true
                    fx.hideEditor()
                    composer.links = []
                    fx.field.parentNode = nil
                    fx.confirm.parentNode = nil
                    fx.cancel.parentNode = nil
                }
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diag)
        }
        #expect(detached && roles >= 1)
        #expect(diag.stage == .completionFieldRoleChanged)
        #expect(diag.completionEvidence?.wire.hasPrefix("1|n|0|") == true)
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true])
    func lastLinkedComposerReadRejectsRetainedCancel(_ rescan: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diag = MessagesEditDiagnostic()
        let composer = EditOwnershipNode("AXTextArea", owner: fx.window)
        composer.id = "messageBodyField"
        var roles = 0
        var detached = false
        let wrapper = EditOwnershipNode("AXGroup", owner: fx.window)
        wrapper.attach(composer)
        fx.window.attach(wrapper)
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diag, at: .completionAnchor) {
            composer.onChildren = {
                roles += 1
                if roles == 3 {
                    fx.cancel.label = nil
                    composer.links = [fx.cancel]
                    detached = true
                }
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diag)
        }
        #expect(detached && roles >= 1)
        #expect(diag.stage == .completionAnchor)
        #expect(diag.completionEvidence?.wire.hasPrefix("1|n|0|") == true)
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true], ["text area", "Send edit", "Cancel edit"])
    func pendingAnchorRetainsForeignEditorObservation(_ beforeRescan: Bool, _ control: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diag = MessagesEditDiagnostic()
        var roles = 0
        var detached = false
        func introduceForeignEditor() {
            let foreign = control == "text area"
                ? EditOwnershipNode("AXTextArea", owner: fx.window)
                : EditOwnershipNode("AXButton", label: control, owner: fx.window)
            fx.panel.attach(foreign)
            foreign.onRead = { attribute in
                guard diag.stage == .completionAnchor else { return }
                if attribute == "role" { roles += 1 }
                if attribute == "identifier", roles == 1 {
                    detached = true
                    fx.panel.nodes.removeAll { $0 === foreign }
                    foreign.parentNode = nil
                }
            }
        }
        fx.confirm.onPerform = { _ in
            if beforeRescan {
                fx.field.onChildren = {
                    guard diag.stage == .completionScan else { return }
                    fx.field.onChildren = nil
                    fx.hideEditor()
                    fx.field.parentNode = nil
                    fx.confirm.parentNode = nil
                    fx.cancel.parentNode = nil
                    introduceForeignEditor()
                }
            } else {
                fx.hideEditor()
                introduceForeignEditor()
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diag)
        }
        #expect(detached && roles >= 1)
        #expect(diag.stage == .completionAnchor)
        #expect(diag.completionEvidence?.wire.hasPrefix("1|n|0|") == true)
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test func attachedControlRequiresReciprocalParentMembership() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diag = MessagesEditDiagnostic()
        var roles = 0
        var detached = false
        fx.confirm.onPerform = { _ in
            fx.hideEditor()
            fx.window.nodes.append(fx.confirm)
        }
        var action = try fx.action
        action.pause = { _ in
            roles += 1
            fx.window.nodes.removeAll { $0 === fx.confirm }
            fx.confirm.parentNode = nil
            detached = true
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diag)
        }
        #expect(!detached && roles == 0)
        #expect(diag.stage == .completionControlParent)
        #expect(diag.completionEvidence?.wire.hasPrefix("1|n|0|") == true)
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func finalAnchorRefusesUnseenComposer(_ rescan: Bool, _ knownWrapper: Bool) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        let wrapper = EditOwnershipNode("AXGroup", owner: fx.window)
        var inserted = false
        fx.afterEmptyCompletionScan(rescan: rescan, diagnostic: diagnostic, at: .completionAnchor) {
            if knownWrapper { fx.panel.attach(wrapper) }
            var panelReads = 0
            fx.panel.onRead = { attribute in
                guard attribute == "children" else { return }
                panelReads += 1
                if panelReads == 2 {
                    fx.panel.onRead = nil
                    let composer = EditOwnershipNode("AXTextArea", owner: fx.window)
                    composer.id = "messageBodyField"
                    composer.attach(EditOwnershipNode("AXImage", owner: fx.window))
                    wrapper.attach(composer)
                    if !knownWrapper { fx.panel.attach(wrapper) }
                    inserted = true
                }
            }
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "changed",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(inserted && diagnostic.stage == .completionAnchor)
        #expect(diagnostic.completionEvidence?.wire == (rescan ? "1|n|0|i70r00" : "1|n|0|i00"))
        #expect(fx.target.writes == 1 && fx.field.writes == 1 && fx.confirm.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: ["role", "identifier", "body"])
    func deferredComposerDriftRefusesNavigation(_ kind: String) throws {

        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        let diag = MessagesEditDiagnostic()
        var reads = 0, installed = false
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "changed", deadline: .millisecondsFromNow(5000),
                validateTarget: {
                    guard !installed else {return}
                    installed = true
                    composer.onRead = { attr in
                        guard attr == "role", diag.stage == .inactive else {return}
                        reads += 1
                        if reads == 2 {
                            switch kind {
                            case "role": composer.roleName = "AXGroup"
                            case "identifier": composer.id = "unexpected"
                            default: composer.text = "synthetic unrelated draft"
                            }
                        }
                    }
                }, diagnostic: diag)
        }
        #expect(installed && reads == 2)
        #expect(fx.opens == 0 && fx.target.writes == 0 && fx.field.writes == 0 && fx.confirm.writes == 0)
    }

    @Test(arguments: ["unlisted-container", "deferred-foreign", "rescan-deferred-foreign"])
    func laterAnchorReadsRetainTheirEvidence(_ name: String) throws {

        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diag = MessagesEditDiagnostic()
        var reads = 0, triggered = false
        if name == "unlisted-container" {
            fx.afterEmptyCompletionScan(rescan:false, diagnostic:diag, at:.completionAnchor) {
                fx.transcript.onRead = { attr in
                    guard attr == "children" else {return}
                    reads += 1
                    if reads == 3 {
                        fx.transcript.nodes.removeAll { $0 === fx.target }
                        triggered = true
                    }
                }
            }
        } else {
            fx.confirm.onPerform = { _ in
                let composer = EditOwnershipNode("AXTextField", owner:fx.window)
                composer.id = "messageBodyField"
                if name == "rescan-deferred-foreign" {
                    fx.field.onChildren = {
                        guard diag.stage == .completionScan else { return }
                        fx.field.onChildren = nil
                        fx.hideEditor()
                        fx.field.parentNode = nil
                        fx.confirm.parentNode = nil
                        fx.cancel.parentNode = nil
                        fx.panel.attach(composer)
                    }
                } else {
                    fx.hideEditor()
                    fx.panel.attach(composer)
                }
                let foreign = EditOwnershipNode("AXTextArea", owner:fx.window)
                composer.onChildren = {
                    guard diag.stage == (name == "rescan-deferred-foreign" ? .completionRescan : .completionScan) else {return}
                    composer.links = [foreign]
                }
                foreign.onRead = { attr in
                    if attr == "identifier" {
                        triggered = true
                        reads += 1
                        composer.links = []
                        composer.onChildren = nil
                    }
                }
            }
        }
        func run() throws {
            try fx.action.perform(route:fx.route, expectedText:"original", replacement:"changed",
                deadline:.millisecondsFromNow(5000), validateTarget:{}, diagnostic:diag)
        }
        #expect(throws: MessagesAXNavigationError.targetDrift) { try run() }
        #expect(diag.completionEvidence?.wire.hasPrefix("1|n|0|") == true)
        #expect(triggered)
        #expect(fx.target.writes == 1 && fx.confirm.writes == 1 && fx.field.writes == 1 && fx.cancel.writes == 0)
    }

    @Test(arguments: ["duplicate-control", "linked-retained"])
    func closingControlRelationshipsRemainUnambiguous(_ name: String) throws {

        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diag = MessagesEditDiagnostic()
        var reads = 0, triggered = false
        var action = try fx.action
        if name == "duplicate-control" {
            fx.confirm.onPerform = { _ in
                fx.panel.nodes.append(fx.confirm)
                triggered = true
            }
            action.pause = { _ in reads += 1; fx.hideEditor() }
        } else {
            fx.confirm.onPerform = { _ in
                fx.hideEditor()
                let composer = EditOwnershipNode("AXTextField", owner:fx.window)
                composer.id = "messageBodyField"
                fx.panel.attach(composer)
                composer.onChildren = {
                    guard diag.stage == .completionScan else {return}
                    composer.links = [fx.cancel]
                }
                fx.cancel.onRead = { attr in
                    if attr == "identifier" && diag.stage == .completionScan {
                        triggered = true
                        reads += 1
                        composer.links = []
                        composer.onChildren = nil
                        fx.cancel.parentNode = nil
                    }
                }
            }
        }
        func run() throws {
            try action.perform(route:fx.route, expectedText:"original", replacement:"changed",
                deadline:.millisecondsFromNow(5000), validateTarget:{}, diagnostic:diag)
        }
        if name == "linked-retained" {
            try run()
            #expect(diag.completionEvidence?.wire == "1|r|0|i40r00")
        } else {
            #expect(throws: MessagesAXNavigationError.targetDrift) { try run() }
            #expect(diag.stage == .completionControlParent && reads == 0)
        }
        #expect(triggered)
        #expect(fx.target.writes == 1 && fx.confirm.writes == 1 && fx.field.writes == 1 && fx.cancel.writes == 0)
    }

    @Test func finalRecaptureRefusesComposerThatLostItsRole() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let composer = EditOwnershipNode("AXTextField", owner: fx.window)
        composer.id = "messageBodyField"
        fx.window.attach(composer)
        var changed = false
        #expect(throws: MessagesAXNavigationError.targetDrift) {
            try fx.automation.perform(messageGUID: "synthetic-message", nativePartIndex: 0,
                expectedText: "original", replacement: "changed", deadline: .millisecondsFromNow(5000),
                validateTarget: {
                    guard fx.field.writes == 1 else { return }
                    composer.afterBodySnapshot = {
                        composer.afterBodySnapshot = nil
                        composer.onRead = { attr in
                            if attr == "role" {
                                changed = true
                                composer.roleName = "AXUnknown"
                            }
                        }
                    }
                })
        }
        #expect(changed && fx.opens == 1 && fx.target.writes == 1 && fx.field.writes == 1)
        #expect(fx.confirm.writes == 0 && fx.cancel.writes == 0)
    }

    @Test func classifiesFailureAfterCompletedRescan() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.afterEmptyCompletionScan(rescan: true, diagnostic: diagnostic) {
            throw MessagesAXNavigationError.axFailure
        }
        #expect(throws: MessagesAXNavigationError.axFailure) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage == .completionInactive)
        #expect(diagnostic.completionEvidence?.wire == "1|n|0|i70r00")
        #expect(fx.confirm.writes == 1 && fx.field.writes == 1 && fx.cancel.writes == 0)
    }

    @Test func missingParentRescanPreservesReadFailureDiagnostic() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        var injections = 0
        fx.confirm.onPerform = { _ in
            fx.field.onChildren = {
                guard diagnostic.stage == .completionScan else { return }
                fx.field.onChildren = nil
                fx.hideEditor()
                fx.field.parentNode = nil
                fx.confirm.parentNode = nil
                fx.cancel.parentNode = nil
                // The first scan has already read the window description.
                // Anchor validation does not read that attribute.
                fx.window.onRead = { attribute in
                    guard attribute == "predicate" else { return }
                    injections += 1
                    throw MessagesAXNavigationError.axFailure
                }
            }
        }
        var pauses = 0
        var action = try fx.action
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.axFailure) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(injections == 1)
        #expect(diagnostic.stage.rawValue == "completion-rescan-predicate")
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: [false, true])
    func completionTitleEvidenceUsesExactBytes(_ exact: Bool) throws {
        let fx = EditOwnershipFixture()
        let title = "S\u{00E9}nd edit"
        let equivalent = "Se\u{0301}nd edit"
        #expect(title == equivalent)
        #expect(!title.utf8.elementsEqual(equivalent.utf8))
        fx.confirm.label = title
        let checker = try MessagesEditEditorOwnership(navigator: MessagesAXNavigator(driver: fx),
            editTitle: "Edit", confirmTitle: title, cancelTitle: "Cancel edit")
        let deadline = WorkerDeadline.millisecondsFromNow(5000)
        let anchor = try checker.retainAnchor(route: fx.route, deadline: deadline)
        let token = try checker.capture(route: fx.route, anchor: anchor, expectedText: "original", deadline: deadline)
        fx.hideEditor()
        fx.panel.attach(EditOwnershipNode("AXButton", label: exact ? title : equivalent, owner: fx.window))
        let observe = {
            try checker.requireCompleted(token, route: fx.route, expectedText: "original", deadline: deadline)
        }
        if exact {
            #expect(throws: MessagesAXNavigationError.targetDrift, performing: observe)
        } else {
            try observe()
        }
        #expect(fx.target.writes == 0)
        #expect(fx.field.writes == 0)
        #expect(fx.confirm.writes == 0)
        #expect(fx.cancel.writes == 0)
    }

    @Test(arguments: ["role", "identifier", "predicate", "window", "children"])
    func completionScanDiagnosticIdentifiesFailedRead(_ read: String) throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in
            fx.field.onRead = { attribute in
                guard diagnostic.stage == .completionScan, attribute == read else { return }
                throw MessagesAXNavigationError.unknownAXValue
            }
            // The retained field bypasses the label predicate. Use the window
            // node to exercise a predicate read without changing editor identity.
            if read == "predicate" {
                fx.window.onRead = { attribute in
                    guard diagnostic.stage == .completionScan, attribute == read else { return }
                    throw MessagesAXNavigationError.unknownAXValue
                }
            }
        }
        var action = try fx.action
        var pauses = 0
        action.pause = { _ in pauses += 1 }
        #expect(throws: MessagesAXNavigationError.unknownAXValue) {
            try action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage.rawValue == "completion-scan-\(read)")
        #expect(pauses == 0)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

    @Test func diagnosticObservesConfirmationFailureWithoutChangingThrownError() throws {
        let fx = EditOwnershipFixture()
        fx.prepareAction()
        let diagnostic = MessagesEditDiagnostic()
        fx.confirm.onPerform = { _ in throw MessagesAXNavigationError.axFailure }
        #expect(throws: MessagesAXNavigationError.axFailure) {
            try fx.action.perform(route: fx.route, expectedText: "original", replacement: "replacement",
                deadline: .millisecondsFromNow(5000), validateTarget: {}, diagnostic: diagnostic)
        }
        #expect(diagnostic.stage == .confirmation)
        #expect(fx.target.writes == 1)
        #expect(fx.field.writes == 1)
        #expect(fx.confirm.writes == 1)
        #expect(fx.cancel.writes == 0)
    }

}

private final class EditOwnershipFixture: MessagesAXProcessDriving {
    var opens = 0
    let root = EditOwnershipNode("AXApplication")
    let window = EditOwnershipNode("AXWindow")
    let panel = EditOwnershipNode("AXGroup")
    let transcript = EditOwnershipNode("AXCollection")
    let target = EditOwnershipNode("AXGroup")
    let group = EditOwnershipNode("AXGroup")
    let field = EditOwnershipNode("AXTextField", text: "original")
    let confirm = EditOwnershipNode("AXButton", label: "Send edit")
    let cancel = EditOwnershipNode("AXButton", label: "Cancel edit")
    init() {
        window.owner = window
        for node in [panel, transcript, target, group, field, confirm, cancel] { node.owner = window }
        transcript.id = "TranscriptCollectionView"
        root.attach(window); window.attach(panel); panel.attach(transcript); transcript.attach(target)
        group.attach(field); showEditor()
        field.onSetValue = { [unowned self] in self.confirm.isEnabled = true }
    }
    var process: MessagesAXProcess { .init(identity: .init(pid: 123, bundleURL: URL(fileURLWithPath: "/Applications/Messages.app"), launchDate: Date(timeIntervalSince1970: 1)), root: root) }
    var route: MessagesAXRoute { .init(process: process, window: window, transcript: transcript, selected: target) }
    var checker: MessagesEditEditorOwnership { get throws {
        try .init(navigator: MessagesAXNavigator(driver: self), editTitle: "Edit", confirmTitle: "Send edit", cancelTitle: "Cancel edit")
    } }
    func afterEmptyCompletionScan(rescan: Bool, diagnostic: MessagesEditDiagnostic,
                                  at stage: MessagesEditDiagnostic.Stage = .completionInactive,
                                  inject: @escaping () throws -> Void) {
        func scheduleInjection() {
            window.onChildren = { [unowned self] in
                let expected = rescan ? "1|n|0|i70r00" : "1|n|0|i00"
                guard diagnostic.stage == stage, diagnostic.completionEvidence?.wire == expected else { return }
                window.onChildren = nil
                try inject()
            }
        }
        confirm.onPerform = { [unowned self] _ in
            if rescan {
                field.onChildren = { [unowned self] in
                    guard diagnostic.stage == .completionScan else { return }
                    field.onChildren = nil
                    hideEditor()
                    field.parentNode = nil
                    confirm.parentNode = nil
                    cancel.parentNode = nil
                    scheduleInjection()
                }
            } else {
                hideEditor()
                scheduleInjection()
            }
        }
    }
    func prepareAction() {
        hideEditor()
        target.isSelected = true
        target.actionNames = ["Name:Edit"]
        target.onPerform = { [unowned self] _ in self.showEditor() }
        confirm.onPerform = { [unowned self] _ in self.hideEditor() }
    }
    func showEditor() {
        target.isSelected = false
        confirm.isEnabled = false
        panel.attach(group); panel.attach(confirm); panel.attach(cancel)
    }
    func hideEditor() { panel.nodes.removeAll { $0 !== transcript } }
    var action: MessagesEditAXAction { get throws {
        let titles = try MessagesEditActionTitles.resolve(deadline: .millisecondsFromNow(5000)) {
            ["edit.button": "Edit", "editing.confirm.button": "Send edit", "editing.reject.button": "Cancel edit"][$0]
        }
        let ownership = try MessagesEditEditorOwnership(navigator: MessagesAXNavigator(driver: self), titles: titles)
        return MessagesEditAXAction(ownership: ownership, pause: { _ in })
    } }
    var automation: MessagesEditAXAutomation {
        MessagesEditAXAutomation(driver: self, resolveTitles: { deadline in
            try MessagesEditActionTitles.resolve(deadline: deadline) {
                ["edit.button": "Edit", "editing.confirm.button": "Send edit", "editing.reject.button": "Cancel edit"][$0]
            }
        })
    }
    func capture() throws -> MessagesEditEditorOwnership.Token {
        try checker.capture(route: route, anchor: checker.retainAnchor(route: route, deadline: .millisecondsFromNow(5000)), expectedText: "original", deadline: .millisecondsFromNow(5000))
    }
    func checkAccessibilityTrusted(prompt: Bool) -> Bool { true }
    var onOpen: (() -> Void)?
    func openMessages(url: URL, deadline: WorkerDeadline) throws -> MessagesAXProcess {
        opens += 1
        onOpen?()
        return process
    }
    func canonicalMessagesProcess(deadline: WorkerDeadline) throws -> MessagesAXProcess { process }
    func messagesProcessIsFrontmost(_ process: MessagesAXProcess, deadline: WorkerDeadline) throws -> Bool { true }
    func focusedElement(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { field }
}

private final class EditOwnershipNode: MessagesAXElement {
    var roleName: String
    var subroleName: String?
    var id: String?
    var label: String?
    var text: String
    var pid: Int32 = 123
    var writes = 0
    var isEnabled = true
    var enabledUnavailable = false
    var isSelected: Bool? = true
    var actionNames = ["AXPress"]
    var onPerform: ((String) throws -> Void)?
    var onSetValue: (() throws -> Void)?
    var onChildren: (() throws -> Void)?
    var onRead: ((String) throws -> Void)?
    weak var owner: EditOwnershipNode?
    weak var parentNode: EditOwnershipNode?
    var nodes: [EditOwnershipNode] = []
    var links: [EditOwnershipNode] = []
    init(_ role: String, text: String = "", label: String? = nil, owner: EditOwnershipNode? = nil) {
        roleName = role; self.text = text; self.label = label; self.owner = owner
    }
    func attach(_ node: EditOwnershipNode) { nodes.append(node); node.parentNode = self }
    func sameIdentity(as other: any MessagesAXElement) -> Bool { (other as? EditOwnershipNode) === self }
    func role(deadline: WorkerDeadline) throws -> String { try onRead?("role"); return roleName }
    func identifier(deadline: WorkerDeadline) throws -> String? { try onRead?("identifier"); return id }
    func axDescription(deadline: WorkerDeadline) throws -> String? { try onRead?("predicate"); return label }
    func axValue(deadline: WorkerDeadline) throws -> String? { text }
    func candidateValueText(deadline: WorkerDeadline) throws -> String? { text }
    func axTitle(deadline: WorkerDeadline) throws -> String? { label }
    func subrole(deadline: WorkerDeadline) throws -> String? { subroleName }
    func enabled(deadline: WorkerDeadline) throws -> Bool? { enabledUnavailable ? nil : isEnabled }
    func selected(deadline: WorkerDeadline) throws -> Bool? { isSelected }
    func window(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { try onRead?("window"); return owner }
    func directWindows(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { nodes }
    func parent(deadline: WorkerDeadline) throws -> (any MessagesAXElement)? { parentNode }
    func processIdentifier(deadline: WorkerDeadline) throws -> Int32? { pid }
    var settable: Bool? = true
    func valueSettable(deadline: WorkerDeadline) throws -> Bool? { settable }
    func actions(deadline: WorkerDeadline) throws -> [String] { actionNames }
    func children(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] {
        try onRead?("children")
        let snapshot = nodes
        try onChildren?()
        return snapshot
    }
    func childrenInNavigationOrder(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement]? { nil }
    func linkedElements(limit: Int, deadline: WorkerDeadline) throws -> [any MessagesAXElement] { links }
    func setValue(_ value: String, deadline: WorkerDeadline) throws { writes += 1; text = value; try onSetValue?() }
    func performAction(named name: String, deadline: WorkerDeadline) throws { writes += 1; try onPerform?(name) }
    var afterBodySnapshot: (() -> Void)?
    func bodyTextSnapshot(deadline: WorkerDeadline) throws -> MessagesAXBodyTextSnapshot {
        let snapshot = try MessagesAXBodyTextSnapshot(text: text, characterCount: text.utf16.count)
        afterBodySnapshot?()
        return snapshot
    }
}
