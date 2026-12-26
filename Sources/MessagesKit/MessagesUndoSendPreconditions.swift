import Foundation

/// Necessary ownership, delivery, transport and timing checks only. A satisfied
/// result does not qualify a native part, retraction markers or a UI route, and
/// never authorizes execution. Call again with fresh observations and time
/// immediately before any separately qualified native action.
enum MessagesUndoSendPreconditions {
    enum Assessment: Equatable {
        case satisfied, notOwnSentMessage, deliveryStateUnavailable, ambiguousChatIdentifier
        case unsupportedService, unsupportedBalloon, unsupportedSchedule, invalidSubject, expired, invalidTimestamp
    }

    static func assess(_ observation: MessagesUndoSendObservation.Snapshot,
                       now: Date) -> Assessment {
        guard observation.isFromMe == .value(1), observation.isSent == .value(1) else {
            return .notOwnSentMessage
        }
        guard observation.error == .value(0) else { return .deliveryStateUnavailable }
        guard observation.serviceUTF8 == .value(Data("iMessage".utf8)) else {
            return .unsupportedService
        }
        if case .text(let chatService) = observation.identity.chatService,
           chatService != Data("iMessage".utf8) {
            return .unsupportedService
        }
        // The native registry forwards only the suffix after the final ASCII semicolon.
        if case .text(let identifier) = observation.identity.chatIdentifier, identifier.contains(0x3B) {
            return .ambiguousChatIdentifier
        }
        guard allowsBalloon(observation.balloonBundleUTF8) else { return .unsupportedBalloon }
        guard observation.schedule.allowsRetraction else { return .unsupportedSchedule }
        guard observation.hasValidSubjectStorage else { return .invalidSubject }
        switch MessagesUndoSendTimeWindow.assess(sentDateRaw: observation.identity.sentDateRaw, now: now) {
        case .withinWindow: return .satisfied
        case .expired: return .expired
        case .invalidTimestamp: return .invalidTimestamp
        }
    }

    // macOS 27.2 accepts these provider IDs directly or in the third
    // component of an extension ID. Native item eligibility is still required.
    private static let retractableProviders = Set([
        "com.apple.messages.URLBalloonProvider", "com.apple.DigitalTouchBalloonProvider",
        "com.apple.Jellyfish.Animoji", "com.apple.messages.Polls"
    ].map { Data($0.utf8) })

    static func allowsBalloon(_ field: MessagesUndoSendObservation.Field<Data>?) -> Bool {
        if field == .null { return true }
        guard case .value(let bytes)? = field else { return false }
        if bytes.isEmpty { return true }
        guard let text = String(data: bytes, encoding: .utf8), text.utf8.elementsEqual(bytes) else { return false }
        let parts = bytes.split(separator: 0x3a, maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 3, let identifier = parts.last else { return false }
        return retractableProviders.contains(identifier)
    }
}
