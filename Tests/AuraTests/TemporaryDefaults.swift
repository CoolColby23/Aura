import Foundation

/// A settings suite stored in the temporary folder. Suites with a plain name leave
/// a file in ~/Library/Preferences on every run, even after their domain is removed.
func temporarySuite(_ name: String) -> String {
    FileManager.default.temporaryDirectory.appendingPathComponent(name).path
}
