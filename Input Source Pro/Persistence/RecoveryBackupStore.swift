import CryptoKit
import Darwin
import Foundation

/// Never infer ownership from a filename. An automatic recovery file has an
/// inode-bound marker, installed only after exclusive creation and readback.
struct RecoveryBackupStore {
    private static let marker = "com.frank.InputFlow.verified-recovery-v1"
    private static let prefix = "settings-backup-"
    let directory: URL

    func save(_ snapshot: SettingsExport, now: Date) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd-HHmmssSSS"
        let name = Self.prefix + formatter.string(from: now) + "-" + UUID().uuidString.lowercased() + ".json"
        let url = directory.appendingPathComponent(name)
        try Self.writeVerified(snapshot, to: url)
        prune(preserving: name)
        return url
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

    static func writeVerified(
        _ snapshot: SettingsExport, to url: URL, read: ((URL) throws -> Data)? = nil
    ) throws {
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
            guard fsync(dir) == 0, matches(info, directory: dir, name: name) else {
                throw CocoaError(.fileWriteUnknown)
            }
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

    private static func verifiedEntry(_ name: String, dir: Int32) -> stat? {
        guard Self.isAutomaticName(name) else { return nil }
        var info = stat()
        guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(),
              info.st_size <= SettingsBackup.maximumFileSize else { return nil }
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var record = Data(count: SHA256.byteCount)
        let count = record.withUnsafeMutableBytes {
            fgetxattr(fd, Self.marker, $0.baseAddress, $0.count, 0, 0)
        }
        guard count == record.count,
              let data = try? SettingsBackup.readData(from: FileHandle(fileDescriptor: fd, closeOnDealloc: false)),
              Self.ownership(name, info: info, data: data) == record,
              Self.matches(info, directory: dir, name: name) else { return nil }
        return info
    }

    private func prune(preserving current: String) {
        guard let dir = try? Self.openDirectory(directory) else { return }
        defer { close(dir) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let older = names.compactMap { name -> (name: String, info: stat)? in
            guard name != current, let info = Self.verifiedEntry(name, dir: dir) else { return nil }
            return (name, info)
        }.sorted {
            let lhs = $0.info.st_birthtimespec
            let rhs = $1.info.st_birthtimespec
            return (lhs.tv_sec, lhs.tv_nsec, $0.name) > (rhs.tv_sec, rhs.tv_nsec, $1.name)
        }
        for entry in older.dropFirst(9) {
            Self.removeOwned(entry.info, directory: dir, name: entry.name, requireMarker: true)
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
