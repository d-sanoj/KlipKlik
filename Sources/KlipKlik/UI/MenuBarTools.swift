import AppKit
import Combine

/// The Mac tools as live submenus of the menu bar menu.
///
/// Each submenu fills itself when it opens and keeps itself current while it
/// is open: a port that appears, an update that lands all show up without
/// reopening it. The everyday action is one click — update a package, open
/// or stop a port — and anything that needs a closer look hands over to the
/// matching Settings page.
///
/// Everything goes through `ToolsModel.shared`, the same state the Settings
/// pages show, so a scan started here is the one waiting there.
final class MenuBarTools: NSObject, NSMenuDelegate {
    /// Opens the KlipKlik window on a page.
    var openPage: ((SettingsPage) -> Void)?

    private let tools = ToolsModel.shared
    private let homebrew = Homebrew.shared

    private let homebrewMenu = NSMenu()
    private let portsMenu = NSMenu()
    private var homebrewItem: NSMenuItem?
    private var portsSignature: [String]?
    private var portsNeedFreshRows = false
    /// Submenus on screen right now, so changes rebuild only what is visible.
    private var openMenus = Set<ObjectIdentifier>()
    private var cancellables = Set<AnyCancellable>()

    private static let rowFont = NSFont.menuFont(ofSize: 0)

    override init() {
        super.init()
        for menu in [homebrewMenu, portsMenu] {
            menu.delegate = self
            menu.autoenablesItems = false
        }

        // Rebuild an open submenu when what it shows changes. Hopped to the
        // next turn: `objectWillChange` fires before the value has actually
        // changed. On the main *dispatch queue*, not `RunLoop.main`: the run
        // loop scheduler only runs in the default mode, and an open menu runs
        // the event-tracking mode — so the menu you are looking at never
        // updated.
        let changes: [AnyPublisher<Void, Never>] = [
            tools.ports.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            homebrew.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(changes)
            .debounce(for: .milliseconds(60), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.rebuildOpenMenus() }
            .store(in: &cancellables)
    }

    /// Adds the Mac Tools rows to `menu`.
    func install(into menu: NSMenu) {
        add("Ports", symbol: "network", submenu: portsMenu, to: menu)
        homebrewItem = add("Homebrew", symbol: "shippingbox", submenu: homebrewMenu, to: menu)
    }

    /// The parent row's title, with the number of updates waiting. Called as
    /// the top-level menu opens.
    func refreshTitles() {
        let count = homebrew.outdated.count
        homebrewItem?.title = count > 0 ? "Homebrew (\(count) update\(count == 1 ? "" : "s"))" : "Homebrew"
    }

    @discardableResult
    private func add(_ title: String, symbol: String, submenu: NSMenu, to menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.submenu = submenu
        return item
    }

    /// Pops one submenu up on its own at `point`, and closes it after a few
    /// seconds — for looking at a submenu from a script during development,
    /// where opening the real menu would need a click.
    func popUpForPreview(_ name: String, at point: NSPoint) {
        let menus = ["homebrew": homebrewMenu, "ports": portsMenu]
        guard let menu = menus[name] else { return }
        // A timer in the common modes, which run while the menu tracks.
        let close = Timer(timeInterval: 16, repeats: false) { _ in menu.cancelTracking() }
        RunLoop.main.add(close, forMode: .common)
        menu.popUp(positioning: nil, at: point, in: nil)
    }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        openMenus.insert(ObjectIdentifier(menu))
        // Starting work is done here, once per opening, not on every rebuild.
        switch menu {
        case homebrewMenu:
            if homebrew.installed.isEmpty, Homebrew.isInstalled { homebrew.check(refresh: false) }
        case portsMenu:
            // Once per opening, not on a timer: rebuilding the menu would
            // close a port's submenu while it is being read.
            // The scan this starts replaces figures from the last opening.
            portsNeedFreshRows = true
            tools.ports.refresh()
        default: break
        }
        rebuild(menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        openMenus.remove(ObjectIdentifier(menu))
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuild(menu)
    }

    private func rebuildOpenMenus() {
        for menu in [homebrewMenu, portsMenu] where openMenus.contains(ObjectIdentifier(menu)) {
            // Memory and CPU figures change on every scan; the menu shows
            // neither, so it is rebuilt only when its rows would differ.
            if menu === portsMenu {
                guard portsNeedFreshRows || portsMenuSignature() != portsSignature else { continue }
                if !tools.ports.isLoading { portsNeedFreshRows = false }
            }
            rebuild(menu)
        }
    }

    private func rebuild(_ menu: NSMenu) {
        menu.removeAllItems()
        switch menu {
        case homebrewMenu: buildHomebrew(menu)
        case portsMenu: buildPorts(menu)
        default: break
        }
    }

    // MARK: Homebrew

    private func buildHomebrew(_ menu: NSMenu) {
        guard Homebrew.isInstalled else {
            menu.addItem(note("Homebrew is not installed"))
            return
        }

        if homebrew.isChecking, homebrew.outdated.isEmpty {
            menu.addItem(note("Checking for updates…"))
        } else if homebrew.outdated.isEmpty {
            menu.addItem(note("Everything is up to date"))
        } else {
            let updatingAll = homebrew.busy.contains(Homebrew.allID)
            for package in homebrew.outdated {
                let busy = updatingAll || homebrew.busy.contains(package.id)
                let item = ActionItem(
                    title: package.name,
                    symbol: package.isCask ? "macwindow" : "terminal"
                ) { [weak self] in
                    self?.homebrew.upgrade([package])
                }
                item.attributedTitle = Self.row(
                    busy ? "Updating \(package.name)…" : package.name,
                    trailing: "\(package.installed) → \(package.latest)"
                )
                item.isEnabled = !busy && !package.pinned
                item.toolTip = package.pinned ? "Pinned in Homebrew" : "Update \(package.name)"
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let all = ActionItem(title: "Update All (\(homebrew.outdated.count))") { [weak self] in
                self?.homebrew.upgrade()
            }
            all.isEnabled = !homebrew.isWorking && !homebrew.isChecking
            menu.addItem(all)
        }

        if let result = homebrew.lastResult {
            menu.addItem(.separator())
            menu.addItem(note(result))
        }

        menu.addItem(.separator())
        menu.addItem(KeepOpenItem(
            title: homebrew.isChecking ? "Checking…" : "Check for Updates",
            symbol: "arrow.clockwise",
            isEnabled: !homebrew.isChecking && !homebrew.isWorking
        ) { [weak self] in
            self?.homebrew.check(refresh: true)
        })
        menu.addItem(ActionItem(title: "Open Homebrew…") { [weak self] in self?.openPage?(.homebrew) })
    }

    // MARK: Ports

    /// What the Ports menu shows, to tell a real change from a re-measure.
    private func portsMenuSignature() -> [String] {
        let model = tools.ports
        return [String(model.hasLoaded)] + model.ports.prefix(30).map { "\($0.id) \($0.summary)" }
    }

    private func buildPorts(_ menu: NSMenu) {
        portsSignature = portsMenuSignature()
        let model = tools.ports
        if !model.hasLoaded {
            menu.addItem(note("Listing ports…"))
        } else if model.ports.isEmpty {
            menu.addItem(note("Nothing is listening"))
        } else {
            for port in model.ports.prefix(30) {
                let item = NSMenuItem(title: port.command, action: nil, keyEquivalent: "")
                item.image = Self.processIcon(port.pid)
                item.attributedTitle = Self.portRow(port)
                item.toolTip = port.details.commandLine.isEmpty ? nil : port.details.commandLine
                item.submenu = portSubmenu(port)
                menu.addItem(item)
            }
            if model.ports.count > 30 {
                menu.addItem(note("\(model.ports.count - 30) more in Settings"))
            }
        }

        menu.addItem(.separator())
        menu.addItem(ActionItem(title: "Open Ports…") { [weak self] in self?.openPage?(.ports) })
    }

    /// Everything about one port, then what can be done with it.
    private func portSubmenu(_ port: ListeningPort) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let details = port.details

        var facts: [String] = []
        if let container = details.container {
            facts.append("Container: \(container.name) (\(container.image))")
        }
        if let project = details.project {
            facts.append("Project: \(project.name)" + (project.gitBranch.map { " on \($0)" } ?? ""))
            facts.append(Self.abbreviated(project.root))
        }
        if let entry = details.relativeEntry ?? details.analysis.entryPath.map(Self.abbreviated) {
            facts.append("File: \(entry)")
        }
        if let running = details.analysis.entryDisplay {
            facts.append("Running: \(Self.clipped(running, 60))")
        }
        if details.project == nil, let cwd = details.workingDirectory, cwd != "/" {
            facts.append("Folder: \(Self.abbreviated(cwd))")
        }
        if let framework = details.analysis.framework {
            facts.append([framework, details.analysis.runtime?.rawValue, details.analysis.runtimeVersion]
                .compactMap { $0 }.joined(separator: " · "))
        }
        if let venv = details.virtualEnvironment {
            facts.append("Environment: \(Self.abbreviated(venv))")
        }
        if !details.arguments.isEmpty {
            facts.append("Command: \(Self.clipped(details.commandLine, 70))")
        }
        if let chain = details.launchChain {
            facts.append("Started from \(Self.clipped(chain, 50))")
        }
        if let start = details.startDate {
            facts.append("Running for \(Self.uptime(since: start))"
                + (details.residentBytes.map { " · \(formattedBytes(Int64($0))) memory" } ?? ""))
        }
        facts.append("PID \(port.pid)" + (port.workerPIDs.isEmpty ? "" : " + \(port.workerPIDs.count) workers")
            + " · " + (port.isLocalOnly ? "This Mac only" : "Reachable from the network"))
        for fact in facts { submenu.addItem(note(fact)) }

        submenu.addItem(.separator())
        submenu.addItem(ActionItem(title: "Open in Browser", symbol: "safari") { PortActions.openInBrowser(port) })
        if let folder = PortActions.folder(of: port) {
            submenu.addItem(ActionItem(title: "Reveal Project in Finder", symbol: "folder") {
                PortActions.reveal(folder)
            })
            if let editor = PortActions.editor {
                submenu.addItem(ActionItem(title: "Open in \(editor.name)", symbol: "chevron.left.forwardslash.chevron.right") {
                    PortActions.openInEditor(folder)
                })
            }
        }
        if !details.arguments.isEmpty {
            submenu.addItem(ActionItem(title: "Copy Command", symbol: "doc.on.doc") {
                PortActions.copy(details.commandLine)
            })
        }
        submenu.addItem(ActionItem(title: "Show Details…", symbol: "info.circle") { [weak self] in
            self?.tools.ports.selection = port.id
            self?.openPage?(.ports)
        })
        submenu.addItem(.separator())
        submenu.addItem(ActionItem(title: "Stop \(port.command)…", symbol: "stop.circle") { [weak self] in
            self?.tools.ports.stop(port)
        })
        return submenu
    }

    /// A port's row, readable without opening anything:
    ///
    ///     8000   Python · Uvicorn                      This Mac
    ///            billing-api · app/main.py  ⎇ feature/invoices
    ///            ~/code/billing-api · up 2 h 5 min · 142 MB
    static func portRow(_ port: ListeningPort) -> NSAttributedString {
        let details = port.details
        var program = [details.appName ?? port.command]
        if let kind = details.analysis.framework ?? details.analysis.runtime?.rawValue,
           kind.caseInsensitiveCompare(program[0]) != .orderedSame {
            program.append(kind)
        }
        let text = NSMutableAttributedString(attributedString: row(
            String(port.port), clipped(program.joined(separator: " · "), 30),
            trailing: port.isLocalOnly ? "This Mac" : "Network"
        ))

        var what = clipped(port.summary, 52)
        if let branch = details.project?.gitBranch { what += "   ⎇ " + clipped(branch, 24) }
        var meta: [String] = []
        if let folder = PortActions.folder(of: port) { meta.append(clipped(abbreviated(folder), 42)) }
        if let start = details.startDate { meta.append("up " + uptime(since: start)) }
        if let memory = details.residentBytes { meta.append(formattedBytes(Int64(memory))) }

        let indent = NSMutableParagraphStyle()
        indent.firstLineHeadIndent = 58
        indent.headIndent = 58
        indent.lineBreakMode = .byTruncatingMiddle
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        for (line, color) in [(what, NSColor.secondaryLabelColor), (meta.joined(separator: " · "), .tertiaryLabelColor)]
        where !line.isEmpty {
            text.append(NSAttributedString(string: "\n" + line, attributes: [
                .font: small, .foregroundColor: color, .paragraphStyle: indent
            ]))
        }
        return text
    }

    /// "4 min", "2 h 5 min", "3 d 4 h".
    static func uptime(since start: Date, now: Date = Date()) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(start) / 60))
        if minutes < 1 { return "under a minute" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours) h" : "\(hours) h \(minutes % 60) min" }
        return hours % 24 == 0 ? "\(hours / 24) d" : "\(hours / 24) d \(hours % 24) h"
    }

    private static func clipped(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    private static func abbreviated(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: Pieces

    /// A greyed-out line of information.
    private func note(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// A row with a right-aligned last column: "Claude ……… 688 MB". With a
    /// `middle`, the first column is a fixed-width one (a port number) and
    /// the middle starts at the same place on every row.
    static func row(
        _ leading: String, _ middle: String? = nil, trailing: String, dim: Bool = false
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        var stops = [NSTextTab(textAlignment: .right, location: 300)]
        if middle != nil { stops.insert(NSTextTab(textAlignment: .left, location: 58), at: 0) }
        style.tabStops = stops
        let first = middle.map { leading + "\t" + $0 } ?? leading
        let text = NSMutableAttributedString(
            string: first + "\t",
            attributes: [
                .font: rowFont,
                .paragraphStyle: style,
                .foregroundColor: dim ? NSColor.secondaryLabelColor : NSColor.labelColor
            ]
        )
        text.append(NSAttributedString(
            string: trailing,
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: rowFont.pointSize, weight: .regular),
                .paragraphStyle: style,
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        ))
        if middle != nil {
            // Digits of equal width, so the numbers line up as a column too.
            text.addAttribute(
                .font,
                value: NSFont.monospacedDigitSystemFont(ofSize: rowFont.pointSize, weight: .regular),
                range: NSRange(location: 0, length: (leading as NSString).length)
            )
        }
        return text
    }

    /// The app's icon when the process is an app, otherwise a terminal symbol
    /// at the same size — every row gets an icon, so every title starts in
    /// the same place.
    private static func processIcon(_ pid: Int32) -> NSImage {
        if let app = NSRunningApplication(processIdentifier: pid),
           app.bundleURL?.pathExtension == "app",
           let icon = app.icon {
            return small(icon)
        }
        return symbolIcon("terminal")
    }

    /// An SF Symbol drawn into a 16 × 16 template image, the size app icons
    /// get in these menus.
    static func symbolIcon(_ name: String) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        else { return NSImage(size: size) }
        let image = NSImage(size: size, flipped: false) { rect in
            let fit = symbol.size
            let origin = NSPoint(x: (rect.width - fit.width) / 2, y: (rect.height - fit.height) / 2)
            symbol.draw(in: NSRect(origin: origin, size: fit))
            return true
        }
        image.isTemplate = true
        return image
    }

    /// An app icon at menu size, copied so the shared image keeps its size.
    private static func small(_ image: NSImage) -> NSImage {
        let copy = image.copy() as? NSImage ?? image
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
}

/// A menu row that runs a closure — the menu's rows come and go with the data,
/// and a selector per row would need somewhere to keep each row's payload.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, symbol: String? = nil, image: NSImage? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        self.image = image ?? symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func run() {
        // After the menu has closed, so an alert it raises is not fighting
        // the menu's own tracking.
        DispatchQueue.main.async { [handler] in handler() }
    }
}

/// A menu row that does its work *without* closing the menu.
///
/// Ordinary menu rows close the menu when chosen. For "Scan Again" and "Check
/// for Updates" that throws away the very thing being waited for, so these are
/// drawn as a view — macOS leaves the menu open when a row's own view handles
/// the click — and the menu rebuilds in place as the answer arrives.
final class KeepOpenItem: NSMenuItem {
    init(title: String, symbol: String, isEnabled: Bool, action: @escaping () -> Void) {
        super.init(title: title, action: nil, keyEquivalent: "")
        self.isEnabled = isEnabled
        view = KeepOpenRowView(title: title, symbol: symbol, isEnabled: isEnabled, action: action)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

private final class KeepOpenRowView: NSView {
    private let title: String
    private let symbolName: String
    private let isEnabled: Bool
    private let action: () -> Void

    /// Where the system draws a row's image and title, measured off real
    /// menus: titles sit at `imageX` in a menu without images, and move to
    /// `titleX` once rows carry them.
    private static let imageX: CGFloat = 16
    private static let titleX: CGFloat = 38
    private static let height: CGFloat = 24

    init(title: String, symbol: String, isEnabled: Bool, action: @escaping () -> Void) {
        self.title = title
        self.symbolName = symbol
        self.isEnabled = isEnabled
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: Self.height))
        autoresizingMask = [.width]
    }

    required init?(coder: NSCoder) { nil }

    private var isHighlighted: Bool { isEnabled && enclosingMenuItem?.isHighlighted == true }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
        let color: NSColor = !isEnabled
            ? .disabledControlTextColor
            : isHighlighted ? .selectedMenuItemTextColor : .labelColor

        // Match the neighbours: an icon column only when the other rows
        // have one, otherwise the title starts where theirs do.
        let siblingsHaveImages = enclosingMenuItem?.menu?.items.contains { $0.image != nil } ?? false
        var textX = Self.imageX
        if siblingsHaveImages,
           let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
               .withSymbolConfiguration(
                   NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
                       .applying(.init(paletteColors: [color]))
               ) {
            let size = symbol.size
            symbol.draw(in: NSRect(
                x: Self.imageX + (16 - size.width) / 2,
                y: (bounds.height - size.height) / 2,
                width: size.width, height: size.height
            ))
            textX = Self.titleX
        }

        let font = NSFont.menuFont(ofSize: 0)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textHeight = (title as NSString).size(withAttributes: attributes).height
        (title as NSString).draw(
            at: NSPoint(x: textX, y: (bounds.height - textHeight) / 2),
            withAttributes: attributes
        )
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        action()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
