import Foundation

// Files that EROFS keeps compressed, as `mkfs.erofs -zlz4hc` makes them for
// Android's partitions (kernel.org: Documentation/filesystems/erofs, "Data
// compression"). A file is cut into clusters of a block's size; an index says
// for each whether a new compressed extent begins in it, where in the cluster,
// and in which block of the partition its data is.

extension EROFSReader {
    /// The first `count` bytes of a compressed file.
    func uncompressed(_ node: PartitionNode, count: Int, compact: Bool) throws -> [UInt8] {
        guard count > 0 else { return [] }
        let clusters = try ClusterIndex(self, node, compact: compact)
        var data: [UInt8] = []
        data.reserveCapacity(count)
        while data.count < count {
            let extent = try clusters.extent(at: UInt64(data.count))
            let length = Int(min(extent.end, node.size)) - data.count
            guard length > 0, extent.start == UInt64(data.count) else { throw AndroidFileSystemError.damaged("clusters") }
            var packed = try whole(at: extent.block * blockSize, count: Int(extent.blocks * blockSize))
            guard extent.isCompressed else {
                guard length <= packed.count else { throw AndroidFileSystemError.damaged("clusters") }
                data += packed.prefix(length)
                continue
            }
            if padsCompressedData { packed = Array(packed.drop { $0 == 0 }) }
            data += try LZ4.block(packed, count: length)
        }
        return Array(data.prefix(count))
    }
}

/// The clusters of one compressed file.
private struct ClusterIndex {
    struct Extent {
        var start: UInt64
        var end: UInt64
        var block: UInt64
        var blocks: UInt64
        var isCompressed: Bool
    }

    private struct Cluster {
        var type: Int
        /// Where in the cluster a new extent begins.
        var offset: UInt64
        var block: UInt64
    }

    private static let plain = 0, head = 1, inner = 2
    /// In an inner cluster's distance: it is a count of blocks instead.
    private static let blockCount = 1 << 11

    private let reader: EROFSReader
    private let size: UInt64
    private let bits: UInt64
    private let table: UInt64
    private let compact: Bool
    private let largeClusters: Bool
    private let count: UInt64
    /// Of a compact index: the clusters before the packs of 16, and in them.
    private let first: UInt64
    private let packed: UInt64

    init(_ reader: EROFSReader, _ node: PartitionNode, compact: Bool) throws {
        self.reader = reader
        self.compact = compact
        size = node.size
        let start = (try reader.end(of: node) + 7) / 8 * 8
        let header = try reader.whole(at: start, count: 8)
        let advise = header.u16(4)
        // LZ4 alone; no tail kept in the index, no fragments, no other order of plain data.
        guard header[6] & 0x0F == 0, header[7] & 0x80 == 0, advise & 0x38 == 0 else { throw AndroidFileSystemError.compressed }
        bits = UInt64(reader.blockSize.trailingZeroBitCount) + UInt64(header[7] & 7)
        guard bits <= 14 else { throw AndroidFileSystemError.compressed }
        largeClusters = advise & 0x06 != 0
        count = (size + (1 << bits) - 1) >> bits
        table = start + (compact ? 8 : 16)
        first = compact ? min((32 - table % 32) / 4 % 8, count) : 0
        packed = compact && advise & 1 != 0 ? (count - first) / 16 * 16 : 0
    }

    /// The extent that holds the byte at `offset`, where one begins.
    func extent(at offset: UInt64) throws -> Extent {
        let number = offset >> bits
        let cluster = try self.cluster(number)
        guard cluster.type != Self.inner, number << bits + cluster.offset == offset else { throw AndroidFileSystemError.damaged("clusters") }
        var blocks: UInt64 = 1, next = number + 1
        if largeClusters, cluster.type != Self.plain, next < count, let long = try blockCount(next) { blocks = long }
        while next < count, try self.cluster(next).type == Self.inner { next += 1 }
        let end = next < count ? try next << bits + self.cluster(next).offset : size
        guard end > offset, blocks <= 256 else { throw AndroidFileSystemError.damaged("clusters") }
        return Extent(start: offset, end: end, block: cluster.block, blocks: blocks, isCompressed: cluster.type != Self.plain)
    }

    private func cluster(_ number: UInt64) throws -> Cluster {
        guard compact else {
            let entry = try reader.whole(at: table + number * 8, count: 8)
            return Cluster(type: Int(entry.u16(0) & 3), offset: UInt64(entry.u16(2)), block: UInt64(entry.u32(4)))
        }
        let (pack, slot) = try self.pack(number)
        let (type, low) = pack.entry(slot)
        guard type != Self.inner else { return Cluster(type: type, offset: 0, block: 0) }
        return Cluster(type: type, offset: UInt64(low), block: UInt64(pack.base) + (try pack.blocksBefore(slot, large: largeClusters)))
    }

    /// The blocks of the extent that the cluster before `number` begins, when this one says.
    private func blockCount(_ number: UInt64) throws -> UInt64? {
        let distance: Int
        if compact {
            let (pack, slot) = try self.pack(number)
            let (type, low) = pack.entry(slot)
            guard type == Self.inner else { return nil }
            distance = low
        } else {
            let entry = try reader.whole(at: table + number * 8, count: 8)
            guard Int(entry.u16(0) & 3) == Self.inner else { return nil }
            distance = Int(entry.u16(4))
        }
        return distance & Self.blockCount != 0 ? UInt64(distance & ~Self.blockCount) : nil
    }

    /// Clusters packed two (4 bytes each) or sixteen (2 bytes each) together:
    /// their entries, bit by bit, then the block of the data before the first.
    private struct Pack {
        var bytes: [UInt8]
        var slots: Int
        var lowBits: Int

        var base: UInt32 { bytes.u32(bytes.count - 4) }

        func entry(_ slot: Int) -> (type: Int, low: Int) {
            let at = (bytes.count - 4) * 8 / slots * slot
            var value: UInt32 = 0
            for index in 0..<4 where at / 8 + index < bytes.count { value |= UInt32(bytes[at / 8 + index]) << (8 * UInt32(index)) }
            value >>= UInt32(at % 8)
            return (Int(value >> UInt32(lowBits)) & 3, Int(value) & (1 << lowBits - 1))
        }

        /// The blocks between `base` and the data of the extent that begins in `slot`.
        func blocksBefore(_ slot: Int, large: Bool) throws -> UInt64 {
            var blocks: UInt64 = large ? 0 : 1, index = slot
            while index > 0 {
                index -= 1
                let (type, low) = entry(index)
                guard type == ClusterIndex.inner else {
                    blocks += 1
                    continue
                }
                if !large {
                    index -= low
                    if index >= 0 { blocks += 1 }
                } else if low & ClusterIndex.blockCount != 0 {
                    index -= 1
                    blocks += UInt64(low & ~ClusterIndex.blockCount)
                } else {
                    guard low > 1 else { throw AndroidFileSystemError.damaged("clusters") }
                    index -= low - 2
                }
            }
            return blocks
        }
    }

    private func pack(_ number: UInt64) throws -> (Pack, Int) {
        guard number < count else { throw AndroidFileSystemError.damaged("clusters") }
        var at = table, index = number, width: UInt64 = 4
        if index >= first {
            at += first * 4
            index -= first
            if index < packed {
                width = 2
            } else {
                at += packed * 2
                index -= packed
            }
        }
        at += index * width
        let slots: UInt64 = width == 4 ? 2 : 16, length = slots * width
        guard width == 4 || bits <= 12 else { throw AndroidFileSystemError.compressed }
        // A pack lies at a multiple of its length.
        let start = at / length * length
        return (Pack(bytes: try reader.whole(at: start, count: Int(length)), slots: Int(slots), lowBits: max(Int(bits), 12)), Int((at - start) / width))
    }
}

/// One block of LZ4 data (lz4.org, "LZ4 Block Format"), its first `count` bytes.
enum LZ4 {
    static func block(_ source: [UInt8], count: Int) throws -> [UInt8] {
        let damaged = AndroidFileSystemError.damaged("compressed data")
        var result: [UInt8] = []
        result.reserveCapacity(count)
        var at = 0
        func byte() throws -> Int {
            guard at < source.count else { throw damaged }
            defer { at += 1 }
            return Int(source[at])
        }
        /// 15 goes on in the next bytes, as long as they are 255.
        func length(_ nibble: Int) throws -> Int {
            var total = nibble
            guard nibble == 15 else { return total }
            while true {
                let more = try byte()
                total += more
                if more != 255 { return total }
            }
        }
        while result.count < count {
            let token = try byte()
            let literals = min(try length(token >> 4), count - result.count)
            guard at + literals <= source.count else { throw damaged }
            result += source[at..<at + literals]
            at += literals
            guard result.count < count else { break }
            let distance = try byte() | byte() << 8
            guard distance > 0, distance <= result.count else { throw damaged }
            let copied = min(try length(token & 15) + 4, count - result.count)
            let from = result.count - distance
            for index in 0..<copied { result.append(result[from + index]) }
        }
        return result
    }
}
