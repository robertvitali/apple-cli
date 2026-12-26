import Testing
import Foundation
import SQLite3
@testable import MessagesKit
import AppleKit
import TestSupport

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Builds a temp SQLite file with the chat.db columns ChatDB actually queries,
/// seeded with known rows. Lets us test the I/O-coupled filter/scoring/shaping
/// layer (where the empty-vs-nil `--contact` privacy bug lived) without touching
/// the real store. Deleted on deinit.
final class ChatFixture {
    private let scratch = ScratchDirs("messages-chatdb-fixture")
    let path: String
    let homePath: String
    /// A real file on disk, so `Attachment.exists` has a true case to prove and is not
    /// vacuously false for every row.
    let presentAttachmentPath: String
    let symlinkAttachmentPath: String
    /// Message dates are set relative to `now` so a `hours: 24` query always
    /// includes them regardless of when the test runs.
    let base: Int64

    enum UTF16Encoding: String, Sendable {
        case littleEndian = "UTF-16le"
        case bigEndian = "UTF-16be"
    }

    init(includeOptionalAttachmentColumns: Bool = true, utf16Encoding: UTF16Encoding? = nil) throws {
        let root = try scratch.directory()
        let home = root.appendingPathComponent("home", isDirectory: true)
        let attachmentDir = home.appendingPathComponent("Library/Messages/Attachments/zz",
                                                        isDirectory: true)
        try FileManager.default.createDirectory(at: attachmentDir, withIntermediateDirectories: true)
        path = root.appendingPathComponent("chat.sqlite").path
        homePath = home.path
        presentAttachmentPath = attachmentDir.appendingPathComponent("apple-cli-present.png").path
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: presentAttachmentPath))
        symlinkAttachmentPath = home.appendingPathComponent("Library/Messages/Attachments/link").path
        try FileManager.default.createSymbolicLink(atPath: symlinkAttachmentPath,
                                                   withDestinationPath: "/Volumes/example")
        base = Int64((Date().timeIntervalSince1970 - 3600 - MessageTime.appleUnixOffset) * 1_000_000_000)

        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw Err.open }
        defer { sqlite3_close(db) }

        if let utf16Encoding {
            guard sqlite3_exec(db, "PRAGMA encoding='\(utf16Encoding.rawValue)'", nil, nil, nil) == SQLITE_OK else {
                throw Err.exec("could not set fixture encoding")
            }
        }

        let optionalAttachmentColumns = includeOptionalAttachmentColumns
            ? ", is_sticker INTEGER, hide_attachment INTEGER"
            : ""
        exec(db, """
            CREATE TABLE handle(ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, display_name TEXT,
                room_name TEXT, guid TEXT, service_name TEXT, group_id TEXT, style INTEGER);
            CREATE TABLE chat_handle_join(chat_id INTEGER, handle_id INTEGER);
            CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER);
            CREATE TABLE message(ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB,
                is_from_me INTEGER, handle_id INTEGER, cache_roomnames TEXT, service TEXT,
                cache_has_attachments INTEGER, date INTEGER, error INTEGER,
                subject TEXT, balloon_bundle_id TEXT, schedule_type INTEGER DEFAULT 0, schedule_state INTEGER DEFAULT 0);
            CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY, guid TEXT, filename TEXT,
                mime_type TEXT, uti TEXT, transfer_name TEXT, total_bytes INTEGER\(optionalAttachmentColumns));
            CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER);
            """)

        // Handle 3 exists only to give the group chat a second participant; it sends no
        // messages, so no message-shaping expectation depends on it.
        exec(db, """
            INSERT INTO handle VALUES
            (1,'+12125550100','iMessage'),(2,'+12125550101','SMS'),(3,'+12125550102','iMessage');
            """)
        // Chat 3 is the 1:1 conversation with handle 1 (style 45, no display_name — exactly how
        // chat.db stores a direct conversation), so `is_group` has a real false case that still
        // carries an identifier and guid. Chat 4 is a named group with NO messages and no
        // participants, giving `last_activity` a null case and `--name`/`--limit` a second row.
        exec(db, """
            INSERT INTO chat VALUES
            (1,'chat999','Test Group','chat999','iMessage;+;chat999','iMessage','G1',43),
            (2,'chatEMPTY','','chatEMPTY','iMessage;+;chatEMPTY','iMessage','G2',43),
            (3,'+12125550100',NULL,NULL,'iMessage;-;+12125550100','iMessage',NULL,45),
            (4,'chat888','Other Group','chat888','iMessage;+;chat888','iMessage','G4',43);
            """)
        // (1,2) and (1,3): the group's two participants. (3,1): the 1:1 chat's single member —
        // it is handle 1's ONLY chat_handle_join row, so the `chatDisplayName` fallback still
        // resolves deterministically (chat 3 has no display_name, exactly as before).
        exec(db, "INSERT INTO chat_handle_join VALUES (1,2),(1,3),(3,1);")

        // Text messages (bind via exec — no blobs).
        exec(db, """
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error) VALUES
            (1,'g1','hello from friend',0,1,'iMessage',\(base),0),
            (2,'g2','my reply',1,1,'iMessage',\(base - 100),0),
            (4,'g4','group hi',0,2,'SMS',\(base - 300),0),
            (5,'g5','error message',0,1,'iMessage',\(base - 400),1);
            """)
        exec(db, "UPDATE message SET cache_roomnames='chat999' WHERE ROWID=4;")
        // MSG-2: a chat whose display_name is '' — the oracle emits NO group annotation.
        exec(db, "UPDATE message SET cache_roomnames='chatEMPTY' WHERE ROWID=5;")

        // attributedBody-only message (NULL text) — bind the blob for "decoded body".
        let blob: [UInt8] = Array("NSString".utf8) + [0x01, 0x94, 0x84, 0x01, 0x2b, 12]
            + Array("decoded body".utf8)
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO message (ROWID,guid,attributedBody,is_from_me,handle_id,service,date,error) VALUES (3,'g3',?1,0,1,'iMessage',?2,0)", -1, &stmt, nil)
        _ = blob.withUnsafeBytes { sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32(blob.count), SQLITE_TRANSIENT) }
        sqlite3_bind_text(stmt, 2, String(base - 200), -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt); sqlite3_finalize(stmt)

        // MSG-6: attachment-only — NULL text AND NULL attributedBody. Before the body-guard
        // fix this row was dropped outright. MSG-7 keeps the negative case, so the fix cannot
        // be "achieved" by deleting the guard. MSG-8 has a real join row while the cache flag
        // is 0, pinning the authoritative source of truth. MSG-11 proves a cache flag alone is
        // not enough to preserve a bodyless row because there are no file details to return.
        exec(db, """
            INSERT INTO message (ROWID,guid,is_from_me,handle_id,service,date,error,cache_has_attachments) VALUES
            (6,'g6',0,1,'iMessage',\(base - 500),0,1),
            (7,'g7',0,1,'iMessage',\(base - 600),0,0),
            (11,'g11',0,1,'iMessage',\(base - 1000),0,1);
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,cache_has_attachments) VALUES
            (8,'g8','cache miss attachment',0,1,'iMessage',\(base - 700),0,0);
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,cache_has_attachments) VALUES
            (9,'g9','path semantics attachment',0,1,'iMessage',\(base - 800),0,1);
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,cache_has_attachments) VALUES
            (10,'g10','null attachment fields',0,1,'iMessage',\(base - 900),0,1);
            """)
        // Which chat each message belongs to. Message 3 is deliberately joined to NO chat, so
        // the "no chat row → nulls, is_group false" case is real rather than assumed. Message 4
        // is in BOTH the group (chat ROWID 1) and the 1:1 chat (ROWID 3), pinning the
        // first-by-chat-ROWID rule; messages 7 and 11 are shaped away but are joined anyway so
        // the fixture matches how chat.db actually looks.
        exec(db, """
            INSERT INTO chat_message_join (chat_id, message_id) VALUES
            (3,1),(3,2),(1,4),(3,4),(2,5),(3,6),(3,7),(3,8),(3,9),(3,10),(3,11);
            """)

        // One attachment whose file is really on disk under the injected home (exists → true)
        // and one that is not, written tilde-relative the way chat.db actually stores them.
        if includeOptionalAttachmentColumns {
            exec(db, """
                INSERT INTO attachment (ROWID,guid,filename,mime_type,uti,transfer_name,total_bytes,is_sticker,hide_attachment) VALUES
                (10,'a10','~/Library/Messages/Attachments/zz/apple-cli-present.png','image/png','public.png','photo.png',3,0,0),
                (11,'a11','~/Library/Messages/Attachments/zz/apple-cli-absent.mov','video/quicktime','com.apple.quicktime-movie','clip.mov',99,1,0),
                (12,'a12','~/Library/Messages/Attachments/zz/apple-cli-doc.pdf','application/pdf','com.adobe.pdf','doc.pdf',42,0,1),
                (13,'a13','~/Library/Messages/Attachments/zz/apple-cli-cache-miss.png','image/png','public.png','cache-miss.png',8,0,0),
                (14,'a14','relative/apple-cli.png','image/png','public.png','relative.png',14,0,0),
                (15,'a15','~/Library/Messages/Attachments/zz/../zz/apple-cli-present.png','image/png','public.png','standardized.png',15,0,0),
                (16,'a16','/net/example.invalid/apple-cli.png','image/png','public.png','net.png',16,0,0),
                (17,'a17','/home/example/apple-cli.png','image/png','public.png','home.png',17,0,0),
                (19,'a19','/Network/Servers/example.invalid/apple-cli.png','image/png','public.png','network.png',19,0,0),
                (20,'a20','/Volumes/example/apple-cli.png','image/png','public.png','volume.png',20,0,0),
                (21,'a21','~/Library/Messages/Attachments/link/apple-cli.png','image/png','public.png','symlink.png',21,0,0),
                (18,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL);
                INSERT INTO message_attachment_join VALUES (6,10),(6,11),(5,12),(8,13),(9,14),(9,15),(9,16),(9,17),(9,19),(9,20),(9,21),(10,18);
                """)
        } else {
            exec(db, """
                INSERT INTO attachment (ROWID,guid,filename,mime_type,uti,transfer_name,total_bytes) VALUES
                (10,'a10','~/Library/Messages/Attachments/zz/apple-cli-present.png','image/png','public.png','photo.png',3),
                (11,'a11','~/Library/Messages/Attachments/zz/apple-cli-absent.mov','video/quicktime','com.apple.quicktime-movie','clip.mov',99),
                (12,'a12','~/Library/Messages/Attachments/zz/apple-cli-doc.pdf','application/pdf','com.adobe.pdf','doc.pdf',42),
                (13,'a13','~/Library/Messages/Attachments/zz/apple-cli-cache-miss.png','image/png','public.png','cache-miss.png',8),
                (14,'a14','relative/apple-cli.png','image/png','public.png','relative.png',14),
                (15,'a15','~/Library/Messages/Attachments/zz/../zz/apple-cli-present.png','image/png','public.png','standardized.png',15),
                (16,'a16','/net/example.invalid/apple-cli.png','image/png','public.png','net.png',16),
                (17,'a17','/home/example/apple-cli.png','image/png','public.png','home.png',17),
                (19,'a19','/Network/Servers/example.invalid/apple-cli.png','image/png','public.png','network.png',19),
                (20,'a20','/Volumes/example/apple-cli.png','image/png','public.png','volume.png',20),
                (21,'a21','~/Library/Messages/Attachments/link/apple-cli.png','image/png','public.png','symlink.png',21),
                (18,NULL,NULL,NULL,NULL,NULL,NULL);
                INSERT INTO message_attachment_join VALUES (6,10),(6,11),(5,12),(8,13),(9,14),(9,15),(9,16),(9,17),(9,19),(9,20),(9,21),(10,18);
                """)
        }
        // MSG-5 also carries an attachment: it has real text, so it is reachable by the SEARCH
        // path, which is where the two message shapes would otherwise silently diverge.
        exec(db, "UPDATE message SET cache_has_attachments=1 WHERE ROWID=5;")
    }

    deinit {
        for s in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + s) }
    }

    enum Err: Error { case open, exec(String) }
    private func exec(_ db: OpaquePointer?, _ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    func exec(_ sql: String) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw Err.open }
        defer { sqlite3_close(db) }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        defer { sqlite3_free(err) }
        guard rc == SQLITE_OK else {
            throw Err.exec(err.map { String(cString: $0) } ?? "unknown sqlite error")
        }
    }

    func insertMessage(rowid: Int64, guid: String, text: String? = nil, attributedBody: Data? = nil,
                       chatRowid: Int64, date: Int64? = nil, handleID: Int64 = 1,
                       service: String = "iMessage", cacheHasAttachments: Bool = false) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw Err.open }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO message (ROWID,guid,text,attributedBody,is_from_me,handle_id,service,date,error,cache_has_attachments)
            VALUES (?1,?2,?3,?4,0,?5,?6,?7,0,?8)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Err.exec(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rowid)
        sqlite3_bind_text(stmt, 2, guid, -1, SQLITE_TRANSIENT)
        if let text { sqlite3_bind_text(stmt, 3, text, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(stmt, 3) }
        if let attributedBody {
            attributedBody.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(attributedBody.count), SQLITE_TRANSIENT)
            }
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        sqlite3_bind_int64(stmt, 5, handleID)
        sqlite3_bind_text(stmt, 6, service, -1, SQLITE_TRANSIENT)
        if let date { sqlite3_bind_int64(stmt, 7, date) } else { sqlite3_bind_null(stmt, 7) }
        sqlite3_bind_int(stmt, 8, cacheHasAttachments ? 1 : 0)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Err.exec(String(cString: sqlite3_errmsg(db)))
        }
        try exec("INSERT INTO chat_message_join VALUES (\(chatRowid),\(rowid));")
    }

    func insertAttachment(rowid: Int64, guid: String, messageRowid: Int64) throws {
        try exec("""
            INSERT INTO attachment (ROWID,guid,filename,mime_type,uti,transfer_name,total_bytes,is_sticker,hide_attachment)
            VALUES (\(rowid),'\(guid)','~/Library/Messages/Attachments/zz/native-\(rowid).png','image/png','public.png','native-\(rowid).png',\(rowid),0,0);
            INSERT INTO message_attachment_join VALUES (\(messageRowid),\(rowid));
            UPDATE message SET cache_has_attachments=1 WHERE ROWID=\(messageRowid);
            """)
    }

    func addThreadOriginatorColumns(guid: Bool = true, part: Bool = true) throws {
        if guid {
            try exec("ALTER TABLE message ADD COLUMN thread_originator_guid;")
        }
        if part {
            try exec("ALTER TABLE message ADD COLUMN thread_originator_part;")
        }
    }

    func setThreadOriginator(rowid: Int64, guidSQL: String, partSQL: String) throws {
        try exec("""
            UPDATE message
            SET thread_originator_guid = \(guidSQL), thread_originator_part = \(partSQL)
            WHERE ROWID = \(rowid);
            """)
    }
}

private let nativePartKey = NSAttributedString.Key("__kIMMessagePartAttributeName")
private let nativeFileKey = NSAttributedString.Key("__kIMFileTransferGUIDAttributeName")

private func nativeArchive(_ text: String, _ attributes: [(NSAttributedString.Key, Any, NSRange)] = []) -> Data {
    let value = NSMutableAttributedString(string: text)
    for (key, object, range) in attributes {
        value.addAttribute(key, value: object, range: range)
    }
    return NSArchiver.archivedData(withRootObject: value)
}

private func nativeRange(_ text: String, _ needle: String, from start: Int = 0) -> NSRange {
    let ns = text as NSString
    let range = ns.range(of: needle, options: [], range: NSRange(location: start, length: ns.length - start))
    precondition(range.location != NSNotFound)
    return range
}

@Suite("ChatDB against a seeded fixture")
struct ChatDBFixtureTests {
    private func makeDB(_ fx: ChatFixture, book: AddressBook) throws -> ChatDB {
        try ChatDB(path: fx.path, book: book, copyToTemp: false, homeDirectoryForTilde: fx.homePath)
    }
    private let friendBook = AddressBook(contacts: ["12125550100": "Friend Name"])

    @Test func recentNoFilterReturnsAllNewestFirst() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)
        #expect(msgs.count == 9)
        #expect(msgs.first?.rowid == 1)            // newest first
        // 6 is the attachment-only row; 7 is body-less with nothing attached and stays dropped.
        #expect(msgs.map(\.rowid) == [1, 2, 3, 4, 5, 6, 8, 9, 10])
    }

    /// MSG-2. The oracle keeps '' in chat_mapping and filters at USE (`if group_chat_name:`),
    /// so an empty display_name produces NO group annotation. Binding Optional("") through gave
    /// the wire three states (absent / "" / name) where the oracle has two, so a consumer testing
    /// `group_name is not None` read a 1:1 message as a group message.
    @Test func emptyChatDisplayNameEmitsNoGroup() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)
        let empty = msgs.first { $0.rowid == 5 }
        #expect(empty != nil, "precondition: the empty-display-name message is in range")
        #expect(empty?.group_name == nil, "'' must be absent, not empty-string")
        // Positive control: a real display_name still comes through, so this is not just
        // suppressing every group annotation.
        #expect(msgs.first { $0.rowid == 4 }?.group_name == "Test Group")
    }

    /// Pins WHERE the truthiness filter lives. The oracle's `get_chat_mapping` KEEPS the ''
    /// entry and each consumer filters at use (`if group_chat_name:`). Moving our filter into
    /// `chatMapping()` would make every other test still pass while silently changing that
    /// public API's contract, so assert the empty entry survives the mapping.
    @Test func chatMappingKeepsEmptyDisplayNameLikeTheOracle() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        let map = db.chatMapping()
        #expect(map["chatEMPTY"] == "", "the mapping keeps ''; the FILTER belongs at the use site")
        #expect(map["chat999"] == "Test Group")
    }

    /// The SEARCH path has the identical empty-`display_name` fix as `recent`, and had NO test —
    /// reverting `ChatDB.swift`'s search-side binding left the whole suite green, with only a live
    /// corpus measurement covering it. A corpus measurement evaporates the moment the corpus
    /// changes, so pin it here too.
    @Test func searchAlsoOmitsEmptyGroupName() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let hits = db.search(term: "error", hours: 24, threshold: 0.6, match: .contains).matches
        let empty = hits.first { $0.rowid == 5 }
        #expect(empty != nil, "precondition: the empty-display-name message is a search hit")
        #expect(empty?.group_name == nil, "'' must be absent on the search path too, not empty-string")
    }

    @Test func attributedBodyDecodedInQuery() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)
        let blobMsg = msgs.first { $0.rowid == 3 }
        #expect(blobMsg?.body == "decoded body")  // NULL text → attributedBody decoded
    }

    @Test func senderResolution() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)
        #expect(msgs.first { $0.rowid == 1 }?.sender == "Friend Name") // AddressBook hit
        #expect(msgs.first { $0.rowid == 2 }?.sender == "You")          // is_from_me
        // handle 2 has no contact but is in a named chat → chat display-name fallback.
        #expect(msgs.first { $0.rowid == 4 }?.sender == "Test Group")
        #expect(msgs.first { $0.rowid == 4 }?.group_name == "Test Group")
    }

    @Test func filterByHandleRestrictsResults() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: [1], limit: 100)
        #expect(Set(msgs.map(\.rowid)) == [1, 2, 3, 5, 6, 8, 9, 10]) // handle 1 only (not the group msg)
    }

    /// The attachment-only row (NULL text, NULL attributedBody) must SURVIVE shaping. It used
    /// to be dropped by the body guard, so a caller could never see the one class of message
    /// this metadata exists for.
    @Test func attachmentOnlyMessageSurvivesWithEmptyBody() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)
        let m = msgs.first { $0.rowid == 6 }
        #expect(m != nil, "attachment-only message must not be dropped")
        #expect(m?.body == "")
        #expect(m?.has_attachments == true)
    }

    /// Negative control for the guard fix: body-less AND nothing attached is still noise and
    /// stays dropped. Without this, deleting the guard entirely would pass the test above.
    @Test func bodylessMessageWithNoAttachmentIsStillSkipped() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)
        #expect(!msgs.contains { $0.rowid == 7 })
    }

    @Test func bodylessCacheFlagOnlyMessageIsStillSkipped() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)
        #expect(!msgs.contains { $0.rowid == 11 })
    }

    @Test func attachmentMetadataIsJoinedAndOrdered() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let m = db.recent(hours: 24, handleRowIds: nil, limit: 100).first { $0.rowid == 6 }
        let atts = try #require(m?.attachments)
        #expect(atts.count == 2)
        #expect(atts.map(\.rowid) == [10, 11])              // ORDER BY a.ROWID
        #expect(atts[0].transfer_name == "photo.png")
        #expect(atts[0].mime_type == "image/png")
        #expect(atts[0].uti == "public.png")
        #expect(atts[0].total_bytes == 3)
        #expect(atts[0].is_sticker == false)
        #expect(atts[0].hide_attachment == false)
        #expect(atts[1].is_sticker == true)
        #expect(atts[1].hide_attachment == false)
        #expect(atts[0].exists == true)                     // really on disk
        #expect(atts[1].exists == false)
        // Stored tilde-relative; `path` is the usable absolute form, `filename` is verbatim.
        #expect(atts[0].filename?.hasPrefix("~/") == true)
        #expect(atts[0].path == fx.presentAttachmentPath)
        #expect(atts[1].filename?.hasPrefix("~/") == true)
        #expect(atts[1].path?.hasPrefix("~") == false)
        #expect(atts[1].path?.hasSuffix("/Library/Messages/Attachments/zz/apple-cli-absent.mov") == true)
    }

    /// A message with no attachment gets an empty array, not a missing key or a nil.
    @Test func messageWithoutAttachmentsHasEmptyArray() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let m = db.recent(hours: 24, handleRowIds: nil, limit: 100).first { $0.rowid == 1 }
        #expect(m?.attachments.isEmpty == true)
        #expect(m?.has_attachments == false)
    }

    /// The two message shapes must not diverge: a caller that finds a message by search gets
    /// the same attachment metadata as one reading it from `recent`.
    @Test func searchCarriesAttachmentsToo() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        // Message 5 has text (so it is reachable by search) AND an attachment.
        let hit = db.search(term: "error", hours: 24, threshold: 0.6, match: .contains)
            .matches.first { $0.rowid == 5 }
        let m = try #require(hit)
        #expect(m.has_attachments == true)
        #expect(m.attachments.map(\.rowid) == [12])
        #expect(m.attachments.first?.transfer_name == "doc.pdf")
        #expect(m.attachments.first?.total_bytes == 42)

        // Negative side, so this is not just "every search hit reports an attachment".
        let plain = db.search(term: "hello", hours: 24, threshold: 0.6, match: .contains)
            .matches.first { $0.rowid == 1 }
        #expect(plain?.attachments.isEmpty == true)
        #expect(plain?.has_attachments == false)
    }

    @Test func joinRowsSetHasAttachmentsEvenWhenCacheFlagIsZero() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)

        let recent = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100)
            .first { $0.rowid == 8 })
        #expect(recent.attachments.map(\.rowid) == [13])
        #expect(recent.has_attachments == true)

        let searched = try #require(db.search(term: "cache miss", hours: 24, threshold: 0.6,
                                              match: .contains).matches.first { $0.rowid == 8 })
        #expect(searched.attachments.map(\.rowid) == [13])
        #expect(searched.has_attachments == true)
    }

    @Test func attachmentLookupKeepsRowsPastTheFirstChunk() throws {
        let fx = try ChatFixture()
        let start = fx.base - 10_000
        for rowid in 1000..<1605 {
            try fx.exec("""
                INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error,cache_has_attachments)
                VALUES (\(rowid),'bulk-\(rowid)','bulk attachment \(rowid)',0,1,'iMessage',\(start - Int64(rowid)),0,1);
                INSERT INTO attachment (ROWID,guid,filename,mime_type,uti,transfer_name,total_bytes)
                VALUES (\(rowid),'bulk-att-\(rowid)','/tmp/apple-cli-bulk-\(rowid).png','image/png','public.png','bulk-\(rowid).png',1);
                INSERT INTO message_attachment_join VALUES (\(rowid),\(rowid));
                """)
        }

        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 700)
        let beforeBoundary = try #require(msgs.first { $0.rowid == 1499 })
        let afterBoundary = try #require(msgs.first { $0.rowid == 1500 })
        let final = try #require(msgs.first { $0.rowid == 1604 })
        #expect(beforeBoundary.attachments.map(\.rowid) == [1499])
        #expect(afterBoundary.attachments.map(\.rowid) == [1500])
        #expect(final.attachments.map(\.rowid) == [1604])
    }

    @Test func attachmentPathsAreAbsoluteStandardizedAndSafelyProbed() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msg = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100)
            .first { $0.rowid == 9 })
        let byRow = Dictionary(uniqueKeysWithValues: msg.attachments.map { ($0.rowid, $0) })

        let relative = try #require(byRow[14])
        #expect(relative.path == nil)
        #expect(relative.exists == nil)

        let standardized = try #require(byRow[15])
        #expect(standardized.path == fx.presentAttachmentPath)
        #expect(standardized.exists == true)

        let net = try #require(byRow[16])
        #expect(net.path == "/net/example.invalid/apple-cli.png")
        #expect(net.exists == nil)

        let home = try #require(byRow[17])
        #expect(home.path == "/home/example/apple-cli.png")
        #expect(home.exists == nil)

        let network = try #require(byRow[19])
        #expect(network.path == "/Network/Servers/example.invalid/apple-cli.png")
        #expect(network.exists == nil)

        let volume = try #require(byRow[20])
        #expect(volume.path == "/Volumes/example/apple-cli.png")
        #expect(volume.exists == nil)

        let symlink = try #require(byRow[21])
        #expect(symlink.path == fx.symlinkAttachmentPath + "/apple-cli.png")
        #expect(symlink.exists == nil)
    }

    @Test func combiningMarkAfterHomeOrRootSeparatorKeepsTheDisplayPath() throws {
        let fx = try ChatFixture()
        let leaf = "\u{301}fixture"
        let present = URL(fileURLWithPath: fx.homePath).appendingPathComponent(leaf)
        try Data([1]).write(to: present)
        try fx.exec("UPDATE attachment SET filename='~/\(leaf)' WHERE ROWID=15")
        try fx.exec("UPDATE attachment SET filename='/\(leaf)' WHERE ROWID=16")
        var db = try makeDB(fx, book: friendBook)
        let message = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100).first { $0.rowid == 9 })
        let homeFile = try #require(message.attachments.first { $0.rowid == 15 })
        #expect(homeFile.path == present.path)
        #expect(homeFile.exists == true)
        let absolute = try #require(message.attachments.first { $0.rowid == 16 })
        #expect(absolute.path == "/" + leaf)
        #expect(absolute.exists == nil)
    }

    @Test(arguments: ["/var", "/tmp"])
    func knownSystemAliasProbesMissingCombiningMarkLeaf(alias: String) throws {
        let fx = try ChatFixture()
        let path = alias + "/\u{301}apple-cli-test-" + UUID().uuidString
        try fx.exec("UPDATE attachment SET filename='\(path)' WHERE ROWID=15")
        var db = try ChatDB(path: fx.path, book: friendBook, copyToTemp: false, homeDirectoryForTilde: alias)
        let message = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100).first { $0.rowid == 9 })
        let attachment = try #require(message.attachments.first { $0.rowid == 15 })
        #expect(attachment.path == path)
        #expect(attachment.exists == false)
    }

    @Test func embeddedNULPreservesRawAttachmentFilenameWithoutProbingItsPrefix() throws {
        let fx = try ChatFixture()
        try fx.exec("UPDATE attachment SET filename=filename || char(0) || 'suffix' WHERE ROWID=15")
        var db = try makeDB(fx, book: friendBook)
        let message = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100).first { $0.rowid == 9 })
        let attachment = try #require(message.attachments.first { $0.rowid == 15 })
        #expect(attachment.filename == "~/Library/Messages/Attachments/zz/../zz/apple-cli-present.png\0suffix")
        #expect(attachment.path == nil)
        #expect(attachment.exists == nil)
    }

    @Test func attachmentExistenceRefusesSymlinkBeforeCombiningMark() throws {
        let fx = try ChatFixture()
        let home = URL(fileURLWithPath: fx.homePath)
        let root = home.appendingPathComponent("Library/Messages/Attachments")
        let leaf = "\u{301}present"
        try Data([1]).write(to: home.appendingPathComponent(leaf))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: home)
        try fx.exec("UPDATE attachment SET filename='~/Library/Messages/Attachments/linked/\(leaf)' WHERE ROWID=21")
        var db = try makeDB(fx, book: friendBook)
        let msg = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100).first { $0.rowid == 9 })
        let attachment = try #require(msg.attachments.first { $0.rowid == 21 })
        #expect(attachment.path == root.path + "/linked/" + leaf)
        #expect(attachment.exists == nil)
    }

    @Test func nullAttachmentFieldsSurviveTheSQLPath() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msg = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100)
            .first { $0.rowid == 10 })
        let att = try #require(msg.attachments.first)
        #expect(att.rowid == 18)
        #expect(att.guid == nil)
        #expect(att.filename == nil)
        #expect(att.path == nil)
        #expect(att.exists == nil)
        #expect(att.mime_type == nil)
        #expect(att.uti == nil)
        #expect(att.transfer_name == nil)
        #expect(att.total_bytes == nil)
        #expect(att.is_sticker == nil)
        #expect(att.hide_attachment == nil)
        #expect(msg.has_attachments == true)
    }

    @Test func olderAttachmentSchemaStillReturnsJoinedRows() throws {
        let fx = try ChatFixture(includeOptionalAttachmentColumns: false)
        var db = try makeDB(fx, book: friendBook)
        let msg = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100)
            .first { $0.rowid == 6 })

        #expect(msg.attachments.map(\.rowid) == [10, 11])
        #expect(msg.attachments.allSatisfy { $0.is_sticker == nil })
        #expect(msg.attachments.allSatisfy { $0.hide_attachment == nil })
    }

    @Test func missingAttachmentMetadataColumnsStillReturnJoinedRows() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            DROP TABLE attachment;
            CREATE TABLE attachment(ROWID INTEGER PRIMARY KEY);
            INSERT INTO attachment VALUES (10),(11);
            """)
        var db = try makeDB(fx, book: friendBook)
        let msg = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100)
            .first { $0.rowid == 6 })

        #expect(msg.has_attachments == true)
        #expect(msg.attachments.map(\.rowid) == [10, 11])
        #expect(msg.attachments.allSatisfy { $0.guid == nil })
        #expect(msg.attachments.allSatisfy { $0.filename == nil })
        #expect(msg.attachments.allSatisfy { $0.total_bytes == nil })
    }

    @Test func missingAttachmentJoinCapabilityReturnsNoMetadata() throws {
        let fx = try ChatFixture()
        try fx.exec("DROP TABLE message_attachment_join;")
        var db = try makeDB(fx, book: friendBook)
        let msg = try #require(db.recent(hours: 24, handleRowIds: nil, limit: 100)
            .first { $0.rowid == 5 })

        #expect(msg.has_attachments == true)
        #expect(msg.attachments.isEmpty)
    }

    /// REGRESSION: an empty (non-nil) filter must return NOTHING, not leak all
    /// conversations. This is the critic's CRITICAL finding.
    @Test func emptyFilterReturnsNothing() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        #expect(db.recent(hours: 24, handleRowIds: [], limit: 100).isEmpty)
    }

    @Test func searchExactSubstringScores1() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let r = db.search(term: "hello", hours: 24, threshold: 0.6, match: .fuzzy)
        #expect(r.matches.contains { $0.rowid == 1 && $0.score == 1.0 })
    }

    @Test func searchDecodesAttributedBody() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let r = db.search(term: "decoded", hours: 24, threshold: 0.6, match: .contains)
        #expect(r.matches.contains { $0.rowid == 3 }) // found via decoded attributedBody
    }

    @Test func availabilityDetectsIMessage() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        let a = db.availability(recipient: "+12125550100")
        #expect(a.available)                 // handle 1 = iMessage, errors(1) < text_count(4)
        #expect(a.service == "iMessage")
    }

    @Test func availabilitySmsFallbackForUnknownNumber() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        let a = db.availability(recipient: "+12125550199") // no history
        #expect(!a.available)
        #expect(a.service == "SMS")          // has digits → SMS fallback
    }

    @Test func namedChatsListsGroup() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        let chats = db.namedChats()
        // Chat 2's display_name is '' and chat 3 (the 1:1) has none, so only the two named
        // groups are listed — in chat-ROWID order, which the filters must not disturb.
        #expect(chats.map(\.display_name) == ["Test Group", "Other Group"])
        #expect(chats.first?.chat_identifier == "chat999")
    }

    // MARK: - Chat identity

    /// Every message says which chat it came from. The three cases that matter are a 1:1
    /// conversation (identifier + guid, `is_group` false), a group (`style` 43 → `is_group`
    /// true), and a message joined to no chat at all (nulls, and still NOT a group).
    @Test func recentCarriesChatIdentity() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)

        let direct = try #require(msgs.first { $0.rowid == 1 })
        #expect(direct.chat_identifier == "+12125550100")
        #expect(direct.chat_guid == "iMessage;-;+12125550100")
        #expect(direct.is_group == false)

        // Message 4 is joined to the group (chat ROWID 1) AND the 1:1 chat (ROWID 3); the
        // lowest chat ROWID wins, so a multi-chat row cannot report the wrong conversation.
        let group = try #require(msgs.first { $0.rowid == 4 })
        #expect(group.chat_identifier == "chat999")
        #expect(group.chat_guid == "iMessage;+;chat999")
        #expect(group.is_group == true)

        let orphan = try #require(msgs.first { $0.rowid == 3 })
        #expect(orphan.chat_identifier == nil)
        #expect(orphan.chat_guid == nil)
        #expect(orphan.is_group == false)
    }

    /// The two message shapes must not diverge — the same reasoning as `searchCarriesAttachmentsToo`.
    @Test func searchCarriesChatIdentity() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)

        // Message 5 sits in the '' -display-name group: `group_name` stays absent (the oracle's
        // shape) while `is_group` still reports the truth, which is the point of the new field.
        let grouped = try #require(db.search(term: "error", hours: 24, threshold: 0.6, match: .contains)
            .matches.first { $0.rowid == 5 })
        #expect(grouped.is_group == true)
        #expect(grouped.chat_identifier == "chatEMPTY")
        #expect(grouped.chat_guid == "iMessage;+;chatEMPTY")
        #expect(grouped.group_name == nil)

        let direct = try #require(db.search(term: "hello", hours: 24, threshold: 0.6, match: .contains)
            .matches.first { $0.rowid == 1 })
        #expect(direct.is_group == false)
        #expect(direct.chat_identifier == "+12125550100")
    }

    /// A NAMED group reached through search. Every other search test hits the ''-display-name
    /// chat, so the search path's `group_name` assignment had no coverage — and this is the case
    /// where `group_name` and `is_group` should agree rather than diverge.
    @Test func searchReportsBothNameAndIdentityForANamedGroup() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let hit = try #require(db.search(term: "group hi", hours: 24, threshold: 0.6, match: .contains)
            .matches.first { $0.rowid == 4 })
        #expect(hit.group_name == "Test Group")
        #expect(hit.is_group == true)
        #expect(hit.chat_identifier == "chat999")
    }

    /// A chat.db that cannot answer "which chat is this message in?" degrades to nulls rather
    /// than failing the read outright — the posture the attachment join already takes.
    @Test func missingChatJoinYieldsNullChatIdentity() throws {
        let fx = try ChatFixture()
        try fx.exec("DROP TABLE chat_message_join;")
        var db = try makeDB(fx, book: friendBook)
        let msgs = db.recent(hours: 24, handleRowIds: nil, limit: 100)

        #expect(msgs.count == 9, "the read still succeeds")
        #expect(msgs.allSatisfy { $0.chat_identifier == nil && $0.chat_guid == nil && !$0.is_group })
        // …and `--direct-only` cannot silently swallow the whole store when the schema is the
        // thing that is missing: nothing is KNOWN to be a group, so nothing is excluded.
        #expect(db.recent(hours: 24, handleRowIds: nil, limit: 100, directOnly: db.resolveDirectOnly(requested: true)).count == 9)
    }

    /// The guard both `--direct-only` and the identity fields hang off must be the SAME one.
    ///
    /// `missingChatJoinYieldsNullChatIdentity` above cannot prove this: it drops the whole
    /// `chat_message_join` table, which every candidate guard rejects identically. This case
    /// keeps the join table and removes only `chat.style`, which is exactly where the two guards
    /// disagree — and under the weaker one `directOnlyPredicate` referenced a column that no
    /// longer exists, SQLite failed the whole statement, `try?` swallowed it, and
    /// `recent(directOnly:)` returned ZERO rows while reporting nothing wrong.
    @Test func directOnlyIsGatedOnTheSameCapabilityAsTheIdentityFields() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            DROP TABLE chat;
            CREATE TABLE chat(ROWID INTEGER PRIMARY KEY, chat_identifier TEXT, display_name TEXT,
                room_name TEXT, guid TEXT, service_name TEXT, group_id TEXT);
            INSERT INTO chat (ROWID, chat_identifier, display_name, room_name, guid, service_name, group_id)
            VALUES (1,'chat999','Test Group','chat999','iMessage;+;chat999','iMessage','G1');
            """)
        var db = try makeDB(fx, book: friendBook)

        let unfiltered = db.recent(hours: 24, handleRowIds: nil, limit: 100).map(\.rowid)
        #expect(unfiltered == [1, 2, 3, 4, 5, 6, 8, 9, 10], "precondition: the read still works")
        // The store cannot classify a chat, so nothing is KNOWN to be a group and nothing is
        // excluded. Returning [] here is the regression this pins.
        #expect(db.recent(hours: 24, handleRowIds: nil, limit: 100, directOnly: db.resolveDirectOnly(requested: true)).map(\.rowid)
            == unfiltered)
        #expect(db.canIdentifyChats() == false)
        // …and the fields degrade in step with the filter, rather than one working alone.
        #expect(db.recent(hours: 24, handleRowIds: nil, limit: 100)
            .allSatisfy { $0.chat_identifier == nil && !$0.is_group })
    }

    // MARK: - --direct-only

    @Test func recentDirectOnlyExcludesGroupChatMessages() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let all = db.recent(hours: 24, handleRowIds: nil, limit: 100).map(\.rowid)
        let direct = db.recent(hours: 24, handleRowIds: nil, limit: 100, directOnly: db.resolveDirectOnly(requested: true)).map(\.rowid)

        #expect(all == [1, 2, 3, 4, 5, 6, 8, 9, 10])
        // 4 and 5 are the two group-chat messages; 3 has no chat row and is NOT a group, so it
        // survives — the filter drops group chats, not "everything it cannot classify".
        #expect(direct == [1, 2, 3, 6, 8, 9, 10])
    }

    /// The filter runs in SQL, before `LIMIT`, so a caller asking for N direct messages gets N —
    /// not N minus however many group messages happened to be newer.
    @Test func recentDirectOnlyFillsTheRequestedLimit() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        #expect(db.recent(hours: 24, handleRowIds: nil, limit: 4, directOnly: db.resolveDirectOnly(requested: true)).map(\.rowid)
            == [1, 2, 3, 6])
        // Same limit unfiltered stops at 4, proving the group rows really were in the way.
        #expect(db.recent(hours: 24, handleRowIds: nil, limit: 4).map(\.rowid) == [1, 2, 3, 4])
    }

    /// `--direct-only` composes with the handle filter rather than replacing it. The two
    /// clauses are built into one WHERE, and the handle filter is the one carrying positional
    /// binds — so a mistake here shows up as wrong rows, not as a compile error.
    @Test func recentDirectOnlyComposesWithTheHandleFilter() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        // Handle 2's only message is the group one, so the two filters together match nothing…
        #expect(db.recent(hours: 24, handleRowIds: [2], limit: 100).map(\.rowid) == [4])
        #expect(db.recent(hours: 24, handleRowIds: [2], limit: 100, directOnly: db.resolveDirectOnly(requested: true)).isEmpty)
        // …while handle 1's messages are all 1:1 and survive both.
        #expect(db.recent(hours: 24, handleRowIds: [1], limit: 100, directOnly: db.resolveDirectOnly(requested: true)).map(\.rowid)
            == [1, 2, 3, 6, 8, 9, 10])
    }

    @Test func searchDirectOnlyExcludesGroupChatMessages() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        #expect(db.search(term: "error", hours: 24, threshold: 0.6, match: .contains)
            .matches.contains { $0.rowid == 5 })
        #expect(db.search(term: "error", hours: 24, threshold: 0.6, match: .contains, directOnly: db.resolveDirectOnly(requested: true))
            .matches.isEmpty)
        // Positive control: a 1:1 hit is untouched by the flag.
        #expect(db.search(term: "hello", hours: 24, threshold: 0.6, match: .contains, directOnly: db.resolveDirectOnly(requested: true))
            .matches.map(\.rowid) == [1])
    }

    // MARK: - chats: activity, participants, filters

    @Test func namedChatsCarryLastActivityAndParticipants() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        let chats = db.namedChats()

        let group = try #require(chats.first { $0.chat_identifier == "chat999" })
        // Message 4 is the group's only message, so it is the newest one.
        #expect(group.last_activity_timestamp == fx.base - 300)
        #expect(group.last_activity == MessageTime.date(fromRaw: fx.base - 300))
        #expect(group.participants == ["+12125550101", "+12125550102"])  // handle-ROWID order

        // A named chat with no messages and no recorded members: nulls and an EMPTY array,
        // never a missing value.
        let quiet = try #require(chats.first { $0.chat_identifier == "chat888" })
        #expect(quiet.last_activity == nil)
        #expect(quiet.last_activity_timestamp == nil)
        #expect(quiet.participants.isEmpty)
    }

    @Test func namedChatsNameFilterIsCaseInsensitiveSubstring() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        #expect(db.namedChats(nameFilter: "oTHer").map(\.display_name) == ["Other Group"])
        #expect(db.namedChats(nameFilter: "group").map(\.display_name) == ["Test Group", "Other Group"])
        #expect(db.namedChats(nameFilter: "nothing-matches-this").isEmpty)
        // An empty filter is not a filter — it must not silently match nothing.
        #expect(db.namedChats(nameFilter: "").count == 2)
    }

    @Test func namedChatsLimitCapsResultsWithoutReordering() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        #expect(db.namedChats(limit: 1).map(\.display_name) == ["Test Group"])
        #expect(db.namedChats(limit: 10).count == 2)
        // The limit applies AFTER the name filter, not to the pre-filter row set.
        #expect(db.namedChats(nameFilter: "group", limit: 1).map(\.display_name) == ["Test Group"])
    }

    // MARK: - Exact reads

    @Test func exactConversationsListDirectNamedAndUnnamedGroups() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let page = try db.exactConversations(limit: 100, order: .desc, cursor: nil)

        #expect(page.items.map(\.chat_rowid).contains(3)) // direct chat
        #expect(page.items.map(\.chat_rowid).contains(1)) // named group
        #expect(page.items.map(\.chat_rowid).contains(2)) // unnamed/empty-display group
        let direct = try #require(page.items.first { $0.chat_rowid == 3 })
        #expect(direct.chat_identifier == "+12125550100")
        #expect(direct.is_group == false)
        let unnamed = try #require(page.items.first { $0.chat_rowid == 2 })
        #expect(unnamed.display_name == "")
        #expect(unnamed.is_group == true)
    }

    @Test func exactHistoryUsesSelectedMultichatMembership() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)

        let direct = try db.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: nil)
        let multichat = try #require(direct.items.first { $0.rowid == 4 })
        #expect(multichat.selected_chat_rowid == 3)
        #expect(multichat.chat_guid == "iMessage;-;+12125550100")
        #expect(multichat.is_group == false)

        let group = try db.exactHistory(chat: .rowid(1), limit: 100, order: .desc, cursor: nil)
        let sameMessage = try #require(group.items.first { $0.rowid == 4 })
        #expect(sameMessage.selected_chat_rowid == 1)
        #expect(sameMessage.chat_guid == "iMessage;+;chat999")
        #expect(sameMessage.is_group == true)
    }

    @Test func exactGetRequiresMessageMembershipInSelectedChat() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)

        let (_, message) = try db.exactGet(chat: .rowid(3), message: .rowid(4))
        #expect(message.selected_chat_rowid == 3)

        do {
            _ = try db.exactGet(chat: .rowid(1), message: .rowid(1))
            Issue.record("message 1 is not in chat 1")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.notFound)
        }
    }

    @Test func exactSelectorsRefuseDifferentBytesUnderPermissiveCollations() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            ALTER TABLE chat RENAME COLUMN guid TO original_guid;
            ALTER TABLE chat ADD COLUMN guid TEXT COLLATE NOCASE;
            UPDATE chat SET guid=original_guid;
            ALTER TABLE message RENAME COLUMN guid TO original_guid;
            ALTER TABLE message ADD COLUMN guid TEXT COLLATE RTRIM;
            UPDATE message SET guid=original_guid;
            """)
        var db = try makeDB(fx, book: friendBook)
        let chat = "iMessage;-;+12125550100"
        let (found, message) = try db.exactGet(chat: .guid(chat), message: .guid("g1"))
        #expect(found.rowid == 3 && message.rowid == 1)
        #expect {
            try db.exactHistory(chat: .guid(chat.uppercased()), limit: 1, order: .desc, cursor: nil)
        } throws: { ($0 as? AppleError)?.type == AppleErrorType.notFound }
        #expect {
            try db.exactGet(chat: .rowid(3), message: .guid("g1 "))
        } throws: { ($0 as? AppleError)?.type == AppleErrorType.notFound }
        #expect {
            try db.exactReactionInspect(chat: .guid(chat.uppercased()), message: .guid("g1"))
        } throws: { ($0 as? AppleError)?.type == AppleErrorType.notFound }
        #expect {
            try db.exactGet(chat: .guid(chat + "\0suffix"), message: .rowid(1))
        } throws: { ($0 as? AppleError)?.type == AppleErrorType.validation }
        #expect {
            try db.exactGet(chat: .rowid(3), message: .guid("g1\0suffix"))
        } throws: { ($0 as? AppleError)?.type == AppleErrorType.validation }
    }

    @Test func historyCursorRefusesByteDistinctChatGUIDAtSameRowid() throws {
        let fx = try ChatFixture()
        try fx.exec("UPDATE chat SET guid='iMessage;-;caf\u{e9}' WHERE ROWID=3")
        var db = try makeDB(fx, book: friendBook)
        let first = try db.exactHistory(chat: .rowid(3), limit: 1, order: .asc, cursor: nil)
        let cursor = try #require(first.nextCursor)
        try fx.exec("UPDATE chat SET guid='iMessage;-;cafe\u{301}' WHERE ROWID=3")
        var reopened = try makeDB(fx, book: friendBook)
        #expect {
            try reopened.exactHistory(chat: .rowid(3), limit: 1, order: .asc, cursor: cursor)
        } throws: { ($0 as? AppleError)?.message == "cursor is for a different conversation" }
    }

    @Test func exactReadsRejectDuplicateGUIDsInsteadOfPickingFirstRow() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            INSERT INTO chat VALUES
            (90,'duplicate','Duplicate','duplicate','iMessage;+;chat999','iMessage','GD',43);
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error)
            VALUES (90,'g1','duplicate guid',0,1,'iMessage',\(fx.base - 2000),0);
            INSERT INTO chat_message_join VALUES (3,90);
            """)
        var db = try makeDB(fx, book: friendBook)

        do {
            _ = try db.exactHistory(chat: .guid("iMessage;+;chat999"), limit: 10, order: .desc, cursor: nil)
            Issue.record("duplicate chat GUID must fail")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.validation)
        }

        do {
            _ = try db.exactGet(chat: .rowid(3), message: .guid("g1"))
            Issue.record("duplicate message GUID must fail")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.validation)
        }
    }

    @Test func exactHistoryIsolatesIdenticalBodiesAcrossChats() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error) VALUES
            (20,'same-20','identical synthetic body',0,1,'iMessage',\(fx.base - 20),0),
            (21,'same-21','identical synthetic body',0,2,'iMessage',\(fx.base - 21),0);
            INSERT INTO chat_message_join VALUES (3,20),(1,21);
            """)
        var db = try makeDB(fx, book: friendBook)

        #expect(try db.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: nil)
            .items.filter { $0.body == "identical synthetic body" }.map(\.rowid) == [20])
        #expect(try db.exactHistory(chat: .rowid(1), limit: 100, order: .desc, cursor: nil)
            .items.filter { $0.body == "identical synthetic body" }.map(\.rowid) == [21])
    }

    @Test func exactReadsKeepDistinctStoredGUIDsAndRejectReboundCursor() throws {
        let fx = try ChatFixture()
        var original = try makeDB(fx, book: friendBook)
        let page = try original.exactHistory(chat: .rowid(3), limit: 1, order: .asc, cursor: nil)
        let cursor = try #require(page.nextCursor)
        let markedChat = "\u{feff}iMessage;-;+12125550100"
        let markedMessage = "\u{feff}g2"
        try fx.exec("""
            UPDATE chat SET guid='\(markedChat)' WHERE ROWID=3;
            UPDATE message SET guid='\(markedMessage)' WHERE ROWID=1;
            """)
        var current = try makeDB(fx, book: friendBook)
        let (chat, first) = try current.exactGet(chat: .rowid(3), message: .rowid(1))
        let (_, second) = try current.exactGet(chat: .rowid(3), message: .guid("g2"))
        #expect(chat.guid == markedChat)
        #expect(first.message_guid == markedMessage)
        #expect(second.rowid == 2 && second.message_guid == "g2")
        #expect(throws: AppleError.self) {
            try current.exactHistory(chat: .rowid(3), limit: 1, order: .asc, cursor: cursor)
        }

        let all = try current.exactHistory(chat: .rowid(3), limit: 100, order: .asc, cursor: nil)
        let marked = try current.exactHistory(chat: .rowid(3), limit: 1, order: .asc, cursor: nil)
        let markedCursor = try #require(marked.nextCursor)
        let rest = try current.exactHistory(chat: .rowid(3), limit: 100, order: .asc, cursor: markedCursor)
        #expect(marked.items.count == 1 && !rest.items.isEmpty)
        #expect((marked.items + rest.items).map(\.rowid) == all.items.map(\.rowid))
        #expect(rest.nextCursor == nil)
    }

    @Test func exactHistoryKeepsBodylessAndUndecodableRowsHonest() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            INSERT INTO message (ROWID,guid,attributedBody,is_from_me,handle_id,service,date,error)
            VALUES (22,'bad-body',x'00010203',0,1,'iMessage',\(fx.base - 22),0);
            INSERT INTO chat_message_join VALUES (3,22);
            """)
        var db = try makeDB(fx, book: friendBook)
        let messages = try db.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: nil).items

        let bodyless = try #require(messages.first { $0.rowid == 7 })
        #expect(bodyless.body == nil)
        #expect(bodyless.body_availability.status == "empty")

        let undecodable = try #require(messages.first { $0.rowid == 22 })
        #expect(undecodable.body == nil)
        #expect(undecodable.body_availability.status == "unavailable")

        let attached = try #require(messages.first { $0.rowid == 6 })
        #expect(attached.body == "")
        #expect(attached.body_availability.reason == "bodyless attachment row")
        #expect(attached.native_parts == nil)
        #expect(attached.native_parts_available == false)
        #expect(attached.native_parts_reason == "absent-blob")
    }

    @Test func exactNativePartsDistinguishAbsentCorruptAndKnownEmptyBlobs() throws {
        let fx = try ChatFixture()
        try fx.insertMessage(rowid: 23, guid: "known-empty-native", attributedBody: nativeArchive("plain"),
                             chatRowid: 3, date: fx.base - 23)
        try fx.insertMessage(rowid: 24, guid: "corrupt-native", attributedBody: Data([0x00, 0x01, 0x02]),
                             chatRowid: 3, date: fx.base - 24)
        var db = try makeDB(fx, book: friendBook)
        let messages = try db.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: nil).items

        let absent = try #require(messages.first { $0.rowid == 6 })
        #expect(absent.native_parts_available == false)
        #expect(absent.native_parts_reason == "absent-blob")
        #expect(absent.native_parts == nil)

        let knownEmpty = try #require(messages.first { $0.rowid == 23 })
        #expect(knownEmpty.native_parts_available == true)
        #expect(knownEmpty.native_parts_reason == "empty-known")
        #expect(knownEmpty.native_parts == [])

        let corrupt = try #require(messages.first { $0.rowid == 24 })
        #expect(corrupt.native_parts_available == false)
        #expect(corrupt.native_parts_reason != "absent-blob")
        #expect(corrupt.native_parts == nil)
    }

    @Test func exactThreadOriginatorDistinguishesMissingSchemaFromNoLinkage() throws {
        let missing = try ChatFixture()
        var missingDB = try makeDB(missing, book: friendBook)
        let (_, missingMessage) = try missingDB.exactGet(chat: .rowid(3), message: .rowid(1))
        #expect(missingMessage.thread_originator == ChatDB.ExactThreadOriginator(
            available: false, reason: "missing-schema", message_guid: nil,
            raw_part: nil, native_part: nil
        ))

        let oneColumn = try ChatFixture()
        try oneColumn.addThreadOriginatorColumns(guid: true, part: false)
        var oneColumnDB = try makeDB(oneColumn, book: friendBook)
        let (_, oneColumnMessage) = try oneColumnDB.exactGet(chat: .rowid(3), message: .rowid(1))
        #expect(oneColumnMessage.thread_originator.reason == "missing-schema")
        #expect(oneColumnMessage.thread_originator.available == false)

        let present = try ChatFixture()
        try present.addThreadOriginatorColumns()
        try present.setThreadOriginator(rowid: 2, guidSQL: "''", partSQL: "''")
        var presentDB = try makeDB(present, book: friendBook)
        let (_, nulls) = try presentDB.exactGet(chat: .rowid(3), message: .rowid(1))
        #expect(nulls.thread_originator == ChatDB.ExactThreadOriginator(
            available: true, reason: "no-linkage", message_guid: nil,
            raw_part: nil, native_part: nil
        ))
        let (_, empties) = try presentDB.exactGet(chat: .rowid(3), message: .rowid(2))
        #expect(empties.thread_originator == nulls.thread_originator)
    }

    @Test func exactThreadOriginatorParsesValidAndPartialMetadataOnGetAndHistory() throws {
        let fx = try ChatFixture()
        try fx.addThreadOriginatorColumns()
        try fx.insertMessage(rowid: 60, guid: "thread-zero", text: "thread zero",
                             chatRowid: 3, date: fx.base - 60)
        try fx.insertMessage(rowid: 61, guid: "thread-nonzero", text: "thread nonzero",
                             chatRowid: 3, date: fx.base - 61)
        try fx.insertMessage(rowid: 62, guid: "thread-partial-guid", text: "thread partial guid",
                             chatRowid: 3, date: fx.base - 62)
        try fx.insertMessage(rowid: 63, guid: "thread-partial-part", text: "thread partial part",
                             chatRowid: 3, date: fx.base - 63)
        try fx.setThreadOriginator(rowid: 60, guidSQL: "'origin-zero'", partSQL: "'0'")
        try fx.setThreadOriginator(rowid: 61, guidSQL: "'origin-nonzero'", partSQL: "'12:opaque:suffix'")
        try fx.setThreadOriginator(rowid: 62, guidSQL: "'origin-only'", partSQL: "NULL")
        try fx.setThreadOriginator(rowid: 63, guidSQL: "NULL", partSQL: "'5:suffix'")
        var db = try makeDB(fx, book: friendBook)

        let (_, zero) = try db.exactGet(chat: .rowid(3), message: .rowid(60))
        #expect(zero.thread_originator == ChatDB.ExactThreadOriginator(
            available: true, reason: "available", message_guid: "origin-zero",
            raw_part: "0", native_part: 0
        ))

        let history = try db.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: nil).items
        let nonzero = try #require(history.first { $0.rowid == 61 })
        #expect(nonzero.thread_originator == ChatDB.ExactThreadOriginator(
            available: true, reason: "available", message_guid: "origin-nonzero",
            raw_part: "12:opaque:suffix", native_part: 12
        ))
        let partialGUID = try #require(history.first { $0.rowid == 62 })
        #expect(partialGUID.thread_originator == ChatDB.ExactThreadOriginator(
            available: false, reason: "partial", message_guid: "origin-only",
            raw_part: nil, native_part: nil
        ))
        let partialPart = try #require(history.first { $0.rowid == 63 })
        #expect(partialPart.thread_originator == ChatDB.ExactThreadOriginator(
            available: false, reason: "partial", message_guid: nil,
            raw_part: "5:suffix", native_part: nil
        ))
    }

    @Test func exactThreadOriginatorRejectsSentinelMalformedAndWrongSQLiteTypes() throws {
        let fx = try ChatFixture()
        try fx.addThreadOriginatorColumns()
        let cases: [(rowid: Int64, guid: String, guidSQL: String, partSQL: String, reason: String, rawPart: String?)] = [
            (70, "thread-sentinel", "'origin-sentinel'", "'18446744073709551615:suffix'", "unsupported-part-marker", "18446744073709551615:suffix"),
            (71, "thread-int-overflow", "'origin-int-overflow'", "'9223372036854775808'", "malformed", "9223372036854775808"),
            (72, "thread-uint-overflow", "'origin-uint-overflow'", "'18446744073709551616'", "malformed", "18446744073709551616"),
            (73, "thread-sign", "'origin-sign'", "'-1'", "malformed", "-1"),
            (74, "thread-whitespace", "'origin-whitespace'", "' 1'", "malformed", " 1"),
            (75, "thread-unicode-digit", "'origin-unicode-digit'", "'١'", "malformed", "١"),
            (76, "thread-leading-zero", "'origin-leading-zero'", "'01'", "malformed", "01"),
            (77, "thread-empty-prefix", "'origin-empty-prefix'", "':suffix'", "malformed", ":suffix"),
            (78, "thread-plus", "'origin-plus'", "'+1'", "malformed", "+1"),
            (79, "thread-trailing-whitespace", "'origin-trailing-whitespace'", "'1 '", "malformed", "1 "),
            (80, "thread-decimal", "'origin-decimal'", "'1.0'", "malformed", "1.0"),
            (81, "thread-integer-guid", "7", "'1'", "malformed", "1"),
            (82, "thread-integer-part", "'origin-integer-part'", "7", "malformed", nil),
            (83, "thread-real-part", "'origin-real-part'", "7.5", "malformed", nil),
            (84, "thread-blob-part", "'origin-blob-part'", "X'31'", "malformed", nil),
        ]
        for (rowid, guid, _, _, _, _) in cases {
            try fx.insertMessage(rowid: rowid, guid: guid, text: guid, chatRowid: 3, date: fx.base - rowid)
        }
        for (rowid, _, guidSQL, partSQL, _, _) in cases {
            try fx.setThreadOriginator(rowid: rowid, guidSQL: guidSQL, partSQL: partSQL)
        }
        var db = try makeDB(fx, book: friendBook)
        let history = try db.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: nil).items

        for (rowid, _, _, _, reason, rawPart) in cases {
            let message = try #require(history.first { $0.rowid == rowid })
            #expect(message.thread_originator.available == false)
            #expect(message.thread_originator.reason == reason)
            #expect(message.thread_originator.native_part == nil)
            #expect(message.thread_originator.raw_part == rawPart)
        }
    }

    @Test func exactNativePartsPreserveBodyColumnAndExposeArchivedUTF16Ranges() throws {
        let fx = try ChatFixture()
        let archivedText = "Archived Alice text"
        let blob = nativeArchive(archivedText, [
            (nativePartKey, NSNumber(value: 3), nativeRange(archivedText, "Alice"))
        ])
        try fx.insertMessage(rowid: 60, guid: "native-body-precedence", text: "body column wins",
                             attributedBody: blob, chatRowid: 3, date: fx.base - 60)
        var db = try makeDB(fx, book: friendBook)

        let (_, got) = try db.exactGet(chat: .rowid(3), message: .rowid(60))
        #expect(got.body == "body column wins")
        #expect(got.body_availability.status == "available")
        #expect(got.native_parts_available == true)
        #expect(got.native_parts_reason == "available")
        #expect(got.native_parts == [
            ChatDB.ExactNativePart(index: 3,
                                   utf16_ranges: [.init(location: 9, length: 5)],
                                   attachment_guid: nil)
        ])

        let history = try db.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: nil).items
        let fromHistory = try #require(history.first { $0.rowid == 60 })
        #expect(fromHistory.native_parts == got.native_parts)
        #expect(fromHistory.native_parts_available == got.native_parts_available)
        #expect(fromHistory.native_parts_reason == got.native_parts_reason)
    }

    @Test func exactNativePartsPreserveDiscontiguousRangesAndAttachmentGUIDs() throws {
        let fx = try ChatFixture()
        let text = "Alice \u{fffc} Alice"
        let firstAlice = nativeRange(text, "Alice")
        let secondAlice = nativeRange(text, "Alice", from: firstAlice.location + firstAlice.length)
        let objectReplacement = nativeRange(text, "\u{fffc}")
        let blob = nativeArchive(text, [
            (nativePartKey, NSNumber(value: 4), firstAlice),
            (nativePartKey, NSNumber(value: 4), secondAlice),
            (nativePartKey, NSNumber(value: 5), objectReplacement),
            (nativeFileKey, "native-guid-second", objectReplacement)
        ])
        try fx.insertMessage(rowid: 62, guid: "native-discontiguous", attributedBody: blob,
                             chatRowid: 3, date: fx.base - 62)
        try fx.insertAttachment(rowid: 82, guid: "native-guid-second", messageRowid: 62)
        try fx.insertAttachment(rowid: 81, guid: "native-guid-first", messageRowid: 62)
        var db = try makeDB(fx, book: friendBook)

        let (_, message) = try db.exactGet(chat: .rowid(3), message: .rowid(62))
        #expect(message.attachments.map { $0.guid ?? "" } == ["native-guid-first", "native-guid-second"])
        #expect(message.native_parts == [
            ChatDB.ExactNativePart(index: 4,
                                   utf16_ranges: [.init(location: 0, length: 5), .init(location: 8, length: 5)],
                                   attachment_guid: nil),
            ChatDB.ExactNativePart(index: 5,
                                   utf16_ranges: [.init(location: 6, length: 1)],
                                   attachment_guid: "native-guid-second")
        ])
    }

    @Test func exactHistorySortsMixedDateUnitsAndExtremeTimestamps() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error) VALUES
            (30,'seconds-date','seconds date',0,1,'iMessage',100,0),
            (31,'nanos-date','nanos date',0,1,'iMessage',100000000000,0),
            (32,'min-date','min date',0,1,'iMessage',-9223372036854775808,0),
            (33,'overflow-seconds','overflow seconds',0,1,'iMessage',9999999999,0),
            (34,'null-date','null date',0,1,'iMessage',NULL,0),
            (35,'large-seconds','large seconds',0,1,'iMessage',9223372037,0);
            INSERT INTO chat_message_join VALUES (3,30),(3,31),(3,32),(3,33),(3,34),(3,35);
            """)
        var db = try makeDB(fx, book: friendBook)

        let asc = try db.exactHistory(chat: .rowid(3), limit: 100, order: .asc, cursor: nil).items
        #expect(asc.first?.rowid == 34) // NULL dates are explicit and deterministic.
        #expect(asc.contains { $0.rowid == 32 && $0.date != nil })
        #expect(asc.first { $0.rowid == 33 }?.normalized_seconds == 9_999_999_999)
        #expect(asc.first { $0.rowid == 33 }?.normalized_nanoseconds == 0)
        #expect(asc.first { $0.rowid == 30 }?.normalized_seconds == 100)
        #expect(asc.first { $0.rowid == 31 }?.normalized_seconds == 100)
        #expect(asc.first { $0.rowid == 31 }?.normalized_nanoseconds == 0)
        #expect(asc.firstIndex(where: { $0.rowid == 35 })! < asc.firstIndex(where: { $0.rowid == 33 })!)
    }

    @Test func exactHistoryCursorReachesNullDateTail() throws {
        let fx = try ChatFixture()
        try fx.exec("""
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error) VALUES
            (40,'null-a','null a',0,1,'iMessage',NULL,0),
            (41,'null-b','null b',0,1,'iMessage',NULL,0);
            INSERT INTO chat_message_join VALUES (3,40),(3,41);
            """)
        var db = try makeDB(fx, book: friendBook)
        var cursor: String?
        var seen: [Int64] = []
        var priorCursors: Set<String> = []
        for _ in 0 ..< 20 {
            let page = try db.exactHistory(chat: .rowid(3), limit: 2, order: .desc, cursor: cursor)
            seen.append(contentsOf: page.items.map(\.rowid))
            cursor = page.nextCursor
            if let cursor {
                #expect(priorCursors.insert(cursor).inserted, "cursor pagination must make progress")
            } else {
                break
            }
        }
        #expect(cursor == nil, "cursor pagination must terminate")
        #expect(seen.contains(40))
        #expect(seen.contains(41))
    }

    @Test func exactHistoryCursorExcludesLaterBackdatedInserts() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let first = try db.exactHistory(chat: .rowid(3), limit: 1, order: .desc, cursor: nil)
        let cursor = try #require(first.nextCursor)
        try fx.exec("""
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error)
            VALUES (99,'later-backdated','later backdated',0,1,'iMessage',\(fx.base - 50_000),0);
            INSERT INTO chat_message_join VALUES (3,99);
            """)
        var afterInsert = try makeDB(fx, book: friendBook)
        let next = try afterInsert.exactHistory(chat: .rowid(3), limit: 100, order: .desc, cursor: cursor)
        #expect(!next.items.contains { $0.rowid == 99 })
    }

    @Test func exactConversationsCursorExcludesLaterNewChats() throws {
        let fx = try ChatFixture()
        var db = try makeDB(fx, book: friendBook)
        let first = try db.exactConversations(limit: 1, order: .desc, cursor: nil)
        let cursor = try #require(first.nextCursor)
        try fx.exec("""
            INSERT INTO chat VALUES
            (99,'later-chat','Later Group','later-chat','iMessage;+;later-chat','iMessage','G99',43);
            """)
        var afterInsert = try makeDB(fx, book: friendBook)
        let next = try afterInsert.exactConversations(limit: 100, order: .desc, cursor: cursor)
        #expect(!next.items.contains { $0.chat_rowid == 99 })
    }

    @Test func exactHistoryRefusesOversizedCursorFromStoredChatGUID() throws {
        let fx = try ChatFixture()
        let hugeGUID = "iMessage;-;+" + String(repeating: "x", count: 5000)
        try fx.exec("""
            INSERT INTO chat VALUES
            (77,'oversized-chat','Oversized Synthetic','oversized-chat','\(hugeGUID)','iMessage','G77',45);
            INSERT INTO message (ROWID,guid,text,is_from_me,handle_id,service,date,error) VALUES
            (77,'oversized-cursor-a','oversized cursor a',0,1,'iMessage',\(fx.base - 77),0),
            (78,'oversized-cursor-b','oversized cursor b',0,1,'iMessage',\(fx.base - 78),0);
            INSERT INTO chat_message_join VALUES (77,77),(77,78);
            """)
        var db = try makeDB(fx, book: friendBook)

        do {
            _ = try db.exactHistory(chat: .rowid(77), limit: 1, order: .desc, cursor: nil)
            Issue.record("oversized stored chat GUID must not emit an unusable cursor")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.upstream)
            #expect(error.message.contains("oversized pagination cursor"))
        }
    }

    @Test func exactReadsFailOnMissingRequiredSchema() throws {
        let fx = try ChatFixture()
        try fx.exec("DROP TABLE chat_message_join;")
        var db = try makeDB(fx, book: friendBook)

        do {
            _ = try db.exactConversations(limit: 10, order: .desc, cursor: nil)
            Issue.record("missing join table must fail exact reads")
        } catch let error as AppleError {
            #expect(error.type == AppleErrorType.upstream)
        }
    }

    @Test func handleRowIdLookupTriesPhoneVariants() throws {
        let fx = try ChatFixture()
        let db = try makeDB(fx, book: friendBook)
        // stored as +12125550100; a bare 10-digit query must still resolve via variants.
        #expect(db.handleRowIds(forPhone: "2125550100") == [1])
    }
}

@Suite("AddressBook seeded")
struct AddressBookSeededTests {
    @Test func nameForHandlePhoneAndCountryCode() {
        let book = AddressBook(contacts: ["12125550100": "Alice"])
        #expect(book.nameForHandle("+1 (212) 555-0100") == "Alice")
        #expect(book.nameForHandle("2125550100") == "Alice") // 10-digit → adds country code
    }

    @Test func nameForHandleEmail() {
        let book = AddressBook(contacts: ["bob@example.com": "Bob"])
        #expect(book.nameForHandle("Bob@Example.com") == "Bob") // case-insensitive
    }

    @Test func nameForHandleMiss() {
        #expect(AddressBook().nameForHandle("+12125550199") == nil)
    }

    @Test func findByNameRanksAndDedups() {
        let book = AddressBook(
            contacts: ["12125550110": "Jane Doe", "12125550111": "Jane Doe",
                       "12125550112": "Bobby Tables"],
            details: [:])
        let matches = book.findByName("Jane")
        // Both "Jane Doe" numbers score 0.95 (exact token); deduped by phone,
        // deterministic order by phone asc.
        #expect(matches.count == 2)
        #expect(matches.allSatisfy { abs($0.score - 0.95) < 1e-9 })
        #expect(matches.map(\.phone) == ["12125550110", "12125550111"])
    }
}
