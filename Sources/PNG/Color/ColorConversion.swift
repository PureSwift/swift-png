// ColorConversion.swift - taking a file's colours to sRGB, for a client that asks
//
// A PNG can say what its red, green and blue are: a cICP chunk naming a standard space, an iCCP
// chunk carrying a full profile, an sRGB chunk, or the older cHRM and gAMA pair.  libpng records all
// of these and applies none of them beyond gamma, and nothing here changes that — the C API, the
// read transforms and every value they return are untouched.  This is a separate step a Swift
// client runs on rows it has already decoded, when it wants pixels it can hand to something that
// assumes sRGB.
//
// The conversion is the matrix/TRC model throughout: undo each channel's curve, mix the three
// linear channels through one 3×3 matrix, and apply the sRGB curve.  The matrix is the file's
// primaries into the profile connection space (XYZ relative to D50), then out of it through sRGB's
// primaries adapted to D50 by the Bradford transform, which is what ICC profiles do too.  So the
// rendering is relative colorimetric whatever intent the file names — for a matrix/TRC profile
// there is no other — and colours outside sRGB are clamped to its gamut rather than mapped into it.
//
// A file whose colours already are sRGB, within a small tolerance, is reported as needing nothing,
// so its pixels stay exactly as decoded.  A file this cannot describe is reported as unsupported,
// which a client treats the same way.

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WASILibc)
import WASILibc
#endif
// Without a C library, `pow` is the series fallback Gamma.swift defines for the same case.

/// A power function for the colour code, through the same `pow` the gamma tables use.
func colorPower(_ base: Double, _ exponent: Double) -> Double {
    pow(base, exponent)
}

/// A conversion from a file's colour space to sRGB, for rows already decoded to 8 or 16 bits a
/// sample.
///
/// **This is not libpng behaviour.**  libpng never converts through colour profiles, and nothing
/// here affects what the C API or the read transforms produce.  It is an opt-in step for Swift
/// clients that want sRGB pixels:
///
/// ```swift
/// try context.readInfo(into: info)
/// // ... request transforms that give RGBA8 rows, then updateInfoForClient ...
/// let conversion = ColorConversion.toSRGB(from: info)  // nil: leave the pixels alone
/// // for each row read:
/// row.withUnsafeMutableBufferPointer { conversion?.convert(rgba8: $0) }
/// ```
///
/// Only matrix/TRC RGB descriptions are converted.  Alpha is never touched, and is assumed
/// straight rather than premultiplied.
public final class ColorConversion: Sendable {
    /// Which of the file's chunks the decision was made from, in the order the third edition of the
    /// PNG specification gives them precedence.
    public enum Source: Sendable, Equatable {
        /// No chunk describes the colours, so they are taken to be sRGB.
        case none
        /// A cICP chunk.
        case codePoints
        /// An iCCP chunk.
        case profile
        /// An sRGB chunk.
        case srgbChunk
        /// A cHRM chunk, a gAMA chunk, or both.
        case chromaticityAndGamma
    }

    /// What a file's colour information calls for.
    public enum Plan: Sendable {
        /// The colours are sRGB already, within tolerance: leave the pixels exactly as decoded.
        case identity(Source)
        /// The colours are described in a way this does not convert: leave the pixels alone.
        case unsupported(Source)
        /// The colours need converting, by this.
        case convert(ColorConversion, Source)

        /// The conversion to run, or nothing when the pixels should be left as they are.
        public var converter: ColorConversion? {
            if case .convert(let conversion, _) = self { return conversion }
            return nil
        }

        /// The chunk the plan was made from.
        public var source: Source {
            switch self {
            case .identity(let source), .unsupported(let source), .convert(_, let source):
                return source
            }
        }
    }

    /// The conversion that takes this file's decoded RGB to sRGB, or nothing when there is nothing
    /// to do or nothing this can do — in both cases the pixels should be used as decoded.
    ///
    /// Call after `readInfo`, once the chunks before the image data have been read.  See
    /// ``plan(for:)`` for why it decided what it did.
    public static func toSRGB(from info: InfoStore) -> ColorConversion? {
        self.plan(for: info).converter
    }

    /// What the file's colour chunks call for, and which chunk decided it.
    ///
    /// Precedence follows the third edition of the PNG specification: cICP, then iCCP, then sRGB,
    /// then cHRM and gAMA.  A higher chunk that this cannot use decides the outcome on its own — a
    /// file is not reinterpreted through a lower chunk it was meant to be read without.
    public static func plan(for info: InfoStore) -> Plan {
        if info.isValid(InfoStore.Valid.cicp) {
            let points = info.codePoints
            // BT.709 primaries with the sRGB transfer, as RGB at full range: sRGB by another name.
            let isSRGB = points.colorPrimaries == 1 && points.transferFunction == 13
                && points.matrixCoefficients == 0 && points.videoFullRangeFlag == 1
            return isSRGB ? .identity(.codePoints) : .unsupported(.codePoints)
        }

        if info.isValid(InfoStore.Valid.iccp), !info.profile.isEmpty {
            let bytes = UnsafeBufferPointer(info.profile.elements)
            guard let profile = try? ICCProfile(parsing: bytes) else {
                return .unsupported(.profile)
            }
            return self.plan(for: profile)
        }

        if info.isValid(InfoStore.Valid.srgb) {
            return .identity(.srgbChunk)
        }

        let hasChromaticity = info.isValid(InfoStore.Valid.chrm)
        let hasGamma = info.isValid(InfoStore.Valid.gama) && info.gamma > 0

        guard hasChromaticity || hasGamma else { return .identity(.none) }

        return self.plan(
            chromaticity: hasChromaticity ? info.chromaticity : nil,
            gamma: hasGamma ? info.gamma : nil
        )
    }

    /// What a parsed profile calls for.
    public static func plan(for profile: ICCProfile) -> Plan {
        let toXYZ = Matrix3(columns: profile.red, profile.green, profile.blue)
        return self.plan(
            toXYZ: toXYZ,
            curves: (profile.redCurve, profile.greenCurve, profile.blueCurve),
            source: .profile
        )
    }

    /// What a cHRM and gAMA pair calls for; either may be absent, and stands for sRGB's when it is.
    ///
    /// A gAMA of about 1/2.2 (0.45000 to 0.46000) is read as the sRGB curve it approximates, which
    /// is what it almost always means and how the specification suggests treating it, rather than
    /// as a pure power that differs from sRGB in the shadows.
    public static func plan(chromaticity: Chromaticity?, gamma: FixedPoint?) -> Plan {
        let toXYZ: Matrix3

        if let chromaticity {
            guard let columns = chromaticity.asXYZ else { return .unsupported(.chromaticityAndGamma) }
            let primaries = Matrix3(
                columns: ICCProfile.XYZ(x: columns.red.x, y: columns.red.y, z: columns.red.z),
                ICCProfile.XYZ(x: columns.green.x, y: columns.green.y, z: columns.green.z),
                ICCProfile.XYZ(x: columns.blue.x, y: columns.blue.y, z: columns.blue.z)
            )
            let white = primaries.multiply((1, 1, 1))
            guard let adapt = Matrix3.bradford(from: white, to: Self.d50) else {
                return .unsupported(.chromaticityAndGamma)
            }
            toXYZ = adapt.multiply(primaries)
        } else {
            toXYZ = Self.srgbToXYZ
        }

        let curve: ICCProfile.ToneCurve
        if let gamma, !(45_000 ... 46_000).contains(gamma) {
            curve = .gamma(100_000 / Double(gamma))
        } else {
            curve = Self.srgbCurve
        }

        return self.plan(toXYZ: toXYZ, curves: (curve, curve, curve), source: .chromaticityAndGamma)
    }

    private static func plan(
        toXYZ: Matrix3,
        curves: (ICCProfile.ToneCurve, ICCProfile.ToneCurve, ICCProfile.ToneCurve),
        source: Source
    ) -> Plan {
        guard let fromXYZ = Self.srgbToXYZ.inverse else { return .unsupported(source) }
        let matrix = fromXYZ.multiply(toXYZ)

        guard matrix.isFinite else { return .unsupported(source) }

        if matrix.isNearIdentity(tolerance: Self.matrixTolerance),
           Self.isNearSRGB(curves.0), Self.isNearSRGB(curves.1), Self.isNearSRGB(curves.2) {
            return .identity(source)
        }

        return .convert(ColorConversion(matrix: matrix, curves: curves), source)
    }

    // -- sRGB -----------------------------------------------------------------

    /// The profile connection space's white.
    static let d50 = (x: 0.9642, y: 1.0, z: 0.8249)

    /// sRGB's primaries in the connection space: the D65 primaries adapted to D50 by Bradford.
    static let srgbToXYZ = Matrix3(
        columns: ICCProfile.XYZ(x: 0.4360747, y: 0.2225045, z: 0.0139322),
        ICCProfile.XYZ(x: 0.3850649, y: 0.7168786, z: 0.0971045),
        ICCProfile.XYZ(x: 0.1430804, y: 0.0606169, z: 0.7141733)
    )

    /// The sRGB curve, as the parametric function an ICC v4 sRGB profile stores it as.
    ///
    /// Computed rather than stored: as a `static let`, the optimiser folds the enum and its array
    /// payload into one global constant, which the 64-bit Embedded Swift compilers (6.3 and 6.4,
    /// aarch64 and arm64 bare metal) crash writing out as bitcode.  It is read once per plan.
    static var srgbCurve: ICCProfile.ToneCurve {
        .parametric(function: 3, parameters: [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045])
    }

    /// How far each entry of the combined matrix may sit from the identity's and still count as it.
    /// Wide enough for the rounding in a profile's s15.16 primaries and the small differences between
    /// published sRGB profiles; narrow enough that no 8-bit sample moves by more than about one.
    static let matrixTolerance = 0.003

    /// The sRGB encoding of a linear value.
    static func srgbEncode(_ linear: Double) -> Double {
        let x = linear < 0 ? 0 : (linear > 1 ? 1 : linear)
        return x <= 0.0031308 ? 12.92 * x : 1.055 * colorPower(x, 1 / 2.4) - 0.055
    }

    /// Whether a curve decodes every 8-bit value to within half a step of what sRGB's does.
    static func isNearSRGB(_ curve: ICCProfile.ToneCurve) -> Bool {
        for value in 0 ... 255 {
            let roundTrip = Self.srgbEncode(curve.evaluate(Double(value) / 255)) * 255
            let difference = roundTrip - Double(value)
            guard difference < 0.5, difference > -0.5 else { return false }
        }
        return true
    }

    // -- the conversion -------------------------------------------------------

    /// Linear source RGB to linear sRGB, row-major.
    let matrix: Matrix3

    /// The number of intervals in the interpolated tables.
    static let steps = 4096

    /// Each channel's curve at every 8-bit value: three runs of 256.
    private let decode8: [Float]
    /// Each channel's curve at `steps + 1` evenly spaced points, interpolated for 16-bit samples.
    private let decode16: [Float]
    /// The sRGB encoding at `steps + 1` evenly spaced linear values, interpolated.
    private let encode: [Float]

    private init(
        matrix: Matrix3,
        curves: (ICCProfile.ToneCurve, ICCProfile.ToneCurve, ICCProfile.ToneCurve)
    ) {
        self.matrix = matrix

        let steps = Self.steps
        var decode8 = [Float](repeating: 0, count: 3 * 256)
        var decode16 = [Float](repeating: 0, count: 3 * (steps + 1))

        let list = [curves.0, curves.1, curves.2]
        for channel in 0 ..< 3 {
            // Channels sharing a curve, as they almost always do, share the work of tabulating it.
            if let earlier = (0 ..< channel).first(where: { list[$0] == list[channel] }) {
                for index in 0 ..< 256 { decode8[channel * 256 + index] = decode8[earlier * 256 + index] }
                for index in 0 ... steps {
                    decode16[channel * (steps + 1) + index] = decode16[earlier * (steps + 1) + index]
                }
                continue
            }
            for index in 0 ..< 256 {
                decode8[channel * 256 + index] = Float(list[channel].evaluate(Double(index) / 255))
            }
            for index in 0 ... steps {
                decode16[channel * (steps + 1) + index] =
                    Float(list[channel].evaluate(Double(index) / Double(steps)))
            }
        }

        var encode = [Float](repeating: 0, count: steps + 1)
        for index in 0 ... steps {
            encode[index] = Float(Self.srgbEncode(Double(index) / Double(steps)))
        }

        self.decode8 = decode8
        self.decode16 = decode16
        self.encode = encode
    }

    /// Converts interleaved RGBA pixels, 8 bits a sample, in place.  Alpha is left as it is.
    ///
    /// A buffer is any number of whole pixels — one row, or a whole image; a partial pixel at the
    /// end is left alone.
    public func convert(rgba8 pixels: UnsafeMutableBufferPointer<UInt8>) {
        self.convert8(pixels, stride: 4)
    }

    /// Converts interleaved RGB pixels, 8 bits a sample, in place.
    public func convert(rgb8 pixels: UnsafeMutableBufferPointer<UInt8>) {
        self.convert8(pixels, stride: 3)
    }

    /// Converts interleaved RGBA pixels of 16-bit samples, in place.  Alpha is left as it is.
    ///
    /// The samples are native integers, not the big-endian bytes a PNG row carries: swap them on
    /// reading (`png_set_swap`, or by hand) before converting, and back afterwards if they are to be
    /// written.
    public func convert(rgba16 pixels: UnsafeMutableBufferPointer<UInt16>) {
        self.convert16(pixels, stride: 4)
    }

    /// Converts interleaved RGB pixels of 16-bit native-integer samples, in place.
    public func convert(rgb16 pixels: UnsafeMutableBufferPointer<UInt16>) {
        self.convert16(pixels, stride: 3)
    }

    private func convert8(_ pixels: UnsafeMutableBufferPointer<UInt8>, stride: Int) {
        let m = self.matrix
        self.decode8.withUnsafeBufferPointer { decode in
            self.encode.withUnsafeBufferPointer { encode in
                var index = 0
                while index + stride <= pixels.count {
                    let r = decode[Int(pixels[index])]
                    let g = decode[256 + Int(pixels[index + 1])]
                    let b = decode[512 + Int(pixels[index + 2])]
                    let (x, y, z) = m.apply(r, g, b)
                    pixels[index] = UInt8(Self.interpolate(encode, x) * 255 + 0.5)
                    pixels[index + 1] = UInt8(Self.interpolate(encode, y) * 255 + 0.5)
                    pixels[index + 2] = UInt8(Self.interpolate(encode, z) * 255 + 0.5)
                    index += stride
                }
            }
        }
    }

    private func convert16(_ pixels: UnsafeMutableBufferPointer<UInt16>, stride: Int) {
        let m = self.matrix
        let run = Self.steps + 1
        self.decode16.withUnsafeBufferPointer { decode in
            self.encode.withUnsafeBufferPointer { encode in
                let red = UnsafeBufferPointer(rebasing: decode[0 ..< run])
                let green = UnsafeBufferPointer(rebasing: decode[run ..< 2 * run])
                let blue = UnsafeBufferPointer(rebasing: decode[2 * run ..< 3 * run])
                var index = 0
                while index + stride <= pixels.count {
                    let r = Self.interpolate(red, Float(pixels[index]) / 65535)
                    let g = Self.interpolate(green, Float(pixels[index + 1]) / 65535)
                    let b = Self.interpolate(blue, Float(pixels[index + 2]) / 65535)
                    let (x, y, z) = m.apply(r, g, b)
                    pixels[index] = UInt16(Self.interpolate(encode, x) * 65535 + 0.5)
                    pixels[index + 1] = UInt16(Self.interpolate(encode, y) * 65535 + 0.5)
                    pixels[index + 2] = UInt16(Self.interpolate(encode, z) * 65535 + 0.5)
                    index += stride
                }
            }
        }
    }

    /// A table of `steps + 1` samples over `0 ... 1`, read at `value` with linear interpolation;
    /// the value is clamped first, which is also where out-of-gamut colours are clipped.  The result
    /// stays within the table's own range, so it always converts to an integer sample safely.
    @inline(__always)
    private static func interpolate(_ table: UnsafeBufferPointer<Float>, _ value: Float) -> Float {
        let clamped = value > 0 ? (value < 1 ? value : 1) : 0
        let position = clamped * Float(Self.steps)
        let index = Int(position)
        guard index < Self.steps else { return table[Self.steps] }
        let low = table[index]
        return low + (table[index + 1] - low) * (position - Float(index))
    }
}

/// A 3×3 matrix, row-major.
struct Matrix3: Sendable {
    var m: (Double, Double, Double, Double, Double, Double, Double, Double, Double)

    init(_ m: (Double, Double, Double, Double, Double, Double, Double, Double, Double)) {
        self.m = m
    }

    /// The matrix whose columns are three colours.
    init(columns a: ICCProfile.XYZ, _ b: ICCProfile.XYZ, _ c: ICCProfile.XYZ) {
        self.m = (a.x, b.x, c.x, a.y, b.y, c.y, a.z, b.z, c.z)
    }

    subscript(row: Int, column: Int) -> Double {
        switch row * 3 + column {
        case 0: return m.0
        case 1: return m.1
        case 2: return m.2
        case 3: return m.3
        case 4: return m.4
        case 5: return m.5
        case 6: return m.6
        case 7: return m.7
        default: return m.8
        }
    }

    func multiply(_ other: Matrix3) -> Matrix3 {
        func at(_ row: Int, _ column: Int) -> Double {
            self[row, 0] * other[0, column] + self[row, 1] * other[1, column]
                + self[row, 2] * other[2, column]
        }
        return Matrix3((at(0, 0), at(0, 1), at(0, 2), at(1, 0), at(1, 1), at(1, 2),
                        at(2, 0), at(2, 1), at(2, 2)))
    }

    func multiply(_ v: (Double, Double, Double)) -> (x: Double, y: Double, z: Double) {
        (m.0 * v.0 + m.1 * v.1 + m.2 * v.2,
         m.3 * v.0 + m.4 * v.1 + m.5 * v.2,
         m.6 * v.0 + m.7 * v.1 + m.8 * v.2)
    }

    @inline(__always)
    func apply(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        (Float(m.0) * r + Float(m.1) * g + Float(m.2) * b,
         Float(m.3) * r + Float(m.4) * g + Float(m.5) * b,
         Float(m.6) * r + Float(m.7) * g + Float(m.8) * b)
    }

    var inverse: Matrix3? {
        let (a, b, c, d, e, f, g, h, i) = m
        let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
        let determinant = a * A + b * B + c * C
        guard determinant != 0, determinant == determinant else { return nil }
        let s = 1 / determinant
        return Matrix3((A * s, -(b * i - c * h) * s, (b * f - c * e) * s,
                        B * s, (a * i - c * g) * s, -(a * f - c * d) * s,
                        C * s, -(a * h - b * g) * s, (a * e - b * d) * s))
    }

    var isFinite: Bool {
        for row in 0 ..< 3 {
            for column in 0 ..< 3 where !self[row, column].isFinite { return false }
        }
        return true
    }

    func isNearIdentity(tolerance: Double) -> Bool {
        for row in 0 ..< 3 {
            for column in 0 ..< 3 {
                let difference = self[row, column] - (row == column ? 1 : 0)
                guard difference <= tolerance, difference >= -tolerance else { return false }
            }
        }
        return true
    }

    /// The Bradford chromatic adaptation from one white to another.
    static func bradford(
        from source: (x: Double, y: Double, z: Double),
        to destination: (x: Double, y: Double, z: Double)
    ) -> Matrix3? {
        let cone = Matrix3((0.8951, 0.2664, -0.1614,
                            -0.7502, 1.7135, 0.0367,
                            0.0389, -0.0685, 1.0296))
        guard let back = cone.inverse else { return nil }
        let s = cone.multiply((source.x, source.y, source.z))
        let d = cone.multiply((destination.x, destination.y, destination.z))
        guard s.x != 0, s.y != 0, s.z != 0 else { return nil }
        let scale = Matrix3((d.x / s.x, 0, 0, 0, d.y / s.y, 0, 0, 0, d.z / s.z))
        return back.multiply(scale.multiply(cone))
    }
}
