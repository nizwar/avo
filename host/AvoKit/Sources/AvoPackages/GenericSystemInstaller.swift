import AvoKit
import CryptoKit
import Foundation

/// A Generic System Image on this Mac, checked ("Use an Image on This Mac…").
public struct GenericSystemCandidate: Equatable, Sendable {
    /// What the user chose.
    public var source: URL
    var file: SystemImageFile
    /// What it is; nil for an archive that says so only once it is unpacked.
    public var identity: GenericSystemIdentity?
    /// The Cuttlefish image it will run on; nil: there is none here yet.
    public var base: AndroidImageSummary?
    /// Bytes of the system image, unpacked.
    public var size: Int64

    public var name: String { source.lastPathComponent }
    /// The Android version of the Cuttlefish image it needs, when `base` is nil.
    public var neededRelease: String { identity?.release.name ?? "Android \(GenericSystemIdentity.minimumSDK - 20)" }
}

/// What a file or folder the user chose holds.
public enum AndroidImageChoice: Equatable, Sendable {
    case image(AndroidImageCandidate)
    case system(GenericSystemCandidate)
}

extension AndroidImageInstaller {
    /// Checks a file or folder the user chose: a Cuttlefish image
    /// (`inspect`), or a Generic System Image as `.img`, `.zip`, `.gz` or
    /// `.xz`. Quick: an archive is unpacked, and checked again, only by
    /// `importSystem`.
    public func choice(for url: URL, minimumSDK: Int = AndroidBuildSource.standard.minimumSDK, override: String? = nil) throws -> AndroidImageChoice {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else {
            throw AndroidImageError.notAnImage(String(localized: "Avo can’t find \(url.lastPathComponent).", bundle: .avoKit))
        }
        let file: SystemImageFile
        if isFolder.boolValue {
            // An unpacked archive of Google's: system.img alone.
            let system = url.appending(path: "system.img")
            guard !CuttlefishImageFiles.isImage(url), FileManager.default.fileExists(atPath: system.path) else {
                return .image(try inspect(url, minimumSDK: minimumSDK))
            }
            file = try SystemImageFile.recognize(system)
        } else {
            if let archive = try? ZipArchive(url: url), CuttlefishImageFiles.required.contains(where: { $0 != "vbmeta.img" && archive.entry($0) != nil }) {
                return .image(try inspect(url, minimumSDK: minimumSDK))
            }
            file = try SystemImageFile.recognize(url)
        }
        var identity: GenericSystemIdentity?
        switch file {
        case .plain(let image):
            _ = try GenericSystemImage.inspect(image)
            identity = try GenericSystemIdentity.read(image)
        case .zip:
            identity = file.propertiesBeside.flatMap { GenericSystemIdentity(properties: $0) }
        case .gzip, .xz:
            break
        }
        if let problem = identity?.problem { throw AndroidImageError.notAnImage(problem) }
        let size = Int64(clamping: try file.unpackedSize())
        let base = store.base(for: identity?.release, override: override, tested: client.source.testedBuilds)
        if base == nil, let identity { try refuseNewer(identity, override: override) }
        return .system(GenericSystemCandidate(source: url, file: file, identity: identity, base: base, size: size))
    }

    /// A system newer than every Android Avo can offer has nothing to run on.
    private func refuseNewer(_ identity: GenericSystemIdentity, override: String?) throws {
        let newest = store.installed(override: override).filter { $0.system == nil }.compactMap(\.release).max { $0.sdk < $1.sdk }
        guard let newest, newest.sdk >= GenericSystemIdentity.minimumSDK, newest.sdk < identity.release.sdk else { return }
        throw AndroidImageError.notAnImage(Self.needsBase(identity.release.name))
    }

    static func needsBase(_ release: String) -> String {
        String(localized: "A system image needs a Cuttlefish image of the same Android version to run on, and there is no \(release) one on this Mac. Download \(release) first.", bundle: .avoKit)
    }

    /// Installs a Generic System Image: unpacks it, checks all of it, and
    /// makes an image of it with everything else from its Cuttlefish image,
    /// which stays as it is. The same file again is the image it made before,
    /// unless Avo adds other parts to it now.
    public func importSystem(_ candidate: GenericSystemCandidate, override: String? = nil, report: @escaping Report) async throws -> AndroidImageSummary {
        report(.preparing)
        guard candidate.base != nil else { throw AndroidImageError.notAnImage(Self.needsBase(candidate.neededRelease)) }
        // Unpacked beside the new super image, until that is made.
        let copies: Int64 = candidate.file.isPacked ? 2 : 1
        try checkSpace(needed: candidate.size * copies + Self.restOfSuper + Self.margin, for: store.root)
        report(.unpacking(0))
        let staging = try makeStaging()
        do {
            let store = self.store, tested = client.source.testedBuilds
            let (id, manifest) = try await Self.offload { cancelled in
                try Self.build(candidate, in: staging, store: store, override: override, tested: tested, cancelled: cancelled, report: report)
            }
            report(.finishing)
            let destination = store.root.appending(path: id, directoryHint: .isDirectory)
            if let existing = store.summary(of: destination), existing.system?.parts == GenericSystemParts.version, (try? store.verify(existing)) != nil {
                try? FileManager.default.removeItem(at: staging)
                return existing
            }
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: staging, to: destination)
            return store.summary(of: destination) ?? AndroidImageStore.summary(manifest, at: destination)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// What the vendor and module partitions of a Cuttlefish image take.
    static let restOfSuper: Int64 = 1 << 30

    /// `importSystem`'s work, in `staging`.
    private static func build(_ candidate: GenericSystemCandidate, in staging: URL, store: AndroidImageStore, override: String?, tested: [String],
                              cancelled: () -> Bool, report: Report) throws -> (String, CuttlefishImageManifest) {
        var reported = 0.0
        // Unpacking, putting together, checksums: about as long each.
        func progress(_ part: Double, _ done: Double) throws {
            if cancelled() { throw CancellationError() }
            let share = (part + min(done, 1)) / 3
            guard share - reported >= 0.005 else { return }
            reported = share
            report(.unpacking(share))
        }
        let total = Double(max(candidate.size, 1))
        let system: URL, digest: SHA256.Digest
        if case .plain(let url) = candidate.file {
            system = url
            var hasher = SHA256(), done = 0
            try candidate.file.unpack { chunk in
                hasher.update(data: chunk)
                done += chunk.count
                try progress(0, Double(done) / total)
            }
            digest = hasher.finalize()
        } else {
            system = staging.appending(path: "system.img")
            digest = try candidate.file.unpack(to: system) { try progress(0, Double($0) / total) }
        }
        _ = try GenericSystemImage.inspect(system)
        let identity = try GenericSystemIdentity.read(system)
        if let problem = identity.problem { throw AndroidImageError.notAnImage(problem) }
        // Its version may be known only now, and the images may have changed.
        guard let base = store.base(for: identity.release, override: override, tested: tested), let baseBuild = base.build else {
            throw AndroidImageError.notAnImage(needsBase(identity.release.name))
        }
        try store.verify(base)
        let hash = hex(digest)
        let id = AndroidImageStore.folderName(release: identity.release, build: identity.build, systemSHA256: hash)
        let folder = staging.appending(path: id, directoryHint: .isDirectory)
        try GenericSystemImage.makeImage(in: folder, base: base.files, system: system, emptied: GenericSystemImage.skippedPartitions(system)) {
            try progress(1, $0)
        }
        if candidate.file.isPacked { try FileManager.default.removeItem(at: system) }

        let names = CuttlefishImageFiles.all.filter { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }
        let bytes = Double(max(names.reduce(Int64(0)) { $0 + (size(of: folder.appending(path: $1)) ?? 0) }, 1))
        var hashed = 0.0
        var files: [CuttlefishImageManifest.File] = []
        var stamps = VerifiedFiles()
        for name in names {
            let url = folder.appending(path: name)
            var hasher = SHA256(), size: Int64 = 0
            try SystemImageFile.plain(url).unpack { chunk in
                hasher.update(data: chunk)
                size += Int64(chunk.count)
                hashed += Double(chunk.count)
                try progress(2, hashed / bytes)
            }
            let sum = hex(hasher.finalize())
            files.append(.init(name: name, sha256: sum, size: size))
            if let identity = FileIdentity(url) { stamps.files[name] = VerifiedFiles.Stamp(identity: identity, sha256: sum) }
        }
        let manifest = CuttlefishImageManifest(id: id, release: identity.release, build: identity.build, fingerprint: identity.fingerprint,
                                               origin: .imported(name: candidate.name), files: files,
                                               system: GenericSystem(name: identity.name, variant: identity.variant, baseBuild: baseBuild,
                                                                     parts: GenericSystemParts.version))
        try manifest.write(to: staging)
        stamps.save(staging)
        return (id, manifest)
    }
}
