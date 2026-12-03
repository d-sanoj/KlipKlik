import AppKit
import Darwin

/// What keeps a listening process alive besides the process itself.
///
/// Killing a supervised process is not stopping it: launchd restarts a
/// `KeepAlive` job (every `brew services start` is one) the moment it exits,
/// and an app like Ollama.app respawns the server it runs. So each kind is
/// stopped through whatever is in charge of it.
enum Supervisor: Hashable {
    /// A `brew services` job: stopped with `brew services stop`.
    case homebrew(service: String, label: String)
    /// Any other launchd job of the user's: stopped with `launchctl bootout`.
    case launchd(label: String)
    /// Part of macOS. It can be signalled, but macOS starts it again.
    case system(name: String)
    /// An app — the process itself, or the app that started it.
    case app(name: String, pid: Int32)

    /// How the confirmation describes what will happen.
    var plan: String {
        switch self {
        case .homebrew(let service, _):
            return "Homebrew service “\(service)”: stopped with brew services stop, so it also stays off "
                + "after login until you run brew services start \(service)."
        case .launchd(let label):
            return "Background job \(label): unloaded from launchd until your next login."
        case .system(let name):
            return "\(name) is part of macOS and will start again."
        case .app(let name, _):
            return "Quits \(name)."
        }
    }
}

/// Stops one or many ports' processes, each the right way for what runs it,
/// then checks the ports actually stayed free.
enum PortStopper {
    struct Target: Hashable {
        let port: ListeningPort
        let supervisor: Supervisor?
    }

    enum Result: Hashable {
        case stopped
        /// Gone, but something started the port again: the new PID.
        case restarted(Int32)
        case stillRunning
        case notPermitted
        case failed(String)
    }

    struct Outcome: Hashable {
        let target: Target
        let result: Result
    }

    // MARK: Finding the supervisor

    /// Works out what runs each port. Blocking (asks `launchctl` once): call
    /// it off the main thread.
    static func targets(for ports: [ListeningPort]) -> [Target] {
        let needsLaunchd = ports.contains { $0.details.parentPID == 1 }
        let labels = needsLaunchd ? launchdLabels() : [:]
        return ports.map { Target(port: $0, supervisor: supervisor(of: $0, launchdLabels: labels)) }
    }

    static func supervisor(of port: ListeningPort, launchdLabels: [Int32: String]) -> Supervisor? {
        let details = port.details
        if let label = launchdLabels[port.pid] {
            if label.hasPrefix("com.apple.") { return .system(name: details.analysis.framework ?? port.command) }
            if let service = homebrewService(fromLabel: label) { return .homebrew(service: service, label: label) }
            return .launchd(label: label)
        }
        if let bundle = details.bundleIdentifier {
            return bundle.hasPrefix("com.apple.")
                ? .system(name: details.analysis.framework ?? details.appName ?? port.command)
                : .app(name: details.appName ?? port.command, pid: port.pid)
        }
        // Started by an app that is not a terminal or editor: that app
        // will start it again, so it is the one to quit.
        let parent = details.parentPID
        if parent > 1, let app = NSRunningApplication(processIdentifier: parent),
           let bundle = app.bundleIdentifier, !isTerminalOrEditor(bundle) {
            if bundle.hasPrefix("com.apple.") { return .system(name: app.localizedName ?? port.command) }
            return .app(name: app.localizedName ?? port.command, pid: parent)
        }
        return nil
    }

    /// Apps that start servers on the user's behalf and must not be quit
    /// for it: the terminal the server is running in.
    static func isTerminalOrEditor(_ bundle: String) -> Bool {
        let known: Set<String> = [
            "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
            "net.kovidgoyal.kitty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
            "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
            "dev.zed.Zed", "com.sublimetext.4", "com.apple.dt.Xcode", "com.exafunction.windsurf"
        ]
        return known.contains(bundle) || bundle.hasPrefix("com.jetbrains.")
    }

    /// "homebrew.mxcl.ollama" or "sh.brew.ollama" → "ollama".
    static func homebrewService(fromLabel label: String) -> String? {
        for prefix in ["homebrew.mxcl.", "sh.brew."] where label.hasPrefix(prefix) {
            let name = String(label.dropFirst(prefix.count))
            return name.isEmpty ? nil : name
        }
        return nil
    }

    /// PID → label for the user's running launchd jobs, from `launchctl list`.
    static func launchdLabels() -> [Int32: String] {
        guard let output = run("/bin/launchctl", ["list"]).output else { return [:] }
        return parseLaunchctlList(output)
    }

    /// `launchctl list` lines: "PID\tStatus\tLabel", PID "-" when not running.
    static func parseLaunchctlList(_ text: String) -> [Int32: String] {
        var result: [Int32: String] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count >= 3, let pid = Int32(fields[0]), pid > 0 else { continue }
            result[pid] = String(fields[2])
        }
        return result
    }

    // MARK: Stopping

    /// Stops every target off the main thread; `completion` comes back on it.
    static func stop(_ targets: [Target], force: Bool = false, completion: @escaping ([Outcome]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var outcomes: [Outcome] = []
            // A process listening on several ports, or several workers of one
            // service, is stopped once and reported for every port.
            var done: [String: Result] = [:]
            for target in targets {
                let key: String
                switch target.supervisor {
                case .homebrew?, .launchd?, .app?: key = "\(target.supervisor!)"
                case .system?, nil: key = "pid:\(target.port.pid)"
                }
                let result = done[key] ?? perform(target, force: force)
                done[key] = result
                outcomes.append(Outcome(target: target, result: result))
            }

            // Whatever came straight back was restarted by something.
            if outcomes.contains(where: { $0.result == .stopped }) {
                Thread.sleep(forTimeInterval: 1.0)
                let listening = Dictionary(Ports.listeningSockets().map { ($0.port, $0.pid) },
                                           uniquingKeysWith: { first, _ in first })
                outcomes = outcomes.map { outcome in
                    guard outcome.result == .stopped, let pid = listening[outcome.target.port.port] else { return outcome }
                    return Outcome(target: outcome.target, result: .restarted(pid))
                }
            }
            DispatchQueue.main.async { completion(outcomes) }
        }
    }

    private static func perform(_ target: Target, force: Bool) -> Result {
        let pid = target.port.pid
        guard pid > 1, pid != getpid() else { return .failed("That process cannot be stopped from here.") }

        switch target.supervisor {
        case .homebrew(let service, _)?:
            guard let brew = Homebrew.executable?.path else { return signal(pid, force: force) }
            let result = run(brew, ["services", "stop", service])
            guard result.status == 0 else {
                return .failed(result.output?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "brew services stop failed.")
            }
            return waitForExit(pid, seconds: 3)
        case .launchd(let label)?:
            let result = run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
            guard result.status == 0 else { return signal(pid, force: force) }
            return waitForExit(pid, seconds: 3)
        case .app(_, let appPID)?:
            guard !force else { return signal(appPID, force: true) }
            let asked = DispatchQueue.main.sync {
                NSRunningApplication(processIdentifier: appPID)?.terminate() ?? false
            }
            guard asked else { return signal(appPID, force: false) }
            // The port's process exits with its app.
            let result = waitForExit(appPID, seconds: 5)
            return result == .stopped ? waitForExit(pid, seconds: 2) : result
        case .system?, nil:
            return signal(pid, force: force)
        }
    }

    private static func signal(_ pid: Int32, force: Bool) -> Result {
        if kill(pid, force ? SIGKILL : SIGTERM) != 0 {
            return errno == EPERM ? .notPermitted : (errno == ESRCH ? .stopped : .failed(String(cString: strerror(errno))))
        }
        return waitForExit(pid, seconds: force ? 1 : 1.5)
    }

    private static func waitForExit(_ pid: Int32, seconds: Double) -> Result {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            // Signal 0 checks for existence without sending anything.
            if kill(pid, 0) != 0, errno == ESRCH { return .stopped }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < deadline
        return .stillRunning
    }

    /// Force-stops processes of other users behind one password prompt.
    static func stopAsAdministrator(_ pids: [Int32], completion: @escaping (Bool, String?) -> Void) {
        let list = Set(pids).filter { $0 > 1 }.map(String.init).sorted().joined(separator: " ")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = AdminShell.run("/bin/kill -9 \(list)")
            DispatchQueue.main.async {
                switch result {
                case .success: completion(true, nil)
                case .cancelled: completion(false, "No password given.")
                case .failed(let message): completion(false, message)
                }
            }
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) -> (status: Int32, output: String?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, nil) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8))
    }
}
