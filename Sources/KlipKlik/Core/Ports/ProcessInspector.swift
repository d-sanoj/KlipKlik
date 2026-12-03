import Darwin
import Foundation

/// Reads what the kernel knows about a process, straight from `libproc` and
/// `sysctl` — no `ps` or `lsof` to spawn, so a whole port list costs
/// microseconds per process instead of a subprocess each.
///
/// Every call works for the user's own processes. For another user's (or
/// root's) the kernel refuses, and the answer is `nil` or empty.
enum ProcessInspector {
    struct BSDInfo {
        let parentPID: Int32
        let uid: uid_t
        let name: String
        let startDate: Date?
    }

    /// The executable on disk, symlinks resolved.
    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    static func bsdInfo(_ pid: Int32) -> BSDInfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        // `pbi_name` holds up to 32 characters; `pbi_comm` is cut at 16.
        var name = withUnsafeBytes(of: info.pbi_name) { cString(in: $0) }
        if name.isEmpty { name = withUnsafeBytes(of: info.pbi_comm) { cString(in: $0) } }
        let start = info.pbi_start_tvsec > 0
            ? Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                   + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
            : nil
        return BSDInfo(parentPID: Int32(info.pbi_ppid), uid: info.pbi_uid, name: name, startDate: start)
    }

    /// The directory the process is running in.
    static func workingDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { cString(in: $0) }
        return path.isEmpty ? nil : path
    }

    /// Resident memory and CPU time used so far.
    static func usage(_ pid: Int32) -> (residentBytes: UInt64, cpuSeconds: Double)? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        // Mach time units: nanoseconds on Intel, 24 MHz ticks on Apple silicon.
        let ticks = Double(info.pti_total_user + info.pti_total_system)
        return (info.pti_resident_size, ticks * timebase / 1_000_000_000)
    }

    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info.denom == 0 ? 1 : Double(info.numer) / Double(info.denom)
    }()

    /// The arguments it was started with, and the few environment variables
    /// that say which project it belongs to. The rest of the environment is
    /// never kept: it is where API keys and tokens live.
    static func arguments(_ pid: Int32) -> ProcessArguments? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return ProcessArguments.parse(Array(buffer.prefix(size)))
    }

    /// The user name for a uid, cached: there are only ever a handful.
    static func userName(_ uid: uid_t) -> String {
        userNamesLock.lock()
        defer { userNamesLock.unlock() }
        if let cached = userNames[uid] { return cached }
        let name = getpwuid(uid).flatMap { String(validatingUTF8: $0.pointee.pw_name) } ?? String(uid)
        userNames[uid] = name
        return name
    }

    private static var userNames: [uid_t: String] = [:]
    private static let userNamesLock = NSLock()

    private static func cString(in bytes: UnsafeRawBufferPointer) -> String {
        let end = bytes.firstIndex(of: 0) ?? bytes.count
        return String(decoding: bytes[..<end], as: UTF8.self)
    }
}

/// The `KERN_PROCARGS2` block: an `Int32` argument count, the executable
/// path, NUL padding, then `argc` NUL-terminated arguments followed by the
/// environment. Separate so it can be tested on a hand-built buffer.
struct ProcessArguments: Hashable {
    /// Environment variables worth knowing about. Anything else — tokens,
    /// passwords, keys — is skipped while parsing and never stored.
    static let keptEnvironment: Set<String> = [
        "VIRTUAL_ENV", "CONDA_DEFAULT_ENV", "CONDA_PREFIX", "FLASK_APP",
        "DJANGO_SETTINGS_MODULE", "NODE_ENV", "RAILS_ENV", "PWD"
    ]

    var arguments: [String]
    var environment: [String: String]

    static func parse(_ bytes: [UInt8]) -> ProcessArguments? {
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }
        let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc >= 0, argc < 100_000 else { return nil }
        var index = MemoryLayout<Int32>.size

        // Executable path, then the padding after it.
        while index < bytes.count, bytes[index] != 0 { index += 1 }
        while index < bytes.count, bytes[index] == 0 { index += 1 }

        func nextString() -> String? {
            guard index < bytes.count else { return nil }
            let start = index
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            let string = String(decoding: bytes[start..<index], as: UTF8.self)
            index += 1
            return string
        }

        var arguments: [String] = []
        arguments.reserveCapacity(argc)
        for _ in 0..<argc {
            guard let argument = nextString() else { break }
            arguments.append(argument)
        }

        var environment: [String: String] = [:]
        while let entry = nextString(), !entry.isEmpty {
            guard let equals = entry.firstIndex(of: "=") else { continue }
            let key = String(entry[..<equals])
            if keptEnvironment.contains(key) {
                environment[key] = String(entry[entry.index(after: equals)...])
            }
        }
        return ProcessArguments(arguments: arguments, environment: environment)
    }
}
