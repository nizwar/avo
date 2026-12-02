import AvoADB
import AvoIO
import AvoKit
import AvoProtocol
import Foundation
import Synchronization
import Testing
@testable import AvoDaemonCore

/// avo-vmm's control socket: `ok` to every command but the ones it never
/// answers, as an engine stuck in one would.
private final class TestEngineSocket: Sendable {
    let path = FileManager.default.temporaryDirectory.appending(path: "avo-ctl-\(UInt32.random(in: 0...UInt32.max)).sock").path
    final class Count: Sendable {
        let value = Mutex(0)
    }

    let connections = Count()
    private let listener: Int32

    init(neverAnswers stuck: String? = nil, onCommand: @escaping @Sendable (String) -> Void = { _ in }) throws {
        listener = try UnixSocket.listen(path: path)
        let listener = self.listener
        let connections = self.connections
        Thread {
            while let fd = try? UnixSocket.accept(listener) {
                connections.value.withLock { $0 += 1 }
                Thread {
                    var line = Data()
                    var byte: UInt8 = 0
                    while read(fd, &byte, 1) == 1 {
                        guard byte == UInt8(ascii: "\n") else {
                            line.append(byte)
                            continue
                        }
                        let command = String(decoding: line, as: UTF8.self)
                        onCommand(command)
                        if command != stuck { _ = "ok\n".withCString { write(fd, $0, 3) } }
                        line.removeAll()
                    }
                    close(fd)
                }.start()
            }
        }.start()
    }

    deinit {
        close(listener)
        unlink(path)
    }
}

@Suite struct EngineControlTests {
    /// A command avo-vmm never answers ends in a timeout instead of holding
    /// every command after it, which go on over a new connection.
    @Test func aCommandTheEngineNeverAnswersDoesNotHoldTheOthers() async throws {
        let socket = try TestEngineSocket(neverAnswers: "pause")
        let control = EngineControl(socketPath: socket.path)
        try await control.send("shake")
        let stuck = Task { try await control.send("pause", timeout: .milliseconds(500)) }
        try await Task.sleep(for: .milliseconds(100))
        // Queued behind it, then answered over a new connection.
        let started = ContinuousClock.now
        try await control.send("resume")
        #expect(ContinuousClock.now - started < .seconds(3))
        // The user reads Android not responding; the log names the command.
        await #expect(throws: AvoError.guestUnavailable) { try await stuck.value }
        #expect(socket.connections.value.withLock { $0 } == 2)
        await control.close()
    }

    private func inputCommands(_ records: [InputRecord]) async throws -> [String] {
        let commands = Mutex<[String]>([])
        let socket = try TestEngineSocket { command in commands.withLock { $0.append(command) } }
        let control = EngineControl(socketPath: socket.path)
        let agent = HostAgent(engine: control, frames: FrameBridge { _ in }, adbKey: try ADBKey.generate()) { _ in
            throw IOError.closed
        }
        let (clientFD, agentFD) = try UnixSocket.pair()
        let client = FileDescriptorStream(fileDescriptor: clientFD)
        defer { client.close() }
        let serving = Task { await agent.serveInput(FileDescriptorStream(fileDescriptor: agentFD)) }
        try await client.write(Data(InputWire.preamble()))
        for record in records { try await client.write(Data(InputWire.encode(record))) }
        try #require(shutdown(clientFD, SHUT_WR) == 0)
        await serving.value
        await control.close()
        return commands.withLock { $0 }
    }

    @Test func closingTheInputChannelReleasesHeldPhysicalKeys() async throws {
        // EOF instead of the key-up normally sent by the window.
        let shiftA = KeyEvent(displayID: 0, action: .down, keyCode: 29, metaState: 0x41, scanCode: 30)
        let sent = try await inputCommands([.key(shiftA)])
        #expect(sent.filter { $0.hasPrefix("key 30 ") } == ["key 30 1", "key 30 0"])
        #expect(sent.filter { $0.hasPrefix("key 42 ") } == ["key 42 1", "key 42 0"])
    }

    @Test func physicalKeyboardReconcilesCapsLockBeforeTyping() async throws {
        func tap(_ key: UInt32, scan: UInt32, caps: Bool) -> [InputRecord] {
            [KeyAction.down, .up].map {
                .key(KeyEvent(displayID: 0, action: $0, keyCode: key, metaState: caps ? 0x100000 : 0, scanCode: scan))
            }
        }
        let capsOn = tap(115, scan: 58, caps: true)
        let capsOff = tap(115, scan: 58, caps: false)
        let upper = tap(29, scan: 30, caps: true)
        let lower = tap(29, scan: 30, caps: false)
        let inherited = upper + upper + lower
        let explicit = capsOn + upper + capsOn + capsOff + lower
        let literal: [InputRecord] = upper + [.text(displayID: 0, "a")]
        let sent = try await inputCommands(inherited + explicit + literal)
        let lock = ["key 58 1", "key 58 0"]
        let letter = ["key 30 1", "key 30 0"]
        let expectedInherited = lock + letter + letter + lock + letter
        let expectedExplicit = lock + letter + lock + letter
        #expect(sent.filter { $0.hasPrefix("key ") } == expectedInherited + expectedExplicit + lock + letter + lock + letter)
    }
}
