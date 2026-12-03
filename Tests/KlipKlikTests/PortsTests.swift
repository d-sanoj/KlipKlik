import Foundation
import Testing
@testable import KlipKlik

@Suite struct ProcessArgumentsTests {
    private func block(executable: String, arguments: [String], environment: [String]) -> [UInt8] {
        var bytes: [UInt8] = []
        withUnsafeBytes(of: Int32(arguments.count)) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: Array(executable.utf8) + [0, 0, 0, 0])
        for string in arguments + environment { bytes.append(contentsOf: Array(string.utf8) + [0]) }
        return bytes + [0]
    }

    @Test func readsArgumentsAndKeepsOnlySafeEnvironment() throws {
        let bytes = block(
            executable: "/opt/homebrew/bin/python3.12",
            arguments: ["python3", "-m", "uvicorn", "main:app"],
            environment: ["OPENAI_API_KEY=sk-secret", "VIRTUAL_ENV=/Users/me/api/.venv", "NODE_ENV=development"]
        )
        let parsed = try #require(ProcessArguments.parse(bytes))
        #expect(parsed.arguments == ["python3", "-m", "uvicorn", "main:app"])
        #expect(parsed.environment["VIRTUAL_ENV"] == "/Users/me/api/.venv")
        #expect(parsed.environment["NODE_ENV"] == "development")
        #expect(parsed.environment["OPENAI_API_KEY"] == nil)
    }

    @Test func rejectsGarbage() {
        #expect(ProcessArguments.parse([1, 2]) == nil)
    }
}

@Suite struct CommandAnalyzerTests {
    private func analyze(_ arguments: [String], executable: String? = nil, cwd: String = "/Users/me/api",
                         environment: [String: String] = [:], files: Set<String> = []) -> CommandAnalysis {
        CommandAnalyzer.analyze(executable: executable, arguments: arguments, workingDirectory: cwd,
                                environment: environment, fileExists: { files.contains($0) })
    }

    @Test func pythonScriptResolvesAgainstWorkingDirectory() {
        let result = analyze(["python3", "src/server.py", "--port", "8000"],
                             executable: "/opt/homebrew/Cellar/python@3.12/3.12.4/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python")
        #expect(result.runtime == .python)
        #expect(result.runtimeVersion == "3.12")
        #expect(result.entryPath == "/Users/me/api/src/server.py")
        #expect(result.entryDisplay == "server.py")
    }

    @Test func pythonHTTPServerNamesWhatItServes() {
        let result = analyze(["python3", "-m", "http.server", "8000", "--directory", "site"])
        #expect(result.framework == "http.server")
        #expect(result.entryDisplay == "-m http.server")
        #expect(result.note == "Serving /Users/me/api/site")
    }

    @Test func uvicornConsoleScriptFindsTheAppModule() {
        let result = analyze(
            ["/Users/me/api/.venv/bin/python", "/Users/me/api/.venv/bin/uvicorn", "app.main:app", "--reload", "--port", "8000"],
            files: ["/Users/me/api/app/main.py"]
        )
        #expect(result.framework == "Uvicorn")
        #expect(result.entryPath == "/Users/me/api/app/main.py")
        #expect(result.entryDisplay == "uvicorn app.main:app")
    }

    @Test func gunicornModuleWithBindOption() {
        let result = analyze(["python", "-m", "gunicorn", "-b", "0.0.0.0:8000", "wsgi:application"],
                             files: ["/Users/me/api/wsgi.py"])
        #expect(result.framework == "Gunicorn")
        #expect(result.entryPath == "/Users/me/api/wsgi.py")
    }

    @Test func flaskUsesItsAppOptionOrEnvironment() {
        let explicit = analyze(["python", "-m", "flask", "--app", "hello", "run"], files: ["/Users/me/api/hello.py"])
        #expect(explicit.framework == "Flask")
        #expect(explicit.entryPath == "/Users/me/api/hello.py")

        let fromEnvironment = analyze(["/Users/me/api/.venv/bin/python", "/Users/me/api/.venv/bin/flask", "run"],
                                      environment: ["FLASK_APP": "server.py"], files: ["/Users/me/api/server.py"])
        #expect(fromEnvironment.entryPath == "/Users/me/api/server.py")
    }

    @Test func djangoManagePy() {
        let result = analyze(["python", "manage.py", "runserver", "8000"])
        #expect(result.framework == "Django")
        #expect(result.entryPath == "/Users/me/api/manage.py")
        #expect(result.entryDisplay == "manage.py runserver")
    }

    @Test func viteOutOfNodeModules() {
        let result = analyze(["node", "/Users/me/web/node_modules/.bin/vite", "--port", "5173"],
                             executable: "/Users/me/.nvm/versions/node/v20.11.0/bin/node", cwd: "/Users/me/web")
        #expect(result.runtime == .node)
        #expect(result.runtimeVersion == "20.11.0")
        #expect(result.framework == "Vite")
        #expect(result.projectHint == "/Users/me/web")
        #expect(result.entryDisplay == "vite --port 5173")
    }

    @Test func scopedPackageInNodeModules() {
        let result = analyze(["node", "/Users/me/web/node_modules/@angular/cli/bin/ng.js", "serve"], cwd: "/Users/me/web")
        #expect(result.framework == "Angular")
    }

    @Test func plainNodeScriptAfterOptions() {
        let result = analyze(["node", "--inspect", "-r", "dotenv/config", "server.js"], cwd: "/Users/me/web")
        #expect(result.entryPath == "/Users/me/web/server.js")
    }

    @Test func nodemonNamesTheScriptItWatches() {
        let result = analyze(["node", "/Users/me/web/node_modules/nodemon/bin/nodemon.js", "--watch", "src", "src/index.js"],
                             cwd: "/Users/me/web", files: ["/Users/me/web/src/index.js"])
        #expect(result.framework == "nodemon")
        #expect(result.entryPath == "/Users/me/web/src/index.js")
    }

    @Test func otherRuntimes() {
        let jar = analyze(["java", "-Xmx2g", "-jar", "build/libs/api.jar"])
        #expect(jar.runtime == .java)
        #expect(jar.entryPath == "/Users/me/api/build/libs/api.jar")

        let php = analyze(["php", "-S", "localhost:8080", "-t", "public"])
        #expect(php.framework == "PHP built-in server")
        #expect(php.note == "Serving /Users/me/api/public")

        let postgres = analyze(["/opt/homebrew/opt/postgresql@16/bin/postgres", "-D", "/opt/homebrew/var/postgresql@16"],
                               executable: "/opt/homebrew/Cellar/postgresql@16/16.3/bin/postgres")
        #expect(postgres.framework == "PostgreSQL")
        #expect(postgres.note == "Data in /opt/homebrew/var/postgresql@16")

        let goRun = analyze(["/var/folders/x/T/go-build123/b001/exe/main"],
                            executable: "/private/var/folders/x/T/go-build123/b001/exe/main")
        #expect(goRun.runtime == .go)
        #expect(goRun.framework == "go run")
    }
}

@Suite struct ProjectLocatorTests {
    @Test func namesFromManifests() {
        #expect(ProjectLocator.name(fromManifest: #"{"name": "web-app", "version": "1.0.0"}"#, kind: "package.json") == "web-app")
        let pyproject = """
        [build-system]
        name = "not-this"

        [project]
        name = "billing-api"
        version = "0.1.0"
        """
        #expect(ProjectLocator.name(fromManifest: pyproject, kind: "pyproject.toml") == "billing-api")
        #expect(ProjectLocator.name(fromManifest: "[tool.poetry]\nname = 'poet'\n", kind: "pyproject.toml") == "poet")
        #expect(ProjectLocator.name(fromManifest: "[package]\nname = \"crabby\"\n", kind: "Cargo.toml") == "crabby")
        #expect(ProjectLocator.name(fromManifest: "module github.com/me/gopher\n\ngo 1.22\n", kind: "go.mod") == "gopher")
        #expect(ProjectLocator.name(fromManifest: "{", kind: "package.json") == nil)
    }

    @Test func branchFromHead() {
        #expect(ProjectLocator.branch(fromHead: "ref: refs/heads/feature/login\n") == "feature/login")
        #expect(ProjectLocator.branch(fromHead: "4f2c9a1b7e000000000000000000000000000000\n") == "detached at 4f2c9a1")
        #expect(ProjectLocator.branch(fromHead: nil) == nil)
    }

    @Test func findsTheProjectAroundAFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("klipklik-project-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("src/app")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "[project]\nname = \"orders\"\n".write(to: root.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/main\n".write(to: root.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        let file = source.appendingPathComponent("main.py")
        try "".write(to: file, atomically: true, encoding: .utf8)

        let project = try #require(ProjectLocator().locate([nil, file.path]))
        #expect(project.name == "orders")
        #expect(project.manifest == "pyproject.toml")
        #expect(project.kind == "Python")
        #expect(project.gitBranch == "main")
        #expect(project.root == root.path)
    }

    @Test func skipsInstalledPackagesAndSystemFolders() {
        #expect(!ProjectLocator.isWorthSearching("/opt/homebrew/lib/python3.12/site-packages/uvicorn/main.py"))
        #expect(!ProjectLocator.isWorthSearching("/System/Library/CoreServices/ControlCenter.app"))
        #expect(!ProjectLocator.isWorthSearching("/"))
        #expect(!ProjectLocator.isWorthSearching("/opt/homebrew"))
        #expect(!ProjectLocator.isWorthSearching("/opt/homebrew/var/ollama"))
        #expect(ProjectLocator.isWorthSearching("/Users/me/code/api/main.py"))
    }
}

@Suite struct DockerPortsTests {
    @Test func readsPublishedPorts() {
        #expect(DockerPorts.hostPorts("0.0.0.0:5432->5432/tcp, [::]:5432->5432/tcp") == [5432])
        #expect(DockerPorts.hostPorts("0.0.0.0:8000-8002->8000-8002/tcp") == [8000, 8001, 8002])
        #expect(DockerPorts.hostPorts("6379/tcp, 0.0.0.0:53->53/udp") == [])
    }

    @Test func mapsPortsToContainers() {
        let text = "db\tpostgres:16\t0.0.0.0:5432->5432/tcp\tshop\t/Users/me/shop\n"
            + "cache\tredis:7\t127.0.0.1:6379->6379/tcp\t\t\n"
        let containers = DockerPorts.parse(text)
        #expect(containers[5432]?.name == "db")
        #expect(containers[5432]?.composeDirectory == "/Users/me/shop")
        #expect(containers[6379]?.image == "redis:7")
        #expect(containers[6379]?.composeProject == nil)
    }

    @Test func recognisesForwarders() {
        #expect(DockerPorts.isForwarder(executable: "/Applications/Docker.app/Contents/MacOS/com.docker.backend",
                                        command: "com.docker.backend"))
        #expect(!DockerPorts.isForwarder(executable: "/usr/bin/python3", command: "python3"))
    }
}

@Suite struct PortGroupingTests {
    @Test func mergesAddressFamiliesAndFoldsWorkers() {
        let sockets = [
            Ports.Socket(pid: 100, port: 8000, address: "[::1]"),
            Ports.Socket(pid: 100, port: 8000, address: "127.0.0.1"),
            Ports.Socket(pid: 101, port: 8000, address: "127.0.0.1"),
            Ports.Socket(pid: 102, port: 8000, address: "127.0.0.1"),
            Ports.Socket(pid: 200, port: 3000, address: "*")
        ]
        let groups = Ports.group(sockets, parents: [101: 100, 102: 100, 100: 50, 200: 1])
        #expect(groups.map(\.port) == [3000, 8000])
        let server = groups[1]
        #expect(server.pid == 100)
        #expect(server.addresses == ["127.0.0.1", "[::1]"])
        #expect(server.workers == [101, 102])
    }

    @Test func unrelatedProcessesOnOnePortStaySeparate() {
        let sockets = [Ports.Socket(pid: 1, port: 5353, address: "*"), Ports.Socket(pid: 2, port: 5353, address: "*")]
        #expect(Ports.group(sockets, parents: [1: 0, 2: 0]).count == 2)
    }
}

/// Starts a real server inside a throwaway project and checks the Ports
/// scan names the project, the file and the framework — the whole path the
/// page relies on, kernel calls included.
@Suite(.serialized) struct LivePortsTests {
    @Test func identifiesARunningPythonServer() throws {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { return }

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath()
            .appendingPathComponent("klipklik-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        try "[project]\nname = \"live-demo\"\n".write(to: root.appendingPathComponent("pyproject.toml"),
                                                      atomically: true, encoding: .utf8)
        try """
        import http.server, socketserver
        with socketserver.TCPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler) as server:
            server.serve_forever()
        """.write(to: root.appendingPathComponent("src/server.py"), atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["src/server.py"]
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { process.terminate() }

        var found: ListeningPort?
        for _ in 0..<40 where found == nil {
            Thread.sleep(forTimeInterval: 0.25)
            found = Ports.snapshot().first { $0.details.project?.root == root.path }
        }
        let port = try #require(found, "the server's port never showed up")
        #expect(port.details.project?.name == "live-demo")
        #expect(port.details.analysis.runtime == .python)
        #expect(port.details.relativeEntry == "src/server.py")
        #expect((port.details.workingDirectory.map { ($0 as NSString).standardizingPath }) == root.path)
        #expect(port.isLocalOnly)
        #expect(port.summary == "live-demo · src/server.py")
    }
}

@Suite struct UptimeTests {
    @Test func readsLikeAPerson() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(MenuBarTools.uptime(since: now.addingTimeInterval(-20), now: now) == "under a minute")
        #expect(MenuBarTools.uptime(since: now.addingTimeInterval(-4 * 60), now: now) == "4 min")
        #expect(MenuBarTools.uptime(since: now.addingTimeInterval(-125 * 60), now: now) == "2 h 5 min")
        #expect(MenuBarTools.uptime(since: now.addingTimeInterval(-76 * 3600), now: now) == "3 d 4 h")
    }
}

@Suite struct PortStopperTests {
    @Test func readsLaunchctlList() {
        let text = "PID\tStatus\tLabel\n-\t0\tcom.apple.SafariHistoryServiceAgent\n50690\t0\tsh.brew.ollama\n688\t0\tcom.apple.rapportd\n"
        let labels = PortStopper.parseLaunchctlList(text)
        #expect(labels[50690] == "sh.brew.ollama")
        #expect(labels[688] == "com.apple.rapportd")
        #expect(labels.count == 2)
    }

    @Test func namesHomebrewServices() {
        #expect(PortStopper.homebrewService(fromLabel: "sh.brew.ollama") == "ollama")
        #expect(PortStopper.homebrewService(fromLabel: "homebrew.mxcl.postgresql@16") == "postgresql@16")
        #expect(PortStopper.homebrewService(fromLabel: "com.docker.helper") == nil)
    }

    private func port(_ number: Int, pid: Int32, parent: Int32 = 1) -> ListeningPort {
        var details = ProcessDetails()
        details.parentPID = parent
        return ListeningPort(port: number, pid: pid, command: "ollama", user: "me",
                             addresses: ["127.0.0.1"], workerPIDs: [], details: details)
    }

    @Test func launchdJobsAreStoppedThroughTheirSupervisor() {
        let labels: [Int32: String] = [50690: "sh.brew.ollama", 688: "com.apple.rapportd", 77: "com.example.agent"]
        #expect(PortStopper.supervisor(of: port(11434, pid: 50690), launchdLabels: labels)
                == .homebrew(service: "ollama", label: "sh.brew.ollama"))
        #expect(PortStopper.supervisor(of: port(7000, pid: 688), launchdLabels: labels) == .system(name: "ollama"))
        #expect(PortStopper.supervisor(of: port(9000, pid: 77), launchdLabels: labels) == .launchd(label: "com.example.agent"))
        #expect(PortStopper.supervisor(of: port(3000, pid: 4242, parent: 4000), launchdLabels: labels) == nil)
    }

    @Test func summaryNamesWhatCameBack() {
        let target = PortStopper.Target(port: port(11434, pid: 1), supervisor: nil)
        let other = PortStopper.Target(port: port(8000, pid: 2), supervisor: nil)
        let text = PortStopFlow.summary([.init(target: target, result: .restarted(99)),
                                         .init(target: other, result: .stopped)])
        #expect(text.contains("Port 8000 is free"))
        #expect(text.contains("Port 11434 came back"))
    }
}

/// Stops a real server that something keeps restarting, and checks the
/// result says so instead of claiming it stopped.
@Suite(.serialized) struct LiveStopTests {
    @Test func reportsAServerThatComesBack() throws {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { return }
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("klipklik-stop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A supervisor that restarts its server on the same port, like launchd.
        try """
        import socket, subprocess, sys, time
        s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
        open("port", "w").write(str(port))
        code = "import http.server,socketserver;socketserver.TCPServer(('127.0.0.1',%d),http.server.SimpleHTTPRequestHandler).serve_forever()" % port
        while True:
            subprocess.call([sys.executable, "-c", code]); time.sleep(0.1)
        """.write(to: root.appendingPathComponent("keeper.py"), atomically: true, encoding: .utf8)
        let keeper = Process()
        keeper.executableURL = URL(fileURLWithPath: python)
        keeper.arguments = ["keeper.py"]
        keeper.currentDirectoryURL = root
        try keeper.run()
        defer { keeper.terminate() }

        var port = 0
        var target: ListeningPort?
        for _ in 0..<40 where target == nil {
            Thread.sleep(forTimeInterval: 0.25)
            port = Int((try? String(contentsOf: root.appendingPathComponent("port"), encoding: .utf8)) ?? "") ?? 0
            target = Ports.snapshot().first { $0.port == port }
        }
        let server = try #require(target)
        let finished = DispatchSemaphore(value: 0)
        var outcomes: [PortStopper.Outcome] = []
        PortStopper.stop([PortStopper.Target(port: server, supervisor: nil)]) { outcomes = $0; finished.signal() }
        while finished.wait(timeout: .now()) == .timedOut { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        guard case .restarted(let pid)? = outcomes.first?.result else {
            Issue.record("expected .restarted, got \(String(describing: outcomes.first?.result))")
            return
        }
        #expect(pid != server.pid)
    }
}
