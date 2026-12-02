import Foundation
import CoreImage
import CoreGraphics

// "Look": shows log footage roughly the way it will look once graded, for the report contact sheets and for
// dailies. Never used for Resolve proxies, which stay exactly as shot.
//
// Pipeline for a camera log clip (all baked into one 33-point 3D LUT per curve, gamut and range, then run
// through CIColorCube with colour management off, so CoreImage never second-guesses the values):
//
//   decoded signal (0…1, video range already expanded by the decoder)
//     → the curve's own domain (10-bit code value / 1023, or "IRE" for curves defined that way)
//     → scene linear with the manufacturer's published inverse curve
//     → camera gamut → Rec.709 primaries (3x3 built from the published xy primaries, all D65, so no
//       chromatic adaptation is needed and white maps to white exactly)
//     → a filmic tone curve with a soft highlight roll-off (Narkowicz's fit of the ACES RRT+ODT, 2016)
//     → sRGB / Rec.709 display encode.
//
// Curves whose formula isn't published (D-Log M, N-Log's reflectance convention, BMD Film Gen 1–4, plain
// "Flat") are left as shot and the report says so. HLG and PQ are tone mapped to SDR the same way.
//
// References (formulas and constants are transcribed from these):
//  - Sony: "Technical Summary for S-Gamut3.Cine/S-Log3 and S-Gamut3/S-Log3" (2014); S-Log2 from Sony's
//    "S-Log2 Technical Paper" (S-Log with input scaled by 155/219, reflectance /0.9, IRE output).
//  - ARRI: "ALEXA Log C Curve – Usage in VFX" (2017), EI 800 row; "ARRI LogC4 Logarithmic Color Space
//    Specification" (2022); AWG3/AWG4 primaries from the same documents.
//  - Panasonic: "V-Log/V-Gamut Reference Manual" (2014).
//  - Canon: "Canon Log Gamma Curves" white paper / Canon ACES IDTs (C-Log, C-Log2, C-Log3 v1.2,
//    reflectance 0.9, IRE output); Cinema Gamut primaries from Canon's IDT documentation.
//  - Apple: "Apple Log Profile" white paper (2023): R0, Rt, c, β, γ, δ.
//  - Fujifilm: "F-Log Data Sheet" v1.1 and "F-Log2 Data Sheet" v1.0; F-Gamut = ITU-R BT.2020.
//  - Blackmagic: "Blackmagic Generation 5 Color Science" white paper (Film Gen 5 + Wide Gamut Gen 5).
//  - RED: "White Paper on REDWideGamutRGB and Log3G10" (2017, v3 Log3G10 with the 0.01 offset).
//  - HLG: ITU-R BT.2100 (inverse OETF; 75% signal = reference white); PQ: SMPTE ST 2084, BT.2408 (26 nits grey).

// MARK: - Settings

/// Which look a report or a dailies job uses.
struct LookSetting: Codable, Equatable, Sendable {
    enum Choice: String, Codable, CaseIterable, Identifiable, Sendable {
        case rec709, asShot, lut
        var id: String { rawValue }
    }
    var choice: Choice = .rec709
    var lutPath: String?

    init(choice: Choice = .rec709, lutPath: String? = nil) {
        self.choice = choice
        self.lutPath = lutPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        choice = (try? c.decodeIfPresent(Choice.self, forKey: .choice)) ?? .rec709
        lutPath = try? c.decodeIfPresent(String.self, forKey: .lutPath)
    }

    var lutName: String? { lutPath.map { ($0 as NSString).lastPathComponent } }

    /// The menu title: "Rec.709", "As shot", "Wedding.cube".
    var title: String {
        switch choice {
        case .rec709: return "Rec.709"
        case .asShot: return "As shot"
        case .lut: return lutName ?? "My LUT…"
        }
    }

    static let contactSheetKey = "contactSheetLook"

    static func load(_ key: String) -> LookSetting {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(LookSetting.self, from: data) else { return LookSetting() }
        return s
    }

    func save(_ key: String) {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: key) }
    }

    /// The look both reports use for their contact sheets.
    static var contactSheet: LookSetting { load(contactSheetKey) }
}

/// What happened to one clip's picture.
enum LookOutcome: Equatable, Sendable {
    case untouched                  // not log or HDR, or "As shot"
    case rec709(String)             // a log curve shown with the built-in Rec.709 look
    case userLUT(String)            // shown through the user's LUT (file name)
    case hdrToSDR(String)           // HLG or PQ tone mapped to SDR
    case shownAsShot(String)        // a log curve with no published conversion; left flat
    case lutUnreadable(String)      // the user's LUT couldn't be read; left flat
}

// MARK: - Curves

enum LogCurve: String, CaseIterable, Sendable {
    case sLog2, sLog3, logC3, logC4, vLog, cLog, cLog2, cLog3, appleLog, fLog, fLog2, bmdFilmGen5, log3G10
    case hlg, pq

    /// How the published formula expects its input.
    enum Domain { case codeValue, ire, signal }

    /// The curve for a transfer name as `OffloadReport.ColorInfo` writes it; nil when there's no published
    /// conversion to use.
    static func named(_ name: String) -> LogCurve? {
        switch name {
        case "S-Log2": return .sLog2
        case "S-Log3": return .sLog3
        case "LogC3": return .logC3
        case "LogC4": return .logC4
        case "V-Log": return .vLog
        case "C-Log": return .cLog
        case "C-Log2": return .cLog2
        case "C-Log3": return .cLog3
        case "Apple Log": return .appleLog
        case "F-Log": return .fLog
        case "F-Log2": return .fLog2
        case "BMD Film Gen5": return .bmdFilmGen5
        case "RED Log3G10": return .log3G10
        case "HLG": return .hlg
        case "PQ": return .pq
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .sLog2: return "S-Log2"
        case .sLog3: return "S-Log3"
        case .logC3: return "LogC3"
        case .logC4: return "LogC4"
        case .vLog: return "V-Log"
        case .cLog: return "C-Log"
        case .cLog2: return "C-Log2"
        case .cLog3: return "C-Log3"
        case .appleLog: return "Apple Log"
        case .fLog: return "F-Log"
        case .fLog2: return "F-Log2"
        case .bmdFilmGen5: return "BMD Film Gen5"
        case .log3G10: return "RED Log3G10"
        case .hlg: return "HLG"
        case .pq: return "PQ"
        }
    }

    var isHDR: Bool { self == .hlg || self == .pq }

    var domain: Domain {
        switch self {
        // Defined on 10-bit code values / 1023 (18% grey: S-Log3 420, LogC3 400, V-Log 433, F-Log 470…).
        case .sLog3, .logC3, .logC4, .vLog, .fLog, .fLog2, .bmdFilmGen5, .log3G10: return .codeValue
        // Defined on video-range "IRE" (0 = code 64, 1 = code 940).
        case .sLog2, .cLog, .cLog2, .cLog3, .appleLog: return .ire
        case .hlg, .pq: return .signal
        }
    }

    /// The gamut a camera records with this curve when its files don't name one.
    var defaultGamut: Gamut {
        switch self {
        case .sLog2: return .sGamut3          // S-Gamut shares S-Gamut3's primaries
        case .sLog3: return .sGamut3Cine
        case .logC3: return .awg3
        case .logC4: return .awg4
        case .vLog: return .vGamut
        case .cLog, .cLog2, .cLog3: return .cinemaGamut
        case .appleLog, .fLog, .fLog2, .hlg, .pq: return .rec2020
        case .bmdFilmGen5: return .bmdWideGamutGen5
        case .log3G10: return .redWideGamut
        }
    }

    /// The decoder's 0…1 value in this curve's own domain. A video-range clip comes out of the decoder with
    /// code 64 at 0 and 940 at 1; a full-range one with 0 at 0 and 1023 at 1.
    func native(_ v: Double, fullRange: Bool) -> Double {
        switch domain {
        case .codeValue: return fullRange ? v : (64 + 876 * v) / 1023
        case .ire: return fullRange ? (1023 * v - 64) / 876 : v
        case .signal: return v
        }
    }

    /// Scene linear (0.18 = 18% grey) from a value in the curve's own domain. For HLG and PQ the result is
    /// scaled so mid grey lands near 0.18 too (HLG: 0.75 signal = reference white = 1.0; PQ: 26 nits ≈ 0.18).
    func toLinear(_ y: Double) -> Double {
        switch self {
        case .sLog3:
            // Sony S-Log3: y ≥ 171.2102946929/1023: x = 10^((y·1023 − 420)/261.5)·0.19 − 0.01
            //               else:                    x = (y·1023 − 95)·0.01125/(171.2102946929 − 95)
            let c = y * 1023
            if c >= 171.2102946929 { return pow(10, (c - 420) / 261.5) * (0.18 + 0.01) - 0.01 }
            return (c - 95) * 0.01125 / (171.2102946929 - 95)
        case .sLog2:
            // Sony S-Log2 (IRE in): S-Log y = 0.432699·log10(t + 0.037584) + 0.616596 + 0.03, t = x·155/219/0.9;
            // linear segment below t = 0: y = 5t + 0.030001222851889303.
            let t: Double
            if y >= 0.030001222851889303 { t = pow(10, (y - 0.616596 - 0.03) / 0.432699) - 0.037584 }
            else { t = (y - 0.030001222851889303) / 5 }
            return t * 0.9 * 219 / 155
        case .logC3:
            // ARRI LogC3, EI 800: cut 0.010591, a 5.555556, b 0.052272, c 0.247190, d 0.385537, e 5.367655, f 0.092809.
            if y > 5.367655 * 0.010591 + 0.092809 { return (pow(10, (y - 0.385537) / 0.247190) - 0.052272) / 5.555556 }
            return (y - 0.092809) / 5.367655
        case .logC4:
            // ARRI LogC4: a = (2^18 − 16)/117.45, b = (1023 − 95)/1023, c = 95/1023,
            // s = 7·ln2·2^(7 − 14c/b)/(a·b), t = (2^(14·(−c/b) + 6) − 64)/a.
            // E ≥ 0: x = (2^(14(E − c)/b + 6) − 64)/a; else x = E·s + t.
            let a = (pow(2.0, 18) - 16) / 117.45, b = (1023.0 - 95) / 1023, c = 95.0 / 1023
            let s = (7 * log(2.0) * pow(2.0, 7 - 14 * c / b)) / (a * b)
            let t = (pow(2.0, 14 * (-c / b) + 6) - 64) / a
            if y >= 0 { return (pow(2.0, 14 * (y - c) / b + 6) - 64) / a }
            return y * s + t
        case .vLog:
            // Panasonic V-Log: cut2 0.181, b 0.00873, c 0.241514, d 0.598206; linear part (y − 0.125)/5.6.
            if y < 0.181 { return (y - 0.125) / 5.6 }
            return pow(10, (y - 0.598206) / 0.241514) - 0.00873
        case .cLog:
            // Canon Log (IRE in, ×0.9 reflectance): y = 0.529136·log10(10.1596·x + 1) + 0.0730597.
            if y >= 0.0730597 { return (pow(10, (y - 0.0730597) / 0.529136) - 1) / 10.1596 * 0.9 }
            return -(pow(10, (0.0730597 - y) / 0.529136) - 1) / 10.1596 * 0.9
        case .cLog2:
            // Canon Log 2: y = 0.24136077·log10(87.09937546·x + 1) + 0.092864125 (IRE, ×0.9 reflectance).
            if y >= 0.092864125 { return (pow(10, (y - 0.092864125) / 0.24136077) - 1) / 87.09937546 * 0.9 }
            return -(pow(10, (0.092864125 - y) / 0.24136077) - 1) / 87.09937546 * 0.9
        case .cLog3:
            // Canon Log 3: three pieces around x = ±0.014 (IRE, ×0.9 reflectance).
            //   x > 0.014:  y = 0.36726845·log10(14.98325·x + 1) + 0.12240537
            //   |x| ≤ 0.014: y = 1.9754798·x + 0.12512219
            //   x < −0.014: y = −0.36726845·log10(−14.98325·x + 1) + 0.12783901
            let x: Double
            if y < 0.097465473 { x = -(pow(10, (0.12783901 - y) / 0.36726845) - 1) / 14.98325 }
            else if y <= 0.15277891 { x = (y - 0.12512219) / 1.9754798 }
            else { x = (pow(10, (y - 0.12240537) / 0.36726845) - 1) / 14.98325 }
            return x * 0.9
        case .appleLog:
            // Apple Log: R0 −0.05641088, Rt 0.01, c 47.28711236, β 0.00964052, γ 0.08550479, δ 0.69336945.
            // P ≥ c(Rt − R0)²: x = 2^((P − δ)/γ) − β; 0 ≤ P: x = √(P/c) + R0; else R0.
            let r0 = -0.05641088, rt = 0.01, c = 47.28711236
            let pt = c * (rt - r0) * (rt - r0)
            if y >= pt { return pow(2.0, (y - 0.69336945) / 0.08550479) - 0.00964052 }
            if y >= 0 { return (y / c).squareRoot() + r0 }
            return r0
        case .fLog:
            // Fujifilm F-Log: a 0.555556, b 0.009468, c 0.344676, d 0.790453, e 8.735631, f 0.092864, cut2 0.100537775223865.
            if y >= 0.100537775223865 { return (pow(10, (y - 0.790453) / 0.344676) - 0.009468) / 0.555556 }
            return (y - 0.092864) / 8.735631
        case .fLog2:
            // Fujifilm F-Log2: a 5.555556, b 0.064829, c 0.245281, d 0.384316, e 8.799461, f 0.092864, cut2 0.100686685370811.
            if y >= 0.100686685370811 { return (pow(10, (y - 0.384316) / 0.245281) - 0.064829) / 5.555556 }
            return (y - 0.092864) / 8.799461
        case .bmdFilmGen5:
            // Blackmagic Film Gen 5: A 0.08692876065491224, B 0.005494072432257808, C 0.5300133392291939,
            // D 8.283605932402494, E 0.09246575342465753, LOG_CUT = D·0.005 + E.
            let a = 0.08692876065491224, b = 0.005494072432257808, c = 0.5300133392291939
            let d = 8.283605932402494, e = 0.09246575342465753
            if y < d * 0.005 + e { return (y - e) / d }
            return exp((y - c) / a) - b
        case .log3G10:
            // RED Log3G10 (v3): a 0.224282, b 155.975327, c 0.01, g 15.1927. y < 0: x = y/g − c; else (10^(y/a) − 1)/b − c.
            if y < 0 { return y / 15.1927 - 0.01 }
            return (pow(10, y / 0.224282) - 1) / 155.975327 - 0.01
        case .hlg:
            // BT.2100 HLG inverse OETF; reference white (signal 0.75) is E = 0.2650, mapped to 1.0.
            let a = 0.17883277, b = 1 - 4 * a, c = 0.5 - a * log(4 * a)
            let e = max(0, y) <= 0.5 ? (max(0, y) * max(0, y)) / 3 : (exp((y - c) / a) + b) / 12
            return e / 0.2650
        case .pq:
            // ST 2084 PQ EOTF to nits, then 26 nits (BT.2408 grey) ≈ 0.18: divide by 144.
            let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128
            let c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
            let p = pow(max(0, y), 1 / m2)
            let nits = pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1) * 10_000
            return nits / 144
        }
    }
}

// MARK: - Gamuts

/// A 3x3 matrix, row-major.
struct Mat3: Equatable, Sendable {
    var m: [Double]

    static let identity = Mat3(m: [1, 0, 0, 0, 1, 0, 0, 0, 1])

    static func * (a: Mat3, b: Mat3) -> Mat3 {
        var r = [Double](repeating: 0, count: 9)
        for i in 0..<3 {
            for j in 0..<3 {
                r[i * 3 + j] = a.m[i * 3] * b.m[j] + a.m[i * 3 + 1] * b.m[3 + j] + a.m[i * 3 + 2] * b.m[6 + j]
            }
        }
        return Mat3(m: r)
    }

    func apply(_ v: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(m[0] * v.x + m[1] * v.y + m[2] * v.z,
              m[3] * v.x + m[4] * v.y + m[5] * v.z,
              m[6] * v.x + m[7] * v.y + m[8] * v.z)
    }

    var inverse: Mat3 {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
        let det = a * A + b * B + c * C
        guard abs(det) > 1e-12 else { return .identity }
        let r: [Double] = [A, -(b * i - c * h), b * f - c * e,
                           B, a * i - c * g, -(a * f - c * d),
                           C, -(a * h - b * g), a * e - b * d]
        return Mat3(m: r.map { $0 / det })
    }
}

enum Gamut: String, CaseIterable, Sendable {
    case rec709, rec2020, p3d65, sGamut3, sGamut3Cine, awg3, awg4, vGamut, cinemaGamut, redWideGamut, bmdWideGamutGen5

    /// The gamut for a name as `OffloadReport.ColorInfo` writes it (camera gamut or standard primaries).
    static func named(_ name: String) -> Gamut? {
        switch name {
        case "Rec.709", "Rec.601": return .rec709
        case "Rec.2020", "F-Gamut": return .rec2020         // Fujifilm: F-Gamut is BT.2020
        case "P3", "DCI-P3": return .p3d65
        case "S-Gamut3", "S-Gamut": return .sGamut3          // same primaries
        case "S-Gamut3.Cine": return .sGamut3Cine
        case "ARRI Wide Gamut 3": return .awg3
        case "ARRI Wide Gamut 4": return .awg4
        case "V-Gamut": return .vGamut
        case "Cinema Gamut": return .cinemaGamut
        case "REDWideGamutRGB": return .redWideGamut
        case "Blackmagic Wide Gamut": return .bmdWideGamutGen5
        default: return nil                                  // D-Gamut and anything else: not used
        }
    }

    /// Published CIE xy primaries (red, green, blue). Every one of these uses the D65 white point.
    var primaries: [(Double, Double)] {
        switch self {
        case .rec709: return [(0.640, 0.330), (0.300, 0.600), (0.150, 0.060)]
        case .rec2020: return [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)]
        case .p3d65: return [(0.680, 0.320), (0.265, 0.690), (0.150, 0.060)]
        case .sGamut3: return [(0.730, 0.280), (0.140, 0.855), (0.100, -0.050)]
        case .sGamut3Cine: return [(0.766, 0.275), (0.225, 0.800), (0.089, -0.087)]
        case .awg3: return [(0.6840, 0.3130), (0.2210, 0.8480), (0.0861, -0.1020)]
        case .awg4: return [(0.7347, 0.2653), (0.1424, 0.8576), (0.0991, -0.0308)]
        case .vGamut: return [(0.730, 0.280), (0.165, 0.840), (0.100, -0.030)]
        case .cinemaGamut: return [(0.740, 0.270), (0.170, 1.140), (0.080, -0.100)]
        case .redWideGamut: return [(0.780308, 0.304253), (0.121595, 1.493994), (0.095612, -0.084589)]
        case .bmdWideGamutGen5: return [(0.7177215, 0.3171181), (0.2280410, 0.8615690), (0.1005841, -0.0820452)]
        }
    }

    static let d65 = (0.3127, 0.3290)

    /// Linear RGB → XYZ, normalised so RGB (1,1,1) is the white point with Y = 1.
    var toXYZ: Mat3 {
        let p = primaries
        func col(_ xy: (Double, Double)) -> SIMD3<Double> { SIMD3(xy.0 / xy.1, 1, (1 - xy.0 - xy.1) / xy.1) }
        let r = col(p[0]), g = col(p[1]), b = col(p[2])
        let P = Mat3(m: [r.x, g.x, b.x, r.y, g.y, b.y, r.z, g.z, b.z])
        let w = col(Self.d65)
        let s = P.inverse.apply(w)
        return Mat3(m: [r.x * s.x, g.x * s.y, b.x * s.z,
                        r.y * s.x, g.y * s.y, b.y * s.z,
                        r.z * s.x, g.z * s.y, b.z * s.z])
    }

    /// Linear RGB in `self` → linear RGB in `target`.
    func conversion(to target: Gamut) -> Mat3 {
        target == self ? .identity : target.toXYZ.inverse * toXYZ
    }
}

// MARK: - The cube

/// A 3D LUT ready for CIColorCube: Float32 RGBA, red changing fastest, domain 0…1.
struct LookCube: @unchecked Sendable {
    let size: Int
    let data: Data

    func apply(_ image: CIImage) -> CIImage {
        guard let f = CIFilter(name: "CIColorCube") else { return image }
        f.setValue(image, forKey: kCIInputImageKey)
        f.setValue(NSNumber(value: size), forKey: "inputCubeDimension")
        f.setValue(data, forKey: "inputCubeData")
        return f.outputImage ?? image
    }

    /// Bakes `transform` (0…1 RGB in → 0…1 RGB out) on an n³ grid.
    static func bake(size n: Int, _ transform: (SIMD3<Double>) -> SIMD3<Double>) -> LookCube {
        var floats = [Float](repeating: 0, count: n * n * n * 4)
        let step = 1 / Double(n - 1)
        var k = 0
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let o = transform(SIMD3(Double(r) * step, Double(g) * step, Double(b) * step))
                    floats[k] = Float(min(1, max(0, o.x)))
                    floats[k + 1] = Float(min(1, max(0, o.y)))
                    floats[k + 2] = Float(min(1, max(0, o.z)))
                    floats[k + 3] = 1
                    k += 4
                }
            }
        }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return LookCube(size: n, data: data)
    }
}

// MARK: - Choosing and applying

enum LookTransform {
    static let gridSize = 33

    /// Colour management off: CIColorCube sees the decoded values exactly, and the result is written as is.
    static let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
                                             .cacheIntermediates: false])

    private static let lock = NSLock()
    private static var builtIns: [String: LookCube] = [:]
    private static var luts: [String: (stamp: Date, cube: LookCube?)] = [:]

    /// Filmic tone curve: Narkowicz's fit of ACES (2016) with his 0.6 exposure, so 18% grey lands at about
    /// 0.14 display linear (≈ 41% sRGB) and highlights roll off instead of clipping.
    static func toneMap(_ x: Double) -> Double {
        let v = max(0, x) * 0.6
        return min(1, max(0, (v * (2.51 * v + 0.03)) / (v * (2.43 * v + 0.59) + 0.14)))
    }

    static func srgbEncode(_ x: Double) -> Double {
        let v = min(1, max(0, x))
        return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    /// Signal → display for one curve and gamut.
    static func display(curve: LogCurve, gamut: Gamut, fullRange: Bool) -> (SIMD3<Double>) -> SIMD3<Double> {
        let m = gamut.conversion(to: .rec709)
        return { v in
            let lin = SIMD3(curve.toLinear(curve.native(v.x, fullRange: fullRange)),
                            curve.toLinear(curve.native(v.y, fullRange: fullRange)),
                            curve.toLinear(curve.native(v.z, fullRange: fullRange)))
            let rgb = m.apply(lin)
            return SIMD3(srgbEncode(toneMap(rgb.x)), srgbEncode(toneMap(rgb.y)), srgbEncode(toneMap(rgb.z)))
        }
    }

    /// The built-in Rec.709 cube for a curve and gamut, baked once and kept.
    static func builtIn(curve: LogCurve, gamut: Gamut, fullRange: Bool) -> LookCube {
        let key = "\(curve.rawValue)|\(gamut.rawValue)|\(fullRange)"
        lock.lock()
        if let c = builtIns[key] { lock.unlock(); return c }
        lock.unlock()
        let cube = LookCube.bake(size: gridSize, display(curve: curve, gamut: gamut, fullRange: fullRange))
        lock.lock(); builtIns[key] = cube; lock.unlock()
        return cube
    }

    /// The user's .cube, read once per change of the file.
    static func userCube(_ path: String) -> LookCube? {
        let stamp = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
        lock.lock()
        if let hit = luts[path], hit.stamp == stamp { lock.unlock(); return hit.cube }
        lock.unlock()
        let cube = try? CubeFile.load(path)
        lock.lock(); luts[path] = (stamp, cube); lock.unlock()
        return cube
    }

    /// What to do with a clip of this colour under this setting: the cube to run (nil = leave it) and what to say.
    static func plan(info: OffloadReport.ColorInfo, setting: LookSetting) -> (cube: LookCube?, outcome: LookOutcome) {
        guard info.raw == nil, setting.choice != .asShot, let transfer = info.transfer else { return (nil, .untouched) }
        let full = info.fullRange ?? false
        if info.isHDR, let curve = LogCurve.named(transfer) {
            return (builtIn(curve: curve, gamut: .rec2020, fullRange: full), .hdrToSDR(curve.title))
        }
        guard info.isLog else { return (nil, .untouched) }
        if setting.choice == .lut {
            guard let path = setting.lutPath else { return (nil, .lutUnreadable("no LUT chosen")) }
            guard let cube = userCube(path) else { return (nil, .lutUnreadable(setting.lutName ?? path)) }
            return (cube, .userLUT(setting.lutName ?? path))
        }
        guard let curve = LogCurve.named(transfer), !curve.isHDR else { return (nil, .shownAsShot(transfer)) }
        var gamut = curve.defaultGamut
        if let g = info.gamut {
            guard let known = Gamut.named(g) else { return (nil, .shownAsShot("\(transfer) / \(g)")) }
            gamut = known
        }
        return (builtIn(curve: curve, gamut: gamut, fullRange: full), .rec709(curve.title))
    }

    /// True when a decoded image still holds an HLG or PQ signal (rather than something macOS already mapped).
    static func isHDRSignal(_ space: CGColorSpace?) -> Bool {
        guard let cf = space?.name else { return false }
        let name = cf as String
        return name.contains("HLG") || name.contains("PQ")
    }

    /// A contact-sheet thumbnail with the look applied. The image comes back unchanged when nothing applies.
    static func thumbnail(_ image: CGImage, info: OffloadReport.ColorInfo, setting: LookSetting) -> (image: CGImage, outcome: LookOutcome) {
        let (cube, outcome) = plan(info: info, setting: setting)
        guard let cube else { return (image, outcome) }
        // macOS may have tone mapped an HDR frame already; only a frame still in HLG/PQ gets mapped here.
        if info.isHDR && !isHDRSignal(image.colorSpace) { return (image, .untouched) }
        let input = CIImage(cgImage: image, options: [.colorSpace: NSNull()])
        let out = cube.apply(input).cropped(to: input.extent)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let made = context.createCGImage(out, from: input.extent, format: .RGBA8, colorSpace: space) else {
            return (image, .untouched)
        }
        return (made, outcome)
    }

    /// One short line for under a contact sheet, or nil when every clip is shown as shot.
    static func reportLine(_ outcomes: [LookOutcome]) -> String? {
        var rec709 = false, hdr = false
        var luts: [String] = [], flat: [String] = [], unreadable: [String] = []
        for o in outcomes {
            switch o {
            case .untouched: break
            case .rec709: rec709 = true
            case .hdrToSDR: hdr = true
            case .userLUT(let n): if !luts.contains(n) { luts.append(n) }
            case .shownAsShot(let n): if !flat.contains(n) { flat.append(n) }
            case .lutUnreadable(let n): if !unreadable.contains(n) { unreadable.append(n) }
            }
        }
        var parts: [String] = []
        if let lut = luts.first { parts.append("Log clips shown with your LUT: \(lut)") }
        else if rec709 { parts.append("Log clips shown with a Rec.709 look") }
        if hdr { parts.append("HDR clips tone mapped to SDR") }
        if !flat.isEmpty { parts.append("\(flat.prefix(2).joined(separator: ", ")) shown as shot") }
        if let u = unreadable.first { parts.append("couldn't read \(u), log clips shown as shot") }
        return parts.isEmpty ? nil : parts.joined(separator: "; ")
    }
}

// MARK: - .cube files

/// Adobe / Resolve .cube LUTs: 1D or 3D, any size up to 256 (resampled to at most 64 for CIColorCube),
/// DOMAIN_MIN / DOMAIN_MAX or the older LUT_1D_INPUT_RANGE / LUT_3D_INPUT_RANGE.
enum CubeFile {
    struct Parsed {
        var title: String?
        var size = 0
        var is3D = true
        var domainMin = SIMD3<Double>(0, 0, 0)
        var domainMax = SIMD3<Double>(1, 1, 1)
        var values: [SIMD3<Double>] = []
    }

    enum Problem: Error, LocalizedError {
        case unreadable, noSize, badLine(Int), wrongCount(Int, Int), badSize(Int), badDomain
        var errorDescription: String? {
            switch self {
            case .unreadable: return "The file couldn't be read as text."
            case .noSize: return "No LUT_3D_SIZE or LUT_1D_SIZE line."
            case .badLine(let n): return "Line \(n) isn't three numbers."
            case .wrongCount(let got, let want): return "\(got) entries; the size calls for \(want)."
            case .badSize(let n): return "A size of \(n) isn't supported."
            case .badDomain: return "DOMAIN_MAX must be above DOMAIN_MIN."
            }
        }
    }

    static func parse(_ text: String) throws -> Parsed {
        var p = Parsed()
        var lineNo = 0
        var sizeSeen = false
        // isNewline also covers "\r\n", which Swift treats as one Character (Windows-made .cube files).
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
            lineNo += 1
            var line = Substring(raw)
            if let hash = line.firstIndex(of: "#") { line = line[..<hash] }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let head = parts.first else { continue }
            let key = head.uppercased()
            func numbers() -> [Double] { parts.dropFirst().compactMap { Double($0) } }
            switch key {
            case "TITLE":
                p.title = trimmed.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
            case "LUT_3D_SIZE", "LUT_1D_SIZE":
                guard let n = numbers().first, n >= 2, n <= (key == "LUT_3D_SIZE" ? 256 : 65_536) else {
                    throw Problem.badSize(Int(min(1e6, max(0, numbers().first ?? 0))))
                }
                p.size = Int(n)
                p.is3D = key == "LUT_3D_SIZE"
                sizeSeen = true
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let n = numbers()
                guard n.count == 3 else { throw Problem.badLine(lineNo) }
                if key == "DOMAIN_MIN" { p.domainMin = SIMD3(n[0], n[1], n[2]) } else { p.domainMax = SIMD3(n[0], n[1], n[2]) }
            case "LUT_1D_INPUT_RANGE", "LUT_3D_INPUT_RANGE":
                let n = numbers()
                guard n.count == 2 else { throw Problem.badLine(lineNo) }
                p.domainMin = SIMD3(repeating: n[0])
                p.domainMax = SIMD3(repeating: n[1])
            default:
                if key.first.map({ $0.isLetter }) == true { continue }      // other keywords (e.g. LUT_IN_VIDEO_RANGE)
                let n = parts.compactMap { Double($0) }
                guard n.count == 3, parts.count == 3 else { throw Problem.badLine(lineNo) }
                p.values.append(SIMD3(n[0], n[1], n[2]))
            }
        }
        guard sizeSeen else { throw Problem.noSize }
        let want = p.is3D ? p.size * p.size * p.size : p.size
        guard p.values.count == want else { throw Problem.wrongCount(p.values.count, want) }
        guard p.domainMax.x > p.domainMin.x, p.domainMax.y > p.domainMin.y, p.domainMax.z > p.domainMin.z else {
            throw Problem.badDomain
        }
        return p
    }

    static func load(_ path: String) throws -> LookCube {
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw Problem.unreadable
        }
        return cube(from: try parse(text))
    }

    /// The parsed LUT as a CIColorCube cube over 0…1: used as it is when it already fits, otherwise
    /// resampled (trilinear for 3D, linear per channel for 1D).
    static func cube(from p: Parsed) -> LookCube {
        let plainDomain = p.domainMin == SIMD3(0, 0, 0) && p.domainMax == SIMD3(1, 1, 1)
        if p.is3D && plainDomain && p.size <= 64 {
            var floats = [Float](repeating: 1, count: p.values.count * 4)
            for (i, v) in p.values.enumerated() {
                floats[i * 4] = Float(v.x)
                floats[i * 4 + 1] = Float(v.y)
                floats[i * 4 + 2] = Float(v.z)
            }
            return LookCube(size: p.size, data: floats.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        let n = p.is3D ? min(p.size, 64) : LookTransform.gridSize
        let span = p.domainMax - p.domainMin
        return LookCube.bake(size: n) { x in
            let t = (x - p.domainMin) / span
            let u = SIMD3(min(1, max(0, t.x)), min(1, max(0, t.y)), min(1, max(0, t.z)))
            return p.is3D ? sample3D(p, u) : sample1D(p, u)
        }
    }

    private static func sample1D(_ p: Parsed, _ u: SIMD3<Double>) -> SIMD3<Double> {
        let last = Double(p.size - 1)
        func channel(_ t: Double, _ pick: (SIMD3<Double>) -> Double) -> Double {
            let f = t * last
            let i = min(Int(f), p.size - 2)
            let w = f - Double(i)
            return pick(p.values[i]) * (1 - w) + pick(p.values[i + 1]) * w
        }
        return SIMD3(channel(u.x, { $0.x }), channel(u.y, { $0.y }), channel(u.z, { $0.z }))
    }

    private static func sample3D(_ p: Parsed, _ u: SIMD3<Double>) -> SIMD3<Double> {
        let n = p.size
        let last = Double(n - 1)
        let f = u * last
        let r0 = min(Int(f.x), n - 2), g0 = min(Int(f.y), n - 2), b0 = min(Int(f.z), n - 2)
        let wr = f.x - Double(r0), wg = f.y - Double(g0), wb = f.z - Double(b0)
        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Double> { p.values[r + g * n + b * n * n] }
        func lerp(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ w: Double) -> SIMD3<Double> { a * (1 - w) + b * w }
        let c00 = lerp(at(r0, g0, b0), at(r0 + 1, g0, b0), wr)
        let c10 = lerp(at(r0, g0 + 1, b0), at(r0 + 1, g0 + 1, b0), wr)
        let c01 = lerp(at(r0, g0, b0 + 1), at(r0 + 1, g0, b0 + 1), wr)
        let c11 = lerp(at(r0, g0 + 1, b0 + 1), at(r0 + 1, g0 + 1, b0 + 1), wr)
        return lerp(lerp(c00, c10, wg), lerp(c01, c11, wg), wb)
    }
}
