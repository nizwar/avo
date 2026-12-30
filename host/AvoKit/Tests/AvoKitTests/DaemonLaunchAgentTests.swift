import Foundation
import Testing
@testable import AvoKit

@Suite struct DaemonLaunchAgentTests {
    static let daemon = URL(filePath: "/Applications/Avo.app/Contents/Library/Helpers/AvoDaemon.app/Contents/MacOS/AvoDaemon")

    static func plist(startsAtLogin: Bool) -> [String: Any] {
        DaemonLaunchAgent.plist(daemon: daemon, app: AvoIdentifiers.app, startsAtLogin: startsAtLogin)
    }

    /// The agent of the builds before the setting (up to 1.1.2): one that
    /// differed would count as changed, and be loaded again, after the update.
    @Test func startingAtLoginIsTheAgentAvoAlwaysHad() {
        let former: [String: Any] = [
            "Label": "com.avodroid.daemon.agent",
            "Program": Self.daemon.path,
            "MachServices": ["com.avodroid.daemon": true],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "AssociatedBundleIdentifiers": ["com.avodroid.emulator"],
        ]
        #expect(Self.plist(startsAtLogin: true) as NSDictionary == former as NSDictionary)
    }

    @Test func withoutLoginLaunchdWaitsUntilSomethingAsksForTheDaemon() {
        let plist = Self.plist(startsAtLogin: false)
        #expect(plist["RunAtLoad"] as? Bool == false)
        // Still back after a crash and after an update's exit.
        #expect(plist["KeepAlive"] as? [String: Bool] == ["SuccessfulExit": false, "AfterInitialDemand": true])
        // Nothing else changes: apps still reach the daemon by its service.
        var rest = plist as NSDictionary as! [String: Any], former = Self.plist(startsAtLogin: true)
        for key in ["RunAtLoad", "KeepAlive"] {
            rest[key] = nil
            former[key] = nil
        }
        #expect(rest as NSDictionary == former as NSDictionary)
    }

    /// `DaemonAgent` compares the plist on disk with the one it wants.
    @Test(arguments: [true, false]) func aWrittenPlistReadsBackTheSame(startsAtLogin: Bool) throws {
        let plist = Self.plist(startsAtLogin: startsAtLogin)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        #expect(try PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary == plist as NSDictionary)
    }

    @Test func avoStartsAtLoginUntilTheUserTurnsItOff() throws {
        let suite = "avo-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(DaemonLaunchAgent.startsAtLogin(in: defaults))
        defaults.set(false, forKey: DaemonLaunchAgent.startsAtLoginKey)
        #expect(!DaemonLaunchAgent.startsAtLogin(in: defaults))
        defaults.set(true, forKey: DaemonLaunchAgent.startsAtLoginKey)
        #expect(DaemonLaunchAgent.startsAtLogin(in: defaults))
    }
}
