import CryptoKit
import Foundation

/// Compare a worker's fresh database read with the
/// parent's locked baseline. Input is always a successfully loaded snapshot.
/// Retain both stored bytes and decoded mappings so a change in part or
/// attachment selection cannot pass even when the underlying archive matches.
enum MessagesUndoSendBaselineDigest {
    private struct Writer {
        var hash = SHA256()

        mutating func integer(_ value: Int64) {
            var encoded = value.bigEndian
            withUnsafeBytes(of: &encoded) { hash.update(bufferPointer: $0) }
        }

        mutating func bytes(_ value: Data) {
            integer(Int64(value.count))
            hash.update(data: value)
        }

        mutating func text(_ value: String) { bytes(Data(value.utf8)) }

        mutating func route(_ field: MessagesUndoSendIdentity.RouteField) {
            switch field {
            case .missing: integer(0)
            case .null: integer(1)
            case .text(let value): integer(2); bytes(value)
            }
        }

        mutating func part(_ value: NativeMessageParts.NativePart) {
            integer(Int64(value.index))
            integer(Int64(value.utf16Ranges.count))
            for range in value.utf16Ranges {
                integer(Int64(range.location))
                integer(Int64(range.length))
            }
            if let guid = value.attachmentGUID {
                integer(1)
                text(guid)
            } else {
                integer(0)
            }
        }

        mutating func attachment(_ value: MessagesAttachmentRetrievalState.Identity) {
            integer(value.rowid)
            bytes(value.guid)
        }

        mutating func numberField(_ field: MessagesUndoSendObservation.Field<Int64>) {
            switch field {
            case .null: integer(0)
            case .wrongType: integer(1)
            case .value(let value): integer(2); integer(value)
            }
        }

        mutating func dataField(_ field: MessagesUndoSendObservation.Field<Data>?) {
            switch field {
            case nil: integer(0)
            case .null: integer(1)
            case .wrongType: integer(2)
            case .value(let value): integer(3); bytes(value)
            }
        }
    }

    static func digest(_ snapshot: MessagesUndoSendTargetSnapshot.Snapshot) -> Data {
        var writer = Writer()
        writer.text("apple-cli.undo-send.stored-baseline.v1")
        let observed = snapshot.part.observation
        let id = observed.identity
        writer.integer(id.chatRowid)
        writer.text(id.chatGUID)
        writer.integer(id.chatStyle)
        writer.route(id.chatIdentifier)
        writer.route(id.chatService)
        writer.integer(id.messageRowid)
        writer.text(id.messageGUID)
        writer.integer(id.sentDateRaw)
        writer.route(id.account)
        writer.route(id.accountGUID)
        writer.integer(Int64(id.participantHandles.count))
        for handle in id.participantHandles { writer.text(handle) }
        writer.integer(observed.hasExclusiveChatMembership ? 1 : 0)
        for field in [observed.isFromMe, observed.isSent, observed.error, observed.dateEdited,
                      observed.dateRetracted, observed.schedule.type, observed.schedule.state] {
            writer.numberField(field)
        }
        for field in [observed.serviceUTF8, observed.balloonBundleUTF8, observed.subjectUTF8,
                      observed.textUTF8, observed.attributedBody, observed.summaryInfo] {
            writer.dataField(field)
        }
        writer.text(snapshot.part.fullText)
        writer.part(snapshot.part.selectedPart)
        writer.integer(Int64(snapshot.part.nativeParts.count))
        for part in snapshot.part.nativeParts { writer.part(part) }
        writer.integer(Int64(snapshot.part.selectedTextFragments.count))
        for fragment in snapshot.part.selectedTextFragments { writer.text(fragment) }
        writer.integer(Int64(snapshot.attachments.count))
        for member in snapshot.attachments { writer.attachment(member) }
        if let selected = snapshot.selectedAttachment {
            writer.integer(1)
            writer.attachment(selected)
        } else {
            writer.integer(0)
        }
        writer.integer(snapshot.canVerifyBaseline ? 1 : 0)
        return Data(writer.hash.finalize())
    }
}
