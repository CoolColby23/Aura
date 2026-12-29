import Darwin
import Foundation

@testable import Aura

/// A stand-in for Discord's local socket that answers the way a test asks it to.
final class FakeDiscord: @unchecked Sendable {
    enum Answer { case accept, refuse(String), silence }

    let path: String
    private let lock = NSLock()
    private let listener: Int32
    private var clients: [Int32] = []
    private var received: [[String: Any]] = []
    private var answer: Answer
    private let handshake: Answer
    private let splitsFrames: Bool
    private var acceptedCount = 0
    private var pongCount = 0

    var activities: [[String: Any]] { lock.withLock { received } }
    var connections: Int { lock.withLock { acceptedCount } }
    var pongs: Int { lock.withLock { pongCount } }

    init(directory: URL, slot: Int = 0, handshake: Answer = .accept, answer: Answer = .accept, splitsFrames: Bool = false) throws {
        path = directory.appendingPathComponent("discord-ipc-\(slot)").path
        self.handshake = handshake
        self.answer = answer
        self.splitsFrames = splitsFrames
        listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        withUnsafeMutablePointer(to: &address.sun_path.0) { target in path.withCString { _ = strncpy(target, $0, capacity) } }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(listener, 4) == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        let listening = listener
        Thread.detachNewThread { [weak self] in
            while case let client = Darwin.accept(listening, nil, nil), client >= 0 {
                guard let self else {
                    Darwin.close(client)
                    return
                }
                self.lock.withLock {
                    self.clients.append(client)
                    self.acceptedCount += 1
                }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    func respond(_ answer: Answer) { lock.withLock { self.answer = answer } }

    func stop() {
        Darwin.unlink(path)
        Darwin.shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        lock.withLock { clients.forEach { Darwin.shutdown($0, SHUT_RDWR) } }
    }

    /// An event nobody asked for, padded to at least this size.
    func sendFiller(bytes: Int) -> Bool {
        guard let client = lock.withLock({ clients.last }) else { return false }
        return send(client, DiscordFrame.message, ["evt": "NOTHING", "data": String(repeating: "x", count: bytes)])
    }

    func ping() {
        guard let client = lock.withLock({ clients.last }) else { return }
        _ = send(client, DiscordFrame.ping, ["n": 1])
    }

    private func serve(_ client: Int32) {
        var noSignal: Int32 = 1
        _ = Darwin.setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data(), chunk = [UInt8](repeating: 0, count: 4_096)
        while case let count = Darwin.recv(client, &chunk, chunk.count, 0), count > 0 {
            buffer.append(contentsOf: chunk[..<count])
            while let frame = try? DiscordFrame.next(from: &buffer) { handle(frame, from: client) }
        }
        lock.withLock { clients.removeAll { $0 == client } }
        Darwin.close(client)
    }

    private func handle(_ frame: DiscordFrame, from client: Int32) {
        switch frame.opcode {
        case DiscordFrame.handshake:
            switch handshake {
            case .accept: _ = send(client, DiscordFrame.message, ["cmd": "DISPATCH", "evt": "READY", "data": ["v": 1]])
            case .refuse(let message): _ = send(client, DiscordFrame.close, ["code": 4_000, "message": message])
            case .silence: break
            }
        case DiscordFrame.pong: lock.withLock { pongCount += 1 }
        case DiscordFrame.message:
            let json = frame.json, nonce = json["nonce"] as? String ?? ""
            let answer = lock.withLock { () -> Answer in
                received.append((json["args"] as? [String: Any])?["activity"] as? [String: Any] ?? [:])
                return self.answer
            }
            switch answer {
            case .accept: _ = send(client, DiscordFrame.message, ["cmd": "SET_ACTIVITY", "evt": NSNull(), "nonce": nonce])
            case .refuse(let message):
                _ = send(client, DiscordFrame.message, ["cmd": "SET_ACTIVITY", "evt": "ERROR", "nonce": nonce, "data": ["code": 4_000, "message": message]])
            case .silence: break
            }
        default: break
        }
    }

    private func send(_ client: Int32, _ opcode: UInt32, _ payload: [String: Any]) -> Bool {
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return false }
        let frame = DiscordFrame(opcode: opcode, body: body).encoded
        // Sockets may deliver a frame in pieces; the reader must put it together.
        let pieces = splitsFrames ? [frame.prefix(5), frame.dropFirst(5).prefix(9), frame.dropFirst(14)].map { Data($0) } : [frame]
        for piece in pieces {
            guard piece.withUnsafeBytes({ Darwin.send(client, $0.baseAddress, piece.count, 0) }) == piece.count else { return false }
            if splitsFrames { usleep(20_000) }
        }
        return true
    }
}
