import Foundation
import CoreGraphics
import ImageIO

// Self-test for camera metadata (CameraMeta.swift): canned sidecars of each kind, the metadata-key mapper,
// file-name conventions, a JPEG with EXIF written by ImageIO, and a real movie with a Sony sidecar through the
// report's clip analysis. Part of `Stowmap --selftest`.
enum CameraMetaTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let dir = base + "/camera-meta"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func near(_ a: Double?, _ b: Double, _ tol: Double = 0.001) -> Bool { a.map { abs($0 - b) <= tol } ?? false }

        // 1. Sony M01.XML (NonRealTimeMeta with Device, VideoFrame and RDD 18 camera/lens items).
        let sonyXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20" lastUpdate="2026-03-04T10:11:12+01:00">
          <TargetMaterial umidRef="060A2B340101010501010D4313000000"/>
          <Duration value="240"/>
          <LtcChangeTable tcFps="24" halfStep="false">
            <LtcChange frameCount="0" value="00000001" status="increment"/>
          </LtcChangeTable>
          <CreationDate value="2026-03-04T10:11:12+01:00"/>
          <VideoFormat>
            <VideoRecPort port="DIRECT"/>
            <VideoFrame videoCodec="AVC_3840_2160_HP@L51" captureFps="47.95p" formatFps="23.98p"/>
            <VideoLayout pixel="3840" numOfVerticalLine="2160" aspectRatio="16:9"/>
          </VideoFormat>
          <Device manufacturer="Sony" modelName="ILME-FX6V" serialNo="0012345"/>
          <AcquisitionRecord>
            <Group name="CameraUnitMetadataSet">
              <Item name="CaptureGammaEquation" value="s-log3-cine"/>
              <Item name="CaptureColorPrimaries" value="S-Gamut3Cine"/>
              <Item name="ExposureIndexOfPhotoMeter" value="800"/>
              <Item name="ShutterSpeed_Angle" value="180.0deg"/>
              <Item name="WhiteBalance" value="5600"/>
              <Item name="NeutralDensityFilterWheelSetting" value="1/4"/>
            </Group>
            <Group name="LensUnitMetadataSet">
              <Item name="IrisTNumber" value="T2.0"/>
              <Item name="LensZoomActualFocalLength" value="35.0mm"/>
              <Item name="LensAttributes" value="FE 24-70mm F2.8 GM II"/>
              <Item name="LensSerialNumber" value="99999"/>
            </Group>
          </AcquisitionRecord>
        </NonRealTimeMeta>
        """
        let sony = CameraMeta.fromXML(Data(sonyXML.utf8))
        check(sony.make == "Sony" && sony.model == "ILME-FX6V" && sony.serial == "0012345" && sony.bodyName == "Sony ILME-FX6V",
              "camera meta: Sony XML body, model and serial (\(sony.bodyName ?? "none") \(sony.serial ?? "-"))")
        check(sony.ei == 800 && sony.iso == nil && sony.shutterAngle == 180 && sony.whiteBalance == 5600 && sony.nd == "1/4",
              "camera meta: Sony XML EI, shutter angle, white balance, ND (\(sony.settingsLine ?? "none"))")
        check(sony.iris == "T2" && near(sony.focalLength, 35) && sony.lens == "FE 24-70mm F2.8 GM II",
              "camera meta: Sony XML lens, focal length and T-stop; the lens serial isn't taken as the body's")
        check(near(sony.sensorFps, 47.95) && near(sony.projectFps, 23.98) && sony.offSpeed == true,
              "camera meta: Sony XML capture vs format rate marks off-speed")
        check(sony.captureDate != nil && sony.recordFormat == "AVC_3840_2160_HP@L51", "camera meta: Sony XML date and record format")
        check(sony.settingsLine == "EI 800 · 180° · 5600K · 35mm T2",
              "camera meta: compact settings line (\(sony.settingsLine ?? "none"))")

        // 2. Canon clip XML in the same NonRealTimeMeta shape, and a P2-style XML of plain elements.
        let canonXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.00">
          <Device manufacturer="Canon" modelName="EOS C70" serialNo="463012345678"/>
          <AcquisitionRecord><Group name="CameraUnitMetadataSet">
            <Item name="ISOSensitivity" value="1600"/>
            <Item name="ShutterSpeed_Time" value="1/50"/>
            <Item name="IrisFNumber" value="F4.0"/>
          </Group></AcquisitionRecord>
        </NonRealTimeMeta>
        """
        let canon = CameraMeta.fromXML(Data(canonXML.utf8))
        check(canon.bodyName == "Canon EOS C70" && canon.iso == 1600 && canon.shutterSpeed == "1/50" && canon.iris == "f/4",
              "camera meta: Canon clip XML (\(canon.bodyName ?? "none") · \(canon.settingsLine ?? "none"))")
        let p2XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <P2Main><ClipContent><ClipName>0001AB</ClipName>
          <ClipMetadata><Access><CreationDate>2026-02-01T09:30:00+00:00</CreationDate></Access>
            <Device><Manufacturer>Panasonic</Manufacturer><SerialNo.>K1234</SerialNo.><ModelName>AU-EVA1</ModelName></Device>
            <Shoot><Shooter>Operator A</Shooter></Shoot>
          </ClipMetadata></ClipContent></P2Main>
        """
        let p2Dir = dir + "/P2/CONTENTS"
        try? fm.createDirectory(atPath: p2Dir + "/VIDEO", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: p2Dir + "/CLIP", withIntermediateDirectories: true)
        fm.createFile(atPath: p2Dir + "/VIDEO/0001AB.MXF", contents: Data(repeating: 0, count: 2048))
        fm.createFile(atPath: p2Dir + "/CLIP/0001AB.XML", contents: Data(p2XML.utf8))
        let p2 = CameraMeta.read(path: p2Dir + "/VIDEO/0001AB.MXF", avAsset: nil)
        check(p2.make == "Panasonic" && p2.model == "AU-EVA1" && p2.serial == "K1234" && p2.clipName == "0001AB"
              && p2.operatorName == "Operator A" && p2.captureDate != nil,
              "camera meta: P2 clip XML found in CONTENTS/CLIP (\(p2.bodyName ?? "none"))")

        // 3. DJI SRT, current and older forms.
        let srt = """
        1
        00:00:00,000 --> 00:00:00,033
        <font size="28">FrameCnt: 1, DiffTime: 33ms
        2026-05-12 14:22:31.123
        [iso: 100] [shutter: 1/640.0] [fnum: 2.8] [ev: 0] [ct: 5500] [color_md: default] [focal_len: 24.00] [latitude: 42.812345] [longitude: -85.512345] [rel_alt: 50.300 abs_alt: 250.123] </font>

        2
        00:00:00,033 --> 00:00:00,066
        <font size="28">FrameCnt: 2, DiffTime: 33ms
        2026-05-12 14:22:31.156
        [iso: 200] [shutter: 1/320.0] [fnum: 4.0] [ev: 0] [ct: 6000] </font>
        """
        let dji = CameraMeta.dji(srt: srt)
        check(dji.make == "DJI" && dji.iso == 100 && dji.shutterSpeed == "1/640" && dji.iris == "f/2.8" && dji.whiteBalance == 5500,
              "camera meta: DJI SRT first entry (\(dji.settingsLine ?? "none"))")
        check(near(dji.focalLength, 24) && near(dji.latitude, 42.812345, 1e-6) && near(dji.longitude, -85.512345, 1e-6)
              && near(dji.altitude, 250.123) && dji.captureDate != nil,
              "camera meta: DJI SRT focal length, GPS, altitude and date")
        let old = CameraMeta.dji(srt: "1\n00:00:00,000 --> 00:00:01,000\n[iso : 400] [shutter : 1/100.0] [fnum : 280] [latitude : 42.5] [longtitude : -85.5]\n")
        check(old.iso == 400 && old.iris == "f/2.8" && near(old.longitude, -85.5), "camera meta: older DJI SRT (fnum × 100, \"longtitude\")")
        check(CameraMeta.dji(srt: "1\n00:00:00,000 --> 00:00:01,000\nHello\n").isEmpty, "camera meta: an ordinary subtitle file says nothing")

        // 4. Blackmagic .sidecar JSON, through read() with a BRAW clip name.
        let sidecar = #"""
        {"camera_type": "Blackmagic PYXIS 6K", "iso": 800, "shutter_value": "180°", "white_balance_kelvin": 5600,
         "white_balance_tint": 10, "lens_type": "Sigma 18-35mm f/1.8 DC HSM | A", "focal_length": "24mm", "aperture": "f2.8",
         "reel_name": "7", "scene": "12", "take": "3"}
        """#
        let bmd = CameraMeta.blackmagicSidecar(Data(sidecar.utf8))
        check(bmd.model == "Blackmagic PYXIS 6K" && bmd.iso == 800 && bmd.ei == nil && bmd.shutterAngle == 180 && bmd.whiteBalance == 5600
              && near(bmd.tint, 10), "camera meta: Blackmagic sidecar exposure (\(bmd.settingsLine ?? "none"))")
        check(bmd.lens == "Sigma 18-35mm f/1.8 DC HSM | A" && near(bmd.focalLength, 24) && bmd.iris == "f/2.8"
              && bmd.reel == "7" && bmd.scene == "12" && bmd.take == "3", "camera meta: Blackmagic sidecar lens and slate")
        let brawPath = dir + "/A002_06151230_C004.braw"
        fm.createFile(atPath: brawPath, contents: Data(repeating: 1, count: 1024))
        fm.createFile(atPath: dir + "/A002_06151230_C004.sidecar", contents: Data(sidecar.utf8))
        let braw = CameraMeta.read(path: brawPath, avAsset: nil)
        check(braw.model == "Blackmagic PYXIS 6K" && braw.reel == "7" && braw.cameraIndex == "A",
              "camera meta: a BRAW clip picks up its sidecar; the sidecar's reel beats the name's")

        // 5. The key mapper: ARRI, iPhone, Blackmagic and user-data keys, case-insensitively.
        let arri = CameraMeta.fromKeys([
            "mdta/com.arri.camera.CameraModel": "ALEXA 35", "mdta/com.arri.camera.CameraSerialNumber": "35123",
            "mdta/com.arri.camera.ExposureIndexAsa": "1600", "mdta/com.arri.camera.ShutterAngle": "172.8",
            "mdta/com.arri.camera.WhiteBalanceKelvin": "4300", "mdta/com.arri.camera.WhiteBalanceCc": "-2",
            "mdta/com.arri.camera.LensModel": "Signature Prime 47/T1.8", "mdta/com.arri.camera.LensSerialNumber": "8888",
            "mdta/com.arri.camera.LensFocalLength": "47", "mdta/com.arri.camera.LensIris": "T1.8",
            "mdta/com.arri.camera.ReelName": "A003", "mdta/com.arri.camera.SceneName": "4A", "mdta/com.arri.camera.Take": "2",
            "mdta/com.arri.camera.LookName": "ARRI 709", "mdta/com.arri.camera.SensorFps": "48", "mdta/com.arri.camera.ProjectFps": "24",
        ])
        check(arri.make == "ARRI" && arri.bodyName == "ARRI ALEXA 35" && arri.serial == "35123" && arri.ei == 1600,
              "camera meta: ARRI keys give body, serial and EI; the maker comes from the key space (\(arri.bodyName ?? "none"))")
        check(near(arri.shutterAngle, 172.8) && arri.whiteBalance == 4300 && near(arri.tint, -2) && arri.lens == "Signature Prime 47/T1.8"
              && near(arri.focalLength, 47) && arri.iris == "T1.8", "camera meta: ARRI keys give shutter, WB, tint and lens (\(arri.settingsLine ?? "none"))")
        check(arri.reel == "A003" && arri.scene == "4A" && arri.take == "2" && arri.look == "ARRI 709" && arri.offSpeed == true,
              "camera meta: ARRI keys give slate, look and off-speed")

        let phone = CameraMeta.fromKeys([
            "mdta/com.apple.quicktime.make": "Apple", "mdta/com.apple.quicktime.model": "iPhone 15 Pro",
            "mdta/com.apple.quicktime.software": "17.1", "mdta/com.apple.quicktime.creationdate": "2026-01-02T03:04:05-0500",
            "mdta/com.apple.quicktime.location.ISO6709": "+42.8086-085.5163+250.000/",
            "mdta/com.apple.quicktime.camera.lens_model": "iPhone 15 Pro back camera 6.765mm f/1.78",
            "mdta/com.apple.quicktime.camera.focal_length.35mm_equivalent": "24",
        ])
        check(phone.bodyName == "Apple iPhone 15 Pro" && phone.firmware == "17.1" && phone.captureDate != nil,
              "camera meta: iPhone keys give model, software and date (\(phone.bodyName ?? "none"))")
        check(near(phone.latitude, 42.8086) && near(phone.longitude, -85.5163) && near(phone.altitude, 250)
              && near(phone.focalLength35, 24) && phone.lens?.hasPrefix("iPhone 15 Pro back camera") == true && phone.iso == nil,
              "camera meta: iPhone location, 35 mm focal length and lens; ISO6709 isn't read as ISO")

        let bmdKeys = CameraMeta.fromKeys([
            "mdta/com.blackmagic-design.camera.iso": "400", "mdta/com.blackmagic-design.camera.shutterAngle": "180",
            "mdta/com.blackmagic-design.camera.whiteBalanceKelvin": "3200", "mdta/com.blackmagic-design.camera.lensType": "Canon EF 50mm f/1.4",
            "mdta/com.blackmagic-design.camera.cameraType": "Blackmagic URSA Mini Pro 12K",
        ])
        check(bmdKeys.make == "Blackmagic Design" && bmdKeys.bodyName == "Blackmagic URSA Mini Pro 12K" && bmdKeys.iso == 400
              && bmdKeys.shutterAngle == 180 && bmdKeys.whiteBalance == 3200 && bmdKeys.lens == "Canon EF 50mm f/1.4",
              "camera meta: Blackmagic QuickTime keys (\(bmdKeys.bodyName ?? "none") · \(bmdKeys.settingsLine ?? "none"))")

        let udta = CameraMeta.fromKeys(["udta/%A9mak": "NIKON", "udta/%A9mod": "NIKON Z 9", "udta/FIRM": "1.10",
                                        "common/software": "Ver.1.10"])
        check(udta.bodyName == "NIKON Z 9" && udta.firmware != nil, "camera meta: QuickTime user data make, model and firmware")
        let app = CameraMeta.fromKeys(["common/software": "DaVinci Resolve"])
        check(app.firmware == nil && app.isEmpty, "camera meta: an app name alone isn't taken as camera firmware")

        // 6. Names the camera gave the clip.
        let redDir = dir + "/A001_C007_0101AB.RDC"
        try? fm.createDirectory(atPath: redDir, withIntermediateDirectories: true)
        fm.createFile(atPath: redDir + "/A001_C007_0101AB_001.R3D", contents: Data(repeating: 2, count: 512))
        let red = CameraMeta.read(path: redDir + "/A001_C007_0101AB_001.R3D", avAsset: nil)
        check(red.make == "RED" && red.reel == "A001" && red.cameraIndex == "A" && red.clipName == "A001_C007_0101AB",
              "camera meta: a RED clip folder gives make, reel and clip (\(red.reel ?? "none"))")
        let arriName = CameraMeta.fromFileName("/x/B004C012_260115_R2AB.mxf")
        check(arriName.reel == "B004" && arriName.cameraIndex == "B", "camera meta: ARRI-style clip name gives the reel")
        check(CameraMeta.fromFileName("/x/C0001.MP4").isEmpty, "camera meta: an ordinary clip name says nothing")

        // 7. Values.
        check(CameraMeta.shutterSpeed("0.02") == "1/50" && CameraMeta.shutterSpeed("50") == nil
              && CameraMeta.irisText("2.8", defaultPrefix: nil) == "2.8" && CameraMeta.number("5,600K") == 5600,
              "camera meta: shutter, iris and number parsing")
        check(CameraMeta.bodyLines([sony, sony, canon]).first?.hasPrefix("Sony ILME-FX6V · S/N 0012345 · FE 24-70mm F2.8 GM II · EI 800 · 180° · 5600K") == true,
              "camera meta: a camera line per body (\(CameraMeta.bodyLines([sony, sony, canon]).first ?? "none"))")
        check(sony.fields.first.map { $0.0 == "Camera" && $0.1 == "Sony ILME-FX6V" } == true && sony.fields.contains { $0.0 == "EI" && $0.1 == "800" },
              "camera meta: ordered fields for export")
        if let json = try? JSONEncoder().encode(sony), let back = try? JSONDecoder().decode(CameraInfo.self, from: json) {
            check(back == sony, "camera meta: CameraInfo round-trips through JSON")
        } else {
            check(false, "camera meta: CameraInfo round-trips through JSON")
        }

        // 8. A still with EXIF written by ImageIO.
        let jpeg = dir + "/IMG_0001.jpg"
        if writeJPEG(jpeg) {
            let still = CameraMeta.read(path: jpeg, avAsset: nil)
            check(still.bodyName == "Canon EOS R5" && still.iso == 400 && still.shutterSpeed == "1/250" && still.iris == "f/2.8"
                  && near(still.focalLength, 35), "camera meta: EXIF from a JPEG (\(still.bodyName ?? "none") · \(still.settingsLine ?? "none"))")
            check(near(still.latitude, 42.81, 1e-4) && near(still.longitude, -85.51, 1e-4) && still.captureDate != nil,
                  "camera meta: GPS (south/west signs) and date from a JPEG")
            if still.lens != "RF35mm F1.8 MACRO IS STM" { print("INFO  ImageIO didn't round-trip the EXIF lens model (\(still.lens ?? "none"))") }
        } else {
            print("INFO  couldn't write a test JPEG on this Mac; the EXIF read wasn't tested")
        }

        // 9. A real movie beside a Sony sidecar, through the report's clip analysis.
        let movie = dir + "/C0001.MOV"
        if TestClip.write(movie, width: 160, height: 90, fps: 25, frames: 25, startFrame: 90_000, audio: false, timecode: .single).ok {
            fm.createFile(atPath: dir + "/C0001M01.XML", contents: Data(sonyXML.utf8))
            let clip = OffloadReport.Clip(rel: "C0001.MOV", size: 1, hash: "", kind: .video, container: "MOV")
            let read = OffloadReport.analyze(clip, path: movie, thumbnail: false)
            check(read.cameraInfo?.bodyName == "Sony ILME-FX6V" && read.cameraInfo?.settingsLine == "EI 800 · 180° · 5600K · 35mm T2",
                  "camera meta: the report reads a movie's Sony sidecar (\(read.cameraInfo?.settingsLine ?? "none"))")
            check(read.camera == "ILME-FX6V", "camera meta: the camera name the report already used is kept (\(read.camera ?? "none"))")
            var wide = read
            wide.codec = "H.264"
            let cell = OffloadReport.formatWithSettings("H.264", wide, width: 400, fontSize: 7)
            let tight = OffloadReport.formatWithSettings("H.264", wide, width: 20, fontSize: 7)
            check(cell.hasSuffix("EI 800 · 180° · 5600K · 35mm T2") && tight == "H.264",
                  "camera meta: settings join the format cell only when they fit")
        } else {
            print("INFO  couldn't write a test movie on this Mac; the report's sidecar read wasn't tested")
        }
    }

    private static func writeJPEG(_ path: String) -> Bool {
        let w = 64, h = 48
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.setFillColor(red: 0.6, green: 0.4, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.jpeg" as CFString, 1, nil)
        else { return false }
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "Canon EOS R5"] as [CFString: Any],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [400], kCGImagePropertyExifExposureTime: 0.004,
                                             kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifFocalLength: 35.0,
                                             kCGImagePropertyExifLensModel: "RF35mm F1.8 MACRO IS STM",
                                             kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05"] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 42.81, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 85.51, kCGImagePropertyGPSLongitudeRef: "W"] as [CFString: Any],
        ]
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }
}
