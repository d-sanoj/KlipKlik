import AppKit
import Darwin

/// A program listening on a TCP port, with everything worth knowing about
/// what it is: the project, the file, how it was started.
struct ListeningPort: Identifiable, Hashable {
    let port: Int
    let pid: Int32
    let command: String
    let user: String
    /// Every address it is bound to on this port: `*`, `127.0.0.1`, `[::1]`.
    let addresses: [String]
    /// Child processes sharing the same socket — Gunicorn or Uvicorn workers,
    /// a Node cluster. Stopping `pid` stops them too.
    let workerPIDs: [Int32]
    var details: ProcessDetails

    var id: String { "\(pid):\(port)" }

    /// Bound to loopback only, so nothing else on the network can reach it.
    var isLocalOnly: Bool { addresses.allSatisfy(Self.isLoopback) }

    static func isLoopback(_ address: String) -> Bool {
        address.hasPrefix("127.") || address == "[::1]" || address == "localhost"
    }

    /// The one line a list shows for it: the project and the file, or
    /// failing those, the framework or the command.
    var summary: String {
        if let container = details.container {
            return "\(container.name) (\(container.image))"
        }
        let entry = details.analysis.entryDisplay
        if let project = details.project {
            return [project.name, details.relativeEntry ?? entry].compactMap { $0 }.joined(separator: " · ")
        }
        return [details.analysis.framework, entry].compactMap { $0 }.first ?? command
    }

    /// Everything the search box matches against.
    var searchText: String {
        [String(port), command, details.project?.name, details.project?.root, details.analysis.framework,
         details.analysis.runtime?.rawValue, details.container?.name, details.container?.image,
         details.commandLine, String(pid)]
            .compactMap { $0 }.joined(separator: " ")
    }
}

/// What is known about one process.
struct ProcessDetails: Hashable {
    struct Ancestor: Hashable {
        let pid: Int32
        let name: String
        /// Set when the ancestor is an app with a window — Terminal, VS Code.
        let appName: String?
    }

    var executable: String?
    var arguments: [String] = []
    var workingDirectory: String?
    var parentPID: Int32 = 0
    var startDate: Date?
    var residentBytes: UInt64?
    var cpuSeconds: Double?
    /// Parent first, up to (not including) launchd.
    var ancestors: [Ancestor] = []
    var appName: String?
    var bundleIdentifier: String?
    var virtualEnvironment: String?
    var environmentName: String?
    var analysis = CommandAnalysis()
    var project: ProjectInfo?
    var container: DockerContainer?
    /// The kernel would not say: another user's process.
    var isRestricted = false

    /// The full command line, quoted where a shell would need it.
    var commandLine: String {
        arguments.map { argument in
            argument.isEmpty || argument.contains(where: { " \"'$\\".contains($0) })
                ? "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
                : argument
        }.joined(separator: " ")
    }

    /// The entry file relative to the project, "src/server.py".
    var relativeEntry: String? {
        guard let entry = analysis.entryPath, let root = project?.root,
              entry.hasPrefix(root + "/")
        else { return nil }
        return String(entry.dropFirst(root.count + 1))
    }

    /// "Visual Studio Code › zsh › npm" — how it came to be running, from
    /// the app it was started in down to its parent.
    var launchChain: String? {
        guard !ancestors.isEmpty else { return nil }
        return ancestors.reversed().map { $0.appName ?? $0.name }.joined(separator: " › ")
    }

    /// The first app up the chain: what the user started it from.
    var launchedFromApp: String? { ancestors.first { $0.appName != nil }?.appName }
}

/// Lists listening ports and stops the processes behind them.
enum Ports {
    struct Socket: Hashable {
        let pid: Int32
        let port: Int
        let address: String
    }

    /// Runs off the main thread; `completion` comes back on it.
    static func list(completion: @escaping ([ListeningPort]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ports = snapshot()
            DispatchQueue.main.async { completion(ports) }
        }
    }

    /// Everything listening right now, with details. Blocking.
    static func snapshot() -> [ListeningPort] {
        let sockets = listeningSockets()
        let pids = Set(sockets.map(\.pid))
        var parents: [Int32: Int32] = [:]
        var bsd: [Int32: ProcessInspector.BSDInfo] = [:]
        for pid in pids {
            if let info = ProcessInspector.bsdInfo(pid) {
                bsd[pid] = info
                parents[pid] = info.parentPID
            }
        }

        let groups = group(sockets, parents: parents)
        let locator = ProjectLocator()
        var detailsByPID: [Int32: ProcessDetails] = [:]
        var ports = groups.map { group -> ListeningPort in
            let details = detailsByPID[group.pid] ?? {
                let made = inspect(group.pid, bsd: bsd[group.pid], locator: locator)
                detailsByPID[group.pid] = made
                return made
            }()
            let info = bsd[group.pid]
            return ListeningPort(
                port: group.port, pid: group.pid,
                command: info?.name ?? details.executable.map { ($0 as NSString).lastPathComponent } ?? "?",
                user: info.map { ProcessInspector.userName($0.uid) } ?? "",
                addresses: group.addresses, workerPIDs: group.workers, details: details
            )
        }

        // Ask Docker only when one of its forwarders is actually listening.
        if ports.contains(where: { DockerPorts.isForwarder(executable: $0.details.executable, command: $0.command) }) {
            let containers = cachedContainers(forPorts: Set(ports.map(\.port)))
            for index in ports.indices {
                guard let container = containers[ports[index].port] else { continue }
                ports[index].details.container = container
                if ports[index].details.analysis.framework == nil {
                    ports[index].details.analysis.framework = "Docker"
                }
                if let directory = container.composeDirectory,
                   let project = locator.locate([directory]) {
                    ports[index].details.project = project
                }
            }
        }
        return ports
    }

    /// `docker ps` costs tens of milliseconds and a trip to the daemon, too
    /// much for a list that refreshes every few seconds. Its answer is reused
    /// while the set of listening ports stays the same, for up to 20 seconds.
    private static var dockerCache: (ports: Set<Int>, date: Date, containers: [Int: DockerContainer])?
    private static let dockerCacheLock = NSLock()

    private static func cachedContainers(forPorts ports: Set<Int>) -> [Int: DockerContainer] {
        dockerCacheLock.lock()
        if let cache = dockerCache, cache.ports == ports, Date().timeIntervalSince(cache.date) < 20 {
            dockerCacheLock.unlock()
            return cache.containers
        }
        dockerCacheLock.unlock()
        let containers = DockerPorts.containersByHostPort()
        dockerCacheLock.lock()
        dockerCache = (ports, Date(), containers)
        dockerCacheLock.unlock()
        return containers
    }

    // MARK: Sockets

    /// Every TCP socket in the LISTEN state, read from each process's file
    /// table through `libproc`. Covers the same processes `lsof` can see
    /// without root — the user's own — in a fraction of the time, and
    /// without starting a process.
    static func listeningSockets() -> [Socket] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return [] }

        var result: [Socket] = []
        var seen = Set<Socket>()
        let fdSize = MemoryLayout<proc_fdinfo>.stride
        let socketInfoSize = Int32(MemoryLayout<socket_fdinfo>.size)
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)

        for pid in pids.prefix(min(count, pids.count)) where pid > 0 {
            let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard needed > 0 else { continue }
            let capacity = Int(needed) / fdSize + 16
            if fds.count < capacity { fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity) }
            let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * fdSize))
            guard used > 0 else { continue }

            for fd in fds.prefix(Int(used) / fdSize) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, socketInfoSize)
                        == socketInfoSize,
                      info.psi.soi_kind == SOCKINFO_TCP
                else { continue }
                let tcp = info.psi.soi_proto.pri_tcp
                guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
                let local = tcp.tcpsi_ini
                let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: local.insi_lport)))
                guard port > 0 else { continue }
                let socket = Socket(pid: pid, port: port, address: address(of: local))
                if seen.insert(socket).inserted { result.append(socket) }
            }
        }
        return result
    }

    private static func address(of local: in_sockinfo) -> String {
        if local.insi_vflag & UInt8(INI_IPV4) != 0 {
            var address = local.insi_laddr.ina_46.i46a_addr4
            if address.s_addr == 0 { return "*" }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count))
            return String(cString: buffer)
        }
        var address = local.insi_laddr.ina_6
        let isAny = withUnsafeBytes(of: &address) { $0.allSatisfy { $0 == 0 } }
        if isAny { return "*" }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count))
        let text = String(cString: buffer)
        // "::ffff:127.0.0.1" is IPv4 loopback seen through an IPv6 socket.
        if text.hasPrefix("::ffff:") { return String(text.dropFirst(7)) }
        return "[\(text)]"
    }

    // MARK: Grouping

    struct Group: Hashable {
        let port: Int
        let pid: Int32
        let addresses: [String]
        let workers: [Int32]
    }

    /// One row per server rather than per socket: a process bound to the
    /// same port on IPv4 and IPv6 is one entry, and workers that inherited
    /// their parent's socket fold into the parent.
    static func group(_ sockets: [Socket], parents: [Int32: Int32]) -> [Group] {
        var byPort: [Int: [Int32: Set<String>]] = [:]
        for socket in sockets {
            byPort[socket.port, default: [:]][socket.pid, default: []].insert(socket.address)
        }

        var groups: [Group] = []
        for (port, processes) in byPort {
            let pids = Set(processes.keys)
            // The topmost process holding the socket in each family tree.
            func root(of pid: Int32) -> Int32 {
                var current = pid
                var steps = 0
                while let parent = parents[current], pids.contains(parent), parent != current, steps < 32 {
                    current = parent
                    steps += 1
                }
                return current
            }
            var families: [Int32: [Int32]] = [:]
            for pid in pids { families[root(of: pid), default: []].append(pid) }

            for (rootPID, members) in families {
                let addresses = members.reduce(into: Set<String>()) { $0.formUnion(processes[$1] ?? []) }
                groups.append(Group(
                    port: port, pid: rootPID,
                    addresses: addresses.sorted(by: addressOrder),
                    workers: members.filter { $0 != rootPID }.sorted()
                ))
            }
        }
        return groups.sorted { $0.port == $1.port ? $0.pid < $1.pid : $0.port < $1.port }
    }

    /// Wildcard first, then IPv4, then IPv6.
    private static func addressOrder(_ lhs: String, _ rhs: String) -> Bool {
        func rank(_ address: String) -> Int { address == "*" ? 0 : address.hasPrefix("[") ? 2 : 1 }
        return rank(lhs) == rank(rhs) ? lhs < rhs : rank(lhs) < rank(rhs)
    }

    // MARK: Details

    private static func inspect(
        _ pid: Int32, bsd: ProcessInspector.BSDInfo?, locator: ProjectLocator
    ) -> ProcessDetails {
        var details = ProcessDetails()
        details.executable = ProcessInspector.executablePath(pid)
        details.workingDirectory = ProcessInspector.workingDirectory(pid)
        details.parentPID = bsd?.parentPID ?? 0
        details.startDate = bsd?.startDate
        if let usage = ProcessInspector.usage(pid) {
            details.residentBytes = usage.residentBytes
            details.cpuSeconds = usage.cpuSeconds
        }

        let arguments = ProcessInspector.arguments(pid)
        details.arguments = arguments?.arguments ?? []
        details.isRestricted = arguments == nil && details.workingDirectory == nil
        let environment = arguments?.environment ?? [:]

        if let app = NSRunningApplication(processIdentifier: pid), app.bundleURL?.pathExtension == "app" {
            details.appName = app.localizedName
            details.bundleIdentifier = app.bundleIdentifier
        }
        details.ancestors = ancestors(of: bsd?.parentPID ?? 0)

        details.analysis = CommandAnalyzer.analyze(
            executable: details.executable, arguments: details.arguments,
            workingDirectory: details.workingDirectory, environment: environment
        )
        details.virtualEnvironment = virtualEnvironment(
            argv0: details.arguments.first, environment: environment, cwd: details.workingDirectory
        )
        details.environmentName = environment["NODE_ENV"] ?? environment["RAILS_ENV"]
            ?? environment["DJANGO_SETTINGS_MODULE"]

        // Apps have no project; everything else is tried from the most
        // specific place inwards: the tool's project, the file, the folder.
        if details.appName == nil {
            details.project = locator.locate([
                details.analysis.projectHint, details.analysis.entryPath,
                details.virtualEnvironment, details.workingDirectory
            ])
        }
        return details
    }

    private static func ancestors(of firstParent: Int32) -> [ProcessDetails.Ancestor] {
        var result: [ProcessDetails.Ancestor] = []
        var pid = firstParent
        while pid > 1, result.count < 12, let info = ProcessInspector.bsdInfo(pid) {
            var appName: String?
            if let app = NSRunningApplication(processIdentifier: pid),
               app.activationPolicy == .regular {
                appName = app.localizedName
            }
            result.append(.init(pid: pid, name: info.name, appName: appName))
            if appName != nil { break }
            pid = info.parentPID
        }
        return result
    }

    /// The Python virtual environment in use: activated (`VIRTUAL_ENV`), or
    /// implied by running its interpreter directly (`.venv/bin/python`).
    static func virtualEnvironment(argv0: String?, environment: [String: String], cwd: String?) -> String? {
        if let active = environment["VIRTUAL_ENV"], !active.isEmpty { return active }
        if let conda = environment["CONDA_PREFIX"], !conda.isEmpty { return conda }
        guard var interpreter = argv0, interpreter.contains("/") else { return nil }
        if !interpreter.hasPrefix("/"), let cwd { interpreter = (cwd as NSString).appendingPathComponent(interpreter) }
        let bin = (interpreter as NSString).deletingLastPathComponent
        guard (bin as NSString).lastPathComponent == "bin" else { return nil }
        let root = ((bin as NSString).deletingLastPathComponent as NSString).standardizingPath
        let config = (root as NSString).appendingPathComponent("pyvenv.cfg")
        return FileManager.default.fileExists(atPath: config) ? root : nil
    }

    // MARK: Stopping

    enum StopResult {
        case stopped
        case notPermitted
        case stillRunning
        case failed(String)
    }

    /// Asks the process to quit (SIGTERM), or forces it (SIGKILL).
    /// Waits briefly to report whether it actually went.
    static func stop(pid: Int32, force: Bool, completion: @escaping (StopResult) -> Void) {
        guard pid > 1, pid != getpid() else {
            completion(.failed("That process cannot be stopped from here."))
            return
        }
        if kill(pid, force ? SIGKILL : SIGTERM) != 0 {
            completion(errno == EPERM ? .notPermitted : .failed(String(cString: strerror(errno))))
            return
        }
        // Poll rather than wait a fixed second: most servers exit at once.
        poll(pid: pid, remaining: 10, completion: completion)
    }

    private static func poll(pid: Int32, remaining: Int, completion: @escaping (StopResult) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            // Signal 0 checks for existence without sending anything.
            if kill(pid, 0) != 0 {
                completion(.stopped)
            } else if remaining <= 0 {
                completion(.stillRunning)
            } else {
                poll(pid: pid, remaining: remaining - 1, completion: completion)
            }
        }
    }

    /// Stops a process owned by another user (or root) behind the password prompt.
    static func stopAsAdministrator(pid: Int32, completion: @escaping (StopResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = AdminShell.run("/bin/kill -9 \(pid)")
            DispatchQueue.main.async {
                switch result {
                case .success: completion(.stopped)
                case .cancelled: completion(.notPermitted)
                case .failed(let message): completion(.failed(message))
                }
            }
        }
    }
}
