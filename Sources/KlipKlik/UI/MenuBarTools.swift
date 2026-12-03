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
    /// Ports ticked in the menu, kept across rebuilds while it is open.
    private var portSelection = Set<ListeningPort.ID>()
    private var portRows: [PortCheckRowView] = []
    private var stopSelectedItem: NSMenuItem?
    private var selectAllItem: KeepOpenItem?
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
        return [String(model.hasLoaded)] + model.ports.prefix(40).map { "\($0.id) \($0.summary)" }
    }

    /// A checklist: click ports to tick them — the menu stays open — then
    /// stop them together. Hovering a row shows everything about it.
    private func buildPorts(_ menu: NSMenu) {
        portsSignature = portsMenuSignature()
        let model = tools.ports
        portRows = []
        portSelection.formIntersection(model.ports.map(\.id))

        if !model.hasLoaded {
            menu.addItem(note("Listing ports…"))
        } else if model.ports.isEmpty {
            menu.addItem(note("Nothing is listening"))
        } else {
            for port in model.ports.prefix(40) {
                let row = PortCheckRowView(port: port, isChecked: portSelection.contains(port.id)) { [weak self] checked in
                    if checked { self?.portSelection.insert(port.id) } else { self?.portSelection.remove(port.id) }
                    self?.updatePortActions()
                }
                let item = NSMenuItem(title: "\(port.port) \(port.summary)", action: nil, keyEquivalent: "")
                item.view = row
                item.toolTip = Self.portTooltip(port)
                row.toolTip = item.toolTip
                portRows.append(row)
                menu.addItem(item)
            }
            if model.ports.count > 40 {
                menu.addItem(note("\(model.ports.count - 40) more in Settings"))
            }

            menu.addItem(.separator())
            let stop = ActionItem(title: "", symbol: "stop.circle") { [weak self] in
                guard let self else { return }
                let chosen = tools.ports.ports.filter { self.portSelection.contains($0.id) }
                portSelection.removeAll()
                tools.ports.stop(chosen)
            }
            stopSelectedItem = stop
            menu.addItem(stop)
            let toggleAll = KeepOpenItem(title: "Select All", symbol: "checklist", isEnabled: true) { [weak self] in
                guard let self else { return }
                let everything = Set(portRows.map(\.port.id))
                portSelection = portSelection == everything ? [] : everything
                for row in portRows { row.isChecked = portSelection.contains(row.port.id) }
                updatePortActions()
            }
            selectAllItem = toggleAll
            menu.addItem(toggleAll)
            updatePortActions()
        }

        menu.addItem(.separator())
        menu.addItem(ActionItem(title: "Open Ports…", symbol: "macwindow") { [weak self] in self?.openPage?(.ports) })
    }

    /// The Stop and Select All rows follow the ticks, live, menu still open.
    private func updatePortActions() {
        let count = portSelection.count
        stopSelectedItem?.title = count == 0 ? "Tick ports to stop them"
            : count == 1 ? "Stop 1 Port…" : "Stop \(count) Ports…"
        stopSelectedItem?.isEnabled = count > 0
        let all = !portRows.isEmpty && count == portRows.count
        selectAllItem?.setTitle(all ? "Select None" : "Select All")
    }

    /// Everything about a port, for the tooltip of its row.
    static func portTooltip(_ port: ListeningPort) -> String {
        let details = port.details
        var lines = ["Port \(port.port) · \(details.appName ?? port.command) · PID \(port.pid)"]
        if let container = details.container { lines.append("Container: \(container.name) (\(container.image))") }
        if let project = details.project {
            lines.append("Project: \(project.name)" + (project.gitBranch.map { " (\($0))" } ?? ""))
            lines.append("Folder: \(abbreviated(project.root))")
        } else if let folder = PortActions.folder(of: port) {
            lines.append("Folder: \(abbreviated(folder))")
        }
        if let entry = details.relativeEntry ?? details.analysis.entryPath.map(abbreviated) {
            lines.append("File: \(entry)")
        }
        if let framework = details.analysis.framework ?? details.analysis.runtime?.rawValue {
            lines.append("Runs: \(framework)" + (details.analysis.runtimeVersion.map { " \($0)" } ?? ""))
        }
        if !details.arguments.isEmpty { lines.append("Command: \(clipped(details.commandLine, 120))") }
        if let start = details.startDate {
            lines.append("Up \(uptime(since: start))"
                + (details.residentBytes.map { " · \(formattedBytes(Int64($0)))" } ?? ""))
        }
        lines.append(port.isLocalOnly ? "Reachable from this Mac only" : "Reachable from the network")
        return lines.joined(separator: "\n")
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

    func setTitle(_ title: String) {
        self.title = title
        (view as? KeepOpenRowView)?.title = title
    }
}

private final class KeepOpenRowView: NSView {
    var title: String { didSet { needsDisplay = true } }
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

/// One port in the menu's checklist. Clicking ticks it without closing the
/// menu, like a checkbox, so several can be chosen and stopped at once.
final class PortCheckRowView: NSView {
    let port: ListeningPort
    var isChecked: Bool { didSet { needsDisplay = true } }
    private let onToggle: (Bool) -> Void

    private static let height: CGFloat = 24
    private static let checkX: CGFloat = 14
    private static let portX: CGFloat = 38
    private static let titleX: CGFloat = 92
    private static let font = NSFont.menuFont(ofSize: 0)
    private static let portFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
    private static let tagFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)

    /// The program kind shown on the right: "Uvicorn", "Docker", "Python".
    private var kindLabel: String? {
        port.details.analysis.framework ?? port.details.analysis.runtime?.rawValue
    }

    init(port: ListeningPort, isChecked: Bool, onToggle: @escaping (Bool) -> Void) {
        self.port = port
        self.isChecked = isChecked
        self.onToggle = onToggle
        let titleWidth = (port.summary as NSString).size(withAttributes: [.font: Self.font]).width
        let tagWidth = ((port.details.analysis.framework ?? port.details.analysis.runtime?.rawValue ?? "") as NSString)
            .size(withAttributes: [.font: Self.tagFont]).width
        let width = min(560, max(300, Self.titleX + titleWidth + 28 + tagWidth + 16))
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        autoresizingMask = [.width]
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel("Port \(port.port), \(port.summary)")
    }

    required init?(coder: NSCoder) { nil }

    private var isHighlighted: Bool { enclosingMenuItem?.isHighlighted == true }

    override func draw(_ dirtyRect: NSRect) {
        let highlighted = isHighlighted
        if highlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 5, yRadius: 5).fill()
        }
        let primary: NSColor = highlighted ? .selectedMenuItemTextColor : .labelColor
        let secondary: NSColor = highlighted ? .selectedMenuItemTextColor.withAlphaComponent(0.8) : .secondaryLabelColor

        let symbolName = isChecked ? "checkmark.circle.fill" : "circle"
        let symbolColor: NSColor = highlighted ? .selectedMenuItemTextColor
            : isChecked ? .controlAccentColor : .tertiaryLabelColor
        if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
                .applying(.init(paletteColors: [symbolColor]))) {
            let size = symbol.size
            symbol.draw(in: NSRect(x: Self.checkX + (16 - size.width) / 2, y: (bounds.height - size.height) / 2,
                                   width: size.width, height: size.height))
        }

        func draw(_ text: String, font: NSFont, color: NSColor, x: CGFloat, maxX: CGFloat, alignRight: Bool = false) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            style.alignment = alignRight ? .right : .left
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
            let height = (text as NSString).size(withAttributes: attributes).height
            (text as NSString).draw(in: NSRect(x: x, y: (bounds.height - height) / 2, width: max(0, maxX - x), height: height),
                                    withAttributes: attributes)
        }

        draw(String(port.port), font: Self.portFont, color: primary, x: Self.portX, maxX: Self.titleX - 6)
        var titleEnd = bounds.width - 16
        if let tag = kindLabel {
            let tagWidth = (tag as NSString).size(withAttributes: [.font: Self.tagFont]).width
            draw(tag, font: Self.tagFont, color: secondary, x: bounds.width - 16 - tagWidth, maxX: bounds.width - 16)
            titleEnd -= tagWidth + 14
        }
        draw(port.summary, font: Self.font, color: primary, x: Self.titleX, maxX: titleEnd)
    }

    override func mouseUp(with event: NSEvent) {
        isChecked.toggle()
        onToggle(isChecked)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
