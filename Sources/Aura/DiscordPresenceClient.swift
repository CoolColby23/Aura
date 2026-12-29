import Darwin
import Foundation

enum DiscordError: LocalizedError, Equatable {
    case missingApplicationID, unavailable, connectFailed, writeFailed, notResponding
    /// Discord answered, and the answer was no.
    case rejected(String)
    var errorDescription: String? {
        switch self {
        case .missingApplicationID: "Enter a Discord application ID."
        case .unavailable: "Discord Desktop is not running."
        case .connectFailed: "Could not connect to Discord."
        case .writeFailed: "Discord disconnected while updating presence."
        case .notResponding: "Discord isn’t answering. Aura will keep trying."
        case .rejected(let message): "Discord refused the update: \(message)"
        }
    }
}

/// Discord's local protocol: an opcode and a length, both little-endian, then JSON.
struct DiscordFrame {
    static let handshake: UInt32 = 0, message: UInt32 = 1, close: UInt32 = 2, ping: UInt32 = 3, pong: UInt32 = 4
    /// Far more than Discord ever sends. A larger length means the stream is garbage.
    static let maximumLength = 1 << 20

    let opcode: UInt32
    let body: Data
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }

    var encoded: Data {
        var frame = Data()
        for value in [opcode, UInt32(body.count)] { withUnsafeBytes(of: value.littleEndian) { frame.append(contentsOf: $0) } }
        return frame + body
    }

    /// Takes the first whole frame off the buffer. Frames can arrive in pieces, or
    /// several at once.
    static func next(from buffer: inout Data) throws -> DiscordFrame? {
        guard buffer.count >= 8 else { return nil }
        func number(at offset: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 | UInt32(buffer[buffer.startIndex + offset + $1]) << (8 * UInt32($1)) }
        }
        let length = Int(number(at: 4))
        guard length <= maximumLength else { throw DiscordError.connectFailed }
        guard buffer.count >= 8 + length else { return nil }
        let frame = DiscordFrame(opcode: number(at: 0), body: Data(buffer.dropFirst(8).prefix(length)))
        buffer = Data(buffer.dropFirst(8 + length))
        return frame
    }
}

actor DiscordPresenceClient: PresencePublishing {
    private struct Update {
        let presence: DiscordPresence
        let nonce: String
        let sentAt: Date
    }

    private var applicationID: String
    private var socketFD: Int32 = -1
    private var received = Data()
    private var isReady = false
    /// What Discord confirmed it is showing.
    private var accepted: DiscordPresence?
    /// Sent, but not answered yet.
    private var unanswered: Update?
    private var refused: (update: Update, error: DiscordError)?
    /// A Discord that connects but will not talk is left alone for a while.
    private var pause: (until: Date, error: DiscordError)?
    private(set) var socketPath: String?
    private let runtimeRoots: [String]?
    private let answerTimeout: TimeInterval
    static let retryInterval: TimeInterval = 30
    static let handshakePause: TimeInterval = 15
    // Waiting for a socket blocks, so it must not happen on the shared thread pool.
    private let queue = DispatchSerialQueue(label: "fm.aura.Aura.discord")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(
        applicationID: String = ReleaseConfiguration.discordApplicationID,
        runtimeRoots: [String]? = nil, answerTimeout: TimeInterval = 1.5
    ) {
        self.applicationID = applicationID.isEmpty ? ReleaseConfiguration.discordApplicationID : applicationID
        self.runtimeRoots = runtimeRoots
        self.answerTimeout = answerTimeout
    }
    deinit { if socketFD >= 0 { Darwin.close(socketFD) } }

    /// Returns once Discord has accepted the update.
    func publish(_ presence: DiscordPresence) async throws {
        try connectIfNeeded()
        if let unanswered {
            if !Self.shouldPublish(presence, after: unanswered.presence) {
                guard Date().timeIntervalSince(unanswered.sentAt) >= Self.retryInterval else { throw DiscordError.notResponding }
                closeSocket()
                try connectIfNeeded()
            }
        } else if let refused, !Self.shouldPublish(presence, after: refused.update.presence) {
            // Asking again with every reading would not change the answer.
            guard Date().timeIntervalSince(refused.update.sentAt) >= Self.retryInterval else { throw refused.error }
        } else if refused == nil, let accepted, !Self.shouldPublish(presence, after: accepted) {
            return
        }
        let update = Update(presence: presence, nonce: UUID().uuidString, sentAt: Date())
        refused = nil
        unanswered = update
        try send(activity: Self.activityPayload(for: presence), nonce: update.nonce)
        try readAnswers(until: { $0.unanswered == nil })
        if let refused { throw refused.error }
        guard unanswered == nil else { throw DiscordError.notResponding }
    }

    /// Discord advances its progress bar locally. Small timestamp differences
    /// between polls should not create another RPC update; seeks still do.
    nonisolated static func shouldPublish(_ presence: DiscordPresence, after previous: DiscordPresence) -> Bool {
        var currentPayload = activityPayload(for: presence)
        var previousPayload = activityPayload(for: previous)
        currentPayload.removeValue(forKey: "timestamps")
        previousPayload.removeValue(forKey: "timestamps")
        guard NSDictionary(dictionary: currentPayload).isEqual(to: previousPayload) else { return true }
        func equivalent(_ lhs: Date?, _ rhs: Date?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): true
            case let (lhs?, rhs?): abs(lhs.timeIntervalSince(rhs)) < 2
            default: false
            }
        }
        return !equivalent(presence.startedAt, previous.startedAt) || !equivalent(presence.endsAt, previous.endsAt)
    }

    nonisolated static func activityPayload(for presence: DiscordPresence) -> [String: Any] {
        let largeImage =
            switch presence.largeImage {
            case .artwork:
                DiscordMediaURL.externalImage(
                    presence.artworkURL,
                    fallback: ReleaseConfiguration.discordApplicationIconURL
                )
            case .playbackPlatform:
                presence.platform.discordSmallImageURL
            case .aura:
                ReleaseConfiguration.discordApplicationIconURL
            }
        let details = bounded(presence.title, fallback: "Listening on \(presence.platform.rawValue)")
        let state = bounded(presence.state, fallback: presence.platform.rawValue)
        var assets = ["large_image": largeImage]
        let largeText = presence.largeImageText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !largeText.isEmpty { assets["large_text"] = bounded(largeText, fallback: presence.platform.rawValue) }
        switch presence.smallImage {
        case .aura:
            assets["small_image"] = ReleaseConfiguration.discordApplicationIconURL
            assets["small_text"] = bounded(presence.smallImageText, fallback: "Shared with Aura")
        case .playbackPlatform:
            assets["small_image"] = presence.platform.discordSmallImageURL
            assets["small_text"] = bounded(presence.smallImageText, fallback: "Playing on \(presence.platform.rawValue)")
        case .none: break
        }
        var activity: [String: Any] = [
            "type": presence.activityType.payloadValue,
            "name": bounded(presence.activityName, fallback: "Aura"),
            "details": details, "state": state,
            "assets": assets,
        ]
        var timestamps: [String: Int] = [:]
        if let startedAt = presence.startedAt {
            timestamps["start"] = Int(startedAt.timeIntervalSince1970 * 1_000)
        }
        if let endsAt = presence.endsAt {
            if let startedAt = presence.startedAt {
                if endsAt > startedAt { timestamps["end"] = Int(endsAt.timeIntervalSince1970 * 1_000) }
            } else {
                timestamps["end"] = Int(endsAt.timeIntervalSince1970 * 1_000)
            }
        }
        if !timestamps.isEmpty {
            activity["timestamps"] = timestamps
        }
        if let url = presence.appleMusicURL {
            let label = presence.buttonLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            activity["buttons"] = [
                ["label": String((label.isEmpty ? "Listen on \(presence.platform.rawValue)" : label).prefix(32)), "url": url.absoluteString]
            ]
        }
        return activity
    }

    nonisolated private static func bounded(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((trimmed.isEmpty ? fallback : trimmed).prefix(128))
    }

    func clear() async {
        // Nothing is showing unless this connection published something, so idle
        // checks have no reason to write to Discord.
        guard socketFD >= 0, accepted != nil || unanswered != nil else { return }
        accepted = nil
        unanswered = nil
        refused = nil
        try? send(activity: NSNull(), nonce: UUID().uuidString)
    }

    func disconnect() {
        closeSocket()
        pause = nil
    }

    private func closeSocket() {
        if socketFD >= 0 { Darwin.close(socketFD) }
        socketFD = -1
        socketPath = nil
        isReady = false
        received = Data()
        accepted = nil
        unanswered = nil
        refused = nil
    }

    func setApplicationID(_ value: String) {
        applicationID = value.isEmpty ? ReleaseConfiguration.discordApplicationID : value
        disconnect()
    }

    /// A socket file can survive after Discord exits. Only report availability
    /// after Discord answers the handshake. Preserve healthy connections so
    /// idle checks do not clear the last published activity.
    func probeAvailability() async -> Bool {
        (try? connectIfNeeded()) != nil
    }

    private func connectIfNeeded() throws {
        if socketFD >= 0 {
            // Unread answers pile up until Discord drops the connection.
            if (try? readAvailable()) != nil { return }
            closeSocket()
        }
        guard !applicationID.isEmpty else { throw DiscordError.missingApplicationID }
        if let pause {
            guard Date() >= pause.until else { throw pause.error }
            self.pause = nil
        }
        var failure = DiscordError.unavailable
        for path in candidatePaths() where FileManager.default.fileExists(atPath: path) {
            // Stale socket files are common after Discord exits. Try every slot.
            guard let fd = Self.open(path) else { continue }
            socketFD = fd
            socketPath = path
            do {
                try send(DiscordFrame.handshake, ["v": 1, "client_id": applicationID])
                try readAnswers(until: { $0.isReady })
                guard isReady else { throw DiscordError.notResponding }
                return
            } catch {
                closeSocket()
                if let error = error as? DiscordError, failure == .unavailable, error != .writeFailed { failure = error }
            }
        }
        if failure != .unavailable { pause = (Date().addingTimeInterval(Self.handshakePause), failure) }
        throw failure
    }

    private static func open(_ path: String) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathCapacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8CString.count <= pathCapacity else { return nil }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSignal: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var sendTimeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        withUnsafeMutablePointer(to: &address.sun_path.0) { destination in
            path.withCString { source in _ = Darwin.strncpy(destination, source, pathCapacity) }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func readAnswers(until isDone: (isolated DiscordPresenceClient) -> Bool) throws {
        let deadline = Date().addingTimeInterval(answerTimeout)
        while true {
            try readAvailable()
            let remaining = deadline.timeIntervalSinceNow
            guard !isDone(self), remaining > 0 else { return }
            var descriptor = pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0)
            _ = Darwin.poll(&descriptor, 1, Int32((remaining * 1_000).rounded(.up)))
        }
    }

    /// Handles everything Discord has sent so far without waiting for more.
    private func readAvailable() throws {
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = Darwin.recv(socketFD, &chunk, chunk.count, MSG_DONTWAIT)
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { return }
            guard count > 0 else {
                closeSocket()
                throw DiscordError.writeFailed
            }
            received.append(contentsOf: chunk[..<count])
            do {
                while let frame = try DiscordFrame.next(from: &received) { try handle(frame) }
            } catch {
                closeSocket()
                throw error
            }
        }
    }

    private func handle(_ frame: DiscordFrame) throws {
        switch frame.opcode {
        case DiscordFrame.ping: try write(DiscordFrame(opcode: DiscordFrame.pong, body: frame.body))
        case DiscordFrame.close: throw DiscordError.rejected(Self.message(in: frame.json))
        case DiscordFrame.message:
            let json = frame.json, event = json["evt"] as? String
            if event == "READY" { isReady = true }
            // Answers to a clear, or to an update since replaced, no longer matter.
            guard let update = unanswered, json["nonce"] as? String == update.nonce else { return }
            unanswered = nil
            if event == "ERROR" {
                refused = (update, .rejected(Self.message(in: json["data"] as? [String: Any] ?? [:])))
            } else {
                accepted = update.presence
            }
        default: break
        }
    }

    private static func message(in payload: [String: Any]) -> String {
        let message = (payload["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return message.isEmpty ? "no reason given" : String(message.prefix(200))
    }

    private func send(activity: Any, nonce: String) throws {
        let arguments: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier, "activity": activity]
        try send(DiscordFrame.message, ["cmd": "SET_ACTIVITY", "args": arguments, "nonce": nonce])
    }

    private func send(_ opcode: UInt32, _ payload: [String: Any]) throws {
        try write(DiscordFrame(opcode: opcode, body: try JSONSerialization.data(withJSONObject: payload)))
    }

    private func write(_ frame: DiscordFrame) throws {
        let bytes = frame.encoded
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { Darwin.write(socketFD, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { closeSocket(); throw DiscordError.writeFailed }
            offset += written
        }
    }

    private func candidatePaths() -> [String] {
        let roots: [String]
        if let runtimeRoots {
            roots = runtimeRoots
        } else {
            let environment = ProcessInfo.processInfo.environment
            roots = [environment["XDG_RUNTIME_DIR"], environment["TMPDIR"], environment["TMP"], environment["TEMP"], "/tmp"].compactMap { $0 }
        }
        var seen = Set<String>()
        return roots.filter { seen.insert($0).inserted }.flatMap { root in
            (0...9).map { URL(fileURLWithPath: root).appendingPathComponent("discord-ipc-\($0)").path }
        }
    }
}
