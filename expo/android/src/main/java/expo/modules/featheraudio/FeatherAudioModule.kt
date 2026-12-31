// featheraudio for Expo (Android): the JavaScript API (`FeatherAudio`), the C engine (through
// JNI, libfeatheraudio_jni.so) and its output through AudioTrack.
//
// The engine runs with manual output: a thread renders blocks with fa_audio_render and
// writes them to the AudioTrack. Audio focus is left to the app, so it can share the output
// with other audio modules.
//
// The output is not always on. The render thread moves the AudioTrack between these states:
//
// - playing: blocks are rendered and written.
// - away (the app is in the background): the sound fades out (0.1 s), then the track and the
//   thread stop; back in the foreground it fades in (0.25 s).
// - silenced (the phone's ringer is on silent or vibrate, and the audio session is one that
//   follows it, as on iOS): the same fades, but the engine goes on unheard, a few wakeups a
//   second, so music and sounds are where they should be when the ringer comes back.
// - idle (nothing has sounded for a while): the track stops until the next sound, so a quiet
//   game spends no battery on silence.
//
// The fades use the master volume; setMasterVolume while away or silenced is applied on return.
package expo.modules.featheraudio

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.SystemClock
import expo.modules.kotlin.exception.CodedException
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition
import expo.modules.kotlin.records.Field
import expo.modules.kotlin.records.Record
import java.io.File

class PlayOptions : Record {
  @Field val volume: Double = 1.0
  @Field val pan: Double = 0.0
  @Field val speed: Double = 1.0
  @Field val loop: Boolean = false
  @Field val paused: Boolean = false
  @Field val bus: Int = 0
  @Field val protect: Boolean = false
  @Field val delay: Double = 0.0
  @Field val position: List<Double>? = null
  @Field val velocity: List<Double>? = null
  @Field val minDistance: Double = 1.0
  @Field val maxDistance: Double = 1000.0
  @Field val attenuation: Int = 1
  @Field val rolloff: Double = 1.0
  @Field val doppler: Double = 1.0
}

class InitOptions : Record {
  /** "ambient" and "soloAmbient" follow the ringer (silent, vibrate); "playback" and "none" do not */
  @Field val audioSession: String = "ambient"
  @Field val pauseInBackground: Boolean = true
  /** stop the output after this many seconds without a sound; 0: never */
  @Field val idleSeconds: Double = 10.0
  /** size of the output buffer; 0: as small as the device allows (about 20 ms or more) */
  @Field val bufferMs: Int = 0
}

class FeatherAudioException(message: String) : CodedException(message)

/** A handle or effect target (up to 0x8000000F for buses) as the C side's uint32. */
private fun u(x: Double): Int = x.toLong().toInt()

private fun f3(l: List<Double>?, d: FloatArray): FloatArray =
  if (l != null && l.size >= 3) floatArrayOf(l[0].toFloat(), l[1].toFloat(), l[2].toFloat()) else d

class FeatherAudioModule : Module() {
  override fun definition() = ModuleDefinition {
    Name("FeatherAudio")

    Function("init") { o: InitOptions? -> Engine.start(o ?: InitOptions(), appContext.reactContext?.applicationContext) }
    Function("setAudioSession") { category: String? -> Engine.setSession(category) }
    Function("status") { Engine.status() }

    OnActivityEntersBackground { Engine.goAway() }
    OnActivityEntersForeground { Engine.comeBack() }
    Function("shutdown") { Engine.shutdown() }
    Function("time") { Native.time(Engine.audio) }
    Function("sampleRate") { Native.sampleRate(Engine.audio) }

    Function("load") { path: String ->
      val s = Native.sourceLoad(read(path))
      if (s == 0L) throw FeatherAudioException(Native.lastError())
      Engine.addSource(s)
    }
    Function("stream") { path: String ->
      val s = Native.sourceStream(read(path))
      if (s == 0L) throw FeatherAudioException(Native.lastError())
      Engine.addSource(s)
    }
    Function("unload") { id: Int -> Engine.removeSource(id) }
    Function("duration") { id: Int -> Native.sourceDuration(Engine.source(id)) }

    Function("play") { src: Int, o: PlayOptions -> Engine.play(src, o, Double.NaN) }
    Function("playClocked") { t: Double, src: Int, o: PlayOptions -> Engine.play(src, o, t) }
    Function("stop") { h: Double -> Native.stop(Engine.audio, u(h)) }
    Function("stopAfter") { h: Double, s: Double -> Native.stopAfter(Engine.audio, u(h), s.toFloat()) }
    Function("setVolume") { h: Double, v: Double -> Native.setVolume(Engine.audio, u(h), v.toFloat()) }
    Function("fadeVolume") { h: Double, to: Double, s: Double -> Native.fadeVolume(Engine.audio, u(h), to.toFloat(), s.toFloat()) }
    Function("setPan") { h: Double, v: Double -> Native.setPan(Engine.audio, u(h), v.toFloat()) }
    Function("setSpeed") { h: Double, v: Double -> Native.setSpeed(Engine.audio, u(h), v.toFloat()) }
    Function("setPaused") { h: Double, v: Boolean -> Native.setPaused(Engine.audio, u(h), v); if (!v) Engine.wake() }
    Function("setLooping") { h: Double, v: Boolean -> Native.setLooping(Engine.audio, u(h), v) }
    Function("setProtected") { h: Double, v: Boolean -> Native.setProtected(Engine.audio, u(h), v) }
    Function("isPlaying") { h: Double -> Native.isPlaying(Engine.audio, u(h)) }
    Function("activeVoices") { Native.activeVoices(Engine.audio) }
    Function("setMaxVoices") { n: Int -> Native.setMaxVoices(Engine.audio, maxOf(1, n)) }
    Function("stopAll") { Native.stopAll(Engine.audio) }
    Function("setMasterVolume") { v: Double -> Engine.setMaster(v.toFloat()) }
    Function("setLimiter") { on: Boolean -> Native.setLimiter(Engine.audio, on) }

    Function("createBus") { Native.createBus(Engine.audio) }
    Function("setBusVolume") { b: Int, v: Double -> Native.setBusVolume(Engine.audio, b, v.toFloat()) }
    Function("fadeBusVolume") { b: Int, to: Double, s: Double -> Native.fadeBusVolume(Engine.audio, b, to.toFloat(), s.toFloat()) }
    Function("setBusPaused") { b: Int, v: Boolean -> Native.setBusPaused(Engine.audio, b, v); if (!v) Engine.wake() }
    Function("stopBus") { b: Int -> Native.stopBus(Engine.audio, b) }

    Function("setFilter") { t: Double, slot: Int, kind: Int, cutoff: Double, q: Double ->
      Native.setFilter(Engine.audio, u(t), slot, kind, cutoff.toFloat(), q.toFloat())
    }
    Function("setEcho") { t: Double, slot: Int, delay: Double, fb: Double, damp: Double, maxDelay: Double ->
      Native.setEcho(Engine.audio, u(t), slot, delay.toFloat(), fb.toFloat(), damp.toFloat(), maxDelay.toFloat())
    }
    Function("setReverb") { t: Double, slot: Int, room: Double, damp: Double, width: Double, dry: Double ->
      Native.setReverb(Engine.audio, u(t), slot, room.toFloat(), damp.toFloat(), width.toFloat(), dry.toFloat())
    }
    Function("removeEffect") { t: Double, slot: Int -> Native.removeEffect(Engine.audio, u(t), slot) }
    Function("setEffectParam") { t: Double, slot: Int, p: Int, v: Double ->
      Native.setEffectParam(Engine.audio, u(t), slot, p, v.toFloat())
    }
    Function("fadeEffectParam") { t: Double, slot: Int, p: Int, v: Double, s: Double ->
      Native.fadeEffectParam(Engine.audio, u(t), slot, p, v.toFloat(), s.toFloat())
    }

    Function("setListener") { p: List<Double>, f: List<Double>, up: List<Double> ->
      Native.setListener(Engine.audio, f3(p, floatArrayOf(0f, 0f, 0f)), f3(f, floatArrayOf(0f, 0f, -1f)), f3(up, floatArrayOf(0f, 1f, 0f)))
    }
    Function("setListenerVelocity") { v: List<Double> -> Native.setListenerVelocity(Engine.audio, f3(v, floatArrayOf(0f, 0f, 0f))) }
    Function("setSpeedOfSound") { s: Double -> Native.setSpeedOfSound(Engine.audio, s.toFloat()) }
    Function("setPosition") { h: Double, x: Double, y: Double, z: Double -> Native.setPosition(Engine.audio, u(h), x.toFloat(), y.toFloat(), z.toFloat()) }
    Function("setVelocity") { h: Double, x: Double, y: Double, z: Double -> Native.setVelocity(Engine.audio, u(h), x.toFloat(), y.toFloat(), z.toFloat()) }
  }

  private fun read(path: String): ByteArray =
    try { File(path.removePrefix("file://")).readBytes() } catch (e: Exception) { throw FeatherAudioException("cannot read $path") }
}

internal object Engine {
  @Volatile var audio = 0L
    private set
  private val sources = HashMap<Int, Long>()
  private var nextSource = 1
  private val main = android.os.Handler(android.os.Looper.getMainLooper())

  // ---- what the app and the phone want (guarded by this) ----
  private var context: Context? = null
  private var ringer: BroadcastReceiver? = null
  private var session = "ambient"
  private var pauseInBackground = true
  private var master = 1f
  private var away = false
  private var silenced = false
  /** away or silenced: the master volume is held at 0 */
  private var held = false
  /** changes whenever held does, so a stop scheduled earlier can tell it is stale */
  private var heldToken = 0

  // ---- what the render thread does (guarded by out) ----
  private val out = Object()
  private var track: AudioTrack? = null
  private var thread: Thread? = null
  private var running = false
  /** away, faded out: the engine stands still */
  private var stopped = false
  /** silenced, faded out: the engine goes on unheard */
  private var hushed = false
  /** changes when a sound may have started, so the thread does not go idle just then */
  private var wakes = 0
  /** for status() */
  @Volatile private var state = "off"

  private const val FADE_OUT = 0.1f
  private const val FADE_IN = 0.25f
  private const val FRAMES = 256

  @Synchronized fun start(o: InitOptions, ctx: Context?): Boolean {
    if (audio != 0L) return true
    pauseInBackground = o.pauseInBackground
    session = o.audioSession
    context = ctx
    val rate = AudioTrack.getNativeOutputSampleRate(AudioManager.STREAM_MUSIC).takeIf { it > 0 } ?: 48000
    val minBytes = AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_FLOAT)
    // small buffer for low latency, but never below what the device needs
    val bytes = maxOf(minBytes, FRAMES * 8 * 4, rate / 1000 * o.bufferMs.coerceIn(0, 500) * 8)
    val t = AudioTrack.Builder()
      .setAudioAttributes(AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_GAME)
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
        .build())
      .setAudioFormat(AudioFormat.Builder()
        .setSampleRate(rate)
        .setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
        .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
        .build())
      .setBufferSizeInBytes(bytes)
      .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
      .setTransferMode(AudioTrack.MODE_STREAM)
      .build()
    val a = Native.create(rate)
    if (a == 0L) { t.release(); return false }
    audio = a
    master = 1f
    away = false
    silenced = ringerOff()
    held = silenced
    if (held) Native.setMasterVolume(a, 0f)
    val idleFrames = if (o.idleSeconds > 0) (o.idleSeconds * rate).toLong() else Long.MAX_VALUE
    synchronized(out) {
      track = t
      running = true
      stopped = false
      hushed = silenced
      thread = Thread({ run(a, t, rate, idleFrames) }, "featheraudio").apply { start() }
    }
    watchRinger()
    return true
  }

  private enum class Next { PLAY, STOP, HUSH, IDLE, QUIT }

  /** The render thread. Only it starts and pauses the track, so it is never left waiting in a
   *  write to a paused one. */
  private fun run(a: Long, t: AudioTrack, rate: Int, idleAfter: Long) {
    android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO)
    val buf = FloatArray(FRAMES * 2)
    var on = false
    var quiet = 0L
    var idle = false
    var clock = SystemClock.elapsedRealtime()
    var seen = 0
    while (true) {
      val next = synchronized(out) {
        if (wakes != seen) { seen = wakes; idle = false; quiet = 0 }
        when {
          !running -> Next.QUIT
          stopped -> Next.STOP
          hushed -> Next.HUSH
          idle -> Next.IDLE
          else -> Next.PLAY
        }
      }
      if (next == Next.QUIT) break
      if (on != (next == Next.PLAY)) {
        on = !on
        try { if (on) t.play() else t.pause() } catch (_: Exception) {}
      }
      when (next) {
        Next.PLAY -> {
          state = "playing"
          Native.render(a, buf, FRAMES)
          if (t.write(buf, 0, FRAMES * 2, AudioTrack.WRITE_BLOCKING) < 0) {
            // the output is gone for the moment (the device was unplugged, the audio service
            // restarted): do not spin
            synchronized(out) { if (running) out.wait(20) }
          }
          quiet = if (Native.isIdle(a)) quiet + FRAMES else 0
          idle = quiet >= idleAfter
        }
        Next.STOP -> {
          state = "away"
          synchronized(out) { while (running && stopped) out.wait() }
        }
        Next.HUSH -> {
          state = "silenced"
          if (clock == 0L) clock = SystemClock.elapsedRealtime()
          synchronized(out) { if (running && hushed && !stopped) out.wait(if (Native.isIdle(a)) 1000 else 100) }
          // as much as has passed, so everything ends when it would have
          val now = SystemClock.elapsedRealtime()
          var left = minOf(now - clock, 1000L) * rate / 1000
          clock = now
          while (left > 0) { Native.render(a, buf, FRAMES); left -= FRAMES }
          quiet = 0
        }
        Next.IDLE -> {
          state = "idle"
          synchronized(out) { if (running && !stopped && !hushed && wakes == seen) out.wait(500) }
          // takes the commands sent meanwhile (they must not pile up), and notices a sound
          Native.render(a, buf, 0)
          if (!Native.isIdle(a)) { idle = false; quiet = 0 }
        }
        Next.QUIT -> {}
      }
      if (next != Next.HUSH) clock = 0L
    }
    state = "off"
  }

  /** A sound may have started: the output comes back at once if it was idle. */
  fun wake() {
    synchronized(out) { wakes++; out.notifyAll() }
  }

  // ---- the ringer ----

  private fun ringerOff(): Boolean {
    if (session != "ambient" && session != "soloAmbient") return false
    val m = context?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return false
    return m.ringerMode != AudioManager.RINGER_MODE_NORMAL
  }

  private fun watchRinger() {
    val c = context ?: return
    if (ringer != null) return
    val r = object : BroadcastReceiver() {
      override fun onReceive(context: Context, intent: Intent) { checkRinger() }
    }
    try {
      c.registerReceiver(r, IntentFilter(AudioManager.RINGER_MODE_CHANGED_ACTION))
      ringer = r
    } catch (_: Exception) {
      // still checked whenever the app comes back to the foreground
    }
  }

  @Synchronized private fun checkRinger() {
    if (audio == 0L) return
    silenced = ringerOff()
    apply()
  }

  /** The iOS category names; here they only say whether the ringer is followed. */
  @Synchronized fun setSession(category: String?): Boolean {
    if (category != null) session = category
    checkRinger()
    return true
  }

  // ---- fading out and back in ----

  @Synchronized fun setMaster(v: Float) {
    master = v
    if (!held) Native.setMasterVolume(audio, v)
  }

  @Synchronized fun goAway() {
    if (audio == 0L || !pauseInBackground || away) return
    away = true
    apply()
  }

  @Synchronized fun comeBack() {
    if (audio == 0L) return
    away = false
    silenced = ringerOff()
    apply()
  }

  /** Brings the output in line with away and silenced. */
  private fun apply() {
    val hold = away || silenced
    if (hold == held) {
      // already faded out (or in): only which way it is held may have changed
      if (hold && synchronized(out) { stopped || hushed }) settle()
      return
    }
    held = hold
    val token = ++heldToken
    if (hold) {
      Native.fadeMasterVolume(audio, 0f, FADE_OUT)
      main.postDelayed({
        synchronized(this) { if (audio != 0L && held && heldToken == token) settle() }
      }, ((FADE_OUT + 0.05f) * 1000).toLong())
    } else {
      settle()
      Native.fadeMasterVolume(audio, master, FADE_IN)
    }
  }

  private fun settle() {
    synchronized(out) {
      stopped = held && away
      hushed = held && !away
      wakes++
      out.notifyAll()
    }
  }

  /** Fades to silence (if playing), then stops the output. */
  @Synchronized fun shutdown() {
    if (audio == 0L) return
    if (!held && state == "playing") {
      Native.fadeMasterVolume(audio, 0f, 0.03f)
      Thread.sleep(50)
    }
    heldToken++
    ringer?.let { try { context?.unregisterReceiver(it) } catch (_: Exception) {} }
    ringer = null
    val th = synchronized(out) { running = false; out.notifyAll(); thread }
    th?.join(1000)
    synchronized(out) {
      thread = null
      track?.let { try { it.stop() } catch (_: Exception) {}; it.release() }
      track = null
    }
    sources.values.forEach { Native.sourceDestroy(it) }
    sources.clear()
    Native.destroy(audio)
    audio = 0L
  }

  /** For a diagnostics screen. */
  @Synchronized fun status(): Map<String, Any?> = synchronized(out) {
    val t = track
    mapOf(
      "output" to state,
      "silenced" to silenced,
      "voices" to (if (audio != 0L) Native.activeVoices(audio) else 0),
      "failures" to (if (audio != 0L) Native.failures(audio) else 0),
      "sampleRate" to (t?.sampleRate ?: 0),
      "bufferFrames" to (t?.bufferSizeInFrames ?: 0),
      "underruns" to (t?.underrunCount ?: 0)
    )
  }

  @Synchronized fun addSource(s: Long): Int {
    val id = nextSource++
    sources[id] = s
    return id
  }

  @Synchronized fun source(id: Int): Long = sources[id] ?: 0L

  @Synchronized fun removeSource(id: Int) {
    sources.remove(id)?.let { Native.sourceDestroy(it) }
  }

  fun play(src: Int, o: PlayOptions, clocked: Double): Int {
    val s = source(src)
    if (audio == 0L || s == 0L) return 0
    val pos = o.position
    val spatial = if (pos != null && pos.size >= 3) {
      floatArrayOf(
        pos[0].toFloat(), pos[1].toFloat(), pos[2].toFloat(),
        *f3(o.velocity, floatArrayOf(0f, 0f, 0f)),
        o.minDistance.toFloat(), o.maxDistance.toFloat(), o.rolloff.toFloat(), o.doppler.toFloat()
      )
    } else null
    val h = Native.play(
      audio, s, clocked, o.volume.toFloat(), o.pan.toFloat(), o.speed.toFloat(),
      o.loop, o.paused, o.protect, o.bus, o.delay.toFloat(), spatial, o.attenuation
    )
    if (!o.paused) wake()
    return h
  }
}

/** The C API through JNI (android/src/main/cpp/featheraudio_jni.c). */
internal object Native {
  init { System.loadLibrary("featheraudio_jni") }

  @JvmStatic external fun create(rate: Int): Long
  @JvmStatic external fun destroy(a: Long)
  @JvmStatic external fun render(a: Long, out: FloatArray, frames: Int)
  @JvmStatic external fun isIdle(a: Long): Boolean
  @JvmStatic external fun failures(a: Long): Int
  @JvmStatic external fun time(a: Long): Double
  @JvmStatic external fun sampleRate(a: Long): Int
  @JvmStatic external fun lastError(): String

  @JvmStatic external fun sourceLoad(data: ByteArray): Long
  @JvmStatic external fun sourceStream(data: ByteArray): Long
  @JvmStatic external fun sourceDuration(s: Long): Double
  @JvmStatic external fun sourceDestroy(s: Long)

  /** clocked: NaN for a normal play. spatial: null, or x y z vx vy vz min max rolloff doppler */
  @JvmStatic external fun play(
    a: Long, s: Long, clocked: Double, volume: Float, pan: Float, speed: Float,
    loop: Boolean, paused: Boolean, protect: Boolean, bus: Int, delay: Float,
    spatial: FloatArray?, attenuation: Int
  ): Int

  @JvmStatic external fun stop(a: Long, h: Int)
  @JvmStatic external fun stopAfter(a: Long, h: Int, s: Float)
  @JvmStatic external fun setVolume(a: Long, h: Int, v: Float)
  @JvmStatic external fun fadeVolume(a: Long, h: Int, to: Float, s: Float)
  @JvmStatic external fun setPan(a: Long, h: Int, v: Float)
  @JvmStatic external fun setSpeed(a: Long, h: Int, v: Float)
  @JvmStatic external fun setPaused(a: Long, h: Int, v: Boolean)
  @JvmStatic external fun setLooping(a: Long, h: Int, v: Boolean)
  @JvmStatic external fun setProtected(a: Long, h: Int, v: Boolean)
  @JvmStatic external fun isPlaying(a: Long, h: Int): Boolean
  @JvmStatic external fun activeVoices(a: Long): Int
  @JvmStatic external fun setMaxVoices(a: Long, n: Int)
  @JvmStatic external fun stopAll(a: Long)
  @JvmStatic external fun setMasterVolume(a: Long, v: Float)
  @JvmStatic external fun fadeMasterVolume(a: Long, to: Float, s: Float)
  @JvmStatic external fun setLimiter(a: Long, on: Boolean)

  @JvmStatic external fun createBus(a: Long): Int
  @JvmStatic external fun setBusVolume(a: Long, b: Int, v: Float)
  @JvmStatic external fun fadeBusVolume(a: Long, b: Int, to: Float, s: Float)
  @JvmStatic external fun setBusPaused(a: Long, b: Int, v: Boolean)
  @JvmStatic external fun stopBus(a: Long, b: Int)

  @JvmStatic external fun setFilter(a: Long, t: Int, slot: Int, kind: Int, cutoff: Float, q: Float)
  @JvmStatic external fun setEcho(a: Long, t: Int, slot: Int, delay: Float, fb: Float, damp: Float, maxDelay: Float)
  @JvmStatic external fun setReverb(a: Long, t: Int, slot: Int, room: Float, damp: Float, width: Float, dry: Float)
  @JvmStatic external fun removeEffect(a: Long, t: Int, slot: Int)
  @JvmStatic external fun setEffectParam(a: Long, t: Int, slot: Int, p: Int, v: Float)
  @JvmStatic external fun fadeEffectParam(a: Long, t: Int, slot: Int, p: Int, v: Float, s: Float)

  @JvmStatic external fun setListener(a: Long, p: FloatArray, f: FloatArray, u: FloatArray)
  @JvmStatic external fun setListenerVelocity(a: Long, v: FloatArray)
  @JvmStatic external fun setSpeedOfSound(a: Long, s: Float)
  @JvmStatic external fun setPosition(a: Long, h: Int, x: Float, y: Float, z: Float)
  @JvmStatic external fun setVelocity(a: Long, h: Int, x: Float, y: Float, z: Float)
}
