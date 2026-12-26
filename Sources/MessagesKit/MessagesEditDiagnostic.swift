import AppleKit
import Foundation

/// Per-operation synchronous diagnostics. Never retains target values or Error objects.
final class MessagesEditDiagnostic {
    enum Stage: String, CaseIterable {
        case nativeAction = "native-action", trust, titles, process, inactive
        case navigation, route, anchor, openEditor = "open-editor"
        case captureEditor = "capture-editor", replacement, confirmation, completion, persistence
        case completionAnchor = "completion-anchor", completionScan = "completion-scan"
        case completionOwnership = "completion-ownership", completionWait = "completion-wait"
        case completionInactive = "completion-inactive"
        case completionRescan = "completion-rescan"
        case completionScanRole = "completion-scan-role"
        case completionRescanRole = "completion-rescan-role"
        case completionScanIdentifier = "completion-scan-identifier"
        case completionRescanIdentifier = "completion-rescan-identifier"
        case completionScanPredicate = "completion-scan-predicate"
        case completionRescanPredicate = "completion-rescan-predicate"
        case completionScanWindow = "completion-scan-window"
        case completionRescanWindow = "completion-rescan-window"
        case completionScanChildren = "completion-scan-children"
        case completionRescanChildren = "completion-rescan-children"
        case completionControlProcess = "completion-control-process"
        case completionControlEnabled = "completion-control-enabled"
        case completionControlParent = "completion-control-parent"
        case completionFieldIdentity = "completion-field-identity"
        case completionButtonIdentity = "completion-button-identity"
        case completionFieldRoleUnknown = "completion-field-role-unknown"
        case completionFieldRoleChanged = "completion-field-role-changed"
        case completionConfirmRoleUnknown = "completion-confirm-role-unknown"
        case completionConfirmRoleChanged = "completion-confirm-role-changed"
        case completionCancelRoleUnknown = "completion-cancel-role-unknown"
        case completionCancelRoleChanged = "completion-cancel-role-changed"
    }
    enum CompletionPath: String { case initialAbsence = "i", rescannedAbsence = "r" }
    private var completionScans = ""
    private var completionScanCount = 0
    private var completionTruncated = false
    private var completionPath: CompletionPath?
    func recordScan(rescan: Bool, retainedMask: UInt8, foreignPresent: Bool) {
        guard completionScanCount < 32 else {
            completionTruncated = true
            completionPath = nil
            return
        }
        completionScans += "\(rescan ? "r" : "i")\(retainedMask)\(foreignPresent ? 1 : 0)"
        completionScanCount += 1
    }
    func recordCompletion(_ path: CompletionPath) {
        if !completionTruncated { completionPath = path }
    }
    private var fieldObservation: WorkerEditCompletionEvidence.FieldObservation?

    // Classify only attributes already read by the completion scan. Neither
    // identifier establishes ownership or permits an additional edit action.
    func recordChangedField(role: String, identifier: String?) {
        fieldObservation = nil
        guard role == "AXTextArea", let identifier else { return }
        if identifier.utf8.elementsEqual("CKBalloonTextView".utf8) {
            fieldObservation = .balloonTextArea
        } else if identifier.utf8.elementsEqual("messageBodyField".utf8) {
            fieldObservation = .composerTextArea
        }
    }

    var completionEvidence: WorkerEditCompletionEvidence? {
        WorkerEditCompletionEvidence("1|\(completionPath?.rawValue ?? "n")|\(completionTruncated ? 1 : 0)|\(completionScans)",
            fieldObservation: stage == .completionFieldRoleChanged ? fieldObservation : nil)
    }
    private(set) var stage: Stage = .nativeAction
    func record(_ stage: Stage) { self.stage = stage }
    func detail(_ error: Error) -> String {
        let category: String
        if let navigation = error as? MessagesAXNavigationError { category = navigation.rawValue }
        else if error is MessagesAXRouteDrift { category = "route-drift" }
        else if error is CancellationError { category = "cancelled" }
        else { category = "other" }
        return "edit-unverified:\(stage.rawValue):\(category)"
    }
}
