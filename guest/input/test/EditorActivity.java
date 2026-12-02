package com.avodroid.tests.input;

import android.app.Activity;
import android.content.*;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.InputFilter;
import android.text.InputType;
import android.text.Selection;
import android.view.KeyEvent;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.CursorAnchorInfo;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputConnectionWrapper;
import android.view.inputmethod.InputMethodInfo;
import android.view.inputmethod.InputMethodManager;
import android.view.inputmethod.InputMethodSubtype;
import android.view.inputmethod.SurroundingText;
import android.view.inputmethod.TextAttribute;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.EditText;
import android.widget.LinearLayout;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import org.json.JSONTokener;

/** A native or web editor that records paste keys and clipboard changes during input. */
public final class EditorActivity extends Activity {
    private ClipboardManager clipboard;
    private EditText field;
    private EditText nextField;
    private Editable unreportedText;
    private InputConnection nativeConnection;
    private WebView web;
    private InputConnection webConnection;
    private boolean initialized;
    private int pasteKeys;
    private boolean clipboardChanged;
    private String prefixOn;
    private boolean holdMarkRead;
    private boolean batchingSelection;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        checkKeyboardSubtype();
        try {
            getContentResolver().call(Uri.parse("content://com.avodroid.input.editor"), "connect", null, null);
            throw new AssertionError("an ordinary app could access the input endpoint");
        } catch (SecurityException expected) {}
        clipboard = getSystemService(ClipboardManager.class);
        if (getIntent().getBooleanExtra("web", false)) {
            web = new WebView(this) {
                @Override public InputConnection onCreateInputConnection(EditorInfo info) {
                    webConnection = super.onCreateInputConnection(info);
                    return webConnection;
                }
            };
            web.getSettings().setJavaScriptEnabled(true);
            web.setWebViewClient(new WebViewClient() {
                @Override public void onPageFinished(WebView view, String url) {
                    web.requestFocus();
                    web.evaluateJavascript("document.querySelector('input').focus(); window.ended = 0;"
                            + "document.addEventListener('compositionend', () => window.ended++)", ignored -> write("page", "ready"));
                }
            });
            setContentView(web);
            String type = getIntent().getBooleanExtra("password", false) ? "password" : "text";
            web.loadDataWithBaseURL(null, "<meta name='viewport' content='width=device-width'>"
                    + "<input type='" + type + "' autofocus style='position:fixed;inset:0;width:100%;height:100%'>", "text/html", "UTF-8", null);
        } else {
            if (getIntent().getBooleanExtra("unknownSelection", false)) {
                unreportedText = Editable.Factory.getInstance().newEditable("");
                Selection.setSelection(unreportedText, 0);
            }
            field = new EditText(this) {
                @Override public InputConnection onCreateInputConnection(EditorInfo info) {
                    if (unreportedText == null) {
                        nativeConnection = super.onCreateInputConnection(info);
                        return rangeEditor(nativeConnection);
                    }
                    info.inputType = InputType.TYPE_CLASS_TEXT;
                    if (getIntent().getBooleanExtra("noLearning", false)) {
                        info.imeOptions = EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING;
                    }
                    return new BaseInputConnection(this, true) {
                        @Override public Editable getEditable() { return unreportedText; }
                    };
                }
            };
            field.setSingleLine(true);
            int maxLength = getIntent().getIntExtra("maxLength", 0);
            if (maxLength > 0) field.setFilters(new InputFilter[]{new InputFilter.LengthFilter(maxLength)});
            if (getIntent().getBooleanExtra("allCaps", false)) {
                field.setFilters(new InputFilter[]{new InputFilter.AllCaps(java.util.Locale.ROOT)});
            }
            if (getIntent().getBooleanExtra("password", false)) {
                field.setInputType(android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD);
            }
            field.setShowSoftInputOnFocus(false);
            if (getIntent().getBooleanExtra("twoFields", false)) {
                LinearLayout fields = new LinearLayout(this);
                fields.setOrientation(LinearLayout.VERTICAL);
                nextField = new EditText(this);
                nextField.setSingleLine(true);
                nextField.setShowSoftInputOnFocus(false);
                nextField.setText("cat");
                nextField.setSelection(nextField.length());
                fields.addView(field);
                fields.addView(nextField);
                setContentView(fields);
            } else setContentView(field);
            field.requestFocus();
        }
        IntentFilter filter = new IntentFilter(getPackageName() + ".READ");
        filter.addAction(getPackageName() + ".BUSY");
        filter.addAction(getPackageName() + ".RESTART");
        if (getIntent().hasExtra("rangeEditor")) {
            filter.addAction(getPackageName() + ".BATCH");
            filter.addAction(getPackageName() + ".END_MARK");
            filter.addAction(getPackageName() + ".REPLACE_MARK");
            filter.addAction(getPackageName() + ".PREFIX");
            filter.addAction(getPackageName() + ".REPORT_SELECTION");
        }
        if (nextField != null) filter.addAction(getPackageName() + ".NEXT_FIELD");
        registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED);
    }

    private InputConnection rangeEditor(InputConnection base) {
        String mode = getIntent().getStringExtra("rangeEditor");
        if (base == null || mode == null) return base;
        boolean unstyled = mode.equals("noMarkInfo") || mode.equals("dropFirstCursor");
        return new InputConnectionWrapper(base, false) {
            int previousStart, previousEnd;
            boolean skipCursor = mode.equals("dropFirstCursor");
            @Override public CharSequence getTextBeforeCursor(int count, int flags) {
                return super.getTextBeforeCursor(count, unstyled ? 0 : flags);
            }
            @Override public CharSequence getTextAfterCursor(int count, int flags) {
                return super.getTextAfterCursor(count, unstyled ? 0 : flags);
            }
            @Override public CharSequence getSelectedText(int flags) {
                return super.getSelectedText(unstyled ? 0 : flags);
            }
            @Override public boolean requestCursorUpdates(int update, int filter) {
                // This editor can report the insertion marker on demand, without monitoring
                // or per-character bounds. Its first request during composition gets no reply.
                if (mode.equals("dropFirstCursor") && ((update | filter)
                        & (CURSOR_UPDATE_MONITOR | CURSOR_UPDATE_FILTER_CHARACTER_BOUNDS)) != 0) return false;
                if (skipCursor && BaseInputConnection.getComposingSpanStart(field.getText()) >= 0) {
                    skipCursor = false;
                    return true;
                }
                if (mode.equals("dropFirstCursor")) {
                    field.post(() -> {
                        Editable text = field.getText();
                        int from = BaseInputConnection.getComposingSpanStart(text), to = BaseInputConnection.getComposingSpanEnd(text);
                        CursorAnchorInfo.Builder anchor = new CursorAnchorInfo.Builder()
                                .setSelectionRange(field.getSelectionStart(), field.getSelectionEnd());
                        if (from >= 0 && to > from) anchor.setComposingText(from, text.subSequence(from, to).toString());
                        getSystemService(InputMethodManager.class).updateCursorAnchorInfo(field, anchor.build());
                    });
                    return true;
                }
                return !mode.equals("noMarkInfo") && super.requestCursorUpdates(update, filter);
            }
            @Override public SurroundingText getSurroundingText(int before, int after, int flags) {
                if (holdMarkRead && (flags & InputConnection.GET_TEXT_WITH_STYLES) != 0) {
                    holdMarkRead = false;
                    write("reading", "ready");
                    try (FileInputStream release = openFileInput("resume")) { release.read(); }
                    catch (IOException error) { throw new IllegalStateException(error); }
                }
                SurroundingText snapshot = super.getSurroundingText(before, after, unstyled || mode.equals("plainSurrounding") ? 0 : flags);
                // The idle context read is symmetric. Mutate after the ranged edit's read.
                if ("read".equals(prefixOn) && before != after) {
                    prefixOn = null;
                    field.post(() -> field.getText().insert(0, "X"));
                }
                return snapshot;
            }
            @Override public boolean setComposingRegion(int from, int to) {
                return !mode.equals("native") || super.setComposingRegion(from, to);
            }
            @Override public boolean setComposingRegion(int from, int to, TextAttribute attribute) {
                return !mode.equals("native") || super.setComposingRegion(from, to, attribute);
            }
            @Override public boolean setSelection(int start, int end) {
                insertPrefix("select");
                if (mode.equals("formatter") && start != end && field.length() > 0
                        && Character.isLowerCase(field.getText().charAt(0))) {
                    String first = field.getText().subSequence(0, 1).toString();
                    field.getText().replace(0, 1, first.toUpperCase(java.util.Locale.ROOT));
                }
                return mode.equals("ignoreSelection") || super.setSelection(start, end);
            }
            @Override public boolean beginBatchEdit() {
                insertPrefix("write");
                previousStart = field.getSelectionStart();
                previousEnd = field.getSelectionEnd();
                return super.beginBatchEdit();
            }
            @Override public boolean setComposingText(CharSequence text, int cursor) {
                if (mode.equals("rejectMark")) return super.setSelection(previousEnd, previousEnd);
                return super.setComposingText(text, cursor);
            }
            @Override public boolean endBatchEdit() {
                boolean result = super.endBatchEdit();
                boolean lateMark = (mode.equals("lateMark") || mode.equals("lateCaret"))
                        && BaseInputConnection.getComposingSpanStart(field.getText()) >= 0;
                if (!batchingSelection && previousStart != previousEnd && (lateMark || mode.equals("rejectMark"))) {
                    // The selection callback can lag behind the editor read that acknowledges a mark.
                    int start = mode.equals("lateCaret") ? previousEnd : previousStart;
                    getSystemService(InputMethodManager.class).updateSelection(field, start, previousEnd, -1, -1);
                }
                return result;
            }
            private void insertPrefix(String event) {
                if (event.equals(prefixOn)) {
                    prefixOn = null;
                    field.getText().insert(0, "X");
                }
            }
        };
    }

    private void checkKeyboardSubtype() {
        for (InputMethodInfo ime : getSystemService(InputMethodManager.class).getInputMethodList()) {
            if (!"com.avodroid.input/.AvoInputService".equals(ime.getId())) continue;
            for (int i = 0; i < ime.getSubtypeCount(); i++) {
                InputMethodSubtype subtype = ime.getSubtypeAt(i);
                if ("keyboard".equals(subtype.getMode()) && subtype.isAsciiCapable()) return;
            }
        }
        throw new AssertionError("Android Settings needs an ASCII-capable Avo Input keyboard subtype");
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (!focused || initialized) return;
        initialized = true;
        String kind = getIntent().getStringExtra("clip");
        if ("uri".equals(kind)) {
            clipboard.setPrimaryClip(ClipData.newRawUri("file", Uri.parse("content://" + getPackageName() + ".files/item")));
        } else if ("empty".equals(kind)) {
            clipboard.clearPrimaryClip();
        } else {
            clipboard.setPrimaryClip(ClipData.newPlainText("seed", "SEED"));
        }
        long before = clipTimestamp();
        clipboard.addPrimaryClipChangedListener(() -> {
            if (clipTimestamp() != before) clipboardChanged = true;
        });
        write("ready", "ready");
    }

    private long clipTimestamp() {
        ClipDescription description = clipboard.getPrimaryClipDescription();
        return description == null ? -1 : description.getTimestamp();
    }

    @Override public boolean dispatchKeyEvent(KeyEvent key) {
        if (key.getAction() == KeyEvent.ACTION_DOWN && key.getKeyCode() == KeyEvent.KEYCODE_V
                && key.isCtrlPressed()) pasteKeys++;
        return super.dispatchKeyEvent(key);
    }

    private void onWebConnection(Runnable operation) {
        Handler handler = webConnection.getHandler();
        if (handler == null || handler.getLooper() == Looper.myLooper()) operation.run();
        else handler.post(operation);
    }

    private final BroadcastReceiver receiver = new BroadcastReceiver() {
        @Override public void onReceive(Context context, Intent intent) {
            if ((getPackageName() + ".REPLACE_MARK").equals(intent.getAction())) {
                nativeConnection.setComposingRegion(intent.getIntExtra("from", -1), intent.getIntExtra("to", -1));
                Editable value = field.getText();
                write("region", BaseInputConnection.getComposingSpanStart(value) + "," + BaseInputConnection.getComposingSpanEnd(value));
                return;
            }
            if ((getPackageName() + ".END_MARK").equals(intent.getAction())) {
                boolean all = intent.getBooleanExtra("selectAll", false);
                if (web == null) {
                    field.clearComposingText();
                    if (all) field.selectAll();
                } else onWebConnection(() -> {
                    webConnection.finishComposingText();
                    webConnection.getSurroundingText(1, 1, 0);
                    runOnUiThread(() -> web.evaluateJavascript((all ? "document.querySelector('input').select();" : "") + "window.ended",
                            count -> write("ended", count)));
                });
                return;
            }
            if ((getPackageName() + ".BATCH").equals(intent.getAction())) {
                batchingSelection = intent.getBooleanExtra("begin", false);
                if (web != null) {
                    boolean begin = batchingSelection;
                    onWebConnection(() -> {
                        if (begin) webConnection.beginBatchEdit(); else webConnection.endBatchEdit();
                        write("batched", begin ? "on" : "off");
                    });
                } else if (batchingSelection) field.beginBatchEdit();
                else field.endBatchEdit();
                return;
            }
            if ((getPackageName() + ".REPORT_SELECTION").equals(intent.getAction())) {
                int caret = intent.getIntExtra("caret", -1);
                if (web != null) {
                    getSystemService(InputMethodManager.class).updateSelection(web, caret, caret, -1, -1);
                    return;
                }
                int from = BaseInputConnection.getComposingSpanStart(field.getText());
                int to = BaseInputConnection.getComposingSpanEnd(field.getText());
                if (from >= 0 && to > from) {
                    if (caret >= 0) {
                        getSystemService(InputMethodManager.class).updateSelection(field, caret, caret, from, to);
                        return;
                    }
                    if (intent.getBooleanExtra("atCaret", false)) from = to;
                    holdMarkRead = intent.getBooleanExtra("holdRead", false);
                    if (intent.getBooleanExtra("retire", false)) {
                        field.clearComposingText();
                        field.setSelection(from, to);
                    }
                    getSystemService(InputMethodManager.class).updateSelection(field, from, to, -1, -1);
                }
                return;
            }
            if ((getPackageName() + ".PREFIX").equals(intent.getAction())) {
                prefixOn = intent.getStringExtra("when");
                return;
            }
            if ((getPackageName() + ".NEXT_FIELD").equals(intent.getAction())) {
                field = nextField;
                field.requestFocus();
                return;
            }
            if ((getPackageName() + ".RESTART").equals(intent.getAction())) {
                getSystemService(InputMethodManager.class).restartInput(field);
                return;
            }
            if ((getPackageName() + ".BUSY").equals(intent.getAction())) {
                write("busy", "ready");
                android.os.SystemClock.sleep(500);
                return;
            }
            ClipData clip = clipboard.getPrimaryClip();
            String before = "empty";
            if (clip != null) {
                ClipData.Item item = clip.getItemAt(0);
                before = item.getUri() != null ? item.getUri().toString() : item.getText().toString();
            }
            final String suffix = "|" + before + "|" + pasteKeys + "|" + clipboardChanged;
            if (unreportedText != null) write("result", unreportedText + suffix);
            else if (web == null) write("result", field.getText() + suffix);
            else web.evaluateJavascript("document.querySelector('input').value", value -> {
                try { write("result", new JSONTokener(value).nextValue() + suffix); }
                catch (org.json.JSONException error) { throw new IllegalStateException(error); }
            });
        }
    };

    private void write(String name, String text) {
        try (FileOutputStream out = openFileOutput(name, MODE_PRIVATE)) {
            out.write(text.getBytes(StandardCharsets.UTF_8));
        } catch (IOException error) { throw new IllegalStateException(error); }
    }

    @Override public void onDestroy() {
        unregisterReceiver(receiver);
        super.onDestroy();
    }

    /** A private, grantable URI like the file or image another app copied. */
    public static final class Files extends ContentProvider {
        @Override public boolean onCreate() { return true; }
        @Override public String getType(Uri uri) { return "application/octet-stream"; }
        @Override public Cursor query(Uri uri, String[] p, String s, String[] a, String o) { return null; }
        @Override public Uri insert(Uri uri, ContentValues values) { throw new UnsupportedOperationException(); }
        @Override public int delete(Uri uri, String s, String[] a) { throw new UnsupportedOperationException(); }
        @Override public int update(Uri uri, ContentValues v, String s, String[] a) { throw new UnsupportedOperationException(); }
    }
}
