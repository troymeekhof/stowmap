import Foundation
import CoreImage
import CoreGraphics

// Self-test for the look (LookTransform.swift): the log curves land 18% grey where their makers say, the
// gamut matrices keep white white, .cube files parse (3D, 1D, a domain), CIColorCube gives the expected
// pixel, and the built-in cube agrees with the formula it was baked from.

enum LookTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        // 1. Each curve's published 18% grey code value decodes to 0.18 scene linear. The first three are
        //    the round figures the manufacturers print; the rest are their formulas evaluated at 0.18.
        let grey: [(LogCurve, Double, Double)] = [
            (.sLog3, 0.41, 0.004), (.logC3, 0.391, 0.002), (.vLog, 0.423, 0.002),
            (.sLog3, 0.41055718, 0.0005), (.sLog2, 0.32344951, 0.0005), (.logC4, 0.27839584, 0.0005),
            (.cLog, 0.32795390, 0.0005), (.cLog2, 0.39825469, 0.0005), (.cLog3, 0.34338937, 0.0005),
            (.appleLog, 0.48827246, 0.0005), (.fLog, 0.45931846, 0.0005), (.fLog2, 0.39100724, 0.0005),
            (.bmdFilmGen5, 0.38356164, 0.0005), (.log3G10, 0.33333291, 0.0005),
        ]
        for (curve, code, tolerance) in grey {
            let lin = curve.toLinear(code)
            check(abs(lin - 0.18) <= tolerance, "look: \(curve.title) \(code) decodes to 18% grey (\(String(format: "%.4f", lin)))")
        }
        // Every curve rises steadily across its whole range (catches a wrong branch or cut point).
        for curve in LogCurve.allCases {
            var prev = -Double.infinity
            var rising = true
            for i in 0...1024 {
                let v = curve.toLinear(Double(i) / 1024)
                if !(v.isFinite && v >= prev - 1e-9) { rising = false; break }
                prev = v
            }
            check(rising, "look: \(curve.title) rises across 0…1")
        }
        // Video-range decode: S-Log3 grey is 10-bit code 420, which the decoder hands over as (420 − 64)/876.
        let decoded = (420.0 - 64) / 876
        check(abs(LogCurve.sLog3.native(decoded, fullRange: false) - 420.0 / 1023) < 1e-9
              && abs(LogCurve.cLog3.native(0.3, fullRange: false) - 0.3) < 1e-9,
              "look: video-range values map to each curve's own domain")

        // 2. Gamut matrices: white stays white; Rec.709's luminance row is the familiar 0.2126/0.7152/0.0722.
        for g in Gamut.allCases {
            let w = g.conversion(to: .rec709).apply(SIMD3(1, 1, 1))
            check(abs(w.x - 1) < 1e-6 && abs(w.y - 1) < 1e-6 && abs(w.z - 1) < 1e-6, "look: \(g.rawValue) → Rec.709 keeps white white")
        }
        let y709 = Gamut.rec709.toXYZ.m
        check(abs(y709[3] - 0.2126) < 0.0005 && abs(y709[4] - 0.7152) < 0.0005 && abs(y709[5] - 0.0722) < 0.0005,
              "look: Rec.709 primaries give the standard luminance weights")
        check(Gamut.rec709.conversion(to: .rec709) == .identity, "look: Rec.709 → Rec.709 is the identity")
        let round = Gamut.sGamut3Cine.conversion(to: .rec709) * Gamut.rec709.conversion(to: .sGamut3Cine)
        check(zip(round.m, Mat3.identity.m).allSatisfy { abs($0 - $1) < 1e-9 }, "look: a gamut conversion and its inverse cancel")

        // 3. The Rec.709 look puts S-Log3 grey neutral, near 41% (a normal mid grey on screen).
        let shown = LookTransform.display(curve: .sLog3, gamut: .sGamut3Cine, fullRange: false)(SIMD3(repeating: decoded))
        check(abs(shown.x - shown.y) < 0.002 && abs(shown.y - shown.z) < 0.002 && abs(shown.y - 0.41) < 0.05,
              "look: S-Log3 grey shows neutral near 41% (\(String(format: "%.3f", shown.y)))")

        // 4. What each kind of clip gets.
        var rec709 = OffloadReport.ColorInfo(); rec709.transfer = "Rec.709"
        var slog = OffloadReport.ColorInfo(); slog.transfer = "S-Log3"; slog.gamut = "S-Gamut3.Cine"
        var dlogm = OffloadReport.ColorInfo(); dlogm.transfer = "D-Log M"
        var hlg = OffloadReport.ColorInfo(); hlg.transfer = "HLG"; hlg.primaries = "Rec.2020"
        let normal = LookSetting()
        check(LookTransform.plan(info: rec709, setting: normal).cube == nil
              && LookTransform.plan(info: rec709, setting: normal).outcome == .untouched, "look: Rec.709 footage is left as it is")
        check(LookTransform.plan(info: slog, setting: normal).outcome == .rec709("S-Log3"), "look: S-Log3 gets the Rec.709 look")
        check(LookTransform.plan(info: slog, setting: LookSetting(choice: .asShot)).cube == nil, "look: As shot leaves log flat")
        check(LookTransform.plan(info: dlogm, setting: normal).outcome == .shownAsShot("D-Log M"),
              "look: a curve with no published formula is shown as shot")
        check(LookTransform.plan(info: hlg, setting: normal).outcome == .hdrToSDR("HLG"), "look: HLG is tone mapped to SDR")
        check(LookTransform.reportLine([.rec709("S-Log3"), .untouched]) == "Log clips shown with a Rec.709 look"
              && LookTransform.reportLine([.userLUT("Wedding.cube")]) == "Log clips shown with your LUT: Wedding.cube"
              && LookTransform.reportLine([.untouched]) == nil, "look: the report line names the look, and nothing for as shot")

        // 5. .cube files: a 2x2x2 identity, a 1D inverting LUT, an identity over a 0…2 domain, and a short file.
        let dir = base + "/look"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let identity = """
        # identity
        TITLE "Identity"
        LUT_3D_SIZE 2
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        let invert1D = "LUT_1D_SIZE 2\r\n1.0 1.0 1.0\r\n0.0 0.0 0.0\r\n"
        let domain = """
        LUT_3D_SIZE 2
        DOMAIN_MIN 0 0 0
        DOMAIN_MAX 2 2 2
        0 0 0
        2 0 0
        0 2 0
        2 2 0
        0 0 2
        2 0 2
        0 2 2
        2 2 2
        """
        let parsed = try? CubeFile.parse(identity)
        check(parsed?.size == 2 && parsed?.is3D == true && parsed?.values.count == 8 && parsed?.title == "Identity",
              "look: a 2x2x2 .cube parses")
        let short = (try? CubeFile.parse("LUT_3D_SIZE 2\n0 0 0\n1 1 1\n")) == nil
        check(short, "look: a .cube with too few entries is refused")
        let probe = SIMD3<Float>(0.25, 0.5, 0.75)
        for (name, text, want) in [("identity", identity, probe), ("1D invert", invert1D, SIMD3<Float>(0.75, 0.5, 0.25)),
                                   ("0…2 domain", domain, probe)] {
            let path = dir + "/\(name).cube"
            FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
            guard let cube = try? CubeFile.load(path) else { check(false, "look: \(name) .cube loads"); continue }
            let got = pixel(cube.apply(constant(probe)))
            check(got.map { close($0, want, 0.01) } ?? false,
                  "look: CIColorCube with the \(name) LUT gives the expected pixel (\(got.map { "\($0)" } ?? "nothing"))")
        }

        // 6. The baked S-Log3 cube agrees with the formula for a coloured pixel (checks the cube's layout).
        let colour = SIMD3<Double>(0.30, 0.50, 0.65)
        let direct = LookTransform.display(curve: .sLog3, gamut: .sGamut3Cine, fullRange: false)(colour)
        let cube = LookTransform.builtIn(curve: .sLog3, gamut: .sGamut3Cine, fullRange: false)
        let viaCube = pixel(cube.apply(constant(SIMD3<Float>(Float(colour.x), Float(colour.y), Float(colour.z)))))
        let want = SIMD3<Float>(Float(direct.x), Float(direct.y), Float(direct.z))
        check(viaCube.map { close($0, want, 0.03) } ?? false,
              "look: the baked Rec.709 cube matches its formula (\(viaCube.map { "\($0)" } ?? "nothing") vs \(want))")
    }

    static func close(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ tolerance: Float) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance && abs(a.z - b.z) <= tolerance
    }

    /// A 1x1 image of exactly these values (no colour management).
    static func constant(_ c: SIMD3<Float>) -> CIImage {
        let floats: [Float] = [c.x, c.y, c.z, 1]
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: 16, size: CGSize(width: 1, height: 1), format: .RGBAf, colorSpace: nil)
    }

    /// The one pixel at the origin, as rendered with colour management off.
    static func pixel(_ image: CIImage) -> SIMD3<Float>? {
        var px = [Float](repeating: -1, count: 4)
        px.withUnsafeMutableBytes { buf in
            guard let p = buf.baseAddress else { return }
            LookTransform.context.render(image, toBitmap: p, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                         format: .RGBAf, colorSpace: nil)
        }
        guard px[3] >= 0 else { return nil }
        return SIMD3(px[0], px[1], px[2])
    }
}
