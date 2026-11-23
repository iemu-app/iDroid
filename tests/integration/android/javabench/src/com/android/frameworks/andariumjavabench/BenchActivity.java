// SPDX-License-Identifier: Apache-2.0
package com.android.frameworks.andariumjavabench;

import android.app.Activity;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.view.FrameMetrics;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.view.WindowManager;
import android.widget.BaseAdapter;
import android.widget.ListView;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * Runs each workload three times on a worker thread, then scrolls a list whose
 * rows this application computes, and logs one line with every result:
 * "result NAME=MS ... cold=MS check=HEX scroll_frames=N scroll_mean_us=US
 * scroll_p90_us=US scroll_janky=N" under the tag JavaBench. A workload's MS is
 * its fastest later round, cold is the first rounds of all of them together,
 * and a frame is janky past 16.7 ms.
 */
public final class BenchActivity extends Activity {
    private static final String TAG = "JavaBench";
    private static final int ROUNDS = 3;
    private static final int ROWS = 2000;
    private static final long FRAME_BUDGET_NS = 16666667L;
    private static final long SCROLL_MS = 8000;

    private abstract static class Workload {
        final String name;

        Workload(String name) {
            this.name = name;
        }

        abstract long run();
    }

    private static final Workload[] WORKLOADS = {
        new Workload("calls") {
            @Override
            long run() {
                return Workloads.calls();
            }
        },
        new Workload("arith") {
            @Override
            long run() {
                return Workloads.arithmetic();
            }
        },
        new Workload("collections") {
            @Override
            long run() {
                return Workloads.collections();
            }
        },
        new Workload("strings") {
            @Override
            long run() {
                return Workloads.strings();
            }
        },
        new Workload("objects") {
            @Override
            long run() {
                return Workloads.objects();
            }
        },
        new Workload("floats") {
            @Override
            long run() {
                return Workloads.floats();
            }
        },
    };

    private final Handler main = new Handler(Looper.getMainLooper());

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        final ListView list = new ListView(this);
        list.setAdapter(new Rows());
        setContentView(list);
        Log.i(TAG, "started");
        new Thread(new Runnable() {
            @Override
            public void run() {
                final String compute = compute();
                main.post(new Runnable() {
                    @Override
                    public void run() {
                        scroll(list, compute);
                    }
                });
            }
        }, "JavaBench").start();
    }

    private static String compute() {
        StringBuilder out = new StringBuilder();
        long check = 0;
        long cold = 0;
        for (Workload workload : WORKLOADS) {
            long best = Long.MAX_VALUE;
            for (int round = 0; round < ROUNDS; round++) {
                long start = SystemClock.elapsedRealtimeNanos();
                check = check * 31 + workload.run();
                long elapsed = SystemClock.elapsedRealtimeNanos() - start;
                if (round == 0) {
                    cold += elapsed;
                } else {
                    best = Math.min(best, elapsed);
                }
            }
            out.append(workload.name).append('=').append(best / 1000000).append(' ');
        }
        out.append("cold=").append(cold / 1000000).append(" check=").append(Long.toHexString(check));
        return out.toString();
    }

    private void scroll(ListView list, final String compute) {
        final List<Long> frames = new ArrayList<>();
        final HandlerThread thread = new HandlerThread("JavaBenchFrames");
        thread.start();
        final Window.OnFrameMetricsAvailableListener listener = new Window.OnFrameMetricsAvailableListener() {
            @Override
            public void onFrameMetricsAvailable(Window window, FrameMetrics metrics, int dropped) {
                synchronized (frames) {
                    frames.add(metrics.getMetric(FrameMetrics.TOTAL_DURATION));
                }
            }
        };
        getWindow().addOnFrameMetricsAvailableListener(listener, new Handler(thread.getLooper()));
        list.smoothScrollBy(list.getHeight() * 40, (int) SCROLL_MS);
        main.postDelayed(new Runnable() {
            @Override
            public void run() {
                getWindow().removeOnFrameMetricsAvailableListener(listener);
                thread.quitSafely();
                long[] durations;
                synchronized (frames) {
                    durations = new long[frames.size()];
                    for (int i = 0; i < durations.length; i++) {
                        durations[i] = frames.get(i);
                    }
                }
                Arrays.sort(durations);
                long total = 0;
                int janky = 0;
                for (long duration : durations) {
                    total += duration;
                    if (duration > FRAME_BUDGET_NS) {
                        janky++;
                    }
                }
                int count = durations.length;
                long mean = count == 0 ? 0 : total / count / 1000;
                long p90 = count == 0 ? 0 : durations[Math.min(count - 1, count * 9 / 10)] / 1000;
                Log.i(TAG, "result " + compute + " scroll_frames=" + count + " scroll_mean_us=" + mean
                        + " scroll_p90_us=" + p90 + " scroll_janky=" + janky);
                finish();
            }
        }, SCROLL_MS + 1000);
    }

    private static final class Rows extends BaseAdapter {
        @Override
        public int getCount() {
            return ROWS;
        }

        @Override
        public Object getItem(int position) {
            return position;
        }

        @Override
        public long getItemId(int position) {
            return position;
        }

        @Override
        public View getView(int position, View convertView, ViewGroup parent) {
            TextView row = convertView instanceof TextView ? (TextView) convertView : new TextView(parent.getContext());
            row.setPadding(32, 24, 32, 24);
            row.setTextSize(18);
            row.setText(Workloads.row(position));
            return row;
        }
    }
}
