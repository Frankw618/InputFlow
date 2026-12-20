import AppKit
import AXSwift
import WindowFocusKit

/// A regular app can report its key window even when the system-wide AX
/// application and element both return noValue. A background app can do the
/// same, so the key window must also be the visible front window.
@MainActor
enum OrdinaryWindowFocus {
    static func eligible(bundleID: String?, regular: Bool, previousWasPanel: Bool) -> Bool {
        guard let bundleID, !bundleID.isEmpty, regular, !previousWasPanel else { return false }
        return !NSApplication.isFloatingApp(bundleID) && BrowserApplication(rawValue: bundleID) == nil
    }

    /// The on-screen inventory is ordered front to back. Menu-bar layers can
    /// precede the app. An intervening floating window, dialog or menu vetoes it.
    static func frontWindow(
        pid: pid_t, frame: CGRect, panelPIDs: Set<pid_t>, entries: [[String: Any]]
    ) -> WindowIdentity? {
        guard pid > 0, !panelPIDs.contains(pid),
              let windows = PanelWindowSnapshot.decode(entries, pid: pid),
              let id = windows.visibleWindow(at: frame) else { return nil }

        let target = WindowIdentity(id: id, pid: pid)
        var found = false
        for entry in entries {
            guard let owner = entry[kCGWindowOwnerPID as String] as? pid_t,
                  !panelPIDs.contains(owner) else { return nil }
            if found { continue }
            guard let layer = entry[kCGWindowLayer as String] as? Int,
                  layer != NSWindow.Level.floating.rawValue,
                  layer != NSWindow.Level.modalPanel.rawValue,
                  layer != NSWindow.Level.popUpMenu.rawValue else { return nil }
            guard layer == NSWindow.Level.normal.rawValue else { continue }
            guard target.verifiedVisibility(in: entry as NSDictionary) == true else { return nil }
            found = true
        }
        return found ? target : nil
    }

    static func confirm<Element: Equatable>(
        application: WindowApplicationFocus<Element>,
        mainWindow: () -> Element?,
        visibleIdentity: (Element) -> WindowIdentity?,
        stillMissing: () -> Bool,
        isCurrent: () -> Bool
    ) -> Element? {
        var target: (window: Element, identity: WindowIdentity)?
        let result = application.evaluate(
            absence: .noValue,
            targetMatch: { window, requiresNumber in
                guard !requiresNumber, isCurrent(), mainWindow() == window,
                      let identity = visibleIdentity(window) else { return nil }
                target = (window, identity)
                return .uniqueGeometry
            },
            isOnScreen: {
                guard let target else { return false }
                return visibleIdentity(target.window) == target.identity
            },
            sameElement: { $0 == $1 }, canContinue: isCurrent
        )
        // The shared geometry path confirmed the same standard key window
        // twice. Reject replacement, a late panel or a recovered system owner.
        guard result == .matched, let target, isCurrent(), mainWindow() == target.window,
              visibleIdentity(target.window) == target.identity, stillMissing(), isCurrent() else { return nil }
        return target.window
    }

    static func read(host: NSRunningApplication, previous: NSRunningApplication?, system: AXUIElement) -> UIElement? {
        guard eligible(bundleID: host.bundleIdentifier, regular: host.activationPolicy == .regular,
                       previousWasPanel: NSApplication.isFloatingApp(previous?.bundleIdentifier)),
              AXIsProcessTrusted() else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.060
        let pid = host.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        func current() -> Bool {
            ProcessInfo.processInfo.systemUptime < deadline && !host.isTerminated && !host.isHidden &&
                host.isActive && NSWorkspace.shared.frontmostApplication == host
        }
        func prepare(_ node: AXUIElement) -> Bool {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            return remaining > 0 && AXUIElementSetMessagingTimeout(node, Float(min(remaining, 0.025))) == .success
        }
        func attribute(_ node: AXUIElement, _ name: String) -> WindowRead<CFTypeRef> {
            guard prepare(node) else { return .unavailable(.timedOut) }
            return AXWindowReader.attribute(node, name)
        }
        let focus = WindowApplicationFocus<AXUIElement>(
            frontmost: { attribute(app, kAXFrontmostAttribute).boolean },
            focusedElement: { attribute(app, kAXFocusedUIElementAttribute).element },
            focusedWindow: { attribute(app, kAXFocusedWindowAttribute).element },
            role: { attribute($0, kAXRoleAttribute).string },
            subrole: { attribute($0, kAXSubroleAttribute).string },
            modal: { attribute($0, kAXModalAttribute).boolean },
            minimized: { attribute($0, kAXMinimizedAttribute).boolean }
        )
        let window = confirm(application: focus, mainWindow: {
            guard case .value(let main) = attribute(app, kAXMainWindowAttribute).element,
                  case .value(pid) = AXWindowReader.owner(of: main) else { return nil }
            return main
        }, visibleIdentity: { window in
            guard current(), prepare(window),
                  let bounds = try? UIElement(window).getMultipleAttributes(.position, .size),
                  let origin = bounds[.position] as? CGPoint, let size = bounds[.size] as? CGSize,
                  current() else { return nil }
            let panels = NSWorkspace.shared.runningApplications.compactMap {
                NSApplication.isFloatingApp($0.bundleIdentifier) ? $0.processIdentifier : nil
            }
            guard let entries = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]] else { return nil }
            return frontWindow(pid: pid, frame: CGRect(origin: origin, size: size),
                               panelPIDs: Set(panels), entries: entries)
        }, stillMissing: {
            guard current(), case .unavailable(.noValue) = AXWindowReader.attribute(system, kAXFocusedApplicationAttribute),
                  current(), case .unavailable(.noValue) = AXWindowReader.focusedElement(in: system) else { return false }
            return AXIsProcessTrusted()
        }, isCurrent: current)
        return window.map { UIElement($0) }
    }
}
