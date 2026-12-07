import Foundation
import Network
import Darwin

// Minimal state for compiling the production Server without its menu UI.
@MainActor
final class Session {
    let code = "4567"
    var port: UInt16 = 8787
    var peer: String?
    private var authentication = AuthenticationLimiter()
    private let ownership = PeerOwnership()

    func authorize(_ candidate: String) -> Bool {
        authentication.authorize(candidate, expected: code)
    }

    func claimPeer(id: UUID, name: String, onDisplaced: @escaping @MainActor () -> Void) {
        ownership.claim(id: id, onDisplaced: onDisplaced)
        peer = name
    }

    func releasePeer(id: UUID) {
        if ownership.release(id: id) { peer = nil }
    }

    func isActivePeer(id: UUID) -> Bool { ownership.contains(id: id) }
}

@main
struct LocalSocketCheck {
    @MainActor
    static func main() async throws {
        let watchdog = Task {
            try await Task.sleep(for: .seconds(45))
            fatalError("Local socket check timed out")
        }
        defer { watchdog.cancel() }
        let session = Session()
        let server = Server(session: session) { _ in }
        let port = try await server.start()
        precondition(port == 8787 && session.port == port, "First port must be preferred")
        var occupied = [server]
        for expected in UInt16(8788)...UInt16(8790) {
            let fallbackSession = Session()
            let fallback = Server(session: fallbackSession) { _ in }
            let selected = try await fallback.start()
            precondition(selected == expected && fallbackSession.port == selected, "Fallback ports must be tried in order")
            occupied.append(fallback)
        }
        let blockedSession = Session()
        let blocked = Server(session: blockedSession) { _ in }
        var mainActorRan = false
        Task { @MainActor in mainActorRan = true }
        do {
            _ = try await blocked.start()
            fatalError("Listener unexpectedly started with all ports occupied")
        } catch let error as NWError {
            switch error {
            case .posix(.EADDRINUSE), .posix(.ETIMEDOUT): break
            default: fatalError("Unexpected listener startup error: \(error)")
            }
        }
        precondition(mainActorRan, "Port readiness blocked the main actor")
        precondition(blockedSession.port == 8787, "Failed startup changed the published port")
        withExtendedLifetime(occupied) {}
        print("Listener readiness checks passed: preferred port, ordered fallbacks, main actor progress, exhausted port error")
        let discovery = Discovery()
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let resolved: (URL?, NWInterface?) = await withCheckedContinuation { continuation in
            discovery.resolve(endpoint) { url, interface in continuation.resume(returning: (url, interface)) }
        }
        guard let url = resolved.0 else { fatalError("Local endpoint not resolved") }
        let socket = LocalSocket(url: url, interface: resolved.1)
        try await socket.send(JSONEncoder().encode(Command.auth(code: session.code)))
        guard case .status = try JSONDecoder().decode(Reply.self, from: await socket.receive()) else {
            fatalError("Authentication failed")
        }
        try await socket.send(JSONEncoder().encode(Command.auth(code: session.code)))
        guard case .status = try JSONDecoder().decode(Reply.self, from: await socket.receive()) else {
            fatalError("Reauthentication failed")
        }
        let pendingReceive = Task { try await socket.receive() }
        // Production server pings every three seconds and expires after six without pong.
        try await Task.sleep(for: .seconds(7))
        precondition(session.peer != nil, "Automatic pong failed")
        try await socket.send(JSONEncoder().encode(Command.move(dx: 100, dy: -50)))
        pendingReceive.cancel()
        do { _ = try await pendingReceive.value; fatalError("Cancelled receive succeeded") }
        catch { }
        socket.cancel()

        let rejected = LocalSocket(url: url)
        try await rejected.send(JSONEncoder().encode(Command.auth(code: "9999")))
        guard case .bye(let reason) = try JSONDecoder().decode(Reply.self, from: await rejected.receive()), reason == "badauth" else {
            fatalError("Bad code not rejected")
        }
        rejected.cancel()
        withExtendedLifetime(server) {}
        print("Local socket checks passed: scoped endpoint resolution, live production WebSocket auth and reauth, automatic heartbeat pong, send, receive cancellation, bad-code reply")
    }
}
