package com.example.argus.mobile.ui

import android.Manifest
import android.content.pm.PackageManager
import android.util.Size
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.example.argus.mobile.data.QrDecoder
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * "Scan QR" tab: asks for the camera only when the user opens this tab, explains every state in
 * which scanning is not possible, and always offers manual entry as the way forward.
 *
 * @param onCode called on the main thread with each newly seen QR text. Return true when the
 *   code was accepted (scanning stops) or false to keep scanning.
 */
@Composable
fun QrScannerPane(
    onCode: (String) -> Boolean,
    onUseManualEntry: () -> Unit,
) {
    val context = LocalContext.current
    val hasCamera = remember { context.packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY) }

    val camera = rememberRuntimePermission(Manifest.permission.CAMERA)
    var cameraFailed by remember { mutableStateOf(false) }

    when {
        !hasCamera || cameraFailed -> ScannerNotice(
            title = "Camera unavailable",
            body = "This device (or emulator) has no usable camera. Copy the pairing code from Argus on " +
                "your Mac and paste it instead.",
            primaryLabel = "Use Paste / Manual",
            onPrimary = onUseManualEntry,
        )

        camera.granted -> Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            CameraScanner(onCode = onCode, onCameraFailure = { cameraFailed = true })
            Text(
                "Point the camera at the pairing QR code shown by Argus on your Mac.",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        else -> {
            val canAskAgain = camera.canAskAgain
            ScannerNotice(
                title = "Camera access needed",
                body = if (canAskAgain) {
                    "Argus uses the camera only to read the pairing QR code. Nothing is recorded or uploaded."
                } else {
                    "Camera access is turned off for Argus. Allow it in system settings, or paste the " +
                        "pairing code instead."
                },
                primaryLabel = if (canAskAgain) "Allow camera" else "Open settings",
                onPrimary = camera.request,
                secondaryLabel = "Use Paste / Manual",
                onSecondary = onUseManualEntry,
            )
        }
    }
}

@Composable
private fun ScannerNotice(
    title: String,
    body: String,
    primaryLabel: String,
    onPrimary: () -> Unit,
    secondaryLabel: String? = null,
    onSecondary: (() -> Unit)? = null,
) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(body, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            Button(onClick = onPrimary, modifier = Modifier.fillMaxWidth()) { Text(primaryLabel) }
            if (secondaryLabel != null && onSecondary != null) {
                OutlinedButton(onClick = onSecondary, modifier = Modifier.fillMaxWidth()) { Text(secondaryLabel) }
            }
        }
    }
}

@Composable
private fun CameraScanner(onCode: (String) -> Boolean, onCameraFailure: () -> Unit) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val currentOnCode by rememberUpdatedState(onCode)
    val currentOnFailure by rememberUpdatedState(onCameraFailure)
    val previewView = remember {
        PreviewView(context).apply { scaleType = PreviewView.ScaleType.FILL_CENTER }
    }

    DisposableEffect(lifecycleOwner) {
        val mainExecutor = ContextCompat.getMainExecutor(context)
        val analysisExecutor: ExecutorService = Executors.newSingleThreadExecutor()
        val providerFuture = ProcessCameraProvider.getInstance(context)
        var provider: ProcessCameraProvider? = null
        var disposed = false

        val preview = Preview.Builder().build()
        val analysis = ImageAnalysis.Builder()
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setResolutionSelector(
                ResolutionSelector.Builder()
                    .setResolutionStrategy(
                        ResolutionStrategy(
                            Size(ANALYSIS_WIDTH, ANALYSIS_HEIGHT),
                            ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                        ),
                    )
                    .build(),
            )
            .build()

        // Main-thread state: the last text handed to onCode, so a rejected code held in view is
        // reported once instead of on every frame.
        var lastReported: String? = null
        var accepted = false
        analysis.setAnalyzer(analysisExecutor, QrAnalyzer { text ->
            mainExecutor.execute {
                if (disposed || accepted || text == lastReported) return@execute
                lastReported = text
                accepted = currentOnCode(text)
            }
        })

        providerFuture.addListener({
            if (disposed) return@addListener
            try {
                val cameraProvider = providerFuture.get()
                provider = cameraProvider
                val selector = when {
                    cameraProvider.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA) -> CameraSelector.DEFAULT_BACK_CAMERA
                    cameraProvider.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA) -> CameraSelector.DEFAULT_FRONT_CAMERA
                    else -> null
                }
                if (selector == null) {
                    currentOnFailure()
                } else {
                    preview.surfaceProvider = previewView.surfaceProvider
                    cameraProvider.bindToLifecycle(lifecycleOwner, selector, preview, analysis)
                }
            } catch (_: Exception) {
                // No camera service, camera in use, or initialisation failed (common on emulators).
                currentOnFailure()
            }
        }, mainExecutor)

        onDispose {
            disposed = true
            analysis.clearAnalyzer()
            provider?.unbind(preview, analysis)
            analysisExecutor.shutdown()
        }
    }

    AndroidView(
        factory = { previewView },
        modifier = Modifier
            .fillMaxWidth()
            .aspectRatio(1f)
            .clip(MaterialTheme.shapes.large)
            .semantics { contentDescription = "Camera preview for scanning the pairing QR code" },
    )
}

/** Copies the luminance plane of each frame (dropping row padding) and looks for a QR code. */
private class QrAnalyzer(private val onText: (String) -> Unit) : ImageAnalysis.Analyzer {
    private var buffer = ByteArray(0)

    override fun analyze(image: ImageProxy) {
        try {
            val plane = image.planes.firstOrNull() ?: return
            val width = image.width
            val height = image.height
            val rowStride = plane.rowStride
            val source = plane.buffer
            if (buffer.size < width * height) buffer = ByteArray(width * height)
            for (row in 0 until height) {
                source.position(row * rowStride)
                source.get(buffer, row * width, minOf(width, source.remaining()))
            }
            QrDecoder.decode(buffer, width, height)?.let(onText)
        } catch (_: RuntimeException) {
            // A malformed frame is skipped; the next one arrives in a few milliseconds.
        } finally {
            image.close()
        }
    }
}

private const val ANALYSIS_WIDTH = 1280
private const val ANALYSIS_HEIGHT = 720
