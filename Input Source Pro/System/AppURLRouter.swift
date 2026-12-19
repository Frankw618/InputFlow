import Foundation

/// Collect URL activations even before startup completes. A nested AppKit modal
/// run loop may enqueue requests, but cannot recurse or bypass admission limits.
@MainActor
final class AppURLRouter {
    private var pendingURLs = PendingURLRequests()
    private var isHandlingURLs = false
    private var isPresentingURLWarning = false
    private(set) var lastActionAt: Date?
    var isEmpty: Bool { pendingURLs.isEmpty }

    func enqueue(_ url: URL) {
        guard !isPresentingURLWarning,
              url.scheme?.lowercased() == AppURLScheme.scheme else { return }
        // Check length before URLComponents allocates decoded query strings.
        guard url.absoluteString.utf8.count <= PendingURLRequests.maximumURLBytes else {
            pendingURLs.append(url)
            return
        }
        guard AppURLAction(url: url) != .unsupported else { return }

        // `open` also activates the app; record the moment so the activation it
        // triggers doesn't also pop Preferences on top of the result alert. The
        // drain refreshes the timestamp near each alert.
        lastActionAt = Date()

        pendingURLs.append(url)
    }

    func drain(handle: (AppURLAction) -> Void, overflow: () -> Void) {
        guard !isHandlingURLs else { return }
        isHandlingURLs = true
        defer { isHandlingURLs = false }
        var processed = 0
        while processed < PendingURLRequests.maximumPerDrain,
              let url = pendingURLs.popFirst() {
            processed += 1
            lastActionAt = Date()
            handle(AppURLAction(url: url))
        }
        if pendingURLs.finishDrain() {
            isPresentingURLWarning = true
            defer { isPresentingURLWarning = false }
            overflow()
        }
    }
}
