import AppleKit
import CryptoKit
import Darwin
import Foundation
import SQLite3
import TestSupport
import Testing

@testable import MessagesKit

extension MessageEventWatchIntegrationTests {
  private func withStream(
    prepareSource: (URL) throws -> Data,
    _ operation: (MessageEventWatchStorage, MessageEventStreamID, RecoveryLease) throws -> Void
  ) throws {
    let scratch = ScratchDirs("watch-initial-cache")
    let directory = try scratch.directory()
    let rawPath = try #require(realpath(directory.path, nil))
    defer { free(rawPath) }
    let parent = String(cString: rawPath)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent)
    let source = URL(fileURLWithPath: parent).appendingPathComponent("fixture")
    let schema = try prepareSource(source)
    let registry = try MessageEventWatchRegistry(parent: parent, name: "streams")
    let stream = try ExistingEventJournalLease.provision(parent: parent, registry: registry.name, assigned: { _ in })
    let streamID = try MessageEventStreamID(stream.id.uuidString.lowercased())
    let path = registry.journal(streamID)
    let lease = try Creator.initialize(
      path: path, stream: stream, filter: MessageEventFilter(conversations: ["fixture-chat"]),
      identity: MessageEventSourceAnchor(path: source.path).identity,
      schema: schema, deadline: .now.advanced(by: .seconds(30)))
    try operation(MessageEventWatchStorage(source: source.path, registry: registry), streamID, lease)
  }

  private func withInitialJournal(_ operation: (Journal, String) throws -> Void) throws {
    try withStream(prepareSource: { url in
      try Data([1]).write(to: url)
      return Data(repeating: 1, count: 32)
    }) { storage, id, lease in
      let path = storage.registry.journal(id)
      let journal = try Journal(path, .now.advanced(by: .seconds(30)), lease)
      try journal.begin()
      defer { try? journal.exec("ROLLBACK") }
      try operation(journal, path)
    }
  }

  func checkInitialAttachmentState(schemaAvailable: Bool) throws {
    try withInitialJournal { journal, _ in
      journal.attachmentsAvailable = schemaAvailable
      let chat = Data("fixture-chat".utf8), message = Data("message".utf8)
      try journal.add(1, 1, chat, message, Data(repeating: 0, count: 224),
        Data(repeating: 0, count: 7), Data(repeating: 0, count: 100), Data("{}".utf8), nil)
      let row = try #require(try journal.priorMembership(chat, message))
      let input = schemaAvailable ? Data() : Data("missing-attachment-schema-v1".utf8)
      let stored = try row[3].bytes(256)
      let availability = try row[4].bytes(8)
      #expect(stored.suffix(32) == Data(SHA256.hash(data: input)))
      #expect(availability.last == (schemaAvailable ? 0 : 1))
    }
  }

  func checkInitialCache(briefReader: Bool) throws {
    try withInitialJournal { journal, path in
      var reader: OpaquePointer?
      if briefReader {
        try #require(sqlite3_open_v2(path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
      }
      defer { if let reader { sqlite3_close(reader) } }
      if let reader {
        try #require(sqlite3_exec(reader, "BEGIN", nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_exec(reader, "SELECT head FROM meta", nil, nil, nil) == SQLITE_OK)
      }
      var released = false
      func pageCache() throws -> Int32 {
        var bytes: Int32 = 0, high: Int32 = 0
        try #require(sqlite3_db_status(journal.db, SQLITE_DBSTATUS_CACHE_USED, &bytes, &high, 0) == SQLITE_OK)
        return bytes
      }

      let prefix = String(repeating: "a", count: 1000)
      let hashes = Data(repeating: 7, count: 224)
      let availability = Data(repeating: 0, count: 7)
      let facets = Data(repeating: 0, count: 100)
      let projection = Data("{}".utf8)
      let chatBytes = Data("fixture-chat".utf8)
      for row: Int64 in 1...8192 {
        let guid = Data((prefix + String(row)).utf8)
        try journal.add(1, row, chatBytes, guid, hashes, availability, facets, projection, nil)
        if let reader, !released, row.isMultiple(of: 256), try pageCache() > 10 << 20 {
          try #require(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
          released = true
        }
      }
      #expect(released == briefReader)
      let insertionBytes = try pageCache()
      #expect(insertionBytes < 16 << 20)

      let attachment = Data(repeating: 9, count: 32)
      for row: Int64 in 1...8192 {
        try journal.attachment(1, row, attachment, "available")
      }
      let attachmentBytes = try pageCache()
      #expect(attachmentBytes < 16 << 20)
    }
  }

  func checkUpperCacheWait(releaseReader: Bool, afterBaseline: Bool = false) throws {
    // Keep the WAL source and its sidecars alive throughout the capture.
    var sourceDB: OpaquePointer?
    defer { sqlite3_close(sourceDB) }
    try withStream(prepareSource: { url in
      try #require(sqlite3_open(url.path, &sourceDB) == SQLITE_OK)
      let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE chat(guid TEXT UNIQUE);
        CREATE TABLE chat_message_join(chat_id INTEGER, message_id INTEGER, UNIQUE(chat_id, message_id));
        CREATE TABLE message(guid TEXT UNIQUE, text TEXT);
        INSERT INTO chat VALUES ('fixture-chat');
        WITH RECURSIVE ids(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM ids WHERE n<8192)
          INSERT INTO message(guid,text) SELECT printf('%01000d',n),'test' FROM ids;
        INSERT INTO chat_message_join SELECT 1,rowid FROM message;
        """
      try #require(sqlite3_exec(sourceDB, schema, nil, nil, nil) == SQLITE_OK)
      return try SourceSchema.preflight(path: url.path, isCancelled: { false }) { db, schema in
        try qualifySource(db, schema, scoped: true)
      }.digest
    }) { storage, stream, lease in
      if afterBaseline {
        let status = try Capture.run(storage: storage, stream: stream, milliseconds: 30000,
                                     lease: lease, mode: .reconcile, memory: fixtureBudget())
        try #require(status == "success")
        try #require(sqlite3_exec(sourceDB, "UPDATE message SET text='changed'", nil, nil, nil) == SQLITE_OK)
      }
      let path = storage.registry.journal(stream)
      func witness(_ connection: OpaquePointer?) throws -> StateWitness {
        let sql = "SELECT generation,head,(SELECT COUNT(*) FROM baseline),(SELECT COUNT(*) FROM events),state_digest FROM meta"
        var query: OpaquePointer?
        try #require(sqlite3_prepare_v2(connection, sql, -1, &query, nil) == SQLITE_OK)
        defer { sqlite3_finalize(query) }
        try #require(sqlite3_step(query) == SQLITE_ROW && sqlite3_column_bytes(query, 4) == 32)
        let bytes = try #require(sqlite3_column_blob(query, 4))
        let state = StateWitness(generation: sqlite3_column_int64(query, 0), head: sqlite3_column_int64(query, 1),
                                 memberships: sqlite3_column_int64(query, 2), events: sqlite3_column_int64(query, 3),
                                 digest: Data(bytes: bytes, count: 32))
        try #require(sqlite3_step(query) == SQLITE_DONE)
        return state
      }
      var reader: OpaquePointer?
      try #require(sqlite3_open_v2(path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
      defer { sqlite3_close(reader) }
      var file: UnsafeMutablePointer<sqlite3_file>?
      try #require(sqlite3_file_control(reader, "main", SQLITE_FCNTL_FILE_POINTER, &file) == SQLITE_OK)
      let checkReserved = try #require(file?.pointee.pMethods?.pointee.xCheckReservedLock)
      var initial: StateWitness?
      let observing = try MessageEventWatchStorage(source: storage.source, registry: storage.registry) { _ in
        guard initial == nil else { return }
        // Pin after the writer starts its transaction, before the first membership.
        var reserved: Int32 = 0
        try #require(checkReserved(file, &reserved) == SQLITE_OK)
        if reserved != 0 {
          try #require(sqlite3_exec(reader, "BEGIN", nil, nil, nil) == SQLITE_OK)
          initial = try witness(reader)
        }
      }
      var observedWait = false
      // The deadline includes the scan needed to fill the cache. Allow the
      // same setup time on slow hosts whether the reader releases or stays
      // pinned. A pinned reader must still reach the wait and force rollback.
      let status = try Capture.run(
        storage: observing, stream: stream, milliseconds: 30000,
        lease: lease, mode: .reconcile, memory: fixtureBudget(), onPageCacheWait: {
          if !observedWait && releaseReader {
            #expect(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
          }
          observedWait = true
        })
      let before = try #require(initial, "reader snapshot was never pinned")
      #expect(observedWait)
      if !releaseReader { try #require(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil) == SQLITE_OK) }
      var reopened: OpaquePointer?
      try #require(sqlite3_open_v2(path, &reopened, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
      defer { sqlite3_close(reopened) }
      let after = try witness(reopened)
      if releaseReader {
        // Read the committed capture for a source without attachment tables.
        var attachmentState: OpaquePointer?
        let sql = "SELECT DISTINCT substr(component_hashes,-32), substr(availability,-1) FROM baseline"
        try #require(sqlite3_prepare_v2(reopened, sql, -1, &attachmentState, nil) == SQLITE_OK)
        defer { sqlite3_finalize(attachmentState) }
        try #require(sqlite3_step(attachmentState) == SQLITE_ROW)
        try #require(sqlite3_column_bytes(attachmentState, 0) == 32 && sqlite3_column_bytes(attachmentState, 1) == 1)
        let hash = try #require(sqlite3_column_blob(attachmentState, 0))
        let availability = try #require(sqlite3_column_blob(attachmentState, 1))
        #expect(Data(bytes: hash, count: 32) == Data(SHA256.hash(data: Data("missing-attachment-schema-v1".utf8))))
        #expect(availability.load(as: UInt8.self) == 1)
        #expect(sqlite3_step(attachmentState) == SQLITE_DONE)
        #expect(status == "success")
        #expect(after.generation == before.generation + 1 && after.memberships == 8192)
        #expect(after.head == (afterBaseline ? 8192 : 0) && after.events == after.head)
      } else {
        #expect(status == "deadline")
        #expect(after == before)
        #expect(after.generation == (afterBaseline ? 1 : 0) && after.memberships == (afterBaseline ? 8192 : 0))
        #expect(after.head == 0 && after.events == 0)
        if afterBaseline {
          let filter = try MessageEventFilter(conversations: ["fixture-chat"])
          let cursor = try MessageEventCursor(stream: stream, filter: filter.digest, sequence: before.head)
          let validated = try syncBeforeReplay(path, lease, cursor, ReplayClock(milliseconds: 30_000))
          #expect(validated == before)
        }
      }
    }
  }
}
