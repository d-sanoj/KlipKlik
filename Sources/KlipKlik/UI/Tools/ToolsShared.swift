import AppKit
import SwiftUI

/// The tools' state — scans, lists, work in progress. One copy for the whole
/// app, shared by the Settings pages and the menu bar submenus, so a scan
/// started in one shows in the other and they can never disagree.
final class ToolsModel: ObservableObject {
    static let shared = ToolsModel()

    let ports = PortsModel()
}

// MARK: - Shared pieces

/// "12.4 MB", or "—" when not measured.
func formattedBytes(_ bytes: Int64?) -> String {
    guard let bytes else { return "—" }
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    // "0 KB", not "Zero KB": a column of figures should stay figures.
    formatter.allowsNonnumericFormatting = false
    return formatter.string(fromByteCount: bytes)
}

/// The strip along the bottom of a tool page: what is selected, and the one
/// action that acts on it. Sits on the window's bar material, like the
/// bottom bar of Finder or Mail.
struct ToolActionBar<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            leading
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

/// A message line under a tool, shown after an action finishes.
struct ToolMessage: View {
    let text: String?

    var body: some View {
        if let text {
            Label(text, systemImage: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }
}

extension View {
    /// Takes all the room between a tool page's top and bottom bars, whatever
    /// is showing — a table, a progress spinner or an empty state. Without
    /// it, a short empty state lets the whole column shrink and centre, and
    /// the filter bar above it jumps to the middle of the window.
    func fillsToolArea() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// "Scanning…" in the middle of the page.
struct ToolProgress: View {
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.regular)
            Text(text).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A small rounded tag: "Maybe", "System", "Open now".
struct ToolTag: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

extension ToolsAlert {
    /// Any number of buttons; `handler` gets which was chosen.
    static func ask(_ alert: NSAlert, handler: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            alert.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(FloatingAlert.run(alert))
        }
    }

    /// Reports how an action started from the menu bar went — the menu has
    /// closed by then, so there is nowhere else to say it.
    static func inform(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        ask(alert) { _ in }
    }
}

/// Stopping ports from the page or the menu: one confirmation for however
/// many were chosen, then the follow-ups — force what lingered, the password
/// route for another user's processes — and one line saying how it went.
enum PortStopFlow {
    static func stop(_ ports: [ListeningPort], done: @escaping (String) -> Void) {
        guard !ports.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let targets = PortStopper.targets(for: ports)
            DispatchQueue.main.async { confirm(targets, done: done) }
        }
    }

    private static func label(_ port: ListeningPort) -> String {
        "\(port.port)  \(port.summary)"
    }

    private static func confirm(_ targets: [PortStopper.Target], done: @escaping (String) -> Void) {
        let alert = NSAlert()
        if targets.count == 1, let target = targets.first {
            alert.messageText = "Stop \(target.port.details.appName ?? target.port.command) on port \(target.port.port)?"
            alert.informativeText = [target.port.summary, target.supervisor?.plan, "Unsaved work in it may be lost."]
                .compactMap { $0 }.joined(separator: "\n\n")
        } else {
            alert.messageText = "Stop \(targets.count) ports?"
            let lines = targets.prefix(12).map { target -> String in
                "• " + label(target.port) + (target.supervisor.map { "\n   " + $0.plan } ?? "")
            }
            let more = targets.count > 12 ? ["…and \(targets.count - 12) more."] : []
            alert.informativeText = (lines + more + ["", "Unsaved work in them may be lost."]).joined(separator: "\n")
        }
        alert.addButton(withTitle: targets.count == 1 ? "Stop" : "Stop \(targets.count)")
        alert.addButton(withTitle: "Cancel")
        ToolsAlert.confirm(alert) { confirmed in
            guard confirmed else { return }
            PortStopper.stop(targets) { outcomes in follow(up: outcomes, forced: false, done: done) }
        }
    }

    private static func follow(up outcomes: [PortStopper.Outcome], forced: Bool, done: @escaping (String) -> Void) {
        let lingering = outcomes.filter { $0.result == .stillRunning }
        if !forced, !lingering.isEmpty {
            let alert = NSAlert()
            alert.messageText = lingering.count == 1
                ? "\(lingering[0].target.port.command) did not stop"
                : "\(lingering.count) programs did not stop"
            alert.informativeText = "Force them to quit? They get no chance to clean up.\n\n"
                + lingering.map { "• " + label($0.target.port) }.joined(separator: "\n")
            alert.addButton(withTitle: "Force Quit")
            alert.addButton(withTitle: "Cancel")
            ToolsAlert.confirm(alert) { confirmed in
                guard confirmed else { return done(summary(outcomes)) }
                PortStopper.stop(lingering.map(\.target), force: true) { forcedOutcomes in
                    follow(up: merge(outcomes, forcedOutcomes), forced: true, done: done)
                }
            }
            return
        }

        let refused = outcomes.filter { $0.result == .notPermitted }
        if !refused.isEmpty {
            let alert = NSAlert()
            alert.messageText = refused.count == 1
                ? "\(refused[0].target.port.command) belongs to another user"
                : "\(refused.count) programs belong to another user"
            alert.informativeText = "Stopping them needs an administrator password."
            alert.addButton(withTitle: "Stop as Administrator")
            alert.addButton(withTitle: "Cancel")
            ToolsAlert.confirm(alert) { confirmed in
                guard confirmed else { return done(summary(outcomes)) }
                PortStopper.stopAsAdministrator(refused.map(\.target.port.pid)) { ok, problem in
                    let updated = outcomes.map { outcome in
                        outcome.result == .notPermitted
                            ? PortStopper.Outcome(target: outcome.target, result: ok ? .stopped : .failed(problem ?? "Not stopped."))
                            : outcome
                    }
                    done(summary(updated))
                }
            }
            return
        }
        done(summary(outcomes))
    }

    private static func merge(_ old: [PortStopper.Outcome], _ new: [PortStopper.Outcome]) -> [PortStopper.Outcome] {
        let replaced = Dictionary(new.map { ($0.target, $0) }, uniquingKeysWith: { first, _ in first })
        return old.map { replaced[$0.target] ?? $0 }
    }

    /// "Stopped 3 ports. Port 5000 came back: macOS starts AirPlay Receiver again."
    static func summary(_ outcomes: [PortStopper.Outcome]) -> String {
        var parts: [String] = []
        let stopped = outcomes.filter { $0.result == .stopped }
        if stopped.count == 1, let only = stopped.first {
            parts.append("Stopped \(only.target.port.details.appName ?? only.target.port.command). "
                + "Port \(only.target.port.port) is free.")
        } else if !stopped.isEmpty {
            parts.append("Stopped \(stopped.count) ports: "
                + stopped.map { String($0.target.port.port) }.joined(separator: ", ") + ".")
        }
        for outcome in outcomes {
            let port = outcome.target.port
            switch outcome.result {
            case .restarted(let pid):
                let why: String
                switch outcome.target.supervisor {
                case .system?: why = "macOS starts it again"
                case nil: why = "something restarted it (PID \(pid))"
                default: why = "it was restarted (PID \(pid))"
                }
                parts.append("Port \(port.port) came back: \(why).")
            case .stillRunning:
                parts.append("\(port.command) on port \(port.port) is still running.")
            case .notPermitted:
                parts.append("\(port.command) on port \(port.port) was not stopped.")
            case .failed(let text):
                parts.append("Port \(port.port): \(text)")
            case .stopped:
                break
            }
        }
        return parts.isEmpty ? "Nothing was stopped." : parts.joined(separator: " ")
    }
}

/// Asks a question without ever losing it off screen.
///
/// `runModal()` was the first version, and it hung the window: since
/// macOS 14 an app cannot force itself to the front, so the alert could open
/// behind other apps while the window sat waiting on it with nothing visible
/// to answer. A sheet is attached to the KlipKlik window itself, so it is
/// wherever that window is.
enum ToolsAlert {
    /// The KlipKlik window, set when it is built.
    static weak var window: NSWindow?

    /// Calls `handler(true)` when the first (confirming) button is chosen.
    static func confirm(_ alert: NSAlert, handler: @escaping (Bool) -> Void) {
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            alert.beginSheetModal(for: window) { response in
                handler(response == .alertFirstButtonReturn)
            }
        } else {
            handler(FloatingAlert.run(alert) == .alertFirstButtonReturn)
        }
    }
}

/// An alert raised while KlipKlik has no window of its own up — after a
/// keystroke or from a background check. Floated above other apps, since a
/// menu-bar app can no longer bring itself forward and a plain alert would
/// open behind whatever is in front.
enum FloatingAlert {
    @discardableResult
    static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate()
        alert.window.level = .floating
        return alert.runModal()
    }
}

/// Back to menu-bar-only, unless another titled window (Preferences, Tools)
/// is still open and needs the Dock icon to be found again.
func dropDockIconUnlessWindowsRemain(except closing: NSWindow?) {
    let others = NSApp.windows.contains {
        $0 !== closing && $0.isVisible && $0.styleMask.contains(.titled)
    }
    if !others { NSApp.setActivationPolicy(.accessory) }
}

/// Reveals a path in Finder.
func revealInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}
