import AvoKit
import AvoTestSupport
import CryptoKit
import Foundation
import Testing
@testable import AvoDaemonCore
@testable import AvoPackages

/// A Generic System Image and Android's own images never use each other's
/// data: every system has a place of its own, and a wrong pair never starts.
@Suite struct GenericSystemDataTests {
    typealias Storage = StorageLocationTests

    struct Mac {
        let scratch: Storage.Scratch
        let store: AndroidImageStore
        let locations: StorageLocations
        var paths: AvoPaths { scratch.paths }

        init() throws {
            let scratch = try Storage.Scratch()
            let store = AndroidImageStore(paths: scratch.paths)
            self.scratch = scratch
            self.store = store
            locations = StorageLocations(paths: scratch.paths, nextImage: { store.imageForBoot(override: nil) },
                                         images: { store.installed(override: nil) })
        }

        @discardableResult
        func install(_ id: String, build: String, patch: String = "2026-06-05", system: GenericSystem? = nil) throws -> AndroidImageSummary {
            try GenericSystemDataTests.install(id, build: build, patch: patch, system: system, paths: paths)
        }

        func follow() async throws -> StorageLocations.Outcome {
            try await locations.perform(StorageChangeRequest(destination: nil, action: .followImage(gb: 64))) { _ in }
        }

        /// What a start does before avo-vmm runs (VMManager's preflight, then `loadImage`).
        func start() async throws -> AndroidImage {
            try await locations.prepareForStart()
            return try CuttlefishImage.prepareStart(paths: paths, override: nil)
        }
    }

    static let aosp = GenericSystem(name: "Android 17 GSI", variant: "user", baseBuild: "16644040")
    static let lineage = GenericSystem(name: "LineageOS 24.0", variant: "userdebug", baseBuild: "16644040")

    /// An image as the installer leaves it; `system` makes it a Generic System Image.
    static func install(_ id: String, build: String, patch: String = "2026-06-05", system: GenericSystem? = nil,
                        paths: AvoPaths) throws -> AndroidImageSummary {
        let folder = paths.images.appending(path: id, directoryHint: .isDirectory)
        let files = system == nil ? folder : folder.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        var listed: [CuttlefishImageManifest.File] = []
        for name in CuttlefishImageFiles.required {
            let data = Data("\(id) \(name)".utf8) + Data(count: 200)
            try data.write(to: files.appending(path: name))
            listed.append(.init(name: name, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), size: Int64(data.count)))
        }
        let release = AndroidRelease(version: "17", sdk: 37, securityPatch: patch)
        try CuttlefishImageManifest(id: id, release: release, build: build, fingerprint: "test/\(build)", origin: .imported(name: id),
                                    files: listed, system: system).write(to: folder)
        return try #require(AndroidImageStore(paths: paths).summary(of: folder))
    }

    /// Every file below `folder` with its hash.
    static func contents(_ folder: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        for item in FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) ?? .init() {
            guard let url = item as? URL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            result[String(url.standardizedFileURL.path.dropFirst(folder.standardizedFileURL.path.count))] = try Storage.sha(url)
        }
        return result
    }

    @Test func aGenericSystemImageStartsWithNewDataAndTheOldDataComesBackUntouched() async throws {
        let mac = try Mac()
        defer { mac.scratch.cleanUp() }
        let own = try mac.install("android-17-16644040", build: "16644040")
        let gsi = try mac.install("gsi-17-1-aaaaaaaa", build: "1", patch: "2026-09-05", system: Self.aosp)
        try Storage.makeData(in: mac.paths.vm, diskBytes: 400 << 20)
        try mac.store.select(own)
        _ = try await mac.start()
        let before = try Self.contents(mac.paths.vm)

        // Chosen, but its data is not there yet: no start, and nothing changes.
        try mac.store.select(gsi)
        #expect(mac.store.changesData(to: gsi))
        #expect(mac.store.change(to: gsi.release, path: gsi.path, current: own) == .ownData)
        await #expect(throws: AvoError.storage(.otherSystem(data: "Android’s own image", starting: "Android 17 GSI"))) { try await mac.start() }
        #expect(try Self.contents(mac.paths.vm) == before)

        #expect(try await mac.follow() == .followed(nil, gb: 64))
        #expect(mac.paths.data.standardizedFileURL.path == mac.paths.ownData(of: gsi.systemID).standardizedFileURL.path)
        #expect(mac.store.dataRecord() == nil)
        let started = try await mac.start()
        #expect(started.directory == gsi.files)
        #expect(started.version == "gsi-1")
        #expect(started.system == Self.aosp)
        // What Android would make there.
        try Data("of the GSI".utf8).write(to: mac.paths.dataDisk)
        try Data("key of the GSI".utf8).write(to: mac.paths.dataDisks.appending(path: "metadata.img"))
        await mac.locations.stamp(avoVersion: "test")
        let status = await mac.locations.status()
        #expect(status.isInternal)
        #expect(status.data?.system == gsi.systemID)
        #expect(status.internalCopy == nil)

        // Back: the same bytes, at the same place, and no location record.
        try mac.store.select(own)
        #expect(mac.store.change(to: own.release, path: own.path, current: gsi) == .sameVersion)
        await #expect(throws: AvoError.self) { try await mac.start() }
        #expect(try await mac.follow() == .followed(nil, gb: nil))
        #expect(mac.paths.isDataInternal)
        #expect(StorageLocationRecord.load(mac.paths) == nil)
        #expect(try Self.contents(mac.paths.vm) == before)
        #expect(try await mac.start().version == "cuttlefish-16644040")

        // And again: the GSI finds its own data.
        try mac.store.select(gsi)
        guard case .followed(let manifest?, gb: nil) = try await mac.follow() else {
            Issue.record("the data of the GSI was not found")
            return
        }
        #expect(manifest.system == gsi.systemID)
        #expect(try Data(contentsOf: mac.paths.dataDisk) == Data("of the GSI".utf8))
    }

    @Test func everyGenericSystemImageHasItsOwnData() async throws {
        let mac = try Mac()
        defer { mac.scratch.cleanUp() }
        let first = try mac.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp)
        let second = try mac.install("gsi-17-2-bbbbbbbb", build: "2", system: Self.lineage)
        for (image, text) in [(first, "first"), (second, "second")] {
            try mac.store.select(image)
            #expect(try await mac.follow() == .followed(nil, gb: 64))
            _ = try await mac.start()
            try Data(text.utf8).write(to: mac.paths.dataDisk)
            try Data(text.utf8).write(to: mac.paths.dataDisks.appending(path: "metadata.img"))
        }
        for (image, text) in [(first, "first"), (second, "second")] {
            try mac.store.select(image)
            _ = try await mac.follow()
            #expect(try Data(contentsOf: mac.paths.dataDisk) == Data(text.utf8))
        }
        // Removing one with its data leaves the other's, and never the one in use.
        #expect(throws: AndroidImageError.self) { try mac.store.remove(second, withData: true) }
        #expect(mac.store.ownDataSize(of: first) != nil)
        try mac.store.remove(first, withData: true)
        #expect(mac.store.ownDataSize(of: first) == nil)
        #expect(!FileManager.default.fileExists(atPath: mac.paths.ownData(of: first.systemID).path))
        #expect(try Data(contentsOf: mac.paths.dataDisk) == Data("second".utf8))

        // The same image added again starts new.
        let again = try mac.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp)
        #expect(again.systemID == first.systemID)
        try mac.store.select(again)
        #expect(try await mac.follow() == .followed(nil, gb: 64))
        #expect(mac.paths.dataSystem == again.systemID)
        _ = try await mac.start()
    }

    @Test func dataInAChosenFolderIsFoundAgain() async throws {
        let mac = try Mac()
        defer { mac.scratch.cleanUp() }
        let own = try mac.install("android-17-16644040", build: "16644040")
        let gsi = try mac.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp)
        let drive = try mac.scratch.folder("drive")
        try mac.store.select(own)
        _ = try await mac.locations.perform(StorageChangeRequest(destination: drive.path, action: .startFresh(gb: 32))) { _ in }
        let place = mac.paths.data
        try Storage.makeData(in: place, diskBytes: 400 << 20)
        _ = try await mac.start()

        try mac.store.select(gsi)
        _ = try await mac.follow()
        #expect(mac.paths.data != place)

        // The data is not there: the change is refused, and the GSI keeps its own.
        try mac.store.select(own)
        let manifest = place.appending(path: AvoPaths.dataManifestName), away = drive.appending(path: "away.json")
        try FileManager.default.moveItem(at: manifest, to: away)
        await #expect(throws: AvoError.self) { try await mac.follow() }
        #expect(mac.paths.dataSystem == gsi.systemID)
        try FileManager.default.moveItem(at: away, to: manifest)

        _ = try await mac.follow()
        #expect(mac.paths.data.standardizedFileURL.path == place.standardizedFileURL.path)
        _ = try await mac.start()
    }

    @Test func storageSettingsNeverMixThem() async throws {
        let mac = try Mac()
        defer { mac.scratch.cleanUp() }
        let own = try mac.install("android-17-16644040", build: "16644040")
        let gsi = try mac.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp)
        try Storage.makeData(in: mac.paths.vm, diskBytes: 400 << 20)
        let elsewhere = try mac.scratch.folder("elsewhere/Avo Android Data")
        try Storage.makeData(in: elsewhere, diskBytes: 400 << 20)
        try AndroidDataManifest().write(to: elsewhere)
        try mac.store.select(own)
        _ = try await mac.start()
        let before = try Self.contents(mac.paths.vm)

        try mac.store.select(gsi)
        _ = try await mac.follow()
        _ = try await mac.start()
        try Data("of the GSI".utf8).write(to: mac.paths.dataDisk)
        try Data("key".utf8).write(to: mac.paths.dataDisks.appending(path: "metadata.img"))

        // The data of Android's own image cannot be used, wherever it is.
        let foreign = await mac.locations.inspect(elsewhere.path)
        #expect(foreign.problem == .otherSystem(data: "Android’s own image", starting: "Android 17 GSI"))
        #expect(!foreign.allows(.existing))
        #expect(!(await mac.locations.inspect(mac.paths.vm.path)).allows(.fresh))

        // A move out and back: into the GSI's own folder, never vm/.
        let drive = try mac.scratch.folder("drive")
        _ = try await mac.locations.perform(StorageChangeRequest(destination: drive.path, action: .move(keepOldCopy: true))) { _ in }
        #expect(try AndroidDataManifest.load(from: mac.paths.data).system == gsi.systemID)
        #expect(!(await mac.locations.status()).isInternal)
        try await mac.locations.removeInternalCopy()
        #expect(try Self.contents(mac.paths.vm) == before)
        _ = try await mac.locations.perform(StorageChangeRequest(destination: nil, action: .move(keepOldCopy: false))) { _ in }
        #expect(mac.paths.data.standardizedFileURL.path == mac.paths.ownData(of: gsi.systemID).standardizedFileURL.path)
        #expect(try Data(contentsOf: mac.paths.dataDisk) == Data("of the GSI".utf8))
        #expect(try Self.contents(mac.paths.vm) == before)

        // Nor the GSI's data with Android's own image.
        let carried = try mac.scratch.folder("carried/Avo Android Data")
        try Storage.makeData(in: carried, diskBytes: 400 << 20)
        try AndroidDataManifest(system: gsi.systemID, systemName: "Android 17 GSI").write(to: carried)
        try mac.store.select(own)
        _ = try await mac.follow()
        #expect((await mac.locations.inspect(carried.path)).problem == .otherSystem(data: "Android 17 GSI", starting: "Android’s own image"))
    }

    /// As the Control Panel changes images: the data follows by itself, and
    /// a change that fails leaves everything as it was.
    @MainActor @Test func choosingAnImageBringsItsData() async throws {
        let mac = try Mac()
        defer { mac.scratch.cleanUp() }
        let own = try mac.install("android-17-16644040", build: "16644040")
        let newer = try mac.install("android-17-17000000", build: "17000000")
        let gsi = try mac.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp)
        let other = try mac.install("gsi-17-2-bbbbbbbb", build: "2", system: Self.lineage)
        try Storage.makeData(in: mac.paths.vm, diskBytes: 400 << 20)
        try mac.store.select(own)
        _ = try await mac.start()
        let before = try Self.contents(mac.paths.vm)
        var asked: [StorageChangeAction] = []
        func use(_ image: AndroidImageSummary, data: StorageChangeRequest? = nil, failing: Int = 0) async throws {
            asked = []
            try await mac.store.use(image, data: data, before: mac.store.imageForBoot(override: nil), gb: 64) { request in
                asked.append(request.action)
                #expect(request.stopAndroid)
                if asked.count == failing { throw AvoError.storage(.changing) }
                _ = try await mac.locations.perform(request) { _ in }
            }
        }
        #expect(mac.store.waitingData() == nil)

        // Another build of the same Android: its data stays where it is.
        try await use(newer)
        #expect(asked.isEmpty)
        try await use(own)

        // To a system image, to another one, and back.
        try await use(gsi)
        #expect(asked == [.followImage(gb: 64)])
        #expect(mac.paths.dataSystem == gsi.systemID)
        #expect(mac.store.waitingData()?.version == "17")
        try await use(other)
        #expect(mac.paths.dataSystem == other.systemID)

        // It fails: the image before, with its data.
        await #expect(throws: AvoError.storage(.changing)) { try await use(own, failing: 1) }
        #expect(mac.store.imageForBoot(override: nil)?.path == other.path)
        #expect(mac.paths.dataSystem == other.systemID)
        #expect(try await mac.start().system == Self.lineage)

        try await use(own)
        #expect(mac.paths.isDataInternal)
        #expect(try Self.contents(mac.paths.vm).filter { !$0.key.contains("image.json") } == before.filter { !$0.key.contains("image.json") })

        // Data of the user's choice comes after; when that fails, both go back.
        let elsewhere = StorageChangeRequest(destination: mac.scratch.root.appending(path: "none").path, action: .useExisting, stopAndroid: true)
        try await use(gsi)
        await #expect(throws: (any Error).self) { try await use(own, data: elsewhere) }
        #expect(asked == [.followImage(gb: 64), .useExisting, .followImage(gb: 64)])
        #expect(mac.store.imageForBoot(override: nil)?.path == gsi.path)
        #expect(mac.paths.dataSystem == gsi.systemID)
        #expect(try await mac.start().system == Self.aosp)
    }

    /// Avo's background service does not answer: the image stays chosen, and
    /// the next start brings its data (below).
    @MainActor @Test func anImageStaysChosenWhenTheDaemonDoesNotAnswer() async throws {
        let mac = try Mac()
        defer { mac.scratch.cleanUp() }
        let own = try mac.install("android-17-16644040", build: "16644040")
        // Added, not chosen: Android keeps its own image.
        let gsi = try mac.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp)
        #expect(mac.store.imageForBoot(override: nil)?.path == own.path)
        for error in [AvoError.daemonUnreachable("gone"), .timedOut("Avo")] {
            try await mac.store.use(gsi, before: own, gb: 64) { _ in throw error }
            #expect(mac.store.imageForBoot(override: nil)?.path == gsi.path)
            #expect(mac.store.changesData(to: gsi))
        }
        // The user's own choice of data did not happen: that is said.
        let elsewhere = StorageChangeRequest(destination: "/none", action: .useExisting)
        await #expect(throws: AvoError.self) {
            try await mac.store.use(own, data: elsewhere, before: gsi, gb: 64) { _ in throw AvoError.daemonUnreachable("gone") }
        }
        #expect(mac.store.imageForBoot(override: nil)?.path == gsi.path)
    }

    /// A start with an image whose data did not come along brings it, once
    /// for all the starts that wait for it, and back.
    @Test func aStartBringsTheDataOfItsImage() async throws {
        let harness = try Harness(apps: [FakeBridgeAgent.app("org.fdroid.fdroid", label: "F-Droid")]) { $0.dataDiskGiB = 32 }
        defer { harness.cleanUp() }
        let own = try Self.install("android-17-16644040", build: "16644040", paths: harness.paths)
        let gsi = try Self.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp, paths: harness.paths)
        try Storage.makeData(in: harness.paths.vm, diskBytes: 400 << 20)
        let before = try Self.contents(harness.paths.vm)
        let store = AndroidImageStore(paths: harness.paths)
        try store.select(own)
        await harness.core.start()
        let (panel, _) = await harness.connect(.controlPanel)

        try store.select(gsi)
        let core = harness.core
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { try await core.startVM(client: panel) } }
            try await group.waitForAll()
        }
        #expect(await core.status().state == .running)
        #expect(harness.paths.dataSystem == gsi.systemID)
        #expect(try AndroidDataManifest.load(from: harness.paths.data).system == gsi.systemID)
        #expect(await core.configurationSnapshot().config.dataDiskGiB == 32)
        // (The daemon writes this one here for every start, whatever the data.)
        #expect(try Self.contents(harness.paths.vm).filter { $0.key != "/avo_config.img" } == before)

        // Another image chosen while Android runs changes nothing under it.
        try store.select(own)
        try await core.startVM(client: panel)
        #expect(harness.paths.dataSystem == gsi.systemID)
        try await core.restartVM(client: panel)
        #expect(await core.status().state == .running)
        #expect(harness.paths.dataSystem == nil && harness.paths.isDataInternal)
        #expect(await !core.storageChanging)
    }

    /// An Avo from before Generic System Images neither lists such an image
    /// nor uses its data.
    @Test func anOlderAvoLeavesThemAlone() async throws {
        let mac = try Mac()
        defer { mac.scratch.cleanUp() }
        let gsi = try mac.install("gsi-17-1-aaaaaaaa", build: "1", system: Self.aosp)
        #expect(!CuttlefishImageFiles.isImage(gsi.directory))
        #expect(CuttlefishImageFiles.isImage(gsi.files))
        #expect(try CuttlefishImageManifest.load(from: gsi.directory).format == "gsi")
        try mac.store.select(gsi)
        _ = try await mac.follow()
        #expect(try AndroidDataManifest.load(from: mac.paths.data).formatVersion == 2)
        // Everybody's data stays readable for it.
        #expect(AndroidDataManifest().formatVersion == 1)
    }
}
