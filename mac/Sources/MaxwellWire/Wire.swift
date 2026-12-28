import Foundation

/// Wire is the Mac's side of the byte format it shares with the agent on the Pixel: messages
/// of a one-byte type, a two-byte big-endian length and a body. It is apart from the socket so
/// that tests can check it byte for byte against the agent's Wire.java. The design page
/// docs/maxwell/designs/calls.mdx lists the messages.
public enum Wire {
    public enum Message: Equatable {
        case hello(protocolVersion: UInt8, sampleRate: UInt32)
        case callStarted
        case callEnded
        case downlinkFrame(Data)
    }

    public static let protocolVersion: UInt8 = 1
    static let typeHello: UInt8 = 1
    static let typeCallStarted: UInt8 = 2
    static let typeCallEnded: UInt8 = 3
    static let typeDownlinkFrame: UInt8 = 4
    static let typeUplinkFrame: UInt8 = 5
    static let typeToken: UInt8 = 6
    static let headerByteCount = 3
    static let helloByteCount = 5

    /// The message that presents a run's token, which the agent requires before anything else.
    public static func token(_ token: String) -> Data {
        encode(type: typeToken, body: Data(token.utf8))
    }

    public static func uplinkFrame(_ frame: Data) -> Data {
        encode(type: typeUplinkFrame, body: frame)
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
                default:
                    break
                }
            }
            return messages
        }
    }
}
