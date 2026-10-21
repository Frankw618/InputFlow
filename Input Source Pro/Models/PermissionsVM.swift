import AppKit
import Combine

@MainActor
final class PermissionsVM: ObservableObject {
    @discardableResult
    static func checkAccessibility(prompt: Bool) -> Bool {
        let checkOptPrompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as NSString
        return AXIsProcessTrustedWithOptions([checkOptPrompt: prompt] as CFDictionary?)
    }

    @Published private(set) var isAccessibilityEnabled: Bool
    private let check: () -> Bool
    private var subscription: AnyCancellable?

    init(
        check: (() -> Bool)? = nil,
        refreshEvents: AnyPublisher<Void, Never>? = nil
    ) {
        let checker = check ?? { Self.checkAccessibility(prompt: false) }
        self.check = checker
        isAccessibilityEnabled = checker()
        let events = refreshEvents ?? Publishers.MergeMany([
            Timer.interval(seconds: 5).map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .map { _ in () }.eraseToAnyPublisher(),
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
                .map { _ in () }.eraseToAnyPublisher(),
        ])
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()
        subscription = events.sink { [weak self] in self?.refresh() }
    }

    func refresh() {
        let enabled = check()
        if enabled != isAccessibilityEnabled { isAccessibilityEnabled = enabled }
    }
}
