import AppKit
import SwiftUI

// MARK: - Model

/// The Ports page's state, shared with the menu bar submenu.
final class PortsModel: ObservableObject {
    @Published private(set) var ports: [ListeningPort] = []
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoaded = false
    @Published var query = ""
    @Published var message: String?
    @Published var selection = Set<ListeningPort.ID>()

    private var timer: Timer?
    private var watchers = 0

    var filtered: [ListeningPort] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return ports }
        return ports.filter {
            String($0.port).hasPrefix(trimmed) || $0.searchText.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var selected: [ListeningPort] {
        ports.filter { selection.contains($0.id) }
    }

    func refresh() {
        guard !isLoading else { return }
        isLoading = true
        Ports.list { [weak self] ports in
            guard let self else { return }
            // Unchanged lists are not republished, so an idle page does not
            // redraw its table on every tick.
            if ports != self.ports { self.ports = ports }
            isLoading = false
            hasLoaded = true
        }
    }

    /// Keeps the list current while something is showing it. Balanced with
    /// `stopWatching`; the timer runs only while at least one view watches.
    func startWatching() {
        watchers += 1
        refresh()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopWatching() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        timer?.invalidate()
        timer = nil
    }

    func stop(_ port: ListeningPort) { stop([port]) }

    /// Stops all of them after one confirmation, each the right way for
    /// whatever keeps it running.
    func stop(_ ports: [ListeningPort]) {
        PortStopFlow.stop(ports) { [weak self] message in
            self?.message = message
            self?.selection.removeAll()
            self?.refresh()
        }
    }
}

// MARK: - Actions

/// What can be done with a port, from the page or the menu alike.
enum PortActions {
    static func openInBrowser(_ port: ListeningPort) {
        let host = port.addresses.contains("*") || port.addresses.contains(where: { $0.hasPrefix("127.") })
            ? "localhost"
            : port.addresses.first.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) } ?? "localhost"
        if let url = URL(string: "http://\(host.contains(":") ? "[\(host)]" : host):\(port.port)") {
            NSWorkspace.shared.open(url)
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func reveal(_ path: String) {
        revealInFinder(URL(fileURLWithPath: path))
    }

    static func openInTerminal(_ path: String) {
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
        else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: terminal,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    /// The first code editor installed, for opening a project folder.
    static let editor: (name: String, url: URL)? = {
        let editors = ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCodeInsiders",
                       "dev.zed.Zed", "com.sublimetext.4"]
        for identifier in editors {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { continue }
            // The plain Info.plist name, not the localized one: an app's
            // translations can rename it (Cursor's English strings say
            // "Grok Build"), and the button should say what will open.
            let name = Bundle(url: url)?.infoDictionary?["CFBundleName"] as? String
                ?? url.deletingPathExtension().lastPathComponent
            return (name, url)
        }
        return nil
    }()

    static func openInEditor(_ path: String) {
        guard let editor else { return }
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: editor.url,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    /// The folder that best stands for where the code is.
    static func folder(of port: ListeningPort) -> String? {
        if let root = port.details.project?.root { return root }
        if let container = port.details.container { return container.composeDirectory }
        // A bare working folder only when it looks like somewhere code lives,
        // not a daemon's `/` or a helper's spot in ~/Library.
        return port.details.workingDirectory.flatMap { ProjectLocator.isWorthSearching($0) ? $0 : nil }
    }
}

// MARK: - Page

struct PortsView: View {
    @ObservedObject var model: PortsModel

    var body: some View {
        VStack(spacing: 0) {
            VSplitView {
                list
                    .frame(minHeight: 160, maxHeight: .infinity)
                details
                    .frame(minHeight: 200, idealHeight: 290, maxHeight: .infinity)
            }

            if model.message != nil || !model.selection.isEmpty {
                ToolActionBar {
                    if let message = model.message {
                        ToolMessage(text: message)
                    } else {
                        Text("\(model.selected.count) selected").foregroundStyle(.secondary)
                    }
                } trailing: {
                    if model.message != nil {
                        Button("Dismiss") { model.message = nil }.controlSize(.small)
                    }
                    if !model.selected.isEmpty {
                        Button(role: .destructive) {
                            model.stop(model.selected)
                        } label: {
                            Text(model.selected.count == 1 ? "Stop" : "Stop \(model.selected.count) Ports")
                        }
                        .keyboardShortcut(.delete, modifiers: .command)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                TextField("Port, project or program", text: $model.query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    model.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("The list also refreshes by itself every few seconds")
            }
        }
        .onAppear { model.startWatching() }
        .onDisappear { model.stopWatching() }
    }

    @ViewBuilder
    private var list: some View {
        if !model.hasLoaded {
            ToolProgress(text: "Listing ports…")
        } else if model.filtered.isEmpty {
            ContentUnavailableView {
                Label(model.query.isEmpty ? "Nothing Is Listening" : "No Match", systemImage: "network")
            } description: {
                Text(model.query.isEmpty
                     ? "No program of yours on this Mac is waiting for connections."
                     : "No port, project or program matches “\(model.query)”.")
            }
            .fillsToolArea()
        } else {
            Table(model.filtered, selection: $model.selection) {
                TableColumn("Port") { port in
                    Text(String(port.port))
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                }
                .width(62)
                TableColumn("Program") { port in
                    HStack(spacing: 7) {
                        ProcessIcon(pid: port.pid)
                        Text(port.details.appName ?? port.command)
                        if let tag = port.details.analysis.framework ?? port.details.analysis.runtime?.rawValue {
                            ToolTag(text: tag, color: .accentColor)
                        }
                    }
                    .help(port.details.executable ?? port.command)
                }
                .width(min: 140, ideal: 190)
                TableColumn("Project & File") { port in
                    Text(port.summary)
                        .foregroundStyle(port.details.project == nil && port.details.container == nil
                                         ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(port.details.analysis.entryPath ?? port.details.project?.root ?? port.summary)
                }
                .width(min: 160, ideal: 260)
                TableColumn("Reach") { port in
                    Label(port.isLocalOnly ? "This Mac" : "Network",
                          systemImage: port.isLocalOnly ? "laptopcomputer" : "wifi")
                        .foregroundStyle(port.isLocalOnly ? Color.secondary : Color.orange)
                        .help(port.addresses.joined(separator: ", "))
                }
                .width(min: 86, ideal: 96)
                TableColumn("PID") { port in
                    Text(String(port.pid)).monospacedDigit().foregroundStyle(.secondary)
                }
                .width(56)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
            .contextMenu(forSelectionType: ListeningPort.ID.self) { ids in
                let chosen = model.ports.filter { ids.contains($0.id) }
                if chosen.count == 1, let port = chosen.first {
                    PortMenuContent(port: port, model: model)
                } else if chosen.count > 1 {
                    Button("Stop \(chosen.count) Ports…") { model.stop(chosen) }
                }
            } primaryAction: { ids in
                if let id = ids.first, let port = model.ports.first(where: { $0.id == id }) {
                    PortActions.openInBrowser(port)
                }
            }
        }
    }

    @ViewBuilder
    private var details: some View {
        if model.selected.count == 1, let port = model.selected.first {
            PortDetailView(port: port, model: model)
        } else if model.selected.count > 1 {
            VStack(spacing: 8) {
                Text("\(model.selected.count) ports selected").font(.headline)
                Text(model.selected.map { String($0.port) }.joined(separator: ", "))
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button(role: .destructive) {
                    model.stop(model.selected)
                } label: {
                    Text("Stop \(model.selected.count) Ports…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "sidebar.squares.left")
                    .font(.system(size: 22))
                    .foregroundStyle(.tertiary)
                Text("Select a port to see the project, file and command behind it. "
                    + "⌘-click or ⇧-click to select several and stop them together.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Text("Double-click a port to open it in the browser.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        }
    }
}

/// The right-click menu of a row.
private struct PortMenuContent: View {
    let port: ListeningPort
    let model: PortsModel

    var body: some View {
        Button("Open in Browser") { PortActions.openInBrowser(port) }
        if let folder = PortActions.folder(of: port) {
            Button("Reveal Project in Finder") { PortActions.reveal(folder) }
            if let editor = PortActions.editor {
                Button("Open Project in \(editor.name)") { PortActions.openInEditor(folder) }
            }
        }
        if let entry = port.details.analysis.entryPath {
            Button("Reveal File in Finder") { PortActions.reveal(entry) }
        }
        Divider()
        Button("Copy Command") { PortActions.copy(port.details.commandLine) }
            .disabled(port.details.arguments.isEmpty)
        Button("Copy URL") { PortActions.copy("http://localhost:\(port.port)") }
        Button("Copy PID") { PortActions.copy(String(port.pid)) }
        Divider()
        Button("Stop \(port.command)…") { model.stop(port) }
    }
}

// MARK: - Details

private struct PortDetailView: View {
    let port: ListeningPort
    let model: PortsModel

    private var details: ProcessDetails { port.details }

    var body: some View {
        Form {
            Section {
                header
            }

            if details.project != nil || details.container != nil || details.analysis.entryPath != nil {
                Section("Code") {
                    if let project = details.project {
                        row("Project") {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(project.name).fontWeight(.medium)
                                    if let kind = project.kind { ToolTag(text: kind) }
                                    if let branch = project.gitBranch {
                                        Label(branch, systemImage: "arrow.triangle.branch")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                pathText(project.root)
                            }
                        } actions: {
                            folderButtons(project.root)
                        }
                    }
                    if let container = details.container {
                        row("Container") {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(container.name).fontWeight(.medium)
                                Text(container.image).font(.caption).foregroundStyle(.secondary)
                                if let compose = container.composeProject {
                                    Text("Compose project “\(compose)”").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } actions: {
                            if let directory = container.composeDirectory { folderButtons(directory) }
                        }
                    }
                    if let entry = details.analysis.entryPath {
                        row("File") {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(details.relativeEntry ?? (entry as NSString).lastPathComponent)
                                    .font(.system(.body, design: .monospaced))
                                pathText(entry)
                            }
                        } actions: {
                            Button("Reveal") { PortActions.reveal(entry) }
                        }
                    }
                }
            }

            Section("Process") {
                if let running = details.analysis.entryDisplay {
                    textRow("Running", running, monospaced: true)
                }
                if !details.arguments.isEmpty {
                    row("Command") {
                        Text(details.commandLine)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(4)
                    } actions: {
                        Button("Copy") { PortActions.copy(details.commandLine) }
                    }
                }
                if let cwd = details.workingDirectory {
                    textRow("Working folder", cwd, monospaced: true)
                }
                if let runtime = details.analysis.runtime {
                    textRow("Runtime", [runtime.rawValue, details.analysis.runtimeVersion]
                        .compactMap { $0 }.joined(separator: " "))
                }
                if let venv = details.virtualEnvironment {
                    textRow("Environment", venv, monospaced: true)
                }
                if let name = details.environmentName {
                    textRow("Mode", name)
                }
                if let note = details.analysis.note {
                    textRow("Note", note)
                }
                if let chain = details.launchChain {
                    textRow("Started from", chain)
                }
                if let start = details.startDate {
                    textRow("Started", Self.started(start))
                }
                if let memory = details.residentBytes {
                    textRow("Usage", "\(formattedBytes(Int64(memory))) memory"
                        + (details.cpuSeconds.map { " · \(Self.cpu($0)) CPU" } ?? ""))
                }
                if let executable = details.executable {
                    textRow("Executable", executable, monospaced: true)
                }
                if details.isRestricted {
                    Text("macOS does not show the details of another user's processes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Network") {
                textRow("Listening on", port.addresses.map { "\($0):\(port.port)" }.joined(separator: ", "),
                        monospaced: true)
                textRow("Reachable from", port.isLocalOnly
                        ? "This Mac only"
                        : "Other devices on the network too")
                textRow("PID", ([String(port.pid)] + (details.parentPID > 1 ? ["parent \(details.parentPID)"] : []))
                    .joined(separator: " · "))
                if !port.workerPIDs.isEmpty {
                    textRow("Workers", port.workerPIDs.map(String.init).joined(separator: ", "))
                }
                if !port.user.isEmpty { textRow("User", port.user) }
            }
        }
        .formStyle(.grouped)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            ProcessIcon(pid: port.pid, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Port " + String(port.port)).font(.headline)
                    Text("·").foregroundStyle(.tertiary)
                    Text(details.appName ?? port.command).font(.headline)
                    if let framework = details.analysis.framework {
                        ToolTag(text: framework, color: .accentColor)
                    }
                }
                Text(port.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                PortActions.openInBrowser(port)
            } label: {
                Label("Open", systemImage: "safari")
            }
            Button(role: .destructive) {
                model.stop(port)
            } label: {
                Label("Stop", systemImage: "stop.circle")
            }
        }
    }

    @ViewBuilder
    private func folderButtons(_ path: String) -> some View {
        Button("Reveal") { PortActions.reveal(path) }
        Button("Terminal") { PortActions.openInTerminal(path) }
        if let editor = PortActions.editor {
            Button(editor.name) { PortActions.openInEditor(path) }
        }
    }

    private func pathText(_ path: String) -> some View {
        Text(Self.abbreviated(path))
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(path)
    }

    private func row<Content: View, Actions: View>(
        _ title: String,
        @ViewBuilder content: () -> Content,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        LabeledContent(title) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                content().frame(maxWidth: .infinity, alignment: .leading)
                actions().controlSize(.small)
            }
        }
    }

    private func textRow(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        LabeledContent(title) {
            Text(value)
                .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .lineLimit(3)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private static func started(_ date: Date) -> String {
        let relative = RelativeDateTimeFormatter()
        relative.unitsStyle = .full
        let absolute = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated,
                                      time: .shortened)
        return "\(relative.localizedString(for: date, relativeTo: Date())) (\(absolute))"
    }

    private static func cpu(_ seconds: Double) -> String {
        if seconds < 60 { return String(format: "%.1f s", seconds) }
        let minutes = Int(seconds) / 60
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// The icon of the app behind a process, or a terminal for a command-line one.
struct ProcessIcon: View {
    let pid: Int32
    var size: CGFloat = 16

    var body: some View {
        if let icon = NSRunningApplication(processIdentifier: pid)?.icon {
            Image(nsImage: icon).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: size * 0.75))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }
}
