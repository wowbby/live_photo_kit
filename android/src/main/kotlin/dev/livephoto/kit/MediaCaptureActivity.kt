@file:Suppress("DEPRECATION")

package dev.livephoto.kit

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.hardware.Camera
import android.media.CamcorderProfile
import android.media.MediaPlayer
import android.media.MediaMetadataRetriever
import android.media.MediaRecorder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Gravity
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import java.io.File
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/** A private, foreground-only capture session. It writes only to coordinator-owned staging files. */
class MediaCaptureActivity : Activity(), SurfaceHolder.Callback {
    companion object {
        // Accessed on the main thread. A revoked Flutter owner also closes its visible camera.
        private val visits = mutableMapOf<String, java.lang.ref.WeakReference<MediaCaptureActivity>?>()
        private val photoStagers = mutableMapOf<String, (ByteArray, Int, () -> Unit) -> Unit>()
        internal fun beginVisit(id: String, stage: ((ByteArray, Int, () -> Unit) -> Unit)?) {
            visits[id] = null
            if (stage != null) photoStagers[id] = stage
        }
        internal fun closeVisit(id: String) {
            photoStagers.remove(id)
            visits.remove(id)?.get()?.let { if (!it.isFinishing) it.finish() }
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private val mode by lazy { intent.getStringExtra("mode") ?: "photoOnly" }
    private val limit by lazy { intent.getLongExtra("limit", 60_000L) }
    private val cameraSession by lazy { intent.getBooleanExtra("cameraSession", false) }
    private val holdToRecord get() = mode == "photoAndVideo" || (cameraSession && mode == "videoOnly")
    private val minimum by lazy { intent.getLongExtra("minimum", 0L) }
    private lateinit var previewArea: FrameLayout
    private lateinit var surface: SurfaceView
    private var sourceWidth = 0
    private var sourceHeight = 0
    private lateinit var back: ImageButton
    private lateinit var confirm: TextView
    private var reviewing = false
    private var playback: MediaPlayer? = null
    private var unregisterReviewBack: (() -> Unit)? = null
    private val stagedMovie by lazy { File(requireNotNull(intent.getStringExtra("movie"))) }
    private lateinit var shutter: Shutter
    private lateinit var hint: TextView
    private lateinit var flip: ImageButton
    private lateinit var flash: ImageButton
    private lateinit var zoom: LinearLayout
    private var deviceOrientation: Int? = null
    private val orientationListener by lazy {
        object : android.view.OrientationEventListener(this) {
            override fun onOrientationChanged(degrees: Int) {
                if (degrees != ORIENTATION_UNKNOWN) deviceOrientation = CaptureOrientation.quadrant(degrees)
            }
        }
    }
    private var cameraId = 0
    private var camera: Camera? = null
    private var profile: CamcorderProfile? = null
    private var recorder: MediaRecorder? = null
    private var recordingStart = 0L
    private var photoPending = false
    private var active = false
    private var permissionPending = false
    private var readySurface = false
    private var holdTriggered = false
    private var pressed = false
    private var torch = false
    private val longPress = Runnable {
        if (pressed && !isFinishing) { holdTriggered = true; startRecording() }
    }
    private val finishAtLimit = Runnable { if (recorder != null) stopRecording(true) }
    private val recordingClock = object : Runnable {
        override fun run() {
            if (recorder == null || isFinishing) return
            val elapsed = SystemClock.elapsedRealtime() - recordingStart
            hint.text = CameraSessionPolicy.recordingHint(elapsed, limit)
            main.postDelayed(this, 1000L - elapsed % 1000L)
        }
    }
    private var notice: String? = null
    private val dismissNotice = Runnable {
        notice = null
        updateControls()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val visit = intent.getStringExtra("visit")
        if (visit == null || !visits.containsKey(visit)) { finish(); return }
        visits[visit] = java.lang.ref.WeakReference(this)
        cameraId = savedInstanceState?.getInt("cameraId") ?: 0
        reviewing = savedInstanceState?.getBoolean("reviewing") == true && stagedMovie.length() > 0
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.BLACK)
            fitsSystemWindows = !cameraSession
        }
        previewArea = FrameLayout(this)
        surface = SurfaceView(this)
        surface.holder.addCallback(this)
        previewArea.addView(surface, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))
        back = MediaControls.icon(this, R.drawable.live_photo_close, "取消拍摄") { if (reviewing) retake() else finish() }
        previewArea.addView(back,
            FrameLayout.LayoutParams(dp(48), dp(48), Gravity.TOP or Gravity.START).apply {
                marginStart = dp(12); topMargin = dp(8)
            })
        zoom = LinearLayout(this).apply {
            gravity = Gravity.CENTER
            visibility = View.GONE
            background = MediaControls.background(context, MediaControls.surface, 26)
        }
        previewArea.addView(zoom, FrameLayout.LayoutParams(-2, dp(48), Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply {
            bottomMargin = dp(8)
        })
        root.addView(previewArea, LinearLayout.LayoutParams(-1, 0, 1f))
        val controls = FrameLayout(this).apply { setPadding(0, 0, 0, dp(40)) }
        flash = MediaControls.icon(this, R.drawable.live_photo_flash_off, "打开补光灯") { toggleTorch() }
        flip = MediaControls.icon(this, R.drawable.live_photo_flip, "切换摄像头") { switchCamera() }
        controls.addView(flash, FrameLayout.LayoutParams(dp(48), dp(48), Gravity.START or Gravity.CENTER_VERTICAL).apply { marginStart = dp(34) })
        controls.addView(flip, FrameLayout.LayoutParams(dp(48), dp(48), Gravity.END or Gravity.CENTER_VERTICAL).apply { marginEnd = dp(34) })
        shutter = Shutter()
        controls.addView(shutter, FrameLayout.LayoutParams(dp(80), dp(80), Gravity.CENTER))
        val label = intent.getStringExtra("confirmText") ?: "使用"
        confirm = action(label, label) { if (reviewing) deliverVideo() }.apply {
            textSize = 16f
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            maxWidth = resources.displayMetrics.widthPixels - dp(48)
            setPadding(dp(20), dp(6), dp(20), dp(6))
            if (cameraSession) minimumWidth = dp(88)
            minimumHeight = dp(48)
            background = MediaControls.actionBackground(context, MediaControls.accent, 12)
        }
        controls.addView(confirm, FrameLayout.LayoutParams(-2, -2, Gravity.END or Gravity.CENTER_VERTICAL).apply {
            marginEnd = dp(24)
        })
        root.addView(controls, LinearLayout.LayoutParams(-1, dp(120)))
        if (cameraSession) {
            // Use the same 9:16 preview, safe areas and minimum 112dp footer as Flutter.
            window.clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
            WindowCompat.setDecorFitsSystemWindows(window, false)
            window.statusBarColor = Color.TRANSPARENT
            if (Build.VERSION.SDK_INT >= 28) {
                window.attributes = window.attributes.apply {
                    layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
            }
            fun resizeControls(w: Int, h: Int) {
                val height = max(dp(112) + controls.paddingBottom, h - w * 16 / 9)
                if (controls.layoutParams.height != height) {
                    controls.layoutParams = LinearLayout.LayoutParams(-1, height)
                }
            }
            ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
                val area = insets.getInsets(WindowInsetsCompat.Type.systemBars() or
                    WindowInsetsCompat.Type.displayCutout())
                controls.setPadding(area.left, 0, area.right, area.bottom)
                back.layoutParams = (back.layoutParams as FrameLayout.LayoutParams).apply {
                    topMargin = area.top + dp(8)
                    marginStart = dp(12) + if (root.layoutDirection == View.LAYOUT_DIRECTION_RTL) area.right else area.left
                }
                resizeControls(root.width, root.height)
                insets
            }
            root.addOnLayoutChangeListener { _, l, t, r, b, _, _, _, _ -> resizeControls(r - l, b - t) }
            previewArea.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> fitSurface() }
            flash.background = MediaControls.actionBackground(this, Color.TRANSPARENT, 24)
            flip.background = MediaControls.actionBackground(this, Color.TRANSPARENT, 24)
            back.background = MediaControls.actionBackground(this, 0x66000000, 24)
        }
        hint = TextView(this).apply {
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            textSize = 14f
            setPadding(dp(12), dp(5), dp(12), dp(5))
            if (cameraSession) includeFontPadding = false
            background = MediaControls.background(context, if (cameraSession) 0xB3101415.toInt() else MediaControls.surface, 18)
        }
        previewArea.addView(hint, FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply {
            bottomMargin = dp(64)
        })
        setContentView(root)
        showReviewControls()
        updateControls()
        requestAccess()
    }

    override fun finish() {
        super.finish()
        if (cameraSession) overridePendingTransition(0, 0)
    }

    private fun dp(value: Int) = (value * resources.displayMetrics.density + .5f).toInt()
    private fun action(label: String, description: String, action: () -> Unit) = TextView(this).apply {
        text = label; contentDescription = description; typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        gravity = Gravity.CENTER; setTextColor(Color.WHITE)
        isFocusable = true
        setOnClickListener { action() }
    }
    private fun has(permission: String) = Build.VERSION.SDK_INT < 23 || checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun requestAccess() {
        val missing = mutableListOf<String>()
        if (!has(Manifest.permission.CAMERA)) missing += Manifest.permission.CAMERA
        if (mode == "videoOnly" && !has(Manifest.permission.RECORD_AUDIO)) missing += Manifest.permission.RECORD_AUDIO
        if (Build.VERSION.SDK_INT >= 23 && missing.isNotEmpty()) {
            permissionPending = true
            requestPermissions(missing.toTypedArray(), 1)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        permissionPending = false
        if (!has(Manifest.permission.CAMERA) || (mode == "videoOnly" && !has(Manifest.permission.RECORD_AUDIO))) {
            fail("拍摄需要相机权限，录像还需麦克风权限。可在系统设置中开启。", "permission_denied"); return
        }
        if (requestCode == 2) message(if (has(Manifest.permission.RECORD_AUDIO)) "请再次长按开始录像" else "录像需要麦克风权限")
        openIfReady()
    }

    override fun onSaveInstanceState(state: Bundle) {
        super.onSaveInstanceState(state)
        state.putBoolean("reviewing", reviewing)
        state.putInt("cameraId", cameraId)
    }

    override fun onBackPressed() {
        if (reviewing) retake() else super.onBackPressed()
    }

    override fun onDestroy() {
        unregisterReviewBack?.invoke()
        super.onDestroy()
    }

    override fun onResume() {
        super.onResume()
        active = true
        if (orientationListener.canDetectOrientation()) orientationListener.enable()
        openIfReady()
    }
    override fun onPause() {
        orientationListener.disable()
        active = false
        pressed = false
        main.removeCallbacks(longPress)
        clearNotice()
        if (!isFinishing && (recorder != null || photoPending)) finish()
        releasePlayback()
        releaseHardware()
        super.onPause()
    }

    override fun surfaceCreated(holder: SurfaceHolder) { readySurface = true; openIfReady() }
    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}
    override fun surfaceDestroyed(holder: SurfaceHolder) {
        readySurface = false
        if (recorder != null || photoPending) finish()
        releasePlayback()
        releaseHardware()
    }

    private fun openIfReady() {
        if (!active || isFinishing || !readySurface) return
        if (reviewing) { playReview(); return }
        if (permissionPending || !has(Manifest.permission.CAMERA) || camera != null) return
        try {
            val device = Camera.open(cameraId)
            camera = device
            device.setErrorCallback { _, source -> if (source === camera) fail("相机连接已中断") }
            profile = if (mode == "photoOnly") null else
                (if (intent.getBooleanExtra("highQuality", false)) listOf(CamcorderProfile.QUALITY_HIGH) else emptyList())
                    .plus(listOf(CamcorderProfile.QUALITY_720P, CamcorderProfile.QUALITY_480P, CamcorderProfile.QUALITY_CIF,
                    CamcorderProfile.QUALITY_QVGA, CamcorderProfile.QUALITY_LOW))
                    .firstOrNull { CamcorderProfile.hasProfile(cameraId, it) }?.let { CamcorderProfile.get(cameraId, it) }
            val params = device.parameters
            val ratio = profile?.let { it.videoFrameWidth.toDouble() / it.videoFrameHeight }
                ?: if (cameraSession) 16.0 / 9.0 else 4.0 / 3.0
            val size = params.supportedPreviewSizes.minByOrNull {
                abs(it.width.toDouble() / it.height - ratio) * 10 + abs(it.width - 1280) / 5000.0
            } ?: error("相机没有支持的预览尺寸")
            params.setPreviewSize(size.width, size.height)
            if (cameraSession && mode != "videoOnly") {
                params.supportedPictureSizes
                    ?.filter { abs(it.width.toDouble() / it.height - ratio) < 0.02 && it.width <= 4096 }
                    ?.maxByOrNull { it.width }?.let { params.setPictureSize(it.width, it.height) }
            }
            if (params.supportedFocusModes?.contains(Camera.Parameters.FOCUS_MODE_CONTINUOUS_VIDEO) == true)
                params.focusMode = Camera.Parameters.FOCUS_MODE_CONTINUOUS_VIDEO
            device.parameters = params
            val info = cameraInfo()
            val displayDegrees = windowManager.defaultDisplay.rotation * 90
            val orientation = if (info.facing == Camera.CameraInfo.CAMERA_FACING_FRONT)
                (360 - (info.orientation + displayDegrees) % 360) % 360
            else (info.orientation - displayDegrees + 360) % 360
            device.setDisplayOrientation(orientation)
            previewArea.post {
                if (device !== camera) return@post
                val rotated = orientation % 180 != 0
                sourceWidth = if (rotated) size.height else size.width
                sourceHeight = if (rotated) size.width else size.height
                fitSurface()
            }
            device.setPreviewDisplay(surface.holder)
            device.startPreview()
            torch = false
            flash.setImageResource(R.drawable.live_photo_flash_off)
            flash.setColorFilter(Color.WHITE)
            flash.contentDescription = "打开补光灯"
            flash.visibility = if (params.supportedFlashModes?.contains(Camera.Parameters.FLASH_MODE_TORCH) == true) View.VISIBLE else View.INVISIBLE
            flip.visibility = if (Camera.getNumberOfCameras() > 1) View.VISIBLE else View.INVISIBLE
            configureZoom(params)
            updateControls()
        } catch (e: Exception) { fail("无法打开相机：${e.localizedMessage}") }
    }

    private fun fitSurface() {
        val width = previewArea.width
        val height = previewArea.height
        if (sourceWidth <= 0 || sourceHeight <= 0 || width <= 0 || height <= 0) return
        val scale = CameraSessionPolicy.previewScale(width, height, sourceWidth, sourceHeight,
            cameraSession, reviewing)
        val w = (sourceWidth * scale).toInt()
        val h = (sourceHeight * scale).toInt()
        if (w != surface.layoutParams.width || h != surface.layoutParams.height) {
            surface.layoutParams = FrameLayout.LayoutParams(w, h, Gravity.CENTER)
        }
    }

    private fun cameraInfo() = Camera.CameraInfo().also { Camera.getCameraInfo(cameraId, it) }
    private fun outputRotation(): Int {
        val info = cameraInfo()
        val degrees = deviceOrientation ?: (360 - windowManager.defaultDisplay.rotation * 90) % 360
        return CaptureOrientation.output(info.orientation, info.facing == Camera.CameraInfo.CAMERA_FACING_FRONT, degrees)
    }
    private fun switchCamera() {
        if (recorder != null || photoPending || pressed) return
        val count = Camera.getNumberOfCameras()
        if (count < 2) return
        val facing = cameraInfo().facing
        cameraId = (0 until count).firstOrNull {
            Camera.CameraInfo().also { info -> Camera.getCameraInfo(it, info) }.facing != facing
        } ?: (cameraId + 1) % count
        releaseHardware(); openIfReady()
    }
    private fun toggleTorch() {
        if (recorder != null || photoPending) return
        val device = camera ?: return
        runCatching {
            val p = device.parameters
            p.flashMode = if (torch) Camera.Parameters.FLASH_MODE_OFF else Camera.Parameters.FLASH_MODE_TORCH
            device.parameters = p; torch = !torch
            flash.setImageResource(if (torch) R.drawable.live_photo_flash else R.drawable.live_photo_flash_off)
            flash.setColorFilter(if (torch) MediaControls.accent else Color.WHITE)
            flash.contentDescription = if (torch) "关闭补光灯" else "打开补光灯"
        }.onFailure { message("此摄像头无法切换补光灯") }
    }
    private fun configureZoom(params: Camera.Parameters) {
        zoom.removeAllViews()
        if (cameraSession) {
            previewArea.setOnTouchListener(null)
            if (params.isZoomSupported) enablePinch(params)
            return
        }
        if (!params.isZoomSupported) return
        val ratios = params.zoomRatios ?: return
        for (index in CameraZoomStops.indices(ratios)) {
            val percent = ratios[index]
            val factor = CameraZoomStops.label(percent)
            val button = action("${factor}×", "${factor} 倍变焦") { setZoom(index) }.apply {
                tag = index
                textSize = 15f
                minimumWidth = dp(48)
                setPadding(dp(6), 0, dp(6), 0)
            }
            zoom.addView(button, LinearLayout.LayoutParams(-2, -1))
        }
        selectZoom(params.zoom)
    }

    @android.annotation.SuppressLint("ClickableViewAccessibility")
    private fun enablePinch(params: Camera.Parameters) {
        val ratios = params.zoomRatios ?: return
        if (ratios.size < 2 || ratios.any { it <= 0 } || params.zoom !in ratios.indices) return
        val position = CameraSessionPolicy(ratios, params.zoom)
        var applied = params.zoom
        val pinch = ScaleGestureDetector(this, object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
            override fun onScale(detector: ScaleGestureDetector): Boolean {
                // Camera1 is unlocked for MediaRecorder. Change parameters only when it is ours.
                if (photoPending || recorder != null || reviewing || isFinishing) return true
                val device = camera ?: return true
                val target = position.scale(detector.scaleFactor)
                if (target != applied) {
                    runCatching {
                        val current = device.parameters
                        current.zoom = target
                        device.parameters = current
                        applied = target
                    }
                }
                return true
            }
        })
        pinch.isQuickScaleEnabled = false
        previewArea.setOnTouchListener { _, event ->
            pinch.onTouchEvent(event)
            true
        }
    }

    private fun selectZoom(index: Int) {
        for (i in 0 until zoom.childCount) {
            val button = zoom.getChildAt(i) as TextView
            button.isSelected = button.tag == index
            button.background = MediaControls.actionBackground(this, if (button.isSelected) MediaControls.accent else Color.TRANSPARENT, 24)
        }
    }

    private fun setZoom(index: Int) {
        val device = camera ?: return
        if (recorder != null || photoPending || reviewing) return
        runCatching {
            val params = device.parameters
            params.zoom = index
            device.parameters = params
            selectZoom(device.parameters.zoom)
        }.onFailure { message("此摄像头无法切换变焦") }
    }

    private fun takePhoto() {
        val device = camera ?: return
        if (photoPending || recorder != null || isFinishing) return
        clearNotice()
        photoPending = true
        updateControls()
        try {
            val params = device.parameters
            params.setRotation(outputRotation())
            device.parameters = params
            device.takePicture(null, null) { bytes, _ ->
                if (!active || isFinishing) return@takePicture
                try {
                    check(bytes != null && bytes.isNotEmpty()) { "相机未返回照片" }
                    if (cameraSession) {
                        val stage = requireNotNull(photoStagers[intent.getStringExtra("visit")])
                        stage(bytes, previewArea.height) {
                            if (active && !isFinishing) {
                                setResult(RESULT_OK)
                                finish()
                            }
                        }
                    } else {
                        File(requireNotNull(intent.getStringExtra("photo"))).writeBytes(bytes)
                        setResult(RESULT_OK)
                        finish()
                    }
                } catch (e: Exception) { fail("无法保存照片：${e.localizedMessage}") }
            }
        } catch (e: Exception) { fail("无法拍照：${e.localizedMessage}") }
    }

    private fun startRecording() {
        val device = camera ?: return
        if (photoPending || recorder != null || isFinishing) return
        clearNotice()
        if (!has(Manifest.permission.RECORD_AUDIO)) {
            if (Build.VERSION.SDK_INT >= 23) {
                permissionPending = true
                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 2)
            }
            return
        }
        val config = profile ?: run { message("当前摄像头不支持录像"); return }
        try {
            device.unlock()
            val media = MediaRecorder()
            recorder = media
            media.setCamera(device)
            media.setAudioSource(MediaRecorder.AudioSource.CAMCORDER)
            media.setVideoSource(MediaRecorder.VideoSource.CAMERA)
            if (intent.getBooleanExtra("highQuality", false)) {
                media.setProfile(config)
            } else {
                media.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                media.setVideoSize(config.videoFrameWidth, config.videoFrameHeight)
                media.setVideoFrameRate(config.videoFrameRate.coerceAtMost(30))
                media.setVideoEncodingBitRate(config.videoBitRate.coerceAtMost(3_000_000))
                media.setVideoEncoder(MediaRecorder.VideoEncoder.H264)
                media.setAudioSamplingRate(config.audioSampleRate)
                media.setAudioChannels(config.audioChannels)
                media.setAudioEncodingBitRate(config.audioBitRate.coerceAtMost(128000))
                media.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
            }
            media.setOrientationHint(outputRotation())
            media.setOutputFile(requireNotNull(intent.getStringExtra("movie")))
            media.setPreviewDisplay(surface.holder.surface)
            if (limit <= Int.MAX_VALUE) media.setMaxDuration(limit.toInt())
            media.setOnInfoListener { current, what, _ ->
                if (current === recorder && what == MediaRecorder.MEDIA_RECORDER_INFO_MAX_DURATION_REACHED) stopRecording(true)
            }
            media.setOnErrorListener { current, _, _ -> if (current === recorder) fail("录像中断，请重试") }
            media.prepare()
            media.start()
            recordingStart = SystemClock.elapsedRealtime()
            // Stop before the last encoded audio/video frame can cross the caller's limit.
            main.postDelayed(finishAtLimit, limit - min(100L, limit / 10))
            updateControls()
            if (cameraSession) recordingClock.run()
        } catch (e: Exception) { fail("无法开始录像：${e.localizedMessage}") }
    }

    private fun stopRecording(keep: Boolean) {
        val media = recorder ?: return
        recorder = null
        main.removeCallbacks(finishAtLimit)
        main.removeCallbacks(recordingClock)
        val success = runCatching { media.stop() }.isSuccess
        media.release()
        if (keep && cameraSession && (!success || (minimum > 0L && !meetsMinimum()))) {
            pressed = false
            releaseHardware()
            stagedMovie.delete()
            openIfReady()
            message(CameraSessionPolicy.shortRecordingHint(minimum))
        } else if (keep && success) {
            if (intent.getBooleanExtra("reviewVideo", false)) {
                reviewing = true
                pressed = false
                releaseHardware()
                showReviewControls()
                playReview()
            } else deliverVideo()
        } else if (keep) {
            message("录制时间太短，请重新录制")
            releaseHardware()
            openIfReady()
        }
        updateControls()
    }
    // Base the minimum on encoded duration, not the long-press interval.
    private fun meetsMinimum(): Boolean {
        val reader = MediaMetadataRetriever()
        return try {
            reader.setDataSource(stagedMovie.path)
            (reader.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0) >= minimum
        } catch (_: Exception) {
            false
        } finally { reader.release() }
    }

    private fun deliverVideo() {
        if (isFinishing) return
        releasePlayback()
        setResult(RESULT_OK, Intent().putExtra("recorded", true).putExtra("videoReviewed", reviewing))
        finish()
    }

    private fun showReviewControls() {
        back.setImageResource(if (reviewing) R.drawable.live_photo_back else R.drawable.live_photo_close)
        back.contentDescription = if (reviewing) "返回拍摄" else "取消拍摄"
        confirm.visibility = if (reviewing) View.VISIBLE else View.GONE
        shutter.visibility = if (reviewing) View.INVISIBLE else View.VISIBLE
        hint.visibility = if (reviewing) View.GONE else View.VISIBLE
        if (reviewing) {
            flash.visibility = View.INVISIBLE
            flip.visibility = View.INVISIBLE
            zoom.visibility = View.GONE
            // Android 13+ can dispatch system gestures directly, bypassing onBackPressed.
            if (Build.VERSION.SDK_INT >= 33 && unregisterReviewBack == null) {
                val callback = android.window.OnBackInvokedCallback { if (reviewing) retake() }
                onBackInvokedDispatcher.registerOnBackInvokedCallback(
                    android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT, callback)
                unregisterReviewBack = { onBackInvokedDispatcher.unregisterOnBackInvokedCallback(callback) }
            }
        } else {
            unregisterReviewBack?.invoke()
            unregisterReviewBack = null
        }
    }

    private fun retake() {
        if (!reviewing || isFinishing) return
        releasePlayback()
        if (stagedMovie.exists() && !stagedMovie.delete()) {
            fail("无法清理本段录像，请重新打开相机")
            return
        }
        reviewing = false
        hint.setOnClickListener(null)
        hint.isClickable = false
        showReviewControls()
        updateControls()
        openIfReady()
    }

    private fun playReview() {
        if (!active || !readySurface || !reviewing || playback != null || isFinishing) return
        hint.visibility = View.GONE
        try {
            val player = MediaPlayer()
            playback = player
            player.setDataSource(stagedMovie.path)
            player.setDisplay(surface.holder)
            player.isLooping = true
            player.setOnErrorListener { current, _, _ ->
                if (current === playback) reviewFailed()
                true
            }
            player.setOnPreparedListener { current ->
                if (current === playback) {
                    sourceWidth = current.videoWidth
                    sourceHeight = current.videoHeight
                    fitSurface()
                    runCatching { current.start() }.onFailure { reviewFailed() }
                }
            }
            player.prepareAsync()
        } catch (_: Exception) { reviewFailed() }
    }

    private fun reviewFailed() {
        releasePlayback()
        hint.text = "回放失败，点击重试"
        hint.visibility = View.VISIBLE
        hint.setOnClickListener { playReview() }
    }

    private fun releasePlayback() {
        val player = playback ?: return
        playback = null
        player.setOnPreparedListener(null)
        player.setOnErrorListener(null)
        player.release()
    }

    private fun releaseHardware() {
        zoom.visibility = View.GONE
        if (cameraSession) previewArea.setOnTouchListener(null)
        zoom.removeAllViews()
        main.removeCallbacks(finishAtLimit)
        main.removeCallbacks(recordingClock)
        recorder?.let { media ->
            recorder = null
            runCatching { media.stop() }
            media.release()
        }
        camera?.let { device ->
            camera = null
            runCatching { device.setErrorCallback(null); device.stopPreview() }
            runCatching { device.release() }
        }
    }

    private fun updateControls() {
        if (reviewing) return
        val recording = recorder != null
        val guidance = when {
            recording && holdToRecord -> "松开结束"
            recording -> "点击结束录像"
            mode == "photoOnly" -> if (cameraSession) "轻触拍照" else "点击拍照"
            mode == "videoOnly" && holdToRecord -> "长按录像"
            mode == "videoOnly" -> "点击录像"
            cameraSession -> "轻触拍照，长按录像"
            else -> "点击拍照，长按录像"
        }
        if (!(recording && cameraSession)) hint.text = notice ?: guidance
        shutter.contentDescription = guidance
        shutter.invalidate()
        flash.isEnabled = !recording
        flip.isEnabled = !recording
        if (cameraSession && recording) {
            // openIfReady restores each action from the active lens capabilities.
            flash.visibility = View.INVISIBLE
            flip.visibility = View.INVISIBLE
        }
        val showZoom = camera != null && !recording && !photoPending && zoom.childCount > 1
        zoom.visibility = if (showZoom) View.VISIBLE else View.GONE
        val hintLayout = hint.layoutParams as FrameLayout.LayoutParams
        val bottomMargin = dp(if (showZoom) 64 else 12)
        if (hintLayout.bottomMargin != bottomMargin) {
            hintLayout.bottomMargin = bottomMargin
            hint.layoutParams = hintLayout
        }
        flip.alpha = if (recording) .45f else 1f
        flash.alpha = flip.alpha
    }

    private fun clearNotice() {
        main.removeCallbacks(dismissNotice)
        notice = null
    }

    private fun message(text: String) {
        if (!cameraSession) {
            Toast.makeText(this, text, Toast.LENGTH_SHORT).show()
            return
        }
        clearNotice()
        notice = text
        hint.text = text
        hint.announceForAccessibility(text)
        main.postDelayed(dismissNotice, 2500L)
    }
    private fun fail(text: String, code: String = "capture_failed") {
        if (isFinishing) return
        setResult(RESULT_CANCELED, Intent().putExtra("error", text).putExtra("code", code))
        finish()
    }

    private inner class Shutter : View(this@MediaCaptureActivity) {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        init {
            isClickable = true; isFocusable = true
            if (holdToRecord) {
                setOnLongClickListener { holdTriggered = true; startRecording(); true }
            }
        }
        override fun onTouchEvent(event: MotionEvent): Boolean {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    if (notice != null) {
                        clearNotice()
                        updateControls()
                    }
                    pressed = true; holdTriggered = false
                    if (holdToRecord) main.postDelayed(longPress,
                        if (cameraSession) 350L else ViewConfiguration.getLongPressTimeout().toLong())
                }
                MotionEvent.ACTION_UP -> {
                    main.removeCallbacks(longPress)
                    if (!pressed) return true
                    pressed = false
                    if (holdTriggered) {
                        if (recorder != null) stopRecording(true)
                    } else performClick()
                }
                MotionEvent.ACTION_CANCEL -> {
                    main.removeCallbacks(longPress); pressed = false
                    if (holdToRecord && recorder != null) { stopRecording(false); releaseHardware(); openIfReady() }
                }
            }
            return true
        }
        override fun getAccessibilityClassName(): CharSequence = android.widget.Button::class.java.name

        override fun performClick(): Boolean {
            super.performClick()
            if (recorder != null) stopRecording(true)
            else if (mode == "videoOnly" && holdToRecord) message("长按录像，松开结束")
            else if (mode == "videoOnly") startRecording() else takePhoto()
            return true
        }
        override fun onDraw(canvas: Canvas) {
            val middle = width / 2f
            val recording = recorder != null
            paint.style = Paint.Style.STROKE
            paint.strokeWidth = dp(if (recording) 5 else 2).toFloat()
            val radius = middle - if (cameraSession) paint.strokeWidth / 2f else dp(5).toFloat()
            paint.color = when {
                !recording -> Color.WHITE
                cameraSession -> 0xFF45504E.toInt()
                else -> Color.DKGRAY
            }
            canvas.drawCircle(middle, middle, radius, paint)
            if (recording) {
                paint.color = MediaControls.accent
                paint.strokeCap = Paint.Cap.ROUND
                val progress = ((SystemClock.elapsedRealtime() - recordingStart).toFloat() / limit).coerceIn(0f, 1f)
                canvas.drawArc(middle-radius, middle-radius, middle+radius, middle+radius, -90f, progress * 360f, false, paint)
                postInvalidateDelayed(32)
            }
            paint.style = Paint.Style.FILL; paint.color = Color.WHITE
            val core = when {
                recording && cameraSession -> dp(14).toFloat()
                recording -> radius * .37f
                cameraSession -> dp(32).toFloat()
                else -> radius * .83f
            }
            canvas.drawCircle(middle, middle, core, paint)
        }
    }
}
