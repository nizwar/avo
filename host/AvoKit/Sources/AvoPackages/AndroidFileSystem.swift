import Foundation

/// Reads single files out of an Android partition image without mounting it:
/// what a Generic System Image says about itself is in its `build.prop`.
/// ext4 and EROFS, the two file systems Android builds partitions with. Of
/// the ways EROFS compresses files, LZ4, which Android uses
/// (EROFSCompression.swift); `AndroidFileSystemError.compressed` for others.
struct AndroidFileSystem {
    private let reader: any PartitionReader

    init(_ image: AndroidDiskImage) throws {
        let superblock = try image.read(at: 1024, count: 1024)
        if superblock.u16(56) == 0xEF53 {
            reader = try Ext4Reader(image, superblock)
        } else if superblock.u32(0) == 0xE0F5_E1E2 {
            reader = try EROFSReader(image, superblock)
        } else {
            throw AndroidFileSystemError.damaged("no ext4 or EROFS")
        }
    }

    /// The contents of the file at `path` (`/system/build.prop`), its first
    /// `limit` bytes; nil when there is no such file. Follows no links.
    func contents(of path: String, limit: Int = 1 << 20) throws -> [UInt8]? {
        guard let node = try node(at: path), node.kind == .file else { return nil }
        return try reader.read(node, count: Int(min(node.size, UInt64(limit))))
    }

    func exists(_ path: String) throws -> Bool { try node(at: path) != nil }

    /// The names in the folder at `path`; nil when there is no such folder.
    func names(in path: String) throws -> [String]? {
        guard let node = try node(at: path), node.kind == .folder else { return nil }
        return try reader.children(of: node).keys.sorted()
    }

    private func node(at path: String) throws -> PartitionNode? {
        var node = try reader.node(reader.root)
        guard node.kind == .folder else { throw AndroidFileSystemError.damaged("no root folder") }
        for part in path.split(separator: "/") {
            guard node.kind == .folder, let next = try reader.children(of: node)[String(part)] else { return nil }
            node = try reader.node(next)
        }
        return node
    }
}

enum AndroidFileSystemError: Error, Equatable {
    case damaged(String)
    /// The file is there, compressed in a way Avo does not read.
    case compressed
}

struct PartitionNode {
    enum Kind { case file, folder, other }
    var number: UInt64
    var kind: Kind
    var size: UInt64
    /// The node as it is on the disk.
    var raw: [UInt8]

    init(number: UInt64, mode: UInt16, size: UInt64, raw: [UInt8]) {
        self.number = number
        self.size = size
        self.raw = raw
        kind = switch mode & 0xF000 {
        case 0x8000: .file
        case 0x4000: .folder
        default: .other
        }
    }
}

protocol PartitionReader {
    var root: UInt64 { get }
    func node(_ number: UInt64) throws -> PartitionNode
    func children(of folder: PartitionNode) throws -> [String: UInt64]
    func read(_ node: PartitionNode, count: Int) throws -> [UInt8]
}

extension PartitionReader {
    /// A folder no real image has: a damaged size must not fill the memory.
    static var largestFolder: UInt64 { 32 << 20 }
}

/// The parts of ext4 that images made by `mke2fs` and `e2fsdroid` use
/// (kernel.org: Documentation/filesystems/ext4).
private struct Ext4Reader: PartitionReader {
    let image: AndroidDiskImage
    let blockSize: UInt64
    let inodesPerGroup: UInt64
    let inodeSize: UInt64
    let descriptorSize: UInt64
    let descriptors: UInt64
    let inodes: UInt64
    let root: UInt64 = 2

    init(_ image: AndroidDiskImage, _ superblock: [UInt8]) throws {
        self.image = image
        guard superblock.u32(24) <= 6 else { throw AndroidFileSystemError.damaged("block size") }
        blockSize = 1024 << UInt64(superblock.u32(24))
        inodes = UInt64(superblock.u32(0))
        inodesPerGroup = UInt64(superblock.u32(40))
        inodeSize = superblock.u32(76) == 0 ? 128 : UInt64(superblock.u16(88))
        let is64Bit = superblock.u32(96) & 0x80 != 0
        descriptorSize = is64Bit ? max(32, UInt64(superblock.u16(254))) : 32
        descriptors = (UInt64(superblock.u32(20)) + 1) * blockSize
        guard inodesPerGroup > 0, (128...4096).contains(inodeSize), descriptorSize <= 1024 else {
            throw AndroidFileSystemError.damaged("superblock")
        }
    }

    func node(_ number: UInt64) throws -> PartitionNode {
        guard number >= 1, number <= inodes else { throw AndroidFileSystemError.damaged("inode \(number)") }
        let group = (number - 1) / inodesPerGroup, index = (number - 1) % inodesPerGroup
        let descriptor = try image.read(at: descriptors + group * descriptorSize, count: Int(descriptorSize))
        let table = UInt64(descriptor.u32(8)) | (descriptorSize >= 64 ? UInt64(descriptor.u32(40)) << 32 : 0)
        let raw = try image.read(at: try offset(ofBlock: table) + index * inodeSize, count: 128)
        return PartitionNode(number: number, mode: raw.u16(0), size: UInt64(raw.u32(4)) | UInt64(raw.u32(108)) << 32, raw: raw)
    }

    private func offset(ofBlock block: UInt64) throws -> UInt64 {
        guard block < image.size / blockSize else { throw AndroidFileSystemError.damaged("block \(block)") }
        return block * blockSize
    }

    func children(of folder: PartitionNode) throws -> [String: UInt64] {
        guard folder.size <= Self.largestFolder else { throw AndroidFileSystemError.damaged("folder") }
        let data = try read(folder, count: Int(folder.size))
        var result: [String: UInt64] = [:]
        var at = 0
        // Entries never cross a block, so an index (htree) reads as empty ones.
        while at + 8 <= data.count {
            let length = Int(data.u16(at + 4)), name = Int(data[at + 6]), inode = UInt64(data.u32(at))
            guard length >= 8, length % 4 == 0, at + length <= data.count, 8 + name <= length else {
                throw AndroidFileSystemError.damaged("folder entry")
            }
            if inode != 0, name > 0 { result[String(decoding: data[at + 8..<at + 8 + name], as: UTF8.self)] = inode }
            at += length
        }
        return result
    }

    func read(_ node: PartitionNode, count: Int) throws -> [UInt8] {
        let flags = node.raw.u32(32)
        // Inline data and block maps: neither mke2fs for Android makes.
        guard flags & 0x0008_0000 != 0, flags & 0x1000_0000 == 0 else { throw AndroidFileSystemError.damaged("no extents") }
        var data = [UInt8](repeating: 0, count: count)
        try fill(&data, from: Array(node.raw[40..<100]), depth: nil)
        return data
    }

    /// Reads the extents of one node of the extent tree into `data`.
    private func fill(_ data: inout [UInt8], from tree: [UInt8], depth expected: Int?) throws {
        let entries = Int(tree.u16(2)), depth = Int(tree.u16(6))
        guard tree.u16(0) == 0xF30A, 12 + entries * 12 <= tree.count, depth <= 5, expected.map({ $0 == depth }) ?? true else {
            throw AndroidFileSystemError.damaged("extents")
        }
        for index in 0..<entries {
            let at = 12 + index * 12
            let first = UInt64(tree.u32(at)) * blockSize
            guard first < UInt64(data.count) else { continue }
            if depth > 0 {
                let block = UInt64(tree.u32(at + 4)) | UInt64(tree.u16(at + 8)) << 32
                try fill(&data, from: try image.read(at: try offset(ofBlock: block), count: Int(blockSize)), depth: depth - 1)
                continue
            }
            // Above 32768 the extent is allocated but not written: zeros.
            let blocks = UInt64(tree.u16(at + 4))
            guard blocks <= 32768 else { continue }
            let start = UInt64(tree.u32(at + 8)) | UInt64(tree.u16(at + 6)) << 32
            let length = min(blocks * blockSize, UInt64(data.count) - first)
            let bytes = try image.read(at: try offset(ofBlock: start), count: Int(length))
            guard bytes.count == Int(length) else { throw AndroidFileSystemError.damaged("it ends early") }
            data.replaceSubrange(Int(first)..<Int(first + length), with: bytes)
        }
    }
}

/// EROFS (kernel.org: Documentation/filesystems/erofs).
struct EROFSReader: PartitionReader {
    let image: AndroidDiskImage
    let blockSize: UInt64
    let metadata: UInt64
    let root: UInt64
    /// `feature_incompat`: LZ4 data is at the end of its blocks, after zeros.
    let padsCompressedData: Bool

    init(_ image: AndroidDiskImage, _ superblock: [UInt8]) throws {
        self.image = image
        guard (9...16).contains(superblock[12]) else { throw AndroidFileSystemError.damaged("block size") }
        blockSize = 1 << UInt64(superblock[12])
        root = UInt64(superblock.u16(14))
        metadata = UInt64(superblock.u32(40)) * blockSize
        padsCompressedData = superblock.u32(80) & 1 != 0
    }

    func offset(of number: UInt64) throws -> UInt64 {
        guard number < image.size / 32, metadata + number * 32 + 64 <= image.size else { throw AndroidFileSystemError.damaged("inode \(number)") }
        return metadata + number * 32
    }

    func node(_ number: UInt64) throws -> PartitionNode {
        let raw = try image.read(at: try offset(of: number), count: 64)
        let extended = raw.u16(0) & 1 != 0
        let size = extended ? UInt64(raw.u32(8)) | UInt64(raw.u32(12)) << 32 : UInt64(raw.u32(8))
        return PartitionNode(number: number, mode: raw.u16(4), size: size, raw: raw)
    }

    func read(_ node: PartitionNode, count: Int) throws -> [UInt8] {
        let format = node.raw.u16(0)
        let layout = format >> 1 & 7
        let start = UInt64(node.raw.u32(16)) * blockSize
        switch layout {
        case 0:
            return try whole(at: start, count: count)
        case 2:
            // The last, partly filled block follows the inode and its attributes.
            let tail = try end(of: node)
            let blocks = node.size / blockSize * blockSize
            let head = min(UInt64(count), blocks)
            var data = head > 0 ? try whole(at: start, count: Int(head)) : []
            if UInt64(count) > head { data += try whole(at: tail, count: count - Int(head)) }
            return data
        case 1, 3:
            return try uncompressed(node, count: count, compact: layout == 3)
        default:
            throw AndroidFileSystemError.damaged("layout \(layout)")
        }
    }

    /// Where a node and its attributes end.
    func end(of node: PartitionNode) throws -> UInt64 {
        let attributes = UInt64(node.raw.u16(2))
        return try offset(of: node.number) + (node.raw.u16(0) & 1 != 0 ? 64 : 32) + (attributes == 0 ? 0 : 12 + (attributes - 1) * 4)
    }

    func whole(at offset: UInt64, count: Int) throws -> [UInt8] {
        guard offset <= image.size, UInt64(count) <= image.size - offset else { throw AndroidFileSystemError.damaged("it ends early") }
        let bytes = try image.read(at: offset, count: count)
        guard bytes.count == count else { throw AndroidFileSystemError.damaged("it ends early") }
        return bytes
    }

    func children(of folder: PartitionNode) throws -> [String: UInt64] {
        guard folder.size <= Self.largestFolder else { throw AndroidFileSystemError.damaged("folder") }
        let data = try read(folder, count: Int(folder.size))
        var result: [String: UInt64] = [:]
        // Every block has its entries, then their names.
        for start in stride(from: 0, to: data.count, by: Int(blockSize)) {
            let block = Array(data[start..<min(start + Int(blockSize), data.count)])
            guard block.count >= 12 else { break }
            let entries = Int(block.u16(8)) / 12
            guard entries > 0, entries * 12 <= block.count else { throw AndroidFileSystemError.damaged("folder entry") }
            for index in 0..<entries {
                let name = Int(block.u16(index * 12 + 8))
                let end = index + 1 < entries ? Int(block.u16(index * 12 + 20)) : block.count
                guard name <= end, end <= block.count else { throw AndroidFileSystemError.damaged("folder entry") }
                let text = block[name..<end].prefix { $0 != 0 }
                result[String(decoding: text, as: UTF8.self)] = UInt64(block.u32(index * 12)) | UInt64(block.u32(index * 12 + 4)) << 32
            }
        }
        return result
    }
}
