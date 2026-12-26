import Foundation

/// Value-free, bounded diagnostic trace; never proof of a persisted mutation.
/// Unknown or malformed evidence is absent and cannot change response status.
package struct WorkerEditCompletionEvidence: Equatable, Sendable {
    package enum FieldObservation: String, Codable, Sendable {
        case balloonTextArea = "balloon-text-area"
        case composerTextArea = "composer-text-area"
    }

    private let allowsInterruptedScan: Bool
    private let scanCount: Int
    private let lastInitialMask: UInt8
    private let completed: Bool
    private let recordedNonemptyRescan: Bool
    package let wire: String
    package let fieldObservation: FieldObservation?

    package init?(_ wire: String, fieldObservation: FieldObservation? = nil) {
        // Check bounded prefix before materializing bytes of an untrusted string.
        guard wire.utf8.prefix(103).count <= 102 else { return nil }
        let b = Array(wire.utf8)
        // v1 / path(none, initial, rescan) / truncated(0,1) / scan triples.
        guard b.count >= 6, b[0] == 49, b[1] == 124,
              [110, 105, 114].contains(b[2]), b[3] == 124,
              [48, 49].contains(b[4]), b[5] == 124,
              (b.count - 6) % 3 == 0 else { return nil }
        let count = (b.count - 6) / 3
        for offset in stride(from: 6, to: b.count, by: 3) {
            guard [105, 114].contains(b[offset]), (48...55).contains(b[offset + 1]),
                  [48, 49].contains(b[offset + 2]) else { return nil }
            // Only an initial scan with one or more retained controls and no
            // foreign control can advance. A rescan always ends observation.
            if offset > 6 {
                guard b[offset - 3] == 105, b[offset - 2] != 48, b[offset - 1] == 48 else { return nil }
            } else if b[offset] == 114 { return nil }
        }
        // A truncated trace never claims a completion path.
        if b[4] == 49 {
            guard count == 32, b[2] == 110, b[b.count - 3] == 105,
                  b[b.count - 2] != 48, b[b.count - 1] == 48 else { return nil }
        }
        if b[4] == 48, count > 16 {
            // Each of the 16 observations starts with an initial scan. Only a
            // terminal missing-parent rescan can add a seventeenth entry.
            guard count == 17, b[b.count - 3] == 114 else { return nil }
        }
        if b[2] != 110 {
            guard count > 0, b[4] == 48,
                  b[b.count - 3] == b[2], b[b.count - 2] == 48,
                  b[b.count - 1] == 48 else { return nil }
            if b[2] == 114 {
                guard count >= 2, b[b.count - 6] == 105,
                      b[b.count - 5] != 48, b[b.count - 4] == 48 else { return nil }
            }
        }
        self.wire = wire
        scanCount = count
        lastInitialMask = count > 0 && b[4] == 48 && b[b.count - 3] == 105 ? b[b.count - 2] - 48 : 0
        completed = b[2] != 110
        recordedNonemptyRescan = b[2] == 110 && b[4] == 48 && count > 0
            && b[b.count - 3] == 114 && (b[b.count - 2] != 48 || b[b.count - 1] != 48)
        // A read failure interrupts a scan before that scan is recorded.
        // Only an empty history or a retained-only initial scan can precede it.
        let canScanAgain = count == 0 || (b[b.count - 3] == 105
            && b[b.count - 2] != 48 && b[b.count - 1] == 48)
        allowsInterruptedScan = b[2] == 110 && b[4] == 48 && canScanAgain
        self.fieldObservation = allowsInterruptedScan ? fieldObservation : nil
    }

    /// Optional diagnostics cannot assert a completed path that the response never reached.
    func matching(category: WorkerResponseCategory, detail: String?) -> Self? {
        if category == .ack {
            return detail == "edit-persisted-verified" && completed ? Self(wire) : nil
        }
        guard category == .failed, let detail else { return nil }
        if detail == "edit-unverified" { return Self(wire) }
        // The detail has already passed the public worker diagnostic allowlist.
        if detail.hasPrefix("edit-unverified:"),
           let stage = detail.split(separator: ":").dropFirst().first {
            // After recording closure, the final deadline/cancellation check
            // still carries the anchor stage until persistence begins.
            if completed && stage != "persistence"
                && detail != "edit-unverified:completion-anchor:deadline-expired"
                && detail != "edit-unverified:completion-anchor:cancelled" { return nil }
            if stage == "persistence" && !completed { return nil }
            if !stage.hasPrefix("completion") && stage != "persistence" && scanCount != 0 { return nil }
            let rescan = stage == "completion-rescan" || stage.hasPrefix("completion-rescan-")
            let scan = stage == "completion-scan" || stage.hasPrefix("completion-scan-")
            let role = stage.hasPrefix("completion-field-role-") || stage.hasPrefix("completion-confirm-role-")
                || stage.hasPrefix("completion-cancel-role-")
            // The bare rescan stage also reports a completed scan that
            // positively found controls. A read-specific failure never does.
            if detail == "edit-unverified:completion-rescan:target-drift", recordedNonemptyRescan {
                return Self(wire)
            }
            if recordedNonemptyRescan { return nil }
            if stage == "completion-field-identity" && lastInitialMask & 1 == 0 { return nil }
            if stage == "completion-button-identity" && lastInitialMask & 6 == 0 { return nil }
            if stage == "completion-wait" && (!allowsInterruptedScan || scanCount == 0) { return nil }
            if scan && scanCount >= 16 { return nil }
            if scan || rescan || role {
                guard allowsInterruptedScan, !rescan || wire != "1|n|0|" else { return nil }
                if detail == "edit-unverified:completion-field-role-changed:target-drift" { return self }
            }
            return Self(wire)
        }
        return nil
    }
}
