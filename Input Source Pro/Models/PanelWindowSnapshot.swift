import AppKit
import AXSwift
import Foundation
import WindowFocusKit

/// Only window identity, bounds and opacity for the verified panel process
/// leave the worker. No image capture, window title or hard-coded window layer.
struct PanelWindowSnapshot: Sendable {
    struct Window: Sendable {
        let id: CGWindowID
        let frame: CGRect
        let alpha: Double
    }

    let windows: [Window]
    private static let maximumWindows = 64

    static func read(pid: pid_t) -> Self? {
        guard let entries = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        return decode(entries, pid: pid)
    }

    static func decode(_ entries: [[String: Any]], pid: pid_t) -> Self? {
        var windows: [Window] = []
        var ids = Set<CGWindowID>()
        for entry in entries {
            guard let owner = entry[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            guard pid == owner else { continue }
            guard windows.count < maximumWindows,
                  let identity = WindowIdentity(record: entry as NSDictionary),
                  identity.pid == pid, identity.id != kCGNullWindowID, ids.insert(identity.id).inserted,
                  let alpha = entry[kCGWindowAlpha as String] as? Double, alpha.isFinite, alpha >= 0,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Double],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"],
                  x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0
            else { return nil }
            windows.append(Window(id: identity.id, frame: CGRect(x: x, y: y, width: width, height: height), alpha: alpha))
        }
        return Self(windows: windows)
    }

    /// AX and WindowServer use screen coordinates. Bind only a unique match,
    /// allowing for subpixel rounding. The window can expand during the fade.
    static func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 &&
            abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
    }

    private func window(at frame: CGRect) -> Window? {
        let matches = windows.filter { Self.sameFrame($0.frame, frame) }
        return matches.count == 1 ? matches.first : nil
    }

    func visibleWindow(at frame: CGRect) -> CGWindowID? {
        guard let match = window(at: frame), match.alpha >= 0.8 else { return nil }
        return match.id
    }

    func hasFaded(_ id: CGWindowID, at frame: CGRect) -> Bool {
        window(at: frame)?.id == id && windows.allSatisfy { $0.alpha <= 0.02 }
    }
}

/// Both system attributes must identify the panel and its actual text field.
/// A regular application window, a missing answer or a background window
/// cannot establish the base for an early return.
struct PanelFocus<Window: Equatable> {
    let panelWindow: Window
    let hostWindow: Window
    let frame: CGRect
    let frontmost: Bool

    func sameWindows(as other: Self) -> Bool {
        panelWindow == other.panelWindow && hostWindow == other.hostWindow
    }
}

struct PanelVisibility: Sendable {
    let windows: PanelWindowSnapshot
    let frame: CGRect
    let frontmost: Bool
}

/// Each background probe creates its own AX handles. Only value data leaves
/// the serial queue. The main actor binds and rechecks the actual AX objects.
struct PanelProbe: Sendable {
    let panel: pid_t
    let host: pid_t

    func read() -> PanelVisibility? {
        let system = UIElement(AXUIElementCreateSystemWide())
        guard let sample = focus(using: system),
              let windows = PanelWindowSnapshot.read(pid: panel) else { return nil }
        return PanelVisibility(windows: windows, frame: sample.frame, frontmost: sample.frontmost)
    }

    func focus(using systemElement: UIElement) -> PanelFocus<UIElement>? {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.055
        var withinBudget: Bool { ProcessInfo.processInfo.systemUptime < deadline }
        guard panel != host, AXIsProcessTrusted() else { return nil }
        let panelAX = UIElement(AXUIElementCreateApplication(panel))
        let hostAX = UIElement(AXUIElementCreateApplication(host))
        AXUIElementSetMessagingTimeout(panelAX.element, 0.035)
        AXUIElementSetMessagingTimeout(hostAX.element, 0.035)
        do {
            guard let app: UIElement = try systemElement.attribute(.focusedApplication),
                  try app.pid() == panel, withinBudget,
                  let field: UIElement = try systemElement.attribute(.focusedUIElement),
                  try field.pid() == panel, withinBudget else { return nil }
            AXUIElementSetMessagingTimeout(field.element, 0.035)
            let info = try field.getMultipleAttributes(.role, .window)
            guard let role = info[.role] as? String, ["AXTextField", "AXTextArea"].contains(role),
                  let window = info[.window] as? UIElement, try window.pid() == panel, withinBudget else { return nil }
            let panelInfo = try panelAX.getMultipleAttributes(.focusedWindow, .frontmost)
            guard withinBudget else { return nil }
            let hostInfo = try hostAX.getMultipleAttributes(.focusedWindow, .frontmost)
            guard let selected = panelInfo[.focusedWindow] as? UIElement, selected == window,
                  let frontmost = panelInfo[.frontmost] as? Bool,
                  hostInfo[.frontmost] as? Bool == true,
                  let background = hostInfo[.focusedWindow] as? UIElement,
                  try background.pid() == host, withinBudget else { return nil }
            AXUIElementSetMessagingTimeout(window.element, 0.035)
            let bounds = try window.getMultipleAttributes(.position, .size)
            guard let origin = bounds[.position] as? CGPoint, let size = bounds[.size] as? CGSize,
                  size.width > 0, size.height > 0, withinBudget
            else { return nil }
            return PanelFocus(panelWindow: window, hostWindow: background,
                              frame: CGRect(origin: origin, size: size), frontmost: frontmost)
        } catch {
            return nil
        }
    }
}
