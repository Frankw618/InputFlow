import CryptoKit
import Darwin
import Foundation

/// Never infer ownership from a filename. An automatic recovery file has an
/// inode-bound marker, installed only after exclusive creation and readback.
struct RecoveryBackupStore {
    private static let marker = "com.frank.InputFlow.verified-recovery-v2"
    private static let prefix = "settings-backup-"
    private static let rollbackMarker = "com.frank.InputFlow.rolled-back-v2"
    let directory: URL

    struct Receipt: Sendable {
        let url: URL
        fileprivate let identity: Data
        private let device: dev_t
        private let inode: ino_t
        private let size: off_t
        private let changedSeconds: time_t
        private let changedNanoseconds: Int

        fileprivate init(url: URL, identity: Data, info: stat) {
            self.url = url
            self.identity = identity
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }

        /// The worker already checked all bytes. Immediately before commit,
        /// check only the directory and file metadata, with no further await.
        func requireCurrentFile() throws {
            let dir = try RecoveryBackupStore.openDirectory(url.deletingLastPathComponent())
            defer { close(dir) }
            var info = stat()
            guard fstatat(dir, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
                  info.st_dev == device, info.st_ino == inode, info.st_size == size,
                  info.st_ctimespec.tv_sec == changedSeconds,
                  info.st_ctimespec.tv_nsec == changedNanoseconds else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }

    enum Outcome: Sendable { case cancelled, rolledBack, committed }

    func save(_ snapshot: SettingsExport, now: Date) throws -> Receipt {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd-HHmmssSSS"
        let name = Self.prefix + formatter.string(from: now) + "-" + UUID().uuidString.lowercased() + ".json"
        let url = directory.appendingPathComponent(name)
        return try Self.writeVerified(snapshot, to: url)
    }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        return fd
    }

    private static func matches(_ expected: stat, directory: Int32, name: String) -> Bool {
        var actual = stat()
        return fstatat(directory, name, &actual, AT_SYMLINK_NOFOLLOW) == 0
            && actual.st_mode & S_IFMT == S_IFREG && actual.st_nlink == 1 && actual.st_uid == getuid()
            && actual.st_ino == expected.st_ino && actual.st_dev == expected.st_dev
    }

    private static func ownership(_ name: String, info: stat, data: Data) -> Data {
        var hash = SHA256()
        hash.update(data: Data("\(name)|\(info.st_dev)|\(info.st_ino)|\(info.st_uid)|".utf8))
        hash.update(data: data)
        return Data(hash.finalize())
    }

    @discardableResult
    static func writeVerified(
        _ snapshot: SettingsExport, to url: URL, read: ((URL) throws -> Data)? = nil
    ) throws -> Receipt {
        let dir = try openDirectory(url.deletingLastPathComponent())
        defer { close(dir) }
        let name = url.lastPathComponent
        let fd = openat(dir, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw CocoaError(.fileWriteUnknown) }
        do {
            try file.write(contentsOf: snapshot.data)
            try file.synchronize()
            try file.seek(toOffset: 0)
            let verified = try read?(url) ?? SettingsBackup.readData(from: file)
            guard verified == snapshot.data, matches(info, directory: dir, name: name) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let markerValue = ownership(name, info: info, data: snapshot.data)
            let result = markerValue.withUnsafeBytes {
                fsetxattr(fd, marker, $0.baseAddress, $0.count, 0, XATTR_CREATE)
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try file.synchronize()
            var final = stat()
            guard fsync(dir) == 0, fstat(fd, &final) == 0, final.st_size == snapshot.data.count,
                  matches(info, directory: dir, name: name) else {
                throw CocoaError(.fileWriteUnknown)
            }
            // Writing the xattr changes ctime. Bind the receipt to bytes
            // read after that change, so an equal-length in-place edit made
            // during the first readback cannot inherit a valid timestamp.
            let receipt = Receipt(url: url, identity: markerValue, info: final)
            try file.seek(toOffset: 0)
            guard try SettingsBackup.readData(from: file) == snapshot.data else {
                throw CocoaError(.fileWriteUnknown)
            }
            try receipt.requireCurrentFile()
            return receipt
        } catch {
            // Never remove a replacement entry or recursively delete a directory.
            removeOwned(info, directory: dir, name: name, requireMarker: false)
            throw error
        }
    }

    private static func isAutomaticName(_ name: String) -> Bool {
        guard name.utf8.count == prefix.utf8.count + 20 + 1 + 36 + 5,
              name.hasPrefix(prefix), name.hasSuffix(".json") else { return false }
        let rest = name.dropFirst(prefix.count)
        for (index, byte) in rest.utf8.prefix(21).enumerated() {
            if [4, 7, 10, 20].contains(index) {
                guard byte == 45 else { return false }
            } else if !(48...57).contains(byte) { return false }
        }
        let uuid = String(rest.dropFirst(21).dropLast(5))
        return UUID(uuidString: uuid)?.uuidString.lowercased() == uuid
    }

    private struct Entry {
        let name: String
        let info: stat
        let rolledBack: Bool
    }

    private static func verifiedEntry(_ name: String, dir: Int32, identity: Data? = nil) -> Entry? {
        guard Self.isAutomaticName(name) else { return nil }
        var info = stat()
        guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
              info.st_size <= SettingsBackup.maximumFileSize else { return nil }
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        func attribute(_ key: String) -> Data? {
            var data = Data(count: SHA256.byteCount)
            let count = data.withUnsafeMutableBytes {
                fgetxattr(fd, key, $0.baseAddress, $0.count, 0, 0)
            }
            return count == data.count ? data : nil
        }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              let record = attribute(marker), identity == nil || record == identity,
              let data = try? SettingsBackup.readData(from: FileHandle(fileDescriptor: fd, closeOnDealloc: false)),
              ownership(name, info: info, data: data) == record,
              matches(info, directory: dir, name: name) else { return nil }
        return Entry(name: name, info: info, rolledBack: attribute(rollbackMarker) == record)
    }

    /// Only the verified file created by this operation is eligible for
    /// cancellation cleanup. Earlier recovery points rotate only after commit.
    func finish(_ recovery: Receipt, outcome: Outcome) {
        guard recovery.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL,
              let dir = try? Self.openDirectory(directory) else { return }
        defer { close(dir) }
        let name = recovery.url.lastPathComponent
        guard let current = Self.verifiedEntry(name, dir: dir, identity: recovery.identity) else { return }
        if outcome == .cancelled {
            Self.removeOwned(current.info, directory: dir, name: name, requireMarker: true)
            return
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let previous = names.compactMap { $0 == name ? nil : Self.verifiedEntry($0, dir: dir) }
        if outcome == .rolledBack {
            // Keep one recovery snapshot after a failed save, including across
            // launches. A repeat failure cannot displace any previous file.
            if previous.contains(where: \.rolledBack) {
                Self.removeOwned(current.info, directory: dir, name: name, requireMarker: true)
            } else {
                Self.markRollback(current, dir: dir, identity: recovery.identity)
            }
            return
        }

        let ordered = previous.sorted {
            // A failed transaction never outranks a committed restore point.
            if $0.rolledBack != $1.rolledBack { return !$0.rolledBack }
            let lhs = $0.info.st_birthtimespec
            let rhs = $1.info.st_birthtimespec
            return (lhs.tv_sec, lhs.tv_nsec, $0.name) > (rhs.tv_sec, rhs.tv_nsec, $1.name)
        }
        for entry in ordered.dropFirst(9) {
            guard Self.matches(current.info, directory: dir, name: name) else { return }
            Self.removeOwned(entry.info, directory: dir, name: entry.name, requireMarker: true)
        }
    }

    private static func markRollback(_ current: Entry, dir: Int32, identity: Data) {
        let fd = openat(dir, current.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == current.info.st_dev, info.st_ino == current.info.st_ino,
              matches(info, directory: dir, name: current.name) else { return }
        // A filesystem that refuses the marker leaves an extra verified file.
        _ = identity.withUnsafeBytes {
            fsetxattr(fd, rollbackMarker, $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }
    }

    /// Isolate before deletion so a concurrent replacement at the public name
    /// cannot be unlinked after the last check. Never overwrite on restoration.
    private static func removeOwned(_ expected: stat, directory: Int32, name: String, requireMarker: Bool) {
        guard matches(expected, directory: directory, name: name) else { return }
        let scratch = ".recovery-" + UUID().uuidString
        guard mkdirat(directory, scratch, 0o700) == 0 else { return }
        defer { _ = unlinkat(directory, scratch, AT_REMOVEDIR) }
        let staging = openat(directory, scratch, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard staging >= 0 else { return }
        defer { close(staging) }
        guard renameatx_np(directory, name, staging, name, UInt32(RENAME_EXCL)) == 0 else { return }
        if matches(expected, directory: staging, name: name),
           !requireMarker || verifiedEntry(name, dir: staging) != nil,
           unlinkat(staging, name, 0) == 0 { return }
        // On a second collision leave the isolated entry intact.
        _ = renameatx_np(staging, name, directory, name, UInt32(RENAME_EXCL))
    }
}
