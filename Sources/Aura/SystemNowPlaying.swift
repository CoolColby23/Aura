import Foundation

/// What macOS says is playing right now, in whichever app was used last.
struct SystemNowPlaying: Equatable, Sendable {
    var bundleIdentifier: String
    var title: String?
    var artist: String?
    var album: String?
    var duration: TimeInterval?
    var elapsed: TimeInterval?
    /// When macOS last heard the position, as of the last play, pause, or seek.
    var reportedAt: Date?
    var rate: Double?

    enum Reading: Equatable, Sendable {
        case playing(SystemNowPlaying)
        /// macOS answered, and no app is playing.
        case nothing
        /// macOS did not answer, or not in a way Aura understands.
        case failed
    }

    /// Since macOS 15.4, Now Playing answers only Apple's own programs. Apple's
    /// script runner is one of them, so Aura asks through it. It reads and prints
    /// the fields below and changes nothing.
    static let script = """
        ObjC.import('Foundation');
        function run() {
          $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
          const request = $.NSClassFromString('MRNowPlayingRequest');
          if (!request) return JSON.stringify({ unsupported: true });
          const path = request.localNowPlayingPlayerPath, item = request.localNowPlayingItem;
          if (path.isNil() || path.client.isNil() || item.isNil() || item.nowPlayingInfo.isNil()) return '{}';
          const info = item.nowPlayingInfo;
          const read = (name) => {
            const value = info.objectForKey('kMRMediaRemoteNowPlayingInfo' + name);
            return value.isNil() ? null : value;
          };
          const text = (name) => { const v = read(name); return v ? ObjC.unwrap(v.description) : null; };
          const number = (name) => { const v = read(name); return v ? Number(ObjC.unwrap(v)) : null; };
          const reported = read('Timestamp');
          return JSON.stringify({
            app: ObjC.unwrap(path.client.bundleIdentifier),
            title: text('Title'), artist: text('Artist'), album: text('Album'),
            duration: number('Duration'), elapsed: number('ElapsedTime'), rate: number('PlaybackRate'),
            reportedAt: reported ? reported.timeIntervalSince1970 : null
          });
        }
        """

    static func parse(_ output: Data) -> Reading {
        guard let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
            object["unsupported"] == nil
        else { return .failed }
        guard let app = object["app"] as? String, !app.isEmpty else { return .nothing }
        func number(_ key: String) -> Double? { (object[key] as? NSNumber)?.doubleValue }
        return .playing(
            .init(
                bundleIdentifier: app, title: object["title"] as? String, artist: object["artist"] as? String,
                album: object["album"] as? String, duration: number("duration"), elapsed: number("elapsed"),
                reportedAt: number("reportedAt").map(Date.init(timeIntervalSince1970:)), rate: number("rate")))
    }

    static func read(timeout: TimeInterval = 3) async -> Reading {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-l", "JavaScript", "-e", script]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: .failed)
                    return
                }
                let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                watchdog.cancel()
                continuation.resume(returning: process.terminationStatus == 0 ? parse(data) : .failed)
            }
        }
    }
}
