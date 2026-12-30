import AvoKit
import Foundation

// Choosing the image Android starts with, and the data that goes with it. A
// Generic System Image has data of its own, so going to one, from one or
// between two changes both.

extension AndroidImageStore {
    /// Android starts with `image` from its next start, with the data that
    /// belongs to it, and then with the data `request` points at, if any.
    ///
    /// The image is chosen first, so that no start can pair the other Android
    /// with that data. When the data cannot change, `before` (the image chosen
    /// until now) comes back, with its own data, and the error is thrown.
    /// Except when Avo's background service does not answer: it brings the
    /// image's own data at the next start then (`DaemonCore.ensureRunning`).
    /// - gb: the size of a system image's storage when it has none yet.
    /// - changeData: the daemon's change of Android's storage.
    @MainActor
    public func use(_ image: AndroidImageSummary, data request: StorageChangeRequest? = nil, before: AndroidImageSummary?, gb: Int,
                    changeData: @MainActor (StorageChangeRequest) async throws -> Void) async throws {
        try select(image)
        // Android stops for it: its disks are the other data's afterwards.
        func follow() -> StorageChangeRequest { StorageChangeRequest(destination: nil, action: .followImage(gb: gb), stopAndroid: true) }
        do {
            if changesData(to: image) { try await changeData(follow()) }
            if let request { try await changeData(request) }
        } catch let error as AvoError where request == nil && error.isNoAnswer {
            return
        } catch {
            if let before, before.path != image.path {
                try? select(before)
                if changesData(to: before) { try? await changeData(follow()) }
            }
            throw error
        }
    }

    /// While Android starts with a Generic System Image: the newest Android
    /// that used the data of Android's own images, which waits where it was
    /// (nil: there is none, or it does not say).
    public func waitingData() -> AndroidRelease? {
        guard paths.dataSystem != nil else { return nil }
        let place = AndroidDataPlaces.load(paths)[nil].map { URL(filePath: $0.path, directoryHint: .isDirectory) } ?? paths.vm
        let waiting = AndroidDataFolder(place)
        guard FileManager.default.fileExists(atPath: waiting.dataDisk.path) else { return nil }
        return waiting.newestAndroid(manifest: try? AndroidDataManifest.load(from: place))?.release
    }
}

private extension AvoError {
    var isNoAnswer: Bool {
        switch self {
        case .daemonUnreachable, .timedOut: true
        default: false
        }
    }
}

extension GenericSystemCandidate {
    /// The Android to download for it when `base` is nil: of the version it
    /// is made for, the build Avo was tested with, else the newest.
    public func baseOffer(among offers: [AndroidImageOffer], tested: [String]) -> AndroidImageOffer? {
        let sdk = identity?.release.sdk ?? GenericSystemIdentity.minimumSDK
        let fitting = offers.filter { $0.release.sdk == sdk }
        return fitting.first { tested.contains($0.build) } ?? fitting.sorted(by: AndroidImageOffer.newestFirst).first
    }
}
