import AppleKit
import ArgumentParser
import Darwin
import Foundation
import SQLite3
import TestSupport
import Testing

@testable import MessagesKit

// The journal permits one active lease per process.
@Suite(.serialized)
struct MessageEventWatchIntegrationTests {
  private let scratch = ScratchDirs("messages-watch-resume")

  // The test host shares its lifetime peak with every other suite. Give each
  // synthetic watch its own reading, right at the allowed production limit.
  func fixtureBudget() -> MessageEventMemoryBudget {
    MessageEventMemoryBudget(peak: { 512 << 20 })
  }

  @Test func memoryBudgetChecksImmediatelyAndSamplesEvery256Checkpoints() throws {
    let cap = 512 << 20
    try MessageEventMemoryBudget(peak: { cap }).check()
    for peak in [nil, 0, cap + 1] as [Int?] {
      #expect(throws: MessageEventMemoryBudget.Failure.processMemory) {
        try MessageEventMemoryBudget(peak: { peak }).check()
      }
    }

    var samples = 0
    let budget = MessageEventMemoryBudget(peak: {
      samples += 1
      return samples == 1 ? cap : cap + 1
    })
    for _ in 0..<255 { try budget.checkpoint() }
    #expect(samples == 0)
    try budget.checkpoint()
    #expect(samples == 1)
    for _ in 0..<255 { try budget.checkpoint() }
    #expect(samples == 1)
    #expect(throws: MessageEventMemoryBudget.Failure.processMemory) {
      try budget.checkpoint()
    }
    #expect(samples == 2)
  }

  @Test func precommitMemoryLimitRollsBackAndResumesFromOriginalCursor() throws {
    let root = try scratch.directory()
    let physical = try #require(realpath(root.path, nil))
    defer { free(physical) }
    let parent = String(cString: physical)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
    let registry = try MessageEventWatchRegistry(parent: parent, name: "streams")
    let storage = try MessageEventWatchStorage(source: parent + "/source.sqlite", registry: registry)
    var source: OpaquePointer?
    let rc = sqlite3_open(storage.source, &source)
    defer { if let source { sqlite3_close(source) } }
    try #require(rc == SQLITE_OK)
    func execute(_ sql: String) throws {
      try #require(sqlite3_exec(source, sql, nil, nil, nil) == SQLITE_OK)
    }
    try execute("""
      PRAGMA journal_mode=WAL;
      CREATE TABLE chat(guid TEXT UNIQUE);
      CREATE TABLE message(guid TEXT UNIQUE, text TEXT);
      CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER, UNIQUE(chat_id,message_id));
      INSERT INTO chat VALUES ('fixture-chat');
      INSERT INTO message VALUES ('fixture-message','old');
      INSERT INTO chat_message_join VALUES (1,1);
      """)

    let frames = root.appendingPathComponent("frames.ndjson")
    try Data().write(to: frames)
    let output = try FileHandle(forWritingTo: frames)
    defer { try? output.close() }
    let cap = 512 << 20
    var originalCursor: MessageEventCursor?
    try Start.run(storage: storage, filter: MessageEventFilter(conversations: nil),
                  output: output.fileDescriptor, deadline: nil, memory: fixtureBudget()) { lease, cursor, _ in
      originalCursor = cursor
      let journal = try SQLiteReader(path: registry.journal(cursor.stream), directOpen: .walAware)
      func rows(_ sql: String) throws -> [[String: SQLiteReader.Row.Value]] {
        try journal.rows(sql).map(\.values)
      }
      let meta = try rows("SELECT generation,head,state_digest FROM meta")
      let baseline = try rows("SELECT * FROM baseline ORDER BY id")
      try #require(meta.count == 1 && meta[0]["head"] == .integer(0))
      try #require(baseline.count == 1)
      // Refuse continued polling after either kind of rollback, without
      // obscuring terminal outcomes that already require the caller to stop.
      func limitedCapture(_ injected: Error? = nil) throws -> String {
        var samples = 0
        let memory = MessageEventMemoryBudget(peak: {
          samples += 1
          return samples == 1 ? cap : cap + 1
        })
        var checks = 0
        let guarded = try MessageEventWatchStorage(source: storage.source, registry: registry) { _ in
          checks += 1
          if checks == 3, let injected { throw injected }
        }
        return try Capture.run(storage: guarded, stream: cursor.stream, milliseconds: 30000,
                               lease: lease, mode: .poll, memory: memory)
      }
      func unchanged() throws {
        #expect(try rows("SELECT generation,head,state_digest FROM meta") == meta)
        #expect(try rows("SELECT * FROM baseline ORDER BY id") == baseline)
        #expect(try rows("SELECT sequence FROM events").isEmpty)
      }
      #expect(try limitedCapture(ContinuityFailure.sourceReset) == "sourceReset")
      #expect(try limitedCapture(SQLiteReadTransaction.Failure.deadline) == "deadline")
      #expect(throws: MessageEventMemoryBudget.Failure.processMemory) { try limitedCapture() }
      try unchanged()
      #expect(throws: MessageEventMemoryBudget.Failure.processMemory) {
        try limitedCapture(ContinuityFailure.observationGap)
      }
      try unchanged()
      try execute("UPDATE message SET text='changed' WHERE rowid=1")
      #expect(throws: MessageEventMemoryBudget.Failure.processMemory) { try limitedCapture() }
      try unchanged()

      // A failed rollback must trigger recovery even when the original
      // failure was the memory check immediately before commit.
      var samples = 0
      var rollbackAttempted = false
      let precommitLimit = MessageEventMemoryBudget(peak: {
        samples += 1
        return samples == 1 ? cap : cap + 1
      })
      let recovery = try Capture.run(
        storage: storage, stream: cursor.stream, milliseconds: 30000, lease: lease,
        mode: .poll, memory: precommitLimit, rollback: { journal in
          rollbackAttempted = true
          #expect(journal.head == 1)
          #expect(journal.intended != nil)
          throw Failure.sqlite(SQLITE_IOERR)
        })
      #expect(samples == 2 && rollbackAttempted)
      #expect(recovery == "old-consistent")
      try unchanged()

      try #require(try Capture.run(
        storage: storage, stream: cursor.stream, milliseconds: 30000, lease: lease,
        mode: .poll, memory: MessageEventMemoryBudget(peak: { cap })) == "success")
    }

    let cursor = try #require(originalCursor)
    let streamID = try #require(UUID(uuidString: cursor.stream.rawValue))
    let resumedLease = try RecoveryLease.acquire(root: registry.path, streamID: streamID)
    let length = try output.offset()
    var replaySamples = 0
    let overBudget = MessageEventMemoryBudget(peak: {
      replaySamples += 1
      return replaySamples == 1 ? cap : cap + 1
    })
    #expect(throws: MessageEventMemoryBudget.Failure.processMemory) {
      _ = try Replay.deliver(registry: registry, cursor: cursor, mode: .replay,
                             output: output.fileDescriptor, milliseconds: 30000, lease: resumedLease,
                             memory: overBudget)
    }
    #expect(try output.offset() == length)
    let head = try Replay.deliver(registry: registry, cursor: cursor, mode: .replay,
                                  output: output.fileDescriptor, milliseconds: 30000, lease: resumedLease,
                                  memory: fixtureBudget())
    #expect(head == 1)
    let lines = try Data(contentsOf: frames).split(separator: 10)
    try #require(lines.count == 2)
    let envelope = try #require(try JSONSerialization.jsonObject(with: Data(lines[1])) as? [String: Any])
    let data = try #require(envelope["data"] as? [String: Any])
    let event = try #require(data["event"] as? [String: Any])
    #expect(data["delivery_mode"] as? String == "replay")
    #expect(event["sequence"] as? String == "1")
    #expect(event["change_categories"] as? [String] == ["content"])
    #expect(event["conversation_guid"] as? String == "fixture-chat")
    #expect(event["message_guid"] as? String == "fixture-message")
  }

  @Test func denseCaptureResumesAfterReaderReleasesJournal() throws {
    try checkUpperCacheWait(releaseReader: true, afterBaseline: true)
  }

  @Test func denseCaptureDeadlinePreservesInitializedJournal() throws {
    try checkUpperCacheWait(releaseReader: false, afterBaseline: true)
  }

  @Test func initialMembershipStoresTheAbsentAttachmentState() throws {
    try checkInitialAttachmentState(schemaAvailable: true)
    try checkInitialAttachmentState(schemaAvailable: false)
  }

  @Test func initialJournalLimitsItsCacheAfterAReaderReleases() throws {
    try checkInitialCache(briefReader: false)
    try checkInitialCache(briefReader: true)
  }

  @Test func initialJournalContinuesWhenReaderReleasesAboveUpperCacheThreshold() throws {
    try checkUpperCacheWait(releaseReader: true)
  }

  @Test func initialJournalRollsBackWhenReaderOutlastsTheDeadline() throws {
    try checkUpperCacheWait(releaseReader: false)
  }

  @Test func commandRefusesExcessProcessMemoryBeforeProvisioning() throws {
    let root = try scratch.directory()
    let registry = try MessageEventWatchRegistry(parent: root.path, name: "streams")
    let storage = try MessageEventWatchStorage(source: root.path + "/source.sqlite", registry: registry)
    let url = root.appendingPathComponent("output.ndjson")
    try Data().write(to: url)
    let output = try FileHandle(forWritingTo: url)
    defer { try? output.close() }
    let command = try MessagesWatch.parse(["--duration", "3"])
    let excess = MessageEventMemoryBudget(peak: { (512 << 20) + 1 })
    #expect(throws: ExitCode(AppleExit.upstream)) {
      try command.run(storage: { storage }, output: output.fileDescriptor, memory: excess)
    }
    let envelope = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let error = try #require(envelope["error"] as? [String: Any])
    #expect(error["message"] as? String == "processMemory")
    #expect(!FileManager.default.fileExists(atPath: registry.path))
  }

  @Test func sqliteDeadlineAfterStreamAssignmentKeepsTheStreamID() throws {
    let root = try scratch.directory()
    let physical = try #require(realpath(root.path, nil))
    defer { free(physical) }
    let parent = String(cString: physical)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    let source = root.appendingPathComponent("source.sqlite")
    var db: OpaquePointer?
    let openResult = sqlite3_open(source.path, &db)
    defer { if let db { sqlite3_close(db) } }
    try #require(openResult == SQLITE_OK)
    try #require(sqlite3_exec(db, """
      PRAGMA journal_mode=WAL;
      CREATE TABLE chat(guid TEXT UNIQUE);
      CREATE TABLE message(guid TEXT UNIQUE);
      CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER, UNIQUE(chat_id,message_id));
      """, nil, nil, nil) == SQLITE_OK)

    let registry = try MessageEventWatchRegistry(parent: parent, name: "streams")
    var injected = false
    let storage = try MessageEventWatchStorage(source: source.path, registry: registry) { _ in
      if FileManager.default.fileExists(atPath: registry.path) {
        injected = true
        throw SQLiteReadTransaction.Failure.deadline
      }
    }
    let url = root.appendingPathComponent("output.ndjson")
    try Data().write(to: url)
    let output = try FileHandle(forWritingTo: url)
    defer { try? output.close() }
    let command = try MessagesWatch.parse(["--conversation", "fixture-chat", "--duration", "3"])
    #expect(throws: ExitCode(AppleExit.upstream)) {
      try command.run(storage: { storage }, output: output.fileDescriptor, memory: fixtureBudget())
    }
    #expect(injected)
    let frames = try Data(contentsOf: url).split(separator: 10)
    try #require(frames.count == 1)
    let envelope = try #require(try JSONSerialization.jsonObject(with: Data(frames[0])) as? [String: Any])
    let error = try #require(envelope["error"] as? [String: Any])
    let entries = try FileManager.default.contentsOfDirectory(atPath: registry.path)
    let ids = entries.compactMap { UUID(uuidString: $0) }
    try #require(ids.count == 1)
    #expect(envelope["ok"] as? Bool == false)
    #expect(error["message"] as? String == "stream_id=\(ids[0].uuidString.lowercased()) deadline")
  }

  @Test(arguments: [nil, .littleEndian, .bigEndian] as [ChatFixture.UTF16Encoding?])
  func oversizedLaterMembershipRollsBackAndResumesFromOriginalCursor(_ encoding: ChatFixture.UTF16Encoding?) throws {
    let root = try scratch.directory()
    let rawPath = try #require(realpath(root.path, nil))
    defer { free(rawPath) }
    let parent = String(cString: rawPath)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
    let registry = try MessageEventWatchRegistry(parent: parent, name: "streams")
    let storage = try MessageEventWatchStorage(source: parent + "/source.sqlite", registry: registry)
    var source: OpaquePointer?
    let rc = sqlite3_open(storage.source, &source)
    defer { if let source { sqlite3_close(source) } }
    try #require(rc == SQLITE_OK)
    func execute(_ sql: String) throws {
      try #require(sqlite3_exec(source, sql, nil, nil, nil) == SQLITE_OK)
    }
    try execute("""
      PRAGMA encoding='\(encoding?.rawValue ?? "UTF-8")';
      PRAGMA journal_mode=WAL;
      CREATE TABLE chat(guid TEXT UNIQUE);
      CREATE TABLE message(guid TEXT UNIQUE, text TEXT, attributedBody BLOB);
      CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER, UNIQUE(chat_id,message_id));
      INSERT INTO chat VALUES ('a'), ('b');
      INSERT INTO message(guid,text) VALUES ('first','old'), ('shared','old');
      INSERT INTO chat_message_join VALUES (1,1),(1,2),(2,2);
      """)

    let frames = root.appendingPathComponent("frames.ndjson")
    try Data().write(to: frames)
    let output = try FileHandle(forWritingTo: frames)
    defer { try? output.close() }
    var originalCursor: MessageEventCursor?
    try Start.run(storage: storage, filter: MessageEventFilter(conversations: nil),
                  output: output.fileDescriptor, deadline: nil, memory: fixtureBudget()) { lease, cursor, _ in
      originalCursor = cursor
      let journal = try SQLiteReader(path: registry.journal(cursor.stream), directOpen: .walAware)
      func rows(_ sql: String) throws -> [[String: SQLiteReader.Row.Value]] {
        try journal.rows(sql).map(\.values)
      }
      let meta = try rows("SELECT generation,head,state_digest FROM meta")
      let baseline = try rows("SELECT * FROM baseline ORDER BY id")
      try #require(meta.count == 1 && meta[0]["head"] == .integer(0))
      try #require(baseline.count == 3)
      // The earlier changed membership precedes the oversized shared message in scan order.
      try execute("UPDATE message SET text='changed' WHERE rowid=1")
      if encoding == nil {
        try execute("UPDATE message SET attributedBody=zeroblob(8388609) WHERE rowid=2")
      } else {
        // ASCII occupies two stored bytes per character in UTF-16.
        try execute("UPDATE message SET text=printf('%.*c',4194305,'a') WHERE rowid=2")
      }
      func capture() throws -> String {
        try Capture.run(storage: storage, stream: cursor.stream, milliseconds: 30000, lease: lease,
                        mode: .poll, memory: fixtureBudget())
      }
      try #require(try capture() == "valueLimit")
      #expect(try rows("SELECT generation,head,state_digest FROM meta") == meta)
      #expect(try rows("SELECT * FROM baseline ORDER BY id") == baseline)
      #expect(try rows("SELECT sequence FROM events").isEmpty)

      // Exactly 8 MiB is admissible. The same row must be emitted for both conversations.
      if encoding == nil {
        try execute("UPDATE message SET attributedBody=zeroblob(8388608) WHERE rowid=2")
      } else {
        try execute("UPDATE message SET text=printf('%.*c',4194304,'a') WHERE rowid=2")
      }
      try #require(try capture() == "success")
    }

    let cursor = try #require(originalCursor)
    let streamID = try #require(UUID(uuidString: cursor.stream.rawValue))
    let resumedLease = try RecoveryLease.acquire(root: registry.path, streamID: streamID)
    let head = try Replay.deliver(registry: registry, cursor: cursor, mode: .replay,
                                  output: output.fileDescriptor, milliseconds: 30000, lease: resumedLease,
                                  memory: fixtureBudget())
    #expect(head == 3)
    let lines = try Data(contentsOf: frames).split(separator: 10)
    try #require(lines.count == 4)
    var pairs: [[String]] = []
    for (index, line) in lines.dropFirst().enumerated() {
      let envelope = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
      let data = try #require(envelope["data"] as? [String: Any])
      #expect(data["delivery_mode"] as? String == "replay")
      let event = try #require(data["event"] as? [String: Any])
      #expect(event["sequence"] as? String == String(index + 1))
      #expect(event["change_categories"] as? [String] == ["content"])
      let chat = try #require(event["conversation_guid"] as? String)
      let message = try #require(event["message_guid"] as? String)
      pairs.append([chat, message])
    }
    #expect(pairs == [["a","first"], ["a","shared"], ["b","shared"]])
  }

  @Test func fullRegistryReportsActionableErrorBeforeStartingStream() throws {
    let root = try scratch.directory()
    let url = root.appendingPathComponent("output.ndjson")
    try Data().write(to: url)
    let output = try FileHandle(forWritingTo: url)
    defer { try? output.close() }
    let command = try MessagesWatch.parse([])
    #expect(throws: ExitCode(AppleExit.upstream)) {
      try command.run(storage: { throw ExistingEventJournalLease.ProvisionFailure.full },
                      output: output.fileDescriptor, memory: fixtureBudget())
    }
    let lines = try Data(contentsOf: url).split(separator: 10)
    try #require(lines.count == 1)
    let envelope = try #require(try JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
    #expect(envelope["ok"] as? Bool == false)
    let error = try #require(envelope["error"] as? [String: Any])
    #expect(error["message"] as? String == "streamRegistryFull")
    #expect((error["remediation"] as? String)?.contains("preview retirement") == true)
  }

  @Test func baselineReconcileAndReplayAfterRestart() throws {
    try checkReconcileAndReplay(changingAttachmentGUIDs: false)
  }

  @Test(arguments: [nil, .littleEndian, .bigEndian] as [ChatFixture.UTF16Encoding?])
  func changedAttachmentGUIDsReplayOnceForTheSelectedMessage(_ encoding: ChatFixture.UTF16Encoding?) throws {
    try checkReconcileAndReplay(changingAttachmentGUIDs: true, encoding: encoding)
  }

  @Test func wideUTF16CatalogSurvivesThePrecommitRecheck() throws {
    try checkReconcileAndReplay(changingAttachmentGUIDs: false, encoding: .littleEndian, catalogViews: 54)
  }

  private func checkReconcileAndReplay(changingAttachmentGUIDs: Bool, encoding: ChatFixture.UTF16Encoding? = nil,
                                       catalogViews: Int = 0) throws {
    let root = try scratch.directory()
    // The journal VFS compares its exact resolved path with SQLite's path.
    let physical = try #require(realpath(root.path, nil))
    defer { free(physical) }
    let parent = String(cString: physical)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    let source = root.appendingPathComponent("chat.db").path
    let registry = try MessageEventWatchRegistry(parent: parent, name: "streams")
    let storage = try MessageEventWatchStorage(source: source, registry: registry)
    var db: OpaquePointer?
    try #require(sqlite3_open(source, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    func execute(_ sql: String) throws {
      try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
    try execute(
      """
      PRAGMA encoding='\(encoding?.rawValue ?? "UTF-8")';
      PRAGMA journal_mode=WAL;
      CREATE TABLE chat(guid TEXT UNIQUE);
      CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER, UNIQUE(chat_id, message_id));
      CREATE TABLE message(guid TEXT UNIQUE, text, attributedBody, thread_originator_guid,
          thread_originator_part, message_summary_info, date_edited, date_retracted,
          associated_message_type, associated_message_guid, associated_message_emoji,
          is_from_me, handle_id, date, error, is_delivered, date_delivered, is_read, date_read);
      INSERT INTO chat VALUES ('selected'), ('other');
      INSERT INTO message(guid,text,date) VALUES ('message-a','original text',1), ('message-b','original text',2);
      INSERT INTO chat_message_join VALUES (1,1), (2,2);
      """)

    if catalogViews > 0 {
      let label = String(repeating: "x", count: 30_000)
      let definitions = (0..<catalogViews).map { "CREATE VIEW v\($0) AS SELECT '\(label)'" }
      try execute(definitions.joined(separator: ";"))
    }

    if changingAttachmentGUIDs {
      try execute("""
        CREATE TABLE attachment(guid TEXT UNIQUE, transfer_state INTEGER, total_bytes INTEGER);
        CREATE TABLE message_attachment_join(message_id INTEGER, attachment_id INTEGER);
        INSERT INTO attachment VALUES ('file-a',5,57), ('file-b',5,69), ('file-c',5,57);
        INSERT INTO message_attachment_join VALUES (1,1), (1,2), (2,3);
        """)
    }

    func watch(_ arguments: [String]) throws -> [[String: Any]] {
      let command = try #require(
        try MessagesCommand.parseAsRoot(
          ["watch", "--duration", catalogViews > 0 ? "6" : "1.5",
           "--poll-interval", catalogViews > 0 ? "10" : "0.25"] + arguments) as? MessagesWatch)
      let destination = root.appendingPathComponent(UUID().uuidString + ".ndjson")
      try Data().write(to: destination)
      let output = try FileHandle(forWritingTo: destination)
      defer { try? output.close() }
      do {
        try command.run(storage: { storage }, output: output.fileDescriptor, memory: fixtureBudget())
      } catch {
        let diagnostics = try Data(contentsOf: destination)
        Issue.record("Watch failed with \(String(decoding: diagnostics, as: UTF8.self))")
        throw error
      }
      let records = try Data(contentsOf: destination)
      #expect(!String(decoding: records, as: UTF8.self).contains("private replacement"))
      return try records.split(separator: 10).map { line in
        let envelope = try #require(
          try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
        #expect(envelope["ok"] as? Bool == true)
        return try #require(envelope["data"] as? [String: Any])
      }
    }

    let initial = try watch(["--conversation", "selected"])
    try #require(initial.count == 1)
    #expect(initial[0]["record_type"] as? String == "stream_started")
    let baseline = try #require(initial[0]["last_committed_cursor"] as? String)
    if changingAttachmentGUIDs {
      // Keep the attachment rows, sizes, transfer states and message memberships intact.
      try execute("UPDATE attachment SET guid = guid || '-renewed';")
    } else {
      try execute("""
        UPDATE message SET text = 'private replacement', attributedBody = NULL,
            thread_originator_guid = 42, thread_originator_part = 'part';
        """)
    }
    let live = try watch(["--resume", baseline])
    try #require(live.count == 2)
    #expect(live[0]["record_type"] as? String == "stream_resumed")
    #expect(live[1]["delivery_mode"] as? String == "live")
    let event = try #require(live[1]["event"] as? NSDictionary)
    #expect(event["message_guid"] as? String == "message-a")
    if changingAttachmentGUIDs {
      #expect(event["change_categories"] as? [String] == ["attachment"])
      #expect(event["conversation_guid"] as? String == "selected")
    }
    let after = try #require(live[1]["cursor"] as? String)
    #expect(after != baseline)

    if !changingAttachmentGUIDs {
      // Legacy content fingerprint for available text, null body, wrong-type GUID, available part.
      // Status 02 records the first unavailable field.
      let journalPath = try registry.journal(MessageEventCursor(baseline).stream)
      let stored = try SQLiteReader(path: journalPath).query("""
        SELECT hex(substr(component_hashes,1,32)) AS digest, hex(substr(availability,1,1)) AS status
        FROM baseline
        """)
      #expect(stored == [[
        "digest": "2C2D3E4F5DFACDA152643D9ADBE2F4A6F54E43BA121C730481A46E2B0F2B43A8", "status": "02"
      ]])
    }

    let replay = try watch(["--resume", baseline])
    try #require(replay.count == 2)
    #expect(replay[1]["delivery_mode"] as? String == "replay")
    #expect(replay[1]["cursor"] as? String == after)
    #expect(replay[1]["event"] as? NSDictionary == event)
    let caughtUp = try watch(["--resume", after])
    #expect(caughtUp.compactMap { $0["record_type"] as? String } == ["stream_resumed"])

    let streamID = try MessageEventStreamID(#require(initial[0]["stream_id"] as? String))
    var journal: OpaquePointer?
    do {
      defer { sqlite3_close(journal) }
      try #require(sqlite3_open_v2(registry.journal(streamID), &journal, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
      let damage = """
        PRAGMA journal_mode=TRUNCATE;
        UPDATE meta SET state_digest=zeroblob(32) WHERE id=1 AND state_digest<>zeroblob(32);
        """
      try #require(sqlite3_exec(journal, damage, nil, nil, nil) == SQLITE_OK)
      try #require(sqlite3_changes(journal) == 1)
    }
    // This cursor has an event to replay. Integrity failure must precede all output.
    let resume = try MessagesWatch.parse(["--resume", baseline, "--duration", "1"])
    let failureURL = root.appendingPathComponent("failed-resume.ndjson")
    try Data().write(to: failureURL)
    let failureOutput = try FileHandle(forWritingTo: failureURL)
    defer { try? failureOutput.close() }
    #expect(throws: ExitCode(AppleExit.upstream)) {
      try resume.run(storage: { storage }, output: failureOutput.fileDescriptor, memory: fixtureBudget())
    }
    let lines = try Data(contentsOf: failureURL).split(separator: 10)
    try #require(lines.count == 1)
    let envelope = try #require(try JSONSerialization.jsonObject(with: Data(lines[0])) as? [String: Any])
    #expect(envelope["ok"] as? Bool == false)
    let error = try #require(envelope["error"] as? [String: Any])
    #expect(error["type"] as? String == "upstream_error")
    #expect(error["message"] as? String == "invalidJournalDigest")
  }
}
