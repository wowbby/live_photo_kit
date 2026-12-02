package dev.livephoto.kit

import android.content.Context
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.File
import java.io.FileInputStream
import java.io.IOException

/** Engine-owned registry: even an engine/activity detach releases every player and lease. */
internal class InlineMotionViewFactory(
    private val messenger: BinaryMessenger,
    private val openRecording: (Map<*, *>) -> LocalPairSource.Opened?
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    private val views = mutableSetOf<InlineMotionView>()
    private var disposed = false
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val view = InlineMotionView(context, messenger, viewId, args as? Map<*, *>, openRecording) { views.remove(it) }
        if (disposed) view.dispose() else views.add(view)
        return view
    }
    fun stopAll() = views.toList().forEach { it.stop() }
    fun disposeAll() { disposed = true; views.toList().forEach { it.dispose() }; views.clear() }
}

/** One-shot, muted motion photos and audible, looping recorded-video reviews. */
internal class InlineMotionView(
    context: Context,
    messenger: BinaryMessenger,
    viewId: Int,
    params: Map<*, *>?,
    openRecording: (Map<*, *>) -> LocalPairSource.Opened?,
    private val onDispose: (InlineMotionView) -> Unit,
) : PlatformView, TextureView.SurfaceTextureListener {
    private val videoPath = params?.get("videoPath") as? String
    private val recordedReview = params?.get("recordedReview") == true
    private var recordedFile: LocalPairSource.Opened? = null
    private val state = if (recordedReview) InlinePlaybackState {
        val opened = params?.let(openRecording) ?: return@InlinePlaybackState null
        recordedFile = opened
        Runnable {
            recordedFile = null
            try { opened.close() } catch (_: IOException) {}
        }
    } else InlinePlaybackState(
        ResourceCache.forProcess(ProcessWorkspace.get(context.cacheDir).media),
        params?.get("assetId") as? String, params?.get("stillPath") as? String,
        videoPath, params?.get("format") as? String,
    )
    private val handler = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, "live_photo_kit/inline_motion/$viewId")
    private var player: MediaPlayer? = null
    private var surface: Surface? = null
    private var token = 0L
    private var videoWidth = 0
    private var videoHeight = 0
    private var disposed = false
    private var detached = false
    private var timeout: Runnable? = null
    private val texture = TextureView(context).apply { surfaceTextureListener = this@InlineMotionView }
    private val root = object : FrameLayout(context) {
        override fun onAttachedToWindow() { super.onAttachedToWindow(); detached = false }
        override fun onDetachedFromWindow() { detached = true; stop(); super.onDetachedFromWindow() }
    }.apply {
        setBackgroundColor(Color.BLACK)
        addView(texture, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
    }
    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "play" -> play(result)
                "stop" -> { stop(); result.success(null) }
                else -> result.notImplemented()
            }
        }
    }
    override fun getView(): View = root
    private fun play(result: MethodChannel.Result) {
        if (detached) { result.error("view_detached", "动态预览视图已离开页面", null); return }
        val next = state.begin { played, error ->
            if (error == null) result.success(mapOf("played" to played))
            else result.error("playback_failed", error, mapOf("played" to played))
        }
        when (next) {
            0L -> { result.error("busy", "动态预览正在播放", null); return }
            -1L -> { result.error("resource_unavailable", "动态预览资源快照已失效，请重新读取", null); return }
            -2L -> { result.error("view_disposed", "动态预览视图已关闭", null); return }
        }
        token = next
        val request = next
        timeout = Runnable { fail(request, "系统播放器准备超时") }.also { handler.postDelayed(it, 15_000) }
        startIfReady(request)
    }
    private fun startIfReady(request: Long) {
        if (disposed || detached || !state.isActive(request) || player != null || !texture.isAvailable) return
        try {
            val media = MediaPlayer()
            player = media
            surface = Surface(texture.surfaceTexture).also { media.setSurface(it) }
            val volume = if (recordedReview) 1f else 0f
            media.setVolume(volume, volume)
            media.isLooping = recordedReview
            media.setOnVideoSizeChangedListener { current, width, height ->
                if (isCurrent(request, current)) { videoWidth = width; videoHeight = height; fitVideo() }
            }
            media.setOnPreparedListener { current ->
                if (isCurrent(request, current)) {
                    try {
                        videoWidth = current.videoWidth; videoHeight = current.videoHeight; fitVideo()
                        root.keepScreenOn = true
                        current.start() // A new player starts at zero for every play request.
                    } catch (error: Exception) { fail(request, error.message ?: "无法启动动态播放") }
                }
            }
            media.setOnInfoListener { current, what, _ ->
                if (isCurrent(request, current) && what == MediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START && state.rendered(request)) {
                    clearTimeout()
                    channel.invokeMethod("ready", null)
                }
                false
            }
            media.setOnCompletionListener { current ->
                if (isCurrent(request, current)) {
                    clearTimeout()
                    root.keepScreenOn = false
                    // Keep the last texture frame and its resource lease until
                    // Dart restores its already-decoded cover and disposes us.
                    state.complete(request, null)
                }
            }
            media.setOnErrorListener { current, what, extra ->
                if (isCurrent(request, current)) fail(request, "系统播放器无法播放该动态视频（$what / $extra）")
                true
            }
            if (recordedReview) {
                val input = requireNotNull(recordedFile).stream() as FileInputStream
                media.setDataSource(input.fd)
            } else {
                media.setDataSource(videoPath)
            }
            media.prepareAsync()
        } catch (error: Exception) { fail(request, error.message ?: "无法准备动态播放") }
    }
    private fun isCurrent(request: Long, current: MediaPlayer): Boolean = !disposed && player === current && state.isActive(request)
    private fun fail(request: Long, message: String) {
        if (!state.isActive(request)) return
        releasePlayer(); state.complete(request, message)
    }
    private fun fitVideo() {
        val width = texture.width.toFloat(); val height = texture.height.toFloat()
        if (width <= 0 || height <= 0 || videoWidth <= 0 || videoHeight <= 0) return
        val scale = minOf(width / videoWidth, height / videoHeight)
        texture.setTransform(Matrix().apply {
            setScale(videoWidth * scale / width, videoHeight * scale / height, width / 2, height / 2)
        })
    }
    private fun clearTimeout() { timeout?.let { handler.removeCallbacks(it) }; timeout = null }
    private fun releasePlayer() {
        clearTimeout()
        val old = player
        player = null // Invalidate callback identity before touching the platform player.
        old?.setOnPreparedListener(null)
        old?.setOnVideoSizeChangedListener(null)
        old?.setOnInfoListener(null)
        old?.setOnCompletionListener(null)
        old?.setOnErrorListener(null)
        old?.release()
        surface?.release(); surface = null
        root.keepScreenOn = false
    }
    fun stop() { releasePlayer(); state.stop() }
    override fun dispose() {
        if (disposed) return
        disposed = true
        releasePlayer(); state.close()
        channel.setMethodCallHandler(null)
        texture.surfaceTextureListener = null
        onDispose(this)
    }
    override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) { fitVideo(); startIfReady(token) }
    override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) = fitVideo()
    override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean { stop(); return true }
    override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit
}
