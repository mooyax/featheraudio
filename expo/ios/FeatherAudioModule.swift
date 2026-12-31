// featheraudio for Expo (iOS): the JavaScript API (`FeatherAudio`), the C engine
// (featheraudio.h, in FeatherAudio.xcframework) and its output through AVAudioEngine.
//
// The engine runs with manual output: an AVAudioSourceNode asks it for every block of sound
// on the audio thread (fa_audio_render never locks against the game side and never
// allocates, except while streaming OGG / MP3).
//
// The audio session: init sets its category (ambient by default: mixes with other apps'
// sound and follows the silent switch) and sets it again when the app comes back and after
// an interruption, since other modules (ads, video) may change it. "none" leaves it alone.
//
// Going to the background: the sound fades out (0.1 s) before the output pauses, and fades
// back in (0.25 s) when the app is active again; a sound cut off mid-wave is heard as a pop.
// The fade uses the master volume; setMasterVolume while away is applied on return.
//
// When nothing has sounded for a while the output pauses too, until the next sound, so a
// quiet game spends no battery on silence.
import AVFoundation
import ExpoModulesCore
import UIKit

struct FAInitOptions: Record {
  /// "ambient" | "soloAmbient" | "playback" | "none"
  @Field var audioSession: String = "ambient"
  /// fade out and pause when the app goes to the background
  @Field var pauseInBackground: Bool = true
  /// stop the output after this many seconds without a sound; 0: never
  @Field var idleSeconds: Double = 10
}

struct FAPlayOptions: Record {
  @Field var volume: Double = 1
  @Field var pan: Double = 0
  @Field var speed: Double = 1
  @Field var loop: Bool = false
  @Field var paused: Bool = false
  @Field var bus: Int = 0
  @Field var protect: Bool = false
  @Field var delay: Double = 0
  @Field var position: [Double]? = nil
  @Field var velocity: [Double]? = nil
  @Field var minDistance: Double = 1
  @Field var maxDistance: Double = 1000
  @Field var attenuation: Int = 1
  @Field var rolloff: Double = 1
  @Field var doppler: Double = 1
}

private func v3(_ a: [Double]?) -> (Float, Float, Float) {
  guard let a = a, a.count >= 3 else { return (0, 0, 0) }
  return (Float(a[0]), Float(a[1]), Float(a[2]))
}

final class FAEngine {
  static let shared = FAEngine()

  private(set) var audio: OpaquePointer?
  private var engine: AVAudioEngine?
  private var node: AVAudioSourceNode?
  private var sources: [Int: OpaquePointer] = [:]
  private var nextSource = 1
  private let lock = NSLock()
  /// interleaved scratch for the render callback (never resized while running)
  private var scratch = [Float](repeating: 0, count: 8192 * 2)

  private var category = "ambient"
  private var pauseInBackground = true
  /// the master volume the app asked for (the fades go back to it)
  private var master: Float = 1
  /// in the background, or interrupted: the master volume is held at 0
  private var away = false
  /// changes on every away / back, so a pause scheduled earlier can tell it is stale
  private var awayToken = 0

  // the output pauses when nothing sounds (main queue only)
  private var idleSeconds = 10.0
  private var idleTimer: Timer?
  private var quietSince: Date?
  private var idlePaused = false

  static let fadeOutSeconds: Float = 0.1
  static let fadeInSeconds: Float = 0.25

  private init() {
    let c = NotificationCenter.default
    c.addObserver(self, selector: #selector(restart), name: .AVAudioEngineConfigurationChange, object: nil)
    c.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
    c.addObserver(self, selector: #selector(resignActive), name: UIApplication.willResignActiveNotification, object: nil)
    c.addObserver(self, selector: #selector(enterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    c.addObserver(self, selector: #selector(becomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  /// Sets the audio session's category (and activates it). Returns false if iOS refused.
  @discardableResult
  func applySession(_ name: String? = nil) -> Bool {
    if let n = name { category = n }
    let cat: AVAudioSession.Category
    switch category {
    case "none": return true
    case "soloAmbient": cat = .soloAmbient
    case "playback": cat = .playback
    default: cat = .ambient
    }
    let s = AVAudioSession.sharedInstance()
    do {
      if s.category != cat { try s.setCategory(cat, mode: .default) }
      try s.setActive(true)
      return true
    } catch {
      return false
    }
  }

  func start(_ o: FAInitOptions) -> Bool {
    if audio != nil { return true }
    category = o.audioSession
    pauseInBackground = o.pauseInBackground
    idleSeconds = o.idleSeconds
    applySession()
    let e = AVAudioEngine()
    let outFormat = e.outputNode.outputFormat(forBus: 0)
    let rate = outFormat.sampleRate > 0 ? outFormat.sampleRate : 48000
    guard let a = fa_audio_create_manual(UInt32(rate)) else { return false }
    let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    let n = AVAudioSourceNode(format: fmt) { [unowned self] _, _, frames, abl -> OSStatus in
      self.render(frames: Int(frames), abl: abl)
      return noErr
    }
    e.attach(n)
    e.connect(n, to: e.mainMixerNode, format: fmt)
    audio = a
    engine = e
    node = n
    e.prepare()
    if idleSeconds > 0 { DispatchQueue.main.async { self.watchIdle() } }
    do { try e.start() } catch { return false }
    return true
  }

  // ---- pausing when nothing sounds ----

  private func watchIdle() {
    idleTimer?.invalidate()
    guard audio != nil else { return }
    quietSince = nil
    let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.idleTick() }
    t.tolerance = 0.3
    RunLoop.main.add(t, forMode: .common)
    idleTimer = t
  }

  private func idleTick() {
    // shutdown (on the JavaScript thread) must not free the engine under this
    idleLock.lock(); defer { idleLock.unlock() }
    guard let a = audio, let e = engine, !away else { quietSince = nil; return }
    if idlePaused {
      // takes the commands sent meanwhile (they must not pile up), and notices a sound. Only
      // this queue starts the output, so nothing else renders now.
      fa_audio_render(a, &idleBuffer, 0)
      if fa_is_idle(a) == 0 { startOutput() }
      return
    }
    if !e.isRunning {
      // stopped by something else (an ad or a video player closed the audio session)
      if UIApplication.shared.applicationState == .active { startOutput() }
      return
    }
    guard fa_is_idle(a) != 0 else { quietSince = nil; return }
    guard let since = quietSince else { quietSince = Date(); return }
    if Date().timeIntervalSince(since) >= idleSeconds {
      e.pause()
      idlePaused = true
      quietSince = nil
    }
  }

  private var idleBuffer: [Float] = [0, 0]
  private let idleLock = NSLock()

  /// Starts the output if it is not running.
  private func startOutput() {
    idlePaused = false
    quietSince = nil
    if let e = engine, !e.isRunning {
      e.prepare()
      try? e.start()
    }
  }

  /// Starts the output again if something else stopped it.
  func revive() {
    DispatchQueue.main.async {
      if self.audio != nil, !self.away, !self.idlePaused { self.startOutput() }
    }
  }

  /// A sound may have started: the output comes back if it was paused for silence.
  func wake() {
    if idleSeconds <= 0 { return }
    DispatchQueue.main.async {
      self.quietSince = nil
      if self.idlePaused, !self.away { self.startOutput() }
    }
  }

  /// For a diagnostics screen.
  func status() -> [String: Any] {
    let running = engine?.isRunning ?? false
    return [
      "output": audio == nil ? "off" : away ? "away" : running ? "playing" : idlePaused ? "idle" : "stopped",
      "voices": Int(fa_active_voices(audio)),
      "failures": Int(fa_failures(audio)),
      "sampleRate": Int(fa_audio_sample_rate(audio)),
      "bufferFrames": Int(AVAudioSession.sharedInstance().ioBufferDuration * AVAudioSession.sharedInstance().sampleRate),
    ]
  }

  private func render(frames: Int, abl: UnsafeMutablePointer<AudioBufferList>) {
    let list = UnsafeMutableAudioBufferListPointer(abl)
    guard list.count >= 1, let l = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
    let r = list.count > 1 ? list[1].mData?.assumingMemoryBound(to: Float.self) ?? l : l
    var done = 0
    scratch.withUnsafeMutableBufferPointer { buf in
      let cap = buf.count / 2
      while done < frames {
        let n = min(cap, frames - done)
        fa_audio_render(audio, buf.baseAddress, UInt32(n))
        for i in 0..<n {
          l[done + i] = buf[i * 2]
          r[done + i] = buf[i * 2 + 1]
        }
        done += n
      }
    }
  }

  func setMaster(_ v: Float) {
    master = v
    if !away { fa_set_master_volume(audio, v) }
  }

  /// Fades to silence (if running), then stops the output.
  func shutdown() {
    if let a = audio, let e = engine, e.isRunning, !away {
      fa_fade_master_volume(a, 0, 0.03)
      Thread.sleep(forTimeInterval: 0.05)
    }
    away = false
    master = 1
    idlePaused = false
    let timer = idleTimer
    idleTimer = nil
    DispatchQueue.main.async { timer?.invalidate() }
    engine?.stop()
    engine = nil
    node = nil
    lock.lock()
    for (_, s) in sources { fa_source_destroy(s) }
    sources.removeAll()
    lock.unlock()
    idleLock.lock()
    let a = audio
    audio = nil
    idleLock.unlock()
    if let a = a { fa_audio_destroy(a) }
  }

  @objc private func restart() {
    DispatchQueue.main.async {
      if let e = self.engine, !e.isRunning, !self.away, !self.idlePaused {
        e.prepare()
        try? e.start()
      }
    }
  }

  private func goAway(fade: Bool) {
    guard let a = audio else { return }
    if !away {
      away = true
      awayToken += 1
      fa_fade_master_volume(a, 0, fade ? FAEngine.fadeOutSeconds : 0)
    }
  }

  private func comeBack() {
    guard let a = audio else { return }
    applySession()
    startOutput()
    if away {
      away = false
      awayToken += 1
      fa_fade_master_volume(a, master, FAEngine.fadeInSeconds)
    }
  }

  @objc private func resignActive() {
    DispatchQueue.main.async {
      if self.pauseInBackground { self.goAway(fade: true) }
    }
  }

  @objc private func enterBackground() {
    DispatchQueue.main.async {
      guard self.pauseInBackground, self.away else { return }
      let token = self.awayToken
      // pause once the fade is done (unless the app came back meanwhile)
      DispatchQueue.main.asyncAfter(deadline: .now() + Double(FAEngine.fadeOutSeconds) + 0.05) {
        if self.away, self.awayToken == token { self.engine?.pause() }
      }
    }
  }

  @objc private func becomeActive() {
    DispatchQueue.main.async { self.comeBack() }
  }

  @objc private func interrupted(_ n: Notification) {
    guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
    DispatchQueue.main.async {
      if type == .began {
        // iOS has already stopped the output: start silent when it comes back
        self.goAway(fade: false)
      } else if UIApplication.shared.applicationState == .active {
        self.comeBack()
      }
    }
  }

  // ---- sources ----

  func addSource(_ s: OpaquePointer) -> Int {
    lock.lock(); defer { lock.unlock() }
    let id = nextSource
    nextSource += 1
    sources[id] = s
    return id
  }

  func source(_ id: Int) -> OpaquePointer? {
    lock.lock(); defer { lock.unlock() }
    return sources[id]
  }

  func removeSource(_ id: Int) {
    lock.lock()
    let s = sources.removeValue(forKey: id)
    lock.unlock()
    if let s = s { fa_source_destroy(s) }
  }

  func play(_ src: Int, _ o: FAPlayOptions, clocked: Double?) -> Int {
    guard let a = audio, let s = source(src) else { return 0 }
    var opts = fa_play_options_default()
    opts.volume = Float(o.volume)
    opts.pan = Float(o.pan)
    opts.speed = Float(o.speed)
    opts.looping = o.loop ? 1 : 0
    opts.paused = o.paused ? 1 : 0
    opts.protect = o.protect ? 1 : 0
    opts.bus = UInt32(max(0, o.bus))
    opts.delay = Float(o.delay)
    let play = { (p: UnsafePointer<FaPlayOptions>) -> UInt32 in
      if let t = clocked { return fa_play_clocked(a, t, s, p) }
      return fa_play(a, s, p)
    }
    defer { if !o.paused { wake() } }
    if let pos = o.position {
      let (x, y, z) = v3(pos)
      var sp = fa_spatial_default(x, y, z)
      let (vx, vy, vz) = v3(o.velocity)
      sp.velocity = (vx, vy, vz)
      sp.min_distance = Float(o.minDistance)
      sp.max_distance = Float(o.maxDistance)
      sp.attenuation = Int32(o.attenuation)
      sp.rolloff = Float(o.rolloff)
      sp.doppler = Float(o.doppler)
      return withUnsafePointer(to: &sp) { spp in
        opts.spatial = spp
        return Int(withUnsafePointer(to: &opts) { play($0) })
      }
    }
    return Int(withUnsafePointer(to: &opts) { play($0) })
  }
}

private func readFile(_ path: String) throws -> Data {
  guard let d = FileManager.default.contents(atPath: path) else {
    throw Exception(name: "FeatherAudioError", description: "cannot read \(path)")
  }
  return d
}

private func lastError() -> String {
  String(cString: fa_last_error())
}

public class FeatherAudioModule: Module {
  public func definition() -> ModuleDefinition {
    Name("FeatherAudio")

    let E = FAEngine.shared
    let h = { (x: Double) in UInt32(truncatingIfNeeded: Int64(x)) }

    Function("init") { (o: FAInitOptions?) -> Bool in E.start(o ?? FAInitOptions()) }
    Function("setAudioSession") { (category: String?) -> Bool in
      let ok = E.applySession(category)
      E.revive()
      return ok
    }
    Function("status") { () -> [String: Any] in E.status() }
    Function("shutdown") { E.shutdown() }
    Function("time") { () -> Double in fa_time(E.audio) }
    Function("sampleRate") { () -> Int in Int(fa_audio_sample_rate(E.audio)) }

    Function("load") { (path: String) throws -> Int in
      let d = try readFile(path)
      let s = d.withUnsafeBytes { fa_source_load($0.baseAddress, d.count) }
      guard let s = s else { throw Exception(name: "FeatherAudioError", description: lastError()) }
      return E.addSource(s)
    }
    Function("stream") { (path: String) throws -> Int in
      let d = try readFile(path)
      let s = d.withUnsafeBytes { fa_source_stream($0.baseAddress, d.count) }
      guard let s = s else { throw Exception(name: "FeatherAudioError", description: lastError()) }
      return E.addSource(s)
    }
    Function("unload") { (id: Int) in E.removeSource(id) }
    Function("duration") { (id: Int) -> Double in fa_source_duration(E.source(id)) }

    Function("play") { (src: Int, o: FAPlayOptions) -> Int in E.play(src, o, clocked: nil) }
    Function("playClocked") { (t: Double, src: Int, o: FAPlayOptions) -> Int in E.play(src, o, clocked: t) }
    Function("stop") { (x: Double) in fa_stop(E.audio, h(x)) }
    Function("stopAfter") { (x: Double, s: Double) in fa_stop_after(E.audio, h(x), Float(s)) }
    Function("setVolume") { (x: Double, v: Double) in fa_set_volume(E.audio, h(x), Float(v)) }
    Function("fadeVolume") { (x: Double, to: Double, s: Double) in fa_fade_volume(E.audio, h(x), Float(to), Float(s)) }
    Function("setPan") { (x: Double, v: Double) in fa_set_pan(E.audio, h(x), Float(v)) }
    Function("setSpeed") { (x: Double, v: Double) in fa_set_speed(E.audio, h(x), Float(v)) }
    Function("setPaused") { (x: Double, v: Bool) in fa_set_paused(E.audio, h(x), v ? 1 : 0); if !v { E.wake() } }
    Function("setLooping") { (x: Double, v: Bool) in fa_set_looping(E.audio, h(x), v ? 1 : 0) }
    Function("setProtected") { (x: Double, v: Bool) in fa_set_protected(E.audio, h(x), v ? 1 : 0) }
    Function("isPlaying") { (x: Double) -> Bool in fa_is_playing(E.audio, h(x)) != 0 }
    Function("activeVoices") { () -> Int in Int(fa_active_voices(E.audio)) }
    Function("setMaxVoices") { (n: Int) in fa_set_max_voices(E.audio, UInt32(max(1, n))) }
    Function("stopAll") { fa_stop_all(E.audio) }
    Function("setMasterVolume") { (v: Double) in E.setMaster(Float(v)) }
    Function("setLimiter") { (on: Bool) in fa_set_limiter(E.audio, on ? 1 : 0) }

    Function("createBus") { () -> Int in Int(fa_create_bus(E.audio)) }
    Function("setBusVolume") { (b: Int, v: Double) in fa_set_bus_volume(E.audio, UInt32(max(0, b)), Float(v)) }
    Function("fadeBusVolume") { (b: Int, to: Double, s: Double) in fa_fade_bus_volume(E.audio, UInt32(max(0, b)), Float(to), Float(s)) }
    Function("setBusPaused") { (b: Int, v: Bool) in fa_set_bus_paused(E.audio, UInt32(max(0, b)), v ? 1 : 0); if !v { E.wake() } }
    Function("stopBus") { (b: Int) in fa_stop_bus(E.audio, UInt32(max(0, b))) }

    Function("setFilter") { (t: Double, slot: Int, kind: Int, cutoff: Double, q: Double) in
      fa_set_filter(E.audio, h(t), UInt32(max(0, slot)), Int32(kind), Float(cutoff), Float(q))
    }
    Function("setEcho") { (t: Double, slot: Int, delay: Double, fb: Double, damp: Double, maxDelay: Double) in
      fa_set_echo(E.audio, h(t), UInt32(max(0, slot)), Float(delay), Float(fb), Float(damp), Float(maxDelay))
    }
    Function("setReverb") { (t: Double, slot: Int, room: Double, damp: Double, width: Double, dry: Double) in
      fa_set_reverb(E.audio, h(t), UInt32(max(0, slot)), Float(room), Float(damp), Float(width), Float(dry))
    }
    Function("removeEffect") { (t: Double, slot: Int) in fa_remove_effect(E.audio, h(t), UInt32(max(0, slot))) }
    Function("setEffectParam") { (t: Double, slot: Int, p: Int, v: Double) in
      fa_set_effect_param(E.audio, h(t), UInt32(max(0, slot)), UInt32(max(0, p)), Float(v))
    }
    Function("fadeEffectParam") { (t: Double, slot: Int, p: Int, v: Double, s: Double) in
      fa_fade_effect_param(E.audio, h(t), UInt32(max(0, slot)), UInt32(max(0, p)), Float(v), Float(s))
    }

    Function("setListener") { (p: [Double], f: [Double], u: [Double]) in
      var pp = [Float](p.prefix(3).map(Float.init)) + [0, 0, 0]
      var ff = [Float](f.prefix(3).map(Float.init)) + [0, 0, -1]
      var uu = [Float](u.prefix(3).map(Float.init)) + [0, 1, 0]
      fa_set_listener(E.audio, &pp, &ff, &uu)
    }
    Function("setListenerVelocity") { (v: [Double]) in
      var vv = [Float](v.prefix(3).map(Float.init)) + [0, 0, 0]
      fa_set_listener_velocity(E.audio, &vv)
    }
    Function("setSpeedOfSound") { (s: Double) in fa_set_speed_of_sound(E.audio, Float(s)) }
    Function("setPosition") { (x: Double, a: Double, b: Double, c: Double) in fa_set_position(E.audio, h(x), Float(a), Float(b), Float(c)) }
    Function("setVelocity") { (x: Double, a: Double, b: Double, c: Double) in fa_set_velocity(E.audio, h(x), Float(a), Float(b), Float(c)) }
  }
}
