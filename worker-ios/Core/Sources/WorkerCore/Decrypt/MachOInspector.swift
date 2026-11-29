import Foundation

public struct MachOSlice: Sendable, Equatable {
    public let cputype: UInt32
    public let cpusubtype: UInt32
    public let hasEncryptionInfo: Bool
    public let cryptid: UInt32

    public var isArm64: Bool { cputype == 0x0100_000C }
    public var isEncrypted: Bool { hasEncryptionInfo && cryptid != 0 }
}

public struct MachOInfo: Sendable, Equatable {
    public let slices: [MachOSlice]

    public var isEmpty: Bool { slices.isEmpty }
    public var hasArm64: Bool { slices.contains { $0.isArm64 } }
    public var anyEncrypted: Bool { slices.contains { $0.isEncrypted } }
}

public enum MachOInspector {
    private static let magic64: UInt32 = 0xfeed_facf
    private static let fatMagic: UInt32 = 0xcafe_babe
    private static let fatMagic64: UInt32 = 0xcafe_babf
    private static let lcEncryptionInfo: UInt32 = 0x21
    private static let lcEncryptionInfo64: UInt32 = 0x2C

    public static func isMachO(url: URL) -> Bool {
        guard let header = try? FileHandle(forReadingFrom: url),
              let data = try? header.read(upToCount: 4),
              data.count == 4 else { return false }
        try? header.close()
        let be = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        let le = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        return le == magic64 || le == magic64.byteSwapped
            || be == fatMagic || be == fatMagic64
    }

    public static func inspect(url: URL) throws -> MachOInfo {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw WorkerError(.unsupportedMachO, message: "cannot open binary")
        }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize >= 4 else {
            throw WorkerError(.unsupportedMachO, message: "truncated binary")
        }
        _ = try handle.seek(toOffset: 0)
        guard let magicData = try? handle.read(upToCount: 4), magicData.count == 4 else {
            throw WorkerError(.unsupportedMachO, message: "truncated binary")
        }
        let beMagic = magicData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        let leMagic = magicData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }

        if leMagic == magic64 {
            return MachOInfo(slices: [try parseThin(handle, offset: 0, limit: fileSize)])
        }
        if beMagic == fatMagic || beMagic == fatMagic64 {
            return MachOInfo(slices: try parseFat(handle, is64: beMagic == fatMagic64, fileSize: fileSize))
        }
        throw WorkerError(.unsupportedMachO, message: "not a supported Mach-O")
    }

    private static func parseFat(_ handle: FileHandle, is64: Bool, fileSize: UInt64) throws -> [MachOSlice] {
        guard let countData = try? read(handle, offset: 4, length: 4), countData.count == 4 else {
            throw WorkerError(.unsupportedMachO, message: "truncated fat header")
        }
        let count = countData.withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
        guard count > 0, count <= 64 else {
            throw WorkerError(.unsupportedMachO, message: "invalid fat slice count")
        }
        let entrySize = is64 ? 32 : 20
        var slices: [MachOSlice] = []
        for index in 0..<count {
            let offset = 8 + index * entrySize
            guard let entry = try? read(handle, offset: UInt64(offset), length: entrySize),
                  entry.count == entrySize else {
                throw WorkerError(.unsupportedMachO, message: "truncated fat arch")
            }
            let cputype: UInt32 = entry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian }
            let sliceOffset: UInt64
            let sliceSize: UInt64
            if is64 {
                sliceOffset = entry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).bigEndian }
                sliceSize = entry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self).bigEndian }
            } else {
                sliceOffset = UInt64(entry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).bigEndian })
                sliceSize = UInt64(entry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).bigEndian })
            }
            guard sliceOffset <= fileSize, sliceSize <= fileSize - sliceOffset, sliceSize >= 32 else {
                throw WorkerError(.unsupportedMachO, message: "fat slice out of bounds")
            }
            if cputype == 0x0100_000C {
                slices.append(try parseThin(handle, offset: sliceOffset, limit: sliceOffset + sliceSize))
            }
        }
        return slices
    }

    private static func parseThin(_ handle: FileHandle, offset: UInt64, limit: UInt64) throws -> MachOSlice {
        guard limit - offset >= 32,
              let header = try? read(handle, offset: offset, length: 32), header.count == 32 else {
            throw WorkerError(.unsupportedMachO, message: "truncated mach header")
        }
        let magic = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
        guard magic == magic64 else {
            throw WorkerError(.unsupportedMachO, message: "unsupported mach magic")
        }
        let cputype = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian }
        let cpusubtype = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian }
        let ncmds = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian }
        let sizeofcmds = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self).littleEndian }

        guard sizeofcmds <= (16 << 20), offset + 32 + UInt64(sizeofcmds) <= limit,
              let commands = try? read(handle, offset: offset + 32, length: Int(sizeofcmds)) else {
            throw WorkerError(.unsupportedMachO, message: "invalid load commands")
        }

        var hasEncryption = false
        var cryptid: UInt32 = 0
        var cursor = 0
        for _ in 0..<ncmds {
            guard cursor + 8 <= commands.count else { break }
            let cmd = commands.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: cursor, as: UInt32.self).littleEndian
            }
            let cmdsize = commands.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: cursor + 4, as: UInt32.self).littleEndian
            }
            guard cmdsize >= 8, cursor + Int(cmdsize) <= commands.count else { break }
            if cmd == lcEncryptionInfo || cmd == lcEncryptionInfo64,
               cmdsize >= 20, cursor + 20 <= commands.count {
                hasEncryption = true
                cryptid = commands.withUnsafeBytes {
                    $0.loadUnaligned(fromByteOffset: cursor + 16, as: UInt32.self).littleEndian
                }
            }
            cursor += Int(cmdsize)
        }
        return MachOSlice(cputype: cputype, cpusubtype: cpusubtype,
                          hasEncryptionInfo: hasEncryption, cryptid: cryptid)
    }

    private static func read(_ handle: FileHandle, offset: UInt64, length: Int) throws -> Data {
        _ = try handle.seek(toOffset: offset)
        return try handle.read(upToCount: length) ?? Data()
    }
}
