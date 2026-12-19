import Darwin
import Foundation

/// One scheduled drain owns the sink. Pending records live in fixed slots, so
/// a blocked filesystem cannot create an unbounded queue of captured strings.
final class BoundedDiagnosticWriter: @unchecked Sendable {
    struct State {
        let pendingCount: Int
        let pendingBytes: Int
        let totalDropped: Int
        let isDraining: Bool
        let isStopped: Bool
    }

    private let lock = NSLock()
    private let maximumRecordBytes: Int
    private let schedule: (@escaping @Sendable () -> Void) -> Void
    private let write: (Data) throws -> Void
    private let onFailure: (Error) -> Void
    private var slots: [Data?]
    private var head = 0
    private var tail = 0
    private var count = 0
    private var pendingBytes = 0
    private var pendingDropNotice = 0
    private var totalDropped = 0
    private var isDraining = false
    private var isStopped = false

    init(
        capacity: Int = 256,
        maximumRecordBytes: Int = 2048,
        schedule: @escaping (@escaping @Sendable () -> Void) -> Void,
        write: @escaping (Data) throws -> Void,
        onFailure: @escaping (Error) -> Void
    ) {
        precondition(capacity > 0 && maximumRecordBytes >= 32)
        self.maximumRecordBytes = maximumRecordBytes
        self.schedule = schedule
        self.write = write
        self.onFailure = onFailure
        slots = Array(repeating: nil, count: capacity)
    }

    var state: State {
        lock.lock()
        defer { lock.unlock() }
        return State(pendingCount: count, pendingBytes: pendingBytes, totalDropped: totalDropped,
                     isDraining: isDraining, isStopped: isStopped)
    }

    func enqueue(_ line: String) {
        lock.lock()
        guard !isStopped else { lock.unlock(); return }
        guard count < slots.count else {
            if pendingDropNotice < Int.max { pendingDropNotice += 1 }
            if totalDropped < Int.max { totalDropped += 1 }
            lock.unlock()
            return
        }
        let data = Self.recordData(line, maximumBytes: maximumRecordBytes)
        slots[tail] = data
        tail = (tail + 1) % slots.count
        count += 1
        pendingBytes += data.count
        let needsDrain = !isDraining
        isDraining = true
        lock.unlock()

        if needsDrain { schedule { [self] in drain() } }
    }

    private func next() -> (data: Data, dropped: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0, let data = slots[head] else {
            isDraining = false
            return nil
        }
        slots[head] = nil
        head = (head + 1) % slots.count
        count -= 1
        pendingBytes -= data.count
        let dropped = pendingDropNotice
        pendingDropNotice = 0
        return (data, dropped)
    }

    private func drain() {
        while let record = next() {
            do {
                if record.dropped > 0 {
                    try write(Self.recordData(
                        "DIAGNOSTICS dropped=\(record.dropped) reason=buffer-full",
                        maximumBytes: maximumRecordBytes
                    ))
                }
                try write(record.data)
            } catch {
                lock.lock()
                isStopped = true
                isDraining = false
                slots = Array(repeating: nil, count: slots.count)
                head = 0
                tail = 0
                count = 0
                pendingBytes = 0
                pendingDropNotice = 0
                lock.unlock()
                onFailure(error)
                return
            }
        }
    }

    fileprivate static func recordData(_ line: String, maximumBytes: Int) -> Data {
        // Inspect only a bounded UTF-8 prefix, preserving complete scalars.
        // The final newline and truncation marker count toward the byte limit.
        let bytes = Array(line.utf8.prefix(maximumBytes))
        guard bytes.count >= maximumBytes else { return Data(bytes + [10]) }
        let marker = Array(" [truncated]".utf8)
        var end = maximumBytes - marker.count - 1
        while end > 0 && bytes[end] & 0xC0 == 0x80 { end -= 1 }
        return Data(Array(bytes[..<end]) + marker + [10])
    }
}

/// Input-source event diagnostics only: never pass editor text, URLs or AX values.
/// File work stays off the UI thread; keep two 5 MiB segments and at most 256
/// pending 2 KiB records (plus the record being written). Overflow is reported.
enum InputSourceDiagnostics {
    static let isEnabled: Bool = {
        if AppDelegate.isRunningTests { return false }
        if let value = ProcessInfo.processInfo.environment["ISP_INPUT_SOURCE_DIAGNOSTICS"] {
            return value == "1"
        }
        if let value = UserDefaults.standard.object(forKey: "InputSourceDiagnosticsEnabled") as? Bool {
            return value
        }
        #if DEBUG
            return true
        #else
            return false
        #endif
    }()

    private static let writer = Writer()

    static func record(_ message: @autoclosure () -> String) {
        guard isEnabled else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let thread = Thread.isMainThread ? "main" : "background"
        let line = String(format: "%.6f", uptime) + " [\(thread)] " + message()
        writer.enqueue(line)
    }

    private final class Writer: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.frank.InputFlow.input-source-diagnostics", qos: .utility)
        private var handle: FileHandle?
        private var byteCount: UInt64 = 0
        private var buffer: BoundedDiagnosticWriter?
        private let limit: UInt64 = 5 * 1024 * 1024
        private let session = UUID().uuidString
        private let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/InputFlow", isDirectory: true)

        init() {
            buffer = BoundedDiagnosticWriter(
                schedule: { [queue] work in queue.async(execute: work) },
                write: { [weak self] in try self?.append($0) },
                onFailure: { [weak self] error in
                    try? self?.handle?.close()
                    self?.handle = nil
                    NSLog("Input-source diagnostics could not write log: %@", error.localizedDescription)
                }
            )
        }

        func enqueue(_ line: String) {
            buffer?.enqueue(line)
        }

        private func append(_ data: Data) throws {
            if handle == nil { try open() }
            if byteCount + UInt64(data.count) > limit {
                try rotate()
                try open()
            }
            try write(data)
        }

        private func open() throws {
            try openHandle()
            let header = "SESSION \(session) date=\(ISO8601DateFormatter().string(from: Date())) pid=\(ProcessInfo.processInfo.processIdentifier) version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?") build=\(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?") os=\(ProcessInfo.processInfo.operatingSystemVersionString) uptime=\(ProcessInfo.processInfo.systemUptime)"
            let data = BoundedDiagnosticWriter.recordData(header, maximumBytes: 2048)
            if byteCount + UInt64(data.count) > limit {
                try rotate()
                try openHandle()
            }
            try write(data)
        }

        private func openHandle() throws {
            let opened = try DiagnosticLogFiles(directory: directory).openCurrent()
            handle = opened
            byteCount = try opened.seekToEnd()
        }

        private func rotate() throws {
            try handle?.close()
            handle = nil
            try DiagnosticLogFiles(directory: directory).rotate()
        }

        private func write(_ data: Data) throws {
            guard let handle else { throw CocoaError(.fileWriteUnknown) }
            try handle.write(contentsOf: data)
            byteCount += UInt64(data.count)
        }

        deinit { try? handle?.close() }
    }
}

/// Work only with owned, unlinked-to-elsewhere regular log entries. Rotation
/// replaces a file atomically and never recursively removes a directory.
struct DiagnosticLogFiles {
    let directory: URL
    private let current = "input-source.log"
    private let previous = "input-source-previous.log"

    private func folder() throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        return fd
    }

    private func valid(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_nlink == 1
    }

    private func requireOrdinaryFile(_ name: String, at folder: Int32, mayBeMissing: Bool) throws {
        var info = stat()
        if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard valid(info) else { throw CocoaError(.fileWriteNoPermission) }
        } else if !mayBeMissing || errno != ENOENT {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func openCurrent() throws -> FileHandle {
        let dir = try folder()
        defer { close(dir) }
        try requireOrdinaryFile(current, at: dir, mayBeMissing: true)
        let fd = openat(dir, current, O_APPEND | O_CREAT | O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard fstat(fd, &info) == 0, valid(info), fchmod(fd, 0o600) == 0 else {
            close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func rotate() throws {
        let dir = try folder()
        defer { close(dir) }
        try requireOrdinaryFile(current, at: dir, mayBeMissing: false)
        try requireOrdinaryFile(previous, at: dir, mayBeMissing: true)
        guard renameat(dir, current, dir, previous) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
