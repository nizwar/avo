import AvoKit
import Foundation
import os
import Security
import ServiceManagement

/// The Runtime Daemon as a LaunchAgent in ~/Library/LaunchAgents, which Avo
/// installs and updates itself.
///
/// Every Avo uses it, Developer ID–signed or not. Login Items (SMAppService)
/// pin the daemon to the code launchd saw when it was registered (a launch
/// constraint): for an ad hoc or development-signed Avo that is the daemon's
/// cdhash, so once Avo is replaced its new daemon is killed at launch
/// ("Launch Constraint Violation"); and a Login Item that registers again
/// after an update cannot wait for Android to stop, as `reload` does. A plain
/// LaunchAgent has no such pin, and every Avo update points it at the new
/// daemon. macOS lists it under Login Items › Allow in the Background, named
/// after Avo.
///
/// A daemon that runs is never stopped here: after an update it may hold
/// Android, which only the Control Panel can tell once connected
/// (ControlPanelModel.checkDaemonBuild). `install` says whether the loaded
/// agent is out of date; `reload` restarts it on this Avo's daemon.
enum DaemonAgent {
    static let label = DaemonLaunchAgent.label
    /// The agent of the builds before 0.3.0 Preview 2 (AvoIdentifiers.formerPrefix).
    /// It may hold Android when this Avo first opens, so it stays until
    /// Android stops: the Control Panel talks to its daemon under the former
    /// Mach service, and `reload` puts this build's agent in its place. Two
    /// agents never run at once (two daemons would share Android's data).
    static let legacyLabel = "\(AvoIdentifiers.formerPrefix).daemon.agent"
    /// Agents of hand setups from before Avo did this itself.
    static let formerLabels = ["\(AvoIdentifiers.prefix).daemon.release", "\(AvoIdentifiers.formerPrefix).daemon.release"]

    private static let logger = Logger(subsystem: AvoIdentifiers.logSubsystem, category: "DaemonAgent")

    static var plistURL: URL { launchAgents.appending(path: "\(label).plist") }
    private static var launchAgents: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents", directoryHint: .isDirectory)
    }
    private static var domain: String { "gui/\(getuid())" }

    static var daemonExecutable: URL {
        Bundle.main.bundleURL.appending(path: "Contents/Library/Helpers/AvoDaemon.app/Contents/MacOS/AvoDaemon")
    }

    /// The agent this Avo wants: its own daemon, at login as the user chose.
    private static func wantedPlist() -> [String: Any] {
        DaemonLaunchAgent.plist(daemon: daemonExecutable.resolvingSymlinksInPath(), app: Bundle.main.bundleIdentifier ?? AvoIdentifiers.app,
                                startsAtLogin: DaemonLaunchAgent.startsAtLogin())
    }

    /// Installs the agent, or points its plist at this Avo's daemon, and
    /// makes sure it runs. True when launchd still holds an older plist (an
    /// update changed it), or the legacy agent's daemon still runs Android:
    /// `reload(plistChanged: true)` loads this build's.
    static func install() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            if legacyHoldsAndroid() { return true }
            // Holding nothing, the legacy agent goes now, and so does a legacy
            // plist launchd has not loaded (it would load at the next login,
            // beside this build's agent).
            _ = retireLegacy()
            IdentifierMigration.finish()
            return installNow()
        }.value
    }

    /// Settings › General › Start Avo at login: chosen, and written into the
    /// agent's plist. launchd reads that at the next login, the only time the
    /// choice matters, so the loaded agent and its daemon (which may hold
    /// Android) stay as they are. False, with nothing changed, when the plist
    /// could not be written. An agent that is not installed yet gets the
    /// choice from `install`.
    static func setStartsAtLogin(_ on: Bool) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let before = DaemonLaunchAgent.startsAtLogin()
            UserDefaults.standard.set(on, forKey: DaemonLaunchAgent.startsAtLoginKey)
            guard FileManager.default.fileExists(atPath: plistURL.path) else { return true }
            if writePlist() != nil { return true }
            UserDefaults.standard.set(before, forKey: DaemonLaunchAgent.startsAtLoginKey)
            return false
        }.value
    }

    /// The legacy agent (`legacyLabel`) is loaded and its daemon runs
    /// Android: it serves `AvoIdentifiers.formerDaemonMachService` until
    /// Android stops.
    static func legacyAgentHoldsAndroid() async -> Bool {
        await Task.detached(priority: .userInitiated) { legacyHoldsAndroid() }.value
    }

    /// Login Items › Allow in the Background is off for Avo: launchd does not
    /// start the agent until the user turns it on.
    static func requiresApproval() -> Bool {
        SMAppService.statusForLegacyPlist(at: plistURL) == .requiresApproval
    }

    /// The agent's daemon runs (and may hold Android). launchctl prints a
    /// running job's `pid`.
    static func isRunning() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            launchctlOutput(["print", "\(domain)/\(label)"]).split(separator: "\n").contains { $0.hasPrefix("\tpid = ") }
        }.value
    }

    /// Starts the daemon again on this Avo's build: the agent loaded again
    /// from its plist (`plistChanged`), else its process restarted. Only
    /// while Android holds nothing: the old daemon takes Android with it.
    static func reload(plistChanged: Bool) async {
        await Task.detached(priority: .userInitiated) {
            if retireLegacy() {
                IdentifierMigration.finish()
                _ = installNow()
            } else if plistChanged {
                _ = launchctl(["bootout", "\(domain)/\(label)"])
                bootstrap()
            } else if launchctl(["kickstart", "-k", "\(domain)/\(label)"]) != 0 {
                bootstrap()
            }
            logger.notice("daemon agent restarted on this Avo")
        }.value
    }

    private static func legacyLoaded() -> Bool {
        launchctl(["print", "\(domain)/\(legacyLabel)"]) == 0
    }

    /// Only a legacy daemon that runs Android's engine has anything to keep.
    /// A loaded legacy agent may not even start: launchd holds a background
    /// item to the signature it first saw ("Unable to get updated LWCR"), so
    /// an ad hoc Avo's job cannot start a Developer ID daemon, and that job
    /// must go at once, not wait for an Android that is not there.
    private static func legacyHoldsAndroid() -> Bool {
        guard legacyLoaded() else { return false }
        let pgrep = Process()
        pgrep.executableURL = URL(filePath: "/usr/bin/pgrep")
        pgrep.arguments = ["-x", "avo-vmm"]
        pgrep.standardOutput = FileHandle.nullDevice
        pgrep.standardError = FileHandle.nullDevice
        do {
            try pgrep.run()
        } catch {
            return true
        }
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    /// Unloads the legacy agent and removes its plist (false when there is
    /// none), waiting until launchd has let go of it, its daemon with it.
    private static func retireLegacy() -> Bool {
        let plist = launchAgents.appending(path: "\(legacyLabel).plist")
        let loaded = legacyLoaded()
        guard loaded || FileManager.default.fileExists(atPath: plist.path) else { return false }
        if loaded {
            _ = launchctl(["bootout", "\(domain)/\(legacyLabel)"])
            for _ in 0..<40 where legacyLoaded() { Thread.sleep(forTimeInterval: 0.25) }
        }
        try? FileManager.default.removeItem(at: plist)
        logger.notice("the agent of an Avo from before com.avodroid gave way to this build's")
        return true
    }

    private static func installNow() -> Bool {
        for former in formerLabels {
            _ = launchctl(["bootout", "\(domain)/\(former)"])
            try? FileManager.default.removeItem(at: launchAgents.appending(path: "\(former).plist"))
        }
        guard let changed = writePlist() else { return false }
        guard launchctl(["print", "\(domain)/\(label)"]) == 0 else {
            bootstrap()
            return false
        }
        // Loaded: start it if it is not running (Quit Avo from the menu bar stops it).
        _ = launchctl(["kickstart", "\(domain)/\(label)"])
        return changed
    }

    /// Writes the wanted plist unless it is there already. True when it
    /// changed, nil when it could not be written.
    private static func writePlist() -> Bool? {
        let wanted = wantedPlist()
        let current = (try? Data(contentsOf: plistURL)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? NSDictionary
        }
        guard current != (wanted as NSDictionary) else { return false }
        do {
            try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: wanted, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            return true
        } catch {
            logger.error("cannot write \(plistURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Loads the agent and starts its daemon, which an agent that does not
    /// start at login leaves to the first who asks.
    private static func bootstrap() {
        // launchd finishes a bootout in the background: the bootstrap waits for it.
        var status: Int32 = -1
        for attempt in 0..<20 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.25) }
            status = launchctl(["bootstrap", domain, plistURL.path])
            if status == 0 { break }
        }
        if status == 0 {
            _ = launchctl(["kickstart", "\(domain)/\(label)"])
            logger.notice("daemon agent loaded")
        } else {
            logger.error("launchctl bootstrap \(label, privacy: .public) failed: \(status)")
        }
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// What launchctl prints for `arguments` (empty when it fails).
    private static func launchctlOutput(_ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : ""
    }
}
