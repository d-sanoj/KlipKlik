import Foundation

/// The project a process belongs to: the folder holding its manifest, what
/// that manifest calls it, and the git branch checked out there.
struct ProjectInfo: Hashable {
    let root: String
    let name: String
    /// The file that marked the folder as a project: "pyproject.toml".
    let manifest: String?
    let gitBranch: String?

    /// "Python", "Node.js"… — what the manifest says the project is.
    var kind: String? {
        guard let manifest else { return nil }
        return ProjectLocator.manifestKinds[manifest]
    }
}

/// Walks up from a file or folder to the project around it.
///
/// Only reads the disk — a `stat` per marker per level, and the one manifest
/// it finds — so it is cheap enough to run for every listening process on
/// each refresh. Results are cached per folder for the length of a scan.
final class ProjectLocator {
    /// Files that make a folder a project root, most telling first.
    static let manifests = [
        "package.json", "pyproject.toml", "Cargo.toml", "go.mod", "Gemfile", "composer.json",
        "deno.json", "deno.jsonc", "Package.swift", "pom.xml", "build.gradle", "build.gradle.kts",
        "mix.exs", "setup.py", "setup.cfg", "Pipfile", "requirements.txt", "manage.py",
        "environment.yml", "pubspec.yaml", "CMakeLists.txt", "Makefile", "docker-compose.yml",
        "compose.yaml"
    ]

    static let manifestKinds: [String: String] = [
        "package.json": "Node.js", "pyproject.toml": "Python", "setup.py": "Python",
        "setup.cfg": "Python", "Pipfile": "Python", "requirements.txt": "Python",
        "manage.py": "Django", "environment.yml": "Conda", "Cargo.toml": "Rust", "go.mod": "Go",
        "Gemfile": "Ruby", "composer.json": "PHP", "deno.json": "Deno", "deno.jsonc": "Deno",
        "Package.swift": "Swift", "pom.xml": "Java (Maven)", "build.gradle": "Java (Gradle)",
        "build.gradle.kts": "Kotlin (Gradle)", "mix.exs": "Elixir", "pubspec.yaml": "Dart",
        "CMakeLists.txt": "C/C++", "Makefile": "Make", "docker-compose.yml": "Docker Compose",
        "compose.yaml": "Docker Compose"
    ]

    private let fileManager = FileManager.default
    private let home = NSHomeDirectory()
    private var cache: [String: ProjectInfo?] = [:]

    /// The first of `candidates` (files or folders) that sits inside a project.
    func locate(_ candidates: [String?]) -> ProjectInfo? {
        for case let candidate? in candidates where Self.isWorthSearching(candidate) {
            var isDirectory: ObjCBool = false
            let exists = fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory)
            let folder = exists && isDirectory.boolValue
                ? candidate
                : (candidate as NSString).deletingLastPathComponent
            if let project = locate(from: folder) { return project }
        }
        return nil
    }

    /// Not system folders, installed packages or app bundles: a project found
    /// above `/opt/homebrew/lib/python3.12/site-packages` would be nonsense.
    static func isWorthSearching(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path != "/" else { return false }
        // Homebrew's own prefix is a git repository: anything run from in
        // there would otherwise be filed under a project called "homebrew".
        let excludedPrefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/private/var/db/",
                                "/Library/", "/opt/homebrew/", "/opt/local/", "/nix/"]
        let excludedParts = ["/site-packages/", "/dist-packages/", ".app/Contents/",
                             "/.pyenv/versions/", "/.nvm/versions/", "/.rbenv/versions/",
                             "/Library/Caches/", "/Library/Application Support/"]
        return path != "/opt/homebrew"
            && !excludedPrefixes.contains { path.hasPrefix($0) }
            && !excludedParts.contains { path.contains($0) }
            && path != NSHomeDirectory()
    }

    private func locate(from start: String) -> ProjectInfo? {
        var folder = (start as NSString).standardizingPath
        var visited: [String] = []
        var found: ProjectInfo?

        for _ in 0..<16 {
            if let cached = cache[folder] {
                found = cached
                break
            }
            visited.append(folder)
            if folder == home || folder == "/" || folder.isEmpty { break }

            if let manifest = Self.manifests.first(where: {
                fileManager.fileExists(atPath: (folder as NSString).appendingPathComponent($0))
            }) {
                found = project(at: folder, manifest: manifest)
                break
            }
            if fileManager.fileExists(atPath: (folder as NSString).appendingPathComponent(".git")) {
                found = project(at: folder, manifest: nil)
                break
            }
            folder = (folder as NSString).deletingLastPathComponent
        }
        for path in visited { cache[path] = found }
        return found
    }

    private func project(at root: String, manifest: String?) -> ProjectInfo {
        let name = manifest.flatMap { Self.name(fromManifest: read((root as NSString).appendingPathComponent($0)) ?? "",
                                                kind: $0) }
            ?? (root as NSString).lastPathComponent
        return ProjectInfo(root: root, name: name, manifest: manifest, gitBranch: gitBranch(above: root))
    }

    /// The branch checked out in the repository holding `folder` — read from
    /// `.git/HEAD`, so no `git` process is started.
    private func gitBranch(above folder: String) -> String? {
        var current = folder
        for _ in 0..<12 {
            if current == "/" || current.isEmpty { return nil }
            let dotGit = (current as NSString).appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: dotGit, isDirectory: &isDirectory) {
                var gitDirectory = dotGit
                // A worktree or submodule: `.git` is a file pointing elsewhere.
                if !isDirectory.boolValue, let pointer = read(dotGit),
                   let line = pointer.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) {
                    let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    gitDirectory = target.hasPrefix("/") ? target : (current as NSString).appendingPathComponent(target)
                }
                return Self.branch(fromHead: read((gitDirectory as NSString).appendingPathComponent("HEAD")))
            }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    private func read(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        // Manifests that matter are small; never read a huge one whole.
        let data = (try? handle.read(upToCount: 64 * 1024)) ?? nil
        return data.flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: Pure parsing (tested)

    static func branch(fromHead head: String?) -> String? {
        guard let head = head?.trimmingCharacters(in: .whitespacesAndNewlines), !head.isEmpty else { return nil }
        if head.hasPrefix("ref: refs/heads/") { return String(head.dropFirst("ref: refs/heads/".count)) }
        if head.hasPrefix("ref: ") { return String(head.dropFirst(5)) }
        // Detached: a commit hash.
        return "detached at \(head.prefix(7))"
    }

    /// The project's own name for itself, when the manifest has one.
    static func name(fromManifest text: String, kind manifest: String) -> String? {
        switch manifest {
        case "package.json", "composer.json", "deno.json":
            guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let name = object["name"] as? String, !name.isEmpty
            else { return nil }
            return name
        case "pyproject.toml":
            return tomlValue("name", in: text, sections: ["project", "tool.poetry"])
        case "Cargo.toml":
            return tomlValue("name", in: text, sections: ["package", "workspace.package"])
        case "go.mod":
            let module = text.split(separator: "\n").first { $0.hasPrefix("module ") }
                .map { $0.dropFirst("module ".count).trimmingCharacters(in: .whitespaces) }
            return module.flatMap { $0.split(separator: "/").last.map(String.init) }
        case "setup.py":
            return firstMatch(#"name\s*=\s*["']([^"']+)["']"#, in: text)
        case "setup.cfg":
            return firstMatch(#"(?m)^name\s*=\s*(\S+)"#, in: text)
        case "pubspec.yaml", "environment.yml":
            return firstMatch(#"(?m)^name:\s*["']?([^"'\s]+)"#, in: text)
        default:
            return nil
        }
    }

    /// `key = "value"` inside one of `sections` of a TOML file. Enough of TOML
    /// for a name; not a TOML parser.
    static func tomlValue(_ key: String, in text: String, sections: [String]) -> String? {
        var section = ""
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                section = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                continue
            }
            guard sections.contains(section), line.hasPrefix(key) else { continue }
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == key else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !value.isEmpty { return value }
        }
        return nil
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}
