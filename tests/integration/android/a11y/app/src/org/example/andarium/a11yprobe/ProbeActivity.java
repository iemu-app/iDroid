// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.a11yprobe;

import android.app.Activity;
import android.app.AlertDialog;
import android.os.Bundle;
import android.text.Editable;
import android.text.TextWatcher;
import android.util.Log;
import android.util.TypedValue;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityNodeInfo;
import android.webkit.WebView;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.SeekBar;
import android.widget.Switch;
import android.widget.TextView;

/**
 * Android's standard widgets for the VoiceOver bridge: a heading, a button
 * with a custom action, a live status line, a check box, a switch, a seek
 * bar, an edit text, a button that opens a dialog, a list, and a WebView
 * (a region the device fills with its own web view). Each widget
 * logs what it was made to do under the tag A11yProbe ("press 1", "check
 * true", "seek 30", "dialog ok", "item 2"…), so a test sees the guest
 * receive what the host's elements did.
 */
public final class ProbeActivity extends Activity {
    static final String TAG = "A11yProbe";
    // Package-private: the listeners and the delegate below use them.
    int mPresses;
    TextView mStatus;

    private int dp(int value) {
        return (int) TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value, getResources().getDisplayMetrics());
    }

    static void log(String what) {
        Log.i(TAG, what);
    }

    private <V extends View> V add(LinearLayout column, V view, int id, int height) {
        view.setId(id);
        column.addView(view, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, height));
        return view;
    }

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout column = new LinearLayout(this);
        column.setOrientation(LinearLayout.VERTICAL);
        column.setPadding(dp(16), dp(16), dp(16), dp(16));
        column.setFitsSystemWindows(true);

        TextView title = add(column, new TextView(this), R.id.title, ViewGroup.LayoutParams.WRAP_CONTENT);
        title.setText("Accessibility probe");
        title.setTextSize(22);
        title.setAccessibilityHeading(true);

        Button press = add(column, new Button(this), R.id.press, ViewGroup.LayoutParams.WRAP_CONTENT);
        press.setText("Press");
        press.setOnClickListener(view -> {
            mPresses++;
            log("press " + mPresses);
            mStatus.setText("Pressed " + mPresses + (mPresses == 1 ? " time" : " times"));
        });
        // An action of the application's own, as an app adds one for TalkBack.
        press.setAccessibilityDelegate(new View.AccessibilityDelegate() {
            @Override
            public void onInitializeAccessibilityNodeInfo(View host, AccessibilityNodeInfo info) {
                super.onInitializeAccessibilityNodeInfo(host, info);
                info.addAction(new AccessibilityNodeInfo.AccessibilityAction(R.id.reset, "Reset count"));
            }

            @Override
            public boolean performAccessibilityAction(View host, int action, Bundle arguments) {
                if (action != R.id.reset) return super.performAccessibilityAction(host, action, arguments);
                mPresses = 0;
                log("reset");
                mStatus.setText("Pressed 0 times");
                return true;
            }
        });

        mStatus = add(column, new TextView(this), R.id.status, ViewGroup.LayoutParams.WRAP_CONTENT);
        mStatus.setText("Pressed 0 times");
        mStatus.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);

        CheckBox check = add(column, new CheckBox(this), R.id.check, ViewGroup.LayoutParams.WRAP_CONTENT);
        check.setText("Remember me");
        check.setOnCheckedChangeListener((view, checked) -> log("check " + checked));

        Switch toggle = add(column, new Switch(this), R.id.toggle, ViewGroup.LayoutParams.WRAP_CONTENT);
        toggle.setText("Wi-Fi");
        toggle.setOnCheckedChangeListener((view, checked) -> log("toggle " + checked));

        SeekBar seek = add(column, new SeekBar(this), R.id.seek, dp(48));
        seek.setContentDescription("Volume");
        seek.setMax(100);
        seek.setProgress(25);
        seek.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            @Override
            public void onProgressChanged(SeekBar bar, int progress, boolean fromUser) {
                log("seek " + progress);
            }

            @Override
            public void onStartTrackingTouch(SeekBar bar) {}

            @Override
            public void onStopTrackingTouch(SeekBar bar) {}
        });

        EditText name = add(column, new EditText(this), R.id.name, ViewGroup.LayoutParams.WRAP_CONTENT);
        name.setHint("Name");
        name.setSingleLine(true);
        name.setOnFocusChangeListener((view, focused) -> log("name focus " + focused));
        name.addTextChangedListener(new TextWatcher() {
            @Override
            public void beforeTextChanged(CharSequence text, int start, int count, int after) {}

            @Override
            public void onTextChanged(CharSequence text, int start, int before, int count) {}

            @Override
            public void afterTextChanged(Editable text) {
                log("name " + text);
            }
        });

        Button open = add(column, new Button(this), R.id.open_dialog, ViewGroup.LayoutParams.WRAP_CONTENT);
        open.setText("Open dialog");
        open.setOnClickListener(view -> {
            log("dialog shown");
            new AlertDialog.Builder(this)
                    .setTitle("Probe dialog")
                    .setMessage("Dialog body")
                    .setPositiveButton("OK", (dialog, which) -> log("dialog ok"))
                    .show();
        });

        ListView list = add(column, new ListView(this), R.id.list, dp(200));
        String[] items = {"Item 1", "Item 2", "Item 3", "Item 4", "Item 5", "Item 6", "Item 7", "Item 8",
                "Item 9", "Item 10", "Item 11", "Item 12"};
        list.setAdapter(new ArrayAdapter<>(this, android.R.layout.simple_list_item_1, items));
        list.setOnItemClickListener((parent, view, position, id) -> log("item " + (position + 1)));

        WebView web = add(column, new WebView(this), R.id.web, dp(100));
        web.loadData("<h1>Web heading</h1><p>Web text</p>", "text/html", "utf-8");

        setContentView(column);
        log("started");
    }
}
