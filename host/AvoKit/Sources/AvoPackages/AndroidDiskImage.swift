import Foundation

/// An Android image file read at any offset, whether it is raw or sparse
/// (libsparse: raw, fill and "don't care" chunks), as builds ship super.img
/// and Generic System Images. Reading never unpacks the file on disk.
final class AndroidDiskImage: @unchecked Sendable {
    /// What a stretch of the image comes from.
    private enum Backing {
        /// Bytes of the file, from this offset on.
        case file(UInt64)
        /// The same four bytes over and over.
        case fill([UInt8])
        /// Reads as zeros.
        case hole
    }

    private struct Stretch {
        var start: UInt64
        var length: UInt64
        var backing: Backing
    }

    /// The size of the image (not of a sparse file).
    let size: UInt64
    let isSparse: Bool
    private let descriptor: Int32
    private let stretches: [Stretch]
    private let name: String

    /// How much is read at once, and how large a run of zeros has to be for
    /// a copy to leave it out (a hole in the new file).
    private static let buffer = 1 << 20
    private static let grain = 64 << 10

    private static let sparseMagic: UInt32 = 0xED26_FF3A

    init(url: URL) throws {
        let name = url.lastPathComponent
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw AndroidImageError.io("\(name): \(String(cString: strerror(errno)))") }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                throw AndroidImageError.io("\(name): not a file")
            }
            let fileSize = UInt64(info.st_size)
            let head = try Self.readFile(descriptor, at: 0, count: Int(min(fileSize, 28)), name: name)
            if head.count == 28, head.u32(0) == Self.sparseMagic {
                (stretches, size) = try Self.sparseStretches(descriptor, header: head, fileSize: fileSize, name: name)
                isSparse = true
            } else {
                stretches = fileSize == 0 ? [] : [Stretch(start: 0, length: fileSize, backing: .file(0))]
                size = fileSize
                isSparse = false
            }
        } catch {
            close(descriptor)
            throw error
        }
        self.descriptor = descriptor
        self.name = name
    }

    deinit { close(descriptor) }

    private init(descriptor: Int32, stretches: [Stretch], size: UInt64, name: String) {
        self.descriptor = descriptor
        self.stretches = stretches
        self.size = size
        self.name = name
        isSparse = false
    }

    /// The part of this image at `ranges`, one after the other, as an image
    /// of its own: a partition of a super image. Nil: zeros.
    func part(_ ranges: [(range: Range<UInt64>?, length: UInt64)], name: String) throws -> AndroidDiskImage {
        var pieces: [Stretch] = []
        var end: UInt64 = 0
        for (range, length) in ranges {
            if let range {
                try forEach(range) { stretch, at in
                    pieces.append(Stretch(start: end + at, length: stretch.length, backing: stretch.backing))
                }
            } else if length > 0 {
                pieces.append(Stretch(start: end, length: length, backing: .hole))
            }
            end += length
        }
        let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw AndroidImageError.io("\(name): \(String(cString: strerror(errno)))") }
        return AndroidDiskImage(descriptor: copy, stretches: pieces, size: end, name: name)
    }

    /// The chunks of a sparse image (sparse_format.h), checked against the
    /// file: a file cut short is refused here, not found out halfway a copy.
    private static func sparseStretches(_ descriptor: Int32, header: [UInt8], fileSize: UInt64, name: String) throws -> ([Stretch], UInt64) {
        func damaged(_ what: String) -> AndroidImageError { .notAnImage("\(name): damaged sparse image (\(what))") }
        let headerSize = UInt64(header.u16(8)), chunkHeaderSize = UInt64(header.u16(10))
        let blockSize = UInt64(header.u32(12)), blocks = UInt64(header.u32(16)), chunks = header.u32(20)
        guard header.u16(4) == 1, headerSize >= 28, chunkHeaderSize >= 12, blockSize > 0, blockSize % 4 == 0 else {
            throw damaged("header")
        }
        var stretches: [Stretch] = []
        var position = headerSize
        var block: UInt64 = 0
        for _ in 0..<chunks {
            let chunk = try readFile(descriptor, at: position, count: 12, name: name)
            guard chunk.count == 12 else { throw damaged("it ends early") }
            let count = UInt64(chunk.u32(4)), total = UInt64(chunk.u32(8))
            guard total >= chunkHeaderSize, total <= fileSize - position else { throw damaged("it ends early") }
            let data = position + chunkHeaderSize, dataSize = total - chunkHeaderSize
            let start = block * blockSize, length = count * blockSize
            switch chunk.u16(0) {
            case 0xCAC1:
                guard dataSize == length else { throw damaged("raw chunk") }
                if length > 0 { stretches.append(Stretch(start: start, length: length, backing: .file(data))) }
            case 0xCAC2:
                let pattern = try readFile(descriptor, at: data, count: 4, name: name)
                guard dataSize == 4, pattern.count == 4 else { throw damaged("fill chunk") }
                let backing = pattern.allSatisfy { $0 == 0 } ? Backing.hole : .fill(pattern)
                if length > 0 { stretches.append(Stretch(start: start, length: length, backing: backing)) }
            case 0xCAC3:
                if length > 0 { stretches.append(Stretch(start: start, length: length, backing: .hole)) }
            case 0xCAC4:
                guard count == 0 else { throw damaged("checksum chunk") }
            default:
                throw damaged("unknown chunk")
            }
            block += count
            guard block <= blocks else { throw damaged("more blocks than it says") }
            position += total
        }
        guard block == blocks else { throw damaged("fewer blocks than it says") }
        return (stretches, blocks * blockSize)
    }

    private static func readFile(_ descriptor: Int32, at offset: UInt64, count: Int, name: String) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let done = try bytes.withUnsafeMutableBytes { try readFile(descriptor, at: offset, into: $0, name: name) }
        return Array(bytes[..<done])
    }

    /// Fills `buffer` from the file; fewer bytes than asked only at its end.
    private static func readFile(_ descriptor: Int32, at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer, name: String) throws -> Int {
        var done = 0
        while done < buffer.count {
            let n = pread(descriptor, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw AndroidImageError.io("\(name): \(String(cString: strerror(errno)))")
            }
            if n == 0 { break }
            done += n
        }
        return done
    }

    /// `count` bytes at `offset`; throws when the image ends before them.
    func read(at offset: UInt64, count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { buffer in
            try forEach(offset..<(offset + UInt64(count))) { stretch, at in
                let target = UnsafeMutableRawBufferPointer(rebasing: buffer[Int(at)..<Int(at + stretch.length)])
                try fill(target, from: stretch)
            }
        }
        return bytes
    }

    /// Copies `range` of the image to `target` at `offset`. Long runs of
    /// zeros are left out: `target` has to read as zeros there (a new file).
    /// `progress` gets the bytes done since its last call.
    func copy(_ range: Range<UInt64>, to target: Int32, at offset: UInt64, progress: (UInt64) throws -> Void = { _ in }) throws {
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.buffer, alignment: 16)
        defer { memory.deallocate() }
        try forEach(range) { stretch, at in
            if case .hole = stretch.backing { return try progress(stretch.length) }
            var done: UInt64 = 0
            while done < stretch.length {
                let n = min(stretch.length - done, UInt64(Self.buffer))
                var piece = stretch
                piece.length = n
                if case .file(let from) = stretch.backing { piece.backing = .file(from + done) }
                let bytes = UnsafeMutableRawBufferPointer(rebasing: memory[0..<Int(n)])
                try fill(bytes, from: piece)
                try Self.writeWithoutZeros(UnsafeRawBufferPointer(bytes), to: target, at: offset + at + done)
                done += n
                try progress(n)
            }
        }
    }

    /// Calls `body` with each stretch of `range`, cut to it, and where in
    /// `range` it goes. Its pieces cover `range` completely.
    private func forEach(_ range: Range<UInt64>, _ body: (Stretch, UInt64) throws -> Void) throws {
        guard range.upperBound <= size else { throw AndroidImageError.notAnImage("\(name): ends early") }
        // The first stretch that ends after the start of the range.
        var low = 0, high = stretches.count
        while low < high {
            let middle = (low + high) / 2
            if stretches[middle].start + stretches[middle].length <= range.lowerBound { low = middle + 1 } else { high = middle }
        }
        for stretch in stretches[low...] {
            guard stretch.start < range.upperBound else { break }
            let start = max(stretch.start, range.lowerBound), end = min(stretch.start + stretch.length, range.upperBound)
            var piece = Stretch(start: start, length: end - start, backing: stretch.backing)
            if case .file(let from) = stretch.backing { piece.backing = .file(from + (start - stretch.start)) }
            // Pieces start at a multiple of 4 of a fill's pattern (partitions
            // and reads of tables are aligned); others would need it rotated.
            if case .fill(let pattern) = stretch.backing {
                let shift = Int((start - stretch.start) % 4)
                piece.backing = .fill(Array(pattern[shift...] + pattern[..<shift]))
            }
            try body(piece, start - range.lowerBound)
        }
    }

    private func fill(_ buffer: UnsafeMutableRawBufferPointer, from stretch: Stretch) throws {
        switch stretch.backing {
        case .hole:
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
        case .fill(let pattern):
            for index in 0..<buffer.count { buffer[index] = pattern[index % 4] }
        case .file(let offset):
            guard try Self.readFile(descriptor, at: offset, into: buffer, name: name) == buffer.count else {
                throw AndroidImageError.notAnImage("\(name): ends early")
            }
        }
    }

    static func writeWithoutZeros(_ bytes: UnsafeRawBufferPointer, to target: Int32, at offset: UInt64) throws {
        var start: Int?
        var index = 0
        while index < bytes.count {
            let end = min(index + grain, bytes.count)
            if isZero(UnsafeRawBufferPointer(rebasing: bytes[index..<end])) {
                if let from = start { try write(UnsafeRawBufferPointer(rebasing: bytes[from..<index]), to: target, at: offset + UInt64(from)) }
                start = nil
            } else if start == nil {
                start = index
            }
            index = end
        }
        if let from = start { try write(UnsafeRawBufferPointer(rebasing: bytes[from...]), to: target, at: offset + UInt64(from)) }
    }

    private static func isZero(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let first = bytes.baseAddress, bytes.count > 0 else { return true }
        return bytes[0] == 0 && memcmp(first, first + 1, bytes.count - 1) == 0
    }

    static func write(_ bytes: UnsafeRawBufferPointer, to target: Int32, at offset: UInt64) throws {
        var done = 0
        while done < bytes.count {
            let n = pwrite(target, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw AndroidImageError.io(String(cString: strerror(errno)))
            }
            done += n
        }
    }
}

/// Little-endian fields of a table read from an image.
extension [UInt8] {
    func u16(_ offset: Int) -> UInt16 { UInt16(self[offset]) | UInt16(self[offset + 1]) << 8 }
    func u32(_ offset: Int) -> UInt32 { UInt32(u16(offset)) | UInt32(u16(offset + 2)) << 16 }
    func u64(_ offset: Int) -> UInt64 { UInt64(u32(offset)) | UInt64(u32(offset + 4)) << 32 }
    /// A NUL-padded name of `length` bytes.
    func text(_ offset: Int, _ length: Int) -> String {
        String(decoding: self[offset..<offset + length].prefix { $0 != 0 }, as: UTF8.self)
    }
}
