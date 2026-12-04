package tvbox.next.tvbox_client

import android.content.res.Configuration
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    // Phone and tablet playback: brightness, media volume, keep-screen-on, picture-in-picture.
    private var playback: PlaybackChannel? = null
    private var nativePlayers: NativePlayerChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        DeviceChannel.register(flutterEngine, this)
        DiagnosticsChannel.register(flutterEngine, this)
        playback = PlaybackChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        nativePlayers = NativePlayerChannel(this, flutterEngine)
        // Share sheet and Downloads for exports of downloads (see AndroidChannel).
        tvbox.next.tvbox_client.engine.AndroidChannel.attach(this, flutterEngine)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        nativePlayers?.dispose()
        nativePlayers = null
        playback?.dispose()
        playback = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onStart() {
        super.onStart()
        nativePlayers?.setActivityVisible(true)
    }

    override fun onStop() {
        nativePlayers?.setActivityVisible(false)
        super.onStop()
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        playback?.onUserLeaveHint()
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        playback?.onPictureInPictureModeChanged(isInPictureInPictureMode)
    }
}
