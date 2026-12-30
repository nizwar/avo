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
///     [AVO_DAEMON_SCRIPT=<shell commands, one a line>] swift test --filter GenericSystemDaemonLiveTests
///
/// Chooses the image as the Control Panel does, starts it, opens two app
/// windows, writes what they show to `<home>/shots`, runs the commands in
/// Android, and stops it.
@Suite struct GenericSystemDaemonLiveTests {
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

    @Test(.enabled(if: home != nil), .timeLimit(.minutes(8))) func startsAndShowsApps() async throws {
        let root = URL(filePath: Self.home!, directoryHint: .isDirectory)
        let paths = AvoPaths(home: root, temporaryDirectory: root.appending(path: "t"))
        try paths.createDirectories()
        let shots = root.appending(path: "shots", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        var config = VMConfig.recommended(for: .current())
        config.memoryMiB = 4096
        config.cpuCount = 4
        config.microphoneEnabled = false
        config.bluetoothEnabled = false
        config.shareLocation = false
        try config.save(to: paths.config)

        let store = AndroidImageStore(paths: paths)
        let image = try #require(store.installed().first { $0.directory.lastPathComponent == Self.environment["AVO_DAEMON_IMAGE"] })
        let key = try ADBKey.loadOrCreate(at: paths.adbKey)
        let engine = VMMEngine(executable: URL(filePath: Self.environment["AVO_DAEMON_ENGINE"]!), images: paths.images, adbKey: key)
        let core = DaemonCore(DaemonCore.Dependencies(
            paths: paths, engine: engine, adbKey: key, profiles: DeviceProfileCatalog(profiles: [.avo]), host: .current(),
            shortcuts: ShortcutManager(builder: nil, paths: paths), softwareVersion: "live",
            loadImage: { try CuttlefishImage.prepareStart(paths: paths, override: nil) }))
        await core.start()
        let screens = Screens()
        let frames = Task { for await delivery in engine.frames { screens.take(delivery) } }
        defer { frames.cancel() }
        let panel = UUID()
        _ = await core.register(panel, role: .controlPanel, proxy: ClientProxy(RecordingClient()))

        try store.select(image)
        if store.changesData(to: image) {
            try await core.changeStorageLocation(StorageChangeRequest(destination: nil, action: .followImage(gb: 32), stopAndroid: true), client: panel)
        }
        let began = ContinuousClock.now
        try await core.startVM(client: panel)
        while await core.vm.status.state != .running {
            let status = await core.vm.status
            try #require(status.state != .failed, "\(status)")
            try await Task.sleep(for: .milliseconds(500))
        }
        print("LIVE ready after \(ContinuousClock.now - began), data at \(paths.data.path)")

        let adb = ADBConnection(transport: try await engine.connect(port: HostAgent.adbPort), key: key, keyComment: "avo-live-test")
        _ = try await adb.connect(timeout: .seconds(20))
        func shell(_ command: String) async -> String {
            (try? await adb.shell(command).output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "(no answer)"
        }
        var displays: [UInt32] = []
        var owners: [UUID] = []
        for (package, size) in [("com.android.settings", (900, 1600)), ("com.android.deskclock", (1200, 900))] {
            let shim = UUID()
            _ = await core.register(shim, role: .shim(package: package), proxy: ClientProxy(RecordingClient()))
            do {
                owners.append(shim)
                displays.append(try await core.openDisplay(OpenDisplayRequest(package: package, width: UInt32(size.0), height: UInt32(size.1), dpi: 320), client: shim))
            } catch {
                print("LIVE \(package) did not open: \(error)")
            }
        }
        try await Task.sleep(for: .seconds(8))
        for id in displays { print("LIVE window \(id): \(screens.save(id, to: shots.appending(path: "\(image.directory.lastPathComponent)-\(id).png"))) frames") }
        for command in (Self.environment["AVO_DAEMON_SCRIPT"] ?? "").split(separator: "\n") {
            print("LIVE $ \(command)\n\(await shell(String(command)))")
        }
        // A tap on the second window's bottom right tab, as an App Shim sends it: Clock's Stopwatch.
        if displays.count == 2 {
            for action in [TouchAction.down, .up] {
                let touch = TouchEvent(displayID: displays[1], action: action, pointers: [TouchPointer(id: 0, x: 1050, y: 710, pressure: 1)])
                await core.sendInput(Data(try InputWire.encode(.touch(touch))), client: owners[1])
                try await Task.sleep(for: .milliseconds(80))
            }
            try await Task.sleep(for: .seconds(2))
            print("LIVE after a tap \(displays[1]): \(screens.save(displays[1], to: shots.appending(path: "\(image.directory.lastPathComponent)-tap.png"))) frames")
        }
        // To look around by hand: until `<home>/release` is there.
        if let seconds = Int(Self.environment["AVO_DAEMON_HOLD"] ?? "") {
            print("LIVE holding")
            let release = root.appending(path: "release")
            for _ in 0..<seconds where !FileManager.default.fileExists(atPath: release.path) { try await Task.sleep(for: .seconds(1)) }
            try? FileManager.default.removeItem(at: release)
            for id in displays { print("LIVE window \(id): \(screens.save(id, to: shots.appending(path: "\(image.directory.lastPathComponent)-\(id)-end.png"))) frames") }
        }
        await adb.close()
        let stopping = ContinuousClock.now
        try await core.stopVM(client: panel)
        print("LIVE stopped after \(ContinuousClock.now - stopping)")
        print("LIVE stopped: \(await core.vm.status.state)")
    }
}
