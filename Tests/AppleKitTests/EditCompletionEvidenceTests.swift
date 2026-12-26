import Foundation
import Testing
@testable import AppleKit

@Suite struct EditCompletionEvidenceTests {
    @Test(arguments: ["field", "button"])
    func identityRequiresMatchingRetainedControl(_ kind: String) throws {
        let detail = "edit-unverified:completion-\(kind)-identity:target-drift"
        for mask in ["", "i00", "i10", "i20", "i40", "i70"] {
            let wire = "1|n|0|" + mask
            let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
                category: .failed, detail: detail, editCompletionEvidence: WorkerEditCompletionEvidence(wire))
            let result = try JSONDecoder().decode(WorkerResponse.self, from: JSONEncoder().encode(response))
            let valid = kind == "field" ? ["i10", "i70"] : ["i20", "i40", "i70"]
            #expect(result.editCompletionEvidence?.wire == (valid.contains(mask) ? wire : nil))
            #expect(result.category == .failed && result.detail == detail)
        }
    }


    @Test func preservesBoundedEvidenceWithoutChangingResult() throws {
        for category in [WorkerResponseCategory.ack, .failed, .refused] {
            let detail = category == .ack ? "edit-persisted-verified" : "edit-unverified"
            let baseline = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: category, detail: detail)
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(baseline)) as! [String: Any]
            for wire in ["1|n|0|", "1|i|0|i00", "1|r|0|i70r00", "1|n|0|i70r40",
                         "1|n|1|" + String(repeating: "i70", count: 32)] {
                object["editCompletionEvidence"] = wire
                let result = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: object))
                let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as! [String: Any]
                let kept = category == .failed || (category == .ack && (wire.hasPrefix("1|i|") || wire.hasPrefix("1|r|")))
                #expect(encoded["editCompletionEvidence"] as? String == (kept ? wire : nil))
                #expect(result.category == category && result.detail == detail)
                #expect(result.operationID == baseline.operationID && result.nonce == baseline.nonce)
                #expect(result.failureReason == (kept ? detail + "; edit-completion=" + wire : detail))
            }
            object.removeValue(forKey: "editCompletionEvidence")
            let legacy = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(legacy == baseline)
            #expect(legacy.failureReason == detail)
        }
    }

    @Test func fieldObservationRequiresMatchingFailureAndTrace() throws {
        let drift = "edit-unverified:completion-field-role-changed:target-drift"
        for (category, detail, wire, observation, kept) in [
            ("failed", drift, "1|n|0|", "balloon-text-area", true),
            ("failed", drift, "1|n|0|", "composer-text-area", true),
            ("failed", drift, "1|n|0|i10", "composer-text-area", true),
            ("failed", drift, "1|n|0|i10r40", "composer-text-area", false),
            ("failed", drift, "1|n|0|i10r00", "composer-text-area", false),
            ("failed", drift, "1|n|0|i00", "composer-text-area", false),
            ("failed", drift, "1|n|0|i71", "composer-text-area", false),
            ("failed", drift, "1|n|0|", "composer-text-area/private", false),
            ("failed", drift, "absent", "composer-text-area", false),
            ("failed", drift, "1|i|0|i00", "balloon-text-area", false),
            ("ack", drift, "1|n|0|", "balloon-text-area", false),
            ("failed", "edit-unverified", "1|n|0|", "balloon-text-area", false)
        ] {
            let object = ["schemaVersion": 1, "category": category, "operationID": UUID().uuidString,
                "nonce": UUID().uuidString, "detail": detail, "editCompletionEvidence": wire,
                "editFieldObservation": observation] as [String: Any]
            let result = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: object))
            let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
            #expect(result.category.rawValue == category && result.detail == detail)
            #expect(encoded["editFieldObservation"] as? String == (kept ? observation : nil))
            if category == "failed", detail == drift,
               ["1|n|0|i10r40", "1|n|0|i10r00", "1|n|0|i00", "1|n|0|i71", "1|i|0|i00"].contains(wire) {
                #expect(encoded["editCompletionEvidence"] == nil)
                #expect(result.failureReason == drift)
            }
        }
    }

    @Test(arguments: [
        "completion-scan-role", "completion-rescan-predicate", "completion-field-role-unknown",
        "completion-confirm-role-changed", "completion-confirm-role-unknown",
        "completion-cancel-role-changed", "completion-cancel-role-unknown"
    ])
    func interruptedScanFailureNeverCarriesACompletedPath(_ stage: String) throws {
        let detail = "edit-unverified:\(stage):target-drift"
        let plain = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
                                   category: .failed, detail: detail)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        json["editFieldObservation"] = "composer-text-area"
        for wire in ["1|i|0|i00", "1|r|0|i70r00", "1|n|0|i00", "1|n|0|i70"] {
            json["editCompletionEvidence"] = wire
            let observed = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: json))
            #expect(observed.detail == detail && observed.category == .failed)
            #expect(observed.editCompletionEvidence?.wire == (wire == "1|n|0|i70" ? wire : nil))
            #expect(observed.editCompletionEvidence?.fieldObservation == nil)
        }
    }

    @Test func editResponseKeepsOnlyCompatibleOptionalDiagnostics() throws {
        for (category, detail, wire, retained) in [
            (WorkerResponseCategory.ack, "edit-persisted-verified", "1|n|0|i71", false),
            (.ack, "edit-persisted-verified", "1|i|0|i00", true),
            (.failed, "edit-unverified:completion-rescan-predicate:ax-failure", "1|n|0|", false),
            (.failed, "edit-unverified:completion-rescan-predicate:ax-failure", "1|n|0|i70", true),
            (.failed, "edit-unverified:completion-rescan-predicate:ax-failure", "1|r|0|i70r00", false),
            (.failed, "edit-unverified:completion-anchor:deadline-expired", "1|r|0|i70r00", true),
            (.failed, "edit-unverified:completion-anchor:cancelled", "1|i|0|i00", true),
            (.failed, "edit-unverified:completion-anchor:target-drift", "1|r|0|i70r00", false),
            (.failed, "edit-unverified:completion-wait:deadline-expired", "1|r|0|i70r00", false),
            (.failed, "edit-unverified:completion-control-parent:target-drift", "1|r|0|i70r00", false),
            (.failed, "edit-unverified:completion-field-identity:target-drift", "1|i|0|i00", false),
            (.failed, "edit-unverified:persistence:deadline-expired", "1|r|0|i70r00", true)
        ] {
            let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
                category: category, detail: detail, editCompletionEvidence: WorkerEditCompletionEvidence(wire))
            #expect(response.editCompletionEvidence?.wire == (retained ? wire : nil))
            #expect(response.category == category && response.detail == detail)
        }
    }

    @Test func recordedRescanCanExplainRefusalWithoutClaimingCompletion() throws {
        let detail = "edit-unverified:completion-rescan:target-drift"
        for (wire, kept) in [
            ("1|n|0|i70r40", true), ("1|n|0|i70r01", true), ("1|n|0|i70", true),
            ("1|n|0|i70r00", false), ("1|r|0|i70r00", false), ("1|n|0|", false)
        ] {
            let response = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
                category: .failed, detail: detail, editCompletionEvidence: WorkerEditCompletionEvidence(wire))
            let decoded = try JSONDecoder().decode(WorkerResponse.self, from: JSONEncoder().encode(response))
            #expect(decoded.editCompletionEvidence?.wire == (kept ? wire : nil))
            #expect(decoded.failureReason == (kept ? detail + "; edit-completion=" + wire : detail))
        }
    }

    @Test func enforcesInitialObservationBudgetOnCompleteHistories() throws {
        let pending = String(repeating: "i70", count: 15)
        let finalInitial = "1|i|0|" + pending + "i00"
        let finalRescan = "1|r|0|" + pending + "i70r00"
        let extraInitial = "1|i|0|" + pending + "i70i00"
        let extraPending = "1|n|0|" + pending + "i70i70"
        let baseline = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(),
            category: .ack, detail: "edit-persisted-verified")
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(baseline)) as? [String: Any])
        for wire in [finalInitial, finalRescan, extraInitial, extraPending] {
            object["editCompletionEvidence"] = wire
            let decoded = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(decoded.category == baseline.category && decoded.detail == baseline.detail)
            #expect(decoded.editCompletionEvidence?.wire == ([finalInitial, finalRescan].contains(wire) ? wire : nil))
        }
    }

    @Test func impossibleScanOrdering() {
        for wire in ["1|i|0|r00i00", "1|n|0|r00", "1|n|0|i00i70",
                     "1|n|0|i71i70", "1|n|0|i70r40i70", "1|n|0|i40r00r00"] {
            #expect(WorkerEditCompletionEvidence(wire) == nil)
        }
        for wire in ["1|n|0|", "1|n|0|i70r40", "1|i|0|i70i00", "1|r|0|i70r00",
                     "1|n|0|i70r00", "1|n|0|i71"] {
            #expect(WorkerEditCompletionEvidence(wire) != nil)
        }
    }

    @Test func stageAndOutcomeMustPermitTheRecordedHistory() throws {
        let lastInitial = "1|n|0|" + String(repeating: "i70", count: 16)
        for (category, detail, wire, keep) in [
            ("failed", "edit-unverified:completion-scan-role:ax-failure", lastInitial, false),
            ("failed", "edit-unverified:completion-rescan-role:ax-failure", lastInitial, true),
            ("failed", "edit-unverified:completion-control-parent:target-drift", "1|n|0|i70r40", false),
            ("failed", "edit-unverified:completion-wait:deadline-expired", "1|n|0|i70r40", false),
            ("failed", "edit-unverified:completion-wait:deadline-expired", "1|n|0|i00", false),
            ("failed", "edit-unverified:completion-wait:deadline-expired", "1|n|0|i71", false),
            ("failed", "edit-unverified:completion-wait:deadline-expired", "1|n|0|i70", true),
            ("failed", "edit-unverified:persistence:target-drift", "1|n|0|i71", false),
            ("failed", "edit-unverified:replacement:target-drift", "1|n|0|i70", false),
            ("failed", "edit-unverified:replacement:target-drift", "1|n|0|", true),
            ("failed", "edit-unverified:confirmation:ax-failure", "1|n|0|i70r40", false),
            ("ack", "reaction-set-changed-verified", "1|i|0|i00", false),
            ("refused", "edit-preflight-refused", "1|n|0|i70", false)
        ] {
            let object: [String: Any] = ["schemaVersion": 1, "category": category, "detail": detail,
                "operationID": UUID().uuidString, "nonce": UUID().uuidString, "editCompletionEvidence": wire]
            let result = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(result.category.rawValue == category && result.detail == detail)
            #expect(result.editCompletionEvidence?.wire == (keep ? wire : nil))
            #expect(result.failureReason == (keep ? detail + "; edit-completion=" + wire : detail))
        }
    }

    @Test func malformedEvidenceIsAbsentAndCannotChangeStatus() throws {
        let malformed: [Any] = ["", "1|i|0|", "1|r|0|r00", "1|r|0|i00r00", "1|i|0|i10",
            "1|i|0|i01", "1|i|1|i00", "1|n|1|i70", "1|n|0|i80", "1|n|0|x00",
            "1|n|0|i02", "1|i|0|r00", "1|i|0|i70r00", "1|r|0|i70i00",
            "1|r|0|r70r00", "1|r|0|i71r00", "1|r|0|i70r10", "1|r|0|i70r01",
            "1:i:0:i00", "1|n|2|", "1|i|1|" + String(repeating: "i70", count: 32),
            "2|i|0|i00", "1|i|0|i00\n", "1|n|0|é00",
            "1|n|0|" + String(repeating: "i70", count: 33),
            "1|i|0|i00/private/synthetic", String(repeating: "x", count: 4096),
            42, true, NSNull(), ["path": "initial"], ["i00"]]
        for category in [WorkerResponseCategory.ack, .failed, .refused] {
            let baseline = WorkerResponse(schemaVersion: 1, operationID: UUID(), nonce: UUID(), category: category, detail: "edit-unverified")
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(baseline)) as! [String: Any]
            for bad in malformed {
                object["editCompletionEvidence"] = bad
                let result = try JSONDecoder().decode(WorkerResponse.self, from: JSONSerialization.data(withJSONObject: object))
                #expect(result == baseline)
                #expect(result.failureReason == "edit-unverified")
            }
        }
    }
}
