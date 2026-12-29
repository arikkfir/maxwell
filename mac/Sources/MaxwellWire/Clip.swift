import Foundation

/// Clip is one copy that crosses between the phone and the Mac: text as UTF-8, or a picture
/// as the bytes of its file.
public struct Clip: Equatable {
    public enum Kind: UInt8 {
        case text = 0
        case picture = 1
    }

    /// The largest copy that crosses, in bytes. A larger one stays on the device it was made on.
    public static let byteCountLimit = 8 << 20
    /// The largest text that crosses, in bytes: Android's clipboard takes a clip in one message of about a megabyte.
    public static let textByteCountLimit = 256 << 10

    /// Whether the clip is small enough to cross.
    public var crosses: Bool {
        bytes.count <= (kind == .text ? Clip.textByteCountLimit : Clip.byteCountLimit)
    }

    public let kind: Kind
    /// Whether the app it was copied in marked it as a secret, such as a password.
    public let concealed: Bool
    public let bytes: Data

    public init(kind: Kind, concealed: Bool, bytes: Data) {
        self.kind = kind
        self.concealed = concealed
        self.bytes = bytes
    }

    /// Chunk is one message's part of a clip. A clip crosses in chunks so that a call's frames,
    /// which share the connection, fit between them.
    public struct Chunk: Equatable {
        public let kind: Kind
        public let concealed: Bool
        public let last: Bool
        public let bytes: Data

        public init(kind: Kind, concealed: Bool, last: Bool, bytes: Data) {
            self.kind = kind
            self.concealed = concealed
            self.last = last
            self.bytes = bytes
        }
    }

    /// Assembler puts the chunks of the agent's clips together again.
    public struct Assembler {
        private var receivedBytes = Data()
        private var tooLarge = false

        public init() {}

        /// Takes the next chunk and returns the clip it completes. A clip over the limit is dropped whole.
        public mutating func append(_ chunk: Chunk) -> Clip? {
            if !tooLarge {
                receivedBytes.append(chunk.bytes)
            }
            if receivedBytes.count > Clip.byteCountLimit {
                tooLarge = true
                receivedBytes = Data()
            }
            guard chunk.last else { return nil }
            let clip = tooLarge ? nil : Clip(kind: chunk.kind, concealed: chunk.concealed, bytes: receivedBytes)
            receivedBytes = Data()
            tooLarge = false
            return clip
        }
    }
}
