import AvoKit
import Foundation

/// What a Generic System Image says it is, read from its `build.prop` (or,
/// where its file system keeps that compressed, from its signature's footer).
public struct GenericSystemIdentity: Equatable, Sendable {
    public var release: AndroidRelease
    /// `ro.system.build.version.incremental`.
    public var build: String
    public var fingerprint: String
    /// `user`, `userdebug` or `eng`.
    public var variant: String
    /// `LineageOS 24.0`, or `Android 17 GSI`.
    public var name: String
    /// What it runs on, by its first program (nil: that could not be read).
    var processor: Processor?

    enum Processor: Equatable, Sendable {
        case arm64, arm32, x86
        case other(Int)

        /// From the first bytes of an ELF file.
        init?(elf: [UInt8]) {
            guard elf.count >= 20, elf[0..<4].elementsEqual([0x7F, 0x45, 0x4C, 0x46]) else { return nil }
            self = switch elf.u16(18) {
            case 0xB7: .arm64
            case 0x28: .arm32
            case 0x03, 0x3E: .x86
            case let machine: .other(Int(machine))
            }
        }
    }

    /// Android 17: the oldest whose system partition Avo tried on a
    /// Cuttlefish build of the same version.
    public static let minimumSDK = 37

    /// From `build.prop`'s text (and that of the product, which a project may
    /// put its own name in); nil when it does not say.
    init?(properties text: String, product: String = "") {
        let properties = BuildProperties(text)
        func value(_ name: String) -> String? { properties["ro.system.build." + name] ?? properties["ro.build." + name] }
        guard let version = value("version.release_or_codename") ?? value("version.release"),
              let sdk = value("version.sdk").flatMap({ Int($0) }) else { return nil }
        release = AndroidRelease(version: version, sdk: sdk, sdkFull: value("version.sdk_full"),
                                 securityPatch: properties["ro.build.version.security_patch"], buildTag: value("id"))
        build = value("version.incremental") ?? value("id") ?? "local"
        fingerprint = value("fingerprint") ?? ""
        variant = value("type") ?? "user"
        name = Self.name(properties["ro.lineage.build.version"] == nil ? BuildProperties(product) : properties, release: release)
    }

    /// From the properties of the vbmeta image a signed partition ends with.
    init?(signature properties: [(String, String)]) {
        let values = Dictionary(properties, uniquingKeysWith: { first, _ in first })
        guard let text = values["com.android.build.system.fingerprint"], let print = CuttlefishImageIdentity.Fingerprint(text),
              let sdk = AndroidRelease.sdk(forVersion: print.release) else { return nil }
        release = AndroidRelease(version: print.release, sdk: sdk, securityPatch: values["com.android.build.system.security_patch"],
                                 buildTag: print.buildTag)
        build = print.incremental
        fingerprint = text
        variant = print.variant
        name = String(localized: "\(release.name) GSI", bundle: .avoKit)
        if print.product.contains("x86") || print.device.contains("x86") { processor = .x86 }
    }

    /// The project's own name where it gives one.
    private static func name(_ properties: BuildProperties, release: AndroidRelease) -> String {
        if let version = properties["ro.lineage.build.version"] { return "LineageOS \(version)" }
        return String(localized: "\(release.name) GSI", bundle: .avoKit)
    }

    /// Reads the system image at `url`, whole and unpacked.
    static func read(_ url: URL) throws -> GenericSystemIdentity {
        let image = try AndroidDiskImage(url: url)
        do {
            let files = try AndroidFileSystem(image)
            do {
                let product = (try? files.contents(of: "/system/product/etc/build.prop")) ?? []
                guard let data = try files.contents(of: "/system/build.prop"),
                      var identity = GenericSystemIdentity(properties: String(decoding: data, as: UTF8.self),
                                                           product: String(decoding: product, as: UTF8.self)) else {
                    throw AndroidImageError.notAnImage(String(localized: "It’s not a Generic System Image: it doesn’t say which Android it is.", bundle: .avoKit))
                }
                identity.processor = try files.contents(of: "/system/bin/init", limit: 64).flatMap(Processor.init(elf:))
                return identity
            } catch AndroidFileSystemError.compressed {
                guard let identity = try signature(of: image).flatMap(GenericSystemIdentity.init(signature:)) else {
                    throw AndroidImageError.notAnImage(String(localized: "Avo can’t read which Android this image is: its files are compressed (EROFS) and it isn’t signed. Use the ext4 version of it.", bundle: .avoKit))
                }
                return identity
            }
        } catch is AndroidFileSystemError {
            throw AndroidImageError.notAnImage(damaged)
        }
    }

    static var damaged: String { String(localized: "The system image is damaged or incomplete. Download it again.", bundle: .avoKit) }

    /// The properties in the vbmeta image an AVB footer points at.
    private static func signature(of image: AndroidDiskImage) throws -> [(String, String)]? {
        guard image.size >= 4096 else { return nil }
        let footer = try image.read(at: image.size - 64, count: 64)
        guard footer[0..<4].elementsEqual("AVBf".utf8) else { return nil }
        func u64(_ at: Int) -> UInt64 { footer[at..<at + 8].reduce(0) { $0 << 8 | UInt64($1) } }
        let offset = u64(20), size = u64(28)
        guard size <= 1 << 20, offset <= image.size, size <= image.size - offset else { return nil }
        return try? AVBProperties.parse(Data(image.read(at: offset, count: Int(size))))
    }

    /// Why Avo does not start it (nil: it may).
    public var problem: String? {
        switch processor {
        case .x86?:
            return String(localized: "This image is for Intel and AMD processors (x86). This Mac needs an arm64 image.", bundle: .avoKit)
        case .arm32?:
            return String(localized: "This image is for 32-bit ARM processors, which Apple silicon can’t run. Use the arm64 version of it.", bundle: .avoKit)
        case .other?:
            return String(localized: "This image is for another kind of processor. This Mac needs an arm64 image.", bundle: .avoKit)
        case .arm64?, nil:
            break
        }
        if release.sdk < Self.minimumSDK {
            return String(localized: "It’s \(release.name). Avo starts system images of Android \(String(Self.minimumSDK - 20)) and newer.", bundle: .avoKit)
        }
        return nil
    }
}

extension AndroidImageStore {
    /// The Cuttlefish image a Generic System Image of `release` runs on: one
    /// of the same Android version, the build Avo was tested with first, then
    /// the one Android starts with, then the newest (nil: none is here).
    /// `release` nil: its version is not known before it is unpacked.
    func base(for release: AndroidRelease?, override: String?, tested: [String]) -> AndroidImageSummary? {
        let fitting = installed(override: override).filter { image in
            guard image.system == nil, let sdk = image.release?.sdk, sdk >= GenericSystemIdentity.minimumSDK else { return false }
            return (release.map { $0.sdk == sdk } ?? true) && CuttlefishImageFiles.isImage(image.files)
        }
        let current = imageForBoot(override: override)?.path
        return fitting.first { tested.contains($0.build ?? "") } ?? fitting.first { $0.path == current } ?? fitting.first
    }
}
