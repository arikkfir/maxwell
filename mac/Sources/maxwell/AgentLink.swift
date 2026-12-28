import Foundation
import Network

/// AgentLink is the Mac's side of the protocol with the agent on the Pixel: messages of a
/// one-byte type, a two-byte length and a body, over the socket that adb forwards. The design
/// page docs/maxwell/designs/calls.mdx lists them.
final class AgentLink {
    enum Message {
        case hello(protocolVersion: UInt8, sampleRate: UInt32)
        case callStarted
        case callEnded
        case downlinkFrame(Data)
    }

    static let protocolVersion: UInt8 = 1
    private static let typeHello: UInt8 = 1
    private static let typeCallStarted: UInt8 = 2
    private static let typeCallEnded: UInt8 = 3
    private static let typeDownlinkFrame: UInt8 = 4
    private static let typeUplinkFrame: UInt8 = 5
    private static let typeToken: UInt8 = 6
    private static let headerByteCount = 3

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onMessage: (Message) -> Void
    private let onClose: (String) -> Void
    private var receivedBytes = [UInt8]()

    init(port: UInt16, queue: DispatchQueue, onMessage: @escaping (Message) -> Void, onClose: @escaping (String) -> Void) {
        let parameters = NWParameters.tcp
        if let tcpOptions = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            // Frames are small and timely: waiting to batch them only adds delay.
            tcpOptions.noDelay = true
        }
        self.connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        self.queue = queue
        self.onMessage = onMessage
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error):
                self?.onClose("the connection failed: \(error)")
            case .cancelled:
                self?.onClose("the connection was closed")
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func close() {
        connection.cancel()
    }

    /// Presents this run's token, which the agent requires before anything else.
    func sendToken(_ token: String) {
        send(type: Self.typeToken, body: Data(token.utf8))
    }

    func sendUplinkFrame(_ frame: Data) {
        send(type: Self.typeUplinkFrame, body: frame)
    }

    private func send(type: UInt8, body: Data) {
        var message = Data([type, UInt8(body.count >> 8), UInt8(body.count & 0xff)])
        message.append(body)
        connection.send(content: message, completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                self.receivedBytes.append(contentsOf: data)
                self.parseMessages()
            }
            if let error {
                self.onClose("receiving failed: \(error)")
            } else if isComplete {
                self.onClose("the agent closed the connection")
            } else {
                self.receive()
            }
        }
    }

    private func parseMessages() {
        while receivedBytes.count >= Self.headerByteCount {
            let bodyByteCount = Int(receivedBytes[1]) << 8 | Int(receivedBytes[2])
            let messageByteCount = Self.headerByteCount + bodyByteCount
            guard receivedBytes.count >= messageByteCount else { return }
            let type = receivedBytes[0]
            let body = Array(receivedBytes[Self.headerByteCount..<messageByteCount])
            receivedBytes.removeFirst(messageByteCount)
            switch type {
            case Self.typeHello where body.count >= 5:
                let sampleRate = body[1...4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                onMessage(.hello(protocolVersion: body[0], sampleRate: sampleRate))
            case Self.typeCallStarted:
                onMessage(.callStarted)
            case Self.typeCallEnded:
                onMessage(.callEnded)
            case Self.typeDownlinkFrame:
                onMessage(.downlinkFrame(Data(body)))
            default:
                break
            }
        }
    }
}
