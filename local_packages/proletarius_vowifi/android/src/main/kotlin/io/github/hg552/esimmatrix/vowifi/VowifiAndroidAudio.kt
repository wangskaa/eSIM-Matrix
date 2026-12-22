package io.github.hg552.esimmatrix.vowifi

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.NoiseSuppressor
import android.os.Build
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Full-duplex 8 kHz 16-bit mono PCM audio bridge (320 bytes = 20 ms frames)
 * between Android AudioRecord/AudioTrack and Go mobilecore's WritePCM/ReadPCM.
 */
internal class VowifiAndroidAudio(
    private val context: Context,
    private val onError: (Throwable) -> Unit,
) {
    companion object {
        private const val TAG = "VowifiAndroidAudio"
        private const val SAMPLE_RATE = 8_000
        private const val FRAME_BYTES = 320 // 160 signed16 samples = 20 ms @ 8 kHz
    }

    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val lock = Any()
    private val muted = AtomicBoolean(false)
    private val speakerRequested = AtomicBoolean(false)

    @Volatile
    private var running = false

    @Volatile
    private var wantsAudio = false

    @Volatile
    private var transmit: ((ByteArray) -> Unit)? = null

    private var audioRecord: AudioRecord? = null
    private var audioTrack: AudioTrack? = null
    private var echoCanceler: AcousticEchoCanceler? = null
    private var noiseSuppressor: NoiseSuppressor? = null
    private var captureThread: Thread? = null
    private var focusRequest: AudioFocusRequest? = null
    private var previousAudioMode: Int = AudioManager.MODE_NORMAL

    fun attach(transmitFrame: (ByteArray) -> Unit) {
        synchronized(lock) {
            transmit = transmitFrame
            if (wantsAudio && !running) {
                startAudioLocked()
            }
        }
    }

    fun setMediaReady(ready: Boolean) {
        synchronized(lock) {
            if (wantsAudio == ready) return
            wantsAudio = ready
            if (ready) {
                startAudioLocked()
            } else {
                stopAudioLocked()
            }
        }
    }

    fun setMuted(value: Boolean) {
        muted.set(value)
    }

    fun setSpeaker(enabled: Boolean) {
        speakerRequested.set(enabled)
        synchronized(lock) {
            applySpeakerRouteLocked(enabled)
        }
    }

    fun controlState(): Map<String, Any> {
        val isSpeaker = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audioManager.communicationDevice?.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
        } else {
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn
        }
        return mapOf(
            "muted" to muted.get(),
            "speaker" to isSpeaker,
        )
    }

    fun receive(pcmFrame: ByteArray) {
        val track = synchronized(lock) { audioTrack } ?: return
        if (!running || pcmFrame.isEmpty()) return
        try {
            track.write(pcmFrame, 0, pcmFrame.size, AudioTrack.WRITE_NON_BLOCKING)
        } catch (e: Throwable) {
            Log.w(TAG, "AudioTrack write error: ${e.message}")
        }
    }

    fun stop() {
        synchronized(lock) {
            wantsAudio = false
            transmit = null
            muted.set(false)
            speakerRequested.set(false)
            stopAudioLocked()
        }
    }

    @SuppressLint("MissingPermission")
    private fun startAudioLocked() {
        if (running) return
        val tx = transmit ?: return
        try {
            previousAudioMode = audioManager.mode
            requestAudioFocusLocked()
            audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
            applySpeakerRouteLocked(speakerRequested.get())

            val minRecordBuf = AudioRecord.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            ).coerceAtLeast(FRAME_BYTES * 8)

            val record = AudioRecord(
                MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                minRecordBuf,
            )
            if (record.state != AudioRecord.STATE_INITIALIZED) {
                record.release()
                throw IllegalStateException("AudioRecord could not initialize for voice capture.")
            }

            if (AcousticEchoCanceler.isAvailable()) {
                echoCanceler = runCatching {
                    AcousticEchoCanceler.create(record.audioSessionId)?.apply { enabled = true }
                }.getOrNull()
            }
            if (NoiseSuppressor.isAvailable()) {
                noiseSuppressor = runCatching {
                    NoiseSuppressor.create(record.audioSessionId)?.apply { enabled = true }
                }.getOrNull()
            }

            val minTrackBuf = AudioTrack.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_OUT_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
            ).coerceAtLeast(FRAME_BYTES * 8)

            val track = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build(),
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build(),
                )
                .setBufferSizeInBytes(minTrackBuf)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()

            if (track.state != AudioTrack.STATE_INITIALIZED) {
                record.release()
                track.release()
                throw IllegalStateException("AudioTrack could not initialize for voice playback.")
            }

            audioRecord = record
            audioTrack = track
            running = true
            track.play()
            record.startRecording()

            captureThread = Thread({
                val frame = ByteArray(FRAME_BYTES)
                val silence = ByteArray(FRAME_BYTES)
                while (running) {
                    var offset = 0
                    while (offset < FRAME_BYTES && running) {
                        val read = try {
                            record.read(frame, offset, FRAME_BYTES - offset)
                        } catch (_: Throwable) {
                            -1
                        }
                        if (read <= 0) break
                        offset += read
                    }
                    if (!running) break
                    if (offset == FRAME_BYTES) {
                        val payload = if (muted.get()) silence else frame.copyOf()
                        try {
                            tx(payload)
                        } catch (e: Throwable) {
                            if (running) {
                                Log.w(TAG, "writePCM error: ${e.message}")
                            }
                        }
                    }
                }
            }, "vowifi-mic-capture").apply {
                priority = Thread.MAX_PRIORITY
                isDaemon = true
                start()
            }
        } catch (e: Throwable) {
            stopAudioLocked()
            onError(e)
        }
    }

    private fun stopAudioLocked() {
        running = false
        captureThread?.interrupt()
        captureThread = null

        runCatching { echoCanceler?.release() }
        echoCanceler = null
        runCatching { noiseSuppressor?.release() }
        noiseSuppressor = null

        runCatching {
            audioRecord?.stop()
            audioRecord?.release()
        }
        audioRecord = null

        runCatching {
            audioTrack?.pause()
            audioTrack?.flush()
            audioTrack?.stop()
            audioTrack?.release()
        }
        audioTrack = null

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            runCatching { audioManager.clearCommunicationDevice() }
        } else {
            @Suppress("DEPRECATION")
            runCatching { audioManager.isSpeakerphoneOn = false }
        }
        runCatching { audioManager.mode = previousAudioMode }
        abandonAudioFocusLocked()
    }

    private fun applySpeakerRouteLocked(enabled: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val devices = audioManager.availableCommunicationDevices
            val target = if (enabled) {
                devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
            } else {
                devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE }
                    ?: devices.firstOrNull {
                        it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET
                    }
            }
            if (target != null) {
                runCatching { audioManager.setCommunicationDevice(target) }
            } else if (!enabled) {
                runCatching { audioManager.clearCommunicationDevice() }
            }
        } else {
            @Suppress("DEPRECATION")
            runCatching { audioManager.isSpeakerphoneOn = enabled }
        }
    }

    private fun requestAudioFocusLocked() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build(),
                )
                .build()
            focusRequest = request
            audioManager.requestAudioFocus(request)
        } else {
            @Suppress("DEPRECATION")
            audioManager.requestAudioFocus(
                null,
                AudioManager.STREAM_VOICE_CALL,
                AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE,
            )
        }
    }

    private fun abandonAudioFocusLocked() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            focusRequest?.let { runCatching { audioManager.abandonAudioFocusRequest(it) } }
            focusRequest = null
        } else {
            @Suppress("DEPRECATION")
            runCatching { audioManager.abandonAudioFocus(null) }
        }
    }
}
