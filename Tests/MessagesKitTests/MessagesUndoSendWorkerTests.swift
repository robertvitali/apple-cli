import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite struct MessagesUndoSendWorkerTests {
    private typealias Snapshot = MessagesUndoSendTargetSnapshot.Snapshot
    private typealias PostSnapshot = MessagesUndoSendPostSnapshot.Snapshot

    private let sent: Int64 = 800_000_000_000_000_000
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_010)
    private let text = "apple-cli-test this is a test please ignore"
    private let neighborDigest = Data(repeating: 1, count: 32)
    private let changedDigest = Data(repeating: 2, count: 32)

    private func archive(_ body: String) -> Data {
        let attributed = NSMutableAttributedString(string: body)
        attributed.addAttribute(
            .init("__kIMMessagePartAttributeName"),
            value: NSNumber(value: 0),
            range: NSRange(location: 0, length: body.utf16.count))
        return NSArchiver.archivedData(withRootObject: attributed)
    }

    private func marker(for body: String) throws -> Data {
        let fields: [String: Any] = [
            "rp": [0],
            "otr": ["0": ["lo": 0, "le": body.utf16.count]]
        ]
        return try PropertyListSerialization.data(
            fromPropertyList: fields, format: .binary, options: 0)
    }

    private func snapshot(body: String? = nil) throws -> Snapshot {
        let body = body ?? text
        let observation = MessagesUndoSendObservation.Snapshot(
            identity: .init(
                chatRowid: 3, chatGUID: "synthetic-chat", chatStyle: 45,
                messageRowid: 60, messageGUID: "synthetic-undo",
                sentDateRaw: sent, participantHandles: ["alice@example.com"]),
            hasExclusiveChatMembership: true,
            isFromMe: .value(1),
            isSent: .value(1),
            schedule: .init(type: .value(0), state: .value(0)),
            error: .value(0),
            dateEdited: .value(0),
            dateRetracted: .value(0),
            serviceUTF8: .value(Data("iMessage".utf8)),
            balloonBundleUTF8: .null,
            subjectUTF8: .null,
            textUTF8: .null,
            attributedBody: .value(archive(body)),
            summaryInfo: .null)

        let part = try MessagesUndoSendPart.resolve(
            observation, partIndex: 0, deadline: .millisecondsFromNow(5000))
        return .init(
            part: part, attachments: [], selectedAttachment: nil, canVerifyBaseline: true)
    }

    private func unchanged(_ before: Snapshot) -> PostSnapshot {
        .init(observation: before.part.observation, attachments: before.attachments)
    }

    private func retracted(_ before: Snapshot, withMarker: Bool = true) throws -> PostSnapshot {
        let original = before.part.observation
        let observation = MessagesUndoSendObservation.Snapshot(
            identity: original.identity,
            hasExclusiveChatMembership: original.hasExclusiveChatMembership,
            isFromMe: original.isFromMe,
            isSent: original.isSent,
            schedule: original.schedule,
            error: original.error,
            dateEdited: .value(sent + 1),
            dateRetracted: original.dateRetracted,
            serviceUTF8: original.serviceUTF8,
            balloonBundleUTF8: original.balloonBundleUTF8,
            subjectUTF8: original.subjectUTF8,
            textUTF8: .null,
            attributedBody: .null,
            summaryInfo: withMarker ? .value(try marker(for: before.part.fullText)) : .null)
        return .init(observation: observation, attachments: [])
    }

    @Test func acknowledgesOnlyAfterValidatedSubmissionAndPersistedRetraction() throws {
        let before = try snapshot()
        let after = try retracted(before)
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        var reads = 0
        var neighborReads = 0
        var postReads = 0
        var submissions = 0
        var pauses = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in
                reads += 1
                return before
            },
            readPost: { _ in
                postReads += 1
                #expect(submissions == 1)
                return postReads == 1 ? unchanged(before) : after
            },
            neighbors: { baseline, _ in
                #expect(MessagesUndoSendRevalidation.matches(before, baseline))
                neighborReads += 1
                return neighborDigest
            },
            perform: { _, _, validate in
                try validate()
                try validate()
                try validate()
                submissions += 1
            },
            now: { now },
            pause: { _ in pauses += 1 })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .ack)
        #expect(result.detail == "undo-send-persisted-verified")
        #expect(reads == 4)
        #expect(neighborReads == 6)
        #expect(postReads == 2)
        #expect(submissions == 1)
        #expect(pauses == 1)
    }

    @Test(arguments: [1, 2, 3, 4], [false, true])
    func targetOrNeighborDriftStopsAtEveryEffectBoundary(
        failingCheck: Int, neighborDrift: Bool
    ) throws {
        let before = try snapshot()
        let changed = try snapshot(body: "synthetic replacement")
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        var reads = 0
        var neighborReads = 0
        var completedEffects = 0
        var postReads = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in
                reads += 1
                return !neighborDrift && reads == failingCheck ? changed : before
            },
            readPost: { _ in
                postReads += 1
                return unchanged(before)
            },
            neighbors: { _, _ in
                neighborReads += 1
                return neighborDrift && neighborReads == failingCheck
                    ? changedDigest : neighborDigest
            },
            perform: { _, _, validate in
                for _ in 0..<3 {
                    try validate()
                    completedEffects += 1
                }
            },
            now: { now },
            pause: { _ in Issue.record("Unexpected persistence wait") })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .failed)
        #expect(result.detail == "undo-send-unverified")
        #expect(completedEffects == max(0, failingCheck - 2))
        #expect(reads == failingCheck)
        #expect(postReads == 0)
    }

    @Test(arguments: [false, true])
    func expiryOrCancellationDuringNeighborInspectionStopsNextEffect(
        cancelled: Bool
    ) throws {
        let before = try snapshot()
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        var clock = now
        var cancellation = false
        var neighborReads = 0
        var effects = 0
        var postReads = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in before },
            readPost: { _ in
                postReads += 1
                return unchanged(before)
            },
            neighbors: { _, _ in
                neighborReads += 1
                if neighborReads == 3 {
                    if cancelled {
                        cancellation = true
                    } else {
                        clock = now.addingTimeInterval(120)
                    }
                }
                return neighborDigest
            },
            perform: { _, _, validate in
                for _ in 0..<3 {
                    try validate()
                    effects += 1
                }
            },
            now: { clock },
            isCancelled: { cancellation },
            pause: { _ in Issue.record("Unexpected persistence wait") })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .failed)
        #expect(effects == 1)
        #expect(postReads == 0)
        #expect(neighborReads == 3)
    }

    @Test func expiredDeadlineStopsBeforeAnyReadOrEffect() throws {
        let before = try snapshot()
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in
                Issue.record("Unexpected baseline read")
                return before
            },
            readPost: { _ in
                Issue.record("Unexpected post-action read")
                return unchanged(before)
            },
            neighbors: { _, _ in
                Issue.record("Unexpected neighbor read")
                return neighborDigest
            },
            perform: { _, _, _ in Issue.record("Unexpected native action") },
            now: { now },
            pause: { _ in Issue.record("Unexpected persistence wait") })

        #expect(sequence.run(deadline: .millisecondsFromNow(0)).category == .failed)
    }

    @Test func throwingSubmissionNeverRetriesOrAcknowledges() throws {
        let before = try snapshot()
        let after = try retracted(before)
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        var submissions = 0
        var postReads = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in before },
            readPost: { _ in
                postReads += 1
                return after
            },
            neighbors: { _, _ in neighborDigest },
            perform: { _, _, validate in
                try validate()
                submissions += 1
                throw MessagesAXNavigationError.axFailure
            },
            now: { now },
            pause: { _ in Issue.record("Unexpected persistence wait") })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .failed)
        #expect(result.detail == "undo-send-unverified")
        #expect(submissions == 1)
        #expect(postReads == 0)
    }

    @Test func unchangedPersistenceHasABoundedWait() throws {
        let before = try snapshot()
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        var submissions = 0
        var postReads = 0
        var neighborReads = 0
        var pauses = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in before },
            readPost: { _ in
                postReads += 1
                return unchanged(before)
            },
            neighbors: { _, _ in
                neighborReads += 1
                return neighborDigest
            },
            perform: { _, _, validate in
                try validate()
                submissions += 1
            },
            now: { now },
            pause: { duration in
                #expect(duration > 0 && duration <= 50_000_000)
                pauses += 1
            })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .failed)
        #expect(submissions == 1)
        #expect(postReads == 60)
        #expect(neighborReads == 62)
        #expect(pauses == 59)
    }

    @Test(arguments: [false, true])
    func changedPostconditionOrNeighborDriftCannotBePolledAway(
        neighborDrift: Bool
    ) throws {
        let before = try snapshot()
        let malformed = try retracted(before, withMarker: false)
        let verified = try retracted(before)
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        var submissions = 0
        var postReads = 0
        var pauses = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in before },
            readPost: { _ in
                postReads += 1
                return postReads == 1 && !neighborDrift ? malformed : verified
            },
            neighbors: { _, _ in
                neighborDrift && postReads == 1 ? changedDigest : neighborDigest
            },
            perform: { _, _, validate in
                try validate()
                submissions += 1
            },
            now: { now },
            pause: { _ in pauses += 1 })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .failed)
        #expect(result.detail == "undo-send-unverified")
        #expect(submissions == 1)
        #expect(postReads == 1)
        #expect(pauses == 0)
    }

    @Test(arguments: [false, true])
    func cancellationDuringPersistedVerificationPreventsAcknowledgment(
        cancelDuringNeighborRead: Bool
    ) throws {
        let before = try snapshot()
        let after = try retracted(before)
        let request = try MessagesUndoSendRequest(before, neighbors: neighborDigest)

        var cancelled = false
        var submitted = false
        var postReads = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: { _ in before },
            readPost: { _ in
                postReads += 1
                if !cancelDuringNeighborRead {
                    cancelled = true
                }
                return after
            },
            neighbors: { _, _ in
                if submitted && cancelDuringNeighborRead {
                    cancelled = true
                }
                return neighborDigest
            },
            perform: { _, _, validate in
                try validate()
                submitted = true
            },
            now: { now },
            isCancelled: { cancelled },
            pause: { _ in Issue.record("Unexpected persistence wait") })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .failed)
        #expect(submitted)
        #expect(postReads == 1)
    }

    @Test func syntheticStoreRetractionRequiresRealPersistedMarker() throws {
        let fx = try ChatFixture()
        try fx.insertMessage(
            rowid: 60,
            guid: "synthetic-undo",
            attributedBody: archive(text),
            chatRowid: 3,
            date: sent,
            cacheHasAttachments: false)

        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER;
            ALTER TABLE message ADD COLUMN date_edited INTEGER;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET is_sent=1,date_edited=0,date_retracted=0;
            UPDATE message SET date=799000000000000000+ROWID WHERE ROWID<>60;
            UPDATE message SET is_from_me=1,text=NULL,error=0,schedule_type=0,
                schedule_state=0,subject=NULL WHERE ROWID=60;
            """)

        func read(_ deadline: WorkerDeadline) throws -> Snapshot {
            try MessagesUndoSendPreview.read(
                databasePath: fx.path,
                chat: .rowid(3),
                message: .rowid(60),
                partIndex: 0,
                gate: .init(willExecute: true, sandboxActive: false, allowedRecipients: []),
                deadline: deadline,
                now: { now })
        }

        func readNeighbors(_ baseline: Snapshot, _ deadline: WorkerDeadline) throws -> Data {
            try MessagesUndoSendNeighbors.digest(
                databasePath: fx.path,
                baseline: baseline,
                deadline: deadline,
                isCancelled: { false })
        }

        let before = try read(.millisecondsFromNow(5000))
        let digest = try readNeighbors(before, .millisecondsFromNow(5000))
        let request = try MessagesUndoSendRequest(before, neighbors: digest)
        let markerHex = try marker(for: text).map { String(format: "%02x", $0) }.joined()

        var submissions = 0
        var postReads = 0

        let sequence = MessagesUndoSendWorkerSequence(
            payload: request,
            read: read,
            readPost: { bounded in
                postReads += 1
                return try MessagesUndoSendPostSnapshot.read(
                    databasePath: fx.path,
                    chat: .rowid(3),
                    message: .rowid(60),
                    deadline: bounded)
            },
            neighbors: readNeighbors,
            perform: { _, _, validate in
                try validate()
                try validate()
                try validate()
                submissions += 1

                try fx.exec("""
                    UPDATE message SET text=NULL,attributedBody=NULL,
                        date_edited=\(sent + 1),
                        message_summary_info=X'\(markerHex)'
                    WHERE ROWID=60;
                    """)
            },
            now: { now },
            pause: { _ in Issue.record("Unexpected persistence wait") })

        let result = sequence.run(deadline: .millisecondsFromNow(5000))

        #expect(result.category == .ack)
        #expect(result.detail == "undo-send-persisted-verified")
        #expect(submissions == 1)
        #expect(postReads == 1)

        let observed = try MessagesUndoSendPostSnapshot.read(
            databasePath: fx.path,
            chat: .rowid(3),
            message: .rowid(60),
            deadline: .millisecondsFromNow(5000))

        #expect(try MessagesUndoSendTransition.assess(
            before: before,
            after: observed,
            deadline: .millisecondsFromNow(5000)) == .verified)

        #expect(try readNeighbors(before, .millisecondsFromNow(5000)) == digest)
    }
}
