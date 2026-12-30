import Foundation

/// Adds files to a small EROFS partition image, such as Cuttlefish's odm.
///
/// Everything in the image stays where it is, compressed files included. The
/// new files, and new lists of the folders that get one, go after its last
/// block; the folders' inodes point there. EROFS numbers an inode by where it
/// is, so nothing else has to change but the superblock (kernel.org:
/// Documentation/filesystems/erofs).
enum EROFSAdditions {
    struct File {
        /// `/overlay/AvoDisplays.apk`, from the root of the partition.
        var path: String
        var contents: Data
        /// Its SELinux label, which its new folders get too: `u:object_r:vendor_configs_file:s0`.
        var label: String
    }

    /// A partition larger than this is not one to rebuild in memory.
    private static let largest: UInt64 = 64 << 20

    /// `image` with `files` in it. Throws when one of them is there already.
    static func adding(_ files: [File], to image: AndroidDiskImage) throws -> Data {
        let superblock = try image.read(at: 1024, count: 1024)
        guard superblock.u32(0) == 0xE0F5_E1E2 else { throw AndroidFileSystemError.damaged("no EROFS") }
        // Features that say what the image holds, none that move inodes or blocks (48-bit, several devices).
        guard superblock.u32(80) & ~0x77 == 0 else { throw AndroidFileSystemError.damaged("unknown EROFS features") }
        let reader = try EROFSReader(image, superblock)
        let block = Int(reader.blockSize), used = UInt64(superblock.u32(36)) * reader.blockSize
        guard used <= min(image.size, largest), block >= 4096 else { throw AndroidFileSystemError.damaged("size") }

        // The folders on the way to each file, as they will be.
        var folders: [Folder] = [try existing(reader.root, reader)]
        var additions: [(folder: Int, name: String, file: File)] = []
        for file in files {
            var folder = 0
            let parts = file.path.split(separator: "/").map(String.init)
            guard let name = parts.last else { throw AndroidFileSystemError.damaged("no name") }
            for part in parts.dropLast() {
                if let next = folders[folder].opened[part] {
                    folder = next
                    continue
                }
                if let entry = folders[folder].entries[part] {
                    guard entry.type == Entry.folder else { throw AndroidFileSystemError.damaged("\(part) is no folder") }
                    folders.append(try existing(entry.number, reader))
                } else {
                    folders.append(Folder(node: nil, label: file.label, parent: folder, name: part))
                }
                folders[folder].opened[part] = folders.count - 1
                folder = folders.count - 1
            }
            guard folders[folder].entries[name] == nil, !additions.contains(where: { $0.folder == folder && $0.name == name }) else {
                throw AndroidFileSystemError.damaged("\(file.path) is there already")
            }
            additions.append((folder, name, file))
        }

        // The new inodes: one after the other, at multiples of 32 bytes.
        var end = Int(used)
        func place(_ label: String) -> (at: Int, number: UInt64) {
            defer { end += (32 + attributes(label).count + 31) / 32 * 32 }
            return (end, (UInt64(end) - reader.metadata) / 32)
        }
        var inodes: [(at: Int, number: UInt64)] = []
        for (index, folder) in folders.enumerated() where folder.node == nil {
            let place = place(folder.label)
            folders[index].at = place.at
            folders[index].entries = [".": Entry(number: place.number, type: Entry.folder), "..": Entry(number: folders[folder.parent].number, type: Entry.folder)]
            folders[index].number = place.number
            folders[folder.parent].entries[folder.name] = Entry(number: place.number, type: Entry.folder)
            folders[folder.parent].newFolders += 1
        }
        for addition in additions {
            let place = place(addition.file.label)
            inodes.append(place)
            folders[addition.folder].entries[addition.name] = Entry(number: place.number, type: Entry.file)
        }

        var data = Data(try image.read(at: 0, count: Int(used)))
        func pad(to length: Int) { data.append(Data(count: length - data.count)) }
        func write(_ bytes: Data, at offset: Int) { data.replaceSubrange(offset..<offset + bytes.count, with: bytes) }
        func roundUp(_ value: Int) -> Int { (value + block - 1) / block * block }
        pad(to: roundUp(end))
        /// Appends `contents` in blocks of its own and says which.
        func append(_ contents: Data) -> UInt32 {
            let first = UInt32(data.count / block)
            data.append(contents)
            pad(to: roundUp(data.count))
            return first
        }
        var count = superblock.u64(16)
        func inode(mode: UInt16, links: Int, size: Int, first: UInt32, label: String) -> Data {
            count += 1
            let extra = attributes(label)
            return le(UInt16(0)) + le(UInt16((extra.count - 12) / 4 + 1)) + le(mode) + le(UInt16(links)) + le(UInt32(size)) + Data(count: 4)
                + le(first) + le(UInt32(truncatingIfNeeded: count)) + Data(count: 8) + extra
        }
        for folder in folders where folder.isChanged || folder.node == nil {
            let list = list(folder.entries, block: block)
            let first = append(list)
            guard let node = folder.node else {
                write(inode(mode: 0x41ED, links: 2 + folder.newFolders, size: list.count, first: first, label: folder.label), at: folder.at)
                continue
            }
            // The folder's own inode: its list is in whole blocks now, over there.
            let at = Int(try reader.offset(of: node.number)), extended = node.raw.u16(0) & 1 != 0
            write(le(node.raw.u16(0) & ~0xE), at: at)
            write(extended ? le(UInt64(list.count)) : le(UInt32(list.count)), at: at + 8)
            write(le(first), at: at + 16)
            if extended {
                write(le(node.raw.u32(44) + UInt32(folder.newFolders)), at: at + 44)
            } else {
                write(le(node.raw.u16(6) + UInt16(folder.newFolders)), at: at + 6)
            }
        }
        for (addition, place) in zip(additions, inodes) {
            let contents = addition.file.contents
            let first = append(contents)
            write(inode(mode: 0x81A4, links: 1, size: contents.count, first: first, label: addition.file.label), at: place.at)
        }

        write(le(count), at: 1024 + 16)
        write(le(UInt32(data.count / block)), at: 1024 + 36)
        if superblock.u32(8) & 1 != 0 {
            // CRC-32C of the first block from the superblock on, itself as zero, and not inverted at the end.
            write(le(UInt32(0)), at: 1024 + 4)
            write(le(crc32c(data[1024..<block])), at: 1024 + 4)
        }
        return data
    }

    private struct Entry {
        static let file: UInt8 = 1, folder: UInt8 = 2
        var number: UInt64
        var type: UInt8
    }

    private struct Folder {
        /// Nil: a new one.
        var node: PartitionNode?
        var number: UInt64 = 0
        var entries: [String: Entry] = [:]
        /// The folders in it that are in the list too, by name.
        var opened: [String: Int] = [:]
        var label = ""
        var parent = 0
        var name = ""
        var newFolders = 0
        /// Where a new one's inode goes.
        var at = 0
        /// Entries the image has (an existing folder).
        var before = 0
        var isChanged: Bool { entries.count != before }
    }

    private static func existing(_ number: UInt64, _ reader: EROFSReader) throws -> Folder {
        let node = try reader.node(number)
        var folder = Folder(node: node, number: number)
        for (name, number) in try reader.children(of: node) {
            folder.entries[name] = Entry(number: number, type: type(try reader.node(number)))
        }
        folder.before = folder.entries.count
        return folder
    }

    /// The type a folder's list has for a node (`EROFS_FT_`).
    private static func type(_ node: PartitionNode) -> UInt8 {
        switch node.raw.u16(4) & 0xF000 {
        case 0x8000: 1
        case 0x4000: 2
        case 0x2000: 3
        case 0x6000: 4
        case 0x1000: 5
        case 0xC000: 6
        case 0xA000: 7
        default: 0
        }
    }

    /// A folder's list: in the order of the names' bytes, each block with its
    /// entries and then their names.
    private static func list(_ entries: [String: Entry], block: Int) -> Data {
        let sorted = entries.map { (name: Data($0.key.utf8), entry: $0.value) }.sorted { $0.name.lexicographicallyPrecedes($1.name) }
        var list = Data(), index = 0
        while index < sorted.count {
            var count = 0, length = 0
            while index + count < sorted.count, length + 12 + sorted[index + count].name.count <= block {
                length += 12 + sorted[index + count].name.count
                count += 1
            }
            list.append(Data(count: (block - list.count % block) % block))
            var names = Data()
            for (name, entry) in sorted[index..<index + count] {
                list += le(entry.number) + le(UInt16(count * 12 + names.count)) + Data([entry.type, 0])
                names += name
            }
            list += names
            index += count
        }
        return list
    }

    /// The SELinux label as the attributes that follow an inode.
    private static func attributes(_ label: String) -> Data {
        let name = Data("selinux".utf8), value = Data(label.utf8) + Data([0])
        // A header without shared attributes; 6 is "security.".
        var data = Data(count: 12) + Data([UInt8(name.count), 6]) + le(UInt16(value.count)) + name + value
        data.append(Data(count: (4 - data.count % 4) % 4))
        return data
    }

    private static func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

    static func crc32c(_ bytes: Data) -> UInt32 {
        bytes.reduce(~0) { crc, byte in
            var crc = crc ^ UInt32(byte)
            for _ in 0..<8 { crc = crc >> 1 ^ (crc & 1 == 0 ? 0 : 0x82F6_3B78) }
            return crc
        }
    }
}
