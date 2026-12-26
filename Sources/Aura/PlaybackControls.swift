import AppKit
import Foundation

enum PlaybackControlCommand: String, Sendable, CaseIterable {
    case previous
    case toggle
    case next

    var symbol: String {
        switch self {
        case .previous: "backward.fill"
        case .toggle: "playpause.fill"
        case .next: "forward.fill"
        }
    }
}

enum SystemPlaybackController {
    static func supports(_ platform: PlaybackPlatform?) -> Bool {
        platform == .appleMusic || platform == .spotify
    }

    static func perform(_ command: PlaybackControlCommand, platform: PlaybackPlatform) async -> Bool {
        let action =
            switch command {
            case .previous: "previous track"
            case .toggle: "playpause"
            case .next: "next track"
            }
        return await run(action, platform: platform)
    }

    static func seek(to position: TimeInterval, platform: PlaybackPlatform) async -> Bool {
        // A literal such as 12.5 is always valid AppleScript, whatever the region.
        await run("set player position to \(max(0, position))", platform: platform)
    }

    static func adjustVolume(by amount: Int, platform: PlaybackPlatform) async -> Bool {
        await run("set sound volume to (sound volume + (\(amount)))", platform: platform)
    }

    private static func run(_ action: String, platform: PlaybackPlatform) async -> Bool {
        guard supports(platform) else { return false }
        let application = platform == .spotify ? "Spotify" : "Music"
        return await AppleScriptRunner.shared.run("tell application \"\(application)\" to \(action)").errorNumber == nil
    }
}
