import Foundation

// Self-test for Test Drive (DriveCheck.swift): a tiny real speed test in a temporary folder,
// diskutil plist parsing from canned output and from the real `diskutil info -plist /`, and the
// sizing, wording and history rules.

enum DriveCheckTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let root = base + "/drivecheck"
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)

        // 1. A stale test folder from an interrupted run is removed by the next test.
        let stale = root + "/" + DriveSpeedTest.marker + "-dead1234"
        try? fm.createDirectory(atPath: stale + "/small", withIntermediateDirectories: true)
        fm.createFile(atPath: stale + "/test.bin", contents: Data(count: 4096))
        fm.createFile(atPath: root + "/keep.txt", contents: Data("mine".utf8))

        // 2. A tiny speed test: 64 MB big file, 50 small files.
        let test = DriveSpeedTest(root: root, bytes: 64 << 20, smallCount: 50)
        let out = test.run()
        check(out.error == nil && !out.cancelled, "drive speed test runs (\(out.error ?? "ok"))")
        check((out.writeMBps ?? 0) > 0 && (out.readMBps ?? 0) > 0,
              "drive speed test measures write and read (\(DriveVerdict.mb(out.writeMBps ?? 0)) / \(DriveVerdict.mb(out.readMBps ?? 0)) MB/s)")
        check((out.smallWritePerSecond ?? 0) > 0 && (out.smallReadPerSecond ?? 0) > 0, "drive speed test times small files")
        check(DriveSpeedTest.leftovers(in: root).isEmpty, "drive speed test leaves no test files, and clears stale ones")
        check(fm.fileExists(atPath: root + "/keep.txt"), "drive speed test leaves other files alone")
        let p = test.progress()
        check(p.stage == .cleaning && p.fraction == 1, "drive speed test progress ends complete")

        // 3. Cancelling still cleans up.
        let cancelled = DriveSpeedTest(root: root, bytes: 64 << 20, smallCount: 10)
        cancelled.cancel()
        let co = cancelled.run()
        check(co.cancelled && DriveSpeedTest.leftovers(in: root).isEmpty, "a cancelled drive test stops and removes its files")

        // 4. Sizing: a tenth of free space at most, never under 1 GB free.
        let gb: Int64 = 1_000_000_000
        check(DriveSpeedTest.plannedBytes(chosen: 4 * gb, free: 500 * gb).map { $0 > 3 * gb && $0 <= 4 * gb } == true, "test size keeps the size picked when there's room")
        check(DriveSpeedTest.plannedBytes(chosen: 4 * gb, free: 20 * gb).map { $0 <= 2 * gb && $0 > gb } == true, "test size shrinks to a tenth of free space")
        check(DriveSpeedTest.plannedBytes(chosen: 4 * gb, free: gb) == nil, "no big-file test with about 1 GB free")

        // 5. Canned diskutil output.
        func info(_ xml: String) -> DiskutilInfo? { DiskutilInfo.parse(Data(xml.utf8)) }
        let internalVol = info(Self.internalAPFS)
        check(internalVol?.smart == .verified, "diskutil: SMART Verified is read")
        check(internalVol?.physicalStores == ["disk0s2"], "diskutil: APFS physical store is read")
        check(internalVol?.encrypted == true && internalVol?.solidState == true && internalVol?.blockSize == 4096,
              "diskutil: encryption, solid state and block size are read")
        check(internalVol?.busProtocol == "Apple Fabric" && internalVol?.parentWholeDisk == "disk3", "diskutil: protocol and whole disk are read")
        let usb = info(Self.usbExFAT)
        check(usb?.smart == .notSupported && usb?.busProtocol == "USB" && usb?.fileSystemType == "exfat",
              "diskutil: a USB drive without SMART is read")
        check(usb?.encrypted == false && usb?.mediaName == "Samsung PSSD T7 Media", "diskutil: media name and no encryption")
        check(info(Self.failing)?.smart == .failing, "diskutil: SMART Failing is read")
        check(info("not a plist") == nil, "diskutil: junk output is rejected")

        var h = DriveHealth()
        h.diskutilWorked = true
        h.smart = .notSupported
        h.busProtocol = "USB"
        check(h.sentence.text.contains("USB") && h.sentence.tone == .neutral, "health: USB without SMART reads as normal")
        h.smart = .failing
        check(h.sentence.tone == .bad, "health: a failing drive is a strong warning")
        h.fsType = "msdos"
        check(h.formatNote?.contains("4 GB") == true, "health: FAT32 warns about 4 GB files")
        check(DriveHealthProbe.server(fromMount: "//troy@studio-nas._smb._tcp.local/Media") == "studio-nas._smb._tcp.local"
              && DriveHealthProbe.server(fromMount: "nas:/export/media") == "nas", "health: server name from a share's mount")

        // 6. The real thing, on this Mac's startup disk.
        if let d = DriveHealthProbe.diskutilInfo("/") {
            let real = DiskutilInfo(d)
            check(real.deviceIdentifier?.hasPrefix("disk") == true, "diskutil info -plist / parses (\(real.deviceIdentifier ?? "?"), SMART \(real.smart.rawValue))")
        } else {
            check(false, "diskutil info -plist / runs and parses")
        }
        let probed = DriveHealthProbe.probe(path: "/")
        check(probed.diskutilWorked && !probed.fsName.isEmpty, "health probe of the startup disk (\(probed.fsName), \(probed.sentence.text))")

        // 7. Verdict wording and history.
        var o = DriveSpeedOutcome()
        o.writeMBps = 412
        o.readMBps = 528
        let sentence = DriveVerdict.sentence(o)
        check(sentence.hasPrefix("Writes 412 MB/s, reads 528 MB/s.") && sentence.contains("ProRes") && sentence.contains("256 GB card"),
              "verdict sentence: \(sentence)")
        check(DriveVerdict.codecs.contains { DriveVerdict.plays($0, read: 528) } && !DriveVerdict.plays(DriveVerdict.codecs.last!, read: 528),
              "codec list marks what plays and what doesn't")
        let usb2 = DeviceClass(label: "a USB 2 connection", mbps: 35, filesPerSecond: 800)
        var slow = DriveSpeedOutcome()
        slow.writeMBps = 30
        slow.readMBps = 33
        check(DriveVerdict.paceNote(slow, expected: usb2)?.contains("USB 2") == true, "a USB 2 link is named")

        let file = URL(fileURLWithPath: root + "/DriveTests.json")
        let then = DriveTestRecord(date: Date(timeIntervalSinceNow: -86_400 * 30), volumeKey: "K", volumeName: "Footage SSD",
                                   writeMBps: 400, readMBps: 500, smallWritePerSecond: 2000, smallReadPerSecond: 3000,
                                   smart: "verified", testBytes: 4 << 30)
        var now = then
        now.id = UUID()
        now.date = Date()
        now.writeMBps = 250
        DriveTestHistory.add(then, file: file)
        let all = DriveTestHistory.add(now, file: file)
        let mine = DriveTestHistory.records(for: "K", in: DriveTestHistory.load(from: file))
        check(all.count == 2 && mine.count == 2 && mine.first?.writeMBps == 250, "test history is saved and read back, newest first")
        check(DriveTestHistory.dropNote(current: now, previous: then)?.contains("38%") == true, "a speed drop over 25% is noted")
        check(DriveTestHistory.lastLine(now).contains("250 MB/s write"), "last-tested line reads well")
    }

    // MARK: canned `diskutil info -plist` output (trimmed)

    static let internalAPFS = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>APFSContainerReference</key><string>disk3</string>
        <key>APFSPhysicalStores</key>
        <array>
            <dict><key>APFSPhysicalStore</key><string>disk0s2</string></dict>
        </array>
        <key>BusProtocol</key><string>Apple Fabric</string>
        <key>DeviceBlockSize</key><integer>4096</integer>
        <key>DeviceIdentifier</key><string>disk3s5</string>
        <key>Encryption</key><true/>
        <key>FileVault</key><true/>
        <key>FilesystemName</key><string>APFS</string>
        <key>FilesystemType</key><string>apfs</string>
        <key>Internal</key><true/>
        <key>MediaName</key><string></string>
        <key>MountPoint</key><string>/System/Volumes/Data</string>
        <key>ParentWholeDisk</key><string>disk3</string>
        <key>SMARTStatus</key><string>Verified</string>
        <key>SolidState</key><true/>
        <key>VolumeAllocationBlockSize</key><integer>4096</integer>
        <key>VolumeName</key><string>Data</string>
        <key>VolumeUUID</key><string>0A1B2C3D-0000-4000-8000-123456789ABC</string>
        <key>WritableVolume</key><true/>
    </dict>
    </plist>
    """

    static let usbExFAT = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>BusProtocol</key><string>USB</string>
        <key>DeviceBlockSize</key><integer>512</integer>
        <key>DeviceIdentifier</key><string>disk4s2</string>
        <key>Encryption</key><false/>
        <key>FilesystemName</key><string>ExFAT</string>
        <key>FilesystemType</key><string>exfat</string>
        <key>Internal</key><false/>
        <key>MediaName</key><string>Samsung PSSD T7 Media</string>
        <key>MountPoint</key><string>/Volumes/Footage SSD</string>
        <key>ParentWholeDisk</key><string>disk4</string>
        <key>SMARTStatus</key><string>Not Supported</string>
        <key>SolidState</key><true/>
        <key>VolumeAllocationBlockSize</key><integer>131072</integer>
        <key>VolumeName</key><string>Footage SSD</string>
        <key>WritableVolume</key><true/>
    </dict>
    </plist>
    """

    static let failing = """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0">
    <dict>
        <key>BusProtocol</key><string>SATA</string>
        <key>DeviceIdentifier</key><string>disk5s2</string>
        <key>MediaName</key><string>WDC WD40EFRX</string>
        <key>SMARTStatus</key><string>Failing</string>
        <key>SolidState</key><false/>
    </dict>
    </plist>
    """
}
