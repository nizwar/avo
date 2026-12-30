import Foundation

/// A Generic System Image (GSI): a system partition alone, made to run on
/// any vendor of the same or an older Android (Treble). Avo starts one on a
/// Cuttlefish image's vendor, kernel and everything else.
///
/// The result is an image folder like any other, so avo-vmm needs to know
/// nothing about it: the Cuttlefish image's files, a super.img with the
/// other system partition, and, for `Verity.off`, a vbmeta.img that says so.
/// The Cuttlefish image itself is never changed.
///
/// It must never start on the data of another image: one try with a newer
/// security patch, and the image that made the data cannot read it any more
/// (docs/gsi.md, "Data").
enum GenericSystemImage {
    /// How first-stage init is told to accept the system partition.
    enum Verity: Equatable, Sendable {
        /// `AVB_VBMETA_IMAGE_FLAGS_HASHTREE_DISABLED` in the folder's
        /// vbmeta.img, what `avbctl disable-verity` sets: init mounts every
        /// partition without dm-verity, so a system partition with or without
        /// an AVB footer is taken. `remount` needs it too, in a GSI that has it.
        case off
        /// vbmeta.img stays as it is. The fstab's `avb_keys` has init look
        /// for a vbmeta of the partition's own first, and an unlocked device
        /// (which Avo's Android is) takes one signed with any key. Without
        /// one, init checks the partition against the Cuttlefish build's
        /// hashes, and Android restarts at once ("dm-verity device corrupted").
        case ownSignature
    }

    struct System: Equatable, Sendable {
        enum FileSystem: String, Sendable { case ext4, erofs }
        var fileSystem: FileSystem
        /// The size of the image, unpacked.
        var size: UInt64
        /// It ends in an AVB footer (`avbtool add_hashtree_footer`).
        var hasSignature: Bool
    }

    /// What `url` holds. Throws for anything but a whole ext4 or EROFS
    /// image, raw or sparse.
    static func inspect(_ url: URL) throws -> System {
        let image = try AndroidDiskImage(url: url)
        let name = url.lastPathComponent
        guard image.size >= 4096, image.size % 512 == 0 else { throw AndroidImageError.notAnImage("\(name): not a system image") }
        let superblock = try image.read(at: 1024, count: 1024)
        let fileSystem: System.FileSystem, used: UInt64
        if superblock.u16(56) == 0xEF53 {
            fileSystem = .ext4
            // s_blocks_count (and its high half with the 64bit feature), s_log_block_size.
            let high = superblock.u32(96) & 0x80 != 0 ? UInt64(superblock.u32(336)) << 32 : 0
            guard superblock.u32(24) <= 6 else { throw AndroidImageError.notAnImage("\(name): damaged ext4 image") }
            used = (high | UInt64(superblock.u32(4))).multipliedReportingOverflow(by: 1024 << UInt64(superblock.u32(24))).partialValue
        } else if superblock.u32(0) == 0xE0F5_E1E2 {
            fileSystem = .erofs
            // blkszbits, blocks.
            guard (9...16).contains(superblock[12]) else { throw AndroidImageError.notAnImage("\(name): damaged EROFS image") }
            used = UInt64(superblock.u32(36)) << UInt64(superblock[12])
        } else {
            throw AndroidImageError.notAnImage("\(name): neither ext4 nor EROFS")
        }
        guard used <= image.size else { throw AndroidImageError.notAnImage("\(name): ends early") }
        let footer = try image.read(at: image.size - 64, count: 4)
        return System(fileSystem: fileSystem, size: image.size, hasSignature: footer == Array("AVBf".utf8))
    }

    /// The partitions of the Cuttlefish image that `system` has init skip,
    /// because it carries its own (`skip_mount.cfg`): they need not be in the
    /// new super image. None when it says nothing (they are mounted then).
    static func skippedPartitions(_ system: URL) throws -> Set<String> {
        let files = try AndroidFileSystem(try AndroidDiskImage(url: system))
        guard let list = try? files.contents(of: "/system/system_ext/etc/init/config/skip_mount.cfg") else { return [] }
        let lines = String(decoding: list, as: UTF8.self).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return Set(["product", "system_ext"].filter { lines.contains("/" + $0) })
    }

    /// Makes `folder` (which must not be there yet) an image folder that
    /// starts `system` on the Cuttlefish image in `base`. `emptied` names
    /// partitions to leave out of the new super image, such as "product" and
    /// "system_ext", which a GSI carries inside its system partition.
    @discardableResult
    static func makeImage(in folder: URL, base: URL, system: URL, verity: Verity = .off,
                          emptied: Set<String> = [], progress: (Double) throws -> Void = { _ in }) throws -> SuperPartitionTable {
        _ = try inspect(system)
        guard CuttlefishImageFiles.isImage(base) else { throw AndroidImageError.notAnImage("\(base.lastPathComponent): not a Cuttlefish image") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            for name in CuttlefishImageFiles.all where name != "super.img" {
                let source = base.appending(path: name)
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                // A clone on APFS: it takes no space.
                try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
            }
            if verity == .off { try AndroidImageStore.setVBMetaFlags(1, in: folder.appending(path: "vbmeta.img")) }
            var contents: [String: SuperImage.Content] = ["system": .image(system)]
            let table = try SuperPartitionTable.read(from: AndroidDiskImage(url: base.appending(path: "super.img")))
            for name in emptied where table.partition(name + "_a") != nil { contents[name] = .nothing }
            return try SuperImage.write(base.appending(path: "super.img"), to: folder.appending(path: "super.img"), replacing: contents,
                                        progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}
