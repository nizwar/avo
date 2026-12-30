import AvoADB
import AvoIO
import AvoKit
import AvoProtocol
import CoreImage
import Foundation
import IOSurface
import Testing
@testable import AvoDaemonCore
@testable import AvoPackages

/// The whole daemon with a real avo-vmm and real images, in a home folder of
/// its own. Off unless asked for:
///
///     AVO_VMM_MUTE=1 AVO_DAEMON_HOME=<short folder with Library/Application Support/Avo/images>
///     AVO_DAEMON_ENGINE=<Avo.app/Contents/MacOS/avo-vmm> AVO_DAEMON_IMAGE=<folder name of the image>
///     swift test --filter GenericSystemDaemonLiveTests
///
/// `startsAndShowsApps` starts the image and shows apps. With
/// AVO_DAEMON_BASE (a Cuttlefish image folder), `keepsEachSystemsData`
/// changes from that image to the other and back.
@Suite(.serialized) struct GenericSystemDaemonLiveTests {
    static let environment = ProcessInfo.processInfo.environment
    static var home: String? { environment["AVO_DAEMON_HOME"] }

    final class Screens: @unchecked Sendable {
        private let lock = NSLock()
        private var surfaces: [UInt32: [IOSurface]] = [:]
        private var shown: [UInt32: Int] = [:]
        private var counts: [UInt32: Int] = [:]

        func take(_ delivery: FrameDelivery) {
            lock.withLock {
                switch delivery {
                case let .surfaces(id, list): surfaces[id] = list
                case let .present(id, index, _):
                    shown[id] = index
                    counts[id, default: 0] += 1
                default: break
                }
            }
        }

        func save(_ id: UInt32, to url: URL) -> Int {
            let (surface, count) = lock.withLock { (shown[id].flatMap { surfaces[id]?[$0] }, counts[id] ?? 0) }
            guard let surface else { return 0 }
            let image = CIImage(ioSurface: surface)
            try? CIContext().writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return count
        }
    }

    /// A daemon with avo-vmm in the home folder, and the Control Panel that asks it.
    struct Rig {
        let paths: AvoPaths
        let store: AndroidImageStore
        let core: DaemonCore
        let engine: VMMEngine
        let key: ADBKey
        let panel = UUID()

        init() async throws {
            let root = URL(filePath: GenericSystemDaemonLiveTests.home!, directoryHint: .isDirectory)
            let paths = AvoPaths(home: root, temporaryDirectory: root.appending(path: "t"))
            self.paths = paths
            try paths.createDirectories()
            var config = VMConfig.recommended(for: .current())
            config.memoryMiB = 4096
            config.cpuCount = 4
            config.microphoneEnabled = false
            config.bluetoothEnabled = false
            config.shareLocation = false
            try config.save(to: paths.config)
            store = AndroidImageStore(paths: paths)
            key = try ADBKey.loadOrCreate(at: paths.adbKey)
            engine = VMMEngine(executable: URL(filePath: environment["AVO_DAEMON_ENGINE"]!), images: paths.images, adbKey: key)
            core = DaemonCore(DaemonCore.Dependencies(
                paths: paths, engine: engine, adbKey: key, profiles: DeviceProfileCatalog(profiles: [.avo]), host: .current(),
                shortcuts: ShortcutManager(builder: nil, paths: paths), softwareVersion: "live",
                loadImage: { try CuttlefishImage.prepareStart(paths: paths, override: nil) }))
            await core.start()
            _ = await core.register(panel, role: .controlPanel, proxy: ClientProxy(RecordingClient()))
        }

        /// As the Control Panel changes images: the choice, then the data that goes with it.
        func choose(_ image: AndroidImageSummary) async throws {
            try store.select(image)
            guard store.changesData(to: image) else { return }
            try await core.changeStorageLocation(StorageChangeRequest(destination: nil, action: .followImage(gb: 32), stopAndroid: true), client: panel)
        }

        func start() async throws {
            let began = ContinuousClock.now
            try await core.startVM(client: panel)
            try await waitUntilRunning()
            print("LIVE ready after \(ContinuousClock.now - began), data at \(paths.data.path)")
        }

        func waitUntilRunning() async throws {
            while await core.vm.status.state != .running {
                let status = await core.vm.status
                try #require(status.state != .failed, "\(status)")
                try await Task.sleep(for: .milliseconds(500))
            }
        }

        func stop() async throws {
            let began = ContinuousClock.now
            try await core.stopVM(client: panel)
            print("LIVE stopped after \(ContinuousClock.now - began): \(await core.vm.status.state)")
        }

        func shell(_ command: String) async throws -> String {
            let adb = ADBConnection(transport: try await engine.connect(port: HostAgent.adbPort), key: key, keyComment: "avo-live-test")
            _ = try await adb.connect(timeout: .seconds(20))
            let output = try await adb.shell(command).output.trimmingCharacters(in: .whitespacesAndNewlines)
            await adb.close()
            return output
        }

        /// As the Control Panel installs a file.
        func install(_ path: String) async throws {
            let began = ContinuousClock.now
            try await core.install(InstallRequest(path: path), file: OwnedDescriptor(open(path, O_RDONLY | O_CLOEXEC)), client: panel)
            print("LIVE installed \((path as NSString).lastPathComponent) after \(ContinuousClock.now - began)")
        }
    }

    /// Time zone, clock and appearance, and the time after a pause, also where Android has no su.
    func followsTheMac(_ rig: Rig) async throws {
        let mac = TimeZone.current.identifier
        for (zone, hours, dark) in [("Asia/Tokyo", 24, true), ("America/New_York", 12, false), (mac, 24, true)] {
            await rig.engine.setMacState(MacState(dark: dark, timeZone: zone, uses24HourClock: hours == 24, languages: ["en-US"], battery: nil))
            let wanted = "\(zone) \(hours) \(dark ? "yes" : "no")"
            var android = ""
            for _ in 0..<20 where android != wanted {
                try await Task.sleep(for: .milliseconds(500))
                android = try await rig.shell("echo $(getprop persist.sys.timezone) $(settings get system time_12_24) $(cmd uimode night | sed 's/.*: //')")
            }
            print("LIVE follows the Mac: \(android)")
            #expect(android == wanted)
        }
        try await rig.engine.pause()
        try await Task.sleep(for: .seconds(6))
        try await rig.engine.resume(pausedFor: .seconds(6))
        var behind = Double.infinity
        for _ in 0..<10 where abs(behind) > 1 {
            try await Task.sleep(for: .milliseconds(500))
            let android = try #require(Double(try await rig.shell("date +%s%3N"))) / 1000
            behind = Date().timeIntervalSince1970 - android
        }
        print("LIVE clock after a pause of 6 seconds: \(behind) seconds behind")
        #expect(abs(behind) <= 1)
    }

    @Test(.enabled(if: home != nil && environment["AVO_DAEMON_BASE"] == nil), .timeLimit(.minutes(60)))
    func startsAndShowsApps() async throws {
        let rig = try await Rig()
        let core = rig.core, engine = rig.engine
        let shots = rig.paths.home.appending(path: "shots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        let image = try #require(rig.store.installed().first { $0.directory.lastPathComponent == Self.environment["AVO_DAEMON_IMAGE"] })
        let name = image.directory.lastPathComponent
        let screens = Screens()
        let frames = Task { for await delivery in engine.frames { screens.take(delivery) } }
        defer { frames.cancel() }

        try await rig.choose(image)
        try await rig.start()
        try await followsTheMac(rig)
        // An app of the tester's, and the seconds it gets to show something.
        var apps = [("com.android.settings", 900, 1600), ("com.android.deskclock", 1200, 900)]
        if let app = Self.environment["AVO_DAEMON_APP"]?.split(separator: "=").map(String.init), app.count == 2 {
            if try await rig.shell("pm path \(app[0])").isEmpty { try await rig.install(app[1]) }
            apps.append((app[0], 1600, 900))
        }
        var displays: [UInt32] = []
        var owners: [UUID] = []
        for (package, width, height) in apps {
            let shim = UUID()
            _ = await core.register(shim, role: .shim(package: package), proxy: ClientProxy(RecordingClient()))
            do {
                displays.append(try await core.openDisplay(OpenDisplayRequest(package: package, width: UInt32(width), height: UInt32(height), dpi: 320), client: shim))
                owners.append(shim)
            } catch {
                print("LIVE \(package) did not open: \(error)")
            }
        }
        func save(_ when: String) {
            for id in displays { print("LIVE window \(id) \(when): \(screens.save(id, to: shots.appending(path: "\(name)-\(id)\(when).png"))) frames") }
        }
        try await Task.sleep(for: .seconds(8))
        save("")
        for command in (Self.environment["AVO_DAEMON_SCRIPT"] ?? "").split(separator: "\n") {
            print("LIVE $ \(command)\n\((try? await rig.shell(String(command))) ?? "(no answer)")")
        }
        // Taps as an App Shim sends them: "<window> <x> <y>", one a line.
        for tap in (Self.environment["AVO_DAEMON_TAPS"] ?? "").split(separator: "\n").map({ $0.split(separator: " ").compactMap { Double($0) } })
        where tap.count == 3 && Int(tap[0]) < displays.count {
            for action in [TouchAction.down, .up] {
                let touch = TouchEvent(displayID: displays[Int(tap[0])], action: action, pointers: [TouchPointer(id: 0, x: Float(tap[1]), y: Float(tap[2]), pressure: 1)])
                await core.sendInput(Data(try InputWire.encode(.touch(touch))), client: owners[Int(tap[0])])
                try await Task.sleep(for: .milliseconds(80))
            }
            try await Task.sleep(for: .seconds(3))
            save("-tapped")
        }
        // To look around by hand: until `<home>/release` is there.
        if let seconds = Int(Self.environment["AVO_DAEMON_HOLD"] ?? "") {
            print("LIVE holding")
            let release = rig.paths.home.appending(path: "release")
            for _ in 0..<seconds where !FileManager.default.fileExists(atPath: release.path) { try await Task.sleep(for: .seconds(1)) }
            try? FileManager.default.removeItem(at: release)
            save("-end")
        }
        try await rig.stop()
    }

    @Test(.enabled(if: home != nil && environment["AVO_DAEMON_BASE"] != nil), .timeLimit(.minutes(15)))
    func keepsEachSystemsData() async throws {
        let rig = try await Rig()
        let mark = "settings get global avo_live_mark", app = "pm list packages t.probe"
        // Of this run alone: the data may have been here before.
        let run = String(UUID().uuidString.prefix(8))
        // Android writes its settings to the disk a moment after they change.
        func note(_ value: String) async throws {
            _ = try await rig.shell("settings put global avo_live_mark \(value)-\(run)")
            try await Task.sleep(for: .seconds(4))
        }
        func expectMark(_ value: String, _ when: String) async throws {
            let mark = try await rig.shell(mark)
            print("LIVE mark \(when): \(mark)")
            #expect(mark == (value == "null" ? value : "\(value)-\(run)"), "\(when)")
        }
        let base: AndroidImageSummary
        if let own = rig.store.installed().first(where: { $0.system == nil }) {
            base = own
        } else {
            let installer = AndroidImageInstaller(store: rig.store, client: AndroidBuildClient(source: .standard))
            guard case .image(let candidate) = try installer.choice(for: URL(filePath: Self.environment["AVO_DAEMON_BASE"]!)) else { return }
            base = try await installer.importImage(candidate) { _ in }
        }
        let system = try #require(rig.store.installed().first { $0.directory.lastPathComponent == Self.environment["AVO_DAEMON_IMAGE"] })

        try await rig.choose(base)
        try await rig.start()
        if let probe = Self.environment["AVO_DAEMON_APP"] { try await rig.install(probe) }
        try await note("own")
        let installed = try await rig.shell(app)
        let ownData = rig.paths.data.path
        try await rig.stop()

        // The system has data of its own, new the first time.
        try await rig.choose(system)
        #expect(rig.paths.data.path != ownData)
        try await rig.start()
        try await note("system")
        #expect(try await rig.shell(app) == "", "apps of the other Android are not there")
        let began = ContinuousClock.now
        let checkpoint = try await rig.core.createCheckpoint(named: "Live", client: rig.panel)
        print("LIVE checkpoint after \(ContinuousClock.now - began)")
        try await rig.waitUntilRunning()
        try await note("later")
        try await rig.core.restoreCheckpoint(checkpoint.id, client: rig.panel)
        if await rig.core.vm.status.state == .stopped { try await rig.start() } else { try await rig.waitUntilRunning() }
        try await expectMark("system", "after the checkpoint is restored")
        try await rig.stop()

        // Back: everything as it was left.
        try await rig.choose(base)
        #expect(rig.paths.data.path == ownData)
        try await rig.start()
        try await expectMark("own", "back on the Cuttlefish image")
        #expect(try await rig.shell(app) == installed)
        try await rig.stop()

        // Reset Android erases the system's data alone.
        try await rig.choose(system)
        try await rig.start()
        try await expectMark("system", "on the system image again")
        try await rig.core.resetAndroid(client: rig.panel)
        if await rig.core.vm.status.state == .stopped { try await rig.start() } else { try await rig.waitUntilRunning() }
        try await expectMark("null", "after Reset Android")
        try await rig.stop()
        try await rig.choose(base)
        try await rig.start()
        try await expectMark("own", "on the Cuttlefish image after that reset")
        #expect(try await rig.shell(app) == installed)
        try await rig.stop()
    }
}
