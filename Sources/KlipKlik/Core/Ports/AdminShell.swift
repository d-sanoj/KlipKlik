import Foundation

/// Runs a shell command as root behind the standard macOS password prompt.
enum AdminShell {
    enum Result {
        case success
        case cancelled
        case failed(String)
    }

    /// Blocks until the prompt is answered and the command finishes: call it
    /// off the main thread.
    static func run(_ shellScript: String) -> Result {
        // AppleScript string literal: backslashes first, then quotes.
        let escaped = shellScript
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \"\(escaped)\" with administrator privileges"]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .failed(error.localizedDescription)
        }
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return .success }
        let message = String(data: data, encoding: .utf8) ?? ""
        // -128 is "User canceled."
        if message.contains("-128") { return .cancelled }
        return .failed(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
