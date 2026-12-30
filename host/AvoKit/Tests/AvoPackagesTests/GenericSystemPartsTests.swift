import CryptoKit
import Foundation
import Testing
@testable import AvoPackages

private func image(_ data: Data) throws -> AndroidDiskImage {
    let url = try scratchFolder("parts").appending(path: "partition.img")
    try data.write(to: url)
    return try AndroidDiskImage(url: url)
}

@Suite struct EROFSCompressionTests {
    /// Text that gets small, in many extents; a small file; one that does not get smaller; nothing.
    private static let files: [String: Data] = [
        "etc/long.txt": Data((0..<9000).map { "line \($0 / 7) of a long file\n" }.joined().utf8),
        "etc/short.txt": Data("ro.build.version.release=17\n".utf8),
        "etc/random": Data((0..<30).flatMap { SHA512.hash(data: Data([UInt8($0)])) }.prefix(1900) + (0..<200).flatMap { SHA512.hash(data: Data([UInt8($0), 1])) }),
        "etc/empty": Data(),
    ]

    @Test(arguments: [true, false], [true, false]) func readsCompressedFiles(compact: Bool, padded: Bool) throws {
        let system = try AndroidFileSystem(image(SyntheticSystem.erofs(Self.files, .lz4(compact: compact, padded: padded))))
        for (path, contents) in Self.files { #expect(try system.contents(of: "/" + path) == Array(contents), "\(path)") }
    }

    @Test func saysWhatItDoesNotRead() throws {
        let system = try AndroidFileSystem(image(SyntheticSystem.erofs(Self.files, .other)))
        #expect(throws: AndroidFileSystemError.compressed) { try system.contents(of: "/etc/short.txt") }
    }

    @Test func damagedDataEndsInAnError() throws {
        #expect(try LZ4.block([0x10, 7, 1, 0], count: 5) == [7, 7, 7, 7, 7])
        // Cut short; a copy from before the beginning; a distance of zero.
        for bytes: [UInt8] in [[], [0x50, 1, 2], [0x10, 7, 1], [0x10, 7, 2, 0], [0x10, 7, 0, 0], [0xF0, 255, 255]] {
            #expect(throws: AndroidFileSystemError.self) { try LZ4.block(bytes, count: 100) }
        }
        // Whatever is wrong in an image, the reader throws or answers: no crash, no endless loop.
        let whole = SyntheticSystem.erofs(Self.files, .lz4(compact: true, padded: true))
        for seed in 0..<300 {
            var data = whole
            for index in 0..<4 { data[4096 + (seed * 7919 + index * 104_729) % (data.count - 4096)] ^= UInt8(1 + (seed + index) % 255) }
            let system = try AndroidFileSystem(image(data))
            for path in Self.files.keys { _ = try? system.contents(of: "/" + path) }
        }
    }
}

@Suite struct EROFSAdditionsTests {
    private static let label = "u:object_r:vendor_configs_file:s0"
    private static let files = ["build.prop": Data("ro.a=1\n".utf8), "etc/group": Data(), "etc/big": SyntheticSuper.pattern(3, 9000), "etc/selinux/x": Data("x".utf8)]

    private func file(_ path: String, _ contents: Data) -> EROFSAdditions.File { .init(path: path, contents: contents, label: Self.label) }

    @Test func addsFilesAndKeepsTheOthers() throws {
        let before = SyntheticSystem.erofs(Self.files)
        let new = ["/etc/a.xml": Data("<a/>".utf8), "/overlay/deep/b.apk": SyntheticSuper.pattern(8, 12_345), "/zero": Data()]
        let after = try EROFSAdditions.adding(new.map { file($0.key, $0.value) }, to: image(before))
        let system = try AndroidFileSystem(image(after))
        for (path, contents) in Self.files { #expect(try system.contents(of: "/" + path) == Array(contents), "\(path)") }
        for (path, contents) in new { #expect(try system.contents(of: path) == Array(contents), "\(path)") }
        #expect(try !system.exists("/overlay/b.apk"))
        // Whole blocks, and the superblock knows them and the five new inodes.
        #expect(after.count % 4096 == 0)
        #expect(Array(after).u32(1024 + 36) == UInt32(after.count / 4096))
        #expect(Array(after).u64(1024 + 16) == Array(before).u64(1024 + 16) + 5)
        // What was there is where it was: only the superblock and the two folders' inodes differ.
        let changed = Set(zip(before, after).enumerated().filter { $1.0 != $1.1 }.map { $0.offset / 4096 })
        #expect(changed.isSubset(of: [0, 1, 2]))
        #expect(after.range(of: Data(Self.label.utf8)) != nil)
    }

    @Test func aLongFolderTakesSeveralBlocks() throws {
        let files = (0..<400).map { file("/etc/more/\(String(repeating: "n", count: $0 % 60))-\($0)", Data("\($0)".utf8)) }
        let system = try AndroidFileSystem(image(EROFSAdditions.adding(files, to: image(SyntheticSystem.erofs(Self.files)))))
        for file in files { #expect(try system.contents(of: file.path) == Array(file.contents), "\(file.path)") }
    }

    @Test func refusesWhatItWouldReplace() throws {
        let base = try image(SyntheticSystem.erofs(Self.files))
        #expect(throws: AndroidFileSystemError.self) { try EROFSAdditions.adding([file("/etc/group", Data())], to: base) }
        #expect(throws: AndroidFileSystemError.self) { try EROFSAdditions.adding([file("/etc/new", Data()), file("/etc/new", Data())], to: base) }
        #expect(throws: AndroidFileSystemError.self) { try EROFSAdditions.adding([file("/etc/big/new", Data())], to: base) }
        #expect(throws: AndroidFileSystemError.self) { try EROFSAdditions.adding([file("/new", Data())], to: image(SyntheticSystem().ext4())) }
    }

    @Test func theChecksumIsRenewed() throws {
        #expect(EROFSAdditions.crc32c(Data("123456789".utf8)) == ~0xE306_9283)
        var base = SyntheticSystem.erofs(Self.files)
        base[1024 + 8] = 1
        let after = try EROFSAdditions.adding([file("/new", Data("new".utf8))], to: image(base))
        var block = Data(after[1024..<4096])
        block.replaceSubrange(4..<8, with: Data(count: 4))
        #expect(Array(after).u32(1024 + 4) == EROFSAdditions.crc32c(block))
    }
}

@Suite struct GenericSystemPartsTests {
    private static let main = """
        <audioPolicyConfiguration version="1.0" xmlns:xi="http://www.w3.org/2001/XInclude">
            <modules>
                <xi:include href="primary_audio_policy_configuration.xml"/>
                <xi:include href="r_submix_audio_policy_configuration.xml"/>
            </modules>
            <xi:include href="audio_policy_volumes.xml"/>
        </audioPolicyConfiguration>
        """

    private func system(_ files: [String: Data]) throws -> AndroidFileSystem { try AndroidFileSystem(image(SyntheticSystem.erofs(files))) }
    private func vendor(_ primary: String) throws -> AndroidFileSystem {
        try system(["etc/audio_policy_configuration.xml": Data(Self.main.utf8), "etc/primary_audio_policy_configuration.xml": Data(primary.utf8),
                    "etc/r_submix_audio_policy_configuration.xml": Data("<module name=\"r_submix\"/>".utf8)])
    }

    @Test func theAudioConfigurationComesWithTheEditedModule() throws {
        let files = try GenericSystemParts.audioConfiguration(vendor: vendor(GuestAudioPolicyTests.cuttlefish), odm: system(["etc/group": Data()]))
        #expect(files.map(\.path) == ["/etc/audio_policy_configuration.xml", "/etc/primary_audio_policy_configuration.xml"])
        #expect(Set(files.map(\.label)) == ["u:object_r:vendor_configs_file:s0"])
        let main = String(decoding: files[0].contents, as: UTF8.self), primary = String(decoding: files[1].contents, as: UTF8.self)
        // The edited module beside it, the others where they are.
        #expect(main == Self.main.replacing("\"r_submix", with: "\"/vendor/etc/r_submix").replacing("\"audio_policy_volumes", with: "\"/vendor/etc/audio_policy_volumes"))
        #expect(primary == GuestAudioPolicy.adjusted(GuestAudioPolicyTests.cuttlefish))
        #expect(!primary.contains("MMAP_NOIRQ"))
        #expect(!primary.contains("COMPRESS_OFFLOAD"))
    }

    @Test func aConfigurationThatNeedsNothingStaysTheVendors() throws {
        let odm = try system(["etc/group": Data()])
        #expect(try GenericSystemParts.audioConfiguration(vendor: vendor("<module name=\"primary\"/>"), odm: odm).isEmpty)
        #expect(try GenericSystemParts.audioConfiguration(vendor: system(["etc/x": Data()]), odm: odm).isEmpty)
        // The image has one of its own in odm.
        let own = try system(["etc/audio_policy_configuration.xml": Data("<own/>".utf8)])
        #expect(try GenericSystemParts.audioConfiguration(vendor: vendor(GuestAudioPolicyTests.cuttlefish), odm: own).isEmpty)
    }
}
