import Foundation
import Network

final class HTTPListener: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse
    typealias Refusal = @Sendable (HTTPRequest) -> HTTPResponse?

    private let handler: Handler
    private let refusal: Refusal
    private let timeouts: HTTPTimeouts
    private let activity: RequestActivity
    private let lanes: RequestLanes
    private let queue = DispatchQueue(label: "io.github.harsha0912.recall.server")
    private var listener: NWListener?

    init(
        timeouts: HTTPTimeouts = .standard,
        activity: RequestActivity = RequestActivity(),
        lanes: RequestLanes = .shared,
        refusal: @escaping Refusal = { _ in nil },
        handler: @escaping Handler
    ) {
        self.timeouts = timeouts
        self.activity = activity
        self.lanes = lanes
        self.refusal = refusal
        self.handler = handler
    }

    var hasActiveRequests: Bool { activity.isBusy }

    static func parameters(port: UInt16) -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(RecallServer.bindAddress),
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        parameters.acceptLocalOnly = true
        return parameters
    }

    func start(
        port: UInt16,
        onFailure: @escaping @Sendable (ServerStartError) -> Void = { _ in }
    ) async throws -> UInt16 {
        let listener = try NWListener(using: Self.parameters(port: port))
        listener.newConnectionHandler = {
            [handler, refusal, timeouts, activity, lanes] connection in
            HTTPConnection(
                connection: connection,
                timeouts: timeouts,
                activity: activity,
                lanes: lanes,
                refusal: refusal,
                handler: handler
            ).start()
        }
        return try await withCheckedThrowingContinuation { continuation in
            let reply = OnceReply(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    reply.resume(returning: listener.port?.rawValue ?? port)
                case .failed(let error), .waiting(let error):
                    let bound = listener.port?.rawValue ?? port
                    listener.cancel()
                    if !reply.resume(throwing: ServerStartError(port: port, underlying: error)) {
                        onFailure(ServerStartError(port: bound, underlying: error))
                    }
                case .cancelled:
                    reply.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            queue.async {
                self.listener = listener
                listener.start(queue: self.queue)
            }
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
        }
    }
}

public struct ServerStartError: Error, CustomStringConvertible {
    public var port: UInt16
    var underlying: NWError

    public var portInUse: Bool {
        if case .posix(.EADDRINUSE) = underlying { true } else { false }
    }

    public var description: String {
        if portInUse {
            return "Port \(port) on 127.0.0.1 is already in use by another program. "
                + "Quit that program, or pick another port with \"server\": {\"port\": ...} "
                + "in the file that `recall config path` prints, unless that command says it is "
                + "missing."
        }
        return "Could not listen on 127.0.0.1:\(port): \(underlying)"
    }
}

private final class OnceReply: @unchecked Sendable {
    private var continuation: CheckedContinuation<UInt16, Error>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func resume(returning port: UInt16) {
        take()?.resume(returning: port)
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        guard let taken = take() else { return false }
        taken.resume(throwing: error)
        return true
    }

    private func take() -> CheckedContinuation<UInt16, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let taken = continuation
        continuation = nil
        return taken
    }
}
