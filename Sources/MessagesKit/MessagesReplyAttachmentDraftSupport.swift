import AppKit
import ApplicationServices
import Carbon
import CryptoKit
import Security
import Foundation
import AppleKit
import ReplyChooserKeys

struct MessagesClipboardRepresentation: Equatable, Sendable {
    let type: String
    let data: Data
}

struct MessagesClipboardSnapshot: Equatable, Sendable {
    let changeCount: Int
    let items: [[MessagesClipboardRepresentation]]

    var isEmptyAtCount: Bool { items.isEmpty }

    func isExactFileURLPayload(_ url: URL) -> Bool {
        guard items.count == 1, items[0].count == 1, items[0][0].type == NSPasteboard.PasteboardType.fileURL.rawValue else { return false }
        return items[0][0].data == Data(url.absoluteString.utf8)
    }
}

protocol MessagesClipboardBackend: AnyObject {
    var changeCount: Int { get }
    func isEmptyWithoutReadingContents(deadline: WorkerDeadline) throws -> Bool
    func ownedFileURLMatches(_ url: URL, changeCount: Int, deadline: WorkerDeadline) throws -> Bool
    func readItems(deadline: WorkerDeadline) throws -> [[MessagesClipboardRepresentation]]
    func prepareForNewContents(with options: NSPasteboard.ContentsOptions, deadline: WorkerDeadline) throws -> Int
    func publishFileURLData(_ data: Data, deadline: WorkerDeadline) throws -> Bool
    func writeItems(_ items: [[MessagesClipboardRepresentation]], ownerCount: Int, deadline: WorkerDeadline) throws -> Bool
}

protocol MessagesClipboarding: AnyObject {
    var backend: any MessagesClipboardBackend { get }
}

extension MessagesClipboarding {
    func emptySnapshot(deadline: WorkerDeadline) throws -> MessagesClipboardSnapshot {
        try checkMessagesAXDeadline(deadline)
        let count = backend.changeCount
        guard try backend.isEmptyWithoutReadingContents(deadline: deadline) else {
            throw ReplyError.replyAttachmentClipboardNotEmpty
        }
        try requireChangeCount(count)
        return MessagesClipboardSnapshot(changeCount: count, items: [])
    }

    func claimEmptyClipboard(expectedCount: Int, deadline: WorkerDeadline) throws -> Int {
        let current = try emptySnapshot(deadline: deadline)
        guard current.changeCount == expectedCount else { throw ReplyError.replyAttachmentClipboardDrift }
        return try clearContentsReturningCount(expectedCount: expectedCount, deadline: deadline)
    }

    func snapshot(ownerCount: Int? = nil, deadline: WorkerDeadline) throws -> MessagesClipboardSnapshot {
        try checkMessagesAXDeadline(deadline)
        let firstCount = backend.changeCount
        if let ownerCount, firstCount != ownerCount { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        let firstItems = try backend.readItems(deadline: deadline)
        try checkMessagesAXDeadline(deadline)
        try requireChangeCount(firstCount)
        let secondItems = try backend.readItems(deadline: deadline)
        try checkMessagesAXDeadline(deadline)
        let secondCount = backend.changeCount
        guard firstCount == secondCount, firstItems == secondItems else {
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
        return MessagesClipboardSnapshot(changeCount: secondCount, items: secondItems)
    }

    func clearContentsReturningCount(expectedCount: Int, deadline: WorkerDeadline) throws -> Int {
        try checkMessagesAXDeadline(deadline)
        try requireChangeCount(expectedCount)
        return try backend.prepareForNewContents(with: .currentHostOnly, deadline: deadline)
    }

    func verifyEmpty(ownerCount: Int, deadline: WorkerDeadline) throws {
        try requireChangeCount(ownerCount)
        guard try backend.isEmptyWithoutReadingContents(deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
        try requireChangeCount(ownerCount)
    }

    private func requireChangeCount(_ expected: Int) throws {
        guard backend.changeCount == expected else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
    }

    func clearAndVerifyEmpty(deadline: WorkerDeadline) throws -> Int {
        let count = try clearContentsReturningCount(expectedCount: backend.changeCount, deadline: deadline)
        try verifyEmpty(ownerCount: count, deadline: deadline)
        return count
    }

    func publishAndVerifyFileURL(_ url: URL, ownerCount: Int, deadline: WorkerDeadline) throws -> Int {
        try checkMessagesAXDeadline(deadline)
        try requireChangeCount(ownerCount)
        guard try backend.publishFileURLData(Data(url.absoluteString.utf8), deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
        try verifyOwnedPayload(ownerCount: ownerCount, url: url, deadline: deadline)
        return ownerCount
    }

    func verifyOwnedPayload(ownerCount: Int, url: URL, deadline: WorkerDeadline) throws {
        try requireChangeCount(ownerCount)
        guard try backend.ownedFileURLMatches(url, changeCount: ownerCount, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
        try requireChangeCount(ownerCount)
    }

    func restore(_ snapshot: MessagesClipboardSnapshot, ownerCount: Int, deadline: WorkerDeadline) throws {
        try checkMessagesAXDeadline(deadline)
        let restoreCount = try clearContentsReturningCount(expectedCount: ownerCount, deadline: deadline)
        try verifyEmpty(ownerCount: restoreCount, deadline: deadline)
        if snapshot.items.isEmpty { return }
        guard try backend.writeItems(snapshot.items, ownerCount: restoreCount, deadline: deadline) else {
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
        let restored = try self.snapshot(ownerCount: restoreCount, deadline: deadline)
        guard restored.changeCount == restoreCount, restored.items == snapshot.items else {
            throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
        }
    }
}

final class LiveMessagesClipboardBackend: MessagesClipboardBackend {
    // Clipboard producers use these markers to request confidentiality or expiry.
    // Restoring their contents as a new owner would defeat the producer's policy.
    private static let protectedTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "com.agilebits.onepassword", "de.petermaurer.TransientPasteboardType",
        "com.typeit4me.clipping", "Pasteboard generator type"
    ]

    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func isEmptyWithoutReadingContents(deadline: WorkerDeadline) throws -> Bool {
        try checkMessagesAXDeadline(deadline)
        let items = pasteboard.pasteboardItems
        let types = pasteboard.types
        try checkMessagesAXDeadline(deadline)
        guard let types else { throw ReplyError.replyAttachmentClipboardDrift }
        return types.isEmpty && (items?.isEmpty ?? true)
    }

    private static let fileTypeAliases: Set<String> = [
        "CorePasteboardFlavorType 0x6675726C",
        "NSFilenamesPboardType", "dyn.ah62d4rv4gu8y6y4grf0gn5xbrzw1gydcr7u1e3cytf2gn",
        "Apple URL pasteboard type", "dyn.ah62d4rv4gu8yc6durvwwaznwmuuha2pxsvw0e55bsmwca7d3sbwu"
    ]

    func ownedFileURLMatches(_ url: URL, changeCount expected: Int, deadline: WorkerDeadline) throws -> Bool {
        try checkMessagesAXDeadline(deadline)
        guard changeCount == expected, let items = pasteboard.pasteboardItems,
              items.count == 1, let item = items.first, item.types == [.fileURL],
              let types = pasteboard.types, types.count <= 32, types.contains(.fileURL),
              types.allSatisfy({ $0 == .fileURL || Self.fileTypeAliases.contains($0.rawValue) }),
              changeCount == expected else { return false }
        // Read only the retained item's primary file URL. A board-level read
        // would resolve providers again and could consult a different owner.
        try checkMessagesAXDeadline(deadline)
        let bytes = item.data(forType: .fileURL)
        try checkMessagesAXDeadline(deadline)
        return changeCount == expected && bytes == Data(url.absoluteString.utf8)
    }

    func readItems(deadline: WorkerDeadline) throws -> [[MessagesClipboardRepresentation]] {
        try checkMessagesAXDeadline(deadline)
        let pasteboardItems = pasteboard.pasteboardItems
        guard (pasteboardItems?.count ?? 0) <= 8 else { throw MessagesReplyComposerAXError.invalidPayload }
        return try Self.readRepresentations(itemTypes: pasteboardItems?.map(\.types),
                                            declaredTypes: pasteboard.types,
                                            deadline: deadline) { index, type in
            pasteboardItems?[index].data(forType: type)
        }
    }

    // No pasteboard writes; the same provider/bounds parser is exercised with
    // synthetic data in logic tests. Nil items need independent empty evidence.
    static func readRepresentations(itemTypes: [[NSPasteboard.PasteboardType]]?,
                                    declaredTypes: [NSPasteboard.PasteboardType]?,
                                    deadline: WorkerDeadline,
                                    data: (Int, NSPasteboard.PasteboardType) throws -> Data?) throws -> [[MessagesClipboardRepresentation]] {
        try checkMessagesAXDeadline(deadline)
        guard let itemTypes else {
            guard declaredTypes?.isEmpty == true else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
            return []
        }
        guard itemTypes.count <= 8 else { throw MessagesReplyComposerAXError.invalidPayload }
        var totalTypes = 0
        for types in itemTypes {
            guard types.count <= 32 - totalTypes else { throw ReplyError.invalidPayload }
            totalTypes += types.count
            guard !types.contains(where: { protectedTypes.contains($0.rawValue) }) else {
                throw ReplyError.replyAttachmentClipboardDrift
            }
        }
        let capturedTypes = Set(itemTypes.joined())
        if let declaredTypes {
            guard declaredTypes.count <= 32 else { throw ReplyError.invalidPayload }
            // A board-level read can reach a replacement owner. Only read
            // representations from the retained items.
            guard declaredTypes.allSatisfy(capturedTypes.contains) else {
                throw ReplyError.replyAttachmentClipboardDrift
            }
        }
        var totalBytes = 0
        var items: [[MessagesClipboardRepresentation]] = []
        for (index, types) in itemTypes.enumerated() {
            try checkMessagesAXDeadline(deadline)
            var representations: [MessagesClipboardRepresentation] = []
            for type in types {
                guard let data = try data(index, type) else { throw MessagesReplyComposerAXError.invalidPayload }
                try checkMessagesAXDeadline(deadline)
                guard data.count <= 65_536 else { throw MessagesReplyComposerAXError.invalidPayload }
                totalBytes += data.count
                guard totalBytes <= 262_144 else { throw MessagesReplyComposerAXError.invalidPayload }
                representations.append(MessagesClipboardRepresentation(type: type.rawValue, data: data))
            }
            items.append(representations)
        }
        return items
    }

    func prepareForNewContents(with options: NSPasteboard.ContentsOptions, deadline: WorkerDeadline) throws -> Int {
        guard pasteboard.name != .general else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        try checkMessagesAXDeadline(deadline)
        return pasteboard.prepareForNewContents(with: options)
    }

    func publishFileURLData(_ data: Data, deadline: WorkerDeadline) throws -> Bool {
        guard pasteboard.name != .general else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        try checkMessagesAXDeadline(deadline)
        return pasteboard.setData(data, forType: .fileURL)
    }

    func writeItems(_ items: [[MessagesClipboardRepresentation]], ownerCount: Int, deadline: WorkerDeadline) throws -> Bool {
        guard pasteboard.name != .general else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        try checkMessagesAXDeadline(deadline)
        var restoredItems: [NSPasteboardItem] = []
        for item in items {
            let pasteboardItem = NSPasteboardItem()
            for representation in item {
                guard pasteboardItem.setData(representation.data, forType: NSPasteboard.PasteboardType(representation.type)) else {
                    throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift
                }
            }
            restoredItems.append(pasteboardItem)
        }
        try checkMessagesAXDeadline(deadline)
        guard pasteboard.changeCount == ownerCount else { throw MessagesReplyComposerAXError.replyAttachmentClipboardDrift }
        return pasteboard.writeObjects(restoredItems)
    }
}

final class LiveMessagesClipboard: MessagesClipboarding {
    let backend: any MessagesClipboardBackend

    init(backend: any MessagesClipboardBackend = LiveMessagesClipboardBackend()) {
        self.backend = backend
    }
}

struct MessagesPasteKeyEvidence: Equatable, Sendable {
    let inputSourceID: String
    let layoutSHA256: String
    let keyboardType: UInt32
    let keyCode: UInt16

    func validateCharacterKey() throws {
        // These ranges contain printable ANSI and ISO positions. Return lies between them.
        switch Int(keyCode) {
        case kVK_ANSI_A...kVK_ANSI_P, kVK_ANSI_L...kVK_ANSI_Period,
             kVK_ANSI_Grave, kVK_JIS_Yen, kVK_JIS_Underscore:
            return
        default:
            throw ReplyError.replyAttachmentLayoutDrift
        }
    }
}

protocol MessagesPasteKeyResolving: Sendable {
    func verifyPasteCommand(pid: pid_t, keyCode: UInt16, requireEnabled: Bool, deadline: WorkerDeadline) throws
    func resolvePasteKey(deadline: WorkerDeadline) throws -> MessagesPasteKeyEvidence
    func matchesCurrentLayout(_ evidence: MessagesPasteKeyEvidence, deadline: WorkerDeadline) throws -> Bool
}

private struct ValidatedReplyAttachmentDraftCopy {
    let url: URL
    let directoryFD: Int32

    func closeDirectory() { close(directoryFD) }
}

func validateReplyAttachmentDraftBasename(_ name: String) throws {
    guard !name.isEmpty, name != ".", name != "..",
          name.utf8.count <= 255,
          !name.contains("/"),
          !name.unicodeScalars.contains(where: { $0.value == 0 || $0.value < 0x20 || $0.value == 0x7f }) else {
        throw MessagesReplyComposerAXError.invalidPayload
    }
}

func validateReplyAttachmentDraftCopy(_ evidence: MessagesReplyAttachmentDraftEvidence, deadline: WorkerDeadline) throws -> URL {
    let validated = try openValidatedReplyAttachmentDraftCopy(evidence, deadline: deadline, checkCancellation: {
        guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
    })
    defer { validated.closeDirectory() }
    return validated.url
}

func validatePublishedReplyAttachmentName(directoryURL: URL, basename: String,
                                          evidence: MessagesReplyAttachmentDraftEvidence) throws {
    // The digest identifies the opened file. Verify that the URL still names it.
    let namedDirectoryFD = open(physicalSystemPath(directoryURL.path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard namedDirectoryFD >= 0 else { throw ReplyError.invalidPayload }
    defer { close(namedDirectoryFD) }
    var namedDirectory = stat()
    var namedFile = stat()
    guard fstat(namedDirectoryFD, &namedDirectory) == 0,
          directoryStatMatches(namedDirectory, evidence.directoryStat),
          fstatat(namedDirectoryFD, basename, &namedFile, AT_SYMLINK_NOFOLLOW) == 0,
          copyStatMatches(namedFile, evidence.copyStat),
          directoryIdentityStillMatches(directoryURL.path, evidence.directoryStat) else {
        throw ReplyError.invalidPayload
    }
}

private func openValidatedReplyAttachmentDraftCopy(_ evidence: MessagesReplyAttachmentDraftEvidence, deadline: WorkerDeadline,
                                                       checkCancellation: () throws -> Void = {}) throws -> ValidatedReplyAttachmentDraftCopy {
    // Cleanup has an independent deadline and must still run on cancellation.
    try checkCancellation()
    try checkMessagesAXDeadline(deadline)
    let directoryURL = URL(fileURLWithPath: evidence.directoryPath, isDirectory: true).standardizedFileURL
    let copyURL = URL(fileURLWithPath: evidence.copyPath).standardizedFileURL
    let basename = copyURL.lastPathComponent
    try validateReplyAttachmentDraftBasename(basename)
    guard copyURL.deletingLastPathComponent().path == directoryURL.path,
          basename.utf8.elementsEqual(evidence.copyBasename.utf8) else {
        throw MessagesReplyComposerAXError.invalidPayload
    }
    let dirFD = open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard dirFD >= 0 else { throw MessagesReplyComposerAXError.invalidPayload }
    do {
        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              directoryStatMatches(dirStat, evidence.directoryStat) else {
            throw MessagesReplyComposerAXError.invalidPayload
        }
        let copyFD = openat(dirFD, basename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard copyFD >= 0 else { throw MessagesReplyComposerAXError.invalidPayload }
        defer { close(copyFD) }
        var before = stat()
        guard fstat(copyFD, &before) == 0,
              copyStatMatches(before, evidence.copyStat),
              before.st_size == evidence.copySize else {
            throw MessagesReplyComposerAXError.invalidPayload
        }
        var digest = SHA256()
        var total = 0
        let handle = FileHandle(fileDescriptor: copyFD, closeOnDealloc: false)
        while total <= AttachmentSource.maxBytes {
            try checkMessagesAXDeadline(deadline)
            try checkCancellation()
            let count = try autoreleasepool {
                let chunk = try readReplyStagingChunk({ try handle.read(upToCount: 1_048_576) }, check: {
                    try checkCancellation()
                    try checkMessagesAXDeadline(deadline)
                })
                guard chunk.count <= AttachmentSource.maxBytes - total else { throw ReplyError.invalidPayload }
                digest.update(data: chunk)
                return chunk.count
            }
            if count == 0 { break }
            total += count
        }
        try checkMessagesAXDeadline(deadline)
        var after = stat()
        guard fstat(copyFD, &after) == 0,
              replyStagingACLIsPrivate(copyFD), replyStagingACLIsPrivate(dirFD),
              fileStatMatches(after, evidence.copyStat),
              total == evidence.copySize else {
            throw MessagesReplyComposerAXError.invalidPayload
        }
        let digestHex = "sha256:" + digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard digestHex == evidence.copySHA256 else { throw MessagesReplyComposerAXError.invalidPayload }
        try checkCancellation()
        try validatePublishedReplyAttachmentName(directoryURL: directoryURL, basename: basename, evidence: evidence)
        try checkMessagesAXDeadline(deadline)
        return ValidatedReplyAttachmentDraftCopy(url: copyURL, directoryFD: dirFD)
    } catch {
        close(dirFD)
        throw error
    }
}


/// Retain the descriptor selected for an executing reply through private-copy staging.
final class PinnedReplyAttachmentSource {
    let path: String
    let basename: String
    fileprivate let handle: FileHandle
    private let physicalDirectory: String
    private let directoryHandle: FileHandle
    fileprivate let selected: stat
    var size: Int { Int(selected.st_size) }

    init(rawPath: String, home: String) throws {
        let approvedPath = try AttachmentSource.resolve(rawPath, home: home)
        path = approvedPath
        basename = URL(fileURLWithPath: path).lastPathComponent
        try validateReplyAttachmentDraftBasename(basename)
        // The policy resolved permitted symlinks. Reject a new symlink in any
        // component during open, including an ancestor of the selected file.
        // Foundation preserves the /var, /tmp and /etc spellings for Apple's
        // system symlinks. Darwin needs their physical paths for O_NOFOLLOW_ANY.
        let physical = physicalSystemPath(approvedPath)
        physicalDirectory = (physical as NSString).deletingLastPathComponent
        let parentFD = open(physicalDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parentFD >= 0 else { throw ParentError.unsafeInputFile }
        directoryHandle = FileHandle(fileDescriptor: parentFD, closeOnDealloc: true)
        let fd = openat(parentFD, basename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ParentError.unsafeInputFile }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var identity = stat()
        var named = stat()
        guard fstat(fd, &identity) == 0, lstat(path, &named) == 0,
              fileIdentity(identity, equals: named),
              (identity.st_mode & S_IFMT) == S_IFREG, identity.st_uid == getuid(),
              identity.st_size >= 1, identity.st_size <= AttachmentSource.maxBytes else {
            throw ParentError.unsafeInputFile
        }
        selected = identity
        try recheckSourcePath()
    }

    func recheckSourcePath() throws {
        // This descriptor checks the name only. All bytes come from the
        // selection descriptor, even if the name changes during a read.
        let parentFD = open(physicalDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parentFD >= 0 else { throw ParentError.unsafeInputFile }
        defer { close(parentFD) }
        var parent = stat()
        var originalParent = stat()
        var named = stat()
        guard fstat(directoryHandle.fileDescriptor, &originalParent) == 0, fstat(parentFD, &parent) == 0,
              parent.st_dev == originalParent.st_dev, parent.st_ino == originalParent.st_ino,
              fstatat(parentFD, basename, &named, AT_SYMLINK_NOFOLLOW) == 0,
              fileIdentity(selected, equals: named) else {
            throw ParentError.unsafeInputFile
        }
    }
}

// An inherited macOS ACL can grant access independently of POSIX mode bits.
private func replyStagingACLIsPrivate(_ fd: Int32) -> Bool {
    guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard acl_valid(acl) == 0 else { return false }
    var entry: acl_entry_t?
    var position = ACL_FIRST_ENTRY
    while acl_get_entry(acl, Int32(position.rawValue), &entry) == 0 {
        guard let entry else { return false }
        var tag = ACL_EXTENDED_DENY
        guard acl_get_tag_type(entry, &tag) == 0, tag == ACL_EXTENDED_DENY else { return false }
        position = ACL_NEXT_ENTRY
    }
    // Darwin signals an empty ACL or end of entries with EINVAL.
    return errno == EINVAL
}

/// Open the private journal directory and its staging child without following links.
func openReplyStagingDirectory(stateRoot: String, check: () throws -> Void) throws -> (path: String, handle: FileHandle) {
    let root = URL(fileURLWithPath: physicalSystemPath(stateRoot), isDirectory: true)
    let parentFD = open(root.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard parentFD >= 0 else { throw ParentError.unsafeInputFile }
    defer { close(parentFD) }
    let name = root.lastPathComponent
    try check()
    guard mkdirat(parentFD, name, 0o700) == 0 || errno == EEXIST else {
        throw ParentError.unsafeInputFile
    }
    let rootFD = openat(parentFD, root.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard rootFD >= 0 else { throw ParentError.unsafeInputFile }
    defer { close(rootFD) }
    var rootStat = stat()
    guard fstat(rootFD, &rootStat) == 0, rootStat.st_uid == getuid(), rootStat.st_mode & 0o077 == 0, replyStagingACLIsPrivate(rootFD) else {
        throw ParentError.unsafeInputFile
    }
    try check()
    guard mkdirat(rootFD, "reply-attachments", 0o700) == 0 || errno == EEXIST else {
        throw ParentError.unsafeInputFile
    }
    let scratchFD = openat(rootFD, "reply-attachments", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard scratchFD >= 0 else { throw ParentError.unsafeInputFile }
    let handle = FileHandle(fileDescriptor: scratchFD, closeOnDealloc: true)
    var scratchStat = stat()
    guard fstat(scratchFD, &scratchStat) == 0, scratchStat.st_uid == getuid(), scratchStat.st_mode & 0o022 == 0, replyStagingACLIsPrivate(scratchFD) else {
        throw ParentError.unsafeInputFile
    }
    return (root.appendingPathComponent("reply-attachments", isDirectory: true).path, handle)
}

package func prepareReplyAttachmentDraftCopy(rawFilePath: String, scratchRoot: String, home: String,
                                           deadline: WorkerDeadline, excludedRoot: String? = nil) throws -> MessagesReplyAttachmentDraftEvidence {
    try checkMessagesAXDeadline(deadline)
    let source = try PinnedReplyAttachmentSource(rawPath: rawFilePath, home: home)
    return try prepareReplyAttachmentDraftCopy(source: source, scratchRoot: scratchRoot, deadline: deadline, excludedRoot: excludedRoot)
}

// Check the deadline before the caller can act on a read, including EOF.
func readReplyStagingChunk(_ read: () throws -> Data?, check: () throws -> Void) throws -> Data {
    let bytes = try read()
    try check()
    return bytes ?? Data()
}

func mutateStagedFile(check: () throws -> Void, _ action: () -> Int32) throws -> Int32 {
    try check()
    return action()
}

func prepareReplyAttachmentDraftCopy(source: PinnedReplyAttachmentSource, scratchRoot: String,
                                     deadline: WorkerDeadline, cleanupDeadline: WorkerDeadline? = nil, excludedRoot: String? = nil,
                                     stagingHandle: FileHandle? = nil,
                                     validateCopy: (MessagesReplyAttachmentDraftEvidence, WorkerDeadline) throws -> URL = validateReplyAttachmentDraftCopy) throws -> MessagesReplyAttachmentDraftEvidence {
    func checkStaging() throws {
        guard !Task.isCancelled else { throw WorkerProtocolError.cancelled }
        try checkMessagesAXDeadline(deadline)
    }
    try checkStaging()
    let canonicalSource = source.path
    // Foundation uses /var and /tmp in the serialized worker evidence.
    // Open their physical system paths without following user-defined links.
    let canonicalScratch = URL(fileURLWithPath: scratchRoot, isDirectory: true).standardizedFileURL.path
    let namedScratch = open(physicalSystemPath(scratchRoot), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard namedScratch >= 0 else { throw ParentError.unsafeInputFile }
    defer { close(namedScratch) }
    let scratchFD = stagingHandle?.fileDescriptor ?? namedScratch
    var pinned = stat(), named = stat()
    guard fstat(scratchFD, &pinned) == 0, fstat(namedScratch, &named) == 0,
          pinned.st_dev == named.st_dev, pinned.st_ino == named.st_ino else {
        throw ParentError.unsafeInputFile
    }
    defer { withExtendedLifetime(stagingHandle) {} }
    if let excludedRoot {
        let canonicalExcluded = URL(fileURLWithPath: excludedRoot, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        guard canonicalSource != canonicalExcluded,
              !canonicalSource.hasPrefix(canonicalExcluded.hasSuffix("/") ? canonicalExcluded : canonicalExcluded + "/"),
              canonicalScratch != canonicalExcluded,
              !canonicalScratch.hasPrefix(canonicalExcluded.hasSuffix("/") ? canonicalExcluded : canonicalExcluded + "/") else {
            throw ParentError.unsafeInputFile
        }
    }
    let sourceFD = source.handle.fileDescriptor
    let sourceBefore = source.selected
    let sourceBasename = source.basename
    try source.recheckSourcePath()
    let handle = source.handle
    try handle.seek(toOffset: 0)
    var sourceDigest = SHA256()
    var bytesRead = 0
    let operationName = UUID().uuidString
    let directory = URL(fileURLWithPath: canonicalScratch, isDirectory: true).appendingPathComponent(operationName, isDirectory: true).path
    guard directory.utf8.count <= 1024 else { throw ParentError.unsafeInputFile }
    var dirFD: Int32 = -1
    var copyFD: Int32 = -1
    var createdDirectory = false
    var ownedDirectory: stat?
    var ownedCopy: stat?
    defer {
        if copyFD >= 0 { close(copyFD) }
        if dirFD >= 0 { close(dirFD) }
    }
    do {
        try checkStaging()
        guard mkdirat(scratchFD, operationName, 0o700) == 0 else { throw ParentError.unsafeInputFile }
        createdDirectory = true
        dirFD = openat(scratchFD, operationName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else { throw ParentError.unsafeInputFile }
        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              (dirStat.st_mode & 0o777) == 0o700,
              dirStat.st_uid == getuid() else { throw ParentError.unsafeInputFile }
        ownedDirectory = dirStat
        guard replyStagingACLIsPrivate(dirFD) else { throw ParentError.unsafeInputFile }
        let copyName = sourceBasename
        let copyPath = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(copyName).path
        guard copyPath.utf8.count <= 1024 else { throw ParentError.unsafeInputFile }
        copyFD = try mutateStagedFile(check: checkStaging) {
            openat(dirFD, copyName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard copyFD >= 0 else { throw ParentError.unsafeInputFile }
        var createdStat = stat()
        guard fstat(copyFD, &createdStat) == 0 else { throw ParentError.unsafeInputFile }
        ownedCopy = createdStat
        guard replyStagingACLIsPrivate(copyFD) else { throw ParentError.unsafeInputFile }
        while true {
            try checkStaging()
            let count = try autoreleasepool {
                let chunk = try readReplyStagingChunk({ try handle.read(upToCount: 1_048_576) }, check: checkStaging)
                guard chunk.count <= AttachmentSource.maxBytes - bytesRead else { throw ParentError.unsafeInputFile }
                sourceDigest.update(data: chunk)
                var offset = 0
                while offset < chunk.count {
                    try checkStaging()
                    let wrote = chunk.withUnsafeBytes { data in
                        write(copyFD, data.baseAddress!.advanced(by: offset), chunk.count - offset)
                    }
                    if wrote < 0 && errno == EINTR { continue }
                    guard wrote > 0 else { throw ParentError.unsafeInputFile }
                    offset += wrote
                }
                return chunk.count
            }
            if count == 0 { break }
            bytesRead += count
        }
        var sourceAfter = stat()
        try source.recheckSourcePath()
        guard fstat(sourceFD, &sourceAfter) == 0, fileIdentity(sourceBefore, equals: sourceAfter),
              bytesRead > 0, bytesRead == sourceBefore.st_size else {
            throw ParentError.unsafeInputFile
        }
        guard try mutateStagedFile(check: checkStaging, { fchmod(copyFD, 0o600) }) == 0 else { throw ParentError.unsafeInputFile }
        try checkStaging()
        let reopened = openat(dirFD, copyName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard reopened >= 0 else { throw ParentError.unsafeInputFile }
        defer { close(reopened) }
        var copyStat = stat()
        guard fstat(copyFD, &createdStat) == 0,
              fstat(reopened, &copyStat) == 0,
              copyStat.st_dev == createdStat.st_dev, copyStat.st_ino == createdStat.st_ino,
              (copyStat.st_mode & S_IFMT) == S_IFREG,
              (copyStat.st_mode & 0o777) == 0o600,
              copyStat.st_uid == getuid(), copyStat.st_size == bytesRead else {
            throw ParentError.unsafeInputFile
        }
        let copyReader = FileHandle(fileDescriptor: reopened, closeOnDealloc: false)
        try handle.seek(toOffset: 0)
        var compared = 0
        while compared < bytesRead {
            try checkStaging()
            let count = try autoreleasepool {
                let original = try readReplyStagingChunk({ try handle.read(upToCount: min(1_048_576, bytesRead - compared)) }, check: checkStaging)
                guard !original.isEmpty else { throw ParentError.unsafeInputFile }
                var offset = 0
                while offset < original.count {
                    try checkStaging()
                    let copied = try readReplyStagingChunk({ try copyReader.read(upToCount: original.count - offset) }, check: checkStaging)
                    guard !copied.isEmpty, copied == original[offset..<(offset + copied.count)] else {
                        throw ParentError.unsafeInputFile
                    }
                    offset += copied.count
                }
                return original.count
            }
            compared += count
        }
        guard fstat(dirFD, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              (dirStat.st_mode & 0o777) == 0o700,
              dirStat.st_uid == getuid() else { throw ParentError.unsafeInputFile }
        let closeResult = close(copyFD)
        copyFD = -1
        guard closeResult == 0 else { throw ParentError.unsafeInputFile }
        let digest = "sha256:" + sourceDigest.finalize().map { String(format: "%02x", $0) }.joined()
        let evidence = try MessagesReplyAttachmentDraftEvidence(copyPath: copyPath,
                                                                 copyBasename: copyName,
                                                                 copySHA256: digest,
                                                                 copySize: bytesRead,
                                                                 copyStat: try statEvidence(createdStat),
                                                                 directoryPath: directory,
                                                                 directoryStat: try statEvidence(dirStat))
        try checkStaging()
        _ = try validateCopy(evidence, deadline)
        try checkStaging()
        try source.recheckSourcePath()
        try checkStaging()
        return evidence
    } catch {
        // Keep the directory descriptor open through cleanup. Only remove a
        // name still bound to the exact inode created here, including a
        // partially written file. Never follow a replaced path.
        let rollbackDeadline = cleanupDeadline ?? deadline
        var removedDirectory = false
        if !rollbackDeadline.expired, dirFD >= 0, let ownedDirectory {
            if let ownedCopy {
                var current = stat()
                if fstatat(dirFD, sourceBasename, &current, AT_SYMLINK_NOFOLLOW) == 0,
                   current.st_dev == ownedCopy.st_dev, current.st_ino == ownedCopy.st_ino,
                   current.st_uid == ownedCopy.st_uid, (current.st_mode & S_IFMT) == S_IFREG, !rollbackDeadline.expired {
                    _ = unlinkat(dirFD, sourceBasename, 0)
                }
            }
            var currentDirectory = stat()
            if fstatat(scratchFD, operationName, &currentDirectory, AT_SYMLINK_NOFOLLOW) == 0,
               currentDirectory.st_dev == ownedDirectory.st_dev,
               currentDirectory.st_ino == ownedDirectory.st_ino,
               currentDirectory.st_uid == ownedDirectory.st_uid,
               (currentDirectory.st_mode & S_IFMT) == S_IFDIR, !rollbackDeadline.expired {
                removedDirectory = unlinkat(scratchFD, operationName, AT_REMOVEDIR) == 0 // Only an empty directory can be removed.
            }
        }
        if createdDirectory && !removedDirectory {
            throw AppleError.upstream("No request reached the reply worker. Private copy preparation failed and cleanup could not be confirmed. Inspect the staging directory: \(directory)")
        }
        throw error
    }
}

private func physicalSystemPath(_ path: String) -> String {
    let hasSystemAlias = ["/var/", "/tmp/", "/etc/"].contains { path.utf8.starts(with: $0.utf8) }
    return hasSystemAlias ? "/private" + path : path
}

private func fileIdentity(_ lhs: stat, equals rhs: stat) -> Bool {
    lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size &&
    lhs.st_mode == rhs.st_mode && lhs.st_uid == rhs.st_uid &&
    lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec &&
    lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
}

private func statEvidence(_ value: stat) throws -> MessagesReplyAttachmentFileStat {
    try MessagesReplyAttachmentFileStat(device: UInt64(value.st_dev), inode: UInt64(value.st_ino), size: Int64(value.st_size),
                                        mode: UInt16(value.st_mode & 0o777), uid: UInt32(value.st_uid),
                                        modifiedSeconds: Int64(value.st_mtimespec.tv_sec),
                                        modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec),
                                        changedSeconds: Int64(value.st_ctimespec.tv_sec),
                                        changedNanoseconds: Int64(value.st_ctimespec.tv_nsec))
}

@discardableResult
func removeReplyAttachmentDraftCopyIfOwned(_ evidence: MessagesReplyAttachmentDraftEvidence, deadline: WorkerDeadline) throws -> Bool {
    let validated = try openValidatedReplyAttachmentDraftCopy(evidence, deadline: deadline)
    defer { validated.closeDirectory() }
    var entry = stat()
    guard fstatat(validated.directoryFD, evidence.copyBasename, &entry, AT_SYMLINK_NOFOLLOW) == 0,
          copyStatMatches(entry, evidence.copyStat) else { throw MessagesReplyComposerAXError.invalidPayload }
    try checkMessagesAXDeadline(deadline)
    guard unlinkat(validated.directoryFD, evidence.copyBasename, 0) == 0 else {
        throw MessagesReplyComposerAXError.invalidPayload
    }
    guard directoryIdentityStillMatches(evidence.directoryPath, evidence.directoryStat) else {
        throw MessagesReplyComposerAXError.invalidPayload
    }
    try checkMessagesAXDeadline(deadline)
    let parent = openat(validated.directoryFD, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw ReplyError.invalidPayload }
    defer { close(parent) }
    let name = URL(fileURLWithPath: evidence.directoryPath).lastPathComponent
    var named = stat()
    guard fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
          named.st_mode & S_IFMT == S_IFDIR, UInt64(named.st_dev) == evidence.directoryStat.device,
          UInt64(named.st_ino) == evidence.directoryStat.inode else {
        throw ReplyError.invalidPayload
    }
    try checkMessagesAXDeadline(deadline)
    guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else {
        throw MessagesReplyComposerAXError.invalidPayload
    }
    return true
}

private func directoryIdentityStillMatches(_ path: String, _ evidence: MessagesReplyAttachmentFileStat) -> Bool {
    var current = stat()
    return lstat(path, &current) == 0 &&
    (current.st_mode & S_IFMT) == S_IFDIR &&
    UInt64(current.st_dev) == evidence.device &&
    UInt64(current.st_ino) == evidence.inode &&
    UInt16(current.st_mode & 0o777) == evidence.mode &&
    UInt32(current.st_uid) == evidence.uid
}

private func fileStatMatches(_ stat: stat, _ evidence: MessagesReplyAttachmentFileStat) -> Bool {
    UInt64(stat.st_dev) == evidence.device &&
    UInt64(stat.st_ino) == evidence.inode &&
    Int64(stat.st_size) == evidence.size &&
    UInt16(stat.st_mode & 0o777) == evidence.mode &&
    UInt32(stat.st_uid) == evidence.uid &&
    Int64(stat.st_mtimespec.tv_sec) == evidence.modifiedSeconds &&
    Int64(stat.st_mtimespec.tv_nsec) == evidence.modifiedNanoseconds &&
    Int64(stat.st_ctimespec.tv_sec) == evidence.changedSeconds &&
    Int64(stat.st_ctimespec.tv_nsec) == evidence.changedNanoseconds
}

private func copyStatMatches(_ stat: stat, _ evidence: MessagesReplyAttachmentFileStat) -> Bool {
    (stat.st_mode & S_IFMT) == S_IFREG && fileStatMatches(stat, evidence) && evidence.mode == 0o600 && evidence.uid == UInt32(getuid())
}

private func directoryStatMatches(_ stat: stat, _ evidence: MessagesReplyAttachmentFileStat) -> Bool {
    (stat.st_mode & S_IFMT) == S_IFDIR && fileStatMatches(stat, evidence) && evidence.mode == 0o700 && evidence.uid == UInt32(getuid())
}

/// Only builds verified to stage on Open in both chat types qualify.
enum MessagesReplyChooserBuild {
    static func supportsStaging(osBuild: String?, messagesBuild: String?) -> Bool {
        osBuild == "26B131" && messagesBuild == "1491.200.101.1.4"
    }

    static func requireStagingSupport(bundleURL: URL) throws {
        var bytes = [CChar](repeating: 0, count: 128)
        var size = bytes.count
        let result = sysctlbyname("kern.osversion", &bytes, &size, nil, 0)
        let info = CFBundleCopyInfoDictionaryForURL(bundleURL as CFURL) as? [String: Any]
        let messagesBuild = info?["CFBundleVersion"] as? String
        guard result == 0, size > 1, size <= bytes.count, bytes[size - 1] == 0,
              let osBuild = String(bytes: bytes.prefix(size - 1).map { UInt8(bitPattern: $0) }, encoding: .utf8),
              supportsStaging(osBuild: osBuild, messagesBuild: messagesBuild) else {
            throw ReplyError.replyAttachmentChooserBuildUnverified
        }
    }

    static func requireStagingSupport(_ identity: MessagesAXProcessIdentity) throws {
        try requireStagingSupport(bundleURL: identity.bundleURL)
        // Check the running guest as well as the bundle on disk.
        let attributes = [kSecGuestAttributePid as String: identity.pid] as CFDictionary
        let rule = #"anchor apple and identifier "com.apple.MobileSMS" and info[CFBundleVersion] = "1491.200.101.1.4""#
        var code: SecCode?
        var requirement: SecRequirement?
        guard identity.pid > 0,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw ReplyError.replyAttachmentChooserBuildUnverified
        }
    }
}

/// Keep the file element attached to its row and list.
struct MessagesReplyChooserFileRow<Element: Equatable>: Equatable {
    let list: Element
    let row: Element
    let file: Element

    func permitsOpen(current: Self?, selected: [Element]) -> Bool {
        current == self && selected == [row]
    }

    // A detached list can still report a selection.
    func stillSelected(activeRow: () throws -> Self?, exactURL: (Element) throws -> Bool,
                       selectedRows: (Element) throws -> [Element]) rethrows -> Bool {
        try exactURL(file) && selectedRows(list) == [row] &&
            activeRow() == self && selectedRows(list) == [row] && exactURL(file)
    }
}

/// Ancestor columns lead to the staged file.
func replyChooserColumnURLsMatch(_ columns: [URL], file: URL) -> Bool {
    let target = file.standardizedFileURL.pathComponents
    guard file.isFileURL, let last = columns.last, last.standardizedFileURL == file.standardizedFileURL else { return false }
    var previousDepth = 0
    for column in columns.dropLast() {
        let ancestor = column.standardizedFileURL.pathComponents
        guard column.isFileURL, ancestor.count > previousDepth, ancestor.count < target.count,
              target.starts(with: ancestor) else { return false }
        previousDepth = ancestor.count
    }
    return true
}

private typealias ParentError = MessagesReplyComposerParentError
private typealias ReplyError = MessagesReplyComposerAXError

enum ReplyChooserCheck { case draft, sample, open }

func pressReplyChooserOpen(recheckDraft: (ReplyChooserCheck) throws -> Void, requireSheetFocus: () throws -> Void,
                           selectionMatches: () throws -> Bool, confirmRow: () throws -> Bool,
                           confirmButton: () throws -> Bool, press: () throws -> Void) throws {
    func checkSelection() throws {
        guard try selectionMatches() else { throw ReplyError.replyAttachmentLayoutDrift }
    }
    try requireSheetFocus()
    try checkSelection()
    for phase in [ReplyChooserCheck.draft, .sample] {
        try recheckDraft(.draft)
        try checkSelection()
        try recheckDraft(phase)
        guard try confirmRow() else { throw ReplyError.replyAttachmentLayoutDrift }
        try checkSelection()
    }
    try recheckDraft(.sample)
    guard try confirmButton() else { throw ReplyError.replyAttachmentLayoutDrift }
    try requireSheetFocus()
    try recheckDraft(.sample)
    try requireSheetFocus()
    try checkSelection()
    try recheckDraft(.open)
    try press()
}

func verifyReplyChooserFolder(_ expected: String, focus: () throws -> Void, value: () throws -> String?) throws {
    try focus()
    guard let path = try value(), path.utf8.elementsEqual(expected.utf8) else {
        throw ReplyError.replyAttachmentLayoutDrift
    }
    try focus()
}

func replyPathField<T: Equatable>(_ fields: [T], retained: inout T?) throws -> T? {
    if fields.isEmpty && retained == nil { return nil }
    guard fields.count == 1, retained == nil || retained == fields.first else { throw ReplyError.replyAttachmentLayoutDrift }
    retained = fields.first
    return retained
}

func writeReplyChooserFolder<Element: Equatable>(
    retained: Element, identified: Element?, applicationFocus: Element?, systemFocus: Element?,
    write: () throws -> Void
) throws {
    guard identified == retained,
          replyChooserFocusMatches(field: retained, application: applicationFocus, system: systemFocus) else {
        throw ReplyError.replyAttachmentLayoutDrift
    }
    try write()
}

func allowReplyFocusFallback(_ result: AXError, requireSystem: Bool) throws {
    guard !requireSystem, result == .cannotComplete else { throw ReplyError.replyAttachmentLayoutDrift }
}

func requireRestoredReplyPanel(_ attached: () throws -> Bool) throws {
    guard try attached() else { throw ReplyError.replyAttachmentLayoutDrift }
}

func replyChooserRestored<T: Equatable>(sheets: [T], original: T, focus: () throws -> Bool) throws -> Bool {
    if sheets == [original] { return false }
    guard sheets.isEmpty else { throw ReplyError.replyAttachmentLayoutDrift }
    guard (try? focus()) == true else { throw ReplyError.replyAttachmentLayoutDrift }
    return true
}

func replyChooserFocusMatches<Element: Equatable>(field: Element, application: Element?, system: Element?) -> Bool {
    application == field && system == field
}

// Shared by the synchronous chooser reads, including nested sheet and row lookups.
final class ReplyChooserReadDeadline {
    private(set) var current: WorkerDeadline

    init(_ deadline: WorkerDeadline) { current = deadline }

    func observe<T>(milliseconds: UInt64, _ body: () throws -> T) throws -> T {
        let previous = current
        current = previous.capped(millisecondsFromNow: milliseconds)
        defer { current = previous }
        try checkMessagesAXDeadline(current)
        let result = try body()
        try checkMessagesAXDeadline(current)
        return result
    }
}

func replyChooserFocusIsInSheet<Node: Hashable>(_ focus: Node, sheet: Node,
                                                role: (Node) throws -> String,
                                                parent: (Node) throws -> Node?) rethrows -> Bool {
    var node = focus
    var seen: Set<Node> = []
    for _ in 0..<24 {
        if try role(node) == kAXSheetRole { return node == sheet }
        guard seen.insert(node).inserted, let next = try parent(node) else { return false }
        node = next
    }
    return false
}

func replyChooserHasPassiveSidebarHighlight(role: String, identifier: String?,
                                          selectionRoles: [String], containsFileURL: Bool,
                                          containsFocus: Bool) -> Bool {
    role == kAXOutlineRole && identifier == "_NS:8" && !containsFileURL && !containsFocus &&
        selectionRoles.first == kAXRowRole &&
        selectionRoles.dropFirst().sorted() == [kAXCellRole, kAXImageRole, kAXStaticTextRole].sorted()
}

func selectReplyChooserRowIfNeeded<Row: Equatable>(_ row: Row, selectedRows: () throws -> [Row],
                                                   recheck: () throws -> Void, select: () -> Void) rethrows {
    guard try selectedRows() != [row] else { return }
    try recheck()
    select()
}

func replyChooserSelectionValue(status: AXError, value: CFTypeRef?) throws -> CFTypeRef? {
    if status == .attributeUnsupported { return nil }
    guard status == .success, let value else { throw ReplyError.replyAttachmentLayoutDrift }
    return value
}

func postReplyChooserKeyPair(deadline: WorkerDeadline, beforePosting: () throws -> Void,
                             confirm: () throws -> Void = {}, down: () -> Void, up: () -> Void) throws {
    try beforePosting()
    try confirm()
    try checkMessagesAXDeadline(deadline)
    down()
    up()
}

func reconciledReplyChooserRows<Row: Equatable>(children: [Row]?, rows: [Row]?) throws -> [Row]? {
    if let children, let rows, children != rows {
        throw ReplyError.replyAttachmentLayoutDrift
    }
    return children ?? rows
}

func decodeReplyChooserSelection(_ raw: CFTypeRef?, columnContainer: Bool = false) throws -> [AXUIElement] {
    guard let raw else {
        if columnContainer { return [] }
        throw ReplyError.replyAttachmentLayoutDrift
    }
    guard CFGetTypeID(raw) == CFArrayGetTypeID(), CFArrayGetCount((raw as! CFArray)) <= 256,
          let values = raw as? [AnyObject] else {
        throw ReplyError.replyAttachmentLayoutDrift
    }
    return try values.map { value in
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw ReplyError.replyAttachmentLayoutDrift
        }
        return value as! AXUIElement
    }
}

struct MessagesReplyFileChooser {
    let process: MessagesAXProcess
    let window: LiveAXElement
    let replyPanel: LiveAXElement
    let replyField: LiveAXElement
    private let readDeadline: ReplyChooserReadDeadline
    private var deadline: WorkerDeadline { readDeadline.current }

    init(process: MessagesAXProcess, window: LiveAXElement, replyPanel: LiveAXElement,
         replyField: LiveAXElement, deadline: WorkerDeadline) {
        self.process = process
        self.window = window
        self.replyPanel = replyPanel
        self.replyField = replyField
        self.readDeadline = ReplyChooserReadDeadline(deadline)
    }
    private let error = ReplyError.replyAttachmentLayoutDrift

    private func check() throws {
        try checkMessagesAXDeadline(deadline)
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == process.identity.pid else { throw error }
        try checkMessagesAXSession(CGSessionCopyCurrentDictionary() as NSDictionary?)
        try checkMessagesAXDeadline(deadline)
    }

    private func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
        try check()
        let timeout = Float(min(0.3, Double(deadline.remainingNanoseconds) / 2_000_000_000))
        guard timeout > 0, AXUIElementSetMessagingTimeout(element, timeout) == .success else { throw error }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        if name == kAXSelectedChildrenAttribute || name == kAXSelectedRowsAttribute {
            return try replyChooserSelectionValue(status: status, value: value)
        }
        if status == .noValue || status == .attributeUnsupported { return nil }
        guard status == .success else { throw error }
        return value
    }

    private func related(_ element: AXUIElement, _ name: String) throws -> AXUIElement? {
        guard let raw = try attribute(element, name) else { return nil }
        guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw error }
        return (raw as! AXUIElement)
    }

    private func one(_ nodes: [AXUIElement]) throws -> AXUIElement {
        guard nodes.count == 1 else { throw error }
        return nodes[0]
    }

    private func children(_ element: AXUIElement) throws -> [AXUIElement] {
        try LiveAXElement(element: element).children(limit: 256, deadline: deadline).map {
            guard let node = $0 as? LiveAXElement else { throw error }
            return node.element
        }
    }

    private func role(_ node: AXUIElement) throws -> String {
        try LiveAXElement(element: node).role(deadline: deadline)
    }

    private func scan(_ root: AXUIElement, pruningLists: Bool = false, stoppingAt: Set<String> = []) throws -> [AXUIElement] {
        let lists = ["AXList", "AXTable", "AXOutline", "AXBrowser", "AXRow", "AXScrollArea", "AXCell"]
        var queue = [root], seen: Set<AXUIElement> = [root]
        var index = 0
        while index < queue.count {
            try check()
            let node = queue[index]
            index += 1
            let nodeRole = try role(node)
            if node != root && (nodeRole == kAXSheetRole || stoppingAt.contains(nodeRole) || (pruningLists && lists.contains(nodeRole))) { continue }
            for child in try children(node) where seen.insert(child).inserted {
                guard queue.count < 768 else { throw error }
                queue.append(child)
            }
        }
        return queue
    }

    private func wait(for find: () throws -> AXUIElement?) throws -> AXUIElement {
        try readDeadline.observe(milliseconds: 3_000) {
            repeat {
                try check()
                do {
                    if let result = try find() { return result }
                } catch MessagesAXNavigationError.axFailure {
                    // During directory changes, retry reads only.
                } catch let drift as MessagesAXRouteDrift where drift.reason == .relationshipCountChanged {
                    // The visible file list is still being populated.
                }
                Thread.sleep(forTimeInterval: Double(min(deadline.remainingNanoseconds, 40_000_000)) / 1e9)
            } while !deadline.expired
            throw error
        }
    }

    private func belongs(_ node: AXUIElement, to root: AXUIElement, requireVisibleLinks: Bool = false) throws -> Bool {
        var child = node
        var seen: Set<AXUIElement> = []
        for _ in 0..<24 {
            if child == root { return true }
            guard seen.insert(child).inserted, let parent = try related(child, kAXParentAttribute) else { return false }
            if requireVisibleLinks, try !children(parent).contains(child) { return false }
            child = parent
        }
        return false
    }

    private func requireFocus(in sheet: AXUIElement, expected: AXUIElement? = nil) throws {
        guard let application = process.root as? LiveAXElement,
              let focused = try related(application.element, kAXFocusedUIElementAttribute),
              expected == nil || focused == expected,
              try replyChooserFocusIsInSheet(focused, sheet: sheet, role: role,
                                             parent: { try related($0, kAXParentAttribute) }),
              try foregroundReplyField(requireSystem: true) == focused else {
            throw error
        }
        try check()
    }

    private func press(_ node: AXUIElement, in sheet: AXUIElement, recheckDraft: (ReplyChooserCheck) throws -> Void,
                       confirmRow: () throws -> Bool, finalRow: () throws -> Bool,
                       selectionMatches: () throws -> Bool) throws {
        let element = LiveAXElement(element: node)
        guard try element.enabled(deadline: deadline) == true,
              try element.processIdentifier(deadline: deadline) == process.identity.pid,
              try element.actions(deadline: deadline).contains(kAXPressAction) else { throw error }
        try pressReplyChooserOpen(recheckDraft: recheckDraft, requireSheetFocus: { try requireFocus(in: sheet) },
                                  selectionMatches: selectionMatches, confirmRow: confirmRow, confirmButton: {
            guard try belongs(node, to: sheet, requireVisibleLinks: true),
                  try element.enabled(deadline: deadline) == true,
                  try finalRow() else { return false }
            return try related(sheet, kAXDefaultButtonAttribute).map { $0 == node } ?? true
        }) {
            try element.performAction(named: kAXPressAction, deadline: deadline)
        }
    }

    private func foregroundReplyField(requireSystem: Bool = false) throws -> AXUIElement? {
        try check()
        let system = AXUIElementCreateSystemWide()
        let timeout = Float(min(0.3, Double(deadline.remainingNanoseconds) / 2_000_000_000))
        guard timeout > 0, AXUIElementSetMessagingTimeout(system, timeout) == .success else { throw error }
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value)
        if result == .success {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { throw error }
            return (value as! AXUIElement)
        }
        // On the qualified build, the system-wide element can be unavailable in the
        // conversation. Read focus from the app macOS independently reports as frontmost.
        try allowReplyFocusFallback(result, requireSystem: requireSystem)
        guard let foreground = NSWorkspace.shared.frontmostApplication,
              foreground.processIdentifier == process.identity.pid,
              foreground.bundleURL?.standardizedFileURL == process.identity.bundleURL.standardizedFileURL else { throw error }
        let field = try related(AXUIElementCreateApplication(foreground.processIdentifier), kAXFocusedUIElementAttribute)
        try check()
        return field
    }

    private func selectedRows(_ list: AXUIElement) throws -> [AXUIElement] {
        let viewRole = try role(list)
        let children = try attribute(list, kAXSelectedChildrenAttribute).map { try decodeReplyChooserSelection($0) }
        if viewRole == kAXOutlineRole || viewRole == kAXTableRole {
            let rows = try attribute(list, kAXSelectedRowsAttribute).map { try decodeReplyChooserSelection($0) }
            if let selection = try reconciledReplyChooserRows(children: children, rows: rows) { return selection }
        } else if let children {
            return children
        }
        // Verify the selection in every ColumnView list.
        let identifier = try attribute(list, kAXIdentifierAttribute) as? String
        return try decodeReplyChooserSelection(nil, columnContainer: viewRole == kAXBrowserRole && identifier == "ColumnView")
    }

    private enum FolderKey { case showPath, confirm }

    private func key(_ key: FolderKey, in sheet: AXUIElement, field: AXUIElement? = nil,
                     inside outerSheet: AXUIElement? = nil, expectedFolder: String? = nil, beforePosting: () throws -> Void = {}) throws {
        guard let app = process.root as? LiveAXElement else { throw error }
        func confirm() throws {
            if let outerSheet {
                guard try children(window.element).contains(outerSheet),
                      try scan(outerSheet, pruningLists: true).contains(sheet) else { throw error }
            }
            if key == .confirm {
                guard let field, let expectedFolder else { throw error }
                try verifyReplyChooserFolder(expectedFolder, focus: { try requireFocus(in: sheet, expected: field) },
                                             value: { try attribute(field, kAXValueAttribute) as? String })
            } else {
                try requireFocus(in: sheet, expected: field)
            }
        }
        let pid = process.identity.pid
        var down: AXError = .failure
        var up: AXError = .failure
        let latest = deadline.uptimeNanoseconds
        var started = false, released = false
        try postReplyChooserKeyPair(deadline: deadline, beforePosting: beforePosting, confirm: confirm,
            down: { down = AppleReplyChooserKey(app.element, pid, key == .confirm, true, latest, &started) },
            up: { if started { up = AppleReplyChooserKey(app.element, pid, key == .confirm, false, latest, &released) } })
        guard down == .success, up == .success else { throw error }
        try check()
    }

    // Select the private copy by URL in the window-owned NSOpenPanel.
    func choose(_ file: URL, beforeFolderReturn: () -> Void, beforeOpen: () throws -> Void, recheckDraft: (ReplyChooserCheck) throws -> Void) throws {
        try MessagesReplyChooserBuild.requireStagingSupport(process.identity)
        guard let app = process.root as? LiveAXElement,
              let menuBar = try app.menuBar(deadline: deadline),
              try related(app.element, kAXFocusedUIElementAttribute) == replyField.element,
              try attribute(replyField.element, kAXIdentifierAttribute) as? String == "messageBodyField",
              try related(replyField.element, kAXWindowAttribute) == window.element,
              try related(app.element, kAXFocusedWindowAttribute) == window.element else { throw error }
        func sheets() throws -> [AXUIElement] {
            try children(window.element).filter { try role($0) == kAXSheetRole }
        }
        guard try sheets().isEmpty else { throw error }
        let conversation = try one(children(menuBar.element).filter {
            try attribute($0, kAXIdentifierAttribute) as? String == "com.messages.conversationsmenu"
        })
        let menu = try one(children(conversation))
        let item = try one(children(menu).filter {
            try role($0) == kAXMenuItemRole && attribute($0, kAXIdentifierAttribute) as? String == "send_file…"
        })
        guard try attribute(item, kAXEnabledAttribute) as? Bool == true,
              try sheets().isEmpty, try related(app.element, kAXFocusedWindowAttribute) == window.element,
              try replyChooserFocusMatches(field: replyField.element,
                                           application: related(app.element, kAXFocusedUIElementAttribute),
                                           system: foregroundReplyField()) else { throw error }
        try check()
        // On AX timeout wait for this window’s sheet. Never retry the action.
        let menuStatus = AXUIElementPerformAction(item, kAXPressAction as CFString)
        guard menuStatus == .success || menuStatus == .cannotComplete else { throw error }
        let sheet = try wait {
            let found = try sheets()
            return found.isEmpty ? nil : try one(found)
        }
        func openButton() throws -> AXUIElement {
            guard try role(sheet) == kAXSheetRole,
                  try attribute(sheet, kAXIdentifierAttribute) as? String == "open-panel" else { throw error }
            let button = try one(scan(sheet, pruningLists: true).filter {
                try role($0) == kAXButtonRole && attribute($0, kAXIdentifierAttribute) as? String == "OKButton"
            })
            if let semanticDefault = try related(sheet, kAXDefaultButtonAttribute), semanticDefault != button { throw error }
            return button
        }
        let open = try openButton()
        guard try sheets() == [sheet] else { throw error }
        try key(.showPath, in: sheet)
        func locationSheets() throws -> [AXUIElement] {
            try scan(sheet, pruningLists: true).filter { try $0 != sheet && role($0) == kAXSheetRole }
        }
        let location = try wait {
            let nested = try locationSheets()
            guard !nested.isEmpty else { return nil }
            let candidate = try one(nested)
            guard try attribute(candidate, kAXIdentifierAttribute) as? String == "GoToWindow" else { throw error }
            return candidate
        }
        var retainedPath: AXUIElement?
        func pathField() throws -> AXUIElement? {
            guard try sheets() == [sheet], try locationSheets() == [location],
                  try attribute(location, kAXIdentifierAttribute) as? String == "GoToWindow" else { throw error }
            return try replyPathField(scan(location, pruningLists: true).filter {
                try role($0) == kAXTextFieldRole && attribute($0, kAXIdentifierAttribute) as? String == "PathTextField"
            }, retained: &retainedPath)
        }
        let field = try wait {
            guard let candidate = try pathField() else { return nil }
            return try related(app.element, kAXFocusedUIElementAttribute) == candidate ? candidate : nil
        }
        let folder = file.deletingLastPathComponent().path
        try writeReplyChooserFolder(retained: field, identified: pathField(),
                                    applicationFocus: related(app.element, kAXFocusedUIElementAttribute),
                                    systemFocus: foregroundReplyField(requireSystem: true)) {
            try check()
            guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, folder as CFString) == .success else { throw error }
        }
        guard try attribute(field, kAXValueAttribute) as? String == folder,
              try pathField() == field else { throw error }
        try key(.confirm, in: location, field: field, inside: sheet, expectedFolder: folder) {
            try recheckDraft(.open)
            guard try pathField() == field else { throw error }
            beforeFolderReturn()
        }
        func fileURL(_ node: AXUIElement) throws -> URL? {
            try LiveAXElement(element: node).fileURLAttribute(named: kAXURLAttribute, deadline: deadline)?.standardizedFileURL
        }
        func exactURL(_ node: AXUIElement) throws -> Bool { try fileURL(node) == file }
        func identifiesOnlyFile(_ row: AXUIElement, at found: AXUIElement) throws -> Bool {
            let nodes = try scan(row)
            return try nodes.contains(found) && exactURL(found) && nodes.compactMap(fileURL) == [file]
        }
        func fileColumns() throws -> [AXUIElement] {
            let panels = try scan(sheet, stoppingAt: [kAXBrowserRole, kAXListRole, kAXOutlineRole, kAXTableRole])
            let browser = try one(panels.filter {
                try role($0) == kAXBrowserRole && attribute($0, kAXIdentifierAttribute) as? String == "ColumnView"
            })
            for view in panels where view != browser {
                let viewRole = try role(view)
                guard [kAXBrowserRole, kAXListRole, kAXOutlineRole, kAXTableRole].contains(viewRole) else { continue }
                let selected = try selectedRows(view)
                guard !selected.isEmpty else { continue }
                // The qualified Places sidebar highlights a location independently
                // of the file selection. Prove the exact passive row and active sheet.
                guard selected.count == 1, viewRole == kAXOutlineRole,
                      try belongs(selected[0], to: view, requireVisibleLinks: true),
                      let focus = try related(app.element, kAXFocusedUIElementAttribute),
                      try foregroundReplyField(requireSystem: true) == focus,
                      try replyChooserFocusIsInSheet(focus, sheet: sheet, role: role,
                                                    parent: { try related($0, kAXParentAttribute) }) else { throw error }
                let nodes = try scan(selected[0])
                guard try replyChooserHasPassiveSidebarHighlight(role: viewRole,
                    identifier: attribute(view, kAXIdentifierAttribute) as? String,
                    selectionRoles: nodes.map(role), containsFileURL: !nodes.compactMap(fileURL).isEmpty,
                    containsFocus: belongs(focus, to: view)) else { throw error }
            }
            guard try selectedRows(browser).isEmpty else { throw error }
            let lists = try scan(browser, stoppingAt: [kAXListRole]).filter { try role($0) == kAXListRole }
            guard !lists.isEmpty else { throw error }
            return lists
        }
        func currentRow(in list: AXUIElement) throws -> MessagesReplyChooserFileRow<AXUIElement>? {
            let matches = try scan(list).filter(exactURL)
            guard !matches.isEmpty else { return nil }
            let fileElement = try one(matches)
            var row = fileElement
            for _ in 0..<4 {
                guard let parent = try related(row, kAXParentAttribute),
                      try children(parent).contains(row) else { throw error }
                if parent == list {
                    guard try identifiesOnlyFile(row, at: fileElement) else { throw error }
                    return MessagesReplyChooserFileRow(list: list, row: row, file: fileElement)
                }
                row = parent
            }
            throw error
        }
        func selectedColumnURLs(_ views: [AXUIElement]) throws -> [URL] {
            try views.map { view in
                let row = try one(selectedRows(view))
                guard try children(view).contains(row) else { throw error }
                let urls = try scan(row).compactMap(fileURL)
                guard urls.count == 1 else { throw error }
                return urls[0]
            }
        }
        _ = try wait {
            guard try sheets() == [sheet] else { throw error }
            guard try locationSheets().isEmpty else { return nil }
            guard let last = try fileColumns().last else { return nil }
            return try currentRow(in: last)?.file
        }
        let capturedColumns = try fileColumns()
        guard let capturedList = capturedColumns.last, let retained = try currentRow(in: capturedList) else { throw error }
        let list = retained.list, row = retained.row
        try selectReplyChooserRowIfNeeded(row, selectedRows: { try selectedRows(list) }, recheck: {
            try recheckDraft(.sample)
            try requireFocus(in: sheet)
            guard try sheets() == [sheet], try locationSheets().isEmpty, try fileColumns() == capturedColumns,
                  try currentRow(in: list) == retained, try exactURL(retained.file) else { throw error }
            try check()
        }) {
            _ = AXUIElementSetAttributeValue(list, kAXSelectedChildrenAttribute as CFString, [row] as CFArray)
        }
        // The setter can report failure on success. Observe once selected.
        _ = try wait { try selectedRows(list) == [row] ? row : nil }
        try beforeOpen()
        let selection = try capturedColumns.map(selectedRows)
        func activeRow() throws -> MessagesReplyChooserFileRow<AXUIElement>? {
            guard try sheets() == [sheet], try locationSheets().isEmpty, try openButton() == open else { throw error }
            let columns = try fileColumns()
            guard columns == capturedColumns, let last = columns.last,
                  replyChooserColumnURLsMatch(try selectedColumnURLs(columns), file: file) else { throw error }
            return try currentRow(in: last)
        }
        guard try retained.permitsOpen(current: activeRow(), selected: selectedRows(list)) else { throw error }
        try press(open, in: sheet, recheckDraft: recheckDraft, confirmRow: {
            try belongs(list, to: sheet, requireVisibleLinks: true) &&
                belongs(retained.file, to: row, requireVisibleLinks: true) &&
                children(list).contains(row) && exactURL(retained.file) && selectedRows(list) == [row]
        }, finalRow: {
            try capturedColumns.map(selectedRows) == selection && exactURL(retained.file) && selectedRows(list) == [row]
        }) {
            try retained.stillSelected(activeRow: activeRow, exactURL: exactURL, selectedRows: selectedRows)
        }
        _ = try wait {
            guard try replyChooserRestored(sheets: sheets(), original: sheet, focus: {
                try related(app.element, kAXFocusedWindowAttribute) == window.element &&
                    replyChooserFocusMatches(field: replyField.element,
                                             application: related(app.element, kAXFocusedUIElementAttribute),
                                             system: foregroundReplyField(requireSystem: true))
            }) else { return nil }
            return window.element
        }
        // Allow one rendering interval before the first visibility check.
        // Once observed, ancestry loss is terminal, even if focus survived.
        Thread.sleep(forTimeInterval: min(0.1, Double(deadline.remainingNanoseconds) / 1e9))
        try check()
        try requireRestoredReplyPanel {
            try sheets().isEmpty && belongs(replyField.element, to: window.element, requireVisibleLinks: true) &&
                belongs(replyPanel.element, to: window.element, requireVisibleLinks: true)
        }
    }
}
