package com.avodroid.input;

import android.text.Annotation;
import android.text.SpannableString;
import android.text.Spanned;
import android.text.TextUtils;
import android.text.style.UnderlineSpan;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.SurroundingText;
import java.util.UUID;

/** Identifies one Mac preedit in a styled Android editor, even in a clipped cursor read. */
final class ComposingTextMarker {
    private static final String KEY = "com.avodroid.input.preedit";
    private final String id = UUID.randomUUID().toString();

    CharSequence annotate(String text) {
        SpannableString marked = new SpannableString(text);
        int flags = Spanned.SPAN_COMPOSING | Spanned.SPAN_EXCLUSIVE_EXCLUSIVE;
        // An IME supplying styled text also supplies the composing underline.
        marked.setSpan(new UnderlineSpan(), 0, marked.length(), flags);
        marked.setSpan(new Annotation(KEY, id), 0, marked.length(), flags);
        return marked;
    }

    boolean visibleIn(SurroundingText live, int first, int last) {
        if (live == null || first < 0 || live.getOffset() < 0) return false;
        int from = Math.max(first, live.getOffset()) - live.getOffset();
        int to = (int) Math.min((long) last - live.getOffset(), live.getText().length());
        return covers(live.getText(), from, to);
    }

    /** Some editors strip spans from SurroundingText but return them from the cursor text APIs. */
    boolean visibleAtCursor(InputConnection connection, SurroundingText live, int from, int to) {
        if (live == null || live.getOffset() < 0 || from < 0 || to <= from) return false;
        int left = Math.min(live.getSelectionStart(), live.getSelectionEnd());
        int right = Math.max(live.getSelectionStart(), live.getSelectionEnd());
        int a = live.getOffset() + left, b = live.getOffset() + right;
        int flags = InputConnection.GET_TEXT_WITH_STYLES;
        CharSequence part;
        int at, count;
        if (a > from && a <= to && left > 0) {
            part = connection.getTextBeforeCursor(1, flags);
            at = left - 1;
            count = 1;
        } else if (b >= from && b < to && right < live.getText().length()) {
            part = connection.getTextAfterCursor(1, flags);
            at = right;
            count = 1;
        } else if (a == from && b == to && right - left <= AvoInputService.MAX_CONTEXT_LENGTH) {
            part = connection.getSelectedText(flags);
            at = left;
            count = right - left;
        } else return false;
        return part != null && part.length() == count && covers(part, 0, count)
                && TextUtils.regionMatches(live.getText(), at, part, 0, count);
    }

    private boolean covers(CharSequence value, int from, int to) {
        if (!(value instanceof Spanned text) || from < 0 || to <= from || to > text.length()) return false;
        for (Annotation span : text.getSpans(from, to, Annotation.class)) {
            if (KEY.equals(span.getKey()) && id.equals(span.getValue()) && (text.getSpanFlags(span) & Spanned.SPAN_COMPOSING) != 0
                    && text.getSpanStart(span) <= from && text.getSpanEnd(span) >= to) return true;
        }
        return false;
    }
}
