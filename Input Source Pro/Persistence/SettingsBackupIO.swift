import Darwin
import Foundation

extension SettingsBackup {
    static func readData(from url: URL) throws -> Data {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw SettingsBackupError.invalidFile }
        // A URL request can point to a FIFO or device. Open without waiting for
        // a writer, then validate the actual descriptor before reading bytes.
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        return try readData(from: handle)
    }

    static func readData(from handle: FileHandle) throws -> Data {
        var metadata = stat()
        guard fstat(handle.fileDescriptor, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw SettingsBackupError.invalidFile }
        guard metadata.st_size <= maximumFileSize else { throw SettingsBackupError.fileTooLarge }

        // Bound each read too: a file can grow after fstat. No rules are
        // replaced until this complete, bounded snapshot has been decoded.
        var data = Data()
        while let chunk = try handle.read(upToCount: min(65_536, maximumFileSize - data.count + 1)), !chunk.isEmpty {
            guard chunk.count <= maximumFileSize - data.count else { throw SettingsBackupError.fileTooLarge }
            data.append(chunk)
        }
        return data
    }
}

/// All user-requested backup work is serialized here. Admission is bounded by
/// SettingsImportCoordinator. No managed objects cross this actor boundary.
actor SettingsBackupIO {
    func read(_ url: URL) throws -> SettingsBackup {
        try SettingsBackup.decode(from: SettingsBackup.readData(from: url))
    }

    func export(_ snapshot: SettingsBackup) throws -> SettingsExport {
        try snapshot.verifiedExport()
    }

    func write(_ snapshot: SettingsExport, to url: URL) throws {
        try snapshot.data.write(to: url, options: .atomic)
    }

    func prepare(_ backup: SettingsBackup, replacing current: SettingsExport,
                 in directory: URL, now: Date) throws -> (PreparedSettingsImport, RecoveryBackupStore.Receipt) {
        try Task.checkCancellation()
        let prepared = try PreparedSettingsImport(backup, over: current.preferences)
        try Task.checkCancellation()
        let recovery = try RecoveryBackupStore(directory: directory).save(current, now: now)
        return (prepared, recovery)
    }

    func finish(_ recovery: RecoveryBackupStore.Receipt, outcome: RecoveryBackupStore.Outcome) {
        RecoveryBackupStore(directory: recovery.url.deletingLastPathComponent()).finish(recovery, outcome: outcome)
    }
}
