import Foundation

/// Runs AppleScript on one dedicated thread. `NSAppleScript` is not safe to share
/// between threads, and compiling the same source every second was Aura's largest
/// steady CPU cost, so repeated scripts stay compiled here.
final class AppleScriptRunner: @unchecked Sendable {
    struct Output: Sendable, Equatable {
        var string: String?
        var data: Data?
        /// The Apple event error, or `nil` when the script finished.
        var errorNumber: Int?
    }

    static let shared = AppleScriptRunner()

    private let condition = NSCondition()
    private var jobs: [@Sendable (AppleScriptRunner) -> Void] = []
    private var isRunning = false
    // Only touched on the runner thread.
    private var compiled: [String: NSAppleScript] = [:]

    /// - Parameter keepsCompiled: Use for a fixed source that runs repeatedly.
    ///   One-off sources, such as those naming a track, must not fill the cache.
    func run(_ source: String, keepsCompiled: Bool = false) async -> Output {
        await withCheckedContinuation { continuation in
            enqueue { continuation.resume(returning: $0.execute(source, keepsCompiled: keepsCompiled)) }
        }
    }

    private func enqueue(_ job: @escaping @Sendable (AppleScriptRunner) -> Void) {
        condition.lock()
        defer { condition.unlock() }
        jobs.append(job)
        if !isRunning {
            isRunning = true
            let thread = Thread { [weak self] in self?.work() }
            thread.name = "fm.aura.applescript"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 1 << 20
            thread.start()
        }
        condition.signal()
    }

    private func work() {
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            autoreleasepool { job(self) }
        }
    }

    private func execute(_ source: String, keepsCompiled: Bool) -> Output {
        // Apple events wait two minutes by default. One hung player must not hold
        // up every other script on this thread for that long.
        let bounded = "with timeout of 4 seconds\n\(source)\nend timeout"
        guard let script = compiled[source] ?? NSAppleScript(source: bounded) else { return Output(errorNumber: -1) }
        if keepsCompiled { compiled[source] = script }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            return Output(errorNumber: (error[NSAppleScript.errorNumber] as? Int) ?? -1)
        }
        // Repeated scripts return text; one-off scripts may return an image.
        return Output(string: result.stringValue, data: keepsCompiled ? nil : result.data)
    }
}

/// What an Apple event failure says about the player.
enum PlayerScriptFailure: Equatable, Sendable {
    /// The person has not allowed Aura to control the player.
    case permission
    /// The player is running but has nothing loaded, or is quitting.
    case nothingPlaying
    /// Busy, launching, or timed out. Usually clears on its own.
    case temporary

    init(errorNumber: Int) {
        self =
            switch errorNumber {
            case -1743, -1744: .permission
            case -600, -609, -1728: .nothingPlaying
            default: .temporary
            }
    }
}
