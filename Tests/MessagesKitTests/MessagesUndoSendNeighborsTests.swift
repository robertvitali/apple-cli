import AppleKit
import Foundation
import Testing
@testable import MessagesKit

@Suite struct MessagesUndoSendNeighborsTests {
    private let sent: Int64 = 800_000_000_000_000_000
    private let targetText = "apple-cli-test this is a test please ignore"

    private func archive(_ text: String) -> Data {
        let body = NSMutableAttributedString(string: text)
        body.addAttribute(
            .init("__kIMMessagePartAttributeName"),
            value: NSNumber(value: 0),
            range: NSRange(location: 0, length: text.utf16.count)
        )
        return NSArchiver.archivedData(withRootObject: body)
    }

    private func fixture() throws -> ChatFixture {
        let fx = try ChatFixture()
        try fx.exec("""
            ALTER TABLE message ADD COLUMN is_sent INTEGER DEFAULT 1;
            ALTER TABLE message ADD COLUMN date_edited INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN date_retracted INTEGER DEFAULT 0;
            ALTER TABLE message ADD COLUMN message_summary_info BLOB;
            UPDATE message SET date=\(sent - 121_000_000_000);
            """)
        try insert(fx, rowid: 60, body: targetText)
        return fx
    }

    private func insert(
        _ fx: ChatFixture,
        rowid: Int64,
        body: String,
        sqlText: String? = nil,
        chat: Int64 = 3,
        date: Int64? = nil,
        outgoing: Bool = true
    ) throws {
        try fx.insertMessage(
            rowid: rowid,
            guid: "synthetic-neighbor-\(rowid)",
            text: sqlText,
            attributedBody: archive(body),
            chatRowid: chat,
            date: date ?? sent
        )
        if outgoing {
            try fx.exec("UPDATE message SET is_from_me=1 WHERE ROWID=\(rowid)")
        }
    }

    private func baseline(_ fx: ChatFixture) throws -> MessagesUndoSendTargetSnapshot.Snapshot {
        try MessagesUndoSendPreview.read(
            databasePath: fx.path,
            chat: .rowid(3),
            message: .rowid(60),
            partIndex: 0,
            gate: .init(willExecute: true, sandboxActive: false, allowedRecipients: []),
            deadline: .millisecondsFromNow(5000),
            now: { Date(timeIntervalSinceReferenceDate: 800_000_010) }
        )
    }

    private func digest(
        _ fx: ChatFixture,
        baseline: MessagesUndoSendTargetSnapshot.Snapshot
    ) throws -> Data {
        try MessagesUndoSendNeighbors.digest(
            databasePath: fx.path,
            baseline: baseline,
            deadline: .millisecondsFromNow(5000),
            isCancelled: { false }
        )
    }

    @Test(arguments: [Int64(1), 3])
    func duplicateArchivedBodyRefusesAcrossChats(chat: Int64) throws {
        let fx = try fixture()
        let target = try baseline(fx)
        try insert(fx, rowid: 61, body: targetText,
                   sqlText: "different synthetic text", chat: chat)

        #expect(throws: MessagesUndoSendNeighbors.Failure.duplicateBody) {
            try digest(fx, baseline: target)
        }
    }

    @Test func duplicateArchivedBodyWithNullSQLTextRefuses() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        try insert(fx, rowid: 61, body: targetText, chat: 1)

        #expect(throws: MessagesUndoSendNeighbors.Failure.duplicateBody) {
            try digest(fx, baseline: target)
        }
    }

    @Test func contradictoryNeighborRefuses() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        try insert(fx, rowid: 61, body: "another synthetic message",
                   sqlText: targetText, chat: 1)
        #expect(throws: MessagesUndoSendNeighbors.Failure.unavailableEvidence) {
            try digest(fx, baseline: target)
        }
    }

    @Test func consistentUnrelatedBodiesAndIncomingMessagesAreAccepted() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        try insert(fx, rowid: 61, body: "another synthetic message",
                   sqlText: "another synthetic message", chat: 1)
        try insert(fx, rowid: 62, body: targetText, outgoing: false)
        let previousBytes = try Data(contentsOf: URL(fileURLWithPath: fx.path))
        let first = try digest(fx, baseline: target)

        #expect(first.count == 32)
        #expect(try digest(fx, baseline: target) == first)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fx.path)) == previousBytes)
    }

    @Test func cutoffUsesSentDateAndIncludesTheBoundary() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        let initial = try digest(fx, baseline: target)

        try insert(fx, rowid: 61, body: targetText, chat: 1,
                   date: sent - 120_000_000_001)
        #expect(try digest(fx, baseline: target) == initial)

        try fx.exec("UPDATE message SET date=\(sent - 120_000_000_000) WHERE ROWID=61")
        #expect(throws: MessagesUndoSendNeighbors.Failure.duplicateBody) {
            try digest(fx, baseline: target)
        }
    }

    @Test func matchingPartInMultipartNeighborRefuses() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        let suffix = "another synthetic part"
        let body = NSMutableAttributedString(string: targetText + suffix)
        let key = NSAttributedString.Key("__kIMMessagePartAttributeName")
        body.addAttribute(key, value: NSNumber(value: 0),
                          range: NSRange(location: 0, length: targetText.utf16.count))
        body.addAttribute(key, value: NSNumber(value: 1),
                          range: NSRange(location: targetText.utf16.count,
                                         length: suffix.utf16.count))

        try fx.insertMessage(
            rowid: 61,
            guid: "synthetic-multipart",
            attributedBody: NSArchiver.archivedData(withRootObject: body),
            chatRowid: 1,
            date: sent
        )
        try fx.exec("UPDATE message SET is_from_me=1 WHERE ROWID=61")

        #expect(throws: MessagesUndoSendNeighbors.Failure.duplicateBody) {
            try digest(fx, baseline: target)
        }
    }

    @Test func targetRetractionPreservesEvidenceButNeighborRetractionChangesIt() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        try insert(fx, rowid: 61, body: "another synthetic message", chat: 1)
        let original = try digest(fx, baseline: target)

        try fx.exec("""
            UPDATE message SET attributedBody=NULL, text=NULL,
                date_edited=\(sent + 1), message_summary_info=x'0102'
            WHERE ROWID=60
            """)
        #expect(try digest(fx, baseline: target) == original)

        try fx.exec("""
            UPDATE message SET attributedBody=NULL, text=NULL,
                date_edited=\(sent + 1), message_summary_info=x'0102'
            WHERE ROWID=61
            """)
        #expect(try digest(fx, baseline: target) != original)
    }

    @Test func NeighborMembershipAndNewMessagesChangeEvidence() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        let empty = try digest(fx, baseline: target)

        try insert(fx, rowid: 61, body: "another synthetic message")
        let present = try digest(fx, baseline: target)
        #expect(present != empty)

        try fx.exec("UPDATE chat_message_join SET chat_id=1 WHERE message_id=61")
        let moved = try digest(fx, baseline: target)
        #expect(moved != present)

        try fx.exec("INSERT INTO message_attachment_join VALUES (61,10)")
        #expect(try digest(fx, baseline: target) != moved)
    }

    @Test func unavailableArchivedEvidenceRefuses() throws {
        let fx = try fixture()
        let target = try baseline(fx)
        try insert(fx, rowid: 61, body: "another synthetic message")

        try fx.exec("UPDATE message SET attributedBody=x'000102' WHERE ROWID=61")
        #expect(throws: MessagesUndoSendNeighbors.Failure.unavailableEvidence) {
            try digest(fx, baseline: target)
        }

        try fx.exec("""
            UPDATE message SET attributedBody=NULL, text='synthetic text'
            WHERE ROWID=61
            """)
        #expect(throws: MessagesUndoSendNeighbors.Failure.unavailableEvidence) {
            try digest(fx, baseline: target)
        }
    }

    @Test func candidateOverflowRefuses() throws {
        let fx = try fixture()
        let target = try baseline(fx)

        try fx.exec("""
            WITH RECURSIVE ids(id) AS (
                SELECT 1000 UNION ALL SELECT id+1 FROM ids WHERE id<1256
            )
            INSERT INTO message (ROWID, guid, date, is_from_me, service, error)
            SELECT id, 'synthetic-' || id, \(sent), 1, 'iMessage', 0 FROM ids
            """)
        #expect(throws: MessagesUndoSendNeighbors.Failure.candidateLimit) {
            try digest(fx, baseline: target)
        }
    }

    @Test func cancellationAndDeadlineRefuse() throws {
        let fx = try fixture()
        let target = try baseline(fx)

        #expect(throws: WorkerProtocolError.cancelled) {
            try MessagesUndoSendNeighbors.digest(
                databasePath: fx.path,
                baseline: target,
                deadline: .millisecondsFromNow(5000),
                isCancelled: { true }
            )
        }
        #expect(throws: MessagesAXNavigationError.deadlineExpired) {
            try MessagesUndoSendNeighbors.digest(
                databasePath: fx.path,
                baseline: target,
                deadline: .millisecondsFromNow(0),
                isCancelled: { false }
            )
        }
    }
}
