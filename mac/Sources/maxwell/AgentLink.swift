import Foundation
import MaxwellWire
import Network

/// AgentLink is the Mac's connection to the agent on the Pixel, over the socket that adb
/// forwards. It carries Wire's messages both ways for main.
final class AgentLink {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onMessage: (Wire.Message) -> Void
    private let onClose: (String) -> Void
    private var parser = Wire.Parser()
    /// When the agent last sent anything, on the link's queue. The agent sends `alive` every two seconds.
    private(set) var lastReceiveTime = Date()

    init(port: UInt16, queue: DispatchQueue, onMessage: @escaping (Wire.Message) -> Void, onClose: @escaping (String) -> Void) {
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
        send(Wire.token(token))
    }

    func sendAnswer() {
        send(Wire.answer())
    }

    func sendEndCall() {
        send(Wire.endCall())
    }

    func sendListContacts() {
        send(Wire.listContacts())
    }

    func sendDial(_ number: String) {
        send(Wire.dial(number))
    }

    func sendMoveCall(toMac: Bool) {
        send(Wire.moveCall(toMac: toMac))
    }

    func sendListCalls() {
        send(Wire.listCalls())
    }

    func sendSilenceRinger() {
        send(Wire.silenceRinger())
    }

    func sendPressKey(_ key: Character) {
        if let message = Wire.pressKey(key) {
            send(message)
        }
    }

    func sendCallRequest(_ callRequest: Wire.CallRequest) {
        send(Wire.callRequest(callRequest))
    }

    func sendAlive() {
        send(Wire.alive())
    }

    func sendUplinkFrame(_ frame: Data) {
        send(Wire.uplinkFrame(frame))
    }

    private func send(_ message: Data) {
        connection.send(content: message, completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                self.lastReceiveTime = Date()
                self.parser.append(data).forEach(self.onMessage)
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
}
