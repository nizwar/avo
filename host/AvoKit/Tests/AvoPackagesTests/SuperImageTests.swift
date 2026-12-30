import CryptoKit
import Foundation
import Testing
@testable import AvoPackages

// Super images as lpmake writes them, tiny, put together here field by field
// from liblp's metadata_format.h rather than with Avo's own writer.

private func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
private func name(_ text: String) -> Data { Data(text.utf8) + Data(count: 36 - text.utf8.count) }
private func sha(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
/// The fields one after another (a chain of + is too much for the type checker).
private func joined(_ fields: Data...) -> Data { fields.reduce(Data(), +) }

/// A super image of 4 MiB: 1 MiB alignment, 4 KiB of metadata a slot, 2 slots.
struct SyntheticSuper {
    var minorVersion: UInt16 = 2
    var system = pattern(0x11, 300 << 10)
    var product = pattern(0x22, 8 << 10)
    var vendor = pattern(0x33, 64 << 10)
    /// Half a MiB after the vendor partition, when there is one.
    var odm: Data?
    var size: UInt64 = 4 << 20
    var systemGroupLimit: UInt64 = 1 << 20
    /// Where the vendor partition says it starts, in sectors.
    var vendorStart: UInt64?

    /// An odm partition as Cuttlefish's: a folder with next to nothing in it.
    static let smallODM = SyntheticSystem.erofs(["etc/build.prop": Data("ro.odm.build.id=1\n".utf8), "etc/group": Data()])

    static func pattern(_ seed: UInt8, _ count: Int) -> Data {
        Data((0..<count).map { (index: Int) -> UInt8 in UInt8(truncatingIfNeeded: index * 7 + index / 256) ^ seed })
    }

    var metadata: Data {
        let first: UInt64 = 2048
        // system in two stretches with product between them.
        let half = UInt64(system.count / 2 / 512)
        let vendorAt = vendorStart ?? 6144
        var extents: [(UInt64, UInt64)] = [(half, first), (half, 4096), (UInt64(product.count / 512), first + 1024), (UInt64(vendor.count / 512), vendorAt)]
        var partitions: [(String, Int, Int, Int)] = [("system_a", 0, 2, 1), ("system_b", 2, 0, 2), ("product_a", 2, 1, 1), ("product_b", 3, 0, 2),
                                                     ("vendor_a", 3, 1, 3), ("vendor_b", 4, 0, 4)]
        if let odm {
            extents.append((UInt64(odm.count / 512), 6144 + 1024))
            partitions += [("odm_a", 4, 1, 3), ("odm_b", 5, 0, 4)]
        }
        var tables = Data()
        // name, attributes (read-only), first extent, extents, group
        for (label, at, count, group) in partitions {
            tables += joined(name(label), le(UInt32(1)), le(UInt32(at)), le(UInt32(count)), le(UInt32(group)))
        }
        let partitionsSize = tables.count
        for (sectors, start) in extents { tables += joined(le(sectors), le(UInt32(0)), le(start), le(UInt32(0))) }
        let extentsSize = tables.count - partitionsSize
        let groups: [(String, UInt64)] = [("default", 0), ("system_group_a", systemGroupLimit), ("system_group_b", systemGroupLimit),
                                          ("vendor_group_a", 1 << 20), ("vendor_group_b", 1 << 20)]
        for (label, limit) in groups {
            tables += joined(name(label), le(UInt32(0)), le(limit))
        }
        let groupsSize = tables.count - partitionsSize - extentsSize
        tables += joined(le(first), le(UInt32(1 << 20)), le(UInt32(0)), le(size), name("super"), le(UInt32(0)))
        let headerSize = minorVersion < 2 ? 128 : 256
        func header(_ checksum: Data) -> Data {
            var header = joined(le(UInt32(0x414C_5030)), le(UInt16(10)), le(minorVersion), le(UInt32(headerSize)), checksum)
            header += joined(le(UInt32(tables.count)), sha(tables))
            // Where each table starts, its entries and their size.
            let descriptors = [(0, partitions.count, 52), (partitionsSize, extents.count, 24), (partitionsSize + extentsSize, 5, 48),
                               (partitionsSize + extentsSize + groupsSize, 1, 64)]
            for (offset, count, length) in descriptors { header += joined(le(UInt32(offset)), le(UInt32(count)), le(UInt32(length))) }
            if minorVersion >= 2 { header += le(UInt32(1)) }
            return header + Data(count: headerSize - header.count)
        }
        return header(sha(header(Data(count: 32)))) + tables
    }

    /// Geometry and metadata, as lpmake puts them before the partitions.
    var head: Data {
        func geometry(_ checksum: Data) -> Data {
            joined(le(UInt32(0x616C_4467)), le(UInt32(52)), checksum, le(UInt32(4096)), le(UInt32(2)), le(UInt32(4096)))
        }
        let block = geometry(sha(geometry(Data(count: 32)))) + Data(count: 4096 - 52)
        let slot = metadata + Data(count: 4096 - metadata.count)
        return joined(Data(count: 4096), block, block, slot, slot, slot, slot)
    }

    var raw: Data {
        var image = head + Data(count: Int(size) - head.count)
        let half = system.count / 2
        image.replaceSubrange((1 << 20)..<(1 << 20) + half, with: system[..<half])
        image.replaceSubrange((2 << 20)..<(2 << 20) + half, with: system[half...])
        image.replaceSubrange((1 << 20) + (512 << 10)..<(1 << 20) + (512 << 10) + product.count, with: product)
        image.replaceSubrange((3 << 20)..<(3 << 20) + vendor.count, with: vendor)
        if let odm { image.replaceSubrange((3 << 20) + (512 << 10)..<(3 << 20) + (512 << 10) + odm.count, with: odm) }
        return image
    }

    /// `raw` as a sparse image: raw chunks, zeros left out or as a fill.
    var sparse: Data { Self.sparse(raw) }

    static func sparse(_ raw: Data) -> Data {
        var chunks = Data(), count: UInt32 = 0
        func add(_ kind: UInt16, _ blocks: Int, _ data: Data) {
            chunks += joined(le(kind), le(UInt16(0)), le(UInt32(blocks)), le(UInt32(12 + data.count)), data)
            count += 1
        }
        let blocks = raw.count / 4096
        var index = 0
        while index < blocks {
            let zero = raw[index * 4096..<(index + 1) * 4096].allSatisfy { $0 == 0 }
            var end = index + 1
            while end < blocks, raw[end * 4096..<(end + 1) * 4096].allSatisfy({ $0 == 0 }) == zero { end += 1 }
            if !zero {
                add(0xCAC1, end - index, raw.subdata(in: index * 4096..<end * 4096))
            } else if count % 3 == 0 {
                add(0xCAC2, end - index, Data(count: 4))
            } else {
                add(0xCAC3, end - index, Data())
            }
            index = end
        }
        add(0xCAC4, 0, Data([1, 2, 3, 4]))
        return sparseHeader(blocks: UInt32(blocks), chunks: count) + chunks
    }

    static func sparseHeader(blocks: UInt32, chunks: UInt32) -> Data {
        joined(le(UInt32(0xED26_FF3A)), le(UInt16(1)), le(UInt16(0)), le(UInt16(28)), le(UInt16(12)), le(UInt32(4096)),
               le(blocks), le(chunks), le(UInt32(0)))
    }
}

private func write(_ data: Data, _ label: String) throws -> URL {
    let url = try scratchFolder("super").appending(path: label)
    try data.write(to: url)
    return url
}

private func content(_ partition: String, of image: URL) throws -> Data {
    let target = try scratchFolder("super").appending(path: partition)
    try SuperImage.extract(partition, from: image, to: target)
    return try Data(contentsOf: target)
}

@Suite struct AndroidDiskImageTests {
    @Test func readsRawAndSparseAlike() throws {
        let raw = SyntheticSuper().raw
        for (data, isSparse) in [(raw, false), (SyntheticSuper.sparse(raw), true)] {
            let image = try AndroidDiskImage(url: write(data, "image.img"))
            #expect(image.isSparse == isSparse)
            #expect(image.size == UInt64(raw.count))
            // Over the edges of chunks, and one byte at the end.
            for range in [0..<16, 4090..<8200, (1 << 20) - 5000..<(1 << 20) + 5000, 0..<raw.count, raw.count - 1..<raw.count] {
                #expect(try image.read(at: UInt64(range.lowerBound), count: range.count) == Array(raw[range]), "\(range)")
            }
            #expect(throws: AndroidImageError.self) { try image.read(at: UInt64(raw.count) - 4, count: 5) }
        }
    }

    @Test func aFillRepeatsItsFourBytes() throws {
        let skipped = joined(le(UInt16(0xCAC3)), le(UInt16(0)), le(UInt32(1)), le(UInt32(12)))
        let filled = joined(le(UInt16(0xCAC2)), le(UInt16(0)), le(UInt32(2)), le(UInt32(16)), Data([1, 2, 3, 4]))
        let sparse = joined(SyntheticSuper.sparseHeader(blocks: 3, chunks: 2), skipped, filled)
        let image = try AndroidDiskImage(url: write(sparse, "fill.img"))
        #expect(image.size == 12288)
        #expect(try image.read(at: 4094, count: 8) == [0, 0, 1, 2, 3, 4, 1, 2])
        #expect(try image.read(at: 4097, count: 5) == [2, 3, 4, 1, 2])
    }

    @Test func aFileCutShortIsRefused() throws {
        let sparse = SyntheticSuper().sparse
        for size in [27, 28, 100, sparse.count / 2, sparse.count - 20] {
            let url = try write(sparse.prefix(size), "short.img")
            // Under 28 bytes nothing says it is sparse; it is no super image either way.
            #expect(throws: AndroidImageError.self) { try SuperPartitionTable.read(from: AndroidDiskImage(url: url)) }
        }
    }
}

@Suite struct SuperImageTests {
    @Test(arguments: [UInt16(0), 1, 2]) func readsAndWritesLpmakesTable(minorVersion: UInt16) throws {
        let fixture = SyntheticSuper(minorVersion: minorVersion)
        let table = try SuperPartitionTable.read(from: AndroidDiskImage(url: write(fixture.sparse, "super.img")))
        #expect(table.partitions.map(\.name) == ["system_a", "system_b", "product_a", "product_b", "vendor_a", "vendor_b"])
        #expect(table.partition("system_a")?.size == UInt64(fixture.system.count))
        #expect(table.partition("system_a")?.extents.count == 2)
        #expect(table.partition("system_b")?.size == 0)
        #expect(table.groups.map(\.name) == ["default", "system_group_a", "system_group_b", "vendor_group_a", "vendor_group_b"])
        #expect(table.devices.first?.size == 4 << 20)
        #expect(table.flags == (minorVersion < 2 ? 0 : 1))
        // Byte for byte: geometry, both slots and every backup.
        #expect(try Data(table.serialized()) == fixture.head)
    }

    @Test func replacesSystemAndKeepsTheRest() throws {
        let fixture = SyntheticSuper()
        let source = try write(fixture.sparse, "super.img")
        // Larger than the old one, with zeros inside; raw and sparse.
        let system = SyntheticSuper.pattern(0x44, 200 << 10) + Data(count: 256 << 10) + SyntheticSuper.pattern(0x55, 100 << 10)
        for data in [system, SyntheticSuper.sparse(system)] {
            let target = try scratchFolder("super").appending(path: "new.img")
            let written = try SuperImage.write(source, to: target, replacing: ["system": .image(write(data, "system.img"))])
            let table = try SuperPartitionTable.read(from: AndroidDiskImage(url: target))
            #expect(table == written)
            #expect(try content("system_a", of: target) == system)
            #expect(try content("product_a", of: target) == fixture.product)
            #expect(try content("vendor_a", of: target) == fixture.vendor)
            #expect(table.partitions.map(\.name) == ["system_a", "system_b", "product_a", "product_b", "vendor_a", "vendor_b"])
            #expect(table.partitions.map(\.attributes) == [1, 1, 1, 1, 1, 1])
            #expect(table.partitions.map(\.group) == [1, 2, 1, 2, 3, 4])
            // One stretch each, aligned to 1 MiB, none over another.
            var end: UInt64 = 2048
            for partition in table.partitions where partition.size > 0 {
                let extent = try #require(partition.extents.first)
                #expect(partition.extents.count == 1)
                #expect(try #require(extent.start) % 2048 == 0)
                #expect(try #require(extent.start) >= end)
                end = try #require(extent.start) + extent.sectors
            }
            // The size stays while everything fits.
            #expect(try target.resourceValues(forKeys: [.fileSizeKey]).fileSize == 4 << 20)
            #expect(!FileManager.default.fileExists(atPath: target.path + ".partial"))
        }
        #expect(try Data(contentsOf: source) == fixture.sparse, "the source image is left as it is")
    }

    @Test func leavesPartitionsOut() throws {
        let source = try write(SyntheticSuper().raw, "super.img")
        let system = SyntheticSuper.pattern(0x44, 8 << 10)
        let target = try scratchFolder("super").appending(path: "new.img")
        let table = try SuperImage.write(source, to: target, replacing: ["system": .image(write(system, "system.img")), "product": .nothing])
        #expect(table.partition("product_a")?.extents.isEmpty == true)
        #expect(try content("product_a", of: target).isEmpty)
        #expect(try content("system_a", of: target) == system)
        #expect(try content("vendor_a", of: target) == SyntheticSuper().vendor)
        #expect(throws: AndroidImageError.self) { try SuperImage.write(source, to: target, replacing: ["oem": .nothing]) }
    }

    @Test func aLargeSystemMakesTheImageAndItsGroupLarger() throws {
        let source = try write(SyntheticSuper().raw, "super.img")
        let system = SyntheticSuper.pattern(0x66, 5 << 20) + Data([1]) // not a whole block
        let target = try scratchFolder("super").appending(path: "new.img")
        let table = try SuperImage.write(source, to: target, replacing: ["system": .image(write(system, "system.img"))])
        // 1 MiB of tables, 5 and a bit of system, product and vendor in their own MiB.
        #expect(table.devices[0].size == 9 << 20)
        #expect(try target.resourceValues(forKeys: [.fileSizeKey]).fileSize == 9 << 20)
        #expect(table.partition("system_a")?.size == 5 << 20 + 4096)
        #expect(table.groups[1].maximumSize == (5 << 20) + 4096 + (8 << 10))
        #expect(table.groups[3].maximumSize == 1 << 20)
        #expect(try content("system_a", of: target) == system + Data(count: 4095))
        #expect(try content("vendor_a", of: target) == SyntheticSuper().vendor)
    }

    @Test func zerosTakeNoRoom() throws {
        let source = try write(SyntheticSuper().raw, "super.img")
        var system = Data(count: 64 << 20)
        system[0] = 1
        let target = try scratchFolder("super").appending(path: "new.img")
        try SuperImage.write(source, to: target, replacing: ["system": .image(write(system, "system.img"))])
        let allocated = try #require(target.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize)
        #expect(allocated < 4 << 20)
    }

    @Test func aDamagedTableIsReadFromItsBackup() throws {
        let fixture = SyntheticSuper()
        let whole = try SuperPartitionTable.read(from: AndroidDiskImage(url: write(fixture.raw, "super.img")))
        // The geometry and slot 0's metadata.
        for offsets in [[4100], [12288 + 300], [4100, 12288 + 4]] {
            var raw = fixture.raw
            for offset in offsets { raw[offset] ^= 0xFF }
            #expect(try SuperPartitionTable.read(from: AndroidDiskImage(url: write(raw, "super.img"))) == whole, "\(offsets)")
        }
        // Slot 0's metadata and its backup.
        var raw = fixture.raw
        raw[12288 + 300] ^= 0xFF
        raw[12288 + 2 * 4096 + 300] ^= 0xFF
        #expect(throws: AndroidImageError.self) { try SuperPartitionTable.read(from: AndroidDiskImage(url: write(raw, "super.img"))) }
    }

    @Test func aPartitionOutsideTheImageIsRefused() throws {
        for start: UInt64 in [8, 8191, 1 << 40, .max] {
            let url = try write(SyntheticSuper(vendorStart: start).raw, "super.img")
            #expect(throws: AndroidImageError.self) { try SuperPartitionTable.read(from: AndroidDiskImage(url: url)) }
        }
    }
}

@Suite struct GenericSystemImageTests {
    /// The start of an ext4 image that says it has `blocks` blocks of 4 KiB.
    private func ext4(blocks: UInt32, size: Int, footer: Bool = false) -> Data {
        var image = SyntheticSuper.pattern(0x77, size)
        var superblock = Data(count: 1024)
        superblock.replaceSubrange(4..<8, with: le(blocks))
        superblock.replaceSubrange(24..<28, with: le(UInt32(2)))
        superblock.replaceSubrange(56..<58, with: le(UInt16(0xEF53)))
        image.replaceSubrange(1024..<2048, with: superblock)
        if footer { image.replaceSubrange(size - 64..<size, with: Data("AVBf".utf8) + Data(count: 60)) }
        return image
    }

    private func erofs(blocks: UInt32, size: Int) -> Data {
        var image = Data(count: size)
        image.replaceSubrange(1024..<1028, with: le(UInt32(0xE0F5_E1E2)))
        image[1024 + 12] = 12
        image.replaceSubrange(1024 + 36..<1024 + 40, with: le(blocks))
        return image
    }

    @Test func saysWhatTheFileIs() throws {
        let plain = try GenericSystemImage.inspect(write(ext4(blocks: 16, size: 64 << 10), "system.img"))
        #expect(plain == .init(fileSystem: .ext4, size: 64 << 10, hasSignature: false))
        let signed = try GenericSystemImage.inspect(write(ext4(blocks: 15, size: 64 << 10, footer: true), "system.img"))
        #expect(signed == .init(fileSystem: .ext4, size: 64 << 10, hasSignature: true))
        let sparse = try GenericSystemImage.inspect(write(SyntheticSuper.sparse(erofs(blocks: 16, size: 64 << 10)), "system.img"))
        #expect(sparse == .init(fileSystem: .erofs, size: 64 << 10, hasSignature: false))
        for wrong in [ext4(blocks: 17, size: 64 << 10), erofs(blocks: 17, size: 64 << 10), Data(count: 64 << 10), Data("PK".utf8), Data()] {
            let url = try write(wrong, "system.img")
            #expect(throws: AndroidImageError.self) { try GenericSystemImage.inspect(url) }
        }
    }

    private func files(in folder: URL) throws -> [String: Data] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .reduce(into: [:]) { $0[$1.lastPathComponent] = try Data(contentsOf: $1) }
    }

    @Test func onlyTheNewFolderHasAnotherSystemAndVerityOff() throws {
        let base = try SyntheticImage(build: "16644040").write(to: scratchFolder("base"))
        try SyntheticSuper(odm: SyntheticSuper.smallODM).sparse.write(to: base.appending(path: "super.img"))
        let before = try files(in: base)
        let system = ext4(blocks: 32, size: 128 << 10)
        let url = try write(system, "system.img")

        let folder = try scratchFolder("gsi").appending(path: "image", directoryHint: .isDirectory)
        try GenericSystemImage.makeImage(in: folder, base: base, system: url, emptied: ["product"])
        #expect(try files(in: base) == before, "the Cuttlefish image is not touched")
        #expect(CuttlefishImageFiles.isImage(folder))
        #expect(try content("system_a", of: folder.appending(path: "super.img")) == system)
        #expect(try content("product_a", of: folder.appending(path: "super.img")).isEmpty)
        #expect(try content("vendor_a", of: folder.appending(path: "super.img")) == SyntheticSuper().vendor)
        // Avo's additions beside what the odm partition had.
        let odm = try AndroidFileSystem(AndroidDiskImage(url: write(content("odm_a", of: folder.appending(path: "super.img")), "odm.img")))
        #expect(try odm.contents(of: "/etc/build.prop") == Array("ro.odm.build.id=1\n".utf8))
        #expect(try odm.contents(of: "/overlay/AvoDisplays.apk").map { Array($0.prefix(2)) } == Array("PK".utf8))
        #expect(AndroidImageStore.vbmetaFlags(folder.appending(path: "vbmeta.img")) == 1)
        var after = try files(in: folder)
        #expect(Set(after.keys) == Set(before.keys))
        // Nothing else differs: the flags are the only change in vbmeta.img.
        after["vbmeta.img"]?.replaceSubrange(120..<124, with: Data(count: 4))
        for (name, data) in after where name != "super.img" { #expect(data == before[name], "\(name)") }
    }

    @Test func aFailureLeavesNoFolder() throws {
        let base = try SyntheticImage().write(to: scratchFolder("base")) // its super.img has no partition table
        let folder = try scratchFolder("gsi").appending(path: "image", directoryHint: .isDirectory)
        let url = try write(ext4(blocks: 16, size: 64 << 10), "system.img")
        #expect(throws: AndroidImageError.self) { try GenericSystemImage.makeImage(in: folder, base: base, system: url) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        // One without an odm partition, and one whose odm is no EROFS.
        for image in [SyntheticSuper(), SyntheticSuper(odm: SyntheticSuper.pattern(0x12, 8 << 10))] {
            try image.sparse.write(to: base.appending(path: "super.img"))
            #expect(throws: (any Error).self) { try GenericSystemImage.makeImage(in: folder, base: base, system: url) }
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
    }
}
