import Carbon
import Darwin
import Foundation

/// Synchronous system access, confined to the watchdog's dedicated serial queue.
/// No operation here depends on the main run loop or sends input events.
final class CursorServiceSystem {
    static let executablePath = "/System/Library/PrivateFrameworks/TextInputUIMacHelper.framework/Versions/A/XPCServices/CursorUIViewService.xpc/Contents/MacOS/CursorUIViewService"

    struct Dependencies {
        var userID: () -> UInt32
        var effectiveUserID: () -> UInt32
        var listProcessIDs: (UInt32) throws -> [Int32]
        var readIdentity: (Int32) throws -> CursorServiceIdentity?
        var isUnresponsive: (Int32) throws -> Bool
        var sendKill: (Int32) throws -> Void

        static func live() -> Dependencies {
            let responsiveness = CursorServiceResponsiveness()
            return Dependencies(
                userID: { getuid() },
                effectiveUserID: { geteuid() },
                listProcessIDs: CursorServiceSystem.listProcessIDs,
                readIdentity: { try CursorServiceSystem.readIdentity(pid: $0) },
                isUnresponsive: { try responsiveness.isUnresponsive(pid: $0) },
                sendKill: { pid in
                    guard pid > 0 else {
                        throw CursorServiceIssue(stage: .sendSignal, reason: .invalidResponse, pid: pid)
                    }
                    if Darwin.kill(pid, SIGKILL) != 0 {
                        throw CursorServiceIssue(stage: .sendSignal, reason: .systemError, code: errno, pid: pid)
                    }
                }
            )
        }
    }

    private let dependencies: Dependencies
    private var cachedIdentity: CursorServiceIdentity?

    init(dependencies: Dependencies = .live()) {
        self.dependencies = dependencies
    }

    func observe() -> CursorServiceObservation {
        do {
            let uid = try currentUserID()
            let identity: CursorServiceIdentity
            if let cached = cachedIdentity,
               isEligible(cached, uid: uid),
               try self.identity(for: cached.pid) == cached {
                identity = cached
            } else {
                cachedIdentity = nil
                guard let discovered = try discoverIdentity(uid: uid) else { return .absent }
                identity = discovered
                cachedIdentity = discovered
            }

            let unresponsive = try isUnresponsive(pid: identity.pid)
            // A response for an exited/replaced process must not extend the
            // policy's consecutive-failure window for a different instance.
            guard try self.identity(for: identity.pid) == identity else {
                cachedIdentity = nil
                return .unavailable(CursorServiceIssue(stage: .inspectProcess, reason: .processChanged, pid: identity.pid))
            }
            return unresponsive ? .unresponsive(identity) : .healthy(identity)
        } catch {
            return .unavailable(issue(for: error, stage: .inspectProcess))
        }
    }

    func terminate(
        _ expected: CursorServiceIdentity,
        authorizeSignal: (_ send: () -> CursorServiceTerminationResult) -> CursorServiceTerminationResult = { $0() }
    ) -> CursorServiceTerminationResult {
        do {
            let uid = try currentUserID()
            guard cachedIdentity == expected, isEligible(expected, uid: uid),
                  try identity(for: expected.pid) == expected else { return .cancelled }

            // Enumeration is avoided during ordinary cached polling. Before a
            // destructive action, also reject any newly appeared duplicate.
            guard try discoverIdentity(uid: uid) == expected,
                  try isUnresponsive(pid: expected.pid),
                  try identity(for: expected.pid) == expected else { return .cancelled }

            // The runtime synchronizes this short boundary with disable/sleep.
            // Never hold its authorization lock across process or CGS queries.
            let result = authorizeSignal {
                do {
                    try dependencies.sendKill(expected.pid)
                    return .sent
                } catch {
                    let failure = issue(for: error, stage: .sendSignal, pid: expected.pid)
                    if failure.stage == .sendSignal, failure.reason == .systemError, failure.code == ESRCH {
                        return .cancelled
                    }
                    return .failed(failure)
                }
            }
            if result == .sent || result == .cancelled { cachedIdentity = nil }
            return result
        } catch {
            let failure = issue(for: error, stage: .inspectProcess, pid: expected.pid)
            return failure.requiresAttention ? .failed(failure) : .deferred(failure)
        }
    }

    private func currentUserID() throws -> UInt32 {
        let uid = dependencies.userID()
        guard uid != 0, uid == dependencies.effectiveUserID() else {
            throw CursorServiceIssue(stage: .inspectProcess, reason: .invalidUserContext)
        }
        return uid
    }

    private func isEligible(_ identity: CursorServiceIdentity, uid: UInt32) -> Bool {
        identity.pid > 0 && identity.uid == uid && identity.startSeconds > 0
            && identity.startMicroseconds < 1_000_000
            && identity.executablePath == Self.executablePath
    }

    private func discoverIdentity(uid: UInt32) throws -> CursorServiceIdentity? {
        var match: CursorServiceIdentity?
        let processIDs: [Int32]
        do {
            processIDs = try dependencies.listProcessIDs(uid)
        } catch {
            throw issue(for: error, stage: .enumerateProcesses)
        }
        for pid in Set(processIDs) where pid > 0 {
            // A failed read is unknown, not proof that this PID is unrelated.
            // Defer the whole scan instead of silently missing a second target.
            guard let identity = try self.identity(for: pid) else { continue }
            guard identity.pid == pid else {
                throw CursorServiceIssue(stage: .inspectProcess, reason: .invalidResponse, pid: pid)
            }
            guard identity.uid == uid, identity.executablePath == Self.executablePath else { continue }
            guard isEligible(identity, uid: uid) else {
                throw CursorServiceIssue(stage: .inspectProcess, reason: .invalidResponse, pid: pid)
            }
            guard match == nil else {
                throw CursorServiceIssue(stage: .enumerateProcesses, reason: .ambiguousTargets)
            }
            match = identity
        }
        return match
    }

    private func identity(for pid: Int32) throws -> CursorServiceIdentity? {
        do {
            return try dependencies.readIdentity(pid)
        } catch {
            throw issue(for: error, stage: .inspectProcess, pid: pid)
        }
    }

    private func isUnresponsive(pid: Int32) throws -> Bool {
        do {
            return try dependencies.isUnresponsive(pid)
        } catch {
            throw issue(for: error, stage: .checkResponsiveness, pid: pid)
        }
    }

    private func issue(for error: Error, stage: CursorServiceIssue.Stage, pid: Int32? = nil) -> CursorServiceIssue {
        (error as? CursorServiceIssue) ?? CursorServiceIssue(stage: stage, reason: .unexpectedFailure, pid: pid)
    }

    private static func listProcessIDs(uid: UInt32) throws -> [Int32] {
        let stride = MemoryLayout<pid_t>.stride
        let maximumCapacity = 65_536
        errno = 0
        let requestedBytes = proc_listpids(UInt32(PROC_UID_ONLY), uid, nil, 0)
        guard requestedBytes > 0 else {
            let code = errno
            throw CursorServiceIssue(stage: .enumerateProcesses, reason: code == 0 ? .invalidResponse : .systemError,
                                     code: code == 0 ? nil : code)
        }
        var capacity = max(256, (Int(requestedBytes) + stride - 1) / stride + 128)
        for _ in 0..<3 {
            guard capacity <= maximumCapacity else {
                throw CursorServiceIssue(stage: .enumerateProcesses, reason: .invalidResponse)
            }
            var pids = [pid_t](repeating: 0, count: capacity)
            let capacityBytes = capacity * stride
            errno = 0
            let bytesRead = pids.withUnsafeMutableBytes { buffer in
                proc_listpids(UInt32(PROC_UID_ONLY), uid, buffer.baseAddress, Int32(capacityBytes))
            }
            guard bytesRead > 0 else {
                // The current user's own running process must be present. An
                // empty native result cannot establish that no target exists.
                let code = errno
                throw CursorServiceIssue(stage: .enumerateProcesses, reason: code == 0 ? .invalidResponse : .systemError,
                                         code: code == 0 ? nil : code)
            }
            guard Int(bytesRead) <= capacityBytes,
                  Int(bytesRead) % stride == 0 else {
                throw CursorServiceIssue(stage: .enumerateProcesses, reason: .invalidResponse)
            }
            if Int(bytesRead) < capacityBytes {
                return Array(pids.prefix(Int(bytesRead) / stride)).filter { $0 > 0 }
            }
            // A full buffer may have been truncated as new processes started.
            capacity *= 2
        }
        throw CursorServiceIssue(stage: .enumerateProcesses, reason: .processChanged)
    }

    static func readIdentity(
        pid: Int32,
        bsd: (Int32) throws -> proc_bsdinfo? = readBSDInfo,
        path: (Int32) throws -> String? = readPath,
        image: (Int32) -> CursorServiceImage.Image? = CursorServiceImage.runningImage,
        targetImages: () -> Set<UUID>? = { CursorServiceImage.executableUUIDs(path: executablePath) }
    ) throws -> CursorServiceIdentity? {
        guard pid > 0 else {
            throw CursorServiceIssue(stage: .inspectProcess, reason: .invalidResponse, pid: pid)
        }
        guard let before = try bsd(pid) else { return nil }
        let executable: String
        do {
            guard let value = try path(pid) else { return nil }
            executable = value
        } catch let issue as CursorServiceIssue where issue.stage == .inspectProcess
                && issue.reason == .systemError && issue.code == ENOENT && issue.pid == pid {
            // An uninstalled extension can outlive its executable. Exclude it
            // only if stable kernel metadata AND distinct image UUIDs agree.
            let first = image(pid)
            let targets = targetImages()
            let second = image(pid)
            guard let after = try bsd(pid) else { return nil }
            guard before.pbi_pid == UInt32(pid),
                  CursorServiceImage.excludesTarget(failure: ENOENT, before: .init(before), after: .init(after),
                                                    image: first, rechecked: second, targetUUIDs: targets)
            else { throw issue }
            return nil
        }
        guard let after = try bsd(pid) else { return nil }
        guard before.pbi_pid == after.pbi_pid, before.pbi_uid == after.pbi_uid,
              before.pbi_start_tvsec == after.pbi_start_tvsec,
              before.pbi_start_tvusec == after.pbi_start_tvusec else {
            throw CursorServiceIssue(stage: .inspectProcess, reason: .processChanged, pid: pid)
        }
        return CursorServiceIdentity(
            pid: pid, uid: after.pbi_uid,
            startSeconds: after.pbi_start_tvsec,
            startMicroseconds: after.pbi_start_tvusec,
            executablePath: executable
        )
    }

    private static func readPath(pid: Int32) throws -> String? {
        // PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN in libproc's header,
        // but that compound macro is not imported into Swift.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        errno = 0
        let pathBytes = path.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        if pathBytes <= 0 {
            let code = errno
            if code == ESRCH { return nil }
            throw CursorServiceIssue(stage: .inspectProcess, reason: code == 0 ? .invalidResponse : .systemError,
                                     code: code == 0 ? nil : code, pid: pid)
        }
        guard Int(pathBytes) < path.count, path[0] != 0 else {
            throw CursorServiceIssue(stage: .inspectProcess, reason: .invalidResponse, pid: pid)
        }
        return String(cString: path)
    }

    private static func readBSDInfo(pid: Int32) throws -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        errno = 0
        let bytesRead = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        guard bytesRead == Int32(size) else {
            let code = errno
            if bytesRead <= 0 && code == ESRCH { return nil }
            let failed = bytesRead <= 0 && code != 0
            throw CursorServiceIssue(stage: .inspectProcess, reason: failed ? .systemError : .invalidResponse,
                                     code: failed ? code : nil, pid: pid)
        }
        guard info.pbi_pid == UInt32(pid) else {
            throw CursorServiceIssue(stage: .inspectProcess, reason: .invalidResponse, pid: pid)
        }
        guard info.pbi_status != UInt32(SZOMB) else { return nil }
        return info
    }
}

/// The current Activity Monitor binary imports this WindowServer query. Its
/// meaning is GUI event responsiveness, not general process liveness:
/// https://developer.apple.com/forums/thread/777284
/// These private symbols are optional; an unavailable detector never authorizes
/// recovery. GetProcessForPID is retained solely to obtain the target's PSN.
private final class CursorServiceResponsiveness {
    private typealias ConnectionFunction = @convention(c) () -> Int32
    private typealias ResponsivenessFunction = @convention(c) (Int32, UnsafePointer<ProcessSerialNumber>) -> Bool
    private typealias ProcessSerialFunction = @convention(c) (Int32, UnsafeMutablePointer<ProcessSerialNumber>) -> Int32

    private struct Symbols {
        let handle: UnsafeMutableRawPointer
        let processHandle: UnsafeMutableRawPointer
        let connection: ConnectionFunction
        let unresponsive: ResponsivenessFunction
        let processSerial: ProcessSerialFunction
    }

    private var loaded: Result<Symbols, CursorServiceIssue>?

    deinit {
        if case let .success(symbols)? = loaded {
            dlclose(symbols.handle)
            dlclose(symbols.processHandle)
        }
    }

    func isUnresponsive(pid: Int32) throws -> Bool {
        if loaded == nil { loaded = loadSymbols() }
        guard let loaded else {
            throw CursorServiceIssue(stage: .checkResponsiveness, reason: .detectorUnavailable)
        }
        let symbols = try loaded.get()
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        let status = symbols.processSerial(pid, &psn)
        guard status == noErr,
              psn.highLongOfPSN != 0 || psn.lowLongOfPSN != 0 else {
            throw CursorServiceIssue(stage: .checkResponsiveness, reason: .processNotRegistered, code: status, pid: pid)
        }
        let connection = symbols.connection()
        guard connection > 0 else {
            throw CursorServiceIssue(stage: .checkResponsiveness, reason: .connectionUnavailable, pid: pid)
        }
        return symbols.unresponsive(connection, &psn)
    }

    private func loadSymbols() -> Result<Symbols, CursorServiceIssue> {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL) else {
            return .failure(CursorServiceIssue(stage: .checkResponsiveness, reason: .detectorUnavailable))
        }
        guard let processHandle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY | RTLD_LOCAL) else {
            dlclose(handle)
            return .failure(CursorServiceIssue(stage: .checkResponsiveness, reason: .detectorUnavailable))
        }
        guard let connection = dlsym(handle, "CGSMainConnectionID") ?? dlsym(handle, "_CGSDefaultConnection"),
              let unresponsive = dlsym(handle, "CGSEventIsAppUnresponsive"),
              let processSerial = dlsym(processHandle, "GetProcessForPID") else {
            dlclose(handle)
            dlclose(processHandle)
            return .failure(CursorServiceIssue(stage: .checkResponsiveness, reason: .detectorUnavailable))
        }
        return .success(Symbols(
            handle: handle,
            processHandle: processHandle,
            connection: unsafeBitCast(connection, to: ConnectionFunction.self),
            unresponsive: unsafeBitCast(unresponsive, to: ResponsivenessFunction.self),
            processSerial: unsafeBitCast(processSerial, to: ProcessSerialFunction.self)
        ))
    }
}
