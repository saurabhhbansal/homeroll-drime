#if canImport(Network)
import Foundation
import Network

/// Waits on 127.0.0.1 for the page Drime (or Cloudflare) sends the browser to after the sign-in (Drime refuses app addresses such as
/// `fotos://` there, because any app could claim them). Bound to the loopback address only: nothing outside this
/// iPhone can reach it, and iOS asks for no local-network permission. Open only during a sign-in.
final class OAuthLoopback: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fotos.signin")
    private let found: @Sendable (OAuthCallback) -> Void
    // only on `queue`
    private var gate: OAuthGate
    private var listener: NWListener?
    private var ready = false
    private var port: UInt16 = 0

    init(state: String, found: @escaping @Sendable (OAuthCallback) -> Void) {
        gate = OAuthGate(state: state)
        self.found = found
    }

    var isOpen: Bool { queue.sync { ready } }

    /// Starts on a random free port, or on the first free one of `ports`, and returns it.
    func open(ports: [UInt16]? = nil) async throws -> UInt16 {
        var last: Error = URLError(.cannotConnectToHost)
        for p in ports ?? (0..<12).map({ _ in UInt16.random(in: 49_152...65_000) }) {
            do { try await listen(p, again: false); return p } catch { last = error }
        }
        throw last
    }

    /// After iOS suspended the app: on the same port, because the page already knows it.
    func reopen() async throws {
        let p = queue.sync { port }
        guard p != 0, !isOpen else { return }
        // Just closed, the system may hold the port for a moment ("Address already in use")
        for _ in 0..<20 {
            do { return try await listen(p, again: true) } catch NWError.posix(.EADDRINUSE) { try await Task.sleep(for: .milliseconds(100)) }
        }
        try await listen(p, again: true)
    }

    /// No new connections. An answer that is on its way still gets through.
    func close() {
        queue.async { self.shut() }
    }

    private func shut() {
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil; ready = false
    }

    private func listen(_ number: UInt16, again: Bool) async throws {
        guard let port = NWEndpoint.Port(rawValue: number) else { throw URLError(.badURL) }
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        p.allowLocalEndpointReuse = again   // only for our own port, whose old connections may linger
        let l = try NWListener(using: p)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                self.shut()
                self.listener = l
                self.port = number
                var waiting: CheckedContinuation<Void, Error>? = c
                l.newConnectionHandler = { conn in self.serve(conn) }
                l.stateUpdateHandler = { [weak l] s in
                    switch s {
                    case .ready:
                        self.ready = true
                        waiting?.resume(); waiting = nil
                    case .failed(let e), .waiting(let e):
                        if self.listener === l { self.shut() } else { l?.cancel() }
                        waiting?.resume(throwing: e); waiting = nil
                    case .cancelled:
                        waiting?.resume(throwing: CancellationError()); waiting = nil
                    default: break
                    }
                }
                l.start(queue: self.queue)
            }
        }
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { c.cancel() }   // a connection that says nothing
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ before: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, done, error in
            let all = before + (data ?? Data())
            switch OAuthGate.head(all) {
            case .incomplete:
                if done || error != nil { c.cancel() } else { self.read(c, all) }
            case .invalid: c.cancel()
            case .request(let method, let target):
                let (reply, result) = self.gate.receive(method: method, target: target)
                c.send(content: reply, contentContext: .finalMessage, isComplete: true,
                       completion: .contentProcessed { _ in c.cancel() })
                if let result { self.found(result) }
            }
        }
    }
}
#endif
