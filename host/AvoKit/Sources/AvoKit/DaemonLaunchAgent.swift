import Foundation

/// The Runtime Daemon's LaunchAgent as launchd reads it. The Control Panel
/// writes it to ~/Library/LaunchAgents and loads it (DaemonAgent in Avo.app).
///
/// The daemon starts at login unless Settings › General › "Start Avo at
/// login" is off. The agent stays in place either way: its Mach service is
/// how Avo, the Android apps and avoctl reach the daemon, and launchd starts
/// it for the first of them.
public enum DaemonLaunchAgent {
    public static let label = "\(AvoIdentifiers.prefix).daemon.agent"

    public static func plist(daemon: URL, app: String, startsAtLogin: Bool) -> [String: Any] {
        // Back after a crash or for an update (AppUpdate.daemonRestartExitStatus),
        // not after Quit Avo from its menu bar item.
        var keepAlive = ["SuccessfulExit": false]
        // SuccessfulExit alone starts the job as soon as it is loaded,
        // whatever RunAtLoad says; this holds it back until something asks for
        // the daemon, and from then on it is kept alive as above.
        if !startsAtLogin { keepAlive["AfterInitialDemand"] = true }
        return [
            "Label": label,
            "Program": daemon.path,
            "MachServices": [AvoIdentifiers.daemonMachService: true],
            "RunAtLoad": startsAtLogin,
            "KeepAlive": keepAlive,
            // Without it the daemon and the engine are held to utility QoS, and timers coalesce.
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "AssociatedBundleIdentifiers": [app],
        ]
    }

    // MARK: Start at login

    /// In the Control Panel's preferences. Missing means on, as before there
    /// was a choice.
    public static let startsAtLoginKey = "AvoStartsAtLogin"

    public static func startsAtLogin(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: startsAtLoginKey) as? Bool ?? true
    }
}
