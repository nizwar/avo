import AvoKit
import Compression
import CryptoKit
import Foundation
import zlib

/// A file with a system image in it, as people download Generic System
/// Images: the image itself, a zip that holds it, or it alone packed by gzip
/// or xz. What it is packed with is told by its first bytes, not its name.
enum SystemImageFile: Equatable, Sendable {
    case plain(URL)
    /// The entry of the zip.
    case zip(URL, entry: String)
    case gzip(URL)
    case xz(URL)

    var url: URL {
        switch self {
        case .plain(let url), .zip(let url, _), .gzip(let url), .xz(let url): url
        }
    }

    var isPacked: Bool { if case .plain = self { false } else { true } }

    /// What `url` is; throws, with the reason, for anything else.
    static func recognize(_ url: URL) throws -> SystemImageFile {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = [UInt8](try handle.read(upToCount: 2048) ?? Data())
        if head.starts(with: [0x1F, 0x8B]) { return .gzip(url) }
        if head.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz(url) }
        if head.starts(with: Array("PK".utf8)) { return .zip(url, entry: try entry(of: url)) }
        if isSystemImage(head) { return .plain(url) }
        let packed: [[UInt8]] = [[0x37, 0x7A, 0xBC, 0xAF], Array("Rar!".utf8), Array("BZh".utf8), [0x28, 0xB5, 0x2F, 0xFD]]
        if packed.contains(where: { head.starts(with: $0) }) || (head.count >= 262 && head[257..<262].elementsEqual("ustar".utf8)) {
            throw AndroidImageError.notAnImage(String(localized: "Avo opens .img files, and .zip, .gz and .xz archives. Unpack this archive first, then choose the .img file in it.", bundle: .avoKit))
        }
        throw AndroidImageError.notAnImage(String(localized: "\(url.lastPathComponent) is not an Android system image.", bundle: .avoKit))
    }

    /// ext4, EROFS or a sparse image, by its first 2048 bytes.
    static func isSystemImage(_ head: [UInt8]) -> Bool {
        guard head.count >= 1088 else { return false }
        return head.u32(0) == 0xED26_FF3A || head.u16(1024 + 56) == 0xEF53 || head.u32(1024) == 0xE0F5_E1E2
    }

    private static func entry(of zip: URL) throws -> String {
        let archive: ZipArchive
        do {
            archive = try ZipArchive(url: zip)
        } catch {
            throw AndroidImageError.notAnImage(String(localized: "The zip is damaged, or it isn’t an Android image zip.", bundle: .avoKit))
        }
        let images = archive.entries.filter { $0.path.lowercased().hasSuffix(".img") }
        let system = images.first { $0.path.split(separator: "/").last == "system.img" }
        // One big image under another name; vbmeta.img and the like are small.
        let large = images.filter { $0.uncompressedSize > 256 << 20 }
        guard let found = system ?? (large.count == 1 ? large[0] : nil) else {
            throw AndroidImageError.notAnImage(String(localized: "There’s no Android image in this zip. Avo looks for a Cuttlefish image, or a Generic System Image (system.img).", bundle: .avoKit))
        }
        return found.path
    }

    /// `build.prop` beside the image in a zip, as Google packs its images:
    /// says which Android it is before anything is unpacked.
    var propertiesBeside: String? {
        guard case .zip(let url, let entry) = self else { return nil }
        let folder = entry.split(separator: "/").dropLast().map { $0 + "/" }.joined()
        return (try? ZipArchive(url: url).data(at: folder + "build.prop", limit: 1 << 20)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The size the image will have, from its first bytes (an estimate for
    /// the space it needs: nothing is taken on trust from it).
    func unpackedSize() throws -> UInt64 {
        switch self {
        case .plain(let url):
            return try AndroidDiskImage(url: url).size
        case .zip(let url, let entry):
            return try ZipArchive(url: url).entry(entry)?.uncompressedSize ?? 0
        case .gzip, .xz:
            var head: [UInt8] = []
            struct Enough: Error {}
            do {
                try unpack { chunk in
                    head += chunk
                    if head.count >= 2048 { throw Enough() }
                }
            } catch is Enough {}
            guard Self.isSystemImage(head) else {
                throw AndroidImageError.notAnImage(String(localized: "There’s no Android system image in \(url.lastPathComponent).", bundle: .avoKit))
            }
            if head.u32(0) == 0xED26_FF3A { return UInt64(head.u32(12)) * UInt64(head.u32(16)) }
            if head.u16(1024 + 56) == 0xEF53 { return UInt64(head.u32(1024 + 4)) << UInt64(10 + min(head.u32(1024 + 24), 6)) }
            return UInt64(head.u32(1024 + 36)) << UInt64(min(head[1024 + 12], 16))
        }
    }

    /// Unpacks the image, a piece at a time. Throws `.notAnImage` for a
    /// damaged archive or one cut short (its checksum is checked).
    func unpack(_ body: (Data) throws -> Void) throws {
        let piece = 1 << 20
        switch self {
        case .plain(let url):
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: piece), !chunk.isEmpty { try body(chunk) }
        case .zip(let url, let entry):
            let archive = try ZipArchive(url: url)
            guard let found = archive.entry(entry) else { throw Self.damaged(url) }
            do {
                try archive.stream(found, chunkSize: piece, body)
            } catch is PackageError {
                throw Self.damaged(url)
            } catch is FilterError {
                throw Self.damaged(url)
            }
        case .gzip(let url):
            try gunzip(url, body)
        case .xz(let url):
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            // Apple's LZMA filter reads the xz format and checks its checksums.
            var pending: [Data] = []
            do {
                let filter = try OutputFilter(.decompress, using: .lzma, bufferCapacity: piece) { chunk in
                    // Copied: the filter uses its buffer again within one write.
                    if let chunk { pending.append(chunk.withUnsafeBytes { Data($0) }) }
                }
                while let chunk = try handle.read(upToCount: piece), !chunk.isEmpty {
                    try filter.write(chunk)
                    for data in pending { try body(data) }
                    pending.removeAll(keepingCapacity: true)
                }
                try filter.finalize()
                for data in pending { try body(data) }
            } catch is FilterError {
                throw Self.damaged(url)
            }
        }
    }

    private func gunzip(_ url: URL, _ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var stream = z_stream()
        // 16: gzip only, with its header and checksum.
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Self.damaged(url) }
        defer { inflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: 1 << 20)
        var ended = false, padding = false
        while !padding, let input = try handle.read(upToCount: 1 << 20), !input.isEmpty {
            var bytes = [UInt8](input)
            try bytes.withUnsafeMutableBufferPointer { source in
                stream.next_in = source.baseAddress
                stream.avail_in = UInt32(source.count)
                repeat {
                    // Archives put one after another are one file (RFC 1952);
                    // anything else after the end is padding.
                    if ended {
                        guard stream.next_in.pointee == 0x1F, inflateReset(&stream) == Z_OK else {
                            padding = true
                            return
                        }
                        ended = false
                    }
                    let (status, produced) = output.withUnsafeMutableBufferPointer { target in
                        stream.next_out = target.baseAddress
                        stream.avail_out = UInt32(target.count)
                        let status = inflate(&stream, Z_NO_FLUSH)
                        return (status, target.count - Int(stream.avail_out))
                    }
                    if produced > 0 { try body(Data(output[..<produced])) }
                    switch status {
                    case Z_STREAM_END: ended = true
                    // Z_BUF_ERROR: nothing more to do until the next input.
                    case Z_OK, Z_BUF_ERROR: break
                    default: throw Self.damaged(url)
                    }
                    // A full buffer may have left something behind.
                } while stream.avail_in > 0 || (stream.avail_out == 0 && !ended)
            }
        }
        guard ended else { throw Self.damaged(url) }
    }

    private static func damaged(_ url: URL) -> AndroidImageError {
        .notAnImage(String(localized: "\(url.lastPathComponent) is damaged or incomplete. Download it again.", bundle: .avoKit))
    }

    /// Unpacks the image to `file`, leaving out what is zero (a sparse file),
    /// and returns its SHA-256.
    func unpack(to file: URL, progress: (UInt64) throws -> Void) throws -> SHA256.Digest {
        let target = open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard target >= 0 else { throw AndroidImageError.io(String(cString: strerror(errno))) }
        defer { close(target) }
        var hasher = SHA256()
        var size: UInt64 = 0
        try unpack { chunk in
            hasher.update(data: chunk)
            try chunk.withUnsafeBytes { try AndroidDiskImage.writeWithoutZeros($0, to: target, at: size) }
            size += UInt64(chunk.count)
            try progress(size)
        }
        guard ftruncate(target, off_t(size)) == 0 else { throw AndroidImageError.io(String(cString: strerror(errno))) }
        return hasher.finalize()
    }
}
