import Foundation

/// Wire is the Mac's side of the byte format it shares with the agent on the Pixel: messages
/// of a one-byte type, a two-byte big-endian length and a body. It is apart from the socket so
/// that tests can check it byte for byte against the agent's Wire.java. The design page
/// docs/maxwell/designs/calls.mdx lists the messages, clipboard.mdx the two that carry copies, and notifications.mdx the two of notifications.
public enum Wire {
    public enum Message: Equatable {
        case hello(protocolVersion: UInt8, sampleRate: UInt32)
        case callStarted
        case callEnded
        case downlinkFrame(Data)
        case callState(CallState, ringingNumber: String)
        case contact(Contact)
        case contactsEnd
        case callRecord(CallRecord)
        case callRecordsEnd
        case calls([PhoneCall])
        case clipChunk(Clip.Chunk)
        /// A chunk of one of the phone's notification events, a line of JSON.
        case notificationChunk(last: Bool, bytes: Data)
        case directAudio(DirectAudioOffer)
    }

    /// DirectAudioOffer says where the frames of the call that just started may go without adb, and
    /// the key that seals them, made for this call alone.
    public struct DirectAudioOffer: Equatable {
        public let port: UInt16
        public let key: Data
        public let address: String
    }

    /// What the Mac may ask of the phone's calls when it has more than one. The numbers are the
    /// places of the agent's Companion.REQUESTS, counted from 1.
    public enum CallRequest: UInt8 {
        /// Answers the call that rings, and holds the active one for it.
        case answer = 1
        /// Declines the call that rings, and leaves the active one as it is.
        case decline = 2
        /// Takes the held call off hold, and holds the active one for it.
        case swap = 3
        /// Joins the active call and the held one into a conference.
        case merge = 4
    }

    /// What the phone's calls are doing, as the agent reports it.
    public enum CallState: UInt8 {
        case idle = 0
        case ringing = 1
        case active = 2
    }

    public static let protocolVersion: UInt8 = 13
    static let typeHello: UInt8 = 1
    static let typeCallStarted: UInt8 = 2
    static let typeCallEnded: UInt8 = 3
    static let typeDownlinkFrame: UInt8 = 4
    static let typeUplinkFrame: UInt8 = 5
    static let typeToken: UInt8 = 6
    static let typeCallState: UInt8 = 7
    static let typeAnswer: UInt8 = 8
    static let typeEndCall: UInt8 = 9
    static let typeListContacts: UInt8 = 10
    static let typeContact: UInt8 = 11
    static let typeContactsEnd: UInt8 = 12
    static let typeDial: UInt8 = 13
    static let typeAlive: UInt8 = 14
    static let typeMoveCall: UInt8 = 15
    static let typeSilenceRinger: UInt8 = 16
    static let typeListCalls: UInt8 = 17
    static let typeCallRecord: UInt8 = 18
    static let typeCallRecordsEnd: UInt8 = 19
    static let typePressKey: UInt8 = 20
    static let typeCalls: UInt8 = 21
    static let typeCallRequest: UInt8 = 22
    static let typeClipChunk: UInt8 = 23
    static let typeShareClipboard: UInt8 = 24
    static let typeNotificationEvent: UInt8 = 25
    static let typeNotificationRequest: UInt8 = 26
    static let typeDirectAudio: UInt8 = 27
    static let directAudioKeyByteCount = 32
    static let chunkFlagLast: UInt8 = 1
    static let clipChunkHeaderByteCount = 2
    static let clipFlagLast: UInt8 = 1
    static let clipFlagConcealed: UInt8 = 2
    static let clipChunkByteCount = 32000
    static let callRecordHeaderByteCount = 13
    static let headerByteCount = 3
    static let helloByteCount = 5

    /// The message that presents a run's token, which the agent requires before anything else.
    public static func token(_ token: String) -> Data {
        encode(type: typeToken, body: Data(token.utf8))
    }

    /// The message that moves the call in progress to the phone's own earpiece and microphone, or back to the Mac.
    public static func moveCall(toMac: Bool) -> Data {
        encode(type: typeMoveCall, body: Data([toMac ? 1 : 0]))
    }

    /// The message that stops the phone's own ring for the call that rings now.
    public static func silenceRinger() -> Data {
        encode(type: typeSilenceRinger, body: Data())
    }

    /// The keys of a telephone's keypad, in the order they are laid out, three to a row.
    public static let keypadKeys = "123456789*0#"

    /// The message that presses a key of the phone's keypad during a call, or nil for a character that is no such key.
    public static func pressKey(_ key: Character) -> Data? {
        guard keypadKeys.contains(key), let keyByte = key.asciiValue else { return nil }
        return encode(type: typePressKey, body: Data([keyByte]))
    }

    /// The message that asks something of one of the phone's calls.
    public static func callRequest(_ callRequest: CallRequest) -> Data {
        encode(type: typeCallRequest, body: Data([callRequest.rawValue]))
    }

    /// The messages that carry a clip to the agent: chunks of flags, a kind and bytes, the last of them flagged so.
    public static func clipChunks(_ clip: Clip) -> [Data] {
        var chunks = [Data]()
        var offset = 0
        repeat {
            let byteCount = min(clipChunkByteCount, clip.bytes.count - offset)
            let last = offset + byteCount == clip.bytes.count
            var body = Data([(last ? clipFlagLast : 0) | (clip.concealed ? clipFlagConcealed : 0), clip.kind.rawValue])
            body.append(clip.bytes.subdata(in: clip.bytes.startIndex + offset..<clip.bytes.startIndex + offset + byteCount))
            chunks.append(encode(type: typeClipChunk, body: body))
            offset += byteCount
        } while offset < clip.bytes.count
        return chunks
    }

    /// Tells the agent whether copies cross. It sends none, and takes none, until told so on each connection.
    public static func shareClipboard(_ shared: Bool) -> Data {
        encode(type: typeShareClipboard, body: Data([shared ? 1 : 0]))
    }

    /// The message that asks something of one of the phone's notifications, a line of JSON that
    /// docs/maxwell/designs/notifications.mdx describes. A request always fits in one message.
    public static func notificationRequest(_ json: Data) -> Data {
        encode(type: typeNotificationRequest, body: json)
    }

    /// The message that says the Mac is still there, which the agent expects every few seconds.
    public static func alive() -> Data {
        encode(type: typeAlive, body: Data())
    }

    public static func uplinkFrame(_ frame: Data) -> Data {
        encode(type: typeUplinkFrame, body: frame)
    }

    /// Asks the agent to answer the call that rings.
    public static func answer() -> Data {
        encode(type: typeAnswer, body: Data())
    }

    /// Asks the agent to end the active call, or to decline the one that rings.
    public static func endCall() -> Data {
        encode(type: typeEndCall, body: Data())
    }

    /// Asks the agent for the phone's contacts, which it answers with one message for each number.
    public static func listContacts() -> Data {
        encode(type: typeListContacts, body: Data())
    }

    /// Asks the agent for the phone's recent calls, which it answers with one message for each call.
    public static func listCalls() -> Data {
        encode(type: typeListCalls, body: Data())
    }

    /// Asks the agent to call a number.
    public static func dial(_ number: String) -> Data {
        encode(type: typeDial, body: Data(number.utf8))
    }

    static func encode(type: UInt8, body: Data) -> Data {
        var message = Data([type, UInt8(body.count >> 8), UInt8(body.count & 0xff)])
        message.append(body)
        return message
    }

    /// Parser turns the bytes that arrive from the agent, in pieces of any size, into messages.
    public struct Parser {
        private var receivedBytes = [UInt8]()

        public init() {}

        /// Takes the next bytes and returns every message they complete. Unknown types are skipped.
        public mutating func append(_ data: Data) -> [Message] {
            receivedBytes.append(contentsOf: data)
            var messages = [Message]()
            while receivedBytes.count >= Wire.headerByteCount {
                let bodyByteCount = Int(receivedBytes[1]) << 8 | Int(receivedBytes[2])
                let messageByteCount = Wire.headerByteCount + bodyByteCount
                guard receivedBytes.count >= messageByteCount else { break }
                let type = receivedBytes[0]
                let body = Array(receivedBytes[Wire.headerByteCount..<messageByteCount])
                receivedBytes.removeFirst(messageByteCount)
                switch type {
                case Wire.typeHello where body.count >= Wire.helloByteCount:
                    let sampleRate = body[1...4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    messages.append(.hello(protocolVersion: body[0], sampleRate: sampleRate))
                case Wire.typeCallStarted:
                    messages.append(.callStarted)
                case Wire.typeCallEnded:
                    messages.append(.callEnded)
                case Wire.typeDownlinkFrame:
                    messages.append(.downlinkFrame(Data(body)))
                case Wire.typeCallState:
                    if let stateByte = body.first, let callState = CallState(rawValue: stateByte) {
                        let ringingNumber = String(decoding: body.dropFirst(), as: UTF8.self)
                        messages.append(.callState(callState, ringingNumber: ringingNumber))
                    }
                case Wire.typeContact:
                    // A label, the number's length, the number, then the name.
                    if body.count >= 2, body.count >= 2 + Int(body[1]) {
                        let numberEnd = 2 + Int(body[1])
                        messages.append(.contact(Contact(
                            name: String(decoding: body[numberEnd...], as: UTF8.self),
                            number: String(decoding: body[2..<numberEnd], as: UTF8.self),
                            label: Contact.Label(rawValue: body[0]) ?? .other)))
                    }
                case Wire.typeContactsEnd:
                    messages.append(.contactsEnd)
                case Wire.typeCallRecord where body.count >= Wire.callRecordHeaderByteCount:
                    // A kind, when it started in milliseconds, how long it lasted in seconds, then the number.
                    let dateMillis = body[1...8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                    let durationSeconds = body[9...12].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    messages.append(.callRecord(CallRecord(
                        kind: CallRecord.Kind(rawValue: body[0]) ?? .other,
                        date: Date(timeIntervalSince1970: Double(dateMillis) / 1000),
                        durationSeconds: Int(durationSeconds),
                        number: String(decoding: body[Wire.callRecordHeaderByteCount...], as: UTF8.self))))
                case Wire.typeCallRecordsEnd:
                    messages.append(.callRecordsEnd)
                case Wire.typeCalls:
                    messages.append(.calls(PhoneCall.calls(describedBy: String(decoding: body, as: UTF8.self))))
                case Wire.typeClipChunk where body.count >= Wire.clipChunkHeaderByteCount:
                    if let kind = Clip.Kind(rawValue: body[1]) {
                        messages.append(.clipChunk(Clip.Chunk(
                            kind: kind,
                            concealed: body[0] & Wire.clipFlagConcealed != 0,
                            last: body[0] & Wire.clipFlagLast != 0,
                            bytes: Data(body[Wire.clipChunkHeaderByteCount...]))))
                    }
                case Wire.typeNotificationEvent where !body.isEmpty:
                    messages.append(.notificationChunk(last: body[0] & Wire.chunkFlagLast != 0, bytes: Data(body.dropFirst())))
                case Wire.typeDirectAudio where body.count > 2 + Wire.directAudioKeyByteCount:
                    // The port, the key, then the address in text.
                    let port = UInt16(body[0]) << 8 | UInt16(body[1])
                    if port != 0 {
                        messages.append(.directAudio(DirectAudioOffer(
                            port: port,
                            key: Data(body[2..<2 + Wire.directAudioKeyByteCount]),
                            address: String(decoding: body[(2 + Wire.directAudioKeyByteCount)...], as: UTF8.self))))
                    }
                default:
                    break
                }
            }
            return messages
        }
    }
}
