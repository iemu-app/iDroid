// SPDX-License-Identifier: Apache-2.0
package org.example.andarium.camera2probe;

import android.app.Activity;
import android.graphics.Color;
import android.graphics.ImageFormat;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureFailure;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.TotalCaptureResult;
import android.hardware.camera2.params.OutputConfiguration;
import android.hardware.camera2.params.SessionConfiguration;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.Image;
import android.media.ImageReader;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Log;
import android.util.Size;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.TextureView;
import android.view.View;
import android.view.WindowManager;
import android.widget.FrameLayout;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.Executor;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * What a QR code scanner does with a camera, through Camera2: a preview in a view that covers part of the screen and
 * an analysis stream of YUV_420_888 images beside it, both targets of one repeating request, sometimes with a JPEG
 * output in the session for a still. It runs a list of steps on one open camera, each a capture session of its own
 * made while the previous one still streams (as CameraX reconfigures when use cases are bound), and writes what each
 * step received to files/result.json; the harness reads it through run-as (README.md).
 *
 * <p>Extras, all optional:
 * <ul>
 * <li>"camera" (string): the camera ID, "0" by default;
 * <li>"steps" (string): steps separated by ";", each its outputs joined by "+": "preview" (a TextureView),
 *     "surfaceview" (a SurfaceView), "yuv=WxH" (an ImageReader of YUV_420_888), "jpeg" or "jpeg=WxH" (an
 *     ImageReader of JPEG, the largest size by default, which takes one still halfway through the step; the
 *     repeating request never targets it). The default is "preview+yuv=640x480";
 * <li>"preview" (string): the preview's buffer size "WxH", or "view" for the view's own size (the buffer of an
 *     application that never sizes it). By default it is chosen as CameraX chooses: the largest 4:3 size of a
 *     SurfaceTexture within 1920x1080;
 * <li>"seconds" (int): how long each step streams, 5 by default.
 * </ul>
 *
 * <p>The view covers the middle 60% of the screen's width at the preview's aspect ratio, below a margin: never the
 * whole screen.
 */
public class ScannerActivity extends Activity {
    static final String TAG = "AndariumCamera2Probe";
    private static final String RESULT = "result.json";
    private static final int STEP_GRACE_MS = 15000;

    /** One output of a step. */
    static final class Output {
        final String kind;  // preview, surfaceview, yuv, jpeg
        final Size size;    // null: the default for its kind

        Output(String kind, Size size) {
            this.kind = kind;
            this.size = size;
        }

        @Override
        public String toString() {
            return size == null ? kind : kind + "=" + size.getWidth() + "x" + size.getHeight();
        }
    }

    /** What one step's targets received. */
    static final class Counts {
        final AtomicInteger previewFrames = new AtomicInteger();
        final AtomicInteger yuvFrames = new AtomicInteger();
        final AtomicInteger yuvBad = new AtomicInteger();
        final AtomicInteger yuvLive = new AtomicInteger();
        final AtomicInteger yuvChanged = new AtomicInteger();
        final AtomicInteger results = new AtomicInteger();
        final AtomicInteger failures = new AtomicInteger();
        final AtomicInteger lostPreview = new AtomicInteger();
        final AtomicInteger lostYuv = new AtomicInteger();
        final AtomicInteger lostJpeg = new AtomicInteger();
        final AtomicInteger jpegBytes = new AtomicInteger();
        volatile long firstPreviewMs = -1;
        volatile long firstYuvMs = -1;
        volatile String yuvLayout = "";
        volatile String yuvProblem = "";
        volatile long lastRowSum = -1;
    }

    private final Object lock = new Object();
    private HandlerThread thread;
    private Handler handler;
    private Executor executor;
    private CameraManager manager;
    private String cameraId;
    private List<List<Output>> steps;
    private int seconds;
    private String previewOption;
    private Size previewSize;
    private TextureView textureView;
    private SurfaceView surfaceView;
    private Surface previewSurface;
    private Surface surfaceViewSurface;
    private boolean usesTexture;
    private boolean usesSurfaceView;
    private boolean textureReady;
    private boolean surfaceViewReady;
    private boolean started;
    private CameraDevice device;
    private CameraCaptureSession session;
    private final List<ImageReader> oldReaders = new ArrayList<>();
    private final List<ImageReader> readers = new ArrayList<>();
    private final JSONObject result = new JSONObject();
    private final JSONArray stepResults = new JSONArray();
    private int stepIndex = -1;
    private volatile Counts counts;
    private volatile long stepStart;
    private boolean finished;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        getFileStreamPath(RESULT).delete();
        thread = new HandlerThread("camera2probe");
        thread.start();
        handler = new Handler(thread.getLooper());
        executor = handler::post;
        manager = getSystemService(CameraManager.class);
        cameraId = extra("camera", "0");
        seconds = getIntent().getIntExtra("seconds", 5);
        previewOption = extra("preview", "");
        try {
            steps = parseSteps(extra("steps", "preview+yuv=640x480"));
            describeCamera();
        } catch (IllegalArgumentException | CameraAccessException | JSONException e) {
            fail("setup", e.toString());
            return;
        }
        for (List<Output> step : steps) {
            for (Output output : step) {
                usesTexture |= output.kind.equals("preview");
                usesSurfaceView |= output.kind.equals("surfaceview");
            }
        }
        buildViews();
        if (!usesTexture && !usesSurfaceView) {
            handler.post(this::openCamera);
        }
    }

    @Override
    protected void onDestroy() {
        handler.post(this::closeAll);
        thread.quitSafely();
        super.onDestroy();
    }

    private String extra(String name, String fallback) {
        String value = getIntent().getStringExtra(name);
        return value == null || value.isEmpty() ? fallback : value;
    }

    static Size parseSize(String text) {
        String[] parts = text.split("x");
        if (parts.length != 2) {
            throw new IllegalArgumentException("not a size: " + text);
        }
        return new Size(Integer.parseInt(parts[0]), Integer.parseInt(parts[1]));
    }

    static List<List<Output>> parseSteps(String text) {
        List<List<Output>> parsed = new ArrayList<>();
        for (String step : text.split(";")) {
            List<Output> outputs = new ArrayList<>();
            for (String item : step.split("\\+")) {
                String[] parts = item.split("=", 2);
                String kind = parts[0];
                if (!Arrays.asList("preview", "surfaceview", "yuv", "jpeg").contains(kind)) {
                    throw new IllegalArgumentException("unknown output: " + item);
                }
                Size size = parts.length == 2 ? parseSize(parts[1]) : null;
                if (kind.equals("yuv") && size == null) {
                    throw new IllegalArgumentException("a yuv output needs a size: " + item);
                }
                outputs.add(new Output(kind, size));
            }
            parsed.add(outputs);
        }
        return parsed;
    }

    private StreamConfigurationMap map() throws CameraAccessException {
        return manager.getCameraCharacteristics(cameraId).get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
    }

    private static JSONArray sizes(Size[] list) {
        JSONArray array = new JSONArray();
        if (list != null) {
            for (Size size : list) {
                array.put(size.getWidth() + "x" + size.getHeight());
            }
        }
        return array;
    }

    private void describeCamera() throws CameraAccessException, JSONException {
        CameraCharacteristics characteristics = manager.getCameraCharacteristics(cameraId);
        StreamConfigurationMap map = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
        Integer level = characteristics.get(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL);
        result.put("camera", cameraId);
        result.put("level", level == null ? -1 : level);
        result.put("yuv_sizes", sizes(map.getOutputSizes(ImageFormat.YUV_420_888)));
        result.put("private_sizes", sizes(map.getOutputSizes(SurfaceTexture.class)));
        result.put("jpeg_sizes", sizes(map.getOutputSizes(ImageFormat.JPEG)));
        if (previewOption.isEmpty()) {
            previewSize = cameraXPreviewSize(map.getOutputSizes(SurfaceTexture.class));
        } else if (!previewOption.equals("view")) {
            previewSize = parseSize(previewOption);
        }
    }

    /** The largest 4:3 size within 1920x1080, else the largest within it: CameraX's default for a preview. */
    static Size cameraXPreviewSize(Size[] list) {
        Size best = null;
        Size any = null;
        for (Size size : list) {
            if (size.getWidth() > 1920 || size.getHeight() > 1080) {
                continue;
            }
            long area = (long) size.getWidth() * size.getHeight();
            if (any == null || area > (long) any.getWidth() * any.getHeight()) {
                any = size;
            }
            if (size.getWidth() * 3 == size.getHeight() * 4
                    && (best == null || area > (long) best.getWidth() * best.getHeight())) {
                best = size;
            }
        }
        return best != null ? best : any;
    }

    private void buildViews() {
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.DKGRAY);
        int screenWidth = getResources().getDisplayMetrics().widthPixels;
        int width = screenWidth * 6 / 10;
        // A camera's buffer is landscape; the view shows it upright on a portrait screen, so it is as tall as the
        // buffer is wide.
        int height = previewSize == null ? width * 4 / 3
                : (int) ((long) width * Math.max(previewSize.getWidth(), previewSize.getHeight())
                        / Math.min(previewSize.getWidth(), previewSize.getHeight()));
        if (usesTexture) {
            textureView = new TextureView(this);
            FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(width, height, Gravity.TOP | Gravity.CENTER_HORIZONTAL);
            params.topMargin = screenWidth / 10;
            root.addView(textureView, params);
            textureView.setSurfaceTextureListener(new TextureView.SurfaceTextureListener() {
                @Override
                public void onSurfaceTextureAvailable(SurfaceTexture texture, int w, int h) {
                    if (previewSize != null) {
                        texture.setDefaultBufferSize(previewSize.getWidth(), previewSize.getHeight());
                    } else {
                        previewSize = new Size(w, h);
                    }
                    Surface surface = new Surface(texture);
                    handler.post(() -> {
                        previewSurface = surface;
                        textureReady = true;
                        maybeOpen();
                    });
                }

                @Override
                public void onSurfaceTextureSizeChanged(SurfaceTexture texture, int w, int h) {
                }

                @Override
                public boolean onSurfaceTextureDestroyed(SurfaceTexture texture) {
                    return true;
                }

                @Override
                public void onSurfaceTextureUpdated(SurfaceTexture texture) {
                    Counts current = counts;
                    if (current != null && current.previewFrames.getAndIncrement() == 0) {
                        current.firstPreviewMs = SystemClock.elapsedRealtime() - stepStart;
                    }
                }
            });
        }
        if (usesSurfaceView) {
            surfaceView = new SurfaceView(this);
            FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(width, height, Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
            params.bottomMargin = screenWidth / 10;
            root.addView(surfaceView, params);
            Size fixed = previewSize;
            if (fixed != null) {
                surfaceView.getHolder().setFixedSize(fixed.getWidth(), fixed.getHeight());
            }
            surfaceView.getHolder().addCallback(new SurfaceHolder.Callback() {
                @Override
                public void surfaceCreated(SurfaceHolder holder) {
                }

                @Override
                public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {
                    if (fixed != null && (w != fixed.getWidth() || h != fixed.getHeight())) {
                        return;
                    }
                    if (previewSize == null) {
                        previewSize = new Size(w, h);
                    }
                    Surface surface = holder.getSurface();
                    handler.post(() -> {
                        if (surfaceViewReady) {
                            return;
                        }
                        surfaceViewSurface = surface;
                        surfaceViewReady = true;
                        maybeOpen();
                    });
                }

                @Override
                public void surfaceDestroyed(SurfaceHolder holder) {
                }
            });
        }
        View label = new View(this);
        root.addView(label, new FrameLayout.LayoutParams(1, 1));
        setContentView(root);
    }

    private void maybeOpen() {
        if ((usesTexture && !textureReady) || (usesSurfaceView && !surfaceViewReady)) {
            return;
        }
        openCamera();
    }

    private void openCamera() {
        if (started) {
            return;
        }
        started = true;
        try {
            manager.openCamera(cameraId, executor, new CameraDevice.StateCallback() {
                @Override
                public void onOpened(CameraDevice camera) {
                    device = camera;
                    nextStep();
                }

                @Override
                public void onDisconnected(CameraDevice camera) {
                    fail("camera", "disconnected");
                }

                @Override
                public void onError(CameraDevice camera, int error) {
                    fail("camera", "error " + error);
                }
            });
        } catch (CameraAccessException | SecurityException e) {
            fail("open", e.toString());
        }
    }

    private void nextStep() {
        if (finished) {
            return;
        }
        if (counts != null) {
            recordStep();
        }
        stepIndex++;
        if (stepIndex >= steps.size()) {
            finish("done");
            return;
        }
        oldReaders.addAll(readers);
        readers.clear();
        // The step's counts start when its session is configured: until then the preview shows the last session's
        // frames.
        final Counts current = new Counts();
        List<Output> step = steps.get(stepIndex);
        List<OutputConfiguration> outputs = new ArrayList<>();
        List<Surface> repeating = new ArrayList<>();
        Surface jpegSurface = null;
        try {
            for (Output output : step) {
                switch (output.kind) {
                    case "preview":
                        outputs.add(new OutputConfiguration(previewSurface));
                        repeating.add(previewSurface);
                        break;
                    case "surfaceview":
                        outputs.add(new OutputConfiguration(surfaceViewSurface));
                        repeating.add(surfaceViewSurface);
                        break;
                    case "yuv": {
                        ImageReader reader = ImageReader.newInstance(output.size.getWidth(), output.size.getHeight(),
                                ImageFormat.YUV_420_888, 4);
                        reader.setOnImageAvailableListener(r -> analyze(r, output.size, current), handler);
                        readers.add(reader);
                        outputs.add(new OutputConfiguration(reader.getSurface()));
                        repeating.add(reader.getSurface());
                        break;
                    }
                    case "jpeg": {
                        Size size = output.size != null ? output.size : largest(map().getOutputSizes(ImageFormat.JPEG));
                        ImageReader reader = ImageReader.newInstance(size.getWidth(), size.getHeight(), ImageFormat.JPEG, 2);
                        reader.setOnImageAvailableListener(r -> {
                            try (Image image = r.acquireNextImage()) {
                                if (image != null) {
                                    current.jpegBytes.set(image.getPlanes()[0].getBuffer().remaining());
                                }
                            }
                        }, handler);
                        readers.add(reader);
                        outputs.add(new OutputConfiguration(reader.getSurface()));
                        jpegSurface = reader.getSurface();
                        break;
                    }
                    default:
                        throw new IllegalArgumentException(output.kind);
                }
            }
        } catch (CameraAccessException | IllegalArgumentException e) {
            fail("outputs", e.toString());
            return;
        }
        final Surface still = jpegSurface;
        final int index = stepIndex;
        Log.i(TAG, "step " + index + ": " + step + " preview " + previewSize);
        SessionConfiguration configuration = new SessionConfiguration(SessionConfiguration.SESSION_REGULAR, outputs,
                executor, new CameraCaptureSession.StateCallback() {
                    @Override
                    public void onConfigured(CameraCaptureSession configured) {
                        session = configured;
                        releaseOldReaders();
                        startStep(configured, repeating, still, current, index);
                    }

                    @Override
                    public void onConfigureFailed(CameraCaptureSession failed) {
                        releaseOldReaders();
                        fail("configure", "step " + index + " " + step + " was not configured");
                    }
                });
        try {
            device.createCaptureSession(configuration);
        } catch (CameraAccessException | IllegalArgumentException e) {
            fail("session", e.toString());
        }
    }

    private void releaseOldReaders() {
        for (ImageReader reader : oldReaders) {
            reader.close();
        }
        oldReaders.clear();
    }

    private static Size largest(Size[] list) {
        Size best = list[0];
        for (Size size : list) {
            if ((long) size.getWidth() * size.getHeight() > (long) best.getWidth() * best.getHeight()) {
                best = size;
            }
        }
        return best;
    }

    private void startStep(CameraCaptureSession configured, List<Surface> repeating, Surface still, Counts current,
                           int index) {
        stepStart = SystemClock.elapsedRealtime();
        counts = current;
        CameraCaptureSession.CaptureCallback callback = new CameraCaptureSession.CaptureCallback() {
            @Override
            public void onCaptureCompleted(CameraCaptureSession s, CaptureRequest request, TotalCaptureResult r) {
                current.results.incrementAndGet();
            }

            @Override
            public void onCaptureFailed(CameraCaptureSession s, CaptureRequest request, CaptureFailure failure) {
                if (current.failures.getAndIncrement() == 0) {
                    Log.w(TAG, "step " + index + ": capture failed, reason " + failure.getReason());
                }
            }

            @Override
            public void onCaptureBufferLost(CameraCaptureSession s, CaptureRequest request, Surface target, long frame) {
                if (target == previewSurface || target == surfaceViewSurface) {
                    current.lostPreview.incrementAndGet();
                } else if (target == still) {
                    current.lostJpeg.incrementAndGet();
                } else {
                    current.lostYuv.incrementAndGet();
                }
            }
        };
        try {
            if (!repeating.isEmpty()) {
                CaptureRequest.Builder builder = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
                for (Surface surface : repeating) {
                    builder.addTarget(surface);
                }
                builder.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE);
                configured.setRepeatingRequest(builder.build(), callback, handler);
            }
        } catch (CameraAccessException | IllegalArgumentException | IllegalStateException e) {
            fail("repeating", e.toString());
            return;
        }
        if (still != null) {
            handler.postDelayed(() -> {
                if (session != configured || finished) {
                    return;
                }
                try {
                    CaptureRequest.Builder builder = device.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE);
                    builder.addTarget(still);
                    configured.capture(builder.build(), callback, handler);
                } catch (CameraAccessException | IllegalArgumentException | IllegalStateException e) {
                    fail("still", e.toString());
                }
            }, seconds * 500L);
        }
        handler.postDelayed(() -> {
            if (session == configured && !finished) {
                nextStep();
            }
        }, seconds * 1000L);
    }

    /** Checks one analysis image as a scanner reads it: its size, its planes and that it holds a picture. */
    private void analyze(ImageReader reader, Size wanted, Counts current) {
        try (Image image = reader.acquireLatestImage()) {
            if (image == null) {
                return;
            }
            if (current.yuvFrames.getAndIncrement() == 0) {
                current.firstYuvMs = SystemClock.elapsedRealtime() - stepStart;
            }
            String problem = yuvProblem(image, wanted);
            if (problem != null) {
                current.yuvBad.incrementAndGet();
                current.yuvProblem = problem;
                return;
            }
            Image.Plane[] planes = image.getPlanes();
            current.yuvLayout = "y " + planes[0].getRowStride() + "/" + planes[0].getPixelStride() + " u "
                    + planes[1].getRowStride() + "/" + planes[1].getPixelStride() + " v " + planes[2].getRowStride()
                    + "/" + planes[2].getPixelStride();
            ByteBuffer luma = planes[0].getBuffer();
            int stride = planes[0].getRowStride();
            int width = image.getWidth();
            int height = image.getHeight();
            // A picture: the luma of a 16 x 16 grid of samples spreads (a black or flat frame does not).
            long sum = 0;
            long squares = 0;
            int samples = 0;
            for (int gy = 0; gy < 16; gy++) {
                for (int gx = 0; gx < 16; gx++) {
                    int value = luma.get((gy * (height - 1) / 15) * stride + gx * (width - 1) / 15) & 0xff;
                    sum += value;
                    squares += (long) value * value;
                    samples++;
                }
            }
            double mean = (double) sum / samples;
            double deviation = Math.sqrt(Math.max(0, (double) squares / samples - mean * mean));
            if (deviation >= 8) {
                current.yuvLive.incrementAndGet();
            }
            // A new picture: the middle row (the synthetic chart's frame counter) differs from the last one's.
            long rowSum = 0;
            int middle = height / 2;
            for (int x = 0; x < width; x++) {
                rowSum = rowSum * 31 + (luma.get(middle * stride + x) & 0xff);
            }
            if (current.lastRowSum != -1 && rowSum != current.lastRowSum) {
                current.yuvChanged.incrementAndGet();
            }
            current.lastRowSum = rowSum;
        } catch (IllegalStateException e) {
            current.yuvBad.incrementAndGet();
            current.yuvProblem = e.toString();
        }
    }

    /** What is wrong with an image of YUV_420_888 that ought to be `wanted`, or null. */
    static String yuvProblem(Image image, Size wanted) {
        if (image.getFormat() != ImageFormat.YUV_420_888) {
            return "format " + image.getFormat();
        }
        if (image.getWidth() != wanted.getWidth() || image.getHeight() != wanted.getHeight()) {
            return "size " + image.getWidth() + "x" + image.getHeight();
        }
        Image.Plane[] planes = image.getPlanes();
        if (planes.length != 3) {
            return planes.length + " planes";
        }
        int width = image.getWidth();
        int height = image.getHeight();
        for (int index = 0; index < 3; index++) {
            int w = index == 0 ? width : width / 2;
            int h = index == 0 ? height : height / 2;
            int pixel = planes[index].getPixelStride();
            int row = planes[index].getRowStride();
            int need = row * (h - 1) + pixel * (w - 1) + 1;
            if (pixel < 1 || row < w * pixel || planes[index].getBuffer().remaining() < need) {
                return "plane " + index + " row " + row + " pixel " + pixel + " bytes "
                        + planes[index].getBuffer().remaining() + " < " + need;
            }
        }
        return null;
    }

    private void recordStep() {
        Counts done = counts;
        try {
            JSONObject step = new JSONObject();
            step.put("step", stepIndex);
            step.put("outputs", steps.get(stepIndex).toString());
            step.put("configured", true);
            step.put("seconds", (SystemClock.elapsedRealtime() - stepStart) / 1000.0);
            step.put("preview_frames", done.previewFrames.get());
            step.put("yuv_frames", done.yuvFrames.get());
            step.put("yuv_bad", done.yuvBad.get());
            step.put("yuv_live", done.yuvLive.get());
            step.put("yuv_changed", done.yuvChanged.get());
            step.put("yuv_layout", done.yuvLayout);
            step.put("yuv_problem", done.yuvProblem);
            step.put("results", done.results.get());
            step.put("failures", done.failures.get());
            step.put("lost_preview", done.lostPreview.get());
            step.put("lost_yuv", done.lostYuv.get());
            step.put("lost_jpeg", done.lostJpeg.get());
            step.put("jpeg_bytes", done.jpegBytes.get());
            step.put("first_preview_ms", done.firstPreviewMs);
            step.put("first_yuv_ms", done.firstYuvMs);
            stepResults.put(step);
            Log.i(TAG, "step " + stepIndex + " " + step);
        } catch (JSONException e) {
            Log.e(TAG, "step " + stepIndex + ": " + e);
        }
        counts = null;
    }

    private void fail(String stage, String message) {
        Log.e(TAG, stage + ": " + message);
        synchronized (lock) {
            if (finished) {
                return;
            }
            try {
                result.put("error", stage + ": " + message);
                if (stepIndex >= 0 && stepIndex < steps.size()) {
                    result.put("failed_step", stepIndex);
                }
            } catch (JSONException ignored) {
                // The error line in the log stands.
            }
        }
        finish("error");
    }

    private void finish(String state) {
        synchronized (lock) {
            if (finished) {
                return;
            }
            finished = true;
            try {
                result.put("state", state);
                result.put("preview_size", previewSize == null ? "" : previewSize.getWidth() + "x" + previewSize.getHeight());
                result.put("steps", stepResults);
            } catch (JSONException ignored) {
                // Written as far as it goes.
            }
            File temporary = getFileStreamPath(RESULT + ".tmp");
            try (FileOutputStream out = new FileOutputStream(temporary)) {
                out.write(result.toString().getBytes(StandardCharsets.UTF_8));
            } catch (IOException e) {
                Log.e(TAG, "cannot write the result: " + e);
            }
            temporary.renameTo(getFileStreamPath(RESULT));
            Log.i(TAG, "finished: " + state);
        }
        handler.post(this::closeAll);
    }

    private void closeAll() {
        if (session != null) {
            session.close();
            session = null;
        }
        if (device != null) {
            device.close();
            device = null;
        }
        releaseOldReaders();
        for (ImageReader reader : readers) {
            reader.close();
        }
        readers.clear();
    }
}
