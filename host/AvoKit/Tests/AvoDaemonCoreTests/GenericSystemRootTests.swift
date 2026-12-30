import Foundation
import AvoKit
import AvoPackages
import Testing
@testable import AvoDaemonCore

/// The daemon in an Android without `su`: a Generic System Image (docs/gsi.md).
@Suite struct GenericSystemRootTests {
    @Test func rootCommandsRunAsTheShellUserWithoutSu() {
        #expect(HostAgent.rootCommand("reboot -p", hasRoot: true) == "su 0 sh -c 'reboot -p'")
        #expect(HostAgent.rootCommand("reboot -p", hasRoot: false) == "sh -c 'reboot -p'")
        #expect(MacState.asShell(MacState.inputDisplayCommand(port: "virtio25/input0", scanout: 1))
            == "CLASSPATH=/data/local/tmp/avo-macstate.jar app_process / com.avodroid.macstate.Main input-display virtio25/input0 1")
        #expect(MacState.asShell(MacState.audioFocusCommand)
            == "CLASSPATH=/data/local/tmp/avo-macstate.jar app_process / com.avodroid.macstate.Main audiofocus")
        // One that never needed it stays as it is.
        #expect(MacState.asShell(MacState.focusDisplayCommand(3)) == MacState.focusDisplayCommand(3))
    }

    @Test func inputDevicesAreFoundByName() {
        // `dumpsys input` of LineageOS 24, shortened.
        let dump = """
        Event Hub State:
          Devices:
            6: Avo Touch Screen 1
              Classes: TOUCH | TOUCH_MT | EXTERNAL
              Path: /dev/input/event2
              Location: virtio25/input0
            13: Avo Touch Screen 15
              Location: virtio39/input0
            7: Avo Mouse
              Location: virtio46/input0
            -1: Virtual
              Location:
        Input Reader State:
          Device 14: Avo Mouse
        """
        #expect(HostAgent.inputPort(of: "Avo Touch Screen 1", in: dump) == "virtio25/input0")
        #expect(HostAgent.inputPort(of: "Avo Touch Screen 15", in: dump) == "virtio39/input0")
        #expect(HostAgent.inputPort(of: "Avo Mouse", in: dump) == "virtio46/input0")
        #expect(HostAgent.inputPort(of: "Avo Touch Screen 5", in: dump) == nil)
        #expect(HostAgent.inputPort(of: "Virtual", in: dump) == nil)
        // A name goes into a command: nothing else gets through.
        #expect(HostAgent.inputPort(of: "Avo Mouse", in: "7: Avo Mouse\nLocation: a'; reboot #") == nil)
    }

    @Test func volumeKeysTakeAsManyStepsAsNeeded() {
        #expect(HostAgent.volumeKeysCommand(from: 5, to: 8) == "input keyevent 24 24 24")
        #expect(HostAgent.volumeKeysCommand(from: 5, to: 3) == "input keyevent 25 25")
    }

    @Test func setupWizardIsFoundAndNothingElse() {
        // LineageOS 24, before its wizard ran.
        let output = """
        3 activities found:
          Activity #0:
            priority=9 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
            org.lineageos.setupwizard/.SetupWizardActivity
          Activity #1:
            priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
            com.android.launcher3/.uioverrides.QuickstepLauncher
          Activity #2:
            priority=-1000 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true
            com.android.settings/.FallbackHome
        """
        #expect(HostAgent.setupWizard(from: output) == "org.lineageos.setupwizard")
        #expect(HostAgent.setupWizard(from: output.replacingOccurrences(of: "priority=9 ", with: "priority=0 ")) == nil)
        #expect(HostAgent.setupWizard(from: "No activities found") == nil)
        #expect(HostAgent.setupWizard(from: "priority=9 x\na;reboot/.X") == nil)
    }

    /// What only a Generic System Image gets: the renderer's guard against
    /// the guest driver's deadlock, an enforcing SELinux, and adbd.
    @Test func onlyGenericSystemsStartDifferently() {
        let folder = URL(filePath: "/img", directoryHint: .isDirectory)
        let own = AndroidImage(schema: 1, version: "cuttlefish-1", sdk: 37, kernel: "", initrd: nil, partitions: [],
                               overlayStock: "", overlayRooted: "", files: [])
        var generic = own
        generic.system = GenericSystem(name: "LineageOS 24.0", variant: "userdebug", baseBuild: "1")
        #expect(VMMEngine.environment(for: own, own: ["HOME": "/x"]) == nil)
        #expect(VMMEngine.environment(for: generic, own: ["HOME": "/x"]) == ["HOME": "/x", "AVO_GFXSTREAM_SEQNO_SKIP_MS": "150"])
        #expect(VMMEngine.environment(for: generic, own: ["AVO_GFXSTREAM_SEQNO_SKIP_MS": "0"]) == ["AVO_GFXSTREAM_SEQNO_SKIP_MS": "0"])
        #expect(VMMEngine.genericSystemProperties(own) == "")
        #expect(VMMEngine.genericSystemProperties(generic) == "ro.debuggable=1\nro.adb.secure=0\n")
        func arguments(_ image: AndroidImage) -> [String] {
            VMMEngine.arguments(images: folder, launch: EngineLaunch(config: VMConfig(), paths: AvoPaths(home: folder), image: image, bootConfigDisk: URL(filePath: "/c")))
        }
        #expect(!arguments(own).contains("--selinux-enforcing"))
        #expect(arguments(generic).contains("--selinux-enforcing"))
    }
}
