import Foundation
import Testing
@testable import AppleKit
@testable import MessagesKit

@Suite struct MessagesAttachmentImageIdentityTests {
    private let targetName = "image-01234567-89AB-4DEF-8123-456789ABCDEF.heic"
    private let previousName = "previous-image.png"
    private let nextName = "following-image.png"

    private func deadline() -> WorkerDeadline {
        .millisecondsFromNow(5000)
    }

    func fixture() throws -> ChatFixture {
        let fx = try ChatFixture()
        try fx.exec("""
            ALTER TABLE attachment ADD COLUMN transfer_state INTEGER DEFAULT 5;
            ALTER TABLE message ADD COLUMN associated_message_type INTEGER DEFAULT 0;
            """)
        let images: [(Int64, String, String, String)] = [
            (60, previousName, "image/png", "public.png"),
            (61, targetName, "image/heic", "public.heic"),
            (62, nextName, "image/png", "public.png")
        ]
        for (rowid, name, mime, uti) in images {
            let guid = "synthetic-image-\(rowid)"
            let body = NSAttributedString(string: "\u{fffc}", attributes: [
                NSAttributedString.Key("__kIMMessagePartAttributeName"): NSNumber(value: 0),
                NSAttributedString.Key("__kIMFileTransferGUIDAttributeName"): guid
            ])
            try fx.insertMessage(rowid: rowid, guid: "image-message-\(rowid)",
                attributedBody: NSArchiver.archivedData(withRootObject: body),
                chatRowid: 3, date: fx.base + (rowid - 59) * 1_000_000_000,
                cacheHasAttachments: true)
            try fx.insertAttachment(rowid: rowid + 20, guid: guid, messageRowid: rowid)
            try fx.exec("""
                UPDATE attachment SET filename='~/Library/Messages/Attachments/zz/\(name)',
                    transfer_name='\(name)', mime_type='\(mime)', uti='\(uti)',
                    transfer_state=\(rowid == 61 ? 0 : 5) WHERE ROWID=\(rowid + 20);
                """)
        }
        return fx
    }

    func capture(_ fx: ChatFixture) throws -> MessagesAttachmentRetrievalRequest {
        try MessagesAttachmentTargetResolver.read(databasePath: fx.path, chat: .rowid(3),
            message: .rowid(61), partIndex: 0, sandboxPrefix: nil, deadline: deadline()).request
    }

    private func assertRefuses(after sql: String) throws {
        let fx = try fixture()
        let payload = try capture(fx)
        _ = try #require(try MessagesAttachmentImageIdentity.read(
            payload: payload, databasePath: fx.path, deadline: deadline()))
        try fx.exec(sql)
        #expect(throws: (any Error).self) {
            try MessagesAttachmentImageIdentity.read(
                payload: payload, databasePath: fx.path, deadline: deadline())
        }
    }

    @Test func uniquePendingImageHasOrderedNeighborNames() throws {
        let fx = try fixture()
        let identity = try #require(try MessagesAttachmentImageIdentity.read(
            payload: capture(fx), databasePath: fx.path, deadline: deadline()))
        #expect(identity.name == targetName)
        #expect(identity.previous == previousName)
        #expect(identity.next == nextName)
    }

    @Test func duplicateTargetBasenameInAnotherChatIsRefused() throws {
        try assertRefuses(after: """
            UPDATE attachment SET filename='~/Library/Messages/Attachments/other/\(targetName)',
                transfer_name='\(targetName)', mime_type='image/heic', uti='public.heic' WHERE ROWID=12;
            """)
    }

    @Test func ambiguousNeighborNameIsRefused() throws {
        try assertRefuses(after: """
            UPDATE attachment SET filename='~/Library/Messages/Attachments/other/\(previousName)',
                transfer_name='\(previousName)' WHERE ROWID=13;
            """)
    }

    @Test(arguments: ["INSERT INTO message_attachment_join VALUES (6,80)",
                      "INSERT INTO message_attachment_join VALUES (6,81)",
                      "INSERT INTO message_attachment_join VALUES (6,82)",
                      "UPDATE attachment SET mime_type='application/pdf' WHERE ROWID=80",
                      "UPDATE attachment SET mime_type=NULL WHERE ROWID=82"])
    func refusesNonImagesAndSharedOwners(_ change: String) throws {
        try assertRefuses(after: change)
    }

    @Test func missingFollowingNeighborIsRefused() throws {
        try assertRefuses(after: "DELETE FROM chat_message_join WHERE chat_id=3 AND message_id=62")
    }

    @Test(arguments: ["INSERT INTO message_attachment_join VALUES (61,81)",
                      "INSERT INTO chat_message_join VALUES (3,61)"])
    func duplicateMembershipIsRefused(_ sql: String) throws {
        try assertRefuses(after: sql)
    }

    @Test(arguments: ["UPDATE message SET guid='changed-message' WHERE ROWID=61",
                      "UPDATE attachment SET guid='changed-attachment' WHERE ROWID=81"])
    func changedTargetGUIDIsRefused(_ sql: String) throws {
        try assertRefuses(after: sql)
    }
}
