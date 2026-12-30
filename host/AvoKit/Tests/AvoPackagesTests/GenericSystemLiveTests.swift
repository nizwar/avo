import AvoKit
import Foundation
import Testing
@testable import AvoPackages

/// A real Generic System Image through the whole import. Off unless asked for:
///
///     AVO_GSI=<file> AVO_GSI_BASE=<Cuttlefish image folder> AVO_GSI_HOME=<empty folder> swift test --filter GenericSystemLiveTests
///
/// AVO_GSI_HOME stands in for the home folder and keeps the image it makes;
/// on the volume of AVO_GSI_BASE most of it takes no space.
@Suite struct GenericSystemLiveTests {
    static let file = ProcessInfo.processInfo.environment["AVO_GSI"]
    static let base = ProcessInfo.processInfo.environment["AVO_GSI_BASE"]
    static let home = ProcessInfo.processInfo.environment["AVO_GSI_HOME"]

    @Test(.enabled(if: file != nil && base != nil && home != nil)) func importsARealImage() async throws {
        let paths = AvoPaths(home: URL(filePath: Self.home!), temporaryDirectory: URL(filePath: Self.home!).appending(path: "tmp"))
        let store = AndroidImageStore(paths: paths)
        let installer = AndroidImageInstaller(store: store, client: AndroidBuildClient(source: .standard))
        let started = Date()
        guard case .system(let candidate) = try installer.choice(for: URL(filePath: Self.file!), override: Self.base) else {
            Issue.record("not taken for a system image")
            return
        }
        print("candidate after \(Date().timeIntervalSince(started)) s:", candidate)
        let image = try await installer.importSystem(candidate, override: Self.base) { _ in }
        print("installed after \(Date().timeIntervalSince(started)) s:", image)
        try store.verify(image)
        // What it calls itself, for `GenericSystemIdentity.name`.
        let part = paths.home.appending(path: "system.img")
        defer { try? FileManager.default.removeItem(at: part) }
        try SuperImage.extract("system_a", from: image.files.appending(path: "super.img"), to: part)
        let own = try AndroidFileSystem(AndroidDiskImage(url: part))
        for path in ["/system/build.prop", "/system/product/etc/build.prop", "/system/system_ext/etc/build.prop"] {
            let text = String(decoding: try own.contents(of: path) ?? [], as: UTF8.self)
            let lines = text.split(whereSeparator: \.isNewline).filter { $0.contains("lineage") || $0.contains("display.id") || $0.contains("flavor") || $0.contains("debuggable") || $0.contains("adb.secure") }
            print("properties of", path, lines)
        }
        print("skips", try GenericSystemImage.skippedPartitions(part), try own.names(in: "/system/system_ext/etc/init/config") ?? [], try own.exists("/system/xbin/su"))
        #expect(image.systemID == image.directory.lastPathComponent)
        let system = paths.home.appending(path: "vendor.img")
        defer { try? FileManager.default.removeItem(at: system) }
        // The Cuttlefish build's own partitions, unchanged in the new image.
        try SuperImage.extract("vendor_a", from: image.files.appending(path: "super.img"), to: system)
        let files = try AndroidFileSystem(AndroidDiskImage(url: system))
        #expect(try files.names(in: "/etc/selinux")?.contains("vendor_sepolicy.cil") == true)
        print("vendor:", try GenericSystemImage.inspect(system))
    }
}
