import Compression
import Foundation

private func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

/// A tiny system partition with real file system structures, put together
/// here from the kernel's documentation of ext4 and EROFS.
struct SyntheticSystem {
    enum Machine: UInt16 { case arm64 = 0xB7, arm32 = 0x28, x86 = 0x3E }

    var version = "17"
    var sdk = 37
    var build = "16176746"
    var variant = "user"
    var machine: Machine? = .arm64
    var skipsPartitions = true
    /// More lines of build.prop.
    var properties: [String] = []
    /// The product's build.prop.
    var product: String?
    /// Makes images of one build differ.
    var filler = Data()

    var buildProperties: String {
        """
        # begin common build properties
        ro.system.build.fingerprint=Android/generic_system/generic:\(version)/CP3A.260905.010/\(build):\(variant)/release-keys
        ro.system.build.id=CP3A.260905.010
        ro.system.build.type=\(variant)
        ro.system.build.version.incremental=\(build)
        ro.system.build.version.release=\(version)
        ro.system.build.version.release_or_codename=\(version)
        ro.system.build.version.sdk=\(sdk)
        ro.system.build.version.sdk_full=\(sdk).1
        ro.build.version.security_patch=2026-09-05
        \(properties.joined(separator: "\n"))
        """
    }

    var files: [String: Data] {
        var files = ["system/build.prop": Data(buildProperties.utf8), "system/etc/filler": filler]
        if let machine {
            files["system/bin/init"] = Data([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1]) + Data(count: 9) + le(UInt16(3)) + le(machine.rawValue) + Data(count: 100)
        }
        if let product { files["system/product/etc/build.prop"] = Data(product.utf8) }
        if skipsPartitions {
            files["system/system_ext/etc/init/config/skip_mount.cfg"] = Data("# Skip.\n/oem\n/product\n/system_ext\n/product/*\n".utf8)
        }
        return files
    }

    /// Every folder and file with its number, parents first.
    private static func tree(_ files: [String: Data]) -> [(path: String, contents: Data?)] {
        var folders = Set([""])
        for path in files.keys {
            let parts = path.split(separator: "/")
            for count in 1..<parts.count { folders.insert(parts[..<count].joined(separator: "/")) }
        }
        return folders.sorted().map { ($0, nil) } + files.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    private static func children(of folder: String, in tree: [(path: String, contents: Data?)]) -> [(name: String, index: Int)] {
        tree.enumerated().compactMap { index, item in
            let parts = item.path.split(separator: "/")
            guard !parts.isEmpty, parts.dropLast().joined(separator: "/") == folder else { return nil }
            return (String(parts.last!), index)
        }
    }

    /// One block group, 4 KiB blocks, a block (or more) for each file.
    func ext4() -> Data {
        let block = 4096, inodeSize = 256, tree = Self.tree(files)
        // The root is inode 2, the others follow the reserved ones.
        func inode(_ index: Int) -> Int { index == 0 ? 2 : 10 + index }
        let inodeBlocks = ((11 + tree.count) * inodeSize + block - 1) / block
        var inodes = Data(count: inodeBlocks * block), data = Data()
        for (index, item) in tree.enumerated() {
            var contents = item.contents ?? Data()
            if item.contents == nil {
                var entries = [(".", index), ("..", 0)] + Self.children(of: item.path, in: tree).map { ($0.name, $0.index) }
                let last = entries.removeLast()
                for (name, child) in entries {
                    contents += le(UInt32(inode(child))) + le(UInt16((8 + name.utf8.count + 3) / 4 * 4)) + Data([UInt8(name.utf8.count), 0]) + Data(name.utf8)
                    contents += Data(count: (4 - contents.count % 4) % 4)
                }
                contents += le(UInt32(inode(last.1))) + le(UInt16(block - contents.count)) + Data([UInt8(last.0.utf8.count), 0]) + Data(last.0.utf8)
                contents += Data(count: block - contents.count)
            }
            let blocks = (contents.count + block - 1) / block
            var node = le(UInt16(item.contents == nil ? 0x41ED : 0x81A4)) + Data(count: 2) + le(UInt32(contents.count)) + Data(count: 24)
            node += le(UInt32(0x80000)) + Data(count: 4)
            node += le(UInt16(0xF30A)) + le(UInt16(blocks == 0 ? 0 : 1)) + le(UInt16(4)) + le(UInt16(0)) + le(UInt32(0))
            node += le(UInt32(0)) + le(UInt16(blocks)) + le(UInt16(0)) + le(UInt32(2 + inodeBlocks + data.count / block))
            let at = (inode(index) - 1) * inodeSize
            inodes.replaceSubrange(at..<at + node.count, with: node)
            data += contents + Data(count: blocks * block - contents.count)
        }
        let blocks = 2 + inodeBlocks + data.count / block
        var superblock = le(UInt32(inodeBlocks * block / inodeSize)) + le(UInt32(blocks)) + Data(count: 12) + le(UInt32(0)) + le(UInt32(2))
        superblock += Data(count: 12) + le(UInt32(inodeBlocks * block / inodeSize)) + Data(count: 12)
        superblock += le(UInt16(0xEF53)) + Data(count: 18) + le(UInt32(1)) + Data(count: 8) + le(UInt16(inodeSize)) + Data(count: 6)
        superblock += le(UInt32(0x42))
        let descriptors = Data(count: 8) + le(UInt32(2)) + Data(count: 20)
        return Data(count: 1024) + superblock + Data(count: block - 1024 - superblock.count)
            + descriptors + Data(count: block - descriptors.count) + inodes + data
    }

    /// How the files of an EROFS image are kept.
    enum Compression {
        case none
        /// LZ4, with one entry of 8 bytes a cluster, or the compact index;
        /// `padded`: at the end of the blocks, after zeros.
        case lz4(compact: Bool, padded: Bool)
        /// Another algorithm (MicroLZMA).
        case other
    }

    func erofs(_ compression: Compression = .none) -> Data { Self.erofs(files, compression) }

    /// Folders in blocks of their own, small files beside their inodes.
    static func erofs(_ files: [String: Data], _ compression: Compression = .none) -> Data {
        let block = 4096, tree = Self.tree(files)
        // A folder's or file's inode at the start of its own part of the
        // metadata; data blocks follow.
        let part = block * (1 + (files.values.map(\.count).max() ?? 0) / block / 480)
        let firstData = 1 + tree.count * part / block
        var metadata = Data(), data = Data()
        for (index, item) in tree.enumerated() {
            var contents = item.contents ?? Data()
            if item.contents == nil {
                let entries = ([(".", index), ("..", 0)] + Self.children(of: item.path, in: tree).map { ($0.name, $0.index) }).sorted { $0.0 < $1.0 }
                var names = Data()
                for (name, child) in entries {
                    contents += le(UInt64(child * part / 32)) + le(UInt16(entries.count * 12 + names.count)) + Data([0, 0])
                    names += Data(name.utf8)
                }
                contents += names
            }
            var layout: UInt16 = item.contents == nil ? 0 : 2, index = Data()
            let next = firstData + data.count / block
            if item.contents != nil {
                switch compression {
                case .none: break
                case .other: (layout, index) = (3, Data(count: 6) + Data([1, 0]))
                case .lz4(let compact, let padded):
                    let packed = Clusters(contents, first: next, padded: padded)
                    (layout, index) = compact ? (3, packed.compactIndex(at: metadata.count + block + 32)) : (1, packed.fullIndex)
                    data += packed.data
                }
            }
            let whole = layout == 2 ? contents.count / block * block : (contents.count + block - 1) / block * block
            var node = le(layout << 1) + le(UInt16(0)) + le(UInt16(item.contents == nil ? 0x41ED : 0x81A4)) + le(UInt16(1))
            node += le(UInt32(contents.count)) + le(UInt32(0)) + le(UInt32(next)) + Data(count: 12)
            if layout == 2 { node += contents.dropFirst(whole) }
            if layout == 0 || layout == 2 { data += contents.prefix(whole) + Data(count: whole - contents.prefix(whole).count) }
            node += index
            metadata += node + Data(count: part - node.count)
        }
        let blocks = firstData + data.count / block
        var superblock = le(UInt32(0xE0F5_E1E2)) + Data(count: 8) + Data([12, 0]) + le(UInt16(0)) + le(UInt64(tree.count)) + Data(count: 12)
        superblock += le(UInt32(blocks)) + le(UInt32(1)) + Data(count: 36)
        if case .lz4(_, padded: true) = compression { superblock += le(UInt32(1)) }
        return Data(count: 1024) + superblock + Data(count: block - 1024 - superblock.count) + metadata + data
    }

    /// A file as mkfs.erofs compresses it: extents that begin anywhere in a
    /// cluster of 4 KiB, a block of LZ4 data each; or, when it does not get
    /// smaller, its clusters as they are.
    private struct Clusters {
        var data = Data()
        /// Type (0 plain, 1 LZ4, 2 inside an extent), where it begins, its
        /// block, and the clusters back to its beginning and on to the next.
        var clusters: [(type: Int, offset: Int, block: Int, back: Int, on: Int)] = []

        init(_ contents: Data, first: Int, padded: Bool) {
            let block = 4096, contents = Array(contents)
            var starts = Array(stride(from: 0, to: contents.count, by: 10_000)), blocks: [Data] = []
            func end(_ index: Int) -> Int { index + 1 < starts.count ? starts[index + 1] : contents.count }
            for index in starts.indices {
                let packed = Self.lz4(Array(contents[starts[index]..<end(index)]))
                guard !packed.isEmpty, packed.count <= block else { break }
                let zeros = Data(count: block - packed.count)
                blocks.append(padded ? zeros + packed : packed + zeros)
            }
            let isPacked = blocks.count == starts.count
            if !isPacked {
                starts = Array(stride(from: 0, to: contents.count, by: block))
                blocks = starts.indices.map { Data(contents[starts[$0]..<end($0)]) + Data(count: block - (end($0) - starts[$0])) }
            }
            data = blocks.reduce(Data(), +)
            for cluster in 0..<(contents.count + block - 1) / block {
                if let index = starts.firstIndex(where: { $0 / block == cluster }) {
                    clusters.append((isPacked ? 1 : 0, starts[index] % block, first + index, 0, 0))
                } else {
                    let index = starts.lastIndex { $0 / block < cluster }!
                    let next = index + 1 < starts.count ? starts[index + 1] / block : (contents.count + block - 1) / block
                    clusters.append((2, 0, 0, cluster - starts[index] / block, next - cluster))
                }
            }
        }

        private static func lz4(_ bytes: [UInt8]) -> Data {
            var target = [UInt8](repeating: 0, count: bytes.count + 1024)
            let count = compression_encode_buffer(&target, target.count, bytes, bytes.count, nil, COMPRESSION_LZ4_RAW)
            return Data(target.prefix(count))
        }

        var fullIndex: Data {
            clusters.reduce(Data(count: 16)) { index, cluster in
                index + le(UInt16(cluster.type)) + le(UInt16(cluster.offset))
                    + (cluster.type == 2 ? le(UInt16(cluster.back)) + le(UInt16(cluster.on)) : le(UInt32(cluster.block)))
            }
        }

        /// `at`: where in the image the index begins. Two clusters in 8 bytes
        /// up to a multiple of 32, then sixteen in 32, then two again.
        func compactIndex(at start: Int) -> Data {
            var index = Data(count: 4) + le(UInt16(1)) + Data(count: 2), rest = clusters[...]
            func pack(_ slots: Int, bits: Int) {
                let taken = rest.prefix(slots)
                rest = rest.dropFirst(slots)
                var bytes = [UInt8](repeating: 0, count: slots * bits / 8)
                for (slot, cluster) in taken.enumerated() {
                    // The last of a pack counts on, the others back.
                    let low = cluster.type != 2 ? cluster.offset : slot == slots - 1 ? cluster.on : cluster.back
                    let value = low | cluster.type << 12
                    for bit in 0..<14 where value >> bit & 1 != 0 { bytes[(slot * bits + bit) / 8] |= 1 << UInt8((slot * bits + bit) % 8) }
                }
                index += Data(bytes) + le(UInt32((taken.first { $0.type != 2 }?.block ?? 1) - 1))
            }
            while (start + index.count) % 32 != 0, !rest.isEmpty { pack(2, bits: 16) }
            while rest.count >= 16 { pack(16, bits: 14) }
            while !rest.isEmpty { pack(2, bits: 16) }
            return index
        }
    }

    /// `image` with the footer of a signature that names the build.
    func signed(_ image: Data) -> Data {
        func be<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let vbmeta = SyntheticImage.vbmeta([
            ("com.android.build.system.fingerprint", "Android/generic_system/generic:\(version)/CP3A.260905.010/\(build):\(variant)/release-keys"),
            ("com.android.build.system.security_patch", "2026-09-05"),
        ])
        let footer = Data("AVBf".utf8) + be(UInt32(1)) + be(UInt32(0)) + be(UInt64(image.count)) + be(UInt64(image.count)) + be(UInt64(vbmeta.count))
        return image + vbmeta + Data(count: 4096 - 64) + footer + Data(count: 64 - footer.count)
    }
}
