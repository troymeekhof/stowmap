import Foundation

// "Test Drive": how fast a drive really writes and reads (big files and lots of small ones), what
// that means for editing and offloading, and what the drive says about its own health. The test
// writes only inside a hidden ".stowmap-speedtest-…" folder and always removes it; a folder left by
// a crash is removed by the next test on that drive.

// MARK: - Speed test

enum DriveTestStage: Int, Sendable {
    case preparing, writing, reading, smallWriting, smallReading, cleaning, finished
}

struct DriveTestProgress: Sendable {
    var stage: DriveTestStage = .preparing
    var bytesDone: Int64 = 0         // big file, current stage
    var bytesTotal: Int64 = 0
    var filesDone = 0                // small files, current stage
    var filesTotal = 0

    /// The whole test, 0…1. Big-file stages carry most of the weight.
    var fraction: Double {
        let big = bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0
        let small = filesTotal > 0 ? min(1, Double(filesDone) / Double(filesTotal)) : 0
        let hasBig = bytesTotal > 0, hasSmall = filesTotal > 0
        let wBig = hasBig ? (hasSmall ? 0.4 : 0.5) : 0
        let wSmall = hasSmall ? (hasBig ? 0.1 : 0.5) : 0
        switch stage {
        case .preparing: return 0
        case .writing: return big * wBig
        case .reading: return wBig + big * wBig
        case .smallWriting: return 2 * wBig + small * wSmall
        case .smallReading: return 2 * wBig + wSmall + small * wSmall
        case .cleaning, .finished: return 1
        }
    }
}

struct DriveSpeedOutcome: Sendable {
    var writeMBps: Double?
    var readMBps: Double?
    var smallWritePerSecond: Double?
    var smallReadPerSecond: Double?
    var testBytes: Int64 = 0
    var smallCount = 0
    var cancelled = false
    var error: String?
}

/// Runs on a worker thread (`run()` blocks); `progress()` and `cancel()` may be called from anywhere.
final class DriveSpeedTest: @unchecked Sendable {
    static let marker = ".stowmap-speedtest"
    static let chunk = 8 << 20                 // 8 MB, page aligned
    static let smallDefaultCount = 2000
    static let smallDefaultSize = 64 << 10      // 64 KB

    private static let activeLock = NSLock()
    private static var active = Set<String>()

    let root: String
    let bytes: Int64
    let smallCount: Int
    let smallSize: Int

    private let lock = NSLock()
    private var prog = DriveTestProgress()
    private var cancelled = false

    private struct Stop: Error { let message: String? }      // nil message = cancelled

    init(root: String, bytes: Int64, smallCount: Int = DriveSpeedTest.smallDefaultCount,
         smallSize: Int = DriveSpeedTest.smallDefaultSize) {
        self.root = root
        self.bytes = max(0, bytes)
        self.smallCount = max(0, smallCount)
        self.smallSize = max(4096, smallSize)
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func progress() -> DriveTestProgress {
        lock.lock(); defer { lock.unlock() }
        return prog
    }

    private func update(_ change: (inout DriveTestProgress) -> Void) {
        lock.lock(); change(&prog); lock.unlock()
    }

    /// How big the big file should be: the size picked, but at most a tenth of the free space and
    /// never leaving less than 1 GB free. Nil when there isn't room for a meaningful test.
    static func plannedBytes(chosen: Int64, free: Int64) -> Int64? {
        let c = Int64(chunk)
        let size = min(chosen, free / 10) / c * c
        guard size >= 64 << 20, free >= (1 << 30) + size else { return nil }
        return size
    }

    /// Whether the small-file test fits too.
    static func smallFits(free: Int64, count: Int = smallDefaultCount, size: Int = smallDefaultSize) -> Bool {
        free >= (1 << 30) + Int64(count) * Int64(size)
    }

    // MARK: run

    func run() -> DriveSpeedOutcome {
        var out = DriveSpeedOutcome()
        out.testBytes = bytes
        out.smallCount = smallCount
        Self.removeStale(in: root)

        let folder = (root as NSString).appendingPathComponent(Self.marker + "-" + String(UUID().uuidString.prefix(8)))
        guard mkdir(folder, 0o755) == 0 else {
            out.error = "Stowmap couldn't make its test folder on this drive (\(Self.errorText()))."
            return out
        }
        Self.setActive(folder, true)
        defer {
            try? FileManager.default.removeItem(atPath: folder)
            Self.setActive(folder, false)
        }

        var raw: UnsafeMutableRawPointer? = nil
        guard posix_memalign(&raw, 16384, Self.chunk) == 0, let buf = raw else {
            out.error = "Stowmap ran out of memory for the test."
            return out
        }
        defer { free(buf) }
        Self.fillRandom(buf, Self.chunk)

        do {
            if bytes > 0 {
                let big = folder + "/test.bin"
                update { $0.stage = .writing; $0.bytesTotal = bytes; $0.bytesDone = 0; $0.filesTotal = smallCount }
                let w = try writeBig(big, buf)
                out.writeMBps = Double(bytes) / w / 1_000_000
                update { $0.stage = .reading; $0.bytesDone = 0 }
                let r = try readBig(big, buf)
                out.readMBps = Double(bytes) / r / 1_000_000
                _ = unlink(big)
            }
            if smallCount > 0 {
                let dir = folder + "/small"
                guard mkdir(dir, 0o755) == 0 else { throw Stop(message: "Stowmap couldn't make the small-file folder (\(Self.errorText()))") }
                update { $0.stage = .smallWriting; $0.filesTotal = smallCount; $0.filesDone = 0
                    if $0.bytesTotal > 0 { $0.bytesDone = $0.bytesTotal } }
                let w = try writeSmall(dir, buf)
                out.smallWritePerSecond = Double(smallCount) / w
                update { $0.stage = .smallReading; $0.filesDone = 0 }
                let r = try readSmall(dir, buf)
                out.smallReadPerSecond = Double(smallCount) / r
            }
        } catch let stop as Stop {
            if let m = stop.message { out.error = m } else { out.cancelled = true }
        } catch {
            out.error = error.localizedDescription
        }
        update { $0.stage = .cleaning }
        return out
    }

    // MARK: big file

    private func writeBig(_ path: String, _ buf: UnsafeMutableRawPointer) throws -> Double {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw Stop(message: "Stowmap couldn't create the test file (\(Self.errorText())).") }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let start = DispatchTime.now().uptimeNanoseconds
        var done: Int64 = 0
        var counter: UInt64 = 1
        while done < bytes {
            if isCancelled { throw Stop(message: nil) }
            let n = Int(min(Int64(Self.chunk), bytes - done))
            Self.stamp(buf, n, counter)
            counter += 1
            try writeAll(fd, buf, n)
            done += Int64(n)
            let now = done
            update { $0.bytesDone = now }
        }
        // The time includes getting everything onto the drive, not just into its cache.
        if fcntl(fd, F_FULLFSYNC, 0) != 0 { _ = fsync(fd) }
        return Self.seconds(since: start)
    }

    private func readBig(_ path: String, _ buf: UnsafeMutableRawPointer) throws -> Double {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw Stop(message: "Stowmap couldn't open the test file again (\(Self.errorText())).") }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let start = DispatchTime.now().uptimeNanoseconds
        var done: Int64 = 0
        while true {
            if isCancelled { throw Stop(message: nil) }
            let n = read(fd, buf, Self.chunk)
            if n < 0 {
                if errno == EINTR { continue }
                throw Stop(message: "Reading the test file failed (\(Self.errorText())).")
            }
            if n == 0 { break }
            done += Int64(n)
            let now = done
            update { $0.bytesDone = now }
        }
        let secs = Self.seconds(since: start)
        guard done == bytes else { throw Stop(message: "The test file came back shorter than it was written.") }
        return secs
    }

    // MARK: small files

    private func writeSmall(_ dir: String, _ buf: UnsafeMutableRawPointer) throws -> Double {
        let size = min(smallSize, Self.chunk)
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<smallCount {
            if isCancelled { throw Stop(message: nil) }
            let fd = open(dir + "/f\(i).bin", O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { throw Stop(message: "Stowmap couldn't create a small test file (\(Self.errorText())).") }
            _ = fcntl(fd, F_NOCACHE, 1)
            Self.stamp(buf, size, UInt64(i) &+ 0x5151)
            do { try writeAll(fd, buf, size) } catch { close(fd); throw error }
            if i == smallCount - 1, fcntl(fd, F_FULLFSYNC, 0) != 0 { _ = fsync(fd) }
            close(fd)
            update { $0.filesDone = i + 1 }
        }
        return Self.seconds(since: start)
    }

    private func readSmall(_ dir: String, _ buf: UnsafeMutableRawPointer) throws -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<smallCount {
            if isCancelled { throw Stop(message: nil) }
            let fd = open(dir + "/f\(i).bin", O_RDONLY)
            guard fd >= 0 else { throw Stop(message: "A small test file went missing (\(Self.errorText())).") }
            _ = fcntl(fd, F_NOCACHE, 1)
            while true {
                let n = read(fd, buf, Self.chunk)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
            }
            close(fd)
            update { $0.filesDone = i + 1 }
        }
        return Self.seconds(since: start)
    }

    // MARK: helpers

    private func writeAll(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ count: Int) throws {
        var off = 0
        while off < count {
            let w = write(fd, buf.advanced(by: off), count - off)
            if w < 0 {
                if errno == EINTR { continue }
                throw Stop(message: errno == ENOSPC ? "The drive filled up during the test." : "Writing failed (\(Self.errorText())).")
            }
            if w == 0 { throw Stop(message: "The drive stopped accepting data.") }
            off += w
        }
    }

    private static func seconds(since start: UInt64) -> Double {
        max(1e-6, Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000_000)
    }

    private static func errorText() -> String { String(cString: strerror(errno)) }

    /// Random-looking bytes, so drives and servers that compress or deduplicate can't cheat.
    private static func fillRandom(_ buf: UnsafeMutableRawPointer, _ size: Int) {
        var x: UInt64 = 0x9E37_79B9_7F4A_7C15 ^ UInt64(UInt32(truncatingIfNeeded: getpid()))
        var off = 0
        while off + 8 <= size {
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            buf.storeBytes(of: x &* 0x2545_F491_4F6C_DD1D, toByteOffset: off, as: UInt64.self)
            off += 8
        }
    }

    /// Changes the first word of every 4 KB block so no two chunks are alike.
    private static func stamp(_ buf: UnsafeMutableRawPointer, _ size: Int, _ counter: UInt64) {
        var off = 0
        while off + 8 <= size {
            buf.storeBytes(of: counter &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(off), toByteOffset: off, as: UInt64.self)
            off += 4096
        }
    }

    private static func setActive(_ folder: String, _ on: Bool) {
        activeLock.lock()
        if on { active.insert(folder) } else { active.remove(folder) }
        activeLock.unlock()
    }

    /// Removes test folders and files left behind by a test that was interrupted (crash, power cut).
    static func removeStale(in root: String) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return }
        activeLock.lock()
        let running = active
        activeLock.unlock()
        for name in names where name.hasPrefix(marker) {
            let path = (root as NSString).appendingPathComponent(name)
            if !running.contains(path) { try? fm.removeItem(atPath: path) }
        }
    }

    /// Test items in a folder (used by the self-test to prove nothing is left behind).
    static func leftovers(in root: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).filter { $0.hasPrefix(marker) }
    }
}

// MARK: - Where to test

enum DriveTestPlace: Sendable, Equatable {
    case folder(String)
    case readOnly
    case noPermission
    case missing
}

enum DriveFS {
    static func info(_ path: String) -> statfs? {
        var fs = statfs()
        return statfs(path, &fs) == 0 ? fs : nil
    }

    static func typeName(_ fs: statfs) -> String {
        var f = fs
        return withUnsafePointer(to: &f.f_fstypename) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: tuple.pointee)) { String(cString: $0) }
        }
    }

    static func mountedFrom(_ fs: statfs) -> String {
        var f = fs
        return withUnsafePointer(to: &f.f_mntfromname) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: tuple.pointee)) { String(cString: $0) }
        }
    }

    static func freeBytes(_ path: String) -> Int64 {
        guard let fs = info(path) else { return 0 }
        return Int64(fs.f_bavail) * Int64(fs.f_bsize)
    }

    static func isLocal(_ fs: statfs) -> Bool { fs.f_flags & UInt32(MNT_LOCAL) != 0 }
    static func isReadOnly(_ fs: statfs) -> Bool { fs.f_flags & UInt32(MNT_RDONLY) != 0 }

    /// The folder the test writes in. The startup disk's root is sealed, so its test goes to the
    /// user's temporary folder, which is on the same drive.
    static func testPlace(volumePath: String, isBoot: Bool) -> DriveTestPlace {
        if isBoot { return .folder((NSTemporaryDirectory() as NSString).standardizingPath) }
        guard let fs = info(volumePath) else { return .missing }
        if isReadOnly(fs) { return .readOnly }
        return access(volumePath, W_OK) == 0 ? .folder(volumePath) : .noPermission
    }
}

// MARK: - Health

enum SMARTState: String, Codable, Sendable {
    case verified, failing, notSupported, unknown

    init(diskutil value: String?) {
        guard let v = value?.lowercased() else { self = .unknown; return }
        if v == "verified" { self = .verified }
        else if v.contains("fail") { self = .failing }
        else if v.contains("not supported") { self = .notSupported }
        else { self = .unknown }
    }
}

/// The fields Stowmap uses from `diskutil info -plist`.
struct DiskutilInfo: Sendable {
    var smart: SMARTState = .unknown
    var mediaName: String?
    var busProtocol: String?
    var solidState: Bool?
    var internalDrive: Bool?
    var encrypted: Bool?
    var fileSystemName: String?
    var fileSystemType: String?
    var blockSize: Int?
    var deviceIdentifier: String?
    var parentWholeDisk: String?
    var physicalStores: [String] = []
    var volumeUUID: String?
    var writable: Bool?

    init(_ d: [String: Any]) {
        func str(_ k: String) -> String? {
            guard let s = d[k] as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        func bool(_ k: String) -> Bool? { (d[k] as? NSNumber)?.boolValue }
        func int(_ k: String) -> Int? { (d[k] as? NSNumber)?.intValue }

        smart = SMARTState(diskutil: str("SMARTStatus"))
        mediaName = str("MediaName") ?? str("IORegistryEntryName")
        busProtocol = str("BusProtocol") ?? str("Protocol")
        solidState = bool("SolidState")
        internalDrive = bool("Internal")
        let enc = bool("Encryption"), fv = bool("FileVault")
        encrypted = (enc == nil && fv == nil) ? nil : ((enc ?? false) || (fv ?? false))
        fileSystemName = str("FilesystemName") ?? str("FilesystemUserVisibleName")
        fileSystemType = str("FilesystemType")
        let alloc = int("VolumeAllocationBlockSize") ?? 0
        blockSize = alloc > 0 ? alloc : int("DeviceBlockSize")
        deviceIdentifier = str("DeviceIdentifier")
        parentWholeDisk = str("ParentWholeDisk")
        physicalStores = ((d["APFSPhysicalStores"] as? [[String: Any]]) ?? []).compactMap { $0["APFSPhysicalStore"] as? String }
        volumeUUID = str("VolumeUUID")
        writable = bool("WritableVolume") ?? bool("Writable")
    }

    static func parse(_ data: Data) -> DiskutilInfo? {
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any], !dict.isEmpty else { return nil }
        return DiskutilInfo(dict)
    }
}

struct DriveHealth: Sendable {
    var isNetwork = false
    var server: String?
    var networkProtocol: String?
    var fsType = ""                  // statfs: apfs, exfat, msdos, hfs, smbfs…
    var fsName = ""                  // what to show: "APFS", "ExFAT", "SMB share"
    var readOnly = false
    var freeBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var smart: SMARTState = .unknown
    var mediaName: String?
    var busProtocol: String?
    var solidState: Bool?
    var internalDrive: Bool?
    var encrypted: Bool?
    var blockSize: Int?
    var deviceIdentifier: String?
    var physicalDisk: String?
    var diskutilWorked = false

    enum Tone: Sendable { case good, neutral, bad }

    /// One plain sentence about the drive's health.
    var sentence: (text: String, tone: Tone) {
        if isNetwork {
            let on = server.map { " on \($0)" } ?? ""
            return ("A network share\(on). Drive health is kept by the server, so check it there.", .neutral)
        }
        let bus = (busProtocol ?? "").lowercased()
        switch smart {
        case .verified:
            return ("Health: verified by the drive's self-monitoring (SMART).", .good)
        case .failing:
            return ("This drive reports that it is failing. Copy what you need off it now and stop using it.", .bad)
        case .notSupported, .unknown:
            if !diskutilWorked { return ("macOS didn't answer when asked about this drive's health.", .neutral) }
            if bus.contains("usb") { return ("This drive doesn't report health over USB. That's normal for most USB enclosures.", .neutral) }
            if bus.contains("secure digital") || bus.contains("sd") { return ("Cards don't report their health. Retire a card that has ever thrown errors.", .neutral) }
            if bus.contains("disk image") || bus.contains("virtual") { return ("This is a disk image, so there's no hardware health to read.", .neutral) }
            if bus.contains("thunderbolt") { return ("This drive doesn't report health over Thunderbolt. Many enclosures don't.", .neutral) }
            return ("This drive doesn't report its health to macOS.", .neutral)
        }
    }

    /// What the format means for media work.
    var formatNote: String? {
        switch fsType.lowercased() {
        case "exfat":
            return "Fine for cards and swapping with PCs, but it has no journaling, so an unplug mid-write can damage it. Don't use it as the only backup."
        case "msdos":
            return "FAT32: files over 4 GB won't fit, so most camera clips will be split or refused."
        case "apfs":
            if solidState == false { return "APFS on a spinning hard drive can slow down as it fills. Mac OS Extended (Journaled) suits hard drives better." }
            return "The right format for an SSD used with Macs."
        case "hfs":
            return "Mac OS Extended: journaled and dependable, a good pick for hard drives."
        case "ntfs":
            return "NTFS: a Mac can read it but can't write to it without extra software."
        case "smbfs", "afpfs", "nfs", "webdav":
            return "Speeds depend on the server and the network as much as on its drives."
        default:
            return nil
        }
    }
}

enum DriveHealthProbe {
    /// `diskutil info -plist <target>`, parsed. Blocks; call off the main thread.
    static func diskutilInfo(_ target: String, timeout: TimeInterval = 20) -> [String: Any]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = ["info", "-plist", target]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        guard p.terminationStatus == 0,
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) else { return nil }
        return obj as? [String: Any]
    }

    /// Everything Test Drive shows about a volume. Blocks (runs diskutil); call off the main thread.
    static func probe(path: String) -> DriveHealth {
        var h = DriveHealth()
        guard let fs = DriveFS.info(path) else { return h }
        h.fsType = DriveFS.typeName(fs)
        h.readOnly = DriveFS.isReadOnly(fs)
        h.freeBytes = Int64(fs.f_bavail) * Int64(fs.f_bsize)
        h.totalBytes = Int64(fs.f_blocks) * Int64(fs.f_bsize)
        let from = DriveFS.mountedFrom(fs)

        if !DriveFS.isLocal(fs) {
            h.isNetwork = true
            h.server = server(fromMount: from)
            switch h.fsType.lowercased() {
            case "smbfs": h.networkProtocol = "SMB"
            case "afpfs": h.networkProtocol = "AFP"
            case "nfs": h.networkProtocol = "NFS"
            case "webdav": h.networkProtocol = "WebDAV"
            default: h.networkProtocol = h.fsType
            }
            h.fsName = "\(h.networkProtocol ?? "Network") share"
            return h
        }

        let target = from.hasPrefix("/dev/") ? String(from.dropFirst(5)) : path
        guard let dict = diskutilInfo(target) else {
            h.fsName = displayName(type: h.fsType, diskutil: nil)
            return h
        }
        h.diskutilWorked = true
        let vol = DiskutilInfo(dict)
        h.fsName = displayName(type: h.fsType, diskutil: vol.fileSystemName)
        h.encrypted = vol.encrypted
        h.blockSize = vol.blockSize
        h.deviceIdentifier = vol.deviceIdentifier
        h.physicalDisk = vol.parentWholeDisk
        merge(vol, into: &h)

        // APFS volumes live in a synthesized container; the drive itself is the physical store.
        if let store = vol.physicalStores.first, let sd = diskutilInfo(store) {
            let s = DiskutilInfo(sd)
            if let whole = s.parentWholeDisk { h.physicalDisk = whole }
            merge(s, into: &h, preferHardware: true)
        }
        // Still nothing from the drive? Ask the whole disk.
        if h.smart == .unknown || h.mediaName == nil, let whole = h.physicalDisk, whole != vol.deviceIdentifier,
           let wd = diskutilInfo(whole) {
            merge(DiskutilInfo(wd), into: &h, preferHardware: true)
        }
        return h
    }

    /// Fills gaps (or, for the physical drive, replaces the synthesized container's answers).
    private static func merge(_ i: DiskutilInfo, into h: inout DriveHealth, preferHardware: Bool = false) {
        if i.smart != .unknown && (h.smart == .unknown || (preferHardware && h.smart == .notSupported)) { h.smart = i.smart }
        if let m = i.mediaName, h.mediaName == nil || preferHardware { h.mediaName = m }
        if let b = i.busProtocol, h.busProtocol == nil || (preferHardware && b.lowercased() != "apfs") { h.busProtocol = b }
        if let s = i.solidState, h.solidState == nil || preferHardware { h.solidState = s }
        if let n = i.internalDrive, h.internalDrive == nil || preferHardware { h.internalDrive = n }
    }

    static func displayName(type: String, diskutil: String?) -> String {
        if let d = diskutil, !d.isEmpty { return d }
        switch type.lowercased() {
        case "apfs": return "APFS"
        case "hfs": return "Mac OS Extended"
        case "exfat": return "ExFAT"
        case "msdos": return "FAT32"
        case "ntfs": return "NTFS"
        default: return type
        }
    }

    /// "//user@nas.local/Media" → "nas.local"; "nas:/export" → "nas".
    static func server(fromMount from: String) -> String? {
        var s = Substring(from)
        if s.hasPrefix("//") {
            s = s.dropFirst(2)
            if let at = s.lastIndex(of: "@") { s = s[s.index(after: at)...] }
            if let slash = s.firstIndex(of: "/") { s = s[..<slash] }
            return s.isEmpty ? nil : String(s)
        }
        if let colon = s.firstIndex(of: ":") { return String(s[..<colon]) }
        return nil
    }
}

// MARK: - What the numbers mean

struct CodecRate: Sendable, Identifiable {
    let name: String
    let detail: String
    let mbps: Double            // megabytes a second
    var id: String { name }
}

enum DriveVerdict {
    /// Common camera and edit formats, slowest first. Rates in MB/s (bits ÷ 8), rounded.
    static let codecs: [CodecRate] = [
        CodecRate(name: "ProRes 422 Proxy, UHD 24p", detail: "145 Mb/s", mbps: 18),
        CodecRate(name: "H.264 or HEVC from a camera", detail: "100–200 Mb/s", mbps: 25),
        CodecRate(name: "BRAW 8:1, 4K 24p", detail: "about 25 MB/s", mbps: 25),
        CodecRate(name: "ProRes 422 HQ, 1080p 30", detail: "220 Mb/s", mbps: 28),
        CodecRate(name: "BRAW 5:1, 4K 24p", detail: "about 40 MB/s", mbps: 40),
        CodecRate(name: "ProRes 4444, 1080p 30", detail: "330 Mb/s", mbps: 41),
        CodecRate(name: "ProRes 422 LT, UHD 30p", detail: "409 Mb/s", mbps: 51),
        CodecRate(name: "ProRes 422, UHD 24p", detail: "471 Mb/s", mbps: 59),
        CodecRate(name: "BRAW 8:1, 6K 24p", detail: "about 60 MB/s", mbps: 60),
        CodecRate(name: "BRAW 3:1, 4K 24p", detail: "about 67 MB/s", mbps: 67),
        CodecRate(name: "ProRes 422, UHD 30p", detail: "589 Mb/s", mbps: 74),
        CodecRate(name: "All-Intra H.264, 4K 60p", detail: "about 600 Mb/s", mbps: 75),
        CodecRate(name: "ProRes 422 HQ, UHD 24p", detail: "707 Mb/s", mbps: 88),
        CodecRate(name: "BRAW 5:1, 6K 24p", detail: "about 97 MB/s", mbps: 97),
        CodecRate(name: "ProRes 422 HQ, UHD 30p", detail: "884 Mb/s", mbps: 111),
        CodecRate(name: "ProRes 4444, UHD 24p", detail: "1,061 Mb/s", mbps: 133),
        CodecRate(name: "BRAW 3:1, 6K 24p", detail: "about 161 MB/s", mbps: 161),
        CodecRate(name: "ProRes 4444, UHD 30p", detail: "1,326 Mb/s", mbps: 166),
        CodecRate(name: "ARRIRAW 3.4K, 24p", detail: "about 270 MB/s", mbps: 270),
        CodecRate(name: "ARRIRAW 4.5K LF, 24p", detail: "about 500 MB/s", mbps: 500),
    ]

    /// Headroom so playback doesn't stutter when the drive is also doing something else.
    static let playbackHeadroom = 1.25

    static func plays(_ c: CodecRate, read: Double?) -> Bool { (read ?? 0) >= c.mbps * playbackHeadroom }
    static func records(_ c: CodecRate, write: Double?) -> Bool { (write ?? 0) >= c.mbps * playbackHeadroom }

    /// The headline: "Writes 412 MB/s, reads 528 MB/s. Fast enough to edit UHD ProRes 422 HQ, and to
    /// offload a 256 GB card in about 9 minutes."
    static func sentence(_ o: DriveSpeedOutcome) -> String {
        var parts: [String] = []
        switch (o.writeMBps, o.readMBps) {
        case let (w?, r?): parts.append("Writes \(mb(w)) MB/s, reads \(mb(r)) MB/s.")
        case (nil, let r?): parts.append("Reads \(mb(r)) MB/s.")
        case (let w?, nil): parts.append("Writes \(mb(w)) MB/s.")
        default: break
        }
        guard o.readMBps != nil || o.writeMBps != nil else { return parts.joined(separator: " ") }

        let ladder: [(String, Double)] = [
            ("UHD ProRes 4444", 166), ("UHD ProRes 422 HQ", 111), ("UHD ProRes 422", 74),
            ("UHD ProRes 422 LT", 51), ("1080p ProRes 422 HQ", 28), ("ProRes Proxy", 18),
        ]
        let edit = ladder.first(where: { (o.readMBps ?? 0) >= $0.1 * playbackHeadroom })?.0
        let offload = o.writeMBps.map { "offload a 256 GB card in about \(duration(256_000_000_000 / ($0 * 1_000_000)))" }

        if let edit, let offload {
            parts.append("Fast enough to edit \(edit), and to \(offload).")
        } else if let edit {
            parts.append("Fast enough to edit \(edit).")
        } else if o.readMBps != nil {
            parts.append("Too slow to play even ProRes Proxy smoothly. Fine for storage and backups.")
            if let offload { parts.append("It would \(offload).") }
        } else if let offload {
            parts.append("Enough to \(offload).")
        }
        return parts.joined(separator: " ")
    }

    /// Small-file result in plain words.
    static func smallFilesSentence(_ o: DriveSpeedOutcome) -> String? {
        guard let w = o.smallWritePerSecond, let r = o.smallReadPerSecond else { return nil }
        var s = "Small files: \(count(w)) a second written, \(count(r)) read."
        if w < 300 {
            s += " Photos, sound and sidecar files will copy much slower than video clips here."
        } else if w >= 2000 {
            s += " Folders full of photos and sidecar files won't slow it down much."
        }
        return s
    }

    /// Says when the result is well under what the drive's connection should manage.
    static func paceNote(_ o: DriveSpeedOutcome, expected: DeviceClass?) -> String? {
        guard let e = expected else { return nil }
        let best = max(o.writeMBps ?? 0, o.readMBps ?? 0)
        guard best > 0 else { return nil }
        let usual = e.mbps >= 100 ? (e.mbps / 50).rounded() * 50 : (e.mbps / 5).rounded() * 5
        if e.label.contains("USB 2") {
            return "This drive is on a USB 2 link, which tops out around 35 MB/s. A USB 3 port or cable would make it much faster."
        }
        if best < e.mbps * 0.4 {
            let hint: String
            if e.label.contains("network") { hint = "The server may be busy, or the Mac may be on Wi-Fi." }
            else if e.label.contains("USB") { hint = "Check the cable and port." }
            else if e.label.contains("internal") { hint = "Another app may be using the drive heavily." }
            else { hint = "Check the cable, or whether the drive is nearly full." }
            return "That's well under what \(e.label) usually manages, about \(Int(usual)) MB/s. \(hint)"
        }
        if e.label.contains("network"), best >= e.mbps * 0.7 {
            return "That's about all \(e.label) can carry, so the network sets the pace here, not the drives."
        }
        return nil
    }

    static func mb(_ v: Double) -> String {
        v >= 100 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }

    static func count(_ v: Double) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: Int(v.rounded())), number: .decimal)
    }

    static func duration(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded())
        if m < 1 { return "a minute" }
        if m < 60 { return m == 1 ? "1 minute" : "\(m) minutes" }
        let h = m / 60, rest = m % 60
        return rest == 0 ? "\(h) hr" : "\(h) hr \(rest) min"
    }
}

// MARK: - History

struct DriveTestRecord: Codable, Identifiable, Sendable {
    var id = UUID()
    var date: Date
    var volumeKey: String
    var volumeName: String
    var writeMBps: Double?
    var readMBps: Double?
    var smallWritePerSecond: Double?
    var smallReadPerSecond: Double?
    var smart: String
    var testBytes: Int64
}

enum DriveTestHistory {
    static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Stowmap", isDirectory: true).appendingPathComponent("DriveTests.json")
    }

    static func key(for v: Volume) -> String { v.uuid ?? ("name:" + v.name) }

    static func load(from file: URL = url) -> [DriveTestRecord] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode([DriveTestRecord].self, from: data)) ?? []
    }

    static func save(_ all: [DriveTestRecord], to file: URL = url) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(all) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// Tests of one drive, newest first.
    static func records(for key: String, in all: [DriveTestRecord]) -> [DriveTestRecord] {
        all.filter { $0.volumeKey == key }.sorted { $0.date > $1.date }
    }

    /// Adds a result and keeps the file to the last 500 tests.
    @discardableResult
    static func add(_ r: DriveTestRecord, file: URL = url) -> [DriveTestRecord] {
        var all = load(from: file)
        all.append(r)
        if all.count > 500 { all.removeFirst(all.count - 500) }
        save(all, to: file)
        return all
    }

    static func shortDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year) ? "MMMd" : "MMMdyyyy")
        return f.string(from: d)
    }

    /// "Last tested Nov 12: 405 MB/s write."
    static func lastLine(_ r: DriveTestRecord) -> String {
        var s = "Last tested \(shortDate(r.date))"
        if let w = r.writeMBps { s += ": \(DriveVerdict.mb(w)) MB/s write" }
        else if let rd = r.readMBps { s += ": \(DriveVerdict.mb(rd)) MB/s read" }
        return s + "."
    }

    /// A note when this test is more than 25% slower than the one before.
    static func dropNote(current: DriveTestRecord, previous: DriveTestRecord) -> String? {
        func drop(_ now: Double?, _ then: Double?) -> Double? {
            guard let now, let then, then > 0, now < then * 0.75 else { return nil }
            return 1 - now / then
        }
        let when = shortDate(previous.date)
        let w = drop(current.writeMBps, previous.writeMBps), r = drop(current.readMBps, previous.readMBps)
        switch (w, r) {
        case let (w?, r?):
            return "Writes are \(Int((w * 100).rounded()))% and reads \(Int((r * 100).rounded()))% slower than on \(when). A drive that keeps slowing down may be wearing out."
        case (let w?, nil):
            return "Writes are \(Int((w * 100).rounded()))% slower than on \(when). A nearly full or wearing SSD slows down like this."
        case (nil, let r?):
            return "Reads are \(Int((r * 100).rounded()))% slower than on \(when). Check the cable, and whether something else was using the drive."
        default:
            return nil
        }
    }
}
