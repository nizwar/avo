import AvoIO
import AvoTestSupport
import Foundation
import Synchronization
import Testing
@testable import AvoDaemonCore
@testable import AvoKit

struct InputMethodRoutingTests {
    @Test func onlyTheFocusedClientIdentifiesTheEditorDisplay() {
        let row = "  mCurClient=ClientState{c4ad1 mUid=10192 mPid=2637 mSelfReportedDisplayId=12}"
        #expect(HostAgent.inputMethodClientDisplayID(row, pid: 2637) == 12)
        #expect(HostAgent.inputMethodClientDisplayID(row, pid: 263) == nil)
        #expect(HostAgent.inputMethodClientDisplayID("mCurTokenDisplayId=0", pid: 2637) == nil)
    }

    @Test func anEditorWithoutAnInputBindingMustMatchTheCurrentWindow() {
        let client = "mCurClient=ClientState{c4ad1 mUid=10192 mPid=2637 mSelfReportedDisplayId=2}"
        let target = "targetWin=android.os.BinderProxy@abc [dev.editor] targetUserId=0 targetDisplayId=2 clientBindSeq=7"
        let dump = "\(target)\n\(client)\nmFocusedWindow=android.os.BinderProxy@abc"
        #expect(HostAgent.inputMethodClientDisplayID(dump, pid: nil, package: "dev.editor") == 2)
        #expect(HostAgent.inputMethodClientDisplayID(dump, pid: nil, package: "dev.other") == nil)
        #expect(HostAgent.inputMethodClientDisplayID(dump, pid: 263, package: "dev.editor") == nil)
        #expect(HostAgent.inputMethodClientDisplayID(dump + "\nmFocusedWindow=android.os.BinderProxy@def", pid: nil, package: "dev.editor") == nil)
        let moved = target.replacingOccurrences(of: "targetDisplayId=2", with: "targetDisplayId=12")
        #expect(HostAgent.inputMethodClientDisplayID(dump + "\n\(moved)", pid: nil, package: "dev.editor") == nil)
        #expect(HostAgent.inputMethodClientDisplayID(client, pid: nil, package: "dev.editor") == nil)
    }

    @Test func physicalKeysKeepLayoutAndModifierSides() {
        #expect(PhysicalKeyMapping.extraMacKeys[0x0a]?.scan == 86) // ISO extra key
        #expect(PhysicalKeyMapping.extraMacKeys[0x66]?.scan == 123 && PhysicalKeyMapping.extraMacKeys[0x68]?.scan == 122) // Eisu, Kana
        #expect(PhysicalKeyMapping.extraMacKeys[0x4c]?.scan == 96 && PhysicalKeyMapping.evdevCodes[66] == 28) // keypad and main Return
        #expect(AndroidKeys.linux[160] == 96 && AndroidKeys.linux[73] == 43) // fallback keypad Return and ordinary backslash
        #expect(AndroidKeys.modifiers(in: 0x02).map(\.linux) == [56])
        #expect(AndroidKeys.modifiers(in: 0x22).map(\.linux) == [100])
        #expect(AndroidKeys.modifiers(in: 0x32).map(\.linux) == [56, 100])
    }

    @Test(arguments: [true, false])
    func pasteUsesTheLatestSharedClipboard(sharing: Bool) async throws {
        let clipboard = PendingClipboard()
        let clipboardAtEdit = Mutex<[String]>([])
        let app = FakeBridgeAgent.app("dev.editor", label: "Editor")
        let harness = try Harness(apps: [app], configure: { $0.shareClipboard = sharing }, wrap: { base in
            ClipboardInputEngine(base: base) { copied in clipboardAtEdit.withLock { $0.append(copied) } }
        }, clipboard: clipboard)
        defer { harness.cleanUp() }
        await harness.core.start()
        let (shim, _) = await harness.connect(.shim(package: app.package))
        let request = OpenDisplayRequest(package: app.package, width: 800, height: 1000, dpi: 320)
        let display = try await harness.core.openDisplay(request, client: shim)
        clipboard.pending.withLock { $0 = "fresh copy" }
        let commit = AvoInputEdit(session: "editor", sequence: 1, action: .commit, text: "汉")
        await harness.core.editText(commit, display: display, client: shim)
        #expect(clipboard.pending.withLock { $0 } == "fresh copy")
        let paste = AvoInputEdit(session: "editor", sequence: 2, action: .keyDown, keyCode: 50, metaState: 0x3000)
        await harness.core.editText(paste, display: display, client: shim)
        #expect(clipboardAtEdit.withLock { $0 } == ["", sharing ? "fresh copy" : ""])
        #expect(clipboard.pending.withLock { $0 } == (sharing ? nil : "fresh copy"))
        clipboard.pending.withLock { $0 = "shortcut paste" }
        let (other, _) = await harness.connect(.shim(package: "dev.other"))
        await harness.core.sendKeyShortcut(50, metaState: 0x3000, display: display, client: other)
        #expect(clipboard.pending.withLock { $0 } == "shortcut paste" && clipboardAtEdit.withLock { $0.count } == 2)
        await harness.core.sendKeyShortcut(50, metaState: 0x3000, display: display, client: shim)
        #expect(clipboardAtEdit.withLock { $0.last } == (sharing ? "shortcut paste" : ""))
        #expect(clipboard.pending.withLock { $0 } == (sharing ? nil : "shortcut paste"))
    }

    @Test func onlyTheDisplayOwnerCanResumeAndroidByTyping() async throws {
        let app = FakeBridgeAgent.app("dev.editor", label: "Editor")
        let deliveries = Mutex(0)
        let harness = try Harness(apps: [app], wrap: { base in
            ClipboardInputEngine(base: base) { _ in deliveries.withLock { $0 += 1 } }
        })
        defer { harness.cleanUp() }
        await harness.core.start()
        let (shim, _) = await harness.connect(.shim(package: app.package))
        let (other, _) = await harness.connect(.shim(package: "dev.other"))
        let request = OpenDisplayRequest(package: app.package, width: 800, height: 1000, dpi: 320)
        let display = try await harness.core.openDisplay(request, client: shim)
        // Startup applies the frame-rate cap after syncing apps. Its control request
        // would wake Android independently of either window's input.
        try #require(await eventually {
            let caps = await harness.agent.requests { if case .setRefreshRate(let rate) = $0 { rate.fps } else { nil } }
            return !caps.isEmpty
        })

        let edit = AvoInputEdit(session: "editor", sequence: 1, action: .commit, text: "汉")
        try await harness.core.pauseFromMenuBar()
        await harness.core.editText(edit, display: display, client: other)
        #expect(await harness.core.status().state == .suspended)
        #expect(deliveries.withLock { $0 } == 0)
        await harness.core.editText(edit, display: display, client: shim)
        #expect(await harness.core.status().state == .running)
        #expect(deliveries.withLock { $0 } == 1)

        try await harness.core.pauseFromMenuBar()
        await harness.core.sendKeyShortcut(4, metaState: 0, display: display, client: other)
        #expect(await harness.core.status().state == .suspended)
        #expect(deliveries.withLock { $0 } == 1)
        await harness.core.sendKeyShortcut(4, metaState: 0, display: display, client: shim)
        #expect(await harness.core.status().state == .running)
        #expect(deliveries.withLock { $0 } == 2)
    }
}

private final class PendingClipboard: ClipboardBridge {
    let pending = Mutex<String?>(nil)
    func start(onChange: @escaping @Sendable (String) -> Void) {}
    func set(_ text: String) {}
    func takeChange() -> String? {
        pending.withLock { value in
            defer { value = nil }
            return value
        }
    }
}

/// Records the Android clipboard at the moment an edit reaches the engine.
private final class ClipboardInputEngine: AvoInputEngine, PausableEngine {
    let base: FakeEngine
    let onEdit: @Sendable (String) -> Void
    init(base: FakeEngine, onEdit: @escaping @Sendable (String) -> Void) {
        self.base = base
        self.onEdit = onEdit
    }
    let inputEditorUpdates = AsyncStream<(UInt32, AvoInputEditorState?)> { $0.finish() }
    var name: String { base.name }
    var exits: AsyncStream<EngineExit> { base.exits }
    func start(_ launch: EngineLaunch) async throws { try await base.start(launch) }
    func stop() async { await base.stop() }
    func snapshot(to url: URL) async throws { try await base.snapshot(to: url) }
    func connect(port: UInt32) async throws -> any ByteStream { try await base.connect(port: port) }
    func pause() async throws {}
    func resume(pausedFor: Duration) async throws {}
    func activity() async -> EngineActivity { EngineActivity(cpuTime: .zero) }
    func onUse(_ wake: @escaping @Sendable () async -> Void) {}
    func editText(_ edit: AvoInputEdit, display: UInt32) async {
        await recordClipboard()
    }
    func sendKeyShortcut(_ keyCode: UInt32, metaState: UInt32, display: UInt32) async {
        await recordClipboard()
    }
    private func recordClipboard() async {
        let copies = await base.agent.requests { if case .setClipboard(let clip) = $0 { clip.text } else { nil } }
        onEdit(copies.last ?? "")
    }
}
