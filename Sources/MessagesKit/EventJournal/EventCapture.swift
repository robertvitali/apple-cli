import AppleKit
import CryptoKit
import Darwin
import EventJournal
import Foundation
import SQLite3

/// A message row can contain four independently bounded, large content values.
private struct CaptureRow {
  typealias Field = MessageEventMessageSource.Field
  static let content: [Field] = [.text, .attributedBody, .threadOriginatorGUID, .threadOriginatorPart]
  static let remainder = Field.allCases.filter { !content.contains($0) }

  let encoding: EventSourceTextEncoding
  init(encoding: EventSourceTextEncoding) { self.encoding = encoding }

  var values: [String: SQLiteReader.Row.Value] = [:]
  private var contentHash = SHA256()
  private var nextField = 0
  private(set) var contentStatus = "available"

  mutating func append(_ name: String, _ value: SQLiteReader.Row.Value) throws {
    if nextField < Self.content.count {
      let field = Self.content[nextField]
      if name == field.rawValue + "_v" {
        guard case .text(let kind)? = values.removeValue(forKey: field.rawValue + "_t") else {
          throw MessageEventMessageSource.Failure.invalidProjection
        }
        let input = try MessageEventMessageSource.Observation(field, kind: kind, value: value, encoding: encoding)
        let observation = Observation(input.status.rawValue, input.bytes)
        observation.append(to: &contentHash)
        if contentStatus == "available" { contentStatus = observation.status }
        nextField += 1
        return
      }
    }
    values[name] = value
  }

  func contentDigest() throws -> Data {
    guard nextField == Self.content.count else { throw MessageEventMessageSource.Failure.invalidProjection }
    return Data(contentHash.finalize())
  }
}

enum Capture {
  static func run(
    storage: MessageEventWatchStorage, stream: MessageEventStreamID,
    milliseconds ms: Int, lease: RecoveryLease, mode: MessageEventWatchLoop.CaptureMode,
    memory: MessageEventMemoryBudget = .init(),
    rollback: (Journal) throws -> Void = { try $0.exec("ROLLBACK") },
    onPageCacheWait: (() -> Void)? = nil
  ) throws -> String {
    guard (1...30000).contains(ms) else { throw Bad.args }
    try storage.checkSource()
    let src = storage.source
    let dst = storage.registry.journal(stream)
    defer { withExtendedLifetime(lease) {} }
    try lease.validate()
    guard src != dst else { throw Bad.args }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(ms))
    let byteLimit = 256 << 20
    let journal = try Journal(dst, deadline, lease, memory: memory)
    journal.onPageCacheWait = onPageCacheWait
    journal.captureMode = mode.rawValue
    var initialAnchor: SourceAnchor?
    var status = "success"
    var associations = 0
    do {
      try memory.check()
      try journal.begin()
      try lease.validate()
      guard journal.meta.stream == stream else { throw Bad.store }

      guard
        let expected = try journal.one("SELECT source_identity,schema_digest FROM meta WHERE id=1"),
        try validIdentity(expected[0].bytes(29))
      else { throw Bad.store }
      let anchor = try SourceAnchor(storage)
      initialAnchor = anchor
      guard try expected[0].bytes(29) == anchor.value else { throw ContinuityFailure.sourceReset }
      let expectedSchema = try expected[1].bytes(32)
      try anchor.verifyReadReady()
      let minimumRecheckBytes = 3 << 20
      let scanBudget = byteLimit - minimumRecheckBytes

      let scannedBytes = try MessageEventSourceSchema.withSnapshot(
        path: src,
        limits: .init(
          timeout: Double(ms) / 1000, rows: 995903, bytes: scanBudget,
          valueBytes: 8 << 20),
        isCancelled: { ContinuousClock.now >= deadline }
      ) { db in
        try anchor.verify()
        let schema = try SourceSchema.read(db)
        guard schema.digest == expectedSchema else { throw ContinuityFailure.schemaChanged }
        try schema.validatePartialPair(db, attachmentFields: MessageEventAttachmentSource.columns)
        journal.attachmentsAvailable = schema.canReadAttachments
        let scoped = journal.meta.filter.conversations != nil
        let (msg, att) = try captureQueries(db, schema, scoped: scoped)
        let passes = try MessageEventConversationLookup.passes(for: journal.meta.filter, in: db)

        for pass in passes {
          try db.forEachRow(msg, pass.bindings, starting: { CaptureRow(encoding: pass.encoding) },
                            accumulate: { try $0.append($1, $2) }) { captureRow in
            let r = SQLiteReader.Row(values: captureRow.values)
            try autoreleasepool {
              try journal.check()
              let member = try membership(r, pass)
              let (c, m) = (member.chatRowID, member.messageRowID)
              let (cg, mg) = (member.chatGUID, member.messageGUID)
              typealias Field = MessageEventMessageSource.Field
              let inputs = try Dictionary(uniqueKeysWithValues: CaptureRow.remainder.map {
                ($0, try MessageEventMessageSource.Observation($0, row: r, encoding: pass.encoding))
              })
              func observation(_ field: Field) throws -> Observation {
                guard let input = inputs[field] else { throw MessageEventMessageSource.Failure.invalidProjection }
                return Observation(input.status.rawValue, input.bytes)
              }
              let old = try journal.priorMembership(cg, mg)
              let summary = try observation(.summary)
              let rawDigest = summary.fingerprint
              let projected = try MessageEventReactionProjection.encode(inputs)
              let dates = try [observation(.dateEdited), observation(.dateRetracted)]
              let record = try journal.summaryRecord(
                summary, digest: rawDigest, old: old, projection: projected, dates: dates[...])
              var hashes = try captureRow.contentDigest()
              var av = Data([try code(captureRow.contentStatus)])
              let parts: [[Field]] = [
                [.summary], [.dateEdited], [.dateRetracted],
                [.associationType, .associationGUID, .associationEmoji, .isFromMe, .handleID, .date],
                [.error, .isDelivered, .dateDelivered], [.isRead, .dateRead],
              ]
              for (offset, fields) in parts.enumerated() {
                let index = offset + 1
                let sub = try fields.map(observation)
                if index == 2 || index == 3 {
                  if record[0] == 1, let old {
                    let oldHashes = try old[3].bytes(256)
                    let oldAvailability = try old[4].bytes(8)
                    hashes.append(oldHashes[32 * index..<32 * (index + 1)])
                    av.append(oldAvailability[index])
                    continue
                  }
                  let (digest, status) = try MessageEventSummaryRecord.component(
                    index == 2 ? .edit : .retraction, date: sub[0], record: record)
                  hashes.append(digest)
                  av.append(status)
                } else {
                  if index == 1 {
                    hashes.append(rawDigest)
                  } else {
                    var h = SHA256()
                    for obs in sub { obs.append(to: &h) }
                    hashes.append(Data(h.finalize()))
                  }
                  av.append(
                    try code(sub.first(where: { $0.status != "available" })?.status ?? "available"))
                }
              }
              try journal.add(c, m, cg, mg, hashes, av, record, projected, old)
            }
          }
        }
        try journal.check()

        if let att {
          for pass in passes {
            let count = try MessageEventAttachmentSource.scan(
              in: db, sql: att, pass: pass,
              remaining: 500_000 - associations
            ) { chat, message, digest, status in
              try journal.attachment(chat, message, digest, status)
            }
            associations += count
          }
        }
        try journal.check()
        try anchor.verify()
        return db.byteCount
      }

      // The recheck can use unspent scan bytes within the same 256 MiB total.
      let recheckBytes = min(SourceSchema.catalogReadBytes, byteLimit - scannedBytes)
      let verifySource: () throws -> Void = {
        try lease.validate()
        try journal.check()
        try anchor.verifyReadReady()
        // Fresh read observes DDL committed while the first snapshot was pinned.
        try MessageEventSourceSchema.withSnapshot(
          path: src,
          limits: .init(
            timeout: Double(ms) / 1000, rows: 4097, bytes: recheckBytes,
            valueBytes: 1 << 20), isCancelled: { ContinuousClock.now >= deadline }
        ) { latest in
          guard try SourceSchema.read(latest).digest == expectedSchema else {
            throw ContinuityFailure.schemaChanged
          }
        }
        try anchor.verify()
        try journal.check()
      }
      try journal.finish(verifySource)
      try lease.validate()
    } catch {
      journal.clearGuard()
      var rollbackFailure: Error?
      if sqlite3_get_autocommit(journal.db) == 0 {
        do { try rollback(journal) } catch { rollbackFailure = error }
      }
      if journal.committing || rollbackFailure != nil {
        return journal.classifyRecovery(path: dst, lease: lease)
      }
      switch error {
      case SQLiteReadTransaction.Failure.deadline: status = "deadline"
      case SQLiteReadTransaction.Failure.cancelled where ContinuousClock.now >= deadline:
        status = "deadline"
      case SQLiteReadTransaction.Failure.byteLimit:
        status = MessageEventCaptureLimit.byteLimit.rawValue
      case SQLiteReadTransaction.Failure.valueLimit:
        status = MessageEventCaptureLimit.valueLimit.rawValue
      case SQLiteReadTransaction.Failure.rowLimit:
        status = MessageEventCaptureLimit.rowLimit.rawValue
      case SourceSchema.Failure.schemaCapacity:
        status = MessageEventCaptureLimit.schemaCapacity.rawValue
      case SQLiteReadTransaction.Failure.database, SQLiteReadTransaction.Failure.couldNotOpen:
        status = "observationGap"
      case let limit as MessageEventCaptureLimit: status = limit.rawValue
      case MessageEventCatalogBudget.Failure.deadline: status = "deadline"
      case MessageEventCatalogBudget.Failure.workLimit, Failure.cap,
        MessageEventStateDigest.Failure.limitExceeded:
        status = "capacity"
      case Failure.sqlite(let code) where code & 255 == SQLITE_FULL: status = "journalCapacity"
      default: status = journal.vmInterrupted ? "deadline" : String(describing: error)
      }
      if let anchor = initialAnchor {
        do { try anchor.verify() } catch ContinuityFailure.sourceReset {
          return "sourceReset"
        } catch {}
      }
      if let failure = error as? MessageEventMemoryBudget.Failure { throw failure }
      // A recoverable gap would otherwise allow another poll after rollback.
      if status == "observationGap" || status == "sourceUnavailable" { try memory.check() }
    }
    return status
  }
}
