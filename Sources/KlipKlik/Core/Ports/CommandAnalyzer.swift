import Foundation

/// What a command line is actually running: the language, the framework or
/// server, and the file the code lives in.
struct CommandAnalysis: Hashable {
    enum Runtime: String, Hashable {
        case python = "Python"
        case node = "Node.js"
        case deno = "Deno"
        case bun = "Bun"
        case ruby = "Ruby"
        case java = "Java"
        case php = "PHP"
        case go = "Go"
        case dotnet = ".NET"
        case erlang = "Erlang/Elixir"
    }

    var runtime: Runtime?
    /// The runtime's version, when its install path says it (`python@3.12`,
    /// `node/v20.11.0`).
    var runtimeVersion: String?
    /// The framework, server or tool: "Uvicorn", "Vite", "PostgreSQL".
    var framework: String?
    /// The file being run, absolute, when there is one.
    var entryPath: String?
    /// How the entry reads in a list: "main.py", "-m http.server",
    /// "uvicorn main:app".
    var entryDisplay: String?
    /// A folder that is certainly inside the project — the one holding the
    /// `node_modules` a tool was run from — tried before the entry and the
    /// working directory.
    var projectHint: String?
    /// One more fact worth showing: what a static server serves, a
    /// database's data directory.
    var note: String?
}

/// Reads a process's arguments into a `CommandAnalysis`. Pure apart from
/// `fileExists`, which tests replace.
enum CommandAnalyzer {
    typealias FileExists = (String) -> Bool

    static func analyze(
        executable: String?,
        arguments: [String],
        workingDirectory: String?,
        environment: [String: String] = [:],
        fileExists: @escaping FileExists = { FileManager.default.fileExists(atPath: $0) }
    ) -> CommandAnalysis {
        let context = Context(
            cwd: workingDirectory, environment: environment, fileExists: fileExists
        )
        // argv[0] keeps the name it was started as (`.venv/bin/python`,
        // `vite`); the executable path is the resolved binary. Both count.
        let executablePath = executable ?? arguments.first ?? ""
        let executableName = (executablePath as NSString).lastPathComponent
        let invokedName = ((arguments.first ?? "") as NSString).lastPathComponent
        let rest = Array(arguments.dropFirst())

        var result: CommandAnalysis
        switch runtime(named: executableName, path: executablePath) ?? runtime(named: invokedName, path: "") {
        case .python?: result = python(rest, context)
        case .node?: result = node(rest, context)
        case .deno?, .bun?: result = denoOrBun(rest, context)
        case .ruby?: result = ruby(rest, context)
        case .java?: result = java(rest, context)
        case .php?: result = php(rest, context)
        case .dotnet?: result = dotnet(rest, context)
        case .go?, .erlang?, nil: result = native(executablePath, invokedName: invokedName, arguments, context)
        }
        if result.runtime == nil {
            result.runtime = runtime(named: executableName, path: executablePath)
                ?? runtime(named: invokedName, path: "")
        }
        if result.runtime != nil, result.runtimeVersion == nil {
            result.runtimeVersion = version(inPath: executablePath)
        }
        return result
    }

    // MARK: Runtimes

    static func runtime(named name: String, path: String) -> CommandAnalysis.Runtime? {
        let lower = name.lowercased()
        if lower == "python" || lower.range(of: #"^python\d+(\.\d+)*$"#, options: .regularExpression) != nil {
            return .python
        }
        switch lower {
        case "node", "nodejs": return .node
        case "deno": return .deno
        case "bun": return .bun
        case "java": return .java
        case "dotnet": return .dotnet
        case "beam.smp": return .erlang
        default: break
        }
        if lower == "ruby" || lower.range(of: #"^ruby\d+(\.\d+)*$"#, options: .regularExpression) != nil {
            return .ruby
        }
        if lower == "php" || lower.range(of: #"^php(-fpm)?\d*(\.\d+)*$"#, options: .regularExpression) != nil {
            return .php
        }
        // `go run` builds to a temporary folder and runs the result.
        if path.contains("/go-build") { return .go }
        return nil
    }

    /// "3.12" out of `.../Python.framework/Versions/3.12/...` or
    /// `.../Cellar/python@3.12/...`, "20.11.0" out of `.../node/v20.11.0/bin/node`.
    static func version(inPath path: String) -> String? {
        let pattern = #"(?:Versions/|@|/v|/node/|/ruby/|/python/)(\d+(?:\.\d+){0,2})"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
              let range = Range(match.range(at: 1), in: path)
        else { return nil }
        let version = String(path[range])
        // "Versions/A" is a framework layout, not a version.
        return version.first?.isNumber == true ? version : nil
    }

    private struct Context {
        let cwd: String?
        let environment: [String: String]
        let fileExists: FileExists

        /// An absolute, tidied path for an argument.
        func resolve(_ path: String) -> String {
            var full = path
            if full.hasPrefix("~/") {
                full = NSHomeDirectory() + full.dropFirst()
            } else if !full.hasPrefix("/"), let cwd {
                full = (cwd as NSString).appendingPathComponent(full)
            }
            return (full as NSString).standardizingPath
        }

        /// `main:app` or `app.main` → the Python file, if it is there.
        func pythonModuleFile(_ spec: String, in directory: String? = nil) -> String? {
            let module = spec.split(separator: ":").first.map(String.init) ?? spec
            guard !module.isEmpty, module.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
            else { return nil }
            let base = directory.map(resolve) ?? cwd
            guard let base else { return nil }
            let relative = module.replacingOccurrences(of: ".", with: "/")
            for candidate in [relative + ".py", relative + "/__init__.py", relative + "/__main__.py"] {
                let path = (base as NSString).appendingPathComponent(candidate)
                if fileExists(path) { return path }
            }
            return nil
        }
    }

    /// Splits off options: those in `withValue` swallow the next argument
    /// (unless written `--opt=value`). Returns the positional arguments.
    private static func positionals(_ arguments: [String], withValue: Set<String>) -> [String] {
        var result: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                result.append(contentsOf: arguments[(index + 1)...])
                break
            }
            if argument.hasPrefix("-"), argument.count > 1 {
                if withValue.contains(argument) { index += 1 }
            } else {
                result.append(argument)
            }
            index += 1
        }
        return result
    }

    private static func value(of options: [String], in arguments: [String]) -> String? {
        for (index, argument) in arguments.enumerated() {
            for option in options {
                if argument == option, index + 1 < arguments.count { return arguments[index + 1] }
                if argument.hasPrefix(option + "=") { return String(argument.dropFirst(option.count + 1)) }
            }
        }
        return nil
    }

    // MARK: Python

    private static let pythonModules: [String: String] = [
        "http.server": "http.server", "uvicorn": "Uvicorn", "gunicorn": "Gunicorn",
        "hypercorn": "Hypercorn", "daphne": "Daphne", "granian": "Granian",
        "flask": "Flask", "django": "Django", "fastapi": "FastAPI", "streamlit": "Streamlit",
        "gradio": "Gradio", "jupyter": "Jupyter", "jupyterlab": "Jupyter", "notebook": "Jupyter",
        "mkdocs": "MkDocs", "sanic": "Sanic", "aiohttp.web": "aiohttp", "chainlit": "Chainlit",
        "panel": "Panel", "dash": "Dash", "celery": "Celery", "ray": "Ray", "mlflow": "MLflow",
        "tensorboard": "TensorBoard", "vllm": "vLLM", "litellm": "LiteLLM", "pydoc": "pydoc"
    ]

    /// Servers given an import spec (`main:app`) rather than a file.
    private static let pythonAppServers: Set<String> = [
        "uvicorn", "gunicorn", "hypercorn", "daphne", "granian", "sanic"
    ]

    private static let pythonServerOptions: Set<String> = [
        "--host", "--port", "-b", "--bind", "-w", "--workers", "-k", "--worker-class",
        "--app-dir", "--chdir", "--env-file", "--log-level", "-c", "--config", "--root-path",
        "--reload-dir", "--reload-include", "--reload-exclude", "--uds", "--fd", "--loop",
        "--http", "--ws", "--lifespan", "--interface", "--timeout", "-t", "--name", "-n",
        "--access-logfile", "--error-logfile", "--log-config", "--threads", "--app", "-A",
        "--port-retries", "--server.port", "--server.address", "--directory", "-d"
    ]

    private static func python(_ arguments: [String], _ context: Context) -> CommandAnalysis {
        var result = CommandAnalysis(runtime: .python)
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-m" || (argument.hasPrefix("-m") && argument.count > 2 && !argument.hasPrefix("--")) {
                let module = argument == "-m"
                    ? (index + 1 < arguments.count ? arguments[index + 1] : "")
                    : String(argument.dropFirst(2))
                let tail = Array(arguments[min(arguments.count, index + (argument == "-m" ? 2 : 1))...])
                return pythonTool(module, tail: tail, isModule: true, base: result, context)
            }
            if argument == "-c" {
                result.entryDisplay = "-c (inline code)"
                return result
            }
            if ["-W", "-X", "-Q"].contains(argument) {
                index += 2
                continue
            }
            if argument.hasPrefix("-") {
                index += 1
                continue
            }
            // A script. In a `bin` folder with no extension it is a console
            // script — `.venv/bin/uvicorn` — and what it runs is in its arguments.
            let path = context.resolve(argument)
            let name = (path as NSString).lastPathComponent
            let tail = Array(arguments[(index + 1)...])
            let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if folder == "bin", (name as NSString).pathExtension.isEmpty {
                return pythonTool(name, tail: tail, isModule: false, base: result, context)
            }
            result.entryPath = path
            result.entryDisplay = name
            if name == "manage.py" {
                result.framework = "Django"
                if let command = tail.first { result.entryDisplay = "manage.py \(command)" }
            }
            return result
        }
        return result
    }

    private static func pythonTool(
        _ tool: String, tail: [String], isModule: Bool, base: CommandAnalysis, _ context: Context
    ) -> CommandAnalysis {
        var result = base
        let root = tool.split(separator: ".").first.map(String.init) ?? tool
        result.framework = pythonModules[tool] ?? pythonModules[root] ?? (isModule ? nil : tool)
        let positional = positionals(tail, withValue: pythonServerOptions)
        let prefix = isModule ? "-m \(tool)" : tool

        if pythonAppServers.contains(root), let spec = positional.first {
            result.entryDisplay = "\(prefix) \(spec)"
            result.entryPath = context.pythonModuleFile(spec, in: value(of: ["--app-dir", "--chdir"], in: tail))
        } else if root == "flask" {
            let spec = value(of: ["--app", "-A"], in: tail) ?? context.environment["FLASK_APP"] ?? "app"
            result.entryDisplay = "\(prefix) --app \(spec)"
            if spec.hasSuffix(".py") {
                let path = context.resolve(spec)
                if context.fileExists(path) { result.entryPath = path }
            } else {
                result.entryPath = context.pythonModuleFile(spec)
            }
        } else if ["streamlit", "chainlit", "panel", "gradio"].contains(root),
                  let script = positional.dropFirst(positional.first == "run" || positional.first == "serve" ? 1 : 0).first {
            let path = context.resolve(script)
            result.entryPath = context.fileExists(path) ? path : nil
            result.entryDisplay = "\(prefix) \((script as NSString).lastPathComponent)"
        } else if tool == "http.server" {
            let directory = value(of: ["--directory", "-d"], in: tail).map(context.resolve) ?? context.cwd
            result.entryDisplay = "-m http.server"
            if let directory { result.note = "Serving \(directory)" }
        } else {
            result.entryDisplay = ([prefix] + tail.prefix(2)).joined(separator: " ")
            // `python -m mypackage` runs mypackage/__main__.py.
            if isModule { result.entryPath = context.pythonModuleFile(tool) }
        }
        return result
    }

    // MARK: Node, Deno, Bun

    private static let nodeTools: [String: String] = [
        "vite": "Vite", "next": "Next.js", "nuxt": "Nuxt", "nuxi": "Nuxt", "astro": "Astro",
        "webpack": "webpack", "webpack-dev-server": "webpack", "webpack-cli": "webpack",
        "react-scripts": "Create React App", "@angular/cli": "Angular", "ng": "Angular",
        "@sveltejs/kit": "SvelteKit", "svelte-kit": "SvelteKit", "@remix-run/dev": "Remix",
        "remix": "Remix", "gatsby": "Gatsby", "parcel": "Parcel", "expo": "Expo",
        "@expo/cli": "Expo", "storybook": "Storybook", "@storybook/cli": "Storybook",
        "@nestjs/cli": "NestJS", "nest": "NestJS", "nodemon": "nodemon", "ts-node": "ts-node",
        "ts-node-dev": "ts-node-dev", "tsx": "tsx", "serve": "serve", "http-server": "http-server",
        "live-server": "live-server", "browser-sync": "Browsersync", "json-server": "json-server",
        "esbuild": "esbuild", "turbo": "Turborepo", "wrangler": "Wrangler", "vercel": "Vercel CLI",
        "netlify-cli": "Netlify CLI", "firebase-tools": "Firebase", "@11ty/eleventy": "Eleventy",
        "docusaurus": "Docusaurus", "@docusaurus/core": "Docusaurus", "vitepress": "VitePress",
        "rollup": "Rollup", "vitest": "Vitest", "jest": "Jest", "playwright": "Playwright",
        "@playwright/test": "Playwright", "prisma": "Prisma", "pm2": "PM2", "electron": "Electron",
        "react-native": "React Native", "metro": "Metro", "strapi": "Strapi", "@strapi/strapi": "Strapi"
    ]

    /// Tools that run another script, which is the one worth naming.
    private static let nodeWrappers: Set<String> = [
        "nodemon", "ts-node", "ts-node-dev", "tsx", "pm2", "node-dev"
    ]

    private static let nodeOptions: Set<String> = [
        "-r", "--require", "--import", "--loader", "--experimental-loader", "-e", "--eval",
        "-p", "--print", "--inspect-port", "--title", "--input-type", "-C", "--conditions",
        "--env-file", "--max-old-space-size", "--stack-size"
    ]

    private static func node(_ arguments: [String], _ context: Context) -> CommandAnalysis {
        var result = CommandAnalysis(runtime: .node)
        if arguments.contains("-e") || arguments.contains("--eval") {
            result.entryDisplay = "-e (inline code)"
            return result
        }
        // Options before the script belong to node; everything after, to the script.
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument.hasPrefix("-") {
                index += nodeOptions.contains(argument) ? 2 : 1
                continue
            }
            return script(argument, tail: Array(arguments[(index + 1)...]), base: result, context)
        }
        return result
    }

    /// A JavaScript or TypeScript entry: a file of the project's own, or a
    /// tool out of `node_modules`.
    private static func script(
        _ argument: String, tail: [String], base: CommandAnalysis, _ context: Context
    ) -> CommandAnalysis {
        var result = base
        let path = context.resolve(argument)
        let tailText = tail.prefix(3).joined(separator: " ")

        if let range = path.range(of: "/node_modules/", options: .backwards) {
            result.projectHint = String(path[..<range.lowerBound])
            let inside = path[range.upperBound...].split(separator: "/").map(String.init)
            var package = inside.first ?? ""
            if package.hasPrefix("@"), inside.count > 1 { package += "/" + inside[1] }
            if package == ".bin" { package = (path as NSString).lastPathComponent }
            result.framework = nodeTools[package] ?? package
            result.entryDisplay = ([shortToolName(package)] + (tailText.isEmpty ? [] : [tailText]))
                .joined(separator: " ")

            if nodeWrappers.contains(package) {
                let candidates = positionals(tail, withValue: ["--exec", "-x", "--watch", "-w", "--ext", "-e",
                                                               "--ignore", "-i", "--name", "-r", "--require"])
                if let inner = candidates.map(context.resolve).first(where: context.fileExists) {
                    result.entryPath = inner
                    result.entryDisplay = "\(shortToolName(package)) \((inner as NSString).lastPathComponent)"
                }
            }
            return result
        }

        // Installed globally (`/opt/homebrew/lib/node_modules` resolved above,
        // or a bin shim): name the tool, the project is the working directory.
        let name = (path as NSString).lastPathComponent
        if let tool = nodeTools[name] {
            result.framework = tool
            result.entryDisplay = ([name] + (tailText.isEmpty ? [] : [tailText])).joined(separator: " ")
            return result
        }
        result.entryPath = path
        result.entryDisplay = name
        return result
    }

    private static func shortToolName(_ package: String) -> String {
        package.split(separator: "/").last.map(String.init) ?? package
    }

    private static func denoOrBun(_ arguments: [String], _ context: Context) -> CommandAnalysis {
        var result = CommandAnalysis()
        let subcommands: Set<String> = ["run", "serve", "task", "x", "dev", "start"]
        let positional = positionals(arguments, withValue: ["--port", "--host", "--config", "-c",
                                                            "--import-map", "--env-file", "--cwd"])
        let words = positional.drop { subcommands.contains($0) }
        if let first = words.first {
            let path = context.resolve(first)
            if context.fileExists(path) {
                result.entryPath = path
                result.entryDisplay = (path as NSString).lastPathComponent
            } else {
                // `bun run dev`, `deno task start`: a script named in the project file.
                result.entryDisplay = (positional.prefix(2)).joined(separator: " ")
            }
        }
        return result
    }

    // MARK: Ruby, Java, PHP, .NET

    private static func ruby(_ arguments: [String], _ context: Context) -> CommandAnalysis {
        var result = CommandAnalysis(runtime: .ruby)
        let positional = positionals(arguments, withValue: ["-I", "-r", "-C", "-E", "-p", "-b", "--port", "--binding"])
        guard let first = positional.first else { return result }
        let path = context.resolve(first)
        let name = (path as NSString).lastPathComponent
        let tool = ["rails", "puma", "rackup", "jekyll", "unicorn", "thin", "sidekiq", "foreman"]
            .first { name == $0 }
        if let tool {
            result.framework = ["rails": "Rails", "puma": "Puma", "rackup": "Rack", "jekyll": "Jekyll",
                                "unicorn": "Unicorn", "thin": "Thin", "sidekiq": "Sidekiq",
                                "foreman": "Foreman"][tool]
            result.entryDisplay = ([tool] + positional.dropFirst().prefix(2)).joined(separator: " ")
            if path.hasSuffix("/bin/\(tool)"), context.fileExists(path) {
                result.projectHint = ((path as NSString).deletingLastPathComponent as NSString)
                    .deletingLastPathComponent
            }
        } else {
            result.entryPath = path
            result.entryDisplay = name
        }
        return result
    }

    private static func java(_ arguments: [String], _ context: Context) -> CommandAnalysis {
        var result = CommandAnalysis(runtime: .java)
        if let jar = value(of: ["-jar"], in: arguments) {
            let path = context.resolve(jar)
            result.entryPath = path
            result.entryDisplay = (path as NSString).lastPathComponent
        } else {
            let positional = positionals(arguments.filter { !$0.hasPrefix("-D") && !$0.hasPrefix("-X") },
                                         withValue: ["-cp", "-classpath", "--class-path", "-p",
                                                     "--module-path", "-m", "--module"])
            if let mainClass = value(of: ["-m", "--module"], in: arguments) ?? positional.first {
                result.entryDisplay = mainClass
            }
        }
        let joined = arguments.joined(separator: " ").lowercased()
        if joined.contains("springframework") || joined.contains("spring-boot") {
            result.framework = "Spring Boot"
        } else if joined.contains("gradle") {
            result.framework = "Gradle"
        } else if joined.contains("org.codehaus.plexus.classworlds") || joined.contains("maven") {
            result.framework = "Maven"
        }
        return result
    }

    private static func php(_ arguments: [String], _ context: Context) -> CommandAnalysis {
        var result = CommandAnalysis(runtime: .php)
        if arguments.contains("-S") {
            result.framework = "PHP built-in server"
            let root = value(of: ["-t"], in: arguments).map(context.resolve) ?? context.cwd
            if let root { result.note = "Serving \(root)" }
            result.entryDisplay = "-S " + (value(of: ["-S"], in: arguments) ?? "")
            return result
        }
        let positional = positionals(arguments, withValue: ["-c", "-d", "-t", "-f", "--host", "--port"])
        guard let first = positional.first else { return result }
        let path = context.resolve(first)
        result.entryPath = context.fileExists(path) ? path : nil
        result.entryDisplay = ([(path as NSString).lastPathComponent] + positional.dropFirst().prefix(1))
            .joined(separator: " ")
        if (path as NSString).lastPathComponent == "artisan" { result.framework = "Laravel" }
        return result
    }

    private static func dotnet(_ arguments: [String], _ context: Context) -> CommandAnalysis {
        var result = CommandAnalysis(runtime: .dotnet)
        if let dll = arguments.first(where: { $0.hasSuffix(".dll") }) {
            let path = context.resolve(dll)
            result.entryPath = path
            result.entryDisplay = (path as NSString).lastPathComponent
        } else {
            result.entryDisplay = arguments.prefix(2).joined(separator: " ")
        }
        return result
    }

    // MARK: Everything else

    /// Well-known servers, named by their executable.
    private static let services: [String: String] = [
        "postgres": "PostgreSQL", "postmaster": "PostgreSQL", "mysqld": "MySQL", "mariadbd": "MariaDB",
        "mongod": "MongoDB", "mongos": "MongoDB", "redis-server": "Redis", "valkey-server": "Valkey",
        "memcached": "Memcached", "nginx": "nginx", "httpd": "Apache", "caddy": "Caddy",
        "traefik": "Traefik", "ollama": "Ollama", "elasticsearch": "Elasticsearch",
        "rabbitmq-server": "RabbitMQ", "kafka": "Kafka", "minio": "MinIO", "influxd": "InfluxDB",
        "clickhouse": "ClickHouse", "etcd": "etcd", "consul": "Consul", "vault": "Vault",
        "nomad": "Nomad", "hugo": "Hugo", "com.docker.backend": "Docker", "vpnkit-bridge": "Docker",
        "com.docker.vpnkit": "Docker", "OrbStack Helper": "OrbStack", "limactl": "Lima",
        "sshd": "SSH", "cupsd": "Printing (CUPS)", "rapportd": "Continuity (rapportd)",
        "ControlCenter": "AirPlay Receiver", "lm studio": "LM Studio", "code-insiders": "VS Code",
        "Code Helper": "VS Code", "Code Helper (Plugin)": "VS Code"
    ]

    private static func native(
        _ executable: String, invokedName: String, _ arguments: [String], _ context: Context
    ) -> CommandAnalysis {
        var result = CommandAnalysis()
        let name = (executable as NSString).lastPathComponent
        result.framework = services[name] ?? services[invokedName]
        if executable.contains("/go-build") {
            result.runtime = .go
            result.framework = "go run"
            return result
        }
        if result.framework == "PostgreSQL", let data = value(of: ["-D"], in: arguments) {
            result.note = "Data in \(context.resolve(data))"
        }
        // A program built inside a project — `target/debug/api`,
        // `.build/release/server`, `bin/app` — is the project's own binary.
        let markers = ["/target/debug/", "/target/release/", "/.build/", "/build/", "/dist/", "/bin/", "/out/"]
        if result.framework == nil,
           !executable.hasPrefix("/System/"), !executable.hasPrefix("/usr/"),
           !executable.contains(".app/"),
           markers.contains(where: executable.contains) || executable.hasPrefix(NSHomeDirectory()) {
            result.entryPath = executable
        }
        result.entryDisplay = ([name] + arguments.dropFirst().prefix(2)).joined(separator: " ")
        return result
    }
}
