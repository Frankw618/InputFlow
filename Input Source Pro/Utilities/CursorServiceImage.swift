import Darwin
import Foundation
import MachO
import MachO.dyld.utils

/// Negative evidence only. No UUID or process name can identify a target for recovery.
/// The path, owner and instance checks in CursorServiceSystem remain mandatory.
enum CursorServiceImage {
    struct Instance: Equatable {
        let pid: Int32
        let uid: UInt32
        let seconds: UInt64
        let microseconds: UInt64
        let command: String

        init(_ info: proc_bsdinfo) {
            pid = Int32(bitPattern: info.pbi_pid)
            uid = info.pbi_uid
            seconds = info.pbi_start_tvsec
            microseconds = info.pbi_start_tvusec
            command = withUnsafeBytes(of: info.pbi_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
    }

    struct Image: Equatable {
        let uuid: UUID
        let started: UInt64
    }

    static func excludesTarget(
        failure: Int32, before: Instance, after: Instance,
        image: Image?, rechecked: Image?, targetUUIDs: Set<UUID>?
    ) -> Bool {
        guard failure == ENOENT, before == after, before.pid > 0, before.uid != 0,
              before.seconds != 0, before.microseconds < 1_000_000,
              !before.command.isEmpty, !before.command.contains("\u{FFFD}"),
              !"CursorUIViewService".hasPrefix(before.command),
              let image, image.started != 0, image.uuid != zero, image == rechecked,
              let targetUUIDs, !targetUUIDs.isEmpty, !targetUUIDs.contains(zero)
        else { return false }
        return !targetUUIDs.contains(image.uuid)
    }

    static func runningImage(pid: Int32) -> Image? {
        var usage = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        guard status == 0, usage.ri_proc_exit_abstime == 0 else { return nil }
        return Image(uuid: UUID(uuid: usage.ri_uuid), started: usage.ri_proc_start_abstime)
    }

    private static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Inspect every architecture, not just the currently preferred slice. A
    /// missing, malformed, or unrecognized slice invalidates the whole set.
    static func executableUUIDs(path: String) -> Set<UUID>? {
        var ids: Set<UUID> = []
        var valid = true
        let status = macho_for_each_slice(path) { header, _, size, stop in
            let bytes = UnsafeRawBufferPointer(start: header, count: size)
            guard let id = sliceUUID(bytes) else {
                valid = false
                stop.pointee = true
                return
            }
            ids.insert(id)
        }
        guard status == 0, valid, !ids.isEmpty else { return nil }
        return ids
    }

    static func sliceUUID(_ slice: UnsafeRawBufferPointer) -> UUID? {
        let size = MemoryLayout<mach_header_64>.size
        guard slice.count >= size else { return nil }
        let header = slice.loadUnaligned(as: mach_header_64.self)
        guard header.magic == MH_MAGIC_64, header.filetype == MH_EXECUTE,
              Int(header.sizeofcmds) <= slice.count - size else { return nil }
        var offset = size
        let end = size + Int(header.sizeofcmds)
        var result: UUID?
        for _ in 0..<header.ncmds {
            guard end - offset >= MemoryLayout<load_command>.size else { return nil }
            let command = slice.loadUnaligned(fromByteOffset: offset, as: load_command.self)
            let length = Int(command.cmdsize)
            guard length >= MemoryLayout<load_command>.size, length <= end - offset else { return nil }
            if command.cmd == LC_UUID {
                guard result == nil, length == MemoryLayout<uuid_command>.size else { return nil }
                let uuid = slice.loadUnaligned(fromByteOffset: offset, as: uuid_command.self).uuid
                result = UUID(uuid: uuid)
            }
            offset += length
        }
        return offset == end && result != zero ? result : nil
    }
}
