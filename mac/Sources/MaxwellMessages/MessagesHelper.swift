import Foundation

/// MessagesHelper runs the program maxwell-messages, which holds the owner's messages, and speaks its lines of JSON. When
/// the program ends by itself, start runs it again.
@MainActor
public final class MessagesHelper: MessagesClient {
    private let executableURL: URL
    private let directoryURL: URL
    private var process: Process?
    /// Where requests go, or nil while the program doesn't run.
    private var requestHandle: FileHandle?
    private var lastRequestID = 0
    private var waitingRequests = [Int: CheckedContinuation<Data, Error>]()

    public var onEvent: ((MessagesEvent) -> Void)?
    /// Called with each line of the program's log.
    public var onLogLine: ((String) -> Void)?
    /// Called once the program has ended, after the last line of its log.
    public var onEnd: (() -> Void)?

    /// The program keeps the messages in the directory, which it makes.
    public init(executableURL: URL, directoryURL: URL) {
        self.executableURL = executableURL
        self.directoryURL = directoryURL
    }

    public func start() throws {
        // A program that ended must not end Maxwell at the next request.
        signal(SIGPIPE, SIG_IGN)
        let (requests, answers, logLines) = (Pipe(), Pipe(), Pipe())
        let process = Process()
        process.executableURL = executableURL
        process.environment = ProcessInfo.processInfo.environment.merging(["MAXWELL_MESSAGES_DIRECTORY_PATH": directoryURL.path]) { $1 }
        process.standardInput = requests
        process.standardOutput = answers
        process.standardError = logLines
        try process.run()
        self.process = process
        requestHandle = requests.fileHandleForWriting
        let answerBytes = Self.bytes(of: answers.fileHandleForReading)
        let logBytes = Self.bytes(of: logLines.fileHandleForReading)
        let logReading = Task {
            var lineBuffer = LineBuffer()
            for await bytes in logBytes {
                lineBuffer.append(bytes).forEach { onLogLine?(String(decoding: $0, as: UTF8.self)) }
            }
        }
        Task {
            var lineBuffer = LineBuffer()
            for await bytes in answerBytes {
                lineBuffer.append(bytes).forEach(receive)
            }
            // Its last words may say why it ended.
            await logReading.value
            end()
        }
    }

    /// Ends the program, once it has read what was sent. Maxwell's own end does the same.
    public func stop() {
        // A pipe that doesn't close is one that is closed.
        try? requestHandle?.close()
        requestHandle = nil
    }

    public func send(_ kind: String, _ parameters: some Encodable & Sendable) async throws -> Data {
        guard let requestHandle else { throw NoHelperError("Messages isn't running.") }
        lastRequestID += 1
        let id = lastRequestID
        let line = try MessagesLines.request(id: id, kind: kind, parameters: parameters)
        return try await withCheckedThrowingContinuation { continuation in
            waitingRequests[id] = continuation
            do {
                try requestHandle.write(contentsOf: line)
            } catch {
                // The program closed its end of the pipe, as it does when it ends.
                waitingRequests.removeValue(forKey: id)?.resume(throwing: NoHelperError("Messages isn't running."))
            }
        }
    }

    private func receive(_ line: Data) {
        do {
            switch try MessagesLines.answer(line) {
            case .event(let event):
                onEvent?(event)
            case .success(let id):
                waitingRequests.removeValue(forKey: id)?.resume(returning: line)
            case .failure(let id, let error):
                waitingRequests.removeValue(forKey: id)?.resume(throwing: error)
            }
        } catch {
            // The line itself may hold a message, so only what is wrong with it is logged.
            onLogLine?("Could not read a line: \(error)")
        }
    }

    private func end() {
        requestHandle = nil
        process = nil
        let continuations = waitingRequests.values
        waitingRequests = [:]
        continuations.forEach { $0.resume(throwing: NoHelperError("Messages stopped before it answered.")) }
        onEnd?()
    }

    /// What a pipe gives, until its other end closes. A thread waits for it, since a readabilityHandler on Linux, where
    /// the tests run too, at times misses that end.
    private static func bytes(of handle: FileHandle) -> AsyncStream<Data> {
        AsyncStream { continuation in
            Thread.detachNewThread {
                while case let bytes = handle.availableData, !bytes.isEmpty {
                    continuation.yield(bytes)
                }
                continuation.finish()
            }
        }
    }
}

/// LineBuffer cuts what arrives into whole lines.
struct LineBuffer {
    private var unfinishedLine = Data()

    /// Answers the lines that these bytes end.
    mutating func append(_ bytes: Data) -> [Data] {
        unfinishedLine.append(bytes)
        var lines = unfinishedLine.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Data($0) }
        unfinishedLine = lines.removeLast()
        return lines
    }
}

private struct RequestLine<Parameters: Encodable>: Encodable {
    var id: Int
    var kind: String
    var parameters: Parameters
}

/// MessagesLines are the lines that Maxwell and the helper write each other.
enum MessagesLines {
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()

    enum Answer {
        case event(MessagesEvent)
        case success(id: Int)
        case failure(id: Int, MessagesError)
    }

    static func request(id: Int, kind: String, parameters: some Encodable) throws -> Data {
        try JSONEncoder().encode(RequestLine(id: id, kind: kind, parameters: parameters)) + Data("\n".utf8)
    }

    static func answer(_ line: Data) throws -> Answer {
        struct Fields: Decodable {
            var id: Int?
            var error: String?
            var event: MessagesEvent?
        }
        let fields = try decoder.decode(Fields.self, from: line)
        if let event = fields.event {
            return .event(event)
        }
        guard let id = fields.id else { throw MessagesError("a line that is neither an answer nor an event") }
        return fields.error.map { .failure(id: id, MessagesError($0)) } ?? .success(id: id)
    }
}
