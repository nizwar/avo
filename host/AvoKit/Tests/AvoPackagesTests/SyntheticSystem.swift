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

    /// Folders in blocks of their own, small files beside their inodes;
    /// `compressed`: files say they are.
    func erofs(compressed: Bool = false) -> Data {
        let block = 4096, tree = Self.tree(files)
        // Inode n at the start of metadata block n; data blocks follow.
        var metadata = Data(), data = Data()
        for (index, item) in tree.enumerated() {
            var contents = item.contents ?? Data()
            if item.contents == nil {
                let entries = ([(".", index), ("..", 0)] + Self.children(of: item.path, in: tree).map { ($0.name, $0.index) }).sorted { $0.0 < $1.0 }
                var names = Data()
                for (name, child) in entries {
                    contents += le(UInt64(child * block / 32)) + le(UInt16(entries.count * 12 + names.count)) + Data([0, 0])
                    names += Data(name.utf8)
                }
                contents += names
            }
            let layout: UInt16 = item.contents == nil ? 0 : compressed ? 3 : 2
            let whole = layout == 2 ? contents.count / block * block : (contents.count + block - 1) / block * block
            var node = le(layout << 1) + le(UInt16(0)) + le(UInt16(item.contents == nil ? 0x41ED : 0x81A4)) + le(UInt16(1))
            node += le(UInt32(contents.count)) + le(UInt32(0)) + le(UInt32(1 + tree.count + data.count / block)) + Data(count: 12)
            if layout == 2 { node += contents.dropFirst(whole) }
            data += contents.prefix(whole) + Data(count: whole - contents.prefix(whole).count)
            metadata += node + Data(count: block - node.count)
        }
        let blocks = 1 + tree.count + data.count / block
        var superblock = le(UInt32(0xE0F5_E1E2)) + Data(count: 8) + Data([12, 0]) + le(UInt16(0)) + Data(count: 20)
        superblock += le(UInt32(blocks)) + le(UInt32(1))
        return Data(count: 1024) + superblock + Data(count: block - 1024 - superblock.count) + metadata + data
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
