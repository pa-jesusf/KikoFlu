package com.meteor.kikoeruflutter

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Relays ACTION_AUDIO_BECOMING_NOISY to Dart independently of audio focus.
 *
 * audio_session only registers its noisy receiver while audio focus is held,
 * so simultaneous playback (which never requests focus) needs its own receiver.
 * AudioServiceActivity reuses a process-wide FlutterEngine, so registration is
 * kept process-wide as well: recreating MainActivity never duplicates receivers,
 * and background playback keeps protection after MainActivity is destroyed.
 */
class AudioNoisyBridge(
    context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext
    private val channel = MethodChannel(messenger, CHANNEL_NAME)

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startListening" -> {
                startSharedListening(appContext, channel)
                result.success(true)
            }
            "stopListening" -> {
                stopSharedListening(appContext, channel)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    companion object {
        const val CHANNEL_NAME = "com.meteor.kikoeruflutter/audio_noisy"

        private val mainHandler = Handler(Looper.getMainLooper())
        private var sharedReceiver: BroadcastReceiver? = null
        private var activeChannel: MethodChannel? = null

        @Synchronized
        private fun startSharedListening(
            appContext: Context,
            channel: MethodChannel,
        ) {
            activeChannel = channel
            if (sharedReceiver != null) return

            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (intent?.action != AudioManager.ACTION_AUDIO_BECOMING_NOISY) {
                        return
                    }
                    mainHandler.post {
                        val target = synchronized(this@Companion) {
                            activeChannel
                        } ?: return@post
                        target.invokeMethod("onBecomingNoisy", null)
                    }
                }
            }
            val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                appContext.registerReceiver(
                    receiver,
                    filter,
                    Context.RECEIVER_EXPORTED
                )
            } else {
                appContext.registerReceiver(receiver, filter)
            }
            sharedReceiver = receiver
        }

        @Synchronized
        private fun stopSharedListening(
            appContext: Context,
            channel: MethodChannel,
        ) {
            if (activeChannel === channel) {
                activeChannel = null
            }
            // Only unregister once the active channel is gone so a newer bridge
            // created on Activity recreation keeps its receiver.
            if (activeChannel != null) return
            val current = sharedReceiver ?: return
            sharedReceiver = null
            try {
                appContext.unregisterReceiver(current)
            } catch (_: IllegalArgumentException) {
                // Receiver was already unregistered.
            }
        }
    }
}
