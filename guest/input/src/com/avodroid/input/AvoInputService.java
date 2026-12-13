package com.avodroid.input;

import android.graphics.Rect;
import android.graphics.RectF;
import android.inputmethodservice.InputMethodService;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.text.InputType;
import android.text.TextUtils;
import android.util.SparseLongArray;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.inputmethod.CursorAnchorInfo;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputBinding;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.SurroundingText;
import org.json.JSONException;
import org.json.JSONObject;
import java.util.Objects;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;
import java.util.function.Supplier;

/** Forwards host composition to the active Android editor through its InputConnection. */
public final class AvoInputService extends InputMethodService {
    static final int MAX_CONTEXT_LENGTH = 2048;
    private static AvoInputService active;
    private final HandlerThread contextThread = new HandlerThread("Avo Input editor context");
    private Handler contextReader;
    private String session;
    private boolean attached;
    private boolean sentInitialState;
    private CursorAnchor cursorAnchor;
    private boolean composing;
    private boolean selectionReported;
    private boolean editPending;
    private boolean checkingMarkEnd;
    private JSONObject editWaitingForMark;
    private enum MarkVerification { SURROUNDING_TEXT, CURSOR_TEXT, CURSOR_ANCHOR }
    private record ObservedMark(ComposingTextMarker marker, MarkVerification verification, EditRange sample, JSONObject filteredBasis) {}
    private ObservedMark observedMark;
    private CompletableFuture<Boolean> cursorRequest;
    private final SparseLongArray keyDownTimes = new SparseLongArray();
    private int start, end, markStart, markEnd;
    private int displacedStart = -1, displacedEnd = -1;
    private boolean editorHasCaret;
    private int beforeMarkStart = -1, beforeMarkEnd = -1;
    private long ack, revision, markSequence;
    private int generation;

    @Override public void onCreate() {
        super.onCreate();
        contextThread.start();
        contextReader = new Handler(contextThread.getLooper());
    }

    @Override public boolean onEvaluateInputViewShown() { return false; }
    @Override public boolean onEvaluateFullscreenMode() { return false; }

    @Override public void onStartInput(EditorInfo info, boolean restarting) {
        super.onStartInput(info, restarting);
        boolean sameEditor = restarting && active == this && session != null
                && info.inputType != InputType.TYPE_NULL && getCurrentInputConnection() != null;
        active = this;
        start = info.initialSelStart;
        end = info.initialSelEnd;
        editorHasCaret = start >= 0 && start == end;
        selectionReported = start >= 0 && end >= 0;
        cursorAnchor = null;
        clearMark();
        if (sameEditor) {
            // Android restarted the connection to this field. Its contents may have changed;
            // the authenticated target and the order of incoming keystrokes have not.
            generation++;
            revision++;
            editPending = false;
            contextReader.removeCallbacksAndMessages(null);
            if (attached) monitorCursor(getCurrentInputConnection());
        } else {
            newSession();
        }
    }

    @Override public void onFinishInput() {
        if (active == this) {
            active = null;
            // Android finishes the previous field inside startInput. Publish an idle keyboard
            // only if that main-loop turn actually ends without another field.
            AvoInputProvider.main.post(() -> {
                if (active == null) AvoInputProvider.publish(object("kind", "focus"));
            });
        }
        attached = false;
        cursorAnchor = null;
        editWaitingForMark = null;
        clearMark();
        session = null;
        revision++;
        super.onFinishInput();
    }

    @Override public void onDestroy() {
        if (active == this) { active = null; connected(); }
        contextThread.quitSafely();
        super.onDestroy();
    }

    static void connected() {
        if (active == null) AvoInputProvider.publish(object("kind", "focus"));
        else active.newSession();
    }

    static void disconnected() {
        if (active != null) {
            active.attached = false;
            InputConnection connection = active.getCurrentInputConnection();
            if (connection != null && active.markSequence != 0) connection.finishComposingText();
            active.clearMark();
            active.editWaitingForMark = null;
        }
    }

    private void newSession() {
        attached = false;
        sentInitialState = false;
        cursorAnchor = null;
        editPending = false;
        editWaitingForMark = null;
        keyDownTimes.clear();
        ack = 0;
        clearMark();
        generation = 0;
        revision++;
        EditorInfo info = getCurrentInputEditorInfo();
        InputBinding binding = getCurrentInputBinding();
        if (info == null || info.inputType == InputType.TYPE_NULL || getCurrentInputConnection() == null) {
            session = null;
            AvoInputProvider.publish(object("kind", "focus"));
            return;
        }
        session = UUID.randomUUID().toString();
        // Android can start an editor with a live InputConnection and no InputBinding.
        AvoInputProvider.publish(binding != null
                ? object("kind", "focus", "session", session, "pid", binding.getPid())
                : object("kind", "focus", "session", session, "package", info.packageName));
    }

    static void receive(JSONObject edit) {
        AvoInputService ime = active;
        if (ime == null || !edit.optString("session").equals(ime.session)) return;
        InputConnection connection = ime.getCurrentInputConnection();
        if (connection == null) return;
        String action = edit.optString("action");
        if ("attach".equals(action)) {
            ime.attached = true;
            ime.monitorCursor(connection);
            return;
        }
        long sequence = edit.optLong("sequence", -1);
        if ("probe".equals(action)) {
            if (ime.attached && ((sequence == ime.ack && (ime.editPending || ime.checkingMarkEnd))
                    || (ime.editWaitingForMark != null && sequence == ime.editWaitingForMark.optLong("sequence")))) {
                AvoInputProvider.publish(object("kind", "busy", "session", ime.session, "sequence", sequence));
            }
            return;
        }
        if (!ime.attached || sequence != ime.ack + 1) return;
        if (ime.checkingMarkEnd) {
            // The Mac sends one edit per receipt. Keep it behind the outstanding editor read.
            if (ime.editWaitingForMark == null) ime.editWaitingForMark = edit;
            return;
        }
        if (ime.editPending) return;
        ime.ack = sequence;
        // Only a live Mac composition can be continued or ended. An editor can mark its own text.
        if ((edit.has("afterMark") && edit.optLong("afterMark") != ime.markSequence)
                || (("cancel".equals(action) || "finish".equals(action)) && ime.markSequence == 0)) {
            ime.publish();
            return;
        }
        if ("keyDown".equals(action) || "keyUp".equals(action)) {
            ime.sendKey(connection, edit, "keyDown".equals(action));
            return;
        }
        ComposingTextMarker filtered = null;
        if (ime.observedMark != null && ime.observedMark.filteredBasis != null && ime.markSequence != 0 && !edit.has("from")
                && ("mark".equals(action) || "commit".equals(action) || "cancel".equals(action))) {
            // A filter can preserve composing styles but strip Android's native marker.
            // Validate the retained text and selection before the next edit replaces it.
            JSONObject basis = ime.observedMark.filteredBasis;
            filtered = ime.observedMark.marker;
            try {
                edit.put("from", basis.getInt("from")).put("to", basis.getInt("to")).put("basis", basis);
                if ("cancel".equals(action)) edit.put("action", "commit").put("text", "");
            } catch (JSONException impossible) { throw new AssertionError(impossible); }
            ime.clearMark();
        }
        if (edit.has("from") || edit.has("to")) {
            ime.replace(connection, edit, filtered);
        } else if (ime.markSequence != 0 && ime.observedMark != null
                && (edit.has("afterMark") || "cancel".equals(action))) {
            ime.continueMark(connection, edit);
        } else {
            ime.applyBatch(connection, edit, -1);
            ime.publish();
        }
    }

    private void continueMark(InputConnection connection, JSONObject edit) {
        int from = markStart, to = markEnd;
        verifyMark(connection, current -> {
            if (!current) {
                // A replacement mark belongs to the editor. Release it without changing its
                // text so the next ordinary keystroke uses the current selection.
                connection.finishComposingText();
                clearMark();
                return;
            }
            composing = true;
            markStart = from;
            markEnd = to;
            applyBatch(connection, edit, -1);
        });
    }

    private void verifyMark(InputConnection connection, Consumer<Boolean> complete) {
        int from = markStart, to = markEnd;
        ObservedMark mark = observedMark;
        CompletableFuture<Boolean> request = mark.verification == MarkVerification.CURSOR_ANCHOR ? new CompletableFuture<>() : null;
        cursorRequest = request;
        // An editor can end composition or move the selection after the mark receipt
        // and hold its notification until after this candidate. Sample beside the live selection.
        readForEdit(() -> {
            if (request != null) {
                int mode = requestCursorUpdates(connection);
                if (mode == 0) return false;
                // Android can suppress an identical WebView anchor before it records the
                // immediate request. Order a retry after the editor has processed that request.
                if (!request.isDone()) {
                    connection.getCursorCapsMode(0);
                    if (!request.isDone()) connection.requestCursorUpdates(mode);
                }
                return awaitCursor(request);
            }
            int flags = mark.verification == MarkVerification.SURROUNDING_TEXT ? InputConnection.GET_TEXT_WITH_STYLES : 0;
            SurroundingText live = connection.getSurroundingText(1, 1, flags);
            if (live == null || live.getOffset() < 0) return false;
            int a = live.getOffset() + live.getSelectionStart(), b = live.getOffset() + live.getSelectionEnd();
            if (Math.min(a, b) < from || Math.max(a, b) > to) return false;
            return mark.verification == MarkVerification.SURROUNDING_TEXT ? mark.marker.visibleIn(live, from, to)
                    : mark.marker.visibleAtCursor(connection, live, from, to);
        }, current -> {
            cursorRequest = null;
            complete.accept(current);
        });
    }

    private void monitorCursor(InputConnection connection) {
        publish();
        // A slow editor must not hold the IME thread. Cancelling a surrounding-text read
        // on contextReader must not cancel the subscription for this connection.
        new Handler(contextThread.getLooper()).post(() -> requestCursorUpdates(connection));
    }

    private static int requestCursorUpdates(InputConnection connection) {
        int marker = InputConnection.CURSOR_UPDATE_IMMEDIATE | InputConnection.CURSOR_UPDATE_FILTER_INSERTION_MARKER;
        int monitor = marker | InputConnection.CURSOR_UPDATE_MONITOR;
        int withCharacters = monitor | InputConnection.CURSOR_UPDATE_FILTER_CHARACTER_BOUNDS;
        // An editor can reject optional geometry or monitoring and still supply a fresh
        // composing range for candidate selection through a one-shot marker request.
        if (connection.requestCursorUpdates(withCharacters)) return withCharacters;
        if (connection.requestCursorUpdates(monitor)) return monitor;
        return connection.requestCursorUpdates(marker) ? marker : 0;
    }

    private record CursorAnchor(int index, Rect rect) {
        static CursorAnchor from(CursorAnchorInfo info) {
            int index = info.getComposingTextStart();
            RectF bounds = index >= 0 && visible(info.getCharacterBoundsFlags(index)) ? info.getCharacterBounds(index) : null;
            if (bounds == null || bounds.isEmpty()) {
                if (!visible(info.getInsertionMarkerFlags())) return null;
                index = info.getSelectionStart();
                float x = info.getInsertionMarkerHorizontal();
                bounds = new RectF(x, info.getInsertionMarkerTop(), x, info.getInsertionMarkerBottom());
            }
            RectF screen = new RectF();
            info.getMatrix().mapRect(screen, bounds);
            if (index < 0 || !Float.isFinite(screen.left) || !Float.isFinite(screen.top)
                    || !Float.isFinite(screen.right) || !Float.isFinite(screen.bottom)
                    || (screen.width() <= 0 && screen.height() <= 0)) return null;
            Rect pixels = new Rect();
            screen.roundOut(pixels);
            return new CursorAnchor(index, pixels);
        }

        private static boolean visible(int flags) {
            return (flags & CursorAnchorInfo.FLAG_HAS_INVISIBLE_REGION) == 0 || (flags & CursorAnchorInfo.FLAG_HAS_VISIBLE_REGION) != 0;
        }

        JSONObject json() {
            return object("index", index, "rect", object("x", rect.left, "y", rect.top, "width", rect.width(), "height", rect.height()));
        }
    }

    @Override public void onUpdateCursorAnchorInfo(CursorAnchorInfo info) {
        super.onUpdateCursorAnchorInfo(info);
        if (info == null) return;
        if (attached && active == this) {
            CursorAnchor anchor = CursorAnchor.from(info);
            if (!Objects.equals(cursorAnchor, anchor)) {
                cursorAnchor = anchor;
                // A layout change is independent of the acknowledgement for an edit in flight.
                if (sentInitialState) AvoInputProvider.publish(object("kind", "cursor", "session", session,
                        "generation", generation, "cursorAnchor", anchor == null ? null : anchor.json()));
            }
        }
        if (cursorRequest == null || observedMark == null) return;
        EditRange expected = observedMark.sample;
        CharSequence text = info.getComposingText();
        int a = info.getSelectionStart(), b = info.getSelectionEnd();
        // The anchor contains text, range and selection from one editor snapshot.
        boolean matches = text != null && info.getComposingTextStart() == expected.from && text.length() == expected.to - expected.from
                && Math.min(a, b) >= expected.from && Math.max(a, b) <= expected.to
                && TextUtils.regionMatches(text, expected.offset - expected.from, expected.text, 0, expected.text.length());
        cursorRequest.complete(matches);
    }

    private static boolean awaitCursor(CompletableFuture<Boolean> request) {
        try {
            // Use Android's remote editor query deadline for an accepted request that never delivers.
            return request.get(2, TimeUnit.SECONDS);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            return false;
        } catch (java.util.concurrent.ExecutionException | java.util.concurrent.TimeoutException unavailable) {
            return false;
        }
    }

    /** AppKit coordinates describe the Mac's view, which can include unconfirmed edits. */
    private void replace(InputConnection connection, JSONObject edit, ComposingTextMarker filtered) {
        JSONObject basis = edit.optJSONObject("basis");
        int from = edit.optInt("from", -1), to = edit.optInt("to", -1);
        if (basis == null || basis.optInt("generation", -1) != generation || from < 0 || to < from) {
            publish();
            return;
        }
        int a = basis.optInt("start", -1), b = basis.optInt("end", -1);
        if (from == to && from == a && a == b) {
            insertAtCaret(connection, edit);
            return;
        }
        String text = basis.optString("text", null);
        int offset = basis.optInt("offset", -1);
        int left = Math.min(a, b), right = Math.max(a, b);
        if (isPrivateEditor(getCurrentInputEditorInfo()) || text == null || text.length() > MAX_CONTEXT_LENGTH || offset < 0
                || (filtered == null && (from < offset || left < offset || Math.max(to, right) > (long) offset + text.length()))) {
            publish();
            return;
        }
        EditRange range = new EditRange(from, to, offset, text);
        checkContext(connection, a, b, range, filtered, original -> {
            if (original == null) {
                if (filtered != null) connection.finishComposingText();
                return;
            }
            String action = edit.optString("action");
            if (!"commit".equals(action) && !"mark".equals(action)) {
                applyBatch(connection, edit, from);
                return;
            }
            // The editor owns the range across the final read and write. An insertion
            // before a composing span moves that span along with its original text.
            clearMark();
            if (from == to || !connection.setComposingRegion(from, to)) {
                selectForEdit(connection, edit, range, original);
                return;
            }
            checkContext(connection, a, b, range, null, unchanged -> {
                if (unchanged == null) {
                    connection.finishComposingText();
                    clearMark();
                } else if (markStart == from && markEnd == to) {
                    applyBatch(connection, edit, from);
                } else {
                    selectForEdit(connection, edit, range, unchanged);
                }
            });
        });
    }

    /** Some editors omit composing-range reports or ignore the request. Read back their selection. */
    private void selectForEdit(InputConnection connection, JSONObject edit, EditRange range, SurroundingText original) {
        int from = range.from, to = range.to;
        boolean sawEnd = range.text.length() < MAX_CONTEXT_LENGTH
                && (long) original.getOffset() + original.getText().length() == (long) range.offset + range.text.length();
        selectionReported = false;
        displacedStart = displacedEnd = -1;
        if (!connection.finishComposingText() || !connection.setSelection(from, to)) return;
        clearMark();
        checkContext(connection, from, to, range, null, selected -> {
            if (selected != null) applyBatch(connection, edit, from);
            else restoreSelection(connection, edit.optJSONObject("basis"), range, sawEnd);
        });
    }

    private void restoreSelection(InputConnection connection, JSONObject basis, EditRange range, boolean sawEnd) {
        int from = range.from, to = range.to, offset = range.offset;
        String text = range.text;
        int oldStart = basis.optInt("start"), oldEnd = basis.optInt("end");
        // A wider read can still locate the old caret after an insertion before the requested range.
        int padding = Math.min(512, (MAX_CONTEXT_LENGTH - text.length()) / 2);
        int before = range.before(from), after = range.after(to);
        readForEdit(() -> connection.getSurroundingText(before + padding, after + padding, 0), live -> {
            if (range.clipped() || live == null || live.getOffset() < 0 || live.getText().length() > MAX_CONTEXT_LENGTH) {
                if (range.clipped() && live != null && live.getOffset() >= 0
                        && (long) live.getOffset() + live.getSelectionStart() == from && (long) live.getOffset() + live.getSelectionEnd() == to)
                    setEditorSelection(connection, oldStart, oldEnd);
                else if (selectionReported && start == from && end == to) undoProvisionalSelection(connection, from, to, oldStart, oldEnd);
                return;
            }
            int first = live.getSelectionStart(), last = live.getSelectionEnd();
            if (last - first != to - from) return;
            String actual = live.getText().toString();
            int original = uniqueIndex(actual, text);
            boolean inPlace = (long) live.getOffset() + first == from;
            // Undo only our provisional selection, including one that moved with the original text.
            if (original >= 0 && (inPlace || first - before == original)) {
                int shift = live.getOffset() + original - offset;
                setEditorSelection(connection, oldStart + shift, oldEnd + shift);
            } else if (inPlace) {
                // A formatter can change the source and batch away the displaced-selection
                // report. Locate both ends in the surviving text before using that report.
                int windowEnd = -1;
                if (sawEnd && actual.length() - last < after + padding) {
                    windowEnd = actual.length();
                } else {
                    // A clipped window can still be located by the text beyond the target.
                    String tail = text.substring(to - offset);
                    int match = uniqueIndex(actual, tail);
                    if (match >= 0 && text.indexOf(tail) == to - offset) windowEnd = match + tail.length();
                }
                int anchor = formattedPosition(oldStart, offset, text, live.getOffset(), actual, windowEnd);
                int edge = formattedPosition(oldEnd, offset, text, live.getOffset(), actual, windowEnd);
                boolean ordered = oldStart <= oldEnd ? anchor <= edge : anchor >= edge;
                if (anchor >= 0 && edge >= 0 && ordered) setEditorSelection(connection, anchor, edge);
                else undoProvisionalSelection(connection, from, to, oldStart, oldEnd);
            }
        });
    }

    private static int uniqueIndex(String text, String fragment) {
        if (fragment.isEmpty()) return -1;
        int match = text.indexOf(fragment);
        return match >= 0 && text.indexOf(fragment, match + 1) < 0 ? match : -1;
    }

    /** Map a position only when the text between it and a known edge still matches. */
    private static int formattedPosition(int position, int offset, String original, int liveOffset, String actual, int windowEnd) {
        int index = position - offset;
        boolean samePrefix = offset == 0 && liveOffset == 0 && actual.regionMatches(0, original, 0, index);
        int remaining = original.length() - index;
        int suffixStart = windowEnd - remaining;
        if (windowEnd < 0 || !actual.regionMatches(suffixStart, original, index, remaining)) return samePrefix ? position : -1;
        int fromEnd = liveOffset + suffixStart;
        return samePrefix && fromEnd != position ? -1 : fromEnd;
    }

    private void undoProvisionalSelection(InputConnection connection, int from, int to, int oldStart, int oldEnd) {
        int anchor = to, edge = to;
        if (selectionReported && start == from && end == to && displacedStart >= 0 && displacedEnd >= 0) {
            // A formatter can both resize and sort the displaced selection. Use its
            // current bounds with the anchor that the user was extending.
            boolean flipped = oldStart > oldEnd && displacedStart < displacedEnd;
            anchor = flipped ? displacedEnd : displacedStart;
            edge = flipped ? displacedStart : displacedEnd;
        } else if (Math.min(oldStart, oldEnd) == from && Math.max(oldStart, oldEnd) == to) {
            anchor = oldStart;
            edge = oldEnd;
        }
        if (anchor != from || edge != to) setEditorSelection(connection, anchor, edge);
    }

    private void setEditorSelection(InputConnection connection, int anchor, int edge) {
        if (connection.setSelection(anchor, edge)) { start = anchor; end = edge; }
    }

    private void clearMark() {
        composing = false;
        checkingMarkEnd = false;
        observedMark = null;
        if (cursorRequest != null) { cursorRequest.complete(false); cursorRequest = null; }
        markSequence = 0;
        markStart = markEnd = -1;
        beforeMarkStart = beforeMarkEnd = -1;
    }

    /** Absolute edits from the Mac have a complete basis. A long filtered mark has a bounded sample. */
    private record EditRange(int from, int to, int offset, String text) {
        boolean clipped() { return from < offset || to > (long) offset + text.length(); }
        int before(int left) { return Math.min(MAX_CONTEXT_LENGTH, Math.max(0, left - offset)); }
        int after(int right) { return (int) Math.min(MAX_CONTEXT_LENGTH, Math.max(0L, (long) offset + text.length() - right)); }

        boolean matches(SurroundingText live) {
            int at = offset - live.getOffset();
            if (!clipped()) return at >= 0 && at <= live.getText().length() - text.length()
                    && TextUtils.regionMatches(live.getText(), at, text, 0, text.length());
            int first = Math.max(0, -at), end = (int) Math.min(text.length(), (long) live.getText().length() - at);
            return end > first && TextUtils.regionMatches(live.getText(), at + first, text, first, end - first);
        }
    }

    private void checkContext(InputConnection connection, int a, int b, EditRange range, ComposingTextMarker expected, Consumer<SurroundingText> complete) {
        int left = Math.min(a, b), right = Math.max(a, b);
        int before = range.before(left), after = range.after(right);
        // One extra UTF-16 unit distinguishes a complete suffix from a clipped host window.
        int probeAfter = range.text.length() < MAX_CONTEXT_LENGTH ? after + 1 : after;
        int flags = expected != null ? InputConnection.GET_TEXT_WITH_STYLES : 0;
        readForEdit(() -> {
            SurroundingText live = connection.getSurroundingText(before, probeAfter, flags);
            if (expected != null && !expected.visibleIn(live, range.from, range.to)
                    && !expected.visibleAtCursor(connection, live, range.from, range.to)) return null;
            return live;
        }, live -> {
            boolean matches = selectionMatches(live, left, right) && range.matches(live);
            complete.accept(matches ? live : null);
        });
    }

    private static boolean selectionMatches(SurroundingText live, int left, int right) {
        return live != null && live.getOffset() >= 0
                && (long) live.getOffset() + Math.min(live.getSelectionStart(), live.getSelectionEnd()) == left
                && (long) live.getOffset() + Math.max(live.getSelectionStart(), live.getSelectionEnd()) == right;
    }

    /** Follow the real insertion point after navigation, without overwriting a newly selected word. */
    private void insertAtCaret(InputConnection connection, JSONObject edit) {
        if (isPrivateEditor(getCurrentInputEditorInfo())) {
            // Private editors may coalesce selection reports. Let Android place the text at
            // its live caret without requesting the contents of the field.
            readForEdit(() -> connection.getCursorCapsMode(0), ignored -> {
                if (editorHasCaret && start >= 0 && start == end) applyBatch(connection, edit, -1);
            });
            return;
        }
        readForEdit(() -> connection.getSurroundingText(0, 0, 0), live -> {
            if (live == null || live.getSelectionStart() != live.getSelectionEnd()) return;
            start = end = live.getOffset() < 0 ? -1 : live.getOffset() + live.getSelectionStart();
            applyBatch(connection, edit, -1);
        });
    }

    private void applyBatch(InputConnection connection, JSONObject edit, int from) {
        selectionReported = false;
        ComposingTextMarker mark;
        connection.beginBatchEdit();
        try {
            mark = apply(connection, edit, from);
        } finally {
            connection.endBatchEdit();
        }
        if (markSequence == ack && composing) confirmMark(connection, edit, mark);
    }

    /** Keep subsequent edits behind an editor read without blocking the input-method thread. */
    private <T> void readForEdit(Supplier<T> read, Consumer<T> complete) {
        editPending = true;
        long version = ++revision;
        contextReader.removeCallbacksAndMessages(null);
        contextReader.post(() -> {
            T result = read.get();
            AvoInputProvider.main.post(() -> {
                if (!attached || revision != version) return;
                editPending = false;
                complete.accept(result);
                publish();
            });
        });
    }

    private void sendKey(InputConnection connection, JSONObject edit, boolean down) {
        int code = edit.optInt("keyCode", KeyEvent.KEYCODE_UNKNOWN);
        if (code <= KeyEvent.KEYCODE_UNKNOWN || code > KeyEvent.getMaxKeyCode()) {
            publish();
            return;
        }
        int repeat = edit.optInt("repeatCount", 0);
        int meta = edit.optInt("metaState");
        long now = SystemClock.uptimeMillis();
        long pressed = down && repeat == 0 ? now : keyDownTimes.get(code, now);
        if (down) {
            keyDownTimes.put(code, pressed);
            // A shortcut or extended selection can invalidate the caret before a private
            // editor reports its result. AppKit can still send ordinary, unpositioned text.
            if (isPrivateEditor(getCurrentInputEditorInfo()) && !KeyEvent.metaStateHasNoModifiers(meta)) {
                editorHasCaret = false;
                start = end = -1;
            }
        } else keyDownTimes.delete(code);
        selectionReported = false;
        // Native EditText tracks selection extension from Shift key events in its editable
        // buffer. Keep the modifier local to this press, including repeats and focus changes.
        boolean shifted = down && (meta & KeyEvent.META_SHIFT_ON) != 0 && !KeyEvent.isModifierKey(code);
        int shiftKey = (meta & KeyEvent.META_SHIFT_RIGHT_ON) != 0 ? KeyEvent.KEYCODE_SHIFT_RIGHT : KeyEvent.KEYCODE_SHIFT_LEFT;
        if (shifted) sendEditorKey(connection, now, now, true, shiftKey, 0, meta);
        sendEditorKey(connection, pressed, now, down, code, repeat, meta);
        if (shifted) sendEditorKey(connection, now, now, false, shiftKey, 0,
                meta & ~(KeyEvent.META_SHIFT_ON | KeyEvent.META_SHIFT_LEFT_ON | KeyEvent.META_SHIFT_RIGHT_ON));
        // sendKeyEvent only queues the key. Order the receipt after a synchronous editor
        // query. Zero capitalization flags return no text and work on secondary displays.
        readForEdit(() -> connection.getCursorCapsMode(0), ignored -> {});
    }

    private static void sendEditorKey(InputConnection connection, long pressed, long now, boolean down,
                                      int code, int repeat, int meta) {
        connection.sendKeyEvent(new KeyEvent(pressed, now, down ? KeyEvent.ACTION_DOWN : KeyEvent.ACTION_UP,
                code, repeat, meta, KeyCharacterMap.VIRTUAL_KEYBOARD, 0,
                KeyEvent.FLAG_SOFT_KEYBOARD | KeyEvent.FLAG_KEEP_TOUCH_MODE));
    }

    private ComposingTextMarker apply(InputConnection c, JSONObject edit, int from) {
        String action = edit.optString("action");
        if ("finish".equals(action)) {
            c.finishComposingText();
            clearMark();
            return null;
        }
        if ("cancel".equals(action)) {
            if (composing && c.setComposingText("", 1)) start = end = markStart;
            c.finishComposingText();
            clearMark();
            return null;
        }
        boolean commit = "commit".equals(action);
        if (!commit && !"mark".equals(action)) return null;
        String text = edit.optString("text");
        if (edit.has("from") && from < 0) {
            if (!c.finishComposingText()) return null;
            clearMark();
        }
        int anchor = from >= 0 ? from : Math.min(start, end);
        if (composing) anchor = markStart;
        if (commit) {
            if (!c.commitText(text, 1)) return null;
            if (anchor >= 0) start = end = anchor + text.length();
            clearMark();
            return null;
        }
        ComposingTextMarker mark = text.isEmpty() || isPrivateEditor(getCurrentInputEditorInfo()) ? null : new ComposingTextMarker();
        if (!c.setComposingText(mark == null ? text : mark.annotate(text), 1)) return null;
        observedMark = null;
        // A custom editor may accept composing text without reporting its selection.
        if (!composing || from >= 0) { beforeMarkStart = start; beforeMarkEnd = end; }
        composing = !text.isEmpty();
        markSequence = composing ? ack : 0;
        if (text.isEmpty()) { c.finishComposingText(); markStart = markEnd = -1; }
        else if (anchor >= 0) { markStart = anchor; markEnd = anchor + text.length(); }
        start = end = anchor < 0 ? -1 : anchor + text.length();
        return mark;
    }

    private static SurroundingText readMarkContext(InputConnection connection, int anchor, int length, ComposingTextMarker mark) {
        int flags = InputConnection.GET_TEXT_WITH_STYLES;
        SurroundingText live = connection.getSurroundingText(Math.min(length, MAX_CONTEXT_LENGTH), 0, flags);
        // A filter can expand the text (for example, ß to SS). Read the rest only
        // when a composing span reaches the clipped edge of the first read.
        if (live == null || anchor < 0 || live.getOffset() <= anchor) return live;
        int caret = live.getOffset() + live.getSelectionEnd();
        if ((long) caret - anchor <= MAX_CONTEXT_LENGTH && mark.visibleIn(live, live.getOffset(), caret))
            return connection.getSurroundingText(caret - anchor, 0, flags);
        return live;
    }

    private record MarkRead(SurroundingText live, boolean markerAtCursor) {}

    private void confirmMark(InputConnection connection, JSONObject edit, ComposingTextMarker mark) {
        String text = edit.optString("text");
        int anchor = markStart;
        int a = edit.optInt("caretStart", text.length()), b = edit.optInt("caretEnd", a);
        boolean select = a >= 0 && a <= b && b <= text.length() && (a != text.length() || b != a);
        int target = edit.optInt("from", -1), replaced = edit.optInt("to", target) - target;
        JSONObject basis = edit.optJSONObject("basis");
        boolean changedRange = replaced > 0 && basis != null && (replaced != text.length()
                || !basis.optString("text").startsWith(text, target - basis.optInt("offset")));
        // Read after endBatchEdit. Reports for the previous edit can arrive while this mark
        // is in flight. Settle its ownership before acknowledging it to the Mac.
        readForEdit(() -> {
            if (mark != null) {
                SurroundingText live = readMarkContext(connection, anchor, text.length(), mark);
                int caret = live == null ? -1 : live.getOffset() + live.getSelectionEnd();
                boolean markerAtCursor = !mark.visibleIn(live, anchor, caret) && mark.visibleAtCursor(connection, live, anchor, caret);
                return new MarkRead(live, markerAtCursor);
            }
            connection.getCursorCapsMode(0); // An ordered editor query that returns no text.
            return new MarkRead(null, false);
        }, reading -> {
            SurroundingText live = reading.live;
            boolean readable = live != null && live.getOffset() >= 0;
            boolean unreported = !selectionReported && (readable || replaced > 0);
            boolean filtered = false;
            if (!composing || unreported) {
                // A queued request can succeed while the editor rejects or truncates the mark.
                int caret = live == null ? -1 : live.getOffset() + live.getSelectionEnd();
                int first = caret - text.length();
                boolean displaced = Math.min(start, end) == first && Math.abs(end - start) == replaced;
                boolean changedAtTarget = changedRange && (displaced || unreported && first == target);
                // WebView may omit both the styles and a second selection report when
                // the Mac updates the same acknowledged mark with identical text.
                boolean atKnownMark = unreported && replaced == 0 && first == anchor
                        && ((!edit.has("from") && edit.optLong("afterMark", 0) > 0)
                                || beforeMarkStart == anchor && beforeMarkEnd == anchor);
                if (!textEndsAtCaret(live, first, text)
                        || !(changedAtTarget || atKnownMark || mark.visibleIn(live, first, caret)
                                || first == anchor && reading.markerAtCursor)) {
                    if (!readable || live.getSelectionStart() != live.getSelectionEnd()
                            || !(mark.visibleIn(live, anchor, caret) || reading.markerAtCursor)) {
                        clearMark();
                        if (unreported && readable) {
                            start = live.getOffset() + live.getSelectionStart();
                            end = caret;
                        }
                        return;
                    }
                    first = anchor;
                    filtered = true;
                }
                composing = true;
                markSequence = ack;
                markStart = first;
                start = end = markEnd = caret;
            }
            if (select) {
                int from = markStart, length = markEnd - markStart;
                if (selectionReported || unreported) {
                    if (from < 0 || length < 0) return;
                } else if (!textEndsAtCaret(live, anchor, text)) return;
                int first = a == text.length() ? length : Math.min(a, length);
                int last = b == text.length() ? length : Math.min(b, length);
                setEditorSelection(connection, from + first, from + last);
            }
            if (readable && markStart >= 0 && markEnd > markStart) {
                MarkVerification verification = mark.visibleIn(live, markStart, markEnd) ? MarkVerification.SURROUNDING_TEXT
                        : reading.markerAtCursor ? MarkVerification.CURSOR_TEXT : MarkVerification.CURSOR_ANCHOR;
                if (!filtered && verification != MarkVerification.CURSOR_ANCHOR) {
                    observedMark = new ObservedMark(mark, verification, null, null);
                } else if (select && Math.min(start, end) < live.getOffset()) {
                    // The requested caret moved outside the suffix read before setSelection.
                    boolean useRange = filtered;
                    int left = Math.min(start, end), right = Math.max(start, end);
                    readForEdit(() -> connection.getSurroundingText(MAX_CONTEXT_LENGTH / 2, MAX_CONTEXT_LENGTH / 2, 0),
                            selected -> {
                                if (selectionMatches(selected, left, right)) rememberMark(mark, selected, verification, useRange);
                                else clearMark();
                            });
                } else {
                    rememberMark(mark, live, verification, filtered);
                }
            }
        });
    }

    private void rememberMark(ComposingTextMarker mark, SurroundingText live, MarkVerification verification, boolean filtered) {
        if (live == null || live.getOffset() < 0 || markSequence != ack) { clearMark(); return; }
        int first = Math.max(markStart, live.getOffset());
        int last = (int) Math.min(markEnd, (long) live.getOffset() + live.getText().length());
        if (last <= first) { clearMark(); return; }
        last = first + Math.min(last - first, MAX_CONTEXT_LENGTH);
        String seen = live.getText().subSequence(first - live.getOffset(), last - live.getOffset()).toString();
        EditRange sample = new EditRange(markStart, markEnd, first, seen);
        JSONObject basis = filtered ? object("generation", generation, "start", start, "end", end,
                "from", markStart, "to", markEnd, "offset", first, "text", seen) : null;
        observedMark = new ObservedMark(mark, verification, sample, basis);
    }

    private static boolean textEndsAtCaret(SurroundingText live, int anchor, String text) {
        int checked = Math.min(text.length(), MAX_CONTEXT_LENGTH);
        return anchor >= 0 && live != null && live.getOffset() >= 0 && live.getSelectionStart() == live.getSelectionEnd()
                && (long) live.getOffset() + live.getSelectionEnd() == (long) anchor + text.length()
                && live.getText().toString().regionMatches(live.getSelectionEnd() - checked, text, text.length() - checked, checked);
    }

    private boolean selectionOutsideMark(int anchor, int edge) {
        return markSequence != 0 && markStart >= 0 && markEnd > markStart && anchor >= 0 && edge >= 0
                && (Math.min(anchor, edge) < markStart || Math.max(anchor, edge) > markEnd);
    }

    private void settleMarkEnd(InputConnection connection, SurroundingText live, boolean markerAtCursor) {
        if (!checkingMarkEnd) return;
        checkingMarkEnd = false;
        boolean movedOutside = selectionOutsideMark(start, end);
        if (live != null && live.getOffset() >= 0) {
            int a = live.getOffset() + live.getSelectionStart(), b = live.getOffset() + live.getSelectionEnd();
            if (movedOutside) {
                // A delayed report can place the caret outside a word it is still editing.
                if (!selectionOutsideMark(a, b)) return;
            } else if ((observedMark != null && observedMark.marker.visibleIn(live, markStart, markEnd)) || markerAtCursor) return;
            // Editors can omit styles. A displaced selection does not describe a live caret
            // still inside the acknowledged mark. Never carry it onto an unrelated selection.
            if (a == b && a >= markStart && a <= markEnd && (start != a || end != b)) return;
        }
        if (movedOutside && connection != null) connection.finishComposingText();
        clearMark();
    }

    @Override public void onUpdateSelection(int oldStart, int oldEnd, int newStart, int newEnd, int candidatesStart, int candidatesEnd) {
        super.onUpdateSelection(oldStart, oldEnd, newStart, newEnd, candidatesStart, candidatesEnd);
        if (checkingMarkEnd && editPending) return; // The pending cursor snapshot settles this report.
        if (candidatesStart < 0 && composing && markSequence != 0 && !editPending
                && attached && !isPrivateEditor(getCurrentInputEditorInfo())) {
            // A selection report can predate an already acknowledged mark. Verify the reported
            // selection and composing spans before retiring the Mac's candidate.
            checkingMarkEnd = true;
            start = newStart;
            end = newEnd;
            InputConnection connection = getCurrentInputConnection();
            if (observedMark != null && observedMark.verification == MarkVerification.CURSOR_ANCHOR && connection != null) {
                verifyMark(connection, current -> {
                    checkingMarkEnd = false;
                    if (!current) clearMark();
                });
            } else publish();
            return;
        }
        // Android can report the preceding edit's selection after the new mark was sent.
        // Its first composing range or a different selection identifies the new state.
        if (composing && markSequence != 0 && candidatesStart < 0 && beforeMarkStart >= 0
                && newStart == beforeMarkStart && newEnd == beforeMarkEnd) return;
        beforeMarkStart = beforeMarkEnd = -1;
        editorHasCaret = newStart >= 0 && newStart == newEnd;
        if (editPending && (oldStart != newStart || oldEnd != newEnd)) {
            displacedStart = oldStart;
            displacedEnd = oldEnd;
        }
        selectionReported = true;
        boolean hasMark = candidatesStart >= 0;
        if (!hasMark && !(editPending && markSequence == ack)) markSequence = 0;
        if (start == newStart && end == newEnd && markStart == candidatesStart && markEnd == candidatesEnd
                && composing == hasMark) return;
        checkingMarkEnd = false;
        start = newStart; end = newEnd; markStart = candidatesStart; markEnd = candidatesEnd;
        composing = hasMark;
        if (attached) publish();
    }

    private JSONObject state(boolean contextPending) {
        return object("kind", "state", "session", session, "generation", generation, "ack", ack, "start", start, "end", end,
                "markStart", markStart, "markEnd", markEnd, "markSequence", markSequence == 0 ? null : markSequence,
                "privateEditor", isPrivateEditor(getCurrentInputEditorInfo()), "contextPending", contextPending,
                "cursorAnchor", cursorAnchor == null ? null : cursorAnchor.json());
    }

    private void publishState(JSONObject state) {
        sentInitialState = true;
        AvoInputProvider.publish(state);
        if (editWaitingForMark != null) {
            JSONObject edit = editWaitingForMark;
            editWaitingForMark = null;
            AvoInputProvider.main.post(() -> receive(edit));
        }
    }

    private void publish() {
        if (editPending) return;
        long version = ++revision;
        EditorInfo info = getCurrentInputEditorInfo();
        InputConnection connection = getCurrentInputConnection();
        contextReader.removeCallbacksAndMessages(null);
        // Android includes the entire selection in addition to the text requested on each side.
        int selected = start >= 0 && end >= 0 ? Math.abs(end - start) : 0;
        boolean readContext = connection != null && !isPrivateEditor(info) && selected <= MAX_CONTEXT_LENGTH;
        // Moving outside the word finishes it even when the editor still reports a composing span.
        if (selectionOutsideMark(start, end)) checkingMarkEnd = true;
        if (!readContext) {
            settleMarkEnd(connection, null, false);
            publishState(state(false));
            return;
        }
        // The first snapshot enables direct editing on the Mac. Later edits can be acknowledged
        // while context refreshes unless the composition is still being checked.
        if (!checkingMarkEnd && sentInitialState) publishState(state(true));
        int side = Math.min(512, (MAX_CONTEXT_LENGTH - selected) / 2);
        int flags = checkingMarkEnd ? InputConnection.GET_TEXT_WITH_STYLES : 0;
        ComposingTextMarker cursorMark = checkingMarkEnd && observedMark != null && observedMark.verification == MarkVerification.CURSOR_TEXT ? observedMark.marker : null;
        int from = markStart, to = markEnd;
        // An editor may be busy. Fetch reconversion context off the IME thread and discard late replies.
        contextReader.post(() -> {
            SurroundingText context = connection.getSurroundingText(side, side, flags);
            boolean markerAtCursor = cursorMark != null && cursorMark.visibleAtCursor(connection, context, from, to);
            AvoInputProvider.main.post(() -> {
                if (!attached || active != this || revision != version) return;
                if (context == null || context.getOffset() < 0 || context.getText().length() > MAX_CONTEXT_LENGTH) {
                    settleMarkEnd(connection, null, false);
                    publishState(state(false));
                    return;
                }
                // Some editors provide their first absolute selection with the surrounding text.
                settleMarkEnd(connection, context, markerAtCursor);
                int firstSelected = context.getOffset() + context.getSelectionStart();
                int lastSelected = context.getOffset() + context.getSelectionEnd();
                // BaseInputConnection sorts the selection in surrounding text. Keep the
                // direction reported or requested for this same range.
                boolean alreadyReversed = start > end && firstSelected == end && lastSelected == start;
                if (!alreadyReversed) { start = firstSelected; end = lastSelected; }
                // Android counts UTF-16 units. A cut surrogate would become a different
                // character on the UTF-8 wire and make a later replacement fail validation.
                String text = context.getText().toString();
                int first = 0, limit = text.length();
                if (first < limit && Character.isLowSurrogate(text.charAt(first))) first++;
                if (first < limit && Character.isHighSurrogate(text.charAt(limit - 1))) limit--;
                JSONObject snapshot = state(false);
                try {
                    snapshot.put("text", text.substring(first, limit));
                    snapshot.put("offset", context.getOffset() + first);
                } catch (JSONException impossible) { throw new AssertionError(impossible); }
                publishState(snapshot);
            });
        });
    }

    private static boolean isPrivateEditor(EditorInfo info) {
        if (info == null) return true;
        int type = info.inputType & (InputType.TYPE_MASK_CLASS | InputType.TYPE_MASK_VARIATION);
        return type == (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD)
                || type == (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD)
                || type == (InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD)
                || type == (InputType.TYPE_CLASS_NUMBER | InputType.TYPE_NUMBER_VARIATION_PASSWORD)
                || (info.imeOptions & EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING) != 0;
    }

    private static JSONObject object(Object... pairs) {
        JSONObject value = new JSONObject();
        try {
            for (int i = 0; i < pairs.length; i += 2) value.put((String) pairs[i], pairs[i + 1]);
        } catch (JSONException impossible) { throw new AssertionError(impossible); }
        return value;
    }
}
