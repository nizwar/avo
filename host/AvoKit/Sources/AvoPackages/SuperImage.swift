import CryptoKit
import Foundation

/// The logical partition table of a super image: AOSP's liblp metadata
/// (system/core/fs_mgr/liblp, metadata_format.h, version 10.0 to 10.2).
///
///     0       reserved (no boot sector)
///     4096    geometry, then its backup
///     12288   metadata of every slot, then the backups of every slot
///     …       the partitions, from `BlockDevice.firstSector` on
///
/// First-stage init maps the partitions of slot 0 (`_a`) with dm-linear.
struct SuperPartitionTable: Equatable, Sendable {
    static let sector: UInt64 = 512
    static let reserved = 4096
    static let geometrySize = 4096
    private static let geometryMagic: UInt32 = 0x616C_4467
    private static let headerMagic: UInt32 = 0x414C_5030
    private static let geometryLength = 52
    private static let partitionLength = 52, extentLength = 24, groupLength = 48, deviceLength = 64

    struct Extent: Equatable, Sendable {
        var sectors: UInt64
        /// The first sector on `device`; nil for one that reads as zeros.
        var start: UInt64?
        var device: UInt32 = 0
    }

    struct Partition: Equatable, Sendable {
        var name: String
        var attributes: UInt32
        var group: Int
        var extents: [Extent]

        var size: UInt64 { extents.reduce(0) { $0 + $1.sectors } * SuperPartitionTable.sector }
        /// The name in slot 0: tables of a build for either slot leave the suffix out.
        var nameInSlotA: String { attributes & 2 != 0 ? name + "_a" : name }
    }

    struct Group: Equatable, Sendable {
        var name: String
        var flags: UInt32
        /// In bytes; 0: no limit.
        var maximumSize: UInt64
    }

    struct BlockDevice: Equatable, Sendable {
        var firstSector: UInt64
        var alignment: UInt32
        var alignmentOffset: UInt32
        var size: UInt64
        var name: String
        var flags: UInt32
    }

    /// The most one copy of the metadata may take, and how many slots have one.
    var metadataSize: Int
    var slots: Int
    var blockSize: UInt32
    var minorVersion: UInt16
    /// Header flags (version 10.2: virtual A/B, overlays active).
    var flags: UInt32
    var partitions: [Partition]
    var groups: [Group]
    var devices: [BlockDevice]

    func partition(_ name: String) -> Partition? { partitions.first { $0.nameInSlotA == name } }

    // MARK: Reading

    static func read(from image: AndroidDiskImage) throws -> SuperPartitionTable {
        var problem: any Error = AndroidImageError.notAnImage("super: no logical partitions")
        for offset in [reserved, reserved + geometrySize] where image.size >= UInt64(offset + geometrySize) {
            do {
                let geometry = try Geometry(image.read(at: UInt64(offset), count: geometrySize))
                let first = reserved + 2 * geometrySize
                // Slot 0's metadata, then its backup.
                for start in [first, first + geometry.metadataSize * geometry.slots] {
                    do {
                        guard UInt64(start + geometry.metadataSize) <= image.size else { throw damaged("it ends early") }
                        return try SuperPartitionTable(geometry, metadata: image.read(at: UInt64(start), count: geometry.metadataSize))
                    } catch { problem = error }
                }
            } catch { problem = error }
        }
        throw problem
    }

    private static func damaged(_ what: String) -> AndroidImageError { .notAnImage("super: damaged partition table (\(what))") }

    private struct Geometry {
        var metadataSize: Int
        var slots: Int
        var blockSize: UInt32

        init(_ bytes: [UInt8]) throws {
            guard bytes.u32(0) == geometryMagic else { throw AndroidImageError.notAnImage("super: no logical partitions") }
            var checked = Array(bytes[..<geometryLength])
            checked.replaceSubrange(8..<40, with: [UInt8](repeating: 0, count: 32))
            guard bytes.u32(4) == geometryLength, Array(SHA256.hash(data: checked)) == Array(bytes[8..<40]) else { throw damaged("geometry") }
            let size = bytes.u32(40), slots = bytes.u32(44)
            blockSize = bytes.u32(48)
            // Far above what builds use (64 KiB, 2 or 3 slots).
            guard size > 0, size % 512 == 0, size <= 16 << 20, (1...16).contains(slots), blockSize > 0, blockSize % 512 == 0 else {
                throw damaged("geometry")
            }
            metadataSize = Int(size)
            self.slots = Int(slots)
        }
    }

    private init(_ geometry: Geometry, metadata bytes: [UInt8]) throws {
        guard bytes.count >= 256, bytes.u32(0) == Self.headerMagic else { throw Self.damaged("header") }
        guard bytes.u16(4) == 10, bytes.u16(6) <= 2 else {
            throw AndroidImageError.notAnImage("super: partition table version \(bytes.u16(4)).\(bytes.u16(6))")
        }
        minorVersion = bytes.u16(6)
        let headerSize = minorVersion < 2 ? 128 : 256
        var header = Array(bytes[..<headerSize])
        header.replaceSubrange(12..<44, with: [UInt8](repeating: 0, count: 32))
        guard bytes.u32(8) == headerSize, Array(SHA256.hash(data: header)) == Array(bytes[12..<44]) else { throw Self.damaged("header checksum") }
        let tablesSize = Int(bytes.u32(44))
        guard tablesSize <= bytes.count - headerSize else { throw Self.damaged("tables") }
        let tables = Array(bytes[headerSize..<headerSize + tablesSize])
        guard Array(SHA256.hash(data: tables)) == Array(bytes[48..<80]) else { throw Self.damaged("tables checksum") }

        /// The offsets of a table's entries, whose descriptor is at `at`.
        func entries(_ at: Int, length: Int) throws -> [Int] {
            let offset = Int(bytes.u32(at)), count = Int(bytes.u32(at + 4))
            guard Int(bytes.u32(at + 8)) == length, offset <= tablesSize, count <= (tablesSize - offset) / length else {
                throw Self.damaged("tables")
            }
            return (0..<count).map { offset + $0 * length }
        }
        devices = try entries(116, length: Self.deviceLength).map { at in
            BlockDevice(firstSector: tables.u64(at), alignment: tables.u32(at + 8), alignmentOffset: tables.u32(at + 12),
                        size: tables.u64(at + 16), name: tables.text(at + 24, 36), flags: tables.u32(at + 60))
        }
        guard let superDevice = devices.first,
              superDevice.firstSector <= superDevice.size / Self.sector,
              UInt64(Self.reserved + 2 * (Self.geometrySize + geometry.metadataSize * geometry.slots)) <= superDevice.firstSector * Self.sector else {
            throw Self.damaged("block device")
        }
        let devices = devices
        let extents = try entries(92, length: Self.extentLength).map { at -> Extent in
            let sectors = tables.u64(at), device = tables.u32(at + 20)
            switch tables.u32(at + 8) {
            case 0:
                let start = tables.u64(at + 12)
                guard Int(device) < devices.count, case let end = devices[Int(device)].size / Self.sector,
                      start >= devices[Int(device)].firstSector, start <= end, sectors <= end - start else { throw Self.damaged("extent") }
                return Extent(sectors: sectors, start: start, device: device)
            case 1:
                guard sectors <= UInt64.max / Self.sector / 4096 else { throw Self.damaged("extent") }
                return Extent(sectors: sectors, start: nil)
            default:
                throw Self.damaged("extent")
            }
        }
        groups = try entries(104, length: Self.groupLength).map { at in
            Group(name: tables.text(at, 36), flags: tables.u32(at + 36), maximumSize: tables.u64(at + 40))
        }
        let groups = groups, attributes: UInt32 = minorVersion == 0 ? 0b11 : 0b1111
        partitions = try entries(80, length: Self.partitionLength).map { at in
            let first = Int(tables.u32(at + 40)), count = Int(tables.u32(at + 44)), group = Int(tables.u32(at + 48))
            guard tables.u32(at + 36) & ~attributes == 0, first + count <= extents.count, group < groups.count else { throw Self.damaged("partition") }
            return Partition(name: tables.text(at, 36), attributes: tables.u32(at + 36), group: group, extents: Array(extents[first..<first + count]))
        }
        metadataSize = geometry.metadataSize
        slots = geometry.slots
        blockSize = geometry.blockSize
        flags = minorVersion < 2 ? 0 : bytes.u32(128)
    }

    // MARK: Writing

    /// What goes before the first partition: the geometry and this table for
    /// every slot, with their backups.
    func serialized() throws -> [UInt8] {
        let metadata = try serializedMetadata()
        var geometry = Bytes()
        geometry.u32(Self.geometryMagic)
        geometry.u32(UInt32(Self.geometryLength))
        geometry.zeros(32)
        geometry.u32(UInt32(metadataSize))
        geometry.u32(UInt32(slots))
        geometry.u32(blockSize)
        geometry.bytes.replaceSubrange(8..<40, with: Array(SHA256.hash(data: geometry.bytes)))
        geometry.zeros(Self.geometrySize - geometry.bytes.count)
        var result = [UInt8](repeating: 0, count: Self.reserved)
        result += geometry.bytes + geometry.bytes
        for _ in 0..<2 * slots { result += metadata + [UInt8](repeating: 0, count: metadataSize - metadata.count) }
        return result
    }

    private func serializedMetadata() throws -> [UInt8] {
        var partitionTable = Bytes(), extentTable = Bytes(), groupTable = Bytes(), deviceTable = Bytes()
        var extents: UInt32 = 0
        for partition in partitions {
            try partitionTable.text(partition.name, 36)
            partitionTable.u32(partition.attributes)
            partitionTable.u32(extents)
            partitionTable.u32(UInt32(partition.extents.count))
            partitionTable.u32(UInt32(partition.group))
            extents += UInt32(partition.extents.count)
            for extent in partition.extents {
                extentTable.u64(extent.sectors)
                extentTable.u32(extent.start == nil ? 1 : 0)
                extentTable.u64(extent.start ?? 0)
                extentTable.u32(extent.start == nil ? 0 : extent.device)
            }
        }
        for group in groups {
            try groupTable.text(group.name, 36)
            groupTable.u32(group.flags)
            groupTable.u64(group.maximumSize)
        }
        for device in devices {
            deviceTable.u64(device.firstSector)
            deviceTable.u32(device.alignment)
            deviceTable.u32(device.alignmentOffset)
            deviceTable.u64(device.size)
            try deviceTable.text(device.name, 36)
            deviceTable.u32(device.flags)
        }
        let tables = [(partitionTable, Self.partitionLength), (extentTable, Self.extentLength),
                      (groupTable, Self.groupLength), (deviceTable, Self.deviceLength)]
        let contents = tables.flatMap(\.0.bytes)
        let headerSize = minorVersion < 2 ? 128 : 256
        var header = Bytes()
        header.u32(Self.headerMagic)
        header.u16(10)
        header.u16(minorVersion)
        header.u32(UInt32(headerSize))
        header.zeros(32)
        header.u32(UInt32(contents.count))
        header.bytes += SHA256.hash(data: contents)
        var offset = 0
        for (table, length) in tables {
            header.u32(UInt32(offset))
            header.u32(UInt32(table.bytes.count / length))
            header.u32(UInt32(length))
            offset += table.bytes.count
        }
        if minorVersion >= 2 { header.u32(flags) }
        header.zeros(headerSize - header.bytes.count)
        header.bytes.replaceSubrange(12..<44, with: Array(SHA256.hash(data: header.bytes)))
        guard header.bytes.count + contents.count <= metadataSize else { throw AndroidImageError.io("super: the partition table is too large") }
        return header.bytes + contents
    }

    private struct Bytes {
        var bytes: [UInt8] = []
        mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }
        mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }
        mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { bytes += $0 } }
        mutating func zeros(_ count: Int) { bytes += [UInt8](repeating: 0, count: count) }
        mutating func text(_ value: String, _ length: Int) throws {
            let text = Array(value.utf8)
            guard text.count <= length else { throw AndroidImageError.io("super: the name \(value) is too long") }
            bytes += text
            zeros(length - text.count)
        }
    }
}

/// A super image with some partitions of another one replaced.
enum SuperImage {
    enum Content: Equatable, Sendable {
        /// The whole of an image file, raw or sparse.
        case image(URL)
        /// Zero bytes: first-stage init makes no device for it.
        case nothing
    }

    /// Writes `source`'s super image to `destination` (a raw file with
    /// holes, replacing one there) with `contents` in the partitions of
    /// slot `_a` they name ("system"), and the others as they are. Every
    /// partition gets one stretch of the new image, at the alignment the
    /// table asks for. A system partition larger than the build planned for
    /// makes the image and its partition group larger.
    /// `progress`: the share done; throw from it to stop.
    @discardableResult
    static func write(_ source: URL, to destination: URL, replacing contents: [String: Content],
                      progress: (Double) throws -> Void = { _ in }) throws -> SuperPartitionTable {
        let original = try AndroidDiskImage(url: source)
        var table = try SuperPartitionTable.read(from: original)
        guard table.devices.count == 1 else { throw AndroidImageError.notAnImage("super: it spans several block devices") }
        for name in contents.keys where table.partition(name + "_a") == nil {
            throw AndroidImageError.notAnImage("super: there is no \(name) partition")
        }

        /// Where the bytes of a partition of the new image come from.
        var pieces: [(image: AndroidDiskImage, from: UInt64, length: UInt64, to: UInt64)] = []
        let device = table.devices[0]
        let alignment = max(UInt64(device.alignment), UInt64(table.blockSize), SuperPartitionTable.sector)
        var end = device.firstSector * SuperPartitionTable.sector
        for index in table.partitions.indices {
            let partition = table.partitions[index]
            let content = contents.first { partition.nameInSlotA == $0.key + "_a" }?.value
            let size: UInt64
            let start = (end + alignment - 1) / alignment * alignment
            switch content {
            case .nothing:
                size = 0
            case .image(let url):
                let image = try AndroidDiskImage(url: url)
                // AVB looks for its footer at the partition's end, so the
                // partition is as large as the image (rounded up to a block).
                size = (image.size + UInt64(table.blockSize) - 1) / UInt64(table.blockSize) * UInt64(table.blockSize)
                pieces.append((image, 0, image.size, start))
            case nil:
                size = partition.size
                var at = start
                for extent in partition.extents {
                    if let from = extent.start {
                        pieces.append((original, from * SuperPartitionTable.sector, extent.sectors * SuperPartitionTable.sector, at))
                    }
                    at += extent.sectors * SuperPartitionTable.sector
                }
            }
            table.partitions[index].extents = size == 0 ? []
                : [.init(sectors: size / SuperPartitionTable.sector, start: start / SuperPartitionTable.sector)]
            if size > 0 { end = start + size }
        }
        for index in table.groups.indices where table.groups[index].maximumSize > 0 {
            let used = table.partitions.filter { $0.group == index }.reduce(0) { $0 + $1.size }
            table.groups[index].maximumSize = max(table.groups[index].maximumSize, used)
        }
        table.devices[0].size = max(device.size, (end + alignment - 1) / alignment * alignment)

        let partial = destination.appendingPathExtension("partial")
        let target = open(partial.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard target >= 0 else { throw AndroidImageError.io(String(cString: strerror(errno))) }
        do {
            guard ftruncate(target, off_t(table.devices[0].size)) == 0 else { throw AndroidImageError.io(String(cString: strerror(errno))) }
            try table.serialized().withUnsafeBytes { try AndroidDiskImage.write($0, to: target, at: 0) }
            let total = Double(max(pieces.reduce(0) { $0 + $1.length }, 1))
            var done: UInt64 = 0
            for piece in pieces {
                try piece.image.copy(piece.from..<piece.from + piece.length, to: target, at: piece.to) { count in
                    done += count
                    try progress(Double(done) / total)
                }
            }
            guard fsync(target) == 0 else { throw AndroidImageError.io(String(cString: strerror(errno))) }
        } catch {
            close(target)
            unlink(partial.path)
            throw error
        }
        close(target)
        guard rename(partial.path, destination.path) == 0 else {
            let problem = String(cString: strerror(errno))
            unlink(partial.path)
            throw AndroidImageError.io(problem)
        }
        return table
    }

    /// One partition of a super image ("vendor_a"), to read from; nil when
    /// there is none, or nothing in it.
    static func partition(_ name: String, of source: URL) throws -> AndroidDiskImage? {
        let image = try AndroidDiskImage(url: source)
        guard let partition = try SuperPartitionTable.read(from: image).partition(name), partition.size > 0 else { return nil }
        return try image.part(partition.extents.map { extent in
            let length = extent.sectors * SuperPartitionTable.sector
            return (extent.start.map { $0 * SuperPartitionTable.sector }.map { $0..<$0 + length }, length)
        }, name: name)
    }

    /// Writes one partition of a super image ("vendor_a") to a file of its own.
    static func extract(_ name: String, from source: URL, to destination: URL) throws {
        let image = try AndroidDiskImage(url: source)
        guard let partition = try SuperPartitionTable.read(from: image).partition(name) else {
            throw AndroidImageError.notAnImage("super: there is no \(name) partition")
        }
        let target = open(destination.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard target >= 0, ftruncate(target, off_t(partition.size)) == 0 else { throw AndroidImageError.io(String(cString: strerror(errno))) }
        defer { close(target) }
        var at: UInt64 = 0
        for extent in partition.extents {
            let length = extent.sectors * SuperPartitionTable.sector
            if let start = extent.start.map({ $0 * SuperPartitionTable.sector }) { try image.copy(start..<start + length, to: target, at: at) }
            at += length
        }
    }
}
