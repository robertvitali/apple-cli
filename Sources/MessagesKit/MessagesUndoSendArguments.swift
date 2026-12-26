import ArgumentParser
import AppleKit
import Foundation

/// Resolve a preview only. Stored eligibility never grants permission to retract.
struct MessagesUndoSendArguments: ParsableArguments {
    @Option(name: .long) var chatRowid: Int64?
    @Option(name: .long) var chatGuid: String?
    @Option(name: .long) var messageRowid: Int64?
    @Option(name: .long) var messageGuid: String?
    @Option(name: .long, help: "Exact native text or attachment part index from messages get.")
    var partIndex: Int?

    func resolve(databasePath: String, gate: MessagesWriteGuard.Gate,
                 deadline: WorkerDeadline = .millisecondsFromNow(5000),
                 now: () -> Date = Date.init,
                 isCancelled: @escaping () -> Bool = { false }) throws -> MessagesUndoSendTargetSnapshot.Snapshot {
        let chat = try parseChatSelector(rowid: chatRowid, guid: chatGuid)
        let message = try parseMessageSelector(rowid: messageRowid, guid: messageGuid)
        // The mutation reader's identity bound is UTF-8 bytes, stricter than
        // the shared read-command parser's Unicode-scalar bound.
        for guid in [chatGuid, messageGuid].compactMap({ $0 }) {
            guard guid.utf8.count <= 512 else {
                throw AppleError.validation("Undo Send target GUID exceeds the 512-byte limit")
            }
        }
        guard let partIndex, (0...Int(Int32.max)).contains(partIndex) else {
            throw AppleError.validation("pass a nonnegative --part-index within the native range")
        }
        do {
            return try MessagesUndoSendPreview.read(databasePath: databasePath, chat: chat,
                message: message, partIndex: partIndex, gate: gate, deadline: deadline,
                now: now, isCancelled: isCancelled)
        } catch MessagesUndoSendIdentity.Failure.candidateLimit {
            throw AppleError.validation("Undo Send identity verification exceeded the numeric candidate limit")
        } catch MessagesUndoSendPreview.Failure.rejected(let reason, let sandboxDenied) {
            let detail: String
            switch reason {
            case .expired: detail = "the two-minute window has expired"
            case .notOwnSentMessage: detail = "requires your own sent message"
            case .unsupportedSchedule: detail = "unsupported schedule state"
            case .unsupportedService: detail = "requires iMessage"
            case .unsupportedBalloon: detail = "unsupported message content"
            case .invalidSubject: detail = "invalid subject storage"
            case .deliveryStateUnavailable: detail = "unconfirmed send state"
            case .invalidTimestamp: detail = "invalid timestamp"
            case .ambiguousChatIdentifier: detail = "ambiguous conversation identifier"
            case .satisfied: detail = "eligibility evidence unavailable"
            }
            let message = "Undo Send target is ineligible (\(detail))."
            if sandboxDenied {
                throw AppleError.safetyViolation(
                    message + " Sandboxed Undo Send requires a labeled part and one allowed direct recipient.", sandbox: true)
            }
            throw AppleError.validation(message)
        } catch MessagesUndoSendPreview.Failure.sandboxViolation {
            throw AppleError.safetyViolation("sandboxed Undo Send requires a labeled part and one allowed direct recipient", sandbox: true)
        } catch MessagesUndoSendIdentity.Failure.targetNotFound {
            throw AppleError.notFound("Undo Send target was not found")
        } catch MessagesUndoSendIdentity.Failure.invalidTarget {
            throw AppleError.validation("Undo Send target identity or membership is invalid")
        } catch MessagesUndoSendTargetSnapshot.Failure.ineligible {
            throw AppleError.validation("Undo Send target is ineligible or its eligibility evidence is unavailable")
        } catch is MessagesUndoSendPart.Failure {
            throw AppleError.validation("Undo Send target must identify an available exact native part")
        } catch WorkerProtocolError.cancelled {
            throw AppleError.upstream("Undo Send preview was cancelled")
        } catch MessagesAXNavigationError.deadlineExpired {
            throw AppleError.upstream("Undo Send preview deadline expired")
        } catch {
            // Database, decoder and filesystem diagnostics can carry private
            // values. The command boundary emits a fixed public category only.
            throw AppleError.upstream("Undo Send target could not be read and verified within its limits")
        }
    }
}
