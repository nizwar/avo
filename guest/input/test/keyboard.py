"""Device-side integration of the signed Avo Input APK with real Android editors."""
import argparse
import contextlib
import json
import re
import socket
import struct
import subprocess
import time

parser = argparse.ArgumentParser()
parser.add_argument("adb")
parser.add_argument("display", type=int)
parser.add_argument("--android-keyboard", action="store_true")
options = parser.parse_args()
package = "com.avodroid.tests.input"
uri = "content://com.avodroid.input.editor"
private_clip = "content://" + package + ".files/item"


def adb(*args):
    return subprocess.check_output([options.adb, *args], text=True).strip()


def shell(command):
    return adb("shell", command)


def wait_file(name):
    shell(f"for i in $(seq 1 100); do run-as {package} test -f files/{name} && exit 0; sleep .05; done; exit 1")


def busy_editor():
    shell(f"run-as {package} rm -f files/busy; am broadcast --async -a {package}.BUSY -p {package}")
    wait_file("busy")


@contextlib.contextmanager
def editor_batch(web=False):
    action = f"am broadcast --receiver-foreground -a {package}.BATCH -p {package}"
    if web:
        shell(f"run-as {package} rm -f files/batched files/ended")
    shell(action + " --ez begin true")
    if web:
        wait_file("batched")
    try:
        yield
    finally:
        if web:
            shell(f"run-as {package} rm -f files/batched")
        shell(action + " --ez begin false")
        if web:
            wait_file("batched")


def editor(web=False, clip="text", password=False, unknown_selection=False, no_learning=False, max_length=0,
           two_fields=False, range_editor=None, all_caps=False):
    shell(f"am force-stop {package}; run-as {package} rm -f files/ready files/page files/result")
    range_option = f" --es rangeEditor {range_editor}" if range_editor else ""
    shell(f"am start -W --display {options.display} -n {package}/.EditorActivity --ez web {str(web).lower()} "
          f"--es clip {clip} --ez password {str(password).lower()} --ez unknownSelection {str(unknown_selection).lower()} "
          f"--ez noLearning {str(no_learning).lower()} --ei maxLength {max_length} "
          f"--ez twoFields {str(two_fields).lower()} --ez allCaps {str(all_caps).lower()}{range_option}")
    wait_file("ready")
    if web:
        wait_file("page")


def expect(text, clip, pastes=0):
    for _ in range(15):
        shell(f"run-as {package} rm -f files/result; am broadcast --receiver-foreground -a {package}.READ -p {package}")
        wait_file("result")
        value = shell(f"run-as {package} cat files/result")
        if value == f"{text}|{clip}|{pastes}|false":
            return
        time.sleep(.05)
    raise AssertionError((text, clip, pastes, value))


class AvoInputClient:
    def __init__(self, stream):
        self.stream = stream
        self.session = None
        self.sequence = 0
        self.state = {}

    def read(self, include_cursor=False):
        while True:
            length, = struct.unpack(">I", self.stream.read(4))
            msg = json.loads(self.stream.read(length))
            if msg["kind"] != "cursor":
                break
            if msg["session"] == self.state.get("session") and msg["generation"] == self.state["generation"]:
                self.state["cursorAnchor"] = msg.get("cursorAnchor")
                if include_cursor:
                    return self.state
        if msg.get("privateEditor"):
            assert "text" not in msg and "offset" not in msg
        if msg["kind"] == "state" and msg["session"] == self.session:
            self.state = msg
        return msg

    def send(self, **values):
        body = json.dumps(dict(session=self.session, **values), ensure_ascii=False).encode()
        self.stream.write(struct.pack(">I", len(body)) + body)
        self.stream.flush()

    def attach(self, replacing=None):
        self.session = None
        pid = int(shell(f"pidof -s {package}"))
        while True:
            msg = self.read()
            if replacing and msg["kind"] == "focus":
                assert msg.get("session") and msg["session"] != replacing, msg
            if msg["kind"] == "focus" and (msg.get("pid") == pid or msg.get("package") == package):
                self.session = msg["session"]
                self.sequence = 0
                self.send(action="attach")
            if msg["kind"] == "state" and msg["session"] == self.session:
                return msg

    def edit(self, action, **args):
        if "from" in args and "basis" not in args:
            state = self.context(self.state)
            args["basis"] = {key: state[key] for key in ("generation", "start", "end", "text", "offset")}
        self.sequence += 1
        self.send(action=action, sequence=self.sequence, **args)
        while True:
            msg = self.read()
            if msg.get("session") == self.session and msg.get("ack") == self.sequence:
                return msg

    def context(self, state):
        while state.get("session") != self.session or state.get("ack") != self.sequence or "text" not in state:
            state = self.read()
        return state

    def cursor_rect(self, state):
        while state.get("session") != self.session or not state.get("cursorAnchor"):
            state = self.read(include_cursor=True)
        return state["cursorAnchor"]["rect"]


@contextlib.contextmanager
def connection():
    result = shell(f"content call --uri {uri} --method connect")
    name = re.search(r"socket=(avo-input-[0-9a-f-]+)", result).group(1)
    port = adb("forward", "tcp:0", "localabstract:" + name)
    try:
        with socket.create_connection(("127.0.0.1", int(port)), timeout=6) as sock, sock.makefile("rwb") as stream:
            yield AvoInputClient(stream)
    finally:
        adb("forward", "--remove", "tcp:" + port)


def utf16(text):
    return len(text.encode("utf-16-le")) // 2


def at_caret(generation, position):
    return {"from": position, "to": position, "basis": {"generation": generation, "start": position, "end": position}}


samples = [
    ("nihao", "你好，AI助手 2.0"), ("にほんご", "日本語"), ("하", "한글"), ("e", "cafe\u0301"),
    ("при", "Привет"), ("κα", "Καλημέρα"), ("مر", "مَرْحَبًا"), ("ש", "שָׁלוֹם"),
    ("नम", "नमस्ते"), ("বা", "বাংলা"), ("สว", "สวัสดี"), ("tok", "Tokyo 2026"), ("👩🏽", "👩🏽‍💻"),
]

selected = shell("settings get secure default_input_method")
assert (selected == "com.avodroid.input/.AvoInputService") != options.android_keyboard, selected
with connection() as keyboard:
    if options.android_keyboard:
        editor()
        assert keyboard.read() == {"kind": "focus"}
        shell(f"input -d {options.display} keyevent KEYCODE_A")
        expect("a", "SEED")
    else:
        editor(two_fields=True)
        first_rect = keyboard.cursor_rect(keyboard.attach())
        keyboard.edit("commit", text="旧")
        previous = keyboard.session
        shell(f"am broadcast -a {package}.NEXT_FIELD -p {package}")
        initial = keyboard.attach(replacing=previous)
        # AppKit can replace an existing word as soon as the new field is announced.
        basis = {key: initial[key] for key in ("generation", "start", "end", "offset", "text") if key in initial}
        keyboard.edit("mark", text="ni", **{"from": 0, "to": 3, "basis": basis})
        keyboard.edit("commit", text="你", afterMark=keyboard.sequence)
        expect("你", "SEED")
        second_rect = keyboard.cursor_rect(keyboard.state)
        assert first_rect["height"] > 0 and second_rect["y"] >= first_rect["y"] + first_rect["height"], (first_rect, second_rect)

        for action in ("commit", "mark"):
            for mode, prefix, expected in (
                ("native", "read", "Xabc!"),         # Source changed before the range was bound.
                ("native", "write", "Xa中!c"),        # The editor moves its span with b.
                ("selection", "write", "Xa中!c"),     # The editor only supports selection.
                ("lateMark", "write", "Xa中!c"),      # Its last report can still show the displaced selection.
                ("lateCaret", "write", "Xa中!c"),     # Or just its caret, even for unchanged preedit text.
                ("selection", "select", "Xabc!"),    # Undo our provisional selection of a.
                ("formatter", None, "Abc!"),         # Formatting leaves the original caret at the end.
                ("ignoreSelection", None, "abc!"),   # Neither range request took effect.
            ):
                editor(range_editor=mode)
                keyboard.attach()
                keyboard.context(keyboard.edit("commit", text="abc"))
                if prefix:
                    shell(f"am broadcast --receiver-foreground -a {package}.PREFIX -p {package} --es when {prefix}")
                text = "b" if action == "mark" and mode == "lateCaret" else "中"
                keyboard.edit(action, text=text, **{"from": 1, "to": 2})
                if action == "mark":
                    keyboard.edit("commit", text="中", afterMark=keyboard.sequence)
                keyboard.edit("commit", text="!")
                expect(expected, "SEED")

        # Deliver the same no-mark report after the mark receipt, with and without
        # actually ending composition in the editor.
        for retire, report_caret in ((False, False), (True, False), (False, True), (True, True)):
            editor(range_editor="selection")
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="abc"))
            shell(f"am broadcast --receiver-foreground -a {package}.PREFIX -p {package} --es when write")
            receipt = keyboard.context(keyboard.edit("mark", text="中", **{"from": 1, "to": 2}))
            mark = keyboard.sequence
            assert receipt.get("markSequence") == mark and receipt["text"] == "Xa中c", receipt
            if report_caret:
                shell(f"run-as {package} rm -f files/reading files/resume; run-as {package} mkfifo files/resume")
            shell(f"am broadcast --receiver-foreground -a {package}.REPORT_SELECTION -p {package} "
                  f"--ez retire {str(retire).lower()} --ez atCaret {str(report_caret).lower()} "
                  f"--ez holdRead {str(report_caret).lower()}")
            if report_caret:
                # Send the candidate while the editor's read is held on a pipe.
                wait_file("reading")
                keyboard.sequence += 1
                keyboard.send(action="commit", sequence=keyboard.sequence, text="字", afterMark=mark)
                try:
                    keyboard.send(action="probe", sequence=keyboard.sequence)
                    response = keyboard.read()
                    while response.get("kind") != "busy":
                        assert response.get("ack", 0) < keyboard.sequence, response
                        response = keyboard.read()
                    assert response["session"] == keyboard.session and response["sequence"] == keyboard.sequence
                finally:
                    shell(f"run-as {package} sh -c 'echo go > files/resume'")
                keyboard.context(keyboard.read())
            else:
                current = keyboard.context(keyboard.read())
                assert current.get("markSequence") == (None if retire else mark), current
                keyboard.edit("commit", text="字", afterMark=mark)
            keyboard.edit("commit", text="!")
            expected = "Xa中!c" if report_caret else "Xa!c"
            expect(expected if retire else "Xa字!c", "SEED")

        for mode, expected in (("rejectMark", "ab!c"), ("selection", "a候选!c")):
            for marked in ("b", "中"):
                for batched in (False, True):
                    editor(range_editor=mode)
                    keyboard.attach()
                    keyboard.context(keyboard.edit("commit", text="abc"))
                    with editor_batch() if batched else contextlib.nullcontext():
                        receipt = keyboard.edit("mark", text=marked, **{"from": 1, "to": 2})
                        mark = keyboard.sequence
                        assert receipt.get("markSequence") == (mark if mode == "selection" else None), receipt
                        keyboard.edit("commit", text="候选", afterMark=mark)
                    keyboard.edit("commit", text="!")
                    expect(expected, "SEED")

        editor(range_editor="selection", max_length=3)
        keyboard.attach()
        keyboard.context(keyboard.edit("commit", text="abc"))
        with editor_batch():
            # The length filter keeps only x. Its actual span can still accept a candidate.
            filtered = keyboard.context(keyboard.edit("mark", text="xy", caretStart=0, caretEnd=2,
                                                     **{"from": 1, "to": 2}))
            assert filtered.get("markSequence") == keyboard.sequence and filtered["text"] == "axc", filtered
            assert (filtered["start"], filtered["end"]) == (1, 2), filtered
            keyboard.edit("commit", text="字", afterMark=keyboard.sequence)
        expect("a字c", "SEED")

        left, shift_left, shift_right = (21, 0), (21, 0x41), (22, 0x41)
        long_tail = "Z" * 600  # The host sees at most 512 units past the caret.
        for mode, action, source, arrows, original, expected_range, expected in (
            ("formatter", "commit", "abc", [], (3, 3), (3, 3), "Abc!"),
            ("formatter", "mark", "ßßß", [], (3, 3), (4, 4), "SSßß!"),
            ("formatter", "commit", "ßbd" + long_tail, [(122, 0)] + [(22, 0)] * 3, (3, 3), (4, 4), "SSbd!" + long_tail),
            ("formatter", "commit", "ßbcd", [shift_left] * 2, (4, 2), (5, 3), "SS!"),
            ("formatter", "mark", "ßbcd", [shift_left] * 4, (4, 0), (5, 0), "!"),
            ("selection", "commit", "abcd", [shift_left] * 2, (4, 2), (5, 3), "Xa!"),
            ("selection", "commit", "abcd", [left, left, shift_right, shift_right], (2, 4), (3, 5), "Xab!d"),
            ("selection", "commit", "abcd", [left, left, left, shift_right], (1, 2), (2, 3), "Xa!bcd"),
            ("selection", "commit", "abcd", [left, left, shift_left], (2, 1), (3, 2), "X!cd"),
        ):
            for batched in (False, True):
                editor(range_editor=mode)
                keyboard.attach()
                state = keyboard.context(keyboard.edit("commit", text=source))
                for key, meta in arrows:
                    keyboard.edit("keyDown", keyCode=key, metaState=meta)
                    state = keyboard.context(keyboard.edit("keyUp", keyCode=key, metaState=meta))
                assert (state["start"], state["end"]) == original, state
                if mode == "selection":
                    shell(f"am broadcast --receiver-foreground -a {package}.PREFIX -p {package} --es when select")
                # Android can coalesce all selection updates until the editor ends a batch.
                with editor_batch() if batched else contextlib.nullcontext():
                    restored = keyboard.context(keyboard.edit(action, text="中", **{"from": 1, "to": 2}))
                assert (restored["start"], restored["end"]) == expected_range, restored
                if action == "mark":
                    keyboard.edit("commit", text="候选", afterMark=keyboard.sequence)
                if original[0] != original[1]:
                    # Shift+Left extends a backward selection and shrinks a forward selection.
                    keyboard.edit("keyDown", keyCode=21, metaState=0x41)
                    keyboard.edit("keyUp", keyCode=21, metaState=0x41)
                keyboard.edit("commit", text="!")
                expect(expected, "SEED")

        editor(max_length=3)
        keyboard.attach()
        keyboard.edit("commit", text="AB")
        keyboard.edit("keyDown", keyCode=21)
        keyboard.edit("keyUp", keyCode=21)
        keyboard.edit("commit", text="xy")
        predicted = {"generation": keyboard.state.get("generation", 0), "offset": 0, "text": "AxyB", "start": 3, "end": 3}
        state = keyboard.edit("commit", text="中", **{"from": 2, "to": 3, "basis": predicted})
        expect("AxB", "SEED")
        actual = keyboard.context(state)
        assert actual["text"] == "AxB" and actual["start"] == actual["end"] == 2
        same_caret = {**predicted, "text": "AyB", "start": 2, "end": 2}
        keyboard.edit("commit", text="中", **{"from": 1, "to": 2, "basis": same_caret})
        expect("AxB", "SEED")
        keyboard.edit("commit", text="中", **{"from": 1, "to": 2})
        expect("A中B", "SEED")

        # An IME can issue its candidate callback before it learns that the preceding mark failed.
        keyboard.edit("keyDown", keyCode=29, metaState=0x1000)  # Ctrl+A
        keyboard.edit("keyUp", keyCode=29, metaState=0x1000)
        caret = {"generation": actual["generation"], "start": 2, "end": 2}
        keyboard.edit("commit", text="x", **{"from": 2, "to": 2, "basis": caret})
        expect("A中B", "SEED")
        keyboard.edit("mark", text="ni", **{"from": 0, "to": 3, "basis": predicted})
        keyboard.edit("commit", text="你", afterMark=keyboard.sequence)
        expect("A中B", "SEED")

        # The editor can hold selection reports through both the mark and its queued candidate.
        for explicit in (False, True):
            for source, marked, span, expected in (
                ("ABC", "ni", None, "ABC"),
                ("AB", "🙂", None, "AB"),       # One UTF-16 unit cannot hold the emoji.
                ("AB", "x", (2, 3), "AB你"),
                ("AB", "xy", (2, 3), "AB你"),  # Only the retained x belongs to the mark.
            ):
                editor(range_editor="native", max_length=3)
                keyboard.attach()
                initial = keyboard.context(keyboard.edit("commit", text=source))
                at = at_caret(initial["generation"], initial["start"]) if explicit else {}
                with editor_batch():
                    receipt = keyboard.context(keyboard.edit("mark", text=marked, **at))
                    mark = keyboard.sequence
                    assert receipt.get("markSequence") == (mark if span else None), receipt
                    assert (receipt["markStart"], receipt["markEnd"]) == (span or (-1, -1)), receipt
                    if source == "ABC":
                        shell(f"input -d {options.display} keycombination KEYCODE_CTRL_LEFT KEYCODE_A")
                    keyboard.edit("commit", text="你", afterMark=mark)
                expect(expected, "SEED")

        # A filter can leave visible preedit text in an editor that ignores composing regions.
        for followup, expected in (("mark", "AB你"), ("cancel", "AB"), ("select-all", "ABx")):
            editor(range_editor="selection", max_length=3)
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="AB"))
            with editor_batch():
                clipped = keyboard.context(keyboard.edit("mark", text="xy"))
                assert clipped["text"] == "ABx" and clipped.get("markSequence") == keyboard.sequence, clipped
                if followup == "cancel":
                    keyboard.edit("cancel", afterMark=keyboard.sequence)
                else:
                    if followup == "mark":
                        updated = keyboard.edit("mark", text="z", afterMark=keyboard.sequence)
                        assert updated.get("markSequence") == keyboard.sequence, updated
                    else:
                        shell(f"input -d {options.display} keycombination KEYCODE_CTRL_LEFT KEYCODE_A")
                    keyboard.edit("commit", text="你", afterMark=keyboard.sequence)
            expect(expected, "SEED")

        # Normalization can also change the UTF-16 length of an accepted mark.
        for marked, normalized in (("ab", "AB"), ("ß", "SS")):
            editor(range_editor="native", all_caps=True)
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="Q"))
            with editor_batch():
                receipt = keyboard.context(keyboard.edit("mark", text=marked))
                assert receipt["text"] == "Q" + normalized and receipt.get("markSequence") == keyboard.sequence, receipt
                assert (receipt["markStart"], receipt["markEnd"]) == (1, 1 + utf16(normalized)), receipt
                keyboard.edit("commit", text="Z", afterMark=keyboard.sequence)
            expect("QZ", "SEED")

        # An accepted mark can also end while the editor is still batching its notifications.
        for mode, typed, limit, caps, action, select_all, expected in (
            ("native", "x", 0, False, "commit", False, "ABx"),
            ("native", "x", 0, False, "commit", True, "ABx"),
            ("native", "x", 0, False, "cancel", True, "ABx"),
            ("plainSurrounding", "xy", 0, False, "mark", False, "ABxy"),
            ("native", "xy", 3, False, "commit", False, "ABx"),
            ("native", "ß", 0, True, "commit", False, "ABSS"),
        ):
            editor(range_editor=mode, max_length=limit, all_caps=caps)
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="AB"))
            with editor_batch():
                first = keyboard.context(keyboard.edit("mark", text=typed))
                assert first.get("markSequence") == keyboard.sequence, first
                shell(f"am broadcast --receiver-foreground -a {package}.END_MARK -p {package} --ez selectAll {str(select_all).lower()}")
                receipt = keyboard.edit(action, text="你", afterMark=keyboard.sequence)
                assert "markSequence" not in receipt, receipt
            expect(expected, "SEED")

        # As with LatinIME, moving out of the word finishes it before the next keystroke.
        for field, motion, selection, expected in (
            ("native", "keyevent KEYCODE_MOVE_HOME", (0, 0), "xAB xy"),
            ("native", "keycombination KEYCODE_CTRL_LEFT KEYCODE_A", (0, 5), "x"),
            ("web", "keyevent KEYCODE_MOVE_HOME", (0, 0), "xAB xy"),
            ("password", "keyevent KEYCODE_MOVE_HOME", (0, 0), "xAB xy"),
        ):
            editor(web=field == "web", password=field == "password")
            keyboard.attach()
            keyboard.edit("commit", text="AB ")
            state = keyboard.edit("mark", text="xy")
            mark = keyboard.sequence
            assert state.get("markSequence") == mark, state
            shell(f"input -d {options.display} {motion}")
            while (state.get("start"), state.get("end")) != selection or state.get("contextPending"):
                state = keyboard.read()
            assert "markSequence" not in state and state["markStart"] == state["markEnd"] == -1, state
            keyboard.edit("commit", text="旧", afterMark=mark)
            keyboard.edit("commit", text="x")
            expect(expected, "SEED")

        # Moving within the word keeps its candidates, even if an older caret report arrives.
        editor(range_editor="native")
        keyboard.attach()
        keyboard.edit("commit", text="AB ")
        state = keyboard.context(keyboard.edit("mark", text="xy"))
        mark = keyboard.sequence
        shell(f"input -d {options.display} keyevent KEYCODE_DPAD_LEFT")
        while (state["start"], state["end"]) != (4, 4):
            state = keyboard.context(keyboard.read())
        shell(f"am broadcast --receiver-foreground -a {package}.REPORT_SELECTION -p {package} --ei caret 0")
        state = keyboard.context(keyboard.read())
        assert (state["start"], state["end"], state.get("markSequence")) == (4, 4, mark), state
        keyboard.edit("commit", text="字", afterMark=mark)
        expect("AB 字", "SEED")

        # The editor can replace the Mac's mark with its own while keeping the same caret.
        for mode, typed, limit, left, action in (
            ("native", "xy", 0, 1, "commit"),             # Wider than the original xy.
            ("plainSurrounding", "xy", 0, 3, "cancel"),   # Only the last letter.
            ("native", "xy", 0, 2, "mark"),               # Same text and bounds, new owner.
            ("native", "xy", 3, 1, "cancel"),             # A filter kept only x.
            ("native", "x" * 4097, 0, 1, "commit"),       # The far edge is outside a cursor read.
        ):
            editor(range_editor=mode, max_length=limit)
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="AB"))
            retained = ("AB" + typed)[:limit or None]
            with editor_batch():
                marked = keyboard.edit("mark", text=typed)
                assert marked.get("markSequence") == keyboard.sequence, marked
                right = utf16(retained)
                shell(f"am broadcast --receiver-foreground -a {package}.REPLACE_MARK -p {package} --ei from {left} --ei to {right}")
                assert shell(f"run-as {package} cat files/region") == f"{left},{right}"
                receipt = keyboard.edit(action, text="字", afterMark=keyboard.sequence)
                assert "markSequence" not in receipt, receipt
            keyboard.edit("commit", text="!")
            expect((retained + "!")[:limit or None], "SEED")

        # An unqualified cancel or finish must leave an editor-owned composing region intact.
        editor(range_editor="native")
        keyboard.attach()
        keyboard.context(keyboard.edit("commit", text="ABC"))
        shell(f"am broadcast --receiver-foreground -a {package}.REPLACE_MARK -p {package} --ei from 1 --ei to 3")
        shell(f"input -d {options.display} keyevent KEYCODE_DPAD_LEFT")
        state = keyboard.context(keyboard.read())
        while (state["start"], state["end"]) != (2, 2):
            state = keyboard.context(keyboard.read())
        assert (state["markStart"], state["markEnd"]) == (1, 3) and "markSequence" not in state, state
        keyboard.edit("cancel")
        keyboard.edit("finish")
        expect("ABC", "SEED")
        keyboard.edit("commit", text="X")
        expect("AX", "SEED")

        # Chromium can end a composition without changing either the text or the caret.
        for retire, select_all in ((False, False), (True, False), (True, True)):
            editor(web=True, range_editor="native")
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="A"))
            with editor_batch(web=True):
                marked = keyboard.context(keyboard.edit("mark", text="xy"))
                assert marked.get("markSequence") == keyboard.sequence, marked
                if retire:
                    shell(f"am broadcast --receiver-foreground -a {package}.END_MARK -p {package} --ez selectAll {str(select_all).lower()}")
                    wait_file("ended")
                    assert shell(f"run-as {package} cat files/ended") == "1"
                keyboard.edit("commit", text="字", afterMark=keyboard.sequence)
            expect("Axy" if retire else "A字", "SEED")

        # A delayed selection notification can also report the same caret with a live WebView mark.
        editor(web=True, range_editor="native")
        keyboard.attach()
        keyboard.context(keyboard.edit("commit", text="A"))
        marked = keyboard.context(keyboard.edit("mark", text="xy"))
        shell(f"am broadcast --receiver-foreground -a {package}.REPORT_SELECTION -p {package} --ei caret {marked['end']}")
        confirmed = keyboard.context(keyboard.read())
        assert confirmed.get("markSequence") == keyboard.sequence, confirmed
        keyboard.edit("commit", text="字", afterMark=keyboard.sequence)
        expect("A字", "SEED")

        for mode, expected in (("noMarkInfo", "Axy!"), ("dropFirstCursor", "A字!")):
            editor(range_editor=mode)
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="A"))
            with editor_batch() if mode == "noMarkInfo" else contextlib.nullcontext():
                marked = keyboard.context(keyboard.edit("mark", text="xy"))
                assert marked.get("markSequence") == keyboard.sequence, marked
                keyboard.edit("commit", text="字", afterMark=keyboard.sequence)
                keyboard.edit("commit", text="!")
            expect(expected, "SEED")

        # The public context window bounds reads, including when a filter keeps a longer prefix.
        for initial, limit, kept in (("AB", 0, 4097), ("ABC", 3, 0), ("AB", 3, 1), ("A", 2050, 2049)):
            editor(range_editor="native", max_length=limit)
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text=initial))
            with editor_batch():
                marked = keyboard.edit("mark", text="x" * 4097)
                seq = keyboard.sequence
                assert marked.get("markSequence") == (seq if kept else None), marked
                assert (marked["markStart"], marked["markEnd"]) == ((len(initial), len(initial) + kept) if kept else (-1, -1)), marked
                if not kept:
                    shell(f"input -d {options.display} keycombination KEYCODE_CTRL_LEFT KEYCODE_A")
                keyboard.edit("commit", text="你", afterMark=seq)
            expect(initial + "你" if kept else initial, "SEED")

        for web, count, caret, limit in ((True, 1537, 1537, 0), (True, 4097, 0, 0), (False, 5100, 0, 5001)):
            editor(web=web, range_editor="native", max_length=limit)
            keyboard.attach()
            keyboard.context(keyboard.edit("commit", text="A"))
            with editor_batch(web=web):
                marked = keyboard.edit("mark", text="x" * count, caretStart=caret, caretEnd=caret)
                assert marked.get("markSequence") == keyboard.sequence, marked
                keyboard.edit("commit", text="字", afterMark=keyboard.sequence)
            expect("A字", "SEED")

        # A full field rejects the mark. Its next selection report can be the first to say so.
        editor(max_length=3)
        keyboard.attach()
        keyboard.context(keyboard.edit("commit", text="ABC"))
        state = keyboard.context(keyboard.edit("mark", text="ni"))
        mark = keyboard.sequence
        shell(f"input -d {options.display} keycombination KEYCODE_CTRL_LEFT KEYCODE_A")
        while {state["start"], state["end"]} != {0, 3}:
            state = keyboard.context(keyboard.read())
        keyboard.edit("commit", text="你", afterMark=mark)
        expect("ABC", "SEED")
        assert state["markStart"] == state["markEnd"] == -1 and "markSequence" not in state
        keyboard.edit("commit", text="新")
        expect("新", "SEED")

        editor(max_length=3)
        keyboard.attach()
        keyboard.edit("commit", text="AB")
        keyboard.edit("keyDown", keyCode=21)
        keyboard.edit("keyUp", keyCode=21)
        state = keyboard.context(keyboard.edit("mark", text="xy", caretStart=0, caretEnd=2))
        assert state["text"] == "AxB" and 1 <= state["start"] <= state["end"] <= 2, state
        keyboard.edit("finish")
        keyboard.edit("commit", text="中")
        expect("A中B" if state["start"] != state["end"] else "AxB", "SEED")

        editor()
        keyboard.attach()
        original = keyboard.context(keyboard.edit("commit", text="a"))
        shell(f"am broadcast --receiver-foreground -a {package}.RESTART -p {package}")
        # A restart in this field must retain its authenticated session and edit sequence.
        current = keyboard.context(keyboard.edit("commit", text="界"))
        expect("a界", "SEED")
        while current["generation"] == original["generation"]:
            current = keyboard.context(keyboard.read())
        assert current["session"] == original["session"] and current["generation"] > original["generation"]
        old_generation = {**current, "generation": original["generation"]}
        keyboard.edit("commit", text="old", **{"from": 0, "to": 2, "basis": old_generation})
        expect("a界", "SEED")

        editor(unknown_selection=True, no_learning=True)
        initial = keyboard.attach()
        assert initial["start"] == initial["end"] == -1
        keyboard.edit("commit", text="x", **at_caret(initial["generation"], 0))
        expect("", "SEED")
        keyboard.edit("commit", text="A")
        keyboard.edit("mark", text="かな")
        expect("Aかな", "SEED")
        keyboard.edit("cancel", afterMark=keyboard.sequence)
        expect("A", "SEED")
        keyboard.edit("mark", text="に")
        keyboard.edit("finish")
        keyboard.edit("cancel")
        expect("Aに", "SEED")
        editor(unknown_selection=True)
        state = keyboard.context(keyboard.attach())
        assert state["start"] == state["end"] == 0
        keyboard.edit("mark", text="甲🙂乙", caretStart=1, caretEnd=3)
        keyboard.edit("finish")
        keyboard.edit("commit", text="中")
        expect("甲中乙", "SEED")
        editor()
        keyboard.attach()
        keyboard.edit("commit", text="L" * 512 + "R" * 512)
        selected_text = "界" * 1536
        state = keyboard.edit("mark", text=selected_text, caretStart=0, caretEnd=utf16(selected_text),
                              **{"from": 512, "to": 512})
        state = keyboard.context(state)
        assert (state["start"], state["end"]) == (512, 512 + utf16(selected_text))
        assert selected_text in state["text"] and utf16(state["text"]) <= 2048
        keyboard.edit("mark", text=selected_text * 2, caretStart=0, caretEnd=utf16(selected_text) * 2)
        keyboard.edit("commit", text="完")
        expect("L" * 512 + "完" + "R" * 512, "SEED")
        previous = None
        for web in (False, True):
            editor(web)
            keyboard.attach()
            # The 512-unit context cuts the first character at End and the last one at Home.
            keyboard.context(keyboard.edit("commit", text="𠀀" + "a" * 509 + "🙂"))
            keyboard.edit("commit", text="中", **{"from": 510, "to": 511})
            expect("𠀀" + "a" * 508 + "中🙂", "SEED")
            keyboard.edit("keyDown", keyCode=122)  # KEYCODE_MOVE_HOME
            keyboard.context(keyboard.edit("keyUp", keyCode=122))
            keyboard.edit("commit", text="好", **{"from": 2, "to": 3})
            expect("𠀀好" + "a" * 507 + "中🙂", "SEED")
            keyboard.edit("commit", text="!")
            expect("𠀀好!" + "a" * 507 + "中🙂", "SEED")

            editor(web, "uri")
            keyboard.attach()
            if previous:
                assert previous != keyboard.session
                session = keyboard.session
                keyboard.session = previous
                keyboard.send(action="commit", sequence=1, text="stale")
                keyboard.session = session
            previous = keyboard.session
            value = ""
            for typed, final in samples:
                keyboard.edit("mark", text=typed)
                expect(value + typed, private_clip)
                keyboard.edit("commit", text=final, afterMark=keyboard.sequence)
                value += final
            expect(value, private_clip)
            keyboard.edit("mark", text="かな", caretStart=1, caretEnd=1)
            expect(value + "かな", private_clip)
            keyboard.edit("cancel")
            expect(value, private_clip)
            keyboard.edit("commit", text="A👩🏽‍💻B", **{"from": 0, "to": utf16(value)})
            keyboard.edit("mark", text="あい", caretStart=1, caretEnd=1, **{"from": 1, "to": 1 + utf16("👩🏽‍💻")})
            finished = keyboard.edit("finish", afterMark=keyboard.sequence)
            assert "markSequence" not in finished, finished
            expect("AあいB", private_clip)

            editor(web)
            keyboard.attach()
            keyboard.edit("commit", text="甲")
            adb("shell", "input", "-d", str(options.display), "keycombination", "KEYCODE_CTRL_LEFT", "KEYCODE_V")
            expect("甲SEED", "SEED", pastes=1)
            busy_editor()
            keyboard.edit("keyDown", keyCode=21)  # KEYCODE_DPAD_LEFT
            keyboard.edit("keyUp", keyCode=21)
            keyboard.edit("commit", text="汉")
            expect("甲SEE汉D", "SEED", pastes=1)

            # Start each new mark as soon as the preceding commit is acknowledged.
            value = "甲SEE汉"
            for typed, final in samples:
                keyboard.edit("mark", text=typed[0])
                keyboard.edit("mark", text=typed, afterMark=keyboard.sequence)
                keyboard.edit("commit", text=final, afterMark=keyboard.sequence)
                value += final
            expect(value + "D", "SEED", pastes=1)
        for web in (False, True):
            editor(web, clip="empty", password=True)
            private = keyboard.attach()
            assert private["privateEditor"]
            generation = private["generation"]
            for i, character in enumerate("sec"):
                keyboard.edit("commit", text=character, **at_caret(generation, i))
            keyboard.edit("commit", text="ret")
            expect("secret", "empty")

            # AppKit can still name the old insertion point after an arrow press and release.
            old_caret = at_caret(generation, 6)
            keyboard.edit("keyDown", keyCode=21)
            keyboard.edit("keyUp", keyCode=21)
            keyboard.edit("mark", text="ni", **old_caret)
            keyboard.edit("commit", text="你", afterMark=keyboard.sequence)
            expect("secre你t", "empty")
            busy_editor()
            keyboard.edit("keyDown", keyCode=29, metaState=0x1000)  # Ctrl+A
            keyboard.edit("keyUp", keyCode=29, metaState=0x1000)
            keyboard.edit("commit", text="x", **old_caret)
            expect("secre你t", "empty")
            keyboard.edit("commit", text="🙂")
            keyboard.edit("commit", text="한", **at_caret(generation, 2))
            keyboard.edit("commit", text="文", **at_caret(generation, 3))
            expect("🙂한文", "empty")
            # At the end, Right can leave the caret unchanged with no selection report.
            keyboard.edit("keyDown", keyCode=22)
            keyboard.edit("keyUp", keyCode=22)
            keyboard.edit("commit", text="!", **at_caret(generation, 4))
            expect("🙂한文!", "empty")
            # Shift+Left selects the last character. A plain Left afterwards only moves.
            keyboard.edit("keyDown", keyCode=29, metaState=0x1000)
            keyboard.edit("keyUp", keyCode=29, metaState=0x1000)
            keyboard.edit("commit", text="AB")
            expect("AB", "empty")
            keyboard.edit("keyDown", keyCode=21, metaState=0x41)
            keyboard.edit("keyUp", keyCode=21, metaState=0x41)
            keyboard.edit("commit", text="?", **at_caret(generation, 2))
            expect("AB", "empty")
            keyboard.edit("commit", text="Z")
            expect("AZ", "empty")
            keyboard.edit("keyDown", keyCode=21)
            keyboard.edit("keyUp", keyCode=21)
            keyboard.edit("commit", text="!")
            expect("A!Z", "empty")
        editor()
        keyboard.attach()
        keyboard.edit("mark", text="かな")
        expect("かな", "SEED")
        with connection() as reconnected:
            reconnected.attach()
            assert reconnected.session != keyboard.session
            # Drain any queued state. Replacing the connection must wake the old reader with EOF.
            keyboard.stream.read()
            reconnected.edit("commit", text="新")
            expect("かな新", "SEED")
assert shell("settings get secure default_input_method") == selected
print("Avo Input device tests passed")
