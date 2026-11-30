#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

import Testing

@testable import PNG

/// Profiles are built here byte by byte rather than checked in, so every case says exactly what
/// it contains and nothing in the suite depends on a file a platform may not have.
func signature(_ text: String) -> UInt32 {
    var value: UInt32 = 0
    for byte in text.utf8 { value = value << 8 | UInt32(byte) }
    return value
}

@Suite("Colour conversion")
struct ColorConversionTests {
    // -- building profiles ----------------------------------------------------

    static func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    static func be16(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }

    static func s15(_ value: Double) -> [UInt8] {
        be32(UInt32(bitPattern: Int32((value * 65536).rounded())))
    }

    static func s15(raw: Int32) -> [UInt8] { be32(UInt32(bitPattern: raw)) }

    static func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }

    static func xyz(raw x: Int32, _ y: Int32, _ z: Int32) -> [UInt8] {
        ascii("XYZ ") + [0, 0, 0, 0] + s15(raw: x) + s15(raw: y) + s15(raw: z)
    }

    static func xyz(_ x: Double, _ y: Double, _ z: Double) -> [UInt8] {
        ascii("XYZ ") + [0, 0, 0, 0] + s15(x) + s15(y) + s15(z)
    }

    static func curv(gamma raw: UInt16) -> [UInt8] {
        ascii("curv") + [0, 0, 0, 0] + be32(1) + be16(raw) + [0, 0]
    }

    static func curv(table: [UInt16]) -> [UInt8] {
        var bytes = ascii("curv") + [0, 0, 0, 0] + be32(UInt32(table.count))
        for entry in table { bytes += be16(entry) }
        while bytes.count % 4 != 0 { bytes.append(0) }
        return bytes
    }

    static func para(_ function: UInt16, _ parameters: [Double]) -> [UInt8] {
        var bytes = ascii("para") + [0, 0, 0, 0] + be16(function) + [0, 0]
        for value in parameters { bytes += s15(value) }
        return bytes
    }

    /// A profile from its header fields and tags, laid out the way real ones are: header, table,
    /// then the tag data in order.  A tag listed twice under one name's data shares the offset.
    static func profile(
        version: (UInt8, UInt8) = (2, 0x10),
        deviceClass: String = "mntr",
        colorSpace: String = "RGB ",
        connectionSpace: String = "XYZ ",
        tags: [(String, [UInt8])]
    ) -> [UInt8] {
        var offset = 128 + 4 + 12 * tags.count
        var table = be32(UInt32(tags.count))
        var body: [UInt8] = []
        var placed: [[UInt8]: Int] = [:]

        for (name, data) in tags {
            let at: Int
            if let earlier = placed[data] {
                at = earlier
            } else {
                at = offset
                placed[data] = at
                body += data
                offset += data.count
            }
            table += ascii(name) + be32(UInt32(at)) + be32(UInt32(data.count))
        }

        var header = [UInt8](repeating: 0, count: 128)
        header.replaceSubrange(0 ..< 4, with: be32(UInt32(128 + table.count + body.count)))
        header.replaceSubrange(8 ..< 12, with: [version.0, version.1, 0, 0])
        header.replaceSubrange(12 ..< 16, with: ascii(deviceClass))
        header.replaceSubrange(16 ..< 20, with: ascii(colorSpace))
        header.replaceSubrange(20 ..< 24, with: ascii(connectionSpace))
        header.replaceSubrange(36 ..< 40, with: ascii("acsp"))
        header.replaceSubrange(68 ..< 80, with: s15(raw: 63190) + s15(raw: 65536) + s15(raw: 54061))
        return header + table + body
    }

    /// The colourant tags of a profile, with one curve shared by all three channels.
    static func matrixTRC(
        red: [UInt8], green: [UInt8], blue: [UInt8], white: [UInt8]? = nil, curve: [UInt8]
    ) -> [(String, [UInt8])] {
        var tags: [(String, [UInt8])] = []
        if let white { tags.append(("wtpt", white)) }
        return tags + [
            ("rXYZ", red), ("gXYZ", green), ("bXYZ", blue),
            ("rTRC", curve), ("gTRC", curve), ("bTRC", curve),
        ]
    }

    /// Apple's Generic RGB Profile, reduced to the tags that matter: its colourants and white point
    /// as the raw s15.16 values the shipped profile stores, and its one gamma of 1.80078125.
    static let genericRGBProfile = profile(
        version: (2, 0x20),
        tags: matrixTRC(
            red: xyz(raw: 29773, 15854, 976),
            green: xyz(raw: 23157, 44147, 5940),
            blue: xyz(raw: 10266, 5535, 47158),
            white: xyz(raw: 62290, 65536, 71375),
            curve: curv(gamma: 0x01CD)
        )
    )

    /// sRGB's colourants, adapted to D50, as sRGB profiles store them.
    static let srgbColorants = (
        red: xyz(0.4360747, 0.2225045, 0.0139322),
        green: xyz(0.3850649, 0.7168786, 0.0971045),
        blue: xyz(0.1430804, 0.0606169, 0.7141733)
    )

    static func srgbDecode(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    /// A v2 sRGB profile in the style of the widely shipped IEC 61966-2.1 one: a 1024-entry table.
    static let srgbTableProfile = profile(
        version: (2, 0x10),
        tags: matrixTRC(
            red: srgbColorants.red, green: srgbColorants.green, blue: srgbColorants.blue,
            white: xyz(0.9505, 1.0, 1.089),
            curve: curv(table: (0 ..< 1024).map {
                UInt16((65535 * srgbDecode(Double($0) / 1023)).rounded())
            })
        )
    )

    /// A v4 sRGB profile: the parametric function of type 3.
    static let srgbParametricProfile = profile(
        version: (4, 0x20),
        tags: matrixTRC(
            red: srgbColorants.red, green: srgbColorants.green, blue: srgbColorants.blue,
            white: xyz(0.9642, 1.0, 0.8249),
            curve: para(3, [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045])
        )
    )

    static func parse(_ bytes: [UInt8]) throws(ICCProfile.Unsupported) -> ICCProfile {
        try bytes.withUnsafeBufferPointer { (buffer) throws(ICCProfile.Unsupported) in
            try ICCProfile(parsing: buffer)
        }
    }

    static func failure(_ bytes: [UInt8]) -> ICCProfile.Unsupported? {
        do {
            _ = try parse(bytes)
            return nil
        } catch {
            return error
        }
    }

    /// The pixels the ColorSync reference was made from, as RGBA with an opaque alpha.
    static let referenceInputs: [UInt8] = {
        let levels: [UInt8] = [0, 32, 64, 96, 128, 160, 192, 224, 255]
        var pixels: [UInt8] = []
        for r in levels { for g in levels { for b in levels { pixels += [r, g, b, 255] } } }
        for value in 0 ... 255 { pixels += [UInt8(value), UInt8(value), UInt8(value), 255] }
        return pixels
    }()

    // -- parsing --------------------------------------------------------------

    @Test("Reads a v2 profile with a single-gamma curve")
    func readsGenericRGB() throws {
        let profile = try Self.parse(Self.genericRGBProfile)

        #expect(profile.majorVersion == 2)
        #expect(profile.minorVersion == 2)
        #expect(profile.deviceClass == signature("mntr"))
        #expect(profile.redCurve == .gamma(1.80078125))
        #expect(profile.greenCurve == profile.redCurve)
        #expect(profile.blueCurve == profile.redCurve)
        #expect(profile.red == ICCProfile.XYZ(x: 29773 / 65536, y: 15854 / 65536, z: 976 / 65536))
        #expect(profile.whitePoint?.y == 1)
    }

    @Test("Reads a v2 table curve and a v4 parametric curve")
    func readsSRGBProfiles() throws {
        let table = try Self.parse(Self.srgbTableProfile)
        guard case .table(let entries) = table.redCurve else {
            Issue.record("expected a table, got \(table.redCurve)")
            return
        }
        #expect(entries.count == 1024)
        #expect(entries.first == 0)
        #expect(entries.last == 65535)

        let parametric = try Self.parse(Self.srgbParametricProfile)
        #expect(parametric.majorVersion == 4)
        guard case .parametric(let function, let parameters) = parametric.redCurve else {
            Issue.record("expected a parametric curve, got \(parametric.redCurve)")
            return
        }
        #expect(function == 3)
        #expect(parameters.count == 5)
        #expect(abs(parameters[0] - 2.4) < 1e-4)
    }

    @Test("Reads an identity curve")
    func readsIdentityCurve() throws {
        let bytes = Self.profile(tags: Self.matrixTRC(
            red: Self.srgbColorants.red, green: Self.srgbColorants.green, blue: Self.srgbColorants.blue,
            curve: Self.ascii("curv") + [0, 0, 0, 0] + Self.be32(0)
        ))
        let profile = try Self.parse(bytes)

        #expect(profile.redCurve == .identity)
        #expect(profile.whitePoint == nil)
        #expect(profile.redCurve.evaluate(0.25) == 0.25)
    }

    @Test("Reads every parametric function and evaluates it", arguments: [
        (UInt16(0), [2.0]),
        (UInt16(1), [2.0, 1.0, -0.25]),
        (UInt16(2), [2.0, 1.0, -0.25, 0.125]),
        (UInt16(3), [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045]),
        (UInt16(4), [2.0, 1.0, 0.0, 0.5, 0.25, 0.0, 0.0625]),
    ])
    func readsParametric(function: UInt16, parameters: [Double]) throws {
        let bytes = Self.profile(version: (4, 0x30), tags: Self.matrixTRC(
            red: Self.srgbColorants.red, green: Self.srgbColorants.green, blue: Self.srgbColorants.blue,
            curve: Self.para(function, parameters)
        ))
        let curve = try Self.parse(bytes).redCurve
        guard case .parametric(let read, let values) = curve else {
            Issue.record("expected a parametric curve")
            return
        }
        #expect(read == function)
        #expect(values.count == parameters.count)

        // The functions, written out from the ICC specification independently of the parser's.
        let p = values + [Double](repeating: 0, count: 7 - values.count)
        let (g, a, b, c, d, e, f) = (p[0], p[1], p[2], p[3], p[4], p[5], p[6])
        for step in 0 ... 20 {
            let x = Double(step) / 20
            let expected: Double
            switch function {
            case 0: expected = pow(x, g)
            case 1: expected = x >= -b / a ? pow(a * x + b, g) : 0
            case 2: expected = x >= -b / a ? pow(a * x + b, g) + c : c
            case 3: expected = x >= d ? pow(a * x + b, g) : c * x
            default: expected = x >= d ? pow(a * x + b, g) + e : c * x + f
            }
            #expect(abs(curve.evaluate(x) - min(max(expected, 0), 1)) < 1e-9)
        }
    }

    @Test("Interpolates a table curve between its entries")
    func interpolatesTable() {
        let curve = ICCProfile.ToneCurve.table([0, 65535, 0])
        #expect(curve.evaluate(0.25) == 0.5)
        #expect(curve.evaluate(0.5) == 1)
        #expect(curve.evaluate(1) == 0)
        #expect(curve.evaluate(2) == 0)
    }

    @Test("Refuses a parametric function past type 4")
    func refusesUnknownParametric() {
        let bytes = Self.profile(version: (4, 0), tags: Self.matrixTRC(
            red: Self.srgbColorants.red, green: Self.srgbColorants.green, blue: Self.srgbColorants.blue,
            curve: Self.para(5, [2.0, 1, 0, 0, 0, 0, 0, 0])
        ))
        #expect(Self.failure(bytes) == .malformedTag(signature("rTRC")))
    }

    @Test("Refuses a curve whose entries run past its tag")
    func refusesOverlongCurve() {
        var curve = Self.curv(table: [0, 32768, 65535])
        curve.replaceSubrange(8 ..< 12, with: Self.be32(0x4000_0000))
        let bytes = Self.profile(tags: Self.matrixTRC(
            red: Self.srgbColorants.red, green: Self.srgbColorants.green, blue: Self.srgbColorants.blue,
            curve: curve
        ))
        #expect(Self.failure(bytes) == .malformedTag(signature("rTRC")))
    }

    @Test("Refuses every truncation of a valid profile")
    func refusesTruncation() {
        let whole = Self.genericRGBProfile
        for length in 0 ..< whole.count {
            #expect(Self.failure(Array(whole[0 ..< length])) == .truncated)
        }
    }

    @Test("Refuses a size field larger than the data")
    func refusesOverstatedSize() {
        var bytes = Self.genericRGBProfile
        bytes.replaceSubrange(0 ..< 4, with: Self.be32(UInt32(bytes.count + 1)))
        #expect(Self.failure(bytes) == .truncated)
    }

    @Test("Refuses a tag count the table cannot hold")
    func refusesHugeTagCount() {
        var bytes = Self.genericRGBProfile
        bytes.replaceSubrange(128 ..< 132, with: Self.be32(0xFFFF_FFFF))
        #expect(Self.failure(bytes) == .truncated)
    }

    @Test("Refuses a tag pointing outside the profile")
    func refusesOutOfRangeTag() {
        var offsetPastEnd = Self.genericRGBProfile
        // The first tag's offset, then its size.
        offsetPastEnd.replaceSubrange(136 ..< 140, with: Self.be32(0xFFFF_FFF0))
        #expect(Self.failure(offsetPastEnd) == .tagOutOfRange(signature("wtpt")))

        var sizePastEnd = Self.genericRGBProfile
        sizePastEnd.replaceSubrange(140 ..< 144, with: Self.be32(0xFFFF_FFF0))
        #expect(Self.failure(sizePastEnd) == .tagOutOfRange(signature("wtpt")))
    }

    @Test("Survives arbitrary corruption without trapping")
    func survivesCorruption() {
        let whole = Self.srgbParametricProfile
        var state: UInt32 = 0x1234_5678
        for _ in 0 ..< 2000 {
            var bytes = whole
            for _ in 0 ..< 4 {
                state = state &* 1_664_525 &+ 1_013_904_223
                let index = Int(state >> 8) % bytes.count
                state = state &* 1_664_525 &+ 1_013_904_223
                bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
            }
            if let profile = try? Self.parse(bytes) {
                _ = ColorConversion.plan(for: profile)
            }
        }
    }

    @Test("Refuses what is not a matrix/TRC RGB display profile")
    func refusesOtherProfiles() {
        let tags = Self.matrixTRC(
            red: Self.srgbColorants.red, green: Self.srgbColorants.green, blue: Self.srgbColorants.blue,
            curve: Self.curv(gamma: 0x0233)
        )

        #expect(Self.failure(Self.profile(colorSpace: "GRAY", tags: tags)) == .colorSpace(signature("GRAY")))
        #expect(Self.failure(Self.profile(colorSpace: "CMYK", tags: tags)) == .colorSpace(signature("CMYK")))
        #expect(Self.failure(Self.profile(connectionSpace: "Lab ", tags: tags))
            == .connectionSpace(signature("Lab ")))
        #expect(Self.failure(Self.profile(deviceClass: "prtr", tags: tags)) == .deviceClass(signature("prtr")))
        #expect(Self.failure(Self.profile(deviceClass: "link", tags: tags)) == .deviceClass(signature("link")))
        #expect(Self.failure(Self.profile(version: (3, 0), tags: tags)) == .version(3))
        #expect(Self.failure(Self.profile(version: (5, 0), tags: tags)) == .version(5))

        // Lookup tables, whichever form they take, even alongside a usable matrix.
        for type in ["mAB ", "mft1", "mft2"] {
            let lut = Self.ascii(type) + [UInt8](repeating: 0, count: 32)
            #expect(Self.failure(Self.profile(tags: tags + [("A2B0", lut)])) == .lookupTables)
        }

        let withoutCurve = Array(tags.dropLast())
        #expect(Self.failure(Self.profile(tags: withoutCurve)) == .missingTag(signature("bTRC")))

        let wrongType = Array(tags.dropLast()) + [("bTRC", Self.srgbColorants.blue)]
        #expect(Self.failure(Self.profile(tags: wrongType)) == .malformedTag(signature("bTRC")))

        var unsigned = Self.profile(tags: tags)
        unsigned.replaceSubrange(36 ..< 40, with: [0, 0, 0, 0])
        #expect(Self.failure(unsigned) == .notAProfile)
    }

    // -- converting -----------------------------------------------------------

    @Test("Converts Generic RGB to what ColorSync makes of it, within one step")
    func matchesColorSync() throws {
        let plan = ColorConversion.plan(for: try Self.parse(Self.genericRGBProfile))
        let conversion = try #require(plan.converter)

        var pixels = Self.referenceInputs
        pixels.withUnsafeMutableBufferPointer { conversion.convert(rgba8: $0) }

        let reference = colorSyncGenericRGBToSRGB
        #expect(reference.count * 4 == pixels.count * 3)

        var worst = 0
        for pixel in 0 ..< reference.count / 3 {
            for channel in 0 ..< 3 {
                let difference = abs(Int(pixels[pixel * 4 + channel]) - Int(reference[pixel * 3 + channel]))
                worst = max(worst, difference)
            }
            #expect(pixels[pixel * 4 + 3] == 255)
        }
        #expect(worst <= 1, "largest difference from ColorSync: \(worst)")
    }

    @Test("Converts 16-bit samples consistently with 8-bit ones")
    func converts16Bit() throws {
        let conversion = try #require(ColorConversion.plan(for: try Self.parse(Self.genericRGBProfile)).converter)

        var wide = Self.referenceInputs.map { UInt16($0) * 257 }
        wide.withUnsafeMutableBufferPointer { conversion.convert(rgba16: $0) }

        let reference = colorSyncGenericRGBToSRGB
        for pixel in 0 ..< reference.count / 3 {
            for channel in 0 ..< 3 {
                let narrowed = (Double(wide[pixel * 4 + channel]) / 257).rounded()
                #expect(abs(narrowed - Double(reference[pixel * 3 + channel])) <= 1)
            }
            #expect(wide[pixel * 4 + 3] == 65535)
        }
    }

    @Test("Leaves alpha alone and converts three-channel rows the same way")
    func leavesAlpha() throws {
        let conversion = try #require(ColorConversion.plan(for: try Self.parse(Self.genericRGBProfile)).converter)

        var rgba: [UInt8] = [200, 100, 50, 7, 10, 20, 30, 0, 1, 2]
        rgba.withUnsafeMutableBufferPointer { conversion.convert(rgba8: $0) }
        #expect(rgba[3] == 7)
        #expect(rgba[7] == 0)
        #expect(rgba[8 ..< 10] == [1, 2], "a partial pixel at the end is left alone")

        var rgb: [UInt8] = [200, 100, 50, 10, 20, 30]
        rgb.withUnsafeMutableBufferPointer { conversion.convert(rgb8: $0) }
        #expect(rgb == [rgba[0], rgba[1], rgba[2], rgba[4], rgba[5], rgba[6]])
    }

    @Test("Reports sRGB profiles as needing nothing", arguments: [
        ColorConversionTests.srgbTableProfile,
        ColorConversionTests.srgbParametricProfile,
    ])
    func srgbIsIdentity(bytes: [UInt8]) throws {
        let plan = ColorConversion.plan(for: try Self.parse(bytes))
        guard case .identity(.profile) = plan else {
            Issue.record("expected identity, got \(plan)")
            return
        }
    }

    @Test("Builds the same conversion from cHRM and gAMA as from a profile")
    func chromaticityMatchesProfile() throws {
        // Generic RGB's primaries and white point, as a cHRM chunk would carry them, with a gAMA
        // of 1/1.8.  The profile's colourants are these adapted to D50, so the two should agree.
        var chromaticity = Chromaticity()
        chromaticity.whiteX = 31271; chromaticity.whiteY = 32902
        chromaticity.redX = 63000; chromaticity.redY = 34000
        chromaticity.greenX = 29500; chromaticity.greenY = 60500
        chromaticity.blueX = 15500; chromaticity.blueY = 7700

        let conversion = try #require(
            ColorConversion.plan(chromaticity: chromaticity, gamma: 55531).converter
        )
        var pixels = Self.referenceInputs
        pixels.withUnsafeMutableBufferPointer { conversion.convert(rgba8: $0) }

        let reference = colorSyncGenericRGBToSRGB
        var worst = 0
        for pixel in 0 ..< reference.count / 3 {
            for channel in 0 ..< 3 {
                worst = max(worst, abs(Int(pixels[pixel * 4 + channel]) - Int(reference[pixel * 3 + channel])))
            }
        }
        #expect(worst <= 2, "largest difference from ColorSync: \(worst)")
    }

    @Test("Reports sRGB chromaticities with a gamma of 1/2.2 as needing nothing")
    func srgbChromaticityIsIdentity() {
        var chromaticity = Chromaticity()
        chromaticity.whiteX = 31270; chromaticity.whiteY = 32900
        chromaticity.redX = 64000; chromaticity.redY = 33000
        chromaticity.greenX = 30000; chromaticity.greenY = 60000
        chromaticity.blueX = 15000; chromaticity.blueY = 6000

        guard case .identity = ColorConversion.plan(chromaticity: chromaticity, gamma: 45455) else {
            Issue.record("expected identity")
            return
        }
        guard case .identity = ColorConversion.plan(chromaticity: nil, gamma: 45455) else {
            Issue.record("expected identity")
            return
        }
        guard case .convert = ColorConversion.plan(chromaticity: nil, gamma: 55556) else {
            Issue.record("a gamma of 1/1.8 should convert")
            return
        }
        // Primaries on a line describe no colour space.
        var degenerate = chromaticity
        degenerate.greenX = 52000; degenerate.greenY = 46500
        degenerate.blueX = 40000; degenerate.blueY = 60000
        guard case .unsupported = ColorConversion.plan(chromaticity: degenerate, gamma: nil) else {
            Issue.record("expected unsupported")
            return
        }
    }

    // -- precedence -----------------------------------------------------------

    static func store() -> InfoStore {
        InfoStore(host: MetadataTests.makeHost(reportingTo: MetadataTests.Ledger()))
    }

    static func attach(_ profile: [UInt8], to info: InfoStore) throws {
        info.profile = try EscapingBuffer<UInt8>.allocated(profile.count, host: info.host)
        for (index, byte) in profile.enumerated() { info.profile.elements[index] = byte }
        info.markValid(InfoStore.Valid.iccp)
    }

    static func genericGamma(_ info: InfoStore) {
        info.gamma = 55556
        info.markValid(InfoStore.Valid.gama)
    }

    @Test("Takes a file with no colour chunks to be sRGB")
    func noChunksIsIdentity() {
        let info = Self.store()
        defer { info.release() }
        #expect(ColorConversion.toSRGB(from: info) == nil)
        guard case .identity(.none) = ColorConversion.plan(for: info) else {
            Issue.record("expected identity")
            return
        }
    }

    @Test("Ranks cICP above iCCP, iCCP above sRGB, and sRGB above cHRM and gAMA")
    func precedence() throws {
        // gAMA alone converts.
        let gammaOnly = Self.store()
        defer { gammaOnly.release() }
        Self.genericGamma(gammaOnly)
        #expect(ColorConversion.plan(for: gammaOnly).source == .chromaticityAndGamma)
        #expect(ColorConversion.toSRGB(from: gammaOnly) != nil)

        // An sRGB chunk overrides it.
        let srgb = Self.store()
        defer { srgb.release() }
        Self.genericGamma(srgb)
        srgb.markValid(InfoStore.Valid.srgb)
        guard case .identity(.srgbChunk) = ColorConversion.plan(for: srgb) else {
            Issue.record("expected the sRGB chunk to decide")
            return
        }

        // A profile overrides the sRGB chunk.
        let profiled = Self.store()
        defer { profiled.release() }
        Self.genericGamma(profiled)
        profiled.markValid(InfoStore.Valid.srgb)
        try Self.attach(Self.genericRGBProfile, to: profiled)
        guard case .convert(_, .profile) = ColorConversion.plan(for: profiled) else {
            Issue.record("expected the profile to decide")
            return
        }

        // An unusable profile still decides, and leaves the pixels alone.
        let unusable = Self.store()
        defer { unusable.release() }
        Self.genericGamma(unusable)
        try Self.attach(Self.profile(colorSpace: "GRAY", tags: []), to: unusable)
        guard case .unsupported(.profile) = ColorConversion.plan(for: unusable) else {
            Issue.record("expected the unusable profile to decide")
            return
        }

        // cICP overrides the profile: sRGB code points mean nothing to do, others are unsupported.
        let coded = Self.store()
        defer { coded.release() }
        try Self.attach(Self.genericRGBProfile, to: coded)
        coded.codePoints.colorPrimaries = 1
        coded.codePoints.transferFunction = 13
        coded.codePoints.videoFullRangeFlag = 1
        coded.markValid(InfoStore.Valid.cicp)
        guard case .identity(.codePoints) = ColorConversion.plan(for: coded) else {
            Issue.record("expected sRGB code points to decide")
            return
        }
        coded.codePoints.colorPrimaries = 9  // BT.2020
        guard case .unsupported(.codePoints) = ColorConversion.plan(for: coded) else {
            Issue.record("expected other code points to be unsupported")
            return
        }
    }
}
