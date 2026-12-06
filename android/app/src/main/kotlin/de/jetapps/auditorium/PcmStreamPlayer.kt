package de.jetapps.auditorium

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.PlaybackParams
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Gapless PCM16 mono player on top of AudioTrack (MODE_STREAM).
 *
 * Dart keeps the playout logic (ordering, pauses, catch-up) and only feeds a small lookahead
 * (~0.3–0.5 s). This class writes the PCM continuously into one AudioTrack, so there are no
 * gaps between chunks, and reports the real playback position back to Dart.
 *
 * Method channel `auditorium/pcm_player`:
 *   start({sampleRate}), write({bytes, segmentId}), setSpeed({speed}), flush(), stop()
 * Event channel `auditorium/pcm_player/events` (every ~50 ms while started):
 *   {type: "status", playedFrames, writtenFrames, queuedFrames, speed, segmentId, idle, underruns}
 *
 * Threads: method calls and status reports run on the main thread, the writer thread owns the
 * AudioTrack writes. Frame counters are atomic; a flush is requested by the main thread and
 * carried out by the writer thread, so no write can slip in between flushing and resetting
 * the counters (they would drift and Dart would misjudge the buffer level).
 */
class PcmStreamPlayer(messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    /** [generation]: value of [flushGeneration] when the item was queued. */
    private class Item(val bytes: ByteArray, val segmentId: String, val generation: Int)

    private val methodChannel = MethodChannel(messenger, "auditorium/pcm_player")
    private val eventChannel = EventChannel(messenger, "auditorium/pcm_player/events")
    private val mainHandler = Handler(Looper.getMainLooper())

    private val queue = LinkedBlockingQueue<Item>()
    private var track: AudioTrack? = null
    private var writerThread: Thread? = null
    private var events: EventChannel.EventSink? = null
    private var sampleRate = 24000
    private var speed = 1.0f

    @Volatile private var running = false
    /** Frames handed to the AudioTrack since start / the last flush (writer thread). */
    private val writtenFrames = AtomicLong(0)
    /** Frames waiting in [queue]; every item is counted out by whoever takes it from the queue. */
    private val queuedFramesInQueue = AtomicLong(0)
    /** Set by [flush]; the writer thread then empties the AudioTrack and resets the counters. */
    private val flushRequested = AtomicBoolean(false)
    /** Counts flushes (main thread); items queued before the latest flush are dropped. */
    @Volatile private var flushGeneration = 0

    /** Segment boundaries in written-frame coordinates: (startFrame, segmentId). */
    private val segmentStarts = ArrayDeque<Pair<Long, String>>()
    private val segmentLock = Any()

    /** Unwrapping state of the playback head; guarded by [headLock]. */
    private var lastHead = 0L
    private var headWraps = 0L
    private val headLock = Any()

    init {
        methodChannel.setMethodCallHandler(this)
        eventChannel.setStreamHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "start" -> {
                    start(call.argument<Int>("sampleRate") ?: 24000)
                    result.success(null)
                }
                "write" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val segmentId = call.argument<String>("segmentId") ?: ""
                    if (bytes != null && bytes.isNotEmpty()) {
                        queuedFramesInQueue.addAndGet(bytes.size / 2L)
                        queue.offer(Item(bytes, segmentId, flushGeneration))
                    }
                    result.success(null)
                }
                "setSpeed" -> {
                    setSpeed((call.argument<Double>("speed") ?: 1.0).toFloat())
                    result.success(null)
                }
                "flush" -> {
                    flush()
                    result.success(null)
                }
                "stop" -> {
                    stop()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            Log.e(TAG, "pcm_player ${call.method} failed", e)
            result.error("pcm_player_error", e.message, null)
        }
    }

    private fun start(rate: Int) {
        if (running && rate == sampleRate) return
        stop()
        sampleRate = rate
        val minBuf = AudioTrack.getMinBufferSize(
            rate, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT
        )
        // Small hardware buffer (~120 ms) keeps latency low; Dart's lookahead absorbs jitter.
        val bufferBytes = maxOf(minBuf, rate * 2 * 120 / 1000)
        val t = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(rate)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
            )
            .setBufferSizeInBytes(bufferBytes)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        track = t
        flushRequested.set(false)
        resetCounters()
        applySpeed(t)
        t.play()
        running = true
        writerThread = Thread({ writerLoop(t) }, "PcmStreamPlayer-writer").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
        scheduleStatus()
        Log.i(TAG, "started (sampleRate=$rate, buffer=$bufferBytes bytes)")
    }

    /** Drops everything in [queue], keeping [queuedFramesInQueue] exact. */
    private fun drainQueue() {
        while (true) {
            val item = queue.poll() ?: break
            queuedFramesInQueue.addAndGet(-(item.bytes.size / 2L))
        }
    }

    /** Position counters back to zero, as after AudioTrack creation or `AudioTrack.flush()`. */
    private fun resetCounters() {
        synchronized(headLock) {
            writtenFrames.set(0)
            lastHead = 0L
            headWraps = 0L
        }
        synchronized(segmentLock) { segmentStarts.clear() }
    }

    private fun writerLoop(t: AudioTrack) {
        var currentSegment: String? = null
        while (running) {
            val item = try {
                queue.poll(20, TimeUnit.MILLISECONDS)
            } catch (_: InterruptedException) {
                null
            }
            if (flushRequested.compareAndSet(true, false)) {
                // flush() resets the playback head to 0, so the counters restart with it.
                try {
                    t.flush() // paused by flush()
                    resetCounters()
                    t.play()
                } catch (e: Exception) {
                    Log.w(TAG, "flush failed: ${e.message}")
                }
                currentSegment = null
            }
            if (item == null) continue
            queuedFramesInQueue.addAndGet(-(item.bytes.size / 2L))
            if (item.generation != flushGeneration) continue // queued before the flush
            if (item.segmentId != currentSegment) {
                currentSegment = item.segmentId
                synchronized(segmentLock) { segmentStarts.addLast(writtenFrames.get() to item.segmentId) }
            }
            var offset = 0
            while (running && offset < item.bytes.size) {
                // Blocking write: returns once the data fits into the AudioTrack buffer, or early
                // (short count) when flush()/stop() paused the track.
                val n = t.write(item.bytes, offset, item.bytes.size - offset)
                if (n > 0) {
                    offset += n
                    writtenFrames.addAndGet(n / 2L)
                }
                if (item.generation != flushGeneration) break // flushed: the rest is dropped
                if (n <= 0) {
                    Log.w(TAG, "AudioTrack.write returned $n")
                    break
                }
            }
        }
    }

    /** Playback head in frames, unwrapped (AudioTrack reports an unsigned 32-bit counter). */
    private fun playedFrames(t: AudioTrack): Long = synchronized(headLock) {
        val raw = t.playbackHeadPosition.toLong() and 0xFFFFFFFFL
        if (raw < lastHead) headWraps++
        lastHead = raw
        minOf(raw + (headWraps shl 32), writtenFrames.get())
    }

    /** Times the AudioTrack buffer ran empty (also at every natural pause in the audio). */
    private fun underrunCount(t: AudioTrack): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) t.underrunCount else 0

    private fun scheduleStatus() {
        mainHandler.postDelayed(object : Runnable {
            override fun run() {
                val t = track ?: return
                if (!running) return
                if (flushRequested.get()) {
                    // Counters still describe the audio being dropped; report after the flush.
                    mainHandler.postDelayed(this, STATUS_INTERVAL_MS)
                    return
                }
                val played = playedFrames(t)
                val written = writtenFrames.get()
                var segmentId: String? = null
                synchronized(segmentLock) {
                    while (segmentStarts.size > 1 && segmentStarts.elementAt(1).first <= played) {
                        segmentStarts.removeFirst()
                    }
                    segmentId = segmentStarts.firstOrNull()?.second
                }
                val queued = maxOf(0L, written - played) + maxOf(0L, queuedFramesInQueue.get())
                events?.success(
                    mapOf(
                        "type" to "status",
                        "playedFrames" to played,
                        "writtenFrames" to written,
                        "queuedFrames" to queued,
                        "speed" to speed.toDouble(),
                        "segmentId" to segmentId,
                        "idle" to (queued <= 0L),
                        "underruns" to underrunCount(t),
                    )
                )
                mainHandler.postDelayed(this, STATUS_INTERVAL_MS)
            }
        }, STATUS_INTERVAL_MS)
    }

    private fun setSpeed(value: Float) {
        speed = value.coerceIn(0.5f, 2.0f)
        track?.let { applySpeed(it) }
    }

    private fun applySpeed(t: AudioTrack) {
        try {
            // Time-stretch with constant pitch (Sonic-based in the Android framework).
            t.playbackParams = PlaybackParams().setSpeed(speed).setPitch(1.0f)
        } catch (e: Exception) {
            Log.w(TAG, "setPlaybackParams failed: ${e.message}")
        }
    }

    /**
     * Drops all audio not yet played; audio written after this call is kept. The track is paused
     * here (which also unblocks a write in progress) *before* the request is raised, and the
     * writer thread flushes and resumes it: resuming always comes last.
     */
    private fun flush() {
        flushGeneration++
        drainQueue()
        val t = track ?: return
        try {
            t.pause()
        } catch (e: Exception) {
            Log.w(TAG, "pause for flush failed: ${e.message}")
        }
        flushRequested.set(true)
    }

    private fun stop() {
        running = false
        try {
            track?.pause() // unblocks a write in progress
        } catch (_: Exception) {
        }
        writerThread?.interrupt()
        writerThread?.join(200)
        writerThread = null
        drainQueue()
        flushRequested.set(false)
        track?.let {
            try {
                it.flush()
                it.release()
            } catch (_: Exception) {
            }
        }
        track = null
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
        events = sink
    }

    override fun onCancel(arguments: Any?) {
        events = null
    }

    fun dispose() {
        stop()
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
    }

    companion object {
        private const val TAG = "PcmStreamPlayer"
        private const val STATUS_INTERVAL_MS = 50L
    }
}
