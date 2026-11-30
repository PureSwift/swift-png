// ICCProfile.swift - the one kind of colour profile simple enough to apply exactly
//
// An ICC profile can describe a colour space in two ways.  The general one is a set of lookup
// tables, which can model anything a printer or a camera does and needs a full colour management
// module to evaluate.  The simple one, which almost every display profile and every "working
// space" profile uses, is three tone curves followed by a 3×3 matrix: undo each channel's
// encoding, then mix the three linear channels into the profile connection space.  That form is
// exact, cheap, and small enough to evaluate here; this parser reads it and nothing else.
//
// Everything outside it is refused rather than approximated — a grey or CMYK profile, a profile
// built from lookup tables, a tag whose type is not one of the two curve forms — and so is
// anything malformed, because the profile arrives from a file and every offset and length in it
// is a claim to check rather than a fact.  Refusing is always safe: it leaves the pixels as they
// were decoded, which is what every reader did before this existed.
//
// None of this is part of libpng's behaviour.  The reference reads, stores and returns the iCCP
// chunk without ever evaluating it, and nothing here changes what the C API returns.

/// A matrix/TRC RGB colour profile: three tone curves and the three primaries they feed.
///
/// Parsed from the decompressed bytes of an iCCP chunk — `InfoStore.profile` — with
/// ``init(parsing:)``, which refuses every profile that is not of this form.
public struct ICCProfile: Sendable {
    /// A colour in the profile connection space.
    public struct XYZ: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var z: Double

        public init(x: Double, y: Double, z: Double) {
            self.x = x
            self.y = y
            self.z = z
        }
    }

    /// How one channel's stored values map to linear light, both in `0 ... 1`.
    public enum ToneCurve: Sendable, Equatable {
        /// A `curv` tag with no entries: the values are already linear.
        case identity

        /// A `curv` tag with one entry: a pure power, stored as an unsigned 8.8 fixed-point number.
        case gamma(Double)

        /// A `curv` tag with two or more entries, sampled evenly over the input range and
        /// interpolated linearly between them.
        case table([UInt16])

        /// A `para` tag: one of the five parametric functions, with its parameters in the order the
        /// ICC specification names them — g, a, b, c, d, e, f — as many as that function takes.
        case parametric(function: UInt16, parameters: [Double])

        /// The linear value for a stored value, both clamped to `0 ... 1`.
        public func evaluate(_ value: Double) -> Double {
            let x = value < 0 ? 0 : (value > 1 ? 1 : value)
            let y: Double

            switch self {
            case .identity:
                y = x

            case .gamma(let exponent):
                y = colorPower(x, exponent)

            case .table(let entries):
                guard entries.count > 1 else {
                    y = entries.isEmpty ? x : Double(entries[0]) / 65535
                    break
                }
                let position = x * Double(entries.count - 1)
                let index = Int(position)

                if index >= entries.count - 1 {
                    y = Double(entries[entries.count - 1]) / 65535
                } else {
                    let fraction = position - Double(index)
                    let low = Double(entries[index]), high = Double(entries[index + 1])
                    y = (low + (high - low) * fraction) / 65535
                }

            case .parametric(let function, let p):
                func parameter(_ index: Int) -> Double { index < p.count ? p[index] : 0 }
                let g = parameter(0), a = parameter(1), b = parameter(2), c = parameter(3)
                let d = parameter(4), e = parameter(5), f = parameter(6)

                func power(_ base: Double) -> Double { base > 0 ? colorPower(base, g) : 0 }

                switch function {
                case 0:
                    y = power(x)
                case 1:
                    y = a != 0 && x >= -b / a ? power(a * x + b) : 0
                case 2:
                    y = a != 0 && x >= -b / a ? power(a * x + b) + c : c
                case 3:
                    y = x >= d ? power(a * x + b) : c * x
                case 4:
                    y = x >= d ? power(a * x + b) + e : c * x + f
                default:
                    y = x
                }
            }

            // A profile is entitled to say anything, so a curve that leaves the unit range — or that
            // produces no number at all, from a negative base raised to a fractional power — is held to it.
            guard y == y else { return 0 }
            return y < 0 ? 0 : (y > 1 ? 1 : y)
        }
    }

    /// Why a profile was not accepted.  Every case means the same thing to a caller — leave the
    /// pixels alone — and the distinction is there to say why.
    public enum Unsupported: Error, Sendable, Equatable {
        /// Shorter than its header, its tag table, or the size its header declares.
        case truncated
        /// No `acsp` signature where every profile has one.
        case notAProfile
        /// A major version other than 2 or 4.
        case version(UInt8)
        /// A device class other than display, input, or colour space.
        case deviceClass(UInt32)
        /// A data colour space other than RGB.
        case colorSpace(UInt32)
        /// A connection space other than XYZ.
        case connectionSpace(UInt32)
        /// The profile is built from lookup tables, which this does not evaluate.
        case lookupTables
        /// One of the seven tags a matrix/TRC profile needs is absent.
        case missingTag(UInt32)
        /// A tag's offset or size points outside the profile.
        case tagOutOfRange(UInt32)
        /// A tag holds a type this does not read, or holds it malformed.
        case malformedTag(UInt32)
    }

    /// The profile's major version, 2 or 4.
    public let majorVersion: UInt8
    /// The profile's minor version, from the high nibble of the byte after the major one.
    public let minorVersion: UInt8
    /// The device class signature: `mntr`, `scnr`, or `spac`.
    public let deviceClass: UInt32
    /// The rendering intent the header names, 0 to 3.
    public let renderingIntent: UInt32

    /// The primaries, as the connection space sees them: already adapted to D50.
    public let red: XYZ
    public let green: XYZ
    public let blue: XYZ
    /// The media white point, when the profile records one.  Not needed to convert: the primaries
    /// are relative to the connection space's white already.
    public let whitePoint: XYZ?

    public let redCurve: ToneCurve
    public let greenCurve: ToneCurve
    public let blueCurve: ToneCurve

    /// Reads a matrix/TRC RGB profile, refusing anything else.
    ///
    /// Every offset and length is checked against the profile's declared size and the bytes
    /// actually present, so a malformed profile is refused and never read past.
    public init(parsing bytes: UnsafeBufferPointer<UInt8>) throws(Unsupported) {
        let reader = ProfileReader(bytes: bytes)

        guard bytes.count >= 132, let declared = reader.uint32(at: 0) else {
            throw .truncated
        }
        guard declared >= 132, UInt64(declared) <= UInt64(bytes.count) else {
            throw .truncated
        }
        // From here on the profile is only what its header says it is.
        let size = Int(declared)
        let profile = ProfileReader(bytes: UnsafeBufferPointer(rebasing: bytes[0 ..< size]))

        guard profile.uint32(at: 36) == signature("acsp") else { throw .notAProfile }

        let major = bytes[8]
        guard major == 2 || major == 4 else { throw .version(major) }

        let deviceClass = profile.uint32(at: 12) ?? 0
        guard deviceClass == signature("mntr") || deviceClass == signature("scnr")
            || deviceClass == signature("spac") else {
            throw .deviceClass(deviceClass)
        }

        let colorSpace = profile.uint32(at: 16) ?? 0
        guard colorSpace == signature("RGB ") else { throw .colorSpace(colorSpace) }

        let connectionSpace = profile.uint32(at: 20) ?? 0
        guard connectionSpace == signature("XYZ ") else { throw .connectionSpace(connectionSpace) }

        // The tag table: a count, then twelve bytes a tag.  The count is checked by division so a
        // huge one cannot overflow the multiplication on a 32-bit target.
        guard let tagCount = profile.uint32(at: 128),
              UInt64(tagCount) <= UInt64((size - 132) / 12) else {
            throw .truncated
        }

        var tags: [(signature: UInt32, offset: Int, length: Int)] = []
        tags.reserveCapacity(Int(tagCount))

        for index in 0 ..< Int(tagCount) {
            let entry = 132 + index * 12
            let tag = profile.uint32(at: entry) ?? 0
            let offset = profile.uint32(at: entry + 4) ?? 0
            let length = profile.uint32(at: entry + 8) ?? 0

            guard UInt64(offset) + UInt64(length) <= UInt64(size) else {
                throw .tagOutOfRange(tag)
            }
            tags.append((tag, Int(offset), Int(length)))
        }

        func find(_ name: String) -> (offset: Int, length: Int)? {
            let wanted = signature(name)
            for tag in tags where tag.signature == wanted {
                return (tag.offset, tag.length)
            }
            return nil
        }

        // A profile with lookup tables is meant to be evaluated through them; a colour management
        // module would prefer them to the matrix even when both are present, so this does not
        // pretend the matrix alone describes it.
        for name in ["A2B0", "A2B1", "A2B2", "B2A0", "B2A1", "B2A2"] where find(name) != nil {
            throw .lookupTables
        }

        func xyz(_ name: String) throws(Unsupported) -> XYZ {
            guard let tag = find(name) else { throw .missingTag(signature(name)) }
            guard tag.length >= 20, profile.uint32(at: tag.offset) == signature("XYZ "),
                  let x = profile.s15Fixed16(at: tag.offset + 8),
                  let y = profile.s15Fixed16(at: tag.offset + 12),
                  let z = profile.s15Fixed16(at: tag.offset + 16) else {
                throw .malformedTag(signature(name))
            }
            return XYZ(x: x, y: y, z: z)
        }

        func curve(_ name: String) throws(Unsupported) -> ToneCurve {
            guard let tag = find(name) else { throw .missingTag(signature(name)) }
            guard let parsed = Self.parseCurve(profile, offset: tag.offset, length: tag.length) else {
                throw .malformedTag(signature(name))
            }
            return parsed
        }

        self.majorVersion = major
        self.minorVersion = bytes[9] >> 4
        self.deviceClass = deviceClass
        self.renderingIntent = profile.uint32(at: 64) ?? 0
        self.red = try xyz("rXYZ")
        self.green = try xyz("gXYZ")
        self.blue = try xyz("bXYZ")
        self.whitePoint = find("wtpt") == nil ? nil : try xyz("wtpt")
        self.redCurve = try curve("rTRC")
        self.greenCurve = try curve("gTRC")
        self.blueCurve = try curve("bTRC")
    }

    /// A `curv` or `para` tag, or nothing if the tag is neither or is malformed.
    private static func parseCurve(_ profile: ProfileReader, offset: Int, length: Int) -> ToneCurve? {
        guard length >= 12, let type = profile.uint32(at: offset) else { return nil }

        if type == signature("curv") {
            guard let count = profile.uint32(at: offset + 8),
                  UInt64(count) <= UInt64((length - 12) / 2) else {
                return nil
            }
            switch count {
            case 0:
                return .identity
            case 1:
                guard let raw = profile.uint16(at: offset + 12), raw > 0 else { return nil }
                return .gamma(Double(raw) / 256)
            default:
                var entries = [UInt16]()
                entries.reserveCapacity(Int(count))
                for index in 0 ..< Int(count) {
                    guard let entry = profile.uint16(at: offset + 12 + index * 2) else { return nil }
                    entries.append(entry)
                }
                return .table(entries)
            }
        }

        if type == signature("para") {
            guard let function = profile.uint16(at: offset + 8) else { return nil }
            let counts = [1, 3, 4, 5, 7]
            guard Int(function) < counts.count else { return nil }
            let count = counts[Int(function)]
            guard length >= 12 + count * 4 else { return nil }

            var parameters = [Double]()
            for index in 0 ..< count {
                guard let value = profile.s15Fixed16(at: offset + 12 + index * 4) else { return nil }
                parameters.append(value)
            }
            guard parameters[0] > 0 else { return nil }
            return .parametric(function: function, parameters: parameters)
        }

        return nil
    }
}

/// A four-character code as the big-endian integer a profile stores it as.
func signature(_ text: String) -> UInt32 {
    var value: UInt32 = 0
    for byte in text.utf8 { value = value << 8 | UInt32(byte) }
    return value
}

/// Bounds-checked big-endian reads; every one returns nothing rather than reading past the end.
private struct ProfileReader {
    let bytes: UnsafeBufferPointer<UInt8>

    func uint16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset <= self.bytes.count - 2 else { return nil }
        return UInt16(self.bytes[offset]) << 8 | UInt16(self.bytes[offset + 1])
    }

    func uint32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset <= self.bytes.count - 4 else { return nil }
        var value: UInt32 = 0
        for index in 0 ..< 4 { value = value << 8 | UInt32(self.bytes[offset + index]) }
        return value
    }

    func s15Fixed16(at offset: Int) -> Double? {
        guard let raw = self.uint32(at: offset) else { return nil }
        return Double(Int32(bitPattern: raw)) / 65536
    }
}
