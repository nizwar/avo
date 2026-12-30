import Foundation
import Testing
@testable import AvoDaemonCore

@Suite struct EngineMouseTests {
    @Test func theCommandCarriesMovementWheelAndButtons() {
        #expect(EngineMouse.command(dx: 12, dy: -7, buttons: 1) == "mouse 12 -7 0 0 1")
        #expect(EngineMouse.command(wheel: -1, hwheel: 2, buttons: 0) == "mouse 0 0 -1 2 0")
    }

    @Test func distancesAreWholeCountsWithinTheEnginesRange() {
        #expect(EngineMouse.distance(from: 10, to: 7) == -3)
        #expect(EngineMouse.distance(from: 0, to: 1e9) == 32767)
        #expect(EngineMouse.distance(from: 0, to: .nan) == 0)
        #expect(EngineMouse.distance(from: .infinity, to: 0) == 0)
    }

    @Test func thePortIsWhatLinuxCallsIt() {
        #expect(EngineMouse.port(of: "virtio23") == "virtio23/input0")
        #expect(MacState.inputDisplayCommand(port: "virtio23/input0", scanout: 2)
            == "su 1000 sh -c 'CLASSPATH=/data/local/tmp/avo-macstate.jar app_process / com.avodroid.macstate.Main input-display virtio23/input0 2'")
    }

    /// The scripts run against a /sys as the guest has it: a touchscreen
    /// with its driver on function 1 of its PCI device, and the gamepad and
    /// the mouse, unbound, on functions 0 and 1 of theirs.
    private struct Sys {
        let root = FileManager.default.temporaryDirectory.appending(path: "avo-mouse-sys-\(UInt32.random(in: 0...UInt32.max))")

        init() throws {
            try add("virtio3", function: "0000:00:05.1", device: "0x0012", name: "Avo Touchscreen 2")
            try add("virtio7", function: "0000:00:09.0", device: "0x0001", name: nil)
            try add("virtio8", function: "0000:00:0b.0", device: "0x0012", name: nil)
            try add("virtio9", function: "0000:00:0b.1", device: "0x0012", name: nil)
            try FileManager.default.createDirectory(at: root.appending(path: "sys/bus/virtio/drivers/virtio_input"), withIntermediateDirectories: true)
        }

        private func add(_ virtio: String, function: String, device: String, name: String?) throws {
            let files = FileManager.default
            let folder = root.appending(path: "sys/devices/pci0000:00/\(function)/\(virtio)")
            let bus = root.appending(path: "sys/bus/virtio/devices")
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try files.createDirectory(at: bus, withIntermediateDirectories: true)
            try Data("\(device)\n".utf8).write(to: folder.appending(path: "device"))
            try files.createSymbolicLink(at: bus.appending(path: virtio), withDestinationURL: folder)
            if let name { try bind(virtio, name: name) }
        }

        /// What the kernel does when the driver takes the device.
        func bind(_ virtio: String, name: String) throws {
            let files = FileManager.default
            let device = root.appending(path: "sys/bus/virtio/devices/\(virtio)").resolvingSymlinksInPath()
            let input = device.appending(path: "input/input\(virtio.dropFirst(6))")
            try files.createDirectory(at: device.appending(path: "driver"), withIntermediateDirectories: true)
            try files.createDirectory(at: input, withIntermediateDirectories: true)
            try Data("\(name)\n".utf8).write(to: input.appending(path: "name"))
            try files.createSymbolicLink(at: input.appending(path: "device"), withDestinationURL: device)
            let classes = root.appending(path: "sys/class/input")
            try files.createDirectory(at: classes, withIntermediateDirectories: true)
            try files.createSymbolicLink(at: classes.appending(path: input.lastPathComponent), withDestinationURL: input)
        }

        func run(_ script: String) throws -> String {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script.replacingOccurrences(of: "/sys/", with: root.path + "/sys/")]
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// The device last written to the driver's `file` (bind or unbind).
        func written(_ file: String) -> String? {
            (try? String(contentsOf: root.appending(path: "sys/bus/virtio/drivers/virtio_input/\(file)"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func theMouseIsFoundWithAndWithoutItsDriver() throws {
        let sys = try Sys()
        defer { sys.remove() }
        #expect(try sys.run(EngineMouse.findScript) == "virtio9")
        #expect(try sys.run(EngineMouse.attachScript("virtio9")) == "")
        #expect(sys.written("bind") == "virtio9")
        try sys.bind("virtio9", name: EngineMouse.name)
        #expect(try sys.run(EngineMouse.findScript) == "virtio9")
    }

    @Test func aMousePluggedInAlreadyIsLeftAlone() throws {
        let sys = try Sys()
        defer { sys.remove() }
        try sys.bind("virtio9", name: EngineMouse.name)
        _ = try sys.run(EngineMouse.attachScript("virtio9"))
        #expect(sys.written("bind") == nil)
        _ = try sys.run(EngineMouse.detachScript)
        #expect(sys.written("unbind") == "virtio9")
    }

    @Test func theGamepadIsPluggedInWithoutTheMouse() throws {
        let sys = try Sys()
        defer { sys.remove() }
        _ = try sys.run(EngineGamepad.attachScript)
        #expect(sys.written("bind") == "virtio8")
        try sys.bind("virtio8", name: "Xbox Wireless Controller")
        _ = try sys.run(EngineMouse.detachScript)
        #expect(sys.written("unbind") == nil, "no mouse to take out")
        _ = try sys.run(EngineGamepad.detachScript)
        #expect(sys.written("unbind") == "virtio8")
    }
}
