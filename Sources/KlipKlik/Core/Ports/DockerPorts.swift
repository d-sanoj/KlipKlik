import Foundation

/// The container behind a port that Docker (or OrbStack, Colima…) forwards.
///
/// On a Mac the process holding such a port is Docker's own backend, which
/// says nothing useful. The container — and, for Compose, the project folder
/// it was started from — is what the user wants to see.
struct DockerContainer: Hashable {
    let name: String
    let image: String
    let composeProject: String?
    let composeDirectory: String?
}

enum DockerPorts {
    /// Whether a listening process is one of the container runtimes' port
    /// forwarders, which are the only ones worth asking Docker about.
    static func isForwarder(executable: String?, command: String) -> Bool {
        let text = ((executable ?? "") + " " + command).lowercased()
        return ["docker", "orbstack", "vpnkit", "colima", "limactl", "rancher", "podman"]
            .contains { text.contains($0) }
    }

    /// Host port → container, from `docker ps`. Empty when there is no
    /// Docker CLI or no daemon running; never waits more than a few seconds.
    static func containersByHostPort() -> [Int: DockerContainer] {
        guard let docker = cliPath() else { return [:] }
        let format = [
            "{{.Names}}", "{{.Image}}", "{{.Ports}}",
            #"{{.Label "com.docker.compose.project"}}"#,
            #"{{.Label "com.docker.compose.project.working_dir"}}"#
        ].joined(separator: "\t")
        guard let output = run(docker, ["ps", "--format", format], timeout: 4) else { return [:] }
        return parse(output)
    }

    /// Reads the tab-separated `docker ps` lines produced above.
    static func parse(_ text: String) -> [Int: DockerContainer] {
        var result: [Int: DockerContainer] = [:]
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else { continue }
            let container = DockerContainer(
                name: fields[0],
                image: fields[1],
                composeProject: fields.count > 3 && !fields[3].isEmpty ? fields[3] : nil,
                composeDirectory: fields.count > 4 && !fields[4].isEmpty ? fields[4] : nil
            )
            for port in hostPorts(fields[2]) where result[port] == nil {
                result[port] = container
            }
        }
        return result
    }

    /// "0.0.0.0:5432->5432/tcp, [::]:5432->5432/tcp, 0.0.0.0:8000-8001->8000-8001/tcp"
    /// → 5432, 8000, 8001. Ports exposed but not published have no `->`.
    static func hostPorts(_ field: String) -> [Int] {
        var ports: [Int] = []
        for mapping in field.split(separator: ",") {
            let text = mapping.trimmingCharacters(in: .whitespaces)
            guard text.hasSuffix("/tcp"), let arrow = text.range(of: "->"),
                  let colon = text[..<arrow.lowerBound].lastIndex(of: ":")
            else { continue }
            let host = text[text.index(after: colon)..<arrow.lowerBound]
            let bounds = host.split(separator: "-").compactMap { Int($0) }
            if bounds.count == 2, bounds[0] <= bounds[1], bounds[1] - bounds[0] < 1000 {
                ports.append(contentsOf: bounds[0]...bounds[1])
            } else if bounds.count == 1 {
                ports.append(bounds[0])
            }
        }
        return Array(Set(ports)).sorted()
    }

    private static func cliPath() -> String? {
        let home = NSHomeDirectory()
        return [
            "/usr/local/bin/docker", "/opt/homebrew/bin/docker", "\(home)/.docker/bin/docker",
            "\(home)/.orbstack/bin/docker", "\(home)/.rd/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
            "/Applications/OrbStack.app/Contents/MacOS/xbin/docker"
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        // Read while it runs, so a full pipe can never stall it.
        var data = Data()
        let reader = DispatchQueue.global(qos: .utility)
        let readDone = DispatchSemaphore(value: 0)
        reader.async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = readDone.wait(timeout: .now() + 1)
            return nil
        }
        _ = readDone.wait(timeout: .now() + 1)
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
