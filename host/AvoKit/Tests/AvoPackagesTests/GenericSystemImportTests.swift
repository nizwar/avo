import AvoKit
import Compression
import Foundation
import Testing
@testable import AvoPackages

/// "Use an Image on This Mac…" with a Generic System Image: what is taken,
/// what is refused and why, and the image that comes out of it.
@Suite struct GenericSystemImportTests {
    struct Mac {
        let paths: AvoPaths
        let store: AndroidImageStore
        let installer: AndroidImageInstaller
        let files: URL

        init(freeSpace: Int64? = nil, base: Bool = true) throws {
            paths = try scratchPaths()
            store = AndroidImageStore(paths: paths)
            installer = AndroidImageInstaller(store: store, client: AndroidBuildClient(source: .standard), freeSpace: { freeSpace ?? AndroidImageInstaller.freeSpace(at: $0) })
            files = try scratchFolder("gsi")
            if base { try addBase(SyntheticImage(build: "16644040")) }
        }

        /// A Cuttlefish image as scripts/fetch-cuttlefish.sh leaves it, with a real super image.
        func addBase(_ image: SyntheticImage) throws {
            let folder = paths.home.appending(path: "Library/Caches/Avo/cuttlefish/\(image.build)/img")
            try image.write(to: folder)
            try SyntheticSuper(odm: SyntheticSuper.smallODM).sparse.write(to: folder.appending(path: "super.img"))
        }

        func write(_ data: Data, _ name: String) throws -> URL {
            let url = files.appending(path: name)
            try data.write(to: url)
            return url
        }

        func candidate(_ url: URL) throws -> GenericSystemCandidate {
            guard case .system(let candidate) = try installer.choice(for: url) else { throw AndroidImageError.io("a Cuttlefish image") }
            return candidate
        }

        func install(_ url: URL) async throws -> AndroidImageSummary {
            try await installer.importSystem(try candidate(url)) { _ in }
        }

        /// What the user reads when `url` is refused, before or while it is unpacked.
        func refusal(_ url: URL) async -> String? {
            do {
                _ = try await install(url)
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        var leftovers: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: store.root.path)) ?? []).filter { $0 != "selection.json" }
        }
    }

    static func gzip(_ data: Data) throws -> Data {
        let folder = try scratchFolder("gzip"), file = folder.appending(path: "image")
        try data.write(to: file)
        let process = Process(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/gzip")
        process.arguments = ["-c", file.path]
        process.standardOutput = output
        try process.run()
        let packed = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return packed
    }

    static func xz(_ data: Data) throws -> Data {
        var packed = Data()
        let filter = try OutputFilter(.compress, using: .lzma) { if let chunk = $0 { packed.append(contentsOf: chunk) } }
        try filter.write(data)
        try filter.finalize()
        return packed
    }

    // MARK: What the files say

    @Test func readsFilesFromBothFileSystems() throws {
        let system = SyntheticSystem(filler: SyntheticSuper.pattern(9, 9000))
        for data in [system.ext4(), system.erofs(), SyntheticSuper.sparse(system.ext4())] {
            let url = try scratchFolder().appending(path: "system.img")
            try data.write(to: url)
            let files = try AndroidFileSystem(AndroidDiskImage(url: url))
            #expect(try files.contents(of: "/system/build.prop") == [UInt8](system.buildProperties.utf8))
            #expect(try files.contents(of: "/system/etc/filler") == [UInt8](system.filler))
            #expect(try files.contents(of: "/system/etc/filler", limit: 5000) == [UInt8](system.filler.prefix(5000)))
            #expect(try files.names(in: "/system") == [".", "..", "bin", "build.prop", "etc", "system_ext"])
            #expect(try files.contents(of: "/system/etc") == nil)
            #expect(try files.contents(of: "/system/missing/build.prop") == nil)
            #expect(try !files.exists("/vendor"))
            #expect(try GenericSystemImage.skippedPartitions(url) == ["product", "system_ext"])
        }
    }

    @Test func knowsWhichAndroidItIs() throws {
        let url = try scratchFolder().appending(path: "system.img")
        try SyntheticSystem().ext4().write(to: url)
        let identity = try GenericSystemIdentity.read(url)
        #expect(identity.release == AndroidRelease(version: "17", sdk: 37, sdkFull: "37.1", securityPatch: "2026-09-05", buildTag: "CP3A.260905.010"))
        #expect(identity.build == "16176746")
        #expect(identity.variant == "user")
        #expect(identity.name == "Android 17 GSI")
        #expect(identity.processor == .arm64)
        #expect(identity.problem == nil)

        try SyntheticSystem(properties: ["ro.lineage.build.version=24.0"]).ext4().write(to: url)
        #expect(try GenericSystemIdentity.read(url).name == "LineageOS 24.0")
        // Where LineageOS itself has it.
        try SyntheticSystem(product: "ro.lineage.build.version=24.0\n").ext4().write(to: url)
        #expect(try GenericSystemIdentity.read(url).name == "LineageOS 24.0")

        // Compressed files. In a way Avo does not read, the signature says it, and without one nothing does.
        for compact in [true, false] {
            try SyntheticSystem().erofs(.lz4(compact: compact, padded: true)).write(to: url)
            #expect(try GenericSystemIdentity.read(url) == identity)
        }
        try SyntheticSystem().signed(SyntheticSystem().erofs(.other)).write(to: url)
        let signed = try GenericSystemIdentity.read(url)
        #expect(signed.release.sdk == 37)
        #expect(signed.release.securityPatch == "2026-09-05")
        #expect(signed.build == "16176746")
        try SyntheticSystem().erofs(.other).write(to: url)
        #expect(throws: AndroidImageError.self) { try GenericSystemIdentity.read(url) }
    }

    // MARK: What is refused

    @Test func saysWhyAnImageWillNotDo() async throws {
        let mac = try Mac()
        func refusal(_ data: Data, _ name: String = "system.img") async throws -> String? { await mac.refusal(try mac.write(data, name)) }
        #expect(try await refusal(SyntheticSystem(machine: .x86).ext4()) == "This image is for Intel and AMD processors (x86). This Mac needs an arm64 image.")
        #expect(try await refusal(SyntheticSystem(machine: .arm32).ext4())
            == "This image is for 32-bit ARM processors, which Apple silicon can’t run. Use the arm64 version of it.")
        #expect(try await refusal(SyntheticSystem(version: "16", sdk: 36).ext4()) == "It’s Android 16. Avo starts system images of Android 17 and newer.")
        // The same in an archive, found out after unpacking.
        #expect(try await refusal(Self.gzip(SyntheticSystem(machine: .x86).ext4()), "x86.img.gz")
            == "This image is for Intel and AMD processors (x86). This Mac needs an arm64 image.")
        #expect(try await refusal(Self.xz(SyntheticSystem(version: "16", sdk: 36).ext4()), "old.img.xz")
            == "It’s Android 16. Avo starts system images of Android 17 and newer.")
        // Newer than every Cuttlefish image here.
        #expect(try await refusal(SyntheticSystem(version: "18", sdk: 38).ext4())
            == "A system image needs a Cuttlefish image of the same Android version to run on, and there is no Android 18 one on this Mac. Download Android 18 first.")
        // A partition that is no system, other files and archives.
        var vendor = SyntheticSystem()
        vendor.version = ""
        #expect(try await refusal(vendor.ext4()) != nil)
        #expect(try await refusal(Data("hello".utf8), "notes.img") == "notes.img is not an Android system image.")
        #expect(try await refusal(Data(), "empty.img") == "empty.img is not an Android system image.")
        #expect(try await refusal(Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) + Data(count: 4000), "gsi.7z")
            == "Avo opens .img files, and .zip, .gz and .xz archives. Unpack this archive first, then choose the .img file in it.")
        #expect(try await refusal(Self.gzip(Data("a log".utf8)), "log.gz") == "There’s no Android system image in log.gz.")
        #expect(try await refusal(makeStoredZip([("readme.txt", Data("hello".utf8))]), "other.zip")
            == "There’s no Android image in this zip. Avo looks for a Cuttlefish image, or a Generic System Image (system.img).")
        #expect(mac.leftovers.isEmpty)
    }

    @Test func refusesDamagedFiles() async throws {
        let mac = try Mac()
        let image = SyntheticSystem(filler: SyntheticSuper.pattern(3, 400_000)).ext4()
        // Cut short, as a download that stopped.
        #expect(await mac.refusal(try mac.write(image.prefix(image.count / 2 / 4096 * 4096), "cut.img")) != nil)
        let packed: [(String, Data)] = [("a.img.gz", try Self.gzip(image)), ("a.img.xz", try Self.xz(image)),
                                        ("a.zip", makeStoredZip([("system.img", image)]))]
        for (name, data) in packed {
            #expect(await mac.refusal(try mac.write(data, "whole-" + name)) == nil)
            if name != "a.zip" {
                #expect(await mac.refusal(try mac.write(data.prefix(data.count * 3 / 4), "cut-" + name)) == "cut-\(name) is damaged or incomplete. Download it again.")
            } else {
                #expect(await mac.refusal(try mac.write(data.prefix(data.count * 3 / 4), "cut-" + name)) != nil)
            }
            var damaged = data
            damaged[damaged.count * 2 / 3] ^= 0x55
            #expect(await mac.refusal(try mac.write(damaged, "bad-" + name)) == "bad-\(name) is damaged or incomplete. Download it again.")
        }
        // The system's own files damaged: its folders no longer make sense.
        var folders = image
        folders.replaceSubrange(8192..<32768, with: Data(repeating: 0xFF, count: 24576))
        #expect(await mac.refusal(try mac.write(folders, "folders.img")) == GenericSystemIdentity.damaged)
        #expect(mac.leftovers.count == 1)
    }

    @Test func needsACuttlefishImageOfTheSameVersion() async throws {
        let mac = try Mac(base: false)
        let url = try mac.write(SyntheticSystem().ext4(), "system.img")
        #expect(try mac.candidate(url).base == nil)
        #expect(try mac.candidate(url).neededRelease == "Android 17")
        #expect(await mac.refusal(url) == AndroidImageInstaller.needsBase("Android 17"))
        // An older one is none to run on; of two that are, the tested build is taken.
        try mac.addBase(SyntheticImage(version: "16", build: "13000000"))
        #expect(try mac.candidate(url).base == nil)
        try mac.addBase(SyntheticImage(build: "17087704"))
        #expect(try mac.candidate(url).base?.build == "17087704")
        try mac.addBase(SyntheticImage(build: "16644040"))
        #expect(try mac.candidate(url).base?.build == "16644040")
    }

    @Test func needsRoom() async throws {
        let mac = try Mac(freeSpace: 1 << 20)
        #expect(await mac.refusal(try mac.write(SyntheticSystem().ext4(), "system.img"))?.contains("enough free disk space") == true)
        #expect(mac.leftovers.isEmpty)
    }

    // MARK: What comes out

    @Test func everyKindOfFileMakesTheSameImage() async throws {
        let mac = try Mac()
        let system = SyntheticSystem(variant: "userdebug", properties: ["ro.lineage.build.version=24.0"], filler: SyntheticSuper.pattern(5, 300_000)), data = system.ext4()
        let before = try Dictionary(uniqueKeysWithValues: CuttlefishImageFiles.required.map {
            ($0, try Data(contentsOf: mac.paths.home.appending(path: "Library/Caches/Avo/cuttlefish/16644040/img/\($0)")))
        })
        let image = try await mac.install(try mac.write(data, "lineage.img"))
        #expect(image.name == "LineageOS 24.0")
        #expect(image.system == GenericSystem(name: "LineageOS 24.0", variant: "userdebug", baseBuild: "16644040", parts: GenericSystemParts.version))
        #expect(image.directory.lastPathComponent == "gsi-17-16176746-\(sha256Hex(data).prefix(8))")
        #expect(image.origin == .imported(name: "lineage.img"))
        try mac.store.verify(image)

        for (name, packed) in [("lineage.img.gz", try Self.gzip(data)), ("lineage.img.xz", try Self.xz(data)),
                               ("lineage.zip", makeStoredZip([("vbmeta.img", Data(count: 4096)), ("system.img", data), ("build.prop", Data(system.buildProperties.utf8))]))] {
            let url = try mac.write(packed, name)
            #expect(try mac.candidate(url).size == Int64(data.count))
            #expect(try await mac.install(url).path == image.path)
        }
        #expect(mac.leftovers == [image.directory.lastPathComponent])

        // The new system in the super image, the vendor as it was, nothing in the partitions the system skips.
        let table = try SuperPartitionTable.read(from: AndroidDiskImage(url: image.files.appending(path: "super.img")))
        #expect(table.partition("system_a")?.size == UInt64(data.count))
        #expect(table.partition("vendor_a")?.size == UInt64(SyntheticSuper().vendor.count))
        #expect(table.partition("product_a")?.size == 0)
        #expect(AndroidImageStore.vbmetaFlags(image.files.appending(path: "vbmeta.img")) == 1)
        // The Cuttlefish image did not change.
        for (name, data) in before {
            #expect(try Data(contentsOf: mac.paths.home.appending(path: "Library/Caches/Avo/cuttlefish/16644040/img/\(name)")) == data)
        }

        // Listed as an image of its own, never taken for a Cuttlefish build.
        #expect(mac.store.installed().map(\.path).contains(image.path))
        #expect(mac.store.base(for: image.release, override: nil, tested: [])?.build == "16644040")
        // A changed file is found before a start.
        let handle = try FileHandle(forUpdating: image.files.appending(path: "super.img"))
        try handle.seek(toOffset: 1 << 20)
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        #expect(throws: (any Error).self) { try mac.store.verify(image) }
    }

    /// An image an older Avo made, with other additions: the same file makes
    /// it anew, and the next start copies it anew.
    @Test func anImportAgainBringsWhatAvoAddsNow() async throws {
        let mac = try Mac()
        let file = try mac.write(SyntheticSystem().ext4(), "system.img")
        let new = try await mac.install(file)
        let manifest = new.directory.appending(path: "manifest.json")
        let text = try String(contentsOf: manifest, encoding: .utf8)
        try text.replacing("\"parts\" : \(GenericSystemParts.version)", with: "\"parts\" : 0").write(to: manifest, atomically: true, encoding: .utf8)
        let old = try #require(mac.store.summary(of: new.directory))
        #expect(old.system?.parts == 0)
        let copy = mac.store.instance.appending(path: "super.img")
        func start(_ image: AndroidImageSummary) throws -> AndroidImageStore.InstanceChange {
            defer { try? Data("copy".utf8).write(to: copy) }
            return try mac.store.prepareStart(with: image, unrecorded: nil)
        }
        #expect(try start(old) == .none)
        #expect(try start(old) == .none)
        let again = try await mac.install(file)
        #expect(again.path == new.path)
        #expect(again.system?.parts == GenericSystemParts.version)
        #expect(try start(again) == .replaced)
        #expect(try start(again) == .none)
    }

    /// No Cuttlefish image yet: which one to download for it.
    @Test func namesTheAndroidItNeeds() throws {
        let mac = try Mac(base: false)
        func offer(_ build: String, _ version: String, _ sdk: Int) -> AndroidImageOffer {
            AndroidImageOffer(build: build, branch: "b", target: "t", release: AndroidRelease(version: version, sdk: sdk), date: nil,
                              artifact: "a.zip", downloadSize: 1, md5: "")
        }
        let offers = [offer("18000001", "18", 38), offer("17087704", "17", 37), offer("16644040", "17", 37), offer("13000000", "16", 36)]
        let plain = try mac.candidate(try mac.write(SyntheticSystem().ext4(), "system.img"))
        #expect(plain.base == nil)
        #expect(plain.baseOffer(among: offers, tested: ["16644040"])?.build == "16644040")
        #expect(plain.baseOffer(among: offers, tested: [])?.build == "17087704")
        #expect(plain.baseOffer(among: [offers[0], offers[3]], tested: []) == nil)
        // An archive that does not say its version yet: the oldest Avo starts one of.
        let packed = try mac.candidate(try mac.write(Self.gzip(SyntheticSystem().ext4()), "system.img.gz"))
        #expect(packed.identity == nil)
        #expect(packed.baseOffer(among: offers, tested: ["16644040"])?.build == "16644040")
    }

    @Test func aStoppedImportLeavesNothing() async throws {
        let mac = try Mac()
        let candidate = try mac.candidate(try mac.write(SyntheticSystem(filler: SyntheticSuper.pattern(5, 3 << 20)).ext4(), "system.img"))
        let task = Task { try await mac.installer.importSystem(candidate) { _ in } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(mac.leftovers.isEmpty)
    }

    @Test func aCuttlefishZipIsStillOne() throws {
        let mac = try Mac()
        guard case .image(let candidate) = try mac.installer.choice(for: mac.write(SyntheticImage().zip(), "aosp_cf-img-1.zip")) else {
            Issue.record("taken for a system image")
            return
        }
        #expect(candidate.identity.build == "16373615")
    }
}
