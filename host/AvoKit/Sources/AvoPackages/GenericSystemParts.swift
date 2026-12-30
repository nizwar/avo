import Foundation

/// What Avo adds for a Generic System Image, in the odm partition of the
/// super image it makes for it.
///
/// Avo's own images get the same two things while Android runs, with root
/// (HostAgent): a resource overlay, and edited audio files bound over the
/// image's. A GSI often has no root, and its SELinux policy keeps the audio
/// HAL from files in /data. The odm partition is where Android looks for a
/// device's own additions: the Cuttlefish build has next to nothing in it, and
/// nothing of the GSI or of the Cuttlefish image itself changes.
enum GenericSystemParts {
    /// Goes up with every change of what `odm` adds, so that importing a
    /// file again brings it to an image made before.
    static let version = 1

    /// The odm partition of the Cuttlefish image `base` with Avo's additions.
    static func odm(base: URL) throws -> Data {
        let superImage = base.appending(path: "super.img")
        guard let odm = try SuperImage.partition("odm_a", of: superImage) else {
            throw AndroidImageError.notAnImage("\(base.lastPathComponent): no odm partition")
        }
        var files = [EROFSAdditions.File(path: "/overlay/AvoDisplays.apk", contents: Data(base64Encoded: DisplaysOverlay.apk)!,
                                         label: "u:object_r:vendor_overlay_file:s0")]
        // An audio configuration Avo cannot read or does not know: Android
        // plays with it as it is (only streams that skip the mixer are silent).
        if let vendor = try SuperImage.partition("vendor_a", of: superImage),
           let audio = try? audioConfiguration(vendor: AndroidFileSystem(vendor), odm: AndroidFileSystem(odm)) {
            files += audio
        }
        return try EROFSAdditions.adding(files, to: odm)
    }

    static let audioFile = "audio_policy_configuration.xml"

    /// The audio HAL takes `audio_policy_configuration.xml` from /odm/etc
    /// before /vendor/etc. This one is the vendor's, with the modules it
    /// includes edited (`GuestAudioPolicy`) beside it, and the rest taken from
    /// where they are. None when there is nothing to edit.
    static func audioConfiguration(vendor: AndroidFileSystem, odm: AndroidFileSystem) throws -> [EROFSAdditions.File] {
        func text(_ name: String) throws -> String? {
            try vendor.contents(of: "/etc/" + name).map { String(decoding: $0, as: UTF8.self) }
        }
        guard try !odm.exists("/etc/" + audioFile), var main = try text(audioFile) else { return [] }
        var edited: [String: String] = [:]
        for match in main.matches(of: #/<xi:include\s+href="([^"\/]+)"/#).reversed() {
            let name = String(match.1)
            if let module = try text(name).flatMap(GuestAudioPolicy.adjusted) {
                edited[name] = module
            } else {
                main.replaceSubrange(match.1.startIndex..<match.1.endIndex, with: "/vendor/etc/" + name)
            }
        }
        if let adjusted = GuestAudioPolicy.adjusted(main) { main = adjusted } else if edited.isEmpty { return [] }
        edited[audioFile] = main
        return edited.sorted { $0.key < $1.key }.map {
            EROFSAdditions.File(path: "/etc/" + $0.key, contents: Data($0.value.utf8), label: "u:object_r:vendor_configs_file:s0")
        }
    }
}
