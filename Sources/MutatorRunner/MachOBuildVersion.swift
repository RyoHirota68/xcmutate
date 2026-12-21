import Foundation

/// Platform and minimum OS version of a Mach-O file, read from its `LC_BUILD_VERSION` load command without starting a
/// process (the `vtool -show-build` of a test bundle could take more than a minute on a slow runner).
enum MachOBuildVersion {
    /// The names that `vtool -show-build` prints for the platforms of `LC_BUILD_VERSION` (`<mach-o/loader.h>`).
    static let platformNames: [UInt32: String] = [
        1: "MACOS", 2: "IOS", 3: "TVOS", 4: "WATCHOS", 5: "BRIDGEOS", 6: "MACCATALYST", 7: "IOSSIMULATOR",
        8: "TVOSSIMULATOR", 9: "WATCHOSSIMULATOR", 10: "DRIVERKIT", 11: "VISIONOS", 12: "VISIONOSSIMULATOR",
    ]

    /// The CPU type of an architecture name as `uname` gives it, for choosing the slice of a universal file.
    static func cpuType(architecture: String) -> UInt32? {
        switch architecture {
        case "arm64", "arm64e": 0x0100_000C
        case "x86_64": 0x0100_0007
        default: nil
        }
    }

    /// Reads the file at `path`; nil when it cannot be read or has no `LC_BUILD_VERSION`.
    static func read(path: String, architecture: String) -> (platform: String, minimumOS: String)? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return nil }
        return parse(data, architecture: architecture)
    }

    /// In a universal file, the slice of `architecture` is read, or the first slice when there is none for it (as
    /// `vtool` prints the first slice first).
    static func parse(_ data: Data, architecture: String) -> (platform: String, minimumOS: String)? {
        let bytes = [UInt8](data.prefix(8))
        guard bytes.count >= 8 else { return nil }
        let bigEndianMagic = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        switch bigEndianMagic {
        case 0xCAFE_BABE, 0xCAFE_BABF:
            let is64 = bigEndianMagic == 0xCAFE_BABF
            guard let count = bigEndian32(data, at: 4), count > 0, count <= 64 else { return nil }
            let entrySize = is64 ? 32 : 20
            var slices: [(cpuType: UInt32, offset: Int, size: Int)] = []
            for index in 0..<Int(count) {
                let entry = 8 + index * entrySize
                guard let cpuType = bigEndian32(data, at: entry) else { return nil }
                let offset: UInt64?
                let size: UInt64?
                if is64 {
                    offset = bigEndian64(data, at: entry + 8)
                    size = bigEndian64(data, at: entry + 16)
                } else {
                    offset = bigEndian32(data, at: entry + 8).map(UInt64.init)
                    size = bigEndian32(data, at: entry + 12).map(UInt64.init)
                }
                guard let offset, let size, offset <= UInt64(data.count), size <= UInt64(data.count) - offset else { return nil }
                slices.append((cpuType, Int(offset), Int(size)))
            }
            let wanted = cpuType(architecture: architecture)
            guard let slice = slices.first(where: { $0.cpuType == wanted }) ?? slices.first else { return nil }
            let start = data.startIndex + slice.offset
            return parseThin(data.subdata(in: start..<(start + slice.size)))
        default:
            return parseThin(data)
        }
    }

    /// A Mach-O file of one architecture (little-endian, as on every Apple platform the tool supports).
    static func parseThin(_ data: Data) -> (platform: String, minimumOS: String)? {
        guard let magic = littleEndian32(data, at: 0) else { return nil }
        let headerSize: Int
        switch magic {
        case 0xFEED_FACF: headerSize = 32
        case 0xFEED_FACE: headerSize = 28
        default: return nil
        }
        guard let count = littleEndian32(data, at: 16), let commandsSize = littleEndian32(data, at: 20),
              headerSize + Int(commandsSize) <= data.count else { return nil }
        let end = headerSize + Int(commandsSize)
        var offset = headerSize
        for _ in 0..<count {
            guard offset + 8 <= end, let command = littleEndian32(data, at: offset), let size = littleEndian32(data, at: offset + 4),
                  size >= 8, offset + Int(size) <= end else { return nil }
            if command == 0x32 { // LC_BUILD_VERSION
                guard size >= 24, let platform = littleEndian32(data, at: offset + 8), let minimumOS = littleEndian32(data, at: offset + 12) else {
                    return nil
                }
                return (platformNames[platform] ?? "\(platform)", version(minimumOS))
            }
            offset += Int(size)
        }
        return nil
    }

    /// `xxxx.yy.zz` in nibbles, printed as `vtool` prints it: the patch only when it is not 0.
    static func version(_ value: UInt32) -> String {
        let major = value >> 16
        let minor = (value >> 8) & 0xFF
        let patch = value & 0xFF
        return patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
    }

    private static func littleEndian32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let start = data.startIndex + offset
        return (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[start + $1]) << (8 * UInt32($1)) }
    }

    private static func bigEndian32(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let start = data.startIndex + offset
        return (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(data[start + $1]) }
    }

    private static func bigEndian64(_ data: Data, at offset: Int) -> UInt64? {
        guard offset >= 0, offset + 8 <= data.count else { return nil }
        let start = data.startIndex + offset
        return (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(data[start + $1]) }
    }
}
