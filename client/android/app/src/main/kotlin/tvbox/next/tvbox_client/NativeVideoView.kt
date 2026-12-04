package tvbox.next.tvbox_client

import android.content.Context
import android.graphics.Color
import android.graphics.SurfaceTexture
import android.view.Gravity
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.TextureView
import android.view.View
import android.widget.FrameLayout
import androidx.media3.common.text.Cue
import androidx.media3.ui.SubtitleView
import io.flutter.plugin.platform.PlatformView
import kotlin.math.roundToInt

/** A real child SurfaceView lets Android compose the decoder's video plane independently of the Flutter HUD. */
internal class NativeVideoView(context: Context, private val changed: (NativeVideoView, Surface?) -> Unit) : PlatformView {
    private val root = FrameLayout(context).apply {
        setBackgroundColor(Color.BLACK)
        isFocusable = false
        descendantFocusability = FrameLayout.FOCUS_BLOCK_DESCENDANTS
    }
    private var child: View? = null
    private var active: Surface? = null
    private var mode = ""
    private var ratio = 0f
    private var forcedRatio: Float? = null
    private var bitmapLayer: SubtitleView? = null
    var onDispose: () -> Unit = {}
    val displayFps: Double? get() = root.display?.refreshRate?.toDouble()

    init { root.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> resize() } }

    fun configure(output: String) {
        if (mode == output) {
            changed(this, active)
            return
        }
        detach()
        mode = output
        val view = if (output == "texture") {
            TextureView(root.context).also { texture ->
                texture.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                    override fun onSurfaceTextureAvailable(value: SurfaceTexture, width: Int, height: Int) {
                        if (child === texture) update(Surface(value))
                    }
                    override fun onSurfaceTextureDestroyed(value: SurfaceTexture): Boolean {
                        if (child === texture) update(null)
                        return true
                    }
                    override fun onSurfaceTextureSizeChanged(value: SurfaceTexture, w: Int, h: Int) = Unit
                    override fun onSurfaceTextureUpdated(value: SurfaceTexture) = Unit
                }
            }
        } else {
            SurfaceView(root.context).also { surfaceView ->
                surfaceView.holder.addCallback(object : SurfaceHolder.Callback {
                    override fun surfaceCreated(holder: SurfaceHolder) { if (child === surfaceView) update(holder.surface) }
                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, w: Int, h: Int) = Unit
                    override fun surfaceDestroyed(holder: SurfaceHolder) { if (child === surfaceView) update(null) }
                })
            }
        }
        view.isFocusable = false
        child = view
        root.addView(view, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))
        resize()
    }

    private fun update(next: Surface?) {
        val previous = active
        active = next
        changed(this, next)
        if (mode == "texture" && previous !== next) previous?.release()
    }

    fun aspect(width: Int, height: Int, pixelRatio: Float) {
        val next = if (width > 0 && height > 0) width * pixelRatio / height else 0f
        if (next != ratio) { ratio = next; resize() }
    }

    fun bitmapCues(cues: List<Cue>) {
        if (cues.isEmpty() && bitmapLayer == null) return
        val layer = bitmapLayer ?: SubtitleView(root.context).also {
            bitmapLayer = it
            root.addView(it, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))
            resize()
        }
        layer.setCues(cues)
    }

    fun overrideAspect(value: Float?) {
        forcedRatio = value
        resize()
    }

    private fun resize() {
        val video = child ?: return
        val aspect = forcedRatio ?: ratio
        if (root.width <= 0 || root.height <= 0 || aspect <= 0f) return
        val w = minOf(root.width, (root.height * aspect).roundToInt()).coerceAtLeast(1)
        val h = minOf(root.height, (root.width / aspect).roundToInt()).coerceAtLeast(1)
        // PGS/DVB bitmap cue coordinates are relative to the video, including when the TV letterboxes it.
        for (layer in listOfNotNull(video, bitmapLayer)) {
            val params = layer.layoutParams ?: continue
            if (params.width != w || params.height != h) {
                params.width = w
                params.height = h
                layer.layoutParams = params
            }
        }
    }

    fun detach() {
        update(null)
        root.keepScreenOn = false
        child = null
        bitmapLayer = null
        root.removeAllViews()
        mode = ""
    }
    override fun getView(): View = root
    override fun dispose() { detach(); onDispose() }
}
