package dev.livephoto.kit

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.VideoView
import java.io.File

/** Native playback; a prepared player or static frame never counts as played. */
class MotionPreviewActivity : Activity() {
    private lateinit var video: VideoView
    private lateinit var status: TextView
    private lateinit var toggle: ImageButton
    private var player: MediaPlayer? = null
    private var rendered = false
    private var foreground = false
    private var wantsPlayback = true
    private var playOnce = false
    private var standalone = false
    private var completed = false
    private var position = 0
    private var muted = false
    private var error: String? = null
    private var playbackFile: File? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        rendered = savedInstanceState?.getBoolean("rendered") ?: false
        wantsPlayback = savedInstanceState?.getBoolean("wantsPlayback") ?: true
        playOnce = intent.getBooleanExtra("playOnce", false)
        completed = savedInstanceState?.getBoolean("completed") ?: false
        muted = savedInstanceState?.getBoolean("muted") ?: false
        position = savedInstanceState?.getInt("position") ?: 0
        standalone = intent.getBooleanExtra("standalone", false)
        val file = try {
            val workspace = ProcessWorkspace.get(cacheDir)
            workspace.resumeVideo(savedInstanceState?.getString("playbackFile"))
                ?: workspace.receiveVideo(intent.getStringExtra("playbackTicket"))
        } catch (e: Exception) {
            error = "无法打开视频预览：${e.localizedMessage}"
            finish()
            return
        }
        playbackFile = file
        val outer = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.BLACK)
            setOnApplyWindowInsetsListener { view, insets ->
                view.setPadding(insets.systemWindowInsetLeft, insets.systemWindowInsetTop, insets.systemWindowInsetRight, insets.systemWindowInsetBottom)
                insets
            }
        }
        val horizontal = MediaControls.dp(this, 16)
        val spacing = MediaControls.dp(this, 8)
        val target = MediaControls.dp(this, 48)
        val header = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            setPadding(horizontal, spacing, horizontal, spacing)
        }
        header.addView(MediaControls.icon(this, R.drawable.live_photo_back, "关闭") { finish() }, target, target)
        status = TextView(this).apply {
            text = if (standalone) "正在准备视频…" else "正在准备动态视频…"
            textSize = 14f
            setTextColor(Color.WHITE)
            setPadding(horizontal, 0, 0, 0)
        }
        header.addView(status, LinearLayout.LayoutParams(0, -2, 1f))
        outer.addView(header)
        val frame = FrameLayout(this)
        video = VideoView(this).apply { keepScreenOn = true }
        frame.addView(video, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT, Gravity.CENTER))
        outer.addView(frame, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        val controls = LinearLayout(this).apply {
            gravity = Gravity.CENTER
            setPadding(horizontal, spacing, horizontal, spacing)
        }
        toggle = MediaControls.icon(this, R.drawable.live_photo_play, "播放") {
            wantsPlayback = !wantsPlayback
            if (wantsPlayback) {
                if (completed) { video.seekTo(0); position = 0; completed = false }
                video.start()
            } else video.pause()
            updateToggle()
        }
        updateToggle()
        fun ImageButton.updateSound() {
            contentDescription = if (muted) "开启声音" else "静音"
            setImageResource(if (muted) R.drawable.live_photo_muted else R.drawable.live_photo_sound)
        }
        val sound = MediaControls.icon(this, R.drawable.live_photo_sound, "静音") {
            muted = !muted
            applyVolume()
            updateSound()
        }.apply { updateSound() }
        if (!standalone) controls.addView(toggle, LinearLayout.LayoutParams(target, target).apply { marginEnd = spacing * 2 })
        controls.addView(sound, target, target)
        outer.addView(controls)
        setContentView(outer)
        if (Build.VERSION.SDK_INT >= 26) {
            video.setAudioFocusRequest(android.media.AudioManager.AUDIOFOCUS_GAIN)
            video.setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
        }
        if (standalone) video.setMediaController(android.widget.MediaController(this).also { it.setAnchorView(video) })
        video.setOnPreparedListener { mediaPlayer ->
            player = mediaPlayer
            mediaPlayer.isLooping = !playOnce
            applyVolume()
            if (position > 0 && !completed) video.seekTo(position)
            if (foreground && wantsPlayback) video.start()
            status.text = if (completed) "播放已结束" else if (standalone) "视频" else "正在加载画面…"
        }
        video.setOnCompletionListener {
            // Stay in this activity; returning a result requires the user's close.
            // Completion is not the evidence for played: keep the rendering callback.
            wantsPlayback = false
            completed = true
            position = 0
            updateToggle()
            status.text = "播放已结束"
        }
        video.setOnInfoListener { _, what, _ ->
            if (what == MediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START) {
                rendered = true
                status.text = if (standalone) "视频" else "实况"
            }
            false
        }
        video.setOnErrorListener { _, what, extra ->
            error = "系统播放器无法播放该视频（$what / $extra）"
            status.text = error
            wantsPlayback = false
            toggle.isEnabled = false
            true
        }
        video.setVideoPath(file.path)
    }

    private fun updateToggle() {
        toggle.contentDescription = if (wantsPlayback) "暂停" else if (completed) "重新播放" else "播放"
        toggle.setImageResource(if (wantsPlayback) R.drawable.live_photo_pause else R.drawable.live_photo_play)
    }

    private fun applyVolume() { val volume = if (muted) 0f else 1f; player?.setVolume(volume, volume) }

    override fun onResume() {
        super.onResume()
        foreground = true
        if (::video.isInitialized && player != null && wantsPlayback) video.start()
    }

    override fun onPause() {
        foreground = false
        if (::video.isInitialized) {
            if (standalone && player != null) wantsPlayback = video.isPlaying
            position = video.currentPosition
            video.pause()
        }
        super.onPause()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("playbackFile", playbackFile?.path)
        outState.putBoolean("rendered", rendered)
        outState.putBoolean("wantsPlayback", wantsPlayback)
        outState.putBoolean("completed", completed)
        outState.putBoolean("muted", muted)
        outState.putInt("position", if (::video.isInitialized) video.currentPosition else position)
        super.onSaveInstanceState(outState)
    }

    override fun finish() {
        setResult(RESULT_OK, Intent().putExtra("played", rendered).putExtra("error", error))
        super.finish()
    }

    override fun onDestroy() {
        if (::video.isInitialized) video.stopPlayback()
        player = null
        if (!isChangingConfigurations) playbackFile?.delete()
        super.onDestroy()
    }
}
