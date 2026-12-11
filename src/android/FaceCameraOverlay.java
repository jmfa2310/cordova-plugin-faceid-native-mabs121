package com.company.faceidnative;

import android.app.Activity;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.graphics.Rect;
import android.graphics.Typeface;
import android.media.Image;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Size;
import android.view.Gravity;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.TextView;

import androidx.annotation.NonNull;
import androidx.camera.core.CameraSelector;
import androidx.camera.core.ExperimentalGetImage;
import androidx.camera.core.ImageAnalysis;
import androidx.camera.core.ImageCapture;
import androidx.camera.core.ImageCaptureException;
import androidx.camera.core.ImageProxy;
import androidx.camera.core.Preview;
import androidx.camera.lifecycle.ProcessCameraProvider;
import androidx.camera.view.PreviewView;
import androidx.core.content.ContextCompat;
import androidx.lifecycle.Lifecycle;
import androidx.lifecycle.LifecycleOwner;
import androidx.lifecycle.LifecycleRegistry;

import com.google.android.gms.tasks.Tasks;
import com.google.common.util.concurrent.ListenableFuture;
import com.google.mlkit.vision.common.InputImage;
import com.google.mlkit.vision.face.Face;
import com.google.mlkit.vision.face.FaceDetection;
import com.google.mlkit.vision.face.FaceDetector;
import com.google.mlkit.vision.face.FaceDetectorOptions;

import java.io.File;
import java.util.List;
import java.util.concurrent.Executor;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Native CameraX overlay for manual face capture.
 *
 * The camera stays open between recognition attempts. A capture is only enabled
 * when a sufficiently large primary face is detected near the centre of the
 * preview. Extra smaller/off-centre detections (for example mirror reflections)
 * are ignored and do not block the capture.
 */
public final class FaceCameraOverlay implements LifecycleOwner {

    public interface Listener {
        void onCaptured(File file, String captureMode, long captureStartedAtMs);
        void onCancelled();
        void onError(String error);
    }

    private static final float MIN_FACE_WIDTH_FRACTION = 0.12f;
    private static final float CENTRAL_MIN_X = 0.16f;
    private static final float CENTRAL_MAX_X = 0.84f;
    private static final float CENTRAL_MIN_Y = 0.10f;
    private static final float CENTRAL_MAX_Y = 0.90f;

    private static final String CAMERA_PREFS = "FaceIDNativePreferences";
    private static final String CAMERA_PREF_KEY = "preferred_camera";
    private static final String CAMERA_FRONT = "front";
    private static final String CAMERA_BACK = "back";

    private final Activity activity;
    private final Listener listener;
    private final LifecycleRegistry lifecycleRegistry;
    private final Executor mainExecutor;
    private final ExecutorService analysisExecutor;
    private final Handler mainHandler;
    private final AtomicBoolean frameBusy = new AtomicBoolean(false);

    private FrameLayout overlay;
    private PreviewView previewView;
    private TextView instructionView;
    private TextView statusView;
    private Button captureButton;
    private Button switchCameraButton;
    private ProcessCameraProvider cameraProvider;
    private Preview preview;
    private ImageCapture imageCapture;
    private ImageAnalysis imageAnalysis;
    private FaceDetector faceDetector;

    private int currentLensFacing;
    private boolean closed = false;
    private boolean cameraStarted = false;
    private boolean captureInProgress = false;
    private boolean waitingForResult = false;
    private boolean faceReady = false;
    private long captureStartedAtMs = 0L;

    public FaceCameraOverlay(
            Activity activity,
            Listener listener
    ) {
        this.activity = activity;
        this.listener = listener;
        this.lifecycleRegistry = new LifecycleRegistry(this);
        this.mainExecutor = ContextCompat.getMainExecutor(activity);
        this.analysisExecutor = Executors.newSingleThreadExecutor();
        this.mainHandler = new Handler(Looper.getMainLooper());
        this.currentLensFacing = loadPreferredLensFacing();
    }

    @NonNull
    @Override
    public Lifecycle getLifecycle() {
        return lifecycleRegistry;
    }

    public void open() {
        activity.runOnUiThread(() -> {
            if (closed) {
                return;
            }

            try {
                buildUi();

                lifecycleRegistry.setCurrentState(Lifecycle.State.CREATED);
                lifecycleRegistry.setCurrentState(Lifecycle.State.STARTED);
                lifecycleRegistry.setCurrentState(Lifecycle.State.RESUMED);

                startCamera();

            } catch (Exception e) {
                fail("CAMERA_OPEN_FAILED: " + safeMessage(e));
            }
        });
    }

    private void buildUi() {
        FrameLayout content =
                activity.findViewById(android.R.id.content);

        overlay = new FrameLayout(activity);
        overlay.setBackgroundColor(Color.BLACK);
        overlay.setClickable(true);
        overlay.setFocusable(true);

        previewView = new PreviewView(activity);
        previewView.setImplementationMode(
                PreviewView.ImplementationMode.COMPATIBLE
        );
        previewView.setScaleType(
                PreviewView.ScaleType.FILL_CENTER
        );

        FrameLayout.LayoutParams previewParams =
                new FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.MATCH_PARENT
                );

        overlay.addView(previewView, previewParams);

        instructionView = new TextView(activity);
        instructionView.setText("Posicione o rosto ao centro");
        instructionView.setTextColor(Color.WHITE);
        instructionView.setTextSize(20);
        instructionView.setTypeface(Typeface.DEFAULT_BOLD);
        instructionView.setGravity(Gravity.CENTER);
        instructionView.setBackgroundColor(0x88000000);
        instructionView.setPadding(
                dp(18),
                dp(14),
                dp(18),
                dp(14)
        );

        FrameLayout.LayoutParams instructionParams =
                new FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                        Gravity.TOP
                );

        instructionParams.leftMargin = dp(16);
        instructionParams.rightMargin = dp(16);
        instructionParams.topMargin = dp(76);
        overlay.addView(instructionView, instructionParams);

        statusView = new TextView(activity);
        statusView.setText("Aproxime-se e carregue em Capturar");
        statusView.setTextColor(Color.WHITE);
        statusView.setTextSize(18);
        statusView.setTypeface(Typeface.DEFAULT_BOLD);
        statusView.setGravity(Gravity.CENTER);
        statusView.setBackgroundColor(0x88000000);
        statusView.setPadding(
                dp(16),
                dp(12),
                dp(16),
                dp(12)
        );

        FrameLayout.LayoutParams statusParams =
                new FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                        Gravity.BOTTOM
                );

        statusParams.leftMargin = dp(16);
        statusParams.rightMargin = dp(16);
        statusParams.bottomMargin = dp(150);
        overlay.addView(statusView, statusParams);

        captureButton = new Button(activity);
        captureButton.setText("Capturar");
        captureButton.setAllCaps(false);
        captureButton.setEnabled(false);

        FrameLayout.LayoutParams captureParams =
                new FrameLayout.LayoutParams(
                        dp(180),
                        dp(62),
                        Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL
                );
        captureParams.bottomMargin = dp(72);
        overlay.addView(captureButton, captureParams);
        captureButton.setOnClickListener(v -> captureManual());

        Button cancelButton = new Button(activity);
        cancelButton.setText("Cancelar");
        cancelButton.setAllCaps(false);

        FrameLayout.LayoutParams cancelParams =
                new FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                        dp(52),
                        Gravity.TOP | Gravity.START
                );

        cancelParams.leftMargin = dp(16);
        cancelParams.topMargin = dp(18);

        overlay.addView(cancelButton, cancelParams);
        cancelButton.setOnClickListener(v -> cancel());

        switchCameraButton = new Button(activity);
        switchCameraButton.setAllCaps(false);

        FrameLayout.LayoutParams switchParams =
                new FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.WRAP_CONTENT,
                        dp(52),
                        Gravity.TOP | Gravity.END
                );

        switchParams.rightMargin = dp(16);
        switchParams.topMargin = dp(18);

        overlay.addView(switchCameraButton, switchParams);
        switchCameraButton.setOnClickListener(v -> switchCamera());
        updateCameraButtonText();

        content.addView(
                overlay,
                new FrameLayout.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.MATCH_PARENT
                )
        );
    }

    private void startCamera() {
        ListenableFuture<ProcessCameraProvider> future =
                ProcessCameraProvider.getInstance(activity);

        future.addListener(() -> {
            if (closed) {
                return;
            }

            try {
                cameraProvider = future.get();

                preview =
                        new Preview.Builder()
                                .setTargetResolution(
                                        new Size(640, 480)
                                )
                                .build();

                ImageCapture.Builder imageCaptureBuilder =
                        new ImageCapture.Builder()
                                .setCaptureMode(
                                        ImageCapture.CAPTURE_MODE_MINIMIZE_LATENCY
                                )
                                .setJpegQuality(80)
                                .setTargetResolution(
                                        new Size(640, 640)
                                );

                if (previewView.getDisplay() != null) {
                    imageCaptureBuilder.setTargetRotation(
                            previewView.getDisplay().getRotation()
                    );
                }

                imageCapture = imageCaptureBuilder.build();

                imageAnalysis =
                        new ImageAnalysis.Builder()
                                .setTargetResolution(
                                        new Size(640, 480)
                                )
                                .setBackpressureStrategy(
                                        ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST
                                )
                                .build();

                FaceDetectorOptions detectorOptions =
                        new FaceDetectorOptions.Builder()
                                .setPerformanceMode(
                                        FaceDetectorOptions.PERFORMANCE_MODE_FAST
                                )
                                .setClassificationMode(
                                        FaceDetectorOptions.CLASSIFICATION_MODE_NONE
                                )
                                .setLandmarkMode(
                                        FaceDetectorOptions.LANDMARK_MODE_NONE
                                )
                                .enableTracking()
                                .setMinFaceSize(0.10f)
                                .build();

                faceDetector =
                        FaceDetection.getClient(detectorOptions);

                imageAnalysis.setAnalyzer(
                        analysisExecutor,
                        this::analyzeFrame
                );

                if (!bindCurrentCamera()) {
                    fail("CAMERA_NOT_AVAILABLE: No front or back camera is available.");
                    return;
                }

                prepareForNextCapture();

            } catch (Exception e) {
                fail("CAMERA_BIND_FAILED: " + safeMessage(e));
            }
        }, mainExecutor);
    }

    private int loadPreferredLensFacing() {
        SharedPreferences preferences =
                activity.getSharedPreferences(
                        CAMERA_PREFS,
                        Activity.MODE_PRIVATE
                );

        String saved =
                preferences.getString(
                        CAMERA_PREF_KEY,
                        CAMERA_FRONT
                );

        return CAMERA_BACK.equals(saved)
                ? CameraSelector.LENS_FACING_BACK
                : CameraSelector.LENS_FACING_FRONT;
    }

    private void savePreferredLensFacing() {
        activity.getSharedPreferences(
                        CAMERA_PREFS,
                        Activity.MODE_PRIVATE
                )
                .edit()
                .putString(
                        CAMERA_PREF_KEY,
                        currentLensFacing == CameraSelector.LENS_FACING_BACK
                                ? CAMERA_BACK
                                : CAMERA_FRONT
                )
                .apply();
    }

    private CameraSelector selectorForLens(int lensFacing) {
        return new CameraSelector.Builder()
                .requireLensFacing(lensFacing)
                .build();
    }

    private boolean bindCurrentCamera() {
        if (cameraProvider == null ||
                preview == null ||
                imageAnalysis == null ||
                imageCapture == null) {
            return false;
        }

        CameraSelector selector =
                selectorForLens(currentLensFacing);

        try {
            if (!cameraProvider.hasCamera(selector)) {
                int fallback =
                        currentLensFacing == CameraSelector.LENS_FACING_FRONT
                                ? CameraSelector.LENS_FACING_BACK
                                : CameraSelector.LENS_FACING_FRONT;

                CameraSelector fallbackSelector =
                        selectorForLens(fallback);

                if (!cameraProvider.hasCamera(fallbackSelector)) {
                    return false;
                }

                currentLensFacing = fallback;
                selector = fallbackSelector;
                savePreferredLensFacing();
            }

            cameraStarted = false;
            cameraProvider.unbindAll();

            preview.setSurfaceProvider(
                    previewView.getSurfaceProvider()
            );

            cameraProvider.bindToLifecycle(
                    this,
                    selector,
                    preview,
                    imageAnalysis,
                    imageCapture
            );

            cameraStarted = true;
            updateCameraButtonText();
            return true;

        } catch (Exception e) {
            cameraStarted = false;
            return false;
        }
    }

    private void switchCamera() {
        if (closed ||
                captureInProgress ||
                waitingForResult ||
                cameraProvider == null) {
            return;
        }

        int targetLens =
                currentLensFacing == CameraSelector.LENS_FACING_FRONT
                        ? CameraSelector.LENS_FACING_BACK
                        : CameraSelector.LENS_FACING_FRONT;

        CameraSelector targetSelector =
                selectorForLens(targetLens);

        try {
            if (!cameraProvider.hasCamera(targetSelector)) {
                updateInstruction(
                        targetLens == CameraSelector.LENS_FACING_BACK
                                ? "Câmara traseira não disponível"
                                : "Câmara frontal não disponível"
                );
                return;
            }

            faceReady = false;
            setCaptureEnabled(false);
            currentLensFacing = targetLens;
            savePreferredLensFacing();

            if (!bindCurrentCamera()) {
                fail("CAMERA_SWITCH_FAILED");
                return;
            }

            prepareForNextCapture();

        } catch (Exception e) {
            fail("CAMERA_SWITCH_FAILED: " + safeMessage(e));
        }
    }

    private void updateCameraButtonText() {
        activity.runOnUiThread(() -> {
            if (!closed && switchCameraButton != null) {
                switchCameraButton.setText(
                        currentLensFacing == CameraSelector.LENS_FACING_BACK
                                ? "Câmara: Traseira"
                                : "Câmara: Frontal"
                );
            }
        });
    }

    @ExperimentalGetImage
    private void analyzeFrame(ImageProxy imageProxy) {
        if (closed || !cameraStarted || captureInProgress || waitingForResult) {
            imageProxy.close();
            return;
        }

        if (!frameBusy.compareAndSet(false, true)) {
            imageProxy.close();
            return;
        }

        try {
            Image mediaImage = imageProxy.getImage();

            if (mediaImage == null || faceDetector == null) {
                return;
            }

            int rotation = imageProxy.getImageInfo().getRotationDegrees();
            int frameWidth =
                    (rotation == 90 || rotation == 270)
                            ? imageProxy.getHeight()
                            : imageProxy.getWidth();
            int frameHeight =
                    (rotation == 90 || rotation == 270)
                            ? imageProxy.getWidth()
                            : imageProxy.getHeight();

            InputImage inputImage =
                    InputImage.fromMediaImage(
                            mediaImage,
                            rotation
                    );

            List<Face> faces =
                    Tasks.await(
                            faceDetector.process(inputImage)
                    );

            handleFaces(faces, frameWidth, frameHeight);

        } catch (Exception e) {
            faceReady = false;
            setCaptureEnabled(false);
            updateInstruction("Posicione o rosto ao centro");
            updateStatus("Aproxime-se e carregue em Capturar");

        } finally {
            frameBusy.set(false);
            imageProxy.close();
        }
    }

    private void handleFaces(
            List<Face> faces,
            int frameWidth,
            int frameHeight
    ) {
        if (closed || captureInProgress || waitingForResult || !cameraStarted) {
            return;
        }

        Face primary = selectPrimaryFace(faces, frameWidth, frameHeight);

        if (primary == null) {
            faceReady = false;
            setCaptureEnabled(false);
            updateInstruction("Posicione o rosto ao centro");
            updateStatus("Aproxime-se e carregue em Capturar");
            return;
        }

        Rect box = primary.getBoundingBox();
        float widthFraction =
                frameWidth > 0
                        ? box.width() / (float) frameWidth
                        : 0.0f;

        if (widthFraction < MIN_FACE_WIDTH_FRACTION) {
            faceReady = false;
            setCaptureEnabled(false);
            updateInstruction("Aproxime-se da câmara");
            updateStatus("O rosto está demasiado longe");
            return;
        }

        faceReady = true;
        setCaptureEnabled(true);
        updateInstruction("Rosto pronto");
        updateStatus("Carregue em Capturar");
    }

    private Face selectPrimaryFace(
            List<Face> faces,
            int frameWidth,
            int frameHeight
    ) {
        if (faces == null || faces.isEmpty() || frameWidth <= 0 || frameHeight <= 0) {
            return null;
        }

        Face best = null;
        double bestScore = -1.0;

        for (Face face : faces) {
            if (face == null) {
                continue;
            }

            Rect box = face.getBoundingBox();
            float cx = box.exactCenterX() / frameWidth;
            float cy = box.exactCenterY() / frameHeight;

            boolean central =
                    cx >= CENTRAL_MIN_X && cx <= CENTRAL_MAX_X &&
                    cy >= CENTRAL_MIN_Y && cy <= CENTRAL_MAX_Y;

            if (!central) {
                continue;
            }

            double area =
                    Math.max(0.0, box.width()) *
                    Math.max(0.0, box.height());

            double dx = cx - 0.5;
            double dy = cy - 0.5;
            double distance = Math.sqrt(dx * dx + dy * dy);
            double score = area * Math.max(0.25, 1.0 - distance);

            if (score > bestScore) {
                bestScore = score;
                best = face;
            }
        }

        return best;
    }

    private void captureManual() {
        if (closed ||
                captureInProgress ||
                waitingForResult ||
                !faceReady ||
                imageCapture == null) {
            return;
        }

        captureInProgress = true;
        captureStartedAtMs = SystemClock.elapsedRealtime();
        faceReady = false;
        setCaptureEnabled(false);
        setSwitchEnabled(false);
        updateInstruction("Mantenha-se imóvel");
        updateStatus("A capturar…");

        File output = new File(
                activity.getCacheDir(),
                "faceid_capture_" +
                        System.currentTimeMillis() +
                        ".jpg"
        );

        ImageCapture.OutputFileOptions options =
                new ImageCapture.OutputFileOptions.Builder(output)
                        .build();

        imageCapture.takePicture(
                options,
                mainExecutor,
                new ImageCapture.OnImageSavedCallback() {
                    @Override
                    public void onImageSaved(
                            @NonNull ImageCapture.OutputFileResults outputFileResults
                    ) {
                        if (closed) {
                            safeDelete(output);
                            return;
                        }

                        captureInProgress = false;
                        waitingForResult = true;
                        updateStatus("A processar…");
                        listener.onCaptured(
                                output,
                                "MANUAL_CONTINUOUS",
                                captureStartedAtMs
                        );
                    }

                    @Override
                    public void onError(
                            @NonNull ImageCaptureException exception
                    ) {
                        safeDelete(output);
                        captureInProgress = false;
                        waitingForResult = false;
                        fail(
                                "CAMERA_CAPTURE_FAILED: " +
                                        safeMessage(exception)
                        );
                    }
                }
        );
    }

    public void showWaitingForExternalResult(String message) {
        activity.runOnUiThread(() -> {
            if (closed) {
                return;
            }

            waitingForResult = true;
            captureInProgress = false;
            faceReady = false;
            setCaptureEnabled(false);
            setSwitchEnabled(false);

            int waitingColor = Color.rgb(21, 101, 192);

            if (instructionView != null) {
                instructionView.setBackgroundColor(waitingColor);
                instructionView.setTextColor(Color.WHITE);
            }

            if (statusView != null) {
                statusView.setBackgroundColor(waitingColor);
                statusView.setTextColor(Color.WHITE);
            }

            updateInstruction(
                    message == null || message.trim().isEmpty()
                            ? "Reconhecido"
                            : message
            );
            updateStatus("A validar registo…");
        });
    }

    public void showResultAndRearm(
            String message,
            boolean success,
            long delayMs
    ) {
        activity.runOnUiThread(() -> {
            if (closed) {
                return;
            }

            int feedbackColor = success
                    ? Color.rgb(46, 125, 50)
                    : Color.rgb(198, 40, 40);

            if (instructionView != null) {
                instructionView.setBackgroundColor(feedbackColor);
                instructionView.setTextColor(Color.WHITE);
            }

            if (statusView != null) {
                statusView.setBackgroundColor(feedbackColor);
                statusView.setTextColor(Color.WHITE);
            }

            updateInstruction(
                    message == null || message.trim().isEmpty()
                            ? (success ? "Reconhecido" : "Não reconhecido")
                            : message
            );
            updateStatus(success
                    ? "Ponto registado com sucesso"
                    : "Tente novamente");

            mainHandler.postDelayed(
                    this::prepareForNextCapture,
                    Math.max(0L, delayMs)
            );
        });
    }

    public void showRetryMessage(String message) {
        activity.runOnUiThread(() -> {
            if (closed) {
                return;
            }
            waitingForResult = false;
            captureInProgress = false;
            setSwitchEnabled(true);
            faceReady = false;
            setCaptureEnabled(false);
            updateInstruction(
                    message == null || message.trim().isEmpty()
                            ? "Tente novamente"
                            : message
            );
            updateStatus("Ajuste a posição e volte a capturar");
        });
    }

    public void prepareForNextCapture() {
        activity.runOnUiThread(() -> {
            if (closed) {
                return;
            }

            waitingForResult = false;
            captureInProgress = false;
            faceReady = false;
            setCaptureEnabled(false);
            setSwitchEnabled(true);
            if (instructionView != null) {
                instructionView.setBackgroundColor(0x88000000);
                instructionView.setTextColor(Color.WHITE);
            }
            if (statusView != null) {
                statusView.setBackgroundColor(0x88000000);
                statusView.setTextColor(Color.WHITE);
            }
            updateInstruction("Posicione o rosto ao centro");
            updateStatus("Aproxime-se e carregue em Capturar");
        });
    }

    private void setCaptureEnabled(boolean enabled) {
        activity.runOnUiThread(() -> {
            if (!closed && captureButton != null) {
                captureButton.setEnabled(enabled);
            }
        });
    }

    private void setSwitchEnabled(boolean enabled) {
        activity.runOnUiThread(() -> {
            if (!closed && switchCameraButton != null) {
                switchCameraButton.setEnabled(enabled);
            }
        });
    }

    private void updateInstruction(String text) {
        activity.runOnUiThread(() -> {
            if (!closed && instructionView != null) {
                instructionView.setText(text);
            }
        });
    }

    private void updateStatus(String text) {
        activity.runOnUiThread(() -> {
            if (!closed && statusView != null) {
                statusView.setText(text);
            }
        });
    }

    private void cancel() {
        if (closed) {
            return;
        }

        closeInternal();
        listener.onCancelled();
    }

    private void fail(String message) {
        if (closed) {
            return;
        }

        closeInternal();
        listener.onError(message);
    }

    public void dismissSilently() {
        activity.runOnUiThread(() -> {
            if (!closed) {
                closeInternal();
            }
        });
    }

    private void closeInternal() {
        closed = true;

        try {
            if (imageAnalysis != null) {
                imageAnalysis.clearAnalyzer();
            }
        } catch (Exception ignored) {
        }

        try {
            if (cameraProvider != null) {
                cameraProvider.unbindAll();
            }
        } catch (Exception ignored) {
        }

        try {
            if (faceDetector != null) {
                faceDetector.close();
            }
        } catch (Exception ignored) {
        }

        try {
            analysisExecutor.shutdownNow();
        } catch (Exception ignored) {
        }

        try {
            lifecycleRegistry.setCurrentState(
                    Lifecycle.State.DESTROYED
            );
        } catch (Exception ignored) {
        }

        if (overlay != null &&
                overlay.getParent() instanceof ViewGroup) {

            ((ViewGroup) overlay.getParent())
                    .removeView(overlay);
        }

        overlay = null;
        previewView = null;
        instructionView = null;
        statusView = null;
        captureButton = null;
        switchCameraButton = null;
        preview = null;
        imageCapture = null;
        imageAnalysis = null;
        cameraProvider = null;
        faceDetector = null;
    }

    private int dp(int value) {
        float density =
                activity.getResources()
                        .getDisplayMetrics()
                        .density;

        return Math.round(value * density);
    }

    private static String safeMessage(Throwable throwable) {
        if (throwable == null ||
                throwable.getMessage() == null) {
            return "Unknown error";
        }

        return throwable.getMessage();
    }

    private static void safeDelete(File file) {
        try {
            if (file != null && file.exists()) {
                file.delete();
            }
        } catch (Exception ignored) {
        }
    }
}
