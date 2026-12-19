import Foundation

/// One blocking lookup and at most one replacement. Only immutable snapshots
/// cross queues. AppKit objects, AX observers and Core Data all stay on main.
@MainActor
final class LatestLookup<Input: Sendable, Output: Sendable> {
    private let queue: DispatchQueue
    private let read: @Sendable (Input) -> Output
    private var pending: (Input, (Output) -> Void)?
    var hasReplacement: Bool { pending != nil }
    private var running = false
    private var delivery: ((Output) -> Void)?

    init(label: String = "com.frank.InputFlow.browser-read", read: @escaping @Sendable (Input) -> Output) {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
        self.read = read
    }

    func submit(_ input: Input, superseding: Bool = true, receive: @escaping (Output) -> Void) {
        if superseding { delivery = nil }
        pending = (input, receive)
        drain()
    }

    func cancel() {
        delivery = nil
        pending = nil
    }

    private func drain() {
        guard !running, let (input, receive) = pending else { return }
        pending = nil
        running = true
        delivery = receive
        queue.async { [weak self, read] in
            let value = read(input)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.running = false
                let publish = self.delivery
                self.delivery = nil
                publish?(value)
                self.drain()
            }
        }
    }
}
