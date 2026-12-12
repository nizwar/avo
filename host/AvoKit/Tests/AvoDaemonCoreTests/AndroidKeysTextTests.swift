import Testing
@testable import AvoDaemonCore

/// Which strings the guest's US keyboard layout can type as keystrokes.
struct AndroidKeysTextTests {
    @Test(arguments: ["n", "i", " ", "1", "Hello, world! 42"])
    func usKeyboardCharactersCanBeTypedAsKeys(_ text: String) {
        #expect(AndroidKeys.canTypeAsKeys(text))
    }

    @Test(arguments: ["你好", "AI助手 2.0", "你OK好", "é", "こんにちは", "안녕", "a🥑b"])
    func oneUnmappedCharacterPreventsTypingTheStringAsKeys(_ text: String) {
        #expect(!AndroidKeys.canTypeAsKeys(text))
    }
}
