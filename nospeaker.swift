// nospeaker · a90.com
//
// A MacBook's Force Touch trackpad has no speaker: the click you feel is faked by a small motor under the
// glass. This program drives that motor directly, through MultitouchSupport (a private macOS framework), and
// uses it to talk, sing, play a beat, and turn into an instrument under your finger.
//
//   nospeaker                      the show: about a minute and a half, in the terminal
//   nospeaker "any words"          say something
//   nospeaker --sweep              a rising tone from 100 Hz to 4 kHz
//   nospeaker --midi song.mid      play a MIDI file like Steam Controller Singer
//   options                        --voice <name> (any voice from `say -v '?'`), --dark, --plain, --external
//                                  MIDI: --channels <list|all>, --transpose <n>, --velocity, --poly, --repeat
//
// How it talks: macOS's own voice (`say`) speaks the line into memory. Every 10 ms, linear prediction finds
// the voice's two strongest resonances (formants), its loudness and its pitch. The motor plays those two
// resonances as sine tones, restarted on every beat of the pitch, so they buzz like a voice. The motor is loud
// from about 100 Hz to 4 kHz, which covers the most important part of speech.
//
// Private API: MultitouchSupport is undocumented and may change with any macOS update. The motor is never
// driven past its normal maximum.

import AVFoundation
import CoreAudio
import Darwin
import IOKit
import Foundation

// MARK: - Run state, keys, clock

var stopRequested = false
var skipRequested = false
var keyPressed = false
/// Leaving goes through the credits: the first Ctrl-C (or q, or esc) jumps there, the next one exits.
var jumpToCredits = false
var inCredits = false
func requestEnd() { if inCredits || jumpToCredits { stopRequested = true } else { jumpToCredits = true } }
func interrupted() -> Bool { stopRequested || skipRequested || jumpToCredits }

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
let t0 = mach_absolute_time()
func now() -> Double { Double(mach_absolute_time() - t0) / ticksPerSecond }
/// Waits for a moment on the clock: sleeps, and spins only for the last ~1.5 ms (keeps timing tight
/// without pinning a CPU core).
func waitUntil(_ t: UInt64) {
    let margin = UInt64(0.0015 * ticksPerSecond)
    while !stopRequested {
        let n = mach_absolute_time()
        if n >= t { return }
        if t - n > margin { usleep(useconds_t(Double(t - n - margin) / ticksPerSecond * 1e6)) }
    }
}
func pause(_ seconds: Double) {
    let end = now() + seconds
    while now() < end && !interrupted() { usleep(5000) }
}

/// Stops with a plain explanation: a headline, then what happened and what to do, indented.
func fail(_ message: String, headline: String = "nospeaker can't play on this Mac.", code: Int32 = 1) -> Never {
    restoreTerminal()
    let body = message.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n")
    FileHandle.standardError.write(("\n  " + headline + "\n\n" + body + "\n\n").data(using: .utf8)!)
    exit(code)
}
/// A mistake in how it was run: says what's wrong and points at --help.
func usageError(_ message: String) -> Never {
    fail(message + "\nSee nospeaker --help for the options.", headline: "nospeaker didn't understand that.", code: 64)
}

// MARK: - The haptic motor (MultitouchSupport, resolved at run time)

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? {
    guard let mt, let p = dlsym(mt, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
}

typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
typealias ActuatorCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
typealias ActuatorOpen = @convention(c) (CFTypeRef) -> Int32
typealias ActuatorClose = @convention(c) (CFTypeRef) -> Int32
typealias ActuationCreate = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
typealias ActuationPlay = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32
typealias FrameCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
typealias RegisterCallback = @convention(c) (UnsafeMutableRawPointer, FrameCallback) -> Void
typealias DeviceStart = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
typealias DeviceStop = @convention(c) (UnsafeMutableRawPointer) -> Void

let createList = sym("MTDeviceCreateList", CreateList.self)
let getID = sym("MTDeviceGetDeviceID", GetID.self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", IsBuiltIn.self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", ActuatorCreate.self)
let actuatorOpen = sym("MTActuatorOpen", ActuatorOpen.self)
let actuatorClose = sym("MTActuatorClose", ActuatorClose.self)
let actuationCreate = sym("MTActuationCreateFromDictionary", ActuationCreate.self)
let actuationPlay = sym("MTActuationActuate", ActuationPlay.self)
let registerCallback = sym("MTRegisterContactFrameCallback", RegisterCallback.self)
let deviceStart = sym("MTDeviceStart", DeviceStart.self)
let deviceStop = sym("MTDeviceStop", DeviceStop.self)

var deviceCount = 0
var motorDeviceID: UInt64 = 0
var motorBuiltIn = false
var deviceList: CFArray?
/// --external: play through an external Magic Trackpad instead of the built-in trackpad.
var preferExternal = false

/// The Mac's model identifier, like "MacBookPro18,3" or "Mac14,3".
func macModel() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var buf = [CChar](repeating: 0, count: max(1, size))
    sysctlbyname("hw.model", &buf, &size, nil, 0)
    return String(cString: buf)
}
let isLaptop = macModel().hasPrefix("MacBook") || IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery")) != 0

/// Explains, in plain words, why there's no trackpad to play, and what would fix it.
func noTrackpad(_ found: Bool) -> Never {
    let message: String
    if !found && !isLaptop {
        message = """
        This Mac doesn't have a built-in trackpad, and no trackpad is connected.
        Connect a Magic Trackpad (2 or newer, the ones with Force Touch) and run it again.
        """
    } else if !found {
        message = "No trackpad was found. Make sure the trackpad is on and connected, then run it again."
    } else {
        message = """
        Found a trackpad, but it doesn't have a haptic motor (Force Touch), so it can't make sound.
        It needs a MacBook from 2015 or later, or a Magic Trackpad 2 or newer.
        """
    }
    fail(message)
}

func openMotor() -> CFTypeRef {
    guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuationPlay != nil else {
        fail("This version of macOS doesn't have the trackpad functions this needs. It was made for macOS 12 to 27.")
    }
    guard let list = createList()?.takeRetainedValue(), CFArrayGetCount(list) > 0 else { noTrackpad(false) }
    deviceList = list
    var ids: [(id: UInt64, builtIn: Bool)] = []
    for i in 0..<CFArrayGetCount(list) {
        guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        if getID(dev, &id) == 0 { ids.append((id, isBuiltIn?(dev) ?? false)) }
    }
    deviceCount = ids.count
    // --external: play only through an external trackpad (a Magic Trackpad), never the built-in one.
    if preferExternal {
        for d in ids where !d.builtIn {
            if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
                motorDeviceID = d.id
                motorBuiltIn = d.builtIn
                return ref
            }
        }
        fail("""
        --external was given, but no external trackpad was found.
        Turn on your Magic Trackpad (2 or newer, the ones with Force Touch), connect it, and run it again.
        """)
    }
    for d in ids.sorted(by: { $0.builtIn && !$1.builtIn }) {
        if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
            motorDeviceID = d.id
            motorBuiltIn = d.builtIn
            return ref
        }
    }
    noTrackpad(true)
}

var motor: CFTypeRef?
var motorPointer: UnsafeMutableRawPointer?

/// Plays tones (Hz, relative strength) together for `ms` at overall `level` (0…1). Strengths are scaled to
/// add up to 1: past that is louder, but the driver starts stalling on long runs.
func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Float) {
    guard let motorPointer, !tones.isEmpty else { return }
    let sum = max(tones.reduce(0) { $0 + $1.amp }, 0.0001)
    let shape: [String: Any] = [
        "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": ms],
        "Tones": tones.map { ["Type": "Sine", "Amplitude": $0.amp / sum, "DurationMS": ms, "DelayMS": 0.0, "FrequencykHz": $0.hz / 1000] },
    ]
    guard let act = actuationCreate!(shape as CFDictionary, 0) else { return }
    _ = actuationPlay!(act, motorPointer, 0, min(1, max(0, level)), 0)
    Unmanaged<AnyObject>.fromOpaque(act).release()
    let first = tones[0].hz
    live {
        $0.actuations += 1; $0.hz = first; $0.level = Double(level); $0.lastPlay = now()
    }
}

// MARK: - The first line

/// Its first words: "Good afternoon. I'm your trackpad. I don't have a speaker. I've been meaning to say something."
/// The greeting follows the clock; the rest is the line.
func greetingLine() -> String {
    let hour = Calendar.current.component(.hour, from: Date())
    let hello = hour < 5 ? "You're up late." : hour < 12 ? "Good morning." : hour < 17 ? "Good afternoon." : hour < 22 ? "Good evening." : "You're up late."
    return "\(hello) I'm your trackpad. I don't have a speaker. I've been meaning to say something."
}

// MARK: - Speakers (are they muted? the proof)

/// True when the Mac's default output is muted or at zero volume; nil if it can't tell.
func speakersMuted() -> Bool? {
    var device = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr else { return nil }
    var known = false
    var muted: UInt32 = 0
    size = 4
    addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    if AudioObjectHasProperty(device, &addr), AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &muted) == noErr {
        known = true
        if muted != 0 { return true }
    }
    // Volume: the main element, else the first channel.
    for element in [kAudioObjectPropertyElementMain, 1] {
        var volume: Float32 = 1
        size = 4
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
        if AudioObjectHasProperty(device, &addr), AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &volume) == noErr {
            return volume < 0.001
        }
    }
    return known ? false : nil
}

// MARK: - Touch (for "play it")

struct Contact { var down = false; var x: Float = 0; var y: Float = 0; var size: Float = 0 }
var touchLock = os_unfair_lock()
var currentContact = Contact()
var contact: Contact {
    os_unfair_lock_lock(&touchLock); defer { os_unfair_lock_unlock(&touchLock) }
    return currentContact
}
let touchCallback: FrameCallback = { _, data, count, _, _ in
    var best = Contact()
    if let data, count > 0 {
        for i in 0..<Int(count) {
            let rec = data.advanced(by: i * 96)
            let state = rec.load(fromByteOffset: 20, as: Int32.self)
            guard (3...5).contains(state) else { continue }
            best = Contact(down: true, x: rec.load(fromByteOffset: 32, as: Float.self),
                           y: rec.load(fromByteOffset: 36, as: Float.self), size: rec.load(fromByteOffset: 48, as: Float.self))
        }
    }
    os_unfair_lock_lock(&touchLock); currentContact = best; os_unfair_lock_unlock(&touchLock)
    return 0
}
/// Only the trackpad whose motor we opened.
func touchDevices() -> [UnsafeMutableRawPointer] {
    guard let deviceList, let getID else { return [] }
    return (0..<CFArrayGetCount(deviceList)).compactMap { i -> UnsafeMutableRawPointer? in
        guard let raw = CFArrayGetValueAtIndex(deviceList, i) else { return nil }
        let dev = UnsafeMutableRawPointer(mutating: raw)
        var id: UInt64 = 0
        return getID(dev, &id) == 0 && id == motorDeviceID ? dev : nil
    }
}
let unregisterCallback = sym("MTUnregisterContactFrameCallback", RegisterCallback.self)
func startTouch() -> Bool {
    guard let registerCallback, let deviceStart else { return false }
    let devs = touchDevices()
    let quiet = !terminalTaken
    if quiet { silenceOthers() }
    for d in devs { registerCallback(d, touchCallback); deviceStart(d, 0) }
    if quiet { usleep(200_000); unsilence() }
    return !devs.isEmpty
}
func stopTouch() {
    for d in touchDevices() {
        unregisterCallback?(d, touchCallback)
        deviceStop?(d)
    }
}

// MARK: - Speech analysis

struct Frame {
    var formants: [Double] = [500, 1500, 2500]
    var amps: [Double] = [1, 0.5, 0.25]
    var level: Float = 0
    var voiced = false
    var f0 = 110.0
}
let hop = 0.010
let sampleRate = 16000.0
var voiceName: String?

/// True if `say` has a voice by this name. (`say` quietly falls back to the default voice for unknown names.)
func voiceExists(_ name: String) -> Bool {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-v", "?"]
    p.standardOutput = pipe
    guard (try? p.run()) != nil else { return true }   // can't check: let `say` decide
    let list = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    p.waitUntilExit()
    let wanted = name.lowercased()
    return list.split(separator: "\n").contains { line in
        let l = line.lowercased()
        return l.hasPrefix(wanted + " ") || l.hasPrefix(wanted + "\t")
    }
}

func render(_ text: String) -> [Frame] {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nospeaker-\(getpid()).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = ["-o", url.path, "--file-format=WAVE", "--data-format=LEF32@16000"] + (voiceName.map { ["-v", $0] } ?? []) + [text]
    do { try p.run() } catch { fail("It couldn't run macOS's voice (/usr/bin/say), which it needs to talk.") }
    p.waitUntilExit()
    guard p.terminationStatus == 0, let file = try? AVAudioFile(forReading: url),
          let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
          (try? file.read(into: buf)) != nil, let ch = buf.floatChannelData?[0] else {
        if let voiceName {
            fail("There's no voice called \"\(voiceName)\" on this Mac.\nList the voices you have with: say -v '?'", headline: "nospeaker can't use that voice.")
        }
        fail("macOS's voice (say) couldn't speak that line.", headline: "nospeaker couldn't prepare its voice.")
    }
    var f = analyse(Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength))))
    while let first = f.first, first.level == 0 { f.removeFirst() }
    while let last = f.last, last.level == 0 { f.removeLast() }
    return f
}

func lpc(_ x: [Double], order p: Int) -> ([Double], Double) {
    var r = [Double](repeating: 0, count: p + 1)
    for k in 0...p { var s = 0.0; for i in k..<x.count { s += x[i] * x[i - k] }; r[k] = s }
    var a = [Double](repeating: 0, count: p + 1); a[0] = 1
    guard r[0] > 1e-12 else { return (a, 0) }
    r[0] *= 1.0001
    var e = r[0]
    for i in 1...p {
        var acc = r[i]
        for j in 1..<i { acc += a[j] * r[i - j] }
        let k = -acc / e
        var na = a
        for j in 1..<i { na[j] = a[j] + k * a[i - j] }
        na[i] = k
        a = na
        e *= 1 - k * k
    }
    return (a, e)
}

struct C {
    var re: Double, im: Double
    static func + (l: C, r: C) -> C { C(re: l.re + r.re, im: l.im + r.im) }
    static func - (l: C, r: C) -> C { C(re: l.re - r.re, im: l.im - r.im) }
    static func * (l: C, r: C) -> C { C(re: l.re * r.re - l.im * r.im, im: l.re * r.im + l.im * r.re) }
    static func / (l: C, r: C) -> C {
        let d = r.re * r.re + r.im * r.im
        return C(re: (l.re * r.re + l.im * r.im) / d, im: (l.im * r.re - l.re * r.im) / d)
    }
}

func roots(_ a: [Double]) -> [C] {
    let p = a.count - 1
    var z = (0..<p).map { k -> C in
        let ang = 2 * Double.pi * Double(k) / Double(p) + 0.4
        return C(re: 0.9 * cos(ang), im: 0.9 * sin(ang))
    }
    func poly(_ x: C) -> C { var s = C(re: 1, im: 0); for k in 1...p { s = s * x + C(re: a[k], im: 0) }; return s }
    for _ in 0..<300 {
        var moved = 0.0
        for i in 0..<p {
            var d = C(re: 1, im: 0)
            for j in 0..<p where j != i { d = d * (z[i] - z[j]) }
            if d.re == 0 && d.im == 0 { d = C(re: 1e-12, im: 0) }
            let step = poly(z[i]) / d
            z[i] = z[i] - step
            moved = max(moved, abs(step.re) + abs(step.im))
        }
        if moved < 1e-10 { break }
    }
    return z
}

func analyse(_ x: [Float]) -> [Frame] {
    let win = Int(0.025 * sampleRate), hopN = Int(hop * sampleRate), order = 18
    let hamming = (0..<win).map { 0.54 - 0.46 * cos(2 * .pi * Double($0) / Double(win - 1)) }
    var frames: [Frame] = [], rmsList: [Double] = []
    var prev = Frame()
    var i = 0
    while i + win <= x.count {
        let seg = (0..<win).map { Double(x[i + $0]) }
        rmsList.append(sqrt(seg.reduce(0) { $0 + $1 * $1 } / Double(win)))
        var f = prev
        var zc = 0
        for k in 1..<win where (seg[k] >= 0) != (seg[k - 1] >= 0) { zc += 1 }
        var bestLag = 0, bestR = 0.0
        for lag in Int(sampleRate / 300)...Int(sampleRate / 70) where lag < win - 40 {
            var s = 0.0, ea = 0.0, eb = 0.0
            for k in 0..<(win - lag) { s += seg[k] * seg[k + lag]; ea += seg[k] * seg[k]; eb += seg[k + lag] * seg[k + lag] }
            let r = s / max(sqrt(ea * eb), 1e-12)
            if r > bestR { bestR = r; bestLag = lag }
        }
        f.voiced = bestR > 0.35 && Double(zc) / Double(win) < 0.22
        if f.voiced, bestLag > 0 { f.f0 = sampleRate / Double(bestLag) }
        var pe = [Double](repeating: 0, count: win)
        for k in 0..<win { pe[k] = (seg[k] - 0.97 * (k > 0 ? seg[k - 1] : 0)) * hamming[k] }
        let (a, err) = lpc(pe, order: order)
        var cands: [Double] = []
        if err > 0 {
            for z in roots(a) where z.im > 0 {
                let hz = atan2(z.im, z.re) * sampleRate / (2 * .pi)
                let bw = -log(max(1e-9, sqrt(z.re * z.re + z.im * z.im))) * sampleRate / .pi
                if hz > 150, hz < 4200, bw < 500 { cands.append(hz) }
            }
        }
        func pick(_ lo: Double, _ hi: Double, near: Double) -> Double? {
            cands.filter { $0 >= lo && $0 <= hi }.min { abs($0 - near) < abs($1 - near) }
        }
        if let f1 = pick(200, 1000, near: prev.formants[0]) { f.formants[0] = f1 }
        if let f2 = pick(max(f.formants[0] + 200, 650), 2700, near: prev.formants[1]) { f.formants[1] = f2 }
        if let f3 = pick(max(f.formants[1] + 300, 1700), 3900, near: prev.formants[2]) { f.formants[2] = f3 }
        if err > 0 {
            f.amps = f.formants.map { hz in
                let w = 2 * Double.pi * hz / sampleRate
                var re = 0.0, im = 0.0
                for k in 0...order { re += a[k] * cos(w * Double(k)); im -= a[k] * sin(w * Double(k)) }
                return 1 / max(sqrt(re * re + im * im), 1e-6)
            }
        }
        frames.append(f)
        prev = f
        i += hopN
    }
    let peak = rmsList.max() ?? 1
    for k in frames.indices {
        let rel = rmsList[k] / max(peak, 1e-9)
        frames[k].level = rel < 0.02 ? 0 : Float(min(1, pow(rel, 0.45)))
        if frames[k].level == 0 { frames[k].voiced = false }
    }
    func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
    let raw = frames
    for k in frames.indices {
        let lo = max(0, k - 2), hi = min(frames.count - 1, k + 2)
        for j in 0..<3 { frames[k].formants[j] = median((lo...hi).map { raw[$0].formants[j] }) }
        frames[k].f0 = min(250, max(70, median((lo...hi).map { raw[$0].f0 })))
    }
    return frames
}

/// A voiced frame as two tones, F1 and F2. Two rather than three: in a blind test two were clearer, and louder,
/// because the motor's strength is split fewer ways.
func voiceTones(_ f: Frame) -> [(hz: Double, amp: Double)] {
    let w = [f.amps[0], f.amps[1] * 1.8]
    let sum = max(w[0] + w[1], 1e-9)
    return [(f.formants[0], w[0] / sum), (f.formants[1], w[1] / sum)]
}

// MARK: - Live state shared with the screen

enum Scene { case intro, heart, sweep, talk, sing, beat, rap, yourTurn, touch, say, outro, midi }

struct LiveState {
    var scene: Scene = .intro
    var part = 1
    var partName = "LOADING"
    var hz = 0.0, level = 0.0, lastPlay = -9.0
    var f0 = 0.0, f1 = 0.0, f2 = 0.0
    var caption = "", captionStart = 0.0, captionDur = 1.0
    var kick = -9.0, snare = -9.0, hat = -9.0
    var step = -1, bar = 0, bars = 4, bpm = 92.0
    var noteRow = -1, noteName = ""
    var touchSeen = false, touchDown = false, touchX = 0.5, touchY = 0.5, touchEnds = 0.0, touchWaitUntil = 0.0, touchMissed = false
    var waitingForKey = false
    var followOpenedAt = -9.0
    // Say anything: what's being typed, and where it is (typing, preparing, speaking).
    var inputActive = false, inputText = "", inputSubmitted = false, inputDone = false
    var sayStatus = "typing", sayCount = 0
    // MIDI singer (Steam Controller Singer mode).
    var midiTitle = ""
    var midiElapsed = 0.0, midiDuration = 0.0, midiBpm = 120.0
    var midiChannels: [Int] = [0, 1]
    var midiChannelNotes: [Int: (note: Int, hz: Double)] = [:]
    var midiActiveNotes: [(channel: Int, note: Int, hz: Double)] = []
    var midiMinNote = 48, midiMaxNote = 84
    var midiPaused = false, midiRepeat = false
    var midiTranspose = 0, midiPoly = false, midiVelocity = false
    var midiLoopCount = 1
    var midiInfo = ""
    var muted: Bool? = nil
    var actuations = 0
    var started = 0.0
    var stepDone = 0, stepTotal = 0
}
let liveLock = NSLock()
var liveState = LiveState()
func live(_ f: (inout LiveState) -> Void) { liveLock.lock(); f(&liveState); liveLock.unlock() }
func snapshot() -> LiveState { liveLock.lock(); defer { liveLock.unlock() }; return liveState }

let partCount = 10
/// Moves the show to a new part: what the screen draws, and the part number and name in the status bar.
func enter(_ scene: Scene, _ part: Int, _ name: String) {
    skipRequested = false
    live { $0.scene = scene; $0.part = part; $0.partName = name }
}
func caption(_ text: String, seconds: Double) { live { $0.caption = text; $0.captionStart = now(); $0.captionDur = seconds } }

// MARK: - Notes

func hz(_ note: String) -> Double {
    let names: [String: Int] = ["C": -9, "C#": -8, "D": -7, "D#": -6, "E": -5, "F": -4, "F#": -3, "G": -2, "G#": -1, "A": 0, "A#": 1, "B": 2]
    guard let octave = Int(String(note.last!)), let semi = names[String(note.dropLast())] else { return 440 }
    return 440 * pow(2, Double(semi + (octave - 4) * 12) / 12)
}

// MARK: - The show's parts (sound)

/// A felt-and-heard thump: a fast pitch dive.
func thump(_ amp: Double) {
    let start = mach_absolute_time()
    var t = 0.0
    while t < 0.11 && !stopRequested {
        let f = 120 + 780 * exp(-t / 0.02)
        let seg = 1 / f
        play([(f, 1)], ms: seg * 1000, level: Float(amp * exp(-t / 0.05)))
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

func heartbeat() {
    for _ in 0..<2 where !interrupted() {
        thump(1); pause(0.17); thump(0.7); pause(0.75)
    }
}

func sweep(seconds: Double = 6) {
    let start = mach_absolute_time()
    var t = 0.0
    while t < seconds && !interrupted() {
        let f = 100 * pow(40, t / seconds)
        let seg = max(1, (0.02 * f).rounded()) / f
        play([(f, 1)], ms: seg * 1000, level: 1)
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

func talk(_ frames: [Frame], text: String) {
    guard !frames.isEmpty else { return }
    let total = Double(frames.count) * hop
    caption(text, seconds: total)
    let start = mach_absolute_time()
    var t = 0.0
    while t < total && !interrupted() {
        let f = frames[min(frames.count - 1, Int(t / hop))]
        var step = 0.005
        if f.level > 0 {
            if f.voiced {
                step = 1 / f.f0
                play(voiceTones(f), ms: step * 1000, level: f.level)
                live { $0.f0 = f.f0; $0.f1 = f.formants[0]; $0.f2 = f.formants[1] }
            } else {
                step = 0.004
                play((0..<3).map { _ in (Double.random(in: 2700...4300), 1.0) }, ms: step * 1000, level: f.level * 0.7)
            }
        }
        t += step
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
    live { $0.f0 = 0; $0.f1 = 0; $0.f2 = 0 }
}

/// An original hook in the motor's loudest, cleanest octave, with scoops, glides and vibrato.
let rollNotes = ["C7", "A6", "G6", "E6", "C6", "A5"]
func sing() {
    let beat = 60.0 / 112
    let melody: [(String, Double)] = [("E6", 0.5), ("G6", 0.5), ("A6", 1), ("G6", 0.5), ("E6", 0.5), ("C6", 1),
                                      ("E6", 0.5), ("G6", 0.5), ("A6", 0.5), ("C7", 0.5), ("A6", 1), ("G6", 1),
                                      ("E6", 0.5), ("C6", 0.5), ("A5", 1), ("C6", 0.5), ("E6", 0.5), ("A6", 2.5)]
    let phraseEnds: Set<Int> = [5, 11, 17]
    var previous: Double?
    let start = mach_absolute_time()
    var t = 0.0, at = 0.0
    for (i, (name, beats)) in melody.enumerated() {
        if interrupted() { break }
        let target = hz(name), length = beats * beat
        let sounding = phraseEnds.contains(i) ? length * 0.86 : length
        live { $0.noteRow = rollNotes.firstIndex(of: name) ?? -1; $0.noteName = name }
        let from = previous
        while t < at + sounding && !interrupted() {
            let age = t - at
            var f = target
            if let from, age < 0.045 { f = from * pow(target / from, age / 0.045) }
            else if from == nil, age < 0.04 { f = target * pow(2, -0.6 * (1 - age / 0.04) / 12) }
            if age > 0.2 { f *= pow(2, min(1, (age - 0.2) / 0.25) * 0.22 * sin(2 * .pi * 5.8 * age) / 12) }
            var level = age < 0.015 ? 0.6 + 0.4 * age / 0.015 : 1.0
            if i == melody.count - 1 { level *= max(0, 1 - age / length) }
            let seg = max(1, ((age < 0.06 ? 0.02 : 0.045) * f).rounded()) / f
            play([(f, 1)], ms: min(seg, at + sounding - t + 0.004) * 1000, level: Float(level))
            t += seg
            waitUntil(start + UInt64(t * ticksPerSecond))
        }
        previous = phraseEnds.contains(i) ? nil : target
        live { $0.noteRow = -1 }
        at += length
        if t < at { t = at; waitUntil(start + UInt64(t * ticksPerSecond)) }
    }
}

/// Drums, bass and (from `rapBar`) a rapped line, mixed into each actuation. Everything restarts on one
/// carrier period: the bass note, or the voice's own pitch while it raps, so the ear hears that as the low
/// note. While the voice talks, the bass drops out and the drums duck.
func groove(bars: Int, rapBar: Int, rap: [Frame], rapText: String) {
    let bpm = 92.0
    let s16 = 15 / bpm, barLen = 16 * s16
    let kickP = Array("X.........X..x.."), snareP = Array("....X.......X..."), hatP = Array("x.x.x.x.x.x.xxx.")
    let bassHz = [110.0, 87.31, 130.81, 98.0]
    let bassRhythm = Array("x.....x...x.....")
    struct Hit { let t: Double; let kind: Int; let acc: Double }
    var hits: [Hit] = []
    for i in 0..<(bars * 16) {
        for (k, p) in [kickP, snareP, hatP].enumerated() where p[i % 16] != "." {
            hits.append(Hit(t: Double(i) * s16, kind: k, acc: p[i % 16] == "X" ? 1 : 0.65))
        }
    }
    hits.sort { $0.t < $1.t }
    live { $0.bpm = bpm; $0.bars = bars }
    let rapStart = Double(rapBar) * barLen
    let end = Double(bars) * barLen
    var t = 0.0, next = 0, rapping = false
    var ringing: [Hit] = []
    let start = mach_absolute_time()
    while t < end && !stopRequested {
        if (skipRequested && !rapping) || jumpToCredits { break }
        while next < hits.count, hits[next].t <= t + 0.0005 {
            let h = hits[next]
            ringing.append(h)
            let when = now()
            live { if h.kind == 0 { $0.kick = when } else if h.kind == 1 { $0.snare = when } else { $0.hat = when } }
            next += 1
        }
        ringing.removeAll { t - $0.t > 0.2 }
        let i16 = Int(t / s16)
        live { $0.step = i16 % 16; $0.bar = i16 / 16 }
        if !rapping, t >= rapStart {
            rapping = true
            enter(.rap, 6, "RAP")
            caption(rapText, seconds: Double(rap.count) * hop)
        }
        var frame: Frame?
        if t >= rapStart { let idx = Int((t - rapStart) / hop); if idx < rap.count { frame = rap[idx] } }
        let talking = (frame?.level ?? 0) > 0
        let bass = bassHz[(i16 / 16) % bassHz.count]
        var carrier = bass
        if let f = frame, talking, f.voiced { carrier = f.f0 }
        var tones: [(hz: Double, amp: Double)] = []
        var step = 1 / carrier
        if let f = frame, talking {
            if f.voiced {
                for v in voiceTones(f) { tones.append((v.hz, Double(f.level) * v.amp)) }
                live { $0.f0 = f.f0; $0.f1 = f.formants[0]; $0.f2 = f.formants[1] }
            } else {
                step = 0.004
                for _ in 0..<2 { tones.append((Double.random(in: 2700...4300), Double(f.level) * 0.4)) }
            }
        } else {
            let pos = i16 % 16
            let lastHit = (0...pos).last { bassRhythm[$0] != "." } ?? 0
            let age = t - Double((i16 / 16) * 16 + lastHit) * s16
            let env = (age < 0.01 ? age / 0.01 : 1) * (0.25 + 0.75 * exp(-age * 7))
            for (target, w) in [(880.0, 0.6), (1320.0, 0.4)] {
                tones.append((max(1, (target / bass).rounded()) * bass, 0.45 * env * w))
            }
        }
        for h in ringing {
            let age = t - h.t
            let duck = talking ? [0.4, 0.25, 0.0][h.kind] : 1.0
            switch h.kind {
            case 0 where age < 0.14:
                tones.append((150 + 850 * exp(-age / 0.018), duck * 0.9 * h.acc * 1.3 * exp(-age / 0.05)))
            case 1 where age < 0.16:
                let e = duck * 0.9 * h.acc * exp(-age / 0.045)
                tones.append((Double.random(in: 1300...3800), e * 0.55))
                tones.append((Double.random(in: 1300...3800), e * 0.45))
            case 2 where age < 0.05 && duck > 0:
                tones.append((3951, 0.9 * h.acc * 0.55 * exp(-age / 0.012)))
            default: break
            }
        }
        if next < hits.count {
            let dt = hits[next].t - t
            if dt > 0.0035, dt < step { step = dt }
        }
        tones.sort { $0.amp > $1.amp }
        let use = Array(tones.prefix(6))
        let total = use.reduce(0) { $0 + $1.amp }
        if total > 0.01 { play(use, ms: step * 1000, level: Float(min(1, total))) }
        t += step
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
    live { $0.step = -1; $0.f0 = 0; $0.f1 = 0; $0.f2 = 0 }
}

/// Touch to play: the trackpad as an instrument. Slide for pitch (snapped to the motor's cleanest notes, with a
/// glide), move up for more vibrato, press with more of your finger for louder.
func touchToPlay() {
    guard startTouch() else { live { $0.touchMissed = true }; pause(1.5); return }
    defer { stopTouch() }
    live { $0.touchWaitUntil = now() + 8 }
    let waitEnd = now() + 8
    while now() < waitEnd && !interrupted() && !contact.down { usleep(5000) }
    guard contact.down else { live { $0.touchMissed = true }; pause(1.5); return }
    let endAt = now() + 12
    live { $0.touchSeen = true; $0.touchEnds = endAt }
    let scale = ["G5", "A5", "B5", "C6", "E6", "F6", "G6", "A6", "B6", "C7"].map(hz)
    var current = scale[4]
    var lastDown = false, downAt = 0.0
    while now() < endAt && !interrupted() {
        let c = contact
        live { $0.touchDown = c.down; if c.down { $0.touchX = Double(c.x); $0.touchY = Double(c.y) } }
        guard c.down else { lastDown = false; usleep(3000); continue }
        if !lastDown { downAt = now() }
        lastDown = true
        let idx = min(scale.count - 1, max(0, Int((Double(c.x) * Double(scale.count)).rounded(.down))))
        let target = scale[idx]
        current *= pow(target / current, 0.3)
        let age = now() - downAt
        let depth = 0.05 + 0.45 * Double(max(0, min(1, c.y)))
        let f = current * pow(2, depth * sin(2 * .pi * 6 * age) / 12)
        let level = min(1, max(0.5, 0.3 + Double(c.size) * 0.8))
        let seg = max(1, (0.02 * f).rounded()) / f
        let t0 = mach_absolute_time()
        play([(f, 1)], ms: seg * 1000, level: Float(level))
        live { $0.noteName = noteName(f) }
        waitUntil(t0 + UInt64(seg * ticksPerSecond))
    }
    live { $0.touchDown = false }
}

func noteName(_ f: Double) -> String {
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    let midi = Int((69 + 12 * log2(f / 440)).rounded())
    return names[(midi % 12 + 12) % 12] + String(midi / 12 - 1)
}

func midiHz(_ note: Int, bendSemitones: Double = 0) -> Double {
    440.0 * pow(2.0, (Double(note - 69) + bendSemitones) / 12.0)
}

func midiNoteName(_ midi: Int) -> String {
    let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    let idx = (midi % 12 + 12) % 12
    let octave = Int(floor(Double(midi) / 12.0)) - 1
    return names[idx] + String(octave)
}

/// A sparkle to close: an arpeggio up, then the motor's purest note.
func sparkle() {
    for n in ["A5", "C6", "E6", "A6", "C7"] where !stopRequested {
        let f = hz(n)
        let seg = (0.07 * f).rounded() / f
        play([(f, 1)], ms: seg * 1000, level: 0.9)
        let end = mach_absolute_time() + UInt64(seg * ticksPerSecond)
        waitUntil(end)
    }
    let start = mach_absolute_time()
    var t = 0.0
    while t < 0.6 && !stopRequested {
        let seg = (0.02 * 3951).rounded() / 3951
        play([(3951, 1)], ms: seg * 1000, level: Float(exp(-t / 0.18)))
        t += seg
        waitUntil(start + UInt64(t * ticksPerSecond))
    }
}

/// Lines to try in Say anything, shown one at a time in the empty box. Tab types the one showing.
let saySuggestions = ["can you hear me?", "please stop clicking me", "this is not a speaker", "nobody believes me",
                      "i live under the glass", "hello from the trackpad"]
func saySuggestion(at t: Double) -> String { saySuggestions[Int(t / 3) % saySuggestions.count] }

/// Say anything: you type a line and the trackpad says it. Up to five lines; return on an empty line or esc
/// goes to the credits, and so do 25 seconds without typing.
func sayAnything() {
    for _ in 0..<5 where !stopRequested && !jumpToCredits {
        live { $0.inputActive = true; $0.inputText = ""; $0.inputSubmitted = false; $0.sayStatus = "typing"; $0.caption = "" }
        var lastChange = now(), lastText = ""
        while !stopRequested && !jumpToCredits {
            let st = snapshot()
            if st.inputSubmitted || st.inputDone { break }
            if st.inputText != lastText { lastText = st.inputText; lastChange = now() }
            if now() - lastChange > 25 { live { $0.inputDone = true }; break }
            usleep(20_000)
        }
        let st = snapshot()
        live { $0.inputActive = false }
        let text = st.inputText.trimmingCharacters(in: .whitespaces)
        if st.inputDone || text.isEmpty || stopRequested || jumpToCredits { break }
        live { $0.sayStatus = "preparing" }
        let frames = render(text)
        live { $0.sayStatus = "speaking"; $0.sayCount += 1 }
        talk(frames, text: text)
        pause(0.6)
    }
    live { $0.inputActive = false }
}

// MARK: - MIDI singer (Steam Controller Singer mode)

struct MidiNote {
    let startTick: Int
    let endTick: Int
    var startTime: Double
    var endTime: Double
    let channel: Int
    let note: Int
    let velocity: Int
}

struct MidiTempoPoint {
    let tick: Int
    let time: Double
    let usPerQuarter: Int
}

struct MidiPitchBend {
    let tick: Int
    var time: Double
    let channel: Int
    let semitones: Double
}

struct MidiSong {
    let format: Int
    let division: UInt16
    let notes: [MidiNote]
    let pitchBends: [MidiPitchBend]
    let tempoMap: [MidiTempoPoint]
    let duration: Double
    let title: String?
    let channelCounts: [Int]
}

enum MidiParseError: Error {
    case unreadable(String)
    case invalidHeader
    case truncated
    case empty
}

struct MidiPlaybackOptions {
    var channels: [Int]
    var fallbackNote: String?
    var transpose: Int
    var useVelocity: Bool
    var polyphonic: Bool
    var repeatSong: Bool
}

func midiU16(_ b: [UInt8], _ i: Int) -> UInt16 {
    (UInt16(b[i]) << 8) | UInt16(b[i + 1])
}

func midiU32(_ b: [UInt8], _ i: Int) -> UInt32 {
    (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
}

func midiTag(_ b: [UInt8], _ i: Int) -> String {
    String(bytes: b[i..<(i + 4)], encoding: .ascii) ?? ""
}

func readVLQ(_ b: [UInt8], _ p: inout Int, limit: Int) -> Int? {
    var val = 0
    for _ in 0..<4 {
        guard p < limit else { return nil }
        let byte = b[p]
        p += 1
        val = (val << 7) | Int(byte & 0x7F)
        if (byte & 0x80) == 0 { return val }
    }
    return nil
}

func parseMidiFile(at path: String) throws -> MidiSong {
    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
        throw MidiParseError.unreadable(error.localizedDescription)
    }
    let bytes = [UInt8](data)
    guard bytes.count >= 14 else { throw MidiParseError.invalidHeader }

    var pos = 0
    if midiTag(bytes, 0) == "RIFF" {
        var found: Int? = nil
        let searchLimit = min(bytes.count - 4, 64)
        if searchLimit >= 0 {
            for i in 0...searchLimit {
                if midiTag(bytes, i) == "MThd" { found = i; break }
            }
        }
        guard let start = found else { throw MidiParseError.invalidHeader }
        pos = start
    }

    guard pos + 14 <= bytes.count, midiTag(bytes, pos) == "MThd" else {
        throw MidiParseError.invalidHeader
    }
    let hdrLen = Int(midiU32(bytes, pos + 4))
    guard hdrLen >= 6, pos + 8 + hdrLen <= bytes.count else {
        throw MidiParseError.invalidHeader
    }
    let format = Int(midiU16(bytes, pos + 8))
    let numTracks = Int(midiU16(bytes, pos + 10))
    let division = midiU16(bytes, pos + 12)
    guard (0...2).contains(format), division != 0 else {
        throw MidiParseError.invalidHeader
    }
    pos += 8 + hdrLen

    var rawNotes: [MidiNote] = []
    var rawBends: [MidiPitchBend] = []
    var rawTempos: [(tick: Int, order: Int, usPerQuarter: Int)] = []
    var tempoOrder = 0
    var trackNames: [String] = []
    var tracksRead = 0

    while pos + 8 <= bytes.count && tracksRead < max(1, numTracks) {
        let chunkTag = midiTag(bytes, pos)
        let chunkLenU = midiU32(bytes, pos + 4)
        let chunkStart = pos + 8
        let chunkLen = Int(min(Int64(bytes.count - chunkStart), Int64(chunkLenU)))
        let chunkEnd = chunkStart + chunkLen
        if chunkTag != "MTrk" {
            pos = chunkEnd
            continue
        }
        tracksRead += 1
        var tp = chunkStart
        var tick = 0
        var runningStatus: UInt8 = 0
        var openNotes: [Int: [(tick: Int, vel: Int)]] = [:]

        func closeNote(_ ch: Int, _ n: Int, at endTick: Int) {
            let key = (ch << 8) | n
            guard var q = openNotes[key], !q.isEmpty else { return }
            let start = q.removeFirst()
            openNotes[key] = q.isEmpty ? nil : q
            if endTick > start.tick {
                rawNotes.append(MidiNote(
                    startTick: start.tick, endTick: endTick,
                    startTime: 0, endTime: 0,
                    channel: ch, note: n, velocity: start.vel
                ))
            }
        }

        while tp < chunkEnd {
            guard let delta = readVLQ(bytes, &tp, limit: chunkEnd) else { break }
            tick += delta
            guard tp < chunkEnd else { break }
            let b = bytes[tp]
            let status: UInt8
            if (b & 0x80) != 0 {
                status = b
                tp += 1
                if status < 0xF0 { runningStatus = status }
            } else {
                guard runningStatus != 0 else { break }
                status = runningStatus
            }

            if status == 0xFF {
                runningStatus = 0
                guard tp < chunkEnd else { break }
                let metaType = bytes[tp]
                tp += 1
                guard let len = readVLQ(bytes, &tp, limit: chunkEnd) else { break }
                let dataEnd = min(chunkEnd, tp + len)
                if metaType == 0x2F {
                    tp = chunkEnd
                    break
                } else if metaType == 0x51, dataEnd - tp >= 3 {
                    let us = (Int(bytes[tp]) << 16) | (Int(bytes[tp + 1]) << 8) | Int(bytes[tp + 2])
                    if us > 0 {
                        rawTempos.append((tick: tick, order: tempoOrder, usPerQuarter: us))
                        tempoOrder += 1
                    }
                } else if metaType == 0x03, dataEnd > tp {
                    if let s = String(bytes: bytes[tp..<dataEnd], encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        trackNames.append(s)
                    }
                }
                tp = dataEnd
            } else if status == 0xF0 || status == 0xF7 {
                runningStatus = 0
                guard let len = readVLQ(bytes, &tp, limit: chunkEnd) else { break }
                tp = min(chunkEnd, tp + len)
            } else if status >= 0xF1 {
                runningStatus = 0
                if status == 0xF2 { tp = min(chunkEnd, tp + 2) }
                else if status == 0xF3 { tp = min(chunkEnd, tp + 1) }
            } else {
                let kind = status & 0xF0
                let ch = Int(status & 0x0F)
                let need = (kind == 0xC0 || kind == 0xD0) ? 1 : 2
                guard tp + need <= chunkEnd else { tp = chunkEnd; break }
                let d1 = bytes[tp]
                let d2: UInt8 = need == 2 ? bytes[tp + 1] : 0
                tp += need
                switch kind {
                case 0x80:
                    closeNote(ch, Int(d1 & 0x7F), at: tick)
                case 0x90:
                    let n = Int(d1 & 0x7F)
                    let v = Int(d2 & 0x7F)
                    if v == 0 {
                        closeNote(ch, n, at: tick)
                    } else {
                        let key = (ch << 8) | n
                        openNotes[key, default: []].append((tick: tick, vel: v))
                    }
                case 0xB0:
                    let cc = Int(d1 & 0x7F)
                    if cc == 120 || cc == 123 {
                        let keys = openNotes.keys.filter { ($0 >> 8) == ch }
                        for key in keys {
                            if let q = openNotes.removeValue(forKey: key) {
                                let n = key & 0xFF
                                for start in q where tick > start.tick {
                                    rawNotes.append(MidiNote(
                                        startTick: start.tick, endTick: tick,
                                        startTime: 0, endTime: 0,
                                        channel: ch, note: n, velocity: start.vel
                                    ))
                                }
                            }
                        }
                    }
                case 0xE0:
                    let raw14 = Int(d1 & 0x7F) | (Int(d2 & 0x7F) << 7)
                    let semis = (Double(raw14) - 8192.0) / 8192.0 * 2.0
                    rawBends.append(MidiPitchBend(tick: tick, time: 0, channel: ch, semitones: semis))
                default:
                    break
                }
            }
        }

        for (key, q) in openNotes {
            let ch = key >> 8
            let n = key & 0xFF
            for start in q where tick > start.tick {
                rawNotes.append(MidiNote(
                    startTick: start.tick, endTick: tick,
                    startTime: 0, endTime: 0,
                    channel: ch, note: n, velocity: start.vel
                ))
            }
        }
        pos = chunkEnd
    }

    if numTracks > 0 && tracksRead == 0 { throw MidiParseError.truncated }
    guard !rawNotes.isEmpty else { throw MidiParseError.empty }

    let isSmpte = (division & 0x8000) != 0
    var tempoMap: [MidiTempoPoint] = [MidiTempoPoint(tick: 0, time: 0.0, usPerQuarter: 500_000)]
    var smpteSecondsPerTick = 0.0
    var ppqn = 480.0

    if isSmpte {
        let smpteByte = Int8(bitPattern: UInt8(division >> 8))
        let fpsRaw = -Int(smpteByte)
        let fps: Double = (fpsRaw == 29) ? 29.97 : Double(max(1, fpsRaw))
        let ticksPerFrame = Double(max(1, Int(division & 0x00FF)))
        smpteSecondsPerTick = 1.0 / (fps * ticksPerFrame)
    } else {
        ppqn = Double(division & 0x7FFF)
        let sortedTempos = rawTempos.sorted {
            $0.tick != $1.tick ? $0.tick < $1.tick : $0.order < $1.order
        }
        for t in sortedTempos {
            if t.tick == 0 {
                tempoMap[0] = MidiTempoPoint(tick: 0, time: 0.0, usPerQuarter: t.usPerQuarter)
            } else if t.tick == tempoMap[tempoMap.count - 1].tick {
                let lastTime = tempoMap[tempoMap.count - 1].time
                tempoMap[tempoMap.count - 1] = MidiTempoPoint(tick: t.tick, time: lastTime, usPerQuarter: t.usPerQuarter)
            } else {
                let prev = tempoMap[tempoMap.count - 1]
                let dt = Double(t.tick - prev.tick) * (Double(prev.usPerQuarter) / 1_000_000.0) / ppqn
                tempoMap.append(MidiTempoPoint(tick: t.tick, time: prev.time + dt, usPerQuarter: t.usPerQuarter))
            }
        }
    }

    func tickToTime(_ tick: Int) -> Double {
        if isSmpte { return Double(tick) * smpteSecondsPerTick }
        var lo = 0, hi = tempoMap.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if tempoMap[mid].tick <= tick { lo = mid } else { hi = mid - 1 }
        }
        let p = tempoMap[lo]
        return p.time + Double(tick - p.tick) * (Double(p.usPerQuarter) / 1_000_000.0) / ppqn
    }

    var channelCounts = [Int](repeating: 0, count: 16)
    var notes = [MidiNote]()
    notes.reserveCapacity(rawNotes.count)
    for var n in rawNotes {
        n.startTime = tickToTime(n.startTick)
        n.endTime = tickToTime(n.endTick)
        if n.endTime > n.startTime {
            notes.append(n)
            if (0..<16).contains(n.channel) { channelCounts[n.channel] += 1 }
        }
    }
    guard !notes.isEmpty else { throw MidiParseError.empty }
    notes.sort {
        if $0.startTime != $1.startTime { return $0.startTime < $1.startTime }
        if $0.channel != $1.channel { return $0.channel < $1.channel }
        return $0.note < $1.note
    }

    var bends = [MidiPitchBend]()
    bends.reserveCapacity(rawBends.count)
    for var b in rawBends {
        b.time = tickToTime(b.tick)
        bends.append(b)
    }
    bends.sort { $0.time != $1.time ? $0.time < $1.time : $0.channel < $1.channel }

    let duration = notes.map(\.endTime).max() ?? 0.0
    return MidiSong(
        format: format,
        division: division,
        notes: notes,
        pitchBends: bends,
        tempoMap: tempoMap,
        duration: duration,
        title: trackNames.first,
        channelCounts: channelCounts
    )
}

func parseChannelSpec(_ raw: String) -> [Int]? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if trimmed == "all" {
        return [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13, 14, 15]
    }
    let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
    guard !parts.isEmpty else { return nil }
    var out: [Int] = []
    var seen = Set<Int>()
    for part in parts {
        let token = part.trimmingCharacters(in: .whitespaces)
        guard let ch = Int(token), (0...15).contains(ch) else { return nil }
        if !seen.contains(ch) {
            seen.insert(ch)
            out.append(ch)
        }
    }
    return out.isEmpty ? nil : out
}

func resolveMidiChannels(_ song: MidiSong, requested: [Int]?) -> (channels: [Int], fallbackNote: String?) {
    if let requested { return (requested, nil) }
    if song.channelCounts[0] > 0 || song.channelCounts[1] > 0 {
        return ([0, 1], nil)
    }
    let nonDrum = (0..<16).filter { $0 != 9 && song.channelCounts[$0] > 0 }
    if !nonDrum.isEmpty {
        let picked = Array(nonDrum.prefix(2))
        let list = picked.map(String.init).joined(separator: ",")
        return (picked, "ch 0–1 empty; using ch \(list)")
    }
    let any = (0..<16).filter { song.channelCounts[$0] > 0 }
    let picked = any.isEmpty ? [0, 1] : Array(any.prefix(2))
    let list = picked.map(String.init).joined(separator: ",")
    return (picked, "ch 0–1 empty; using ch \(list)")
}

func bpmAt(_ time: Double, in tempoMap: [MidiTempoPoint]) -> Double {
    guard !tempoMap.isEmpty else { return 120.0 }
    var lo = 0, hi = tempoMap.count - 1
    while lo < hi {
        let mid = (lo + hi + 1) / 2
        if tempoMap[mid].time <= time { lo = mid } else { hi = mid - 1 }
    }
    return 60_000_000.0 / Double(max(1, tempoMap[lo].usPerQuarter))
}

func midiTonesForActive(
    _ active: [(channel: Int, note: Int, velocity: Int, hz: Double)],
    useVelocity: Bool
) -> (tones: [(hz: Double, amp: Double)], level: Float) {
    var tones: [(hz: Double, amp: Double)] = []
    var maxWeight = 0.0
    for item in active {
        let f = item.hz
        guard f >= 20.0 && f <= 4300.0 else { continue }
        let w = useVelocity ? pow(Double(max(1, item.velocity)) / 127.0, 0.7) : 1.0
        maxWeight = max(maxWeight, w)
        if f < 100.0 {
            if f >= 60.0 {
                tones.append((f, w * 0.25))
                tones.append((f * 2.0, w * 0.45))
                tones.append((f * 3.0, w * 0.30))
            } else {
                var m = 2
                while Double(m) * f < 100.0 { m += 1 }
                tones.append((Double(m) * f, w * 0.60))
                tones.append((Double(m + 1) * f, w * 0.40))
            }
        } else {
            tones.append((f, w))
        }
    }
    guard !tones.isEmpty else { return ([], 0) }
    tones.sort { $0.amp > $1.amp }
    let capped = Array(tones.prefix(6))
    let level: Float = useVelocity ? Float(min(1.0, max(0.15, maxWeight))) : 1.0
    return (capped, level)
}

func formatTime(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded(.down)))
    return "\(s / 60):" + String(format: "%02d", s % 60)
}

enum MidiTimelineKind: Int { case noteOff = 0, pitchBend = 1, noteOn = 2 }

struct MidiTimelineEvent {
    let time: Double
    let kind: MidiTimelineKind
    let channel: Int
    let id: Int
    let note: Int
    let velocity: Int
    let duration: Double
    let bend: Double
}

func playMidi(_ song: MidiSong, path: String, options: MidiPlaybackOptions, visuals: Bool) {
    let chSet = Set(options.channels)
    let filteredNotes = song.notes.filter { chSet.contains($0.channel) }
    let filteredBends = song.pitchBends.filter { chSet.contains($0.channel) }
    let duration = filteredNotes.map(\.endTime).max() ?? song.duration
    let fileName = URL(fileURLWithPath: path).lastPathComponent
    let title = (song.title?.isEmpty == false) ? song.title! : fileName

    var minNote = 127, maxNote = 0
    for n in filteredNotes {
        let tNote = max(0, min(127, n.note + options.transpose))
        minNote = min(minNote, tNote)
        maxNote = max(maxNote, tNote)
    }
    if minNote > maxNote { minNote = 48; maxNote = 72 }
    while maxNote - minNote < 12 {
        if minNote > 0 { minNote -= 1 }
        if maxNote - minNote < 12 && maxNote < 127 { maxNote += 1 }
        if minNote == 0 && maxNote == 127 { break }
    }

    var timeline: [MidiTimelineEvent] = []
    timeline.reserveCapacity(filteredNotes.count * 2 + filteredBends.count)
    for (idx, n) in filteredNotes.enumerated() {
        let dur = n.endTime - n.startTime
        timeline.append(MidiTimelineEvent(
            time: n.startTime, kind: .noteOn, channel: n.channel,
            id: idx, note: n.note, velocity: n.velocity, duration: dur, bend: 0
        ))
        timeline.append(MidiTimelineEvent(
            time: n.endTime, kind: .noteOff, channel: n.channel,
            id: idx, note: n.note, velocity: 0, duration: dur, bend: 0
        ))
    }
    for (idx, b) in filteredBends.enumerated() {
        timeline.append(MidiTimelineEvent(
            time: b.time, kind: .pitchBend, channel: b.channel,
            id: idx, note: 0, velocity: 0, duration: 0, bend: b.semitones
        ))
    }
    timeline.sort {
        if $0.time != $1.time { return $0.time < $1.time }
        if $0.kind.rawValue != $1.kind.rawValue { return $0.kind.rawValue < $1.kind.rawValue }
        return $0.id < $1.id
    }

    let startBpm = bpmAt(0, in: song.tempoMap)
    live {
        $0.started = now()
        $0.scene = .midi
        $0.part = 1
        $0.partName = "MIDI"
        $0.midiTitle = title
        $0.midiElapsed = 0
        $0.midiDuration = duration
        $0.midiBpm = startBpm
        $0.midiChannels = options.channels
        $0.midiChannelNotes = [:]
        $0.midiActiveNotes = []
        $0.midiMinNote = minNote
        $0.midiMaxNote = maxNote
        $0.midiPaused = false
        $0.midiRepeat = options.repeatSong
        $0.midiTranspose = options.transpose
        $0.midiPoly = options.polyphonic
        $0.midiVelocity = options.useVelocity
        $0.midiLoopCount = 1
        $0.midiInfo = options.fallbackNote ?? ""
    }

    if visuals {
        takeTerminal()
        startKeys()
        startRenderer()
    } else {
        let chList = options.channels.map(String.init).joined(separator: ", ")
        var modeParts: [String] = []
        if options.transpose != 0 { modeParts.append("transpose \(options.transpose > 0 ? "+\(options.transpose)" : "\(options.transpose)")") }
        if options.useVelocity { modeParts.append("velocity") }
        if options.polyphonic { modeParts.append("poly") }
        if options.repeatSong { modeParts.append("repeat") }
        print("")
        print("  nospeaker · MIDI singer (Steam Controller Singer mode)")
        print("    file      \(fileName)" + (title != fileName ? " (\(title))" : ""))
        print("    duration  \(formatTime(duration))   bpm  \(Int(startBpm.rounded()))   channels  \(chList)")
        if !modeParts.isEmpty { print("    options   \(modeParts.joined(separator: " · "))") }
        if let fb = options.fallbackNote { print("    note      \(fb)") }
        print("    press Ctrl-C to stop")
        print("")
    }

    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    let plainTTY = !visuals && isatty(STDOUT_FILENO) == 1
    var loopCount = 1

    repeat {
        var activeStack: [Int: [(id: Int, note: Int, velocity: Int)]] = [:]
        var channelBend: [Int: Double] = [:]
        var lastNoteOffByChannel: [Int: (note: Int, time: Double)] = [:]
        var articulateUntil: [Int: Double] = [:]
        var idx = 0
        var t = 0.0
        var start = mach_absolute_time()
        var lastPlainPrint = -1.0

        live {
            $0.midiElapsed = 0
            $0.midiBpm = startBpm
            $0.midiChannelNotes = [:]
            $0.midiActiveNotes = []
            $0.midiLoopCount = loopCount
        }

        while t < duration - 0.0005 && !stopRequested {
            if snapshot().midiPaused {
                let pauseStart = mach_absolute_time()
                while snapshot().midiPaused && !stopRequested { usleep(10_000) }
                if stopRequested { break }
                start &+= (mach_absolute_time() - pauseStart)
                continue
            }

            while idx < timeline.count && timeline[idx].time <= t + 0.0005 {
                let ev = timeline[idx]
                idx += 1
                switch ev.kind {
                case .noteOff:
                    if var stack = activeStack[ev.channel] {
                        let wasTop = stack.last?.id == ev.id
                        if let pos = stack.firstIndex(where: { $0.id == ev.id }) {
                            stack.remove(at: pos)
                            activeStack[ev.channel] = stack.isEmpty ? nil : stack
                            if wasTop || options.polyphonic {
                                lastNoteOffByChannel[ev.channel] = (note: ev.note, time: ev.time)
                            }
                        }
                    }
                case .pitchBend:
                    channelBend[ev.channel] = ev.bend
                case .noteOn:
                    if let prev = lastNoteOffByChannel[ev.channel],
                       prev.note == ev.note,
                       ev.time - prev.time <= 0.015,
                       ev.duration >= 0.04 {
                        articulateUntil[ev.channel] = t + 0.012
                    }
                    activeStack[ev.channel, default: []].append((id: ev.id, note: ev.note, velocity: ev.velocity))
                }
            }

            for ch in options.channels {
                if let art = articulateUntil[ch], art <= t + 0.0005 {
                    articulateUntil[ch] = nil
                }
            }

            var channelNotes: [Int: (note: Int, hz: Double)] = [:]
            var activeDisplay: [(channel: Int, note: Int, hz: Double)] = []
            var activeForSynth: [(channel: Int, note: Int, velocity: Int, hz: Double)] = []

            for ch in options.channels {
                let stack = activeStack[ch] ?? []
                guard !stack.isEmpty else { continue }
                let bend = channelBend[ch] ?? 0.0
                let mutedForArt = (articulateUntil[ch] ?? -1.0) > t + 0.0005

                if options.polyphonic {
                    for item in stack {
                        let tNote = max(0, min(127, item.note + options.transpose))
                        let f = midiHz(tNote, bendSemitones: bend)
                        activeDisplay.append((channel: ch, note: tNote, hz: f))
                        if !mutedForArt {
                            activeForSynth.append((channel: ch, note: tNote, velocity: item.velocity, hz: f))
                        }
                    }
                    if let top = stack.last {
                        let tNote = max(0, min(127, top.note + options.transpose))
                        channelNotes[ch] = (tNote, midiHz(tNote, bendSemitones: bend))
                    }
                } else if let top = stack.last {
                    let tNote = max(0, min(127, top.note + options.transpose))
                    let f = midiHz(tNote, bendSemitones: bend)
                    channelNotes[ch] = (tNote, f)
                    activeDisplay.append((channel: ch, note: tNote, hz: f))
                    if !mutedForArt {
                        activeForSynth.append((channel: ch, note: tNote, velocity: top.velocity, hz: f))
                    }
                }
            }

            let curBpm = bpmAt(t, in: song.tempoMap)
            live {
                $0.midiElapsed = t
                $0.midiBpm = curBpm
                $0.midiChannelNotes = channelNotes
                $0.midiActiveNotes = activeDisplay
                $0.midiLoopCount = loopCount
            }

            if plainTTY && (t - lastPlainPrint >= 0.065 || lastPlainPrint < 0) {
                lastPlainPrint = t
                var line: String
                if options.channels.count == 2 {
                    let c0 = options.channels[0], c1 = options.channels[1]
                    func fmt(_ ch: Int) -> String {
                        if let info = channelNotes[ch] {
                            let rawName = midiNoteName(info.note)
                            let n = rawName + String(repeating: " ", count: max(0, 4 - rawName.count))
                            return "ch\(ch): \(n) (\(String(format: "%4.0f", info.hz)) Hz)"
                        }
                        return "ch\(ch): --   (   -   )"
                    }
                    line = "  \(fmt(c0))  |  \(fmt(c1))  [\(formatTime(t)) / \(formatTime(duration))]"
                } else {
                    let notesStr: String
                    if activeDisplay.isEmpty {
                        notesStr = "--"
                    } else {
                        notesStr = activeDisplay.prefix(4).map { "ch\($0.channel):\(midiNoteName($0.note))" }.joined(separator: " ")
                    }
                    line = "  \(notesStr)  [\(formatTime(t)) / \(formatTime(duration))]"
                }
                if snapshot().midiRepeat && loopCount > 1 { line += "  #\(loopCount)" }
                print("\r\(line)\u{1B}[K", terminator: "")
                fflush(stdout)
            }

            var nextWake = duration
            if idx < timeline.count { nextWake = min(nextWake, timeline[idx].time) }
            for ch in options.channels {
                if let art = articulateUntil[ch], art > t + 0.0005 {
                    nextWake = min(nextWake, art)
                }
            }

            let (tones, level) = midiTonesForActive(activeForSynth, useVelocity: options.useVelocity)
            let dt = max(0.0005, nextWake - t)
            let step: Double
            if tones.isEmpty {
                step = min(0.02, dt)
            } else {
                let firstHz = activeForSynth[0].hz
                let primaryHz = firstHz >= 100.0 ? firstHz : tones[0].hz
                let ideal = min(0.055, max(1.0, (0.04 * primaryHz).rounded()) / primaryHz)
                step = min(ideal, dt)
                if step >= 0.002 {
                    play(tones, ms: step * 1000.0, level: level)
                }
            }
            t += step
            waitUntil(start + UInt64(t * ticksPerSecond))
        }

        if stopRequested { break }
        if snapshot().midiRepeat { loopCount += 1 } else { break }
    } while !stopRequested

    if plainTTY {
        print("")
        fflush(stdout)
    }

    let s = snapshot()
    if visuals {
        stopRenderer()
        restoreTerminal()
    }
    let elapsed = Int(now() - s.started)
    let vibrations = NumberFormatter.localizedString(from: NSNumber(value: s.actuations), number: .decimal)
    let stateLabel = stopRequested ? "stopped" : "completed"
    let loopInfo = loopCount > 1 ? " · \(loopCount) loops" : ""
    print("\n  \(stateLabel) · \(title) · \(elapsed / 60):" + String(format: "%02d", elapsed % 60) + loopInfo + " · \(vibrations) vibrations · 0 speakers used\n")
}

// MARK: - Terminal

var savedTermios = termios()
var terminalTaken = false
/// Where the show draws. While it runs, stdout and stderr point at /dev/null, because MultitouchSupport
/// prints its own debug lines ("Recognized family…") when touch tracking starts.
var outFD = STDOUT_FILENO
var savedOut: Int32 = -1, savedErr: Int32 = -1
func silenceOthers() {
    fflush(stdout); fflush(stderr)
    savedOut = dup(STDOUT_FILENO); savedErr = dup(STDERR_FILENO)
    outFD = savedOut
    let null = open("/dev/null", O_WRONLY)
    dup2(null, STDOUT_FILENO); dup2(null, STDERR_FILENO); close(null)
}
func unsilence() {
    guard savedOut >= 0 else { return }
    fflush(stdout); fflush(stderr)
    dup2(savedOut, STDOUT_FILENO); dup2(savedErr, STDERR_FILENO)
    close(savedOut); close(savedErr)
    savedOut = -1; savedErr = -1; outFD = STDOUT_FILENO
}
func out(_ s: String) {
    let bytes = Array(s.utf8)
    let count = bytes.count
    bytes.withUnsafeBytes { buf in
        var off = 0
        while off < count {
            let n = write(outFD, buf.baseAddress! + off, count - off)
            if n <= 0 { break }
            off += n
        }
    }
}
func takeTerminal() {
    terminalTaken = true
    silenceOthers()
    tcgetattr(STDIN_FILENO, &savedTermios)
    var t = savedTermios
    t.c_lflag &= ~tcflag_t(ICANON | ECHO)
    tcsetattr(STDIN_FILENO, TCSANOW, &t)
    out("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h" + fillScreen())
}
func restoreTerminal() {
    guard terminalTaken else { return }
    terminalTaken = false
    out("\u{1B}[?1006l\u{1B}[?1002l\u{1B}[?1000l\u{1B}[0m\u{1B}[2J\u{1B}[?25h\u{1B}[?1049l")
    unsilence()
    tcsetattr(STDIN_FILENO, TCSANOW, &savedTermios)
}
/// Paints the whole terminal in the theme's background (not just the show's 80×24 block), so the show sits
/// centred on one page however big the window is.
func fillScreen() -> String {
    let size = terminalSize()
    let row = String(repeating: " ", count: size.w)
    var s = "\u{1B}[0m" + screenBackground + "\u{1B}[2J"
    for y in 0..<size.h { s += "\u{1B}[\(y + 1);1H" + row }
    return s
}

func terminalSize() -> (w: Int, h: Int) {
    var ws = winsize()
    if ioctl(outFD, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0 { return (Int(ws.ws_col), Int(ws.ws_row)) }
    return (80, 24)
}

struct Cell: Equatable { var ch: Character = " "; var fg: UInt8 = 250; var bg: UInt8 = 16; var bold = false }

/// Colours are chosen as xterm 256-colour indexes but sent as exact 24-bit RGB, so a terminal's own theme
/// (light themes remap the palette) can't change them: black stays black.
var rgbTable: [String] = (0..<256).map { n -> String in
    let v: (Int, Int, Int)
    if n < 16 {
        let base = [(0, 0, 0), (128, 0, 0), (0, 128, 0), (128, 128, 0), (0, 0, 128), (128, 0, 128), (0, 128, 128), (192, 192, 192),
                    (128, 128, 128), (255, 0, 0), (0, 255, 0), (255, 255, 0), (0, 0, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255)]
        v = base[n]
    } else if n >= 232 {
        let g = 8 + (n - 232) * 10
        v = (g, g, g)
    } else {
        let c = n - 16
        let f = { (x: Int) in x == 0 ? 0 : 55 + x * 40 }
        v = (f(c / 36), f((c / 6) % 6), f(c % 6))
    }
    return "\(v.0);\(v.1);\(v.2)"
}
var screenBackground = "\u{1B}[48;2;0;0;0m"
var lightTheme = false

/// Mono: black on off-white (default), or `--dark` for white on black. Greys run between the two.
func applyTheme(light: Bool) {
    lightTheme = light
    let paper = light ? (246, 245, 241) : (0, 0, 0)
    let ink = light ? (12, 12, 12) : (255, 255, 255)
    func str(_ c: (Int, Int, Int)) -> String { "\(c.0);\(c.1);\(c.2)" }
    func mix(_ u: Double) -> (Int, Int, Int) {
        (Int(Double(paper.0) + Double(ink.0 - paper.0) * u), Int(Double(paper.1) + Double(ink.1 - paper.1) * u),
         Int(Double(paper.2) + Double(ink.2 - paper.2) * u))
    }
    for n in 232...255 { rgbTable[n] = str(mix(0.05 + 0.95 * Double(n - 232) / 23)) }
    rgbTable[16] = str(paper)
    screenBackground = "\u{1B}[48;2;\(str(paper))m"
}

final class Canvas {
    let w = 80, h = 24
    var cells = [Cell](repeating: Cell(), count: 80 * 24)
    func clear() { for i in cells.indices { cells[i] = Cell() } }
    func put(_ x: Int, _ y: Int, _ ch: Character, _ fg: UInt8, bg: UInt8 = 16, bold: Bool = false) {
        guard x >= 0, y >= 0, x < w, y < h else { return }
        cells[y * w + x] = Cell(ch: ch, fg: fg, bg: bg, bold: bold)
    }
    func text(_ x: Int, _ y: Int, _ s: String, _ fg: UInt8, bg: UInt8 = 16, bold: Bool = false) {
        var i = x
        for c in s { put(i, y, c, fg, bg: bg, bold: bold); i += 1 }
    }
    func centered(_ y: Int, _ s: String, _ fg: UInt8, bold: Bool = false) { text((w - s.count) / 2, y, s, fg, bold: bold) }
    /// What the terminal is showing now, to send only the cells that changed.
    var shown: [Cell]?
    func changes(originX: Int, originY: Int) -> String {
        var s = ""
        var pen: Cell?
        var writeAt = -1
        for i in 0..<(w * h) {
            let c = cells[i]
            if let shown, shown[i] == c { continue }
            if writeAt != i { s += "\u{1B}[\(originY + i / w + 1);\(originX + i % w + 1)H" }
            if pen == nil || pen!.bold != c.bold { s += c.bold ? "\u{1B}[1m" : "\u{1B}[22m" }
            if pen == nil || pen!.fg != c.fg { s += "\u{1B}[38;2;\(rgbTable[Int(c.fg)])m" }
            if pen == nil || pen!.bg != c.bg { s += "\u{1B}[48;2;\(rgbTable[Int(c.bg)])m" }
            s.append(c.ch)
            pen = c
            writeAt = (i % w == w - 1) ? -1 : i + 1
        }
        shown = cells
        return s.isEmpty ? "" : s + "\u{1B}[0m"
    }

}

// MARK: - Look
// Every screen: "a90.com presents", the slanted ASCII NO SPEAKER logo with "trackpad" under it, the current part's
// visual, a status bar (part, motor frequency, speaker state) and a scroller. Black on off-white by default.

let inkC: UInt8 = 255, bodyC: UInt8 = 251, midC: UInt8 = 247, dimC: UInt8 = 243, ruleC: UInt8 = 240, faintC: UInt8 = 236
let paperC: UInt8 = 16

func typed(_ s: String, since: Double, cps: Double, at t: Double) -> String { String(s.prefix(max(0, Int((t - since) * cps)))) }
func dots(_ label: String, _ value: String, width: Int) -> String {
    label + " " + String(repeating: ".", count: max(1, width - label.count - value.count - 2)) + " "
}

// ASCII lettering: thin slanted strokes that look right at any line spacing.
let asciiLogo = [
    "    _   __ ____      _____  ____   ______ ___     __ __  ______ ____",
    "   / | / // __ \\    / ___/ / __ \\ / ____//   |   / //_/ / ____// __ \\",
    "  /  |/ // / / /    \\__ \\ / /_/ // __/  / /| |  / ,<   / __/  / /_/ /",
    " / /|  // /_/ /    ___/ // ____// /___ / ___ | / /| | / /___ / _, _/",
    "/_/ |_/ \\____/    /____//_/    /_____//_/  |_|/_/ |_|/_____//_/ |_|",
]
let logoWidth = asciiLogo.map(\.count).max() ?? 0
let slantGlyphs: [Character: [String]] = [
    "0": ["   ____ ", "  / __ \\", " / / / /", "/ /_/ / ", "\\____/  "],
    "1": ["   ___", "  <  /", "  / / ", " / /  ", "/_/   "],
    "2": ["   ___ ", "  |__ \\", "  __/ /", " / __/ ", "/____/ "],
    "3": ["   _____", "  |__  /", "   /_ < ", " ___/ / ", "/____/  "],
    "4": ["   __ __", "  / // /", " / // /_", "/__  __/", "  /_/   "],
    "5": ["    ______", "   / ____/", "  /___ \\  ", " ____/ /  ", "/_____/   "],
    "6": ["   _____", "  / ___/", " / __ \\ ", "/ /_/ / ", "\\____/  "],
    "7": [" _____", "/__  /", "  / / ", " / /  ", "/_/   "],
    "8": ["   ____ ", "  ( __ )", " / __  |", "/ /_/ / ", "\\____/  "],
    "9": ["   ____ ", "  / __ \\", " / /_/ /", " \\__, / ", "/____/  "],
    "H": ["    __  __", "   / / / /", "  / /_/ / ", " / __  /  ", "/_/ /_/   "],
    "z": ["      ", " ____ ", "/_  / ", " / /_ ", "/___/ "],
    " ": ["   ", "   ", "   ", "   ", "   "],
]
/// The lockup: NO SPEAKER, a row of air, then a rule as wide as the logo with the description on the left and
/// "trackpad" on the right:  ─  haptic voice synthesis  ───────  trackpad  ─
let logoTag = "trackpad"
let logoTagColumn = logoWidth - 3 - logoTag.count
func logoLockup() -> [String] { asciiLogo + ["", String(repeating: " ", count: logoTagColumn) + logoTag] }
func drawLogo(_ cv: Canvas, y: Int) {
    let x0 = (80 - logoWidth) / 2
    for (i, line) in asciiLogo.enumerated() { cv.text(x0, y + i, line, inkC, bold: true) }
    let row = y + asciiLogo.count + 1
    for x in x0..<(x0 + logoWidth) { cv.put(x, row, "─", dimC) }
    cv.text(x0 + 1, row, "  haptic voice synthesis  ", midC)
    cv.text(x0 + logoTagColumn - 2, row, "  " + logoTag + "  ", inkC, bold: true)
}
func drawSlant(_ cv: Canvas, _ text: String, y: Int, color: UInt8 = inkC) {
    var rows = [String](repeating: "", count: 5)
    for ch in text { let g = slantGlyphs[ch] ?? slantGlyphs[" "]!; for r in 0..<5 { rows[r] += g[r] } }
    let w = rows.map(\.count).max() ?? 0
    for (i, line) in rows.enumerated() {
        for (j, ch) in line.enumerated() where ch != " " { cv.put((80 - w) / 2 + j, y + i, ch, color, bold: true) }
    }
}
/// Classic ASCII shading, light to dense.
let ramp: [Character] = [" ", ".", ":", "-", "=", "+", "*", "#", "%", "@"]
func shade(_ v: Double) -> Character { ramp[max(0, min(ramp.count - 1, Int(v * Double(ramp.count - 1) + 0.5)))] }
/// "[=======>        ]" style bar, inside the given width (brackets included).
func asciiBar(_ v: Double, width: Int) -> String {
    let inner = width - 2, fill = Int(max(0, min(1, v)) * Double(inner))
    return "[" + String(repeating: "=", count: max(0, fill - 1)) + (fill > 0 ? ">" : "") + String(repeating: " ", count: inner - fill) + "]"
}

/// A silver shimmer travelling along `i` (no colour).
let silver: [UInt8] = [245, 246, 247, 248, 249, 250, 251, 252, 253, 254, 255, 255, 254, 253, 252, 251, 250, 249, 248, 247, 246]
func shimmer(_ i: Int) -> UInt8 { silver[((i % silver.count) + silver.count) % silver.count] }

let scrollText = "      ·  a90.com presents  NO SPEAKER  ·    the trackpad has no speaker. every sound you hear is its haptic motor, driven through MultitouchSupport, a private macOS framework.    range: 100 to 4000 vibrations per second.    voice: two formants, retriggered on every pitch beat.    thanks for listening.    a90.com    "

// Screen memory owned by the render thread.
var rollHistory = [Int](repeating: -1, count: 62)
var midiRollCols = [[UInt8]](repeating: [UInt8](repeating: 0, count: 6), count: 62)
var trail: [(x: Double, y: Double)] = []
func remember(_ s: LiveState, _ t: Double) {
    rollHistory.removeFirst(); rollHistory.append(s.scene == .sing && t - s.lastPlay < 0.1 ? s.noteRow : -1)
    if s.scene == .midi && !s.midiPaused {
        var col = [UInt8](repeating: 0, count: 6)
        let span = max(1, s.midiMaxNote - s.midiMinNote)
        let primaryCh = s.midiChannels.first ?? 0
        for item in s.midiActiveNotes {
            let clamped = max(s.midiMinNote, min(s.midiMaxNote, item.note))
            let norm = Double(clamped - s.midiMinNote) / Double(span)
            let row = max(0, min(5, 5 - Int((norm * 5.0).rounded())))
            let bit: UInt8 = item.channel == primaryCh ? 1 : 2
            col[row] |= bit
        }
        midiRollCols.removeFirst()
        midiRollCols.append(col)
    }
    if s.scene == .touch, s.touchDown { trail.append((s.touchX, s.touchY)); if trail.count > 14 { trail.removeFirst() } }
}

func draw(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.clear()
    // "a90.com presents", framed by rules.
    let presents = "a90.com presents"
    let width = logoWidth, side = (width - presents.count - 4) / 2
    let header = String(repeating: "─", count: side) + "  " + presents + "  " + String(repeating: "─", count: width - presents.count - 4 - side)
    cv.centered(0, header, dimC)
    cv.text((80 - header.count) / 2 + side + 2, 0, presents, bodyC, bold: true)
    drawLogo(cv, y: 2)
    if s.scene == .intro { drawSplash(cv, s, t); return }


    switch s.scene {
    case .heart: drawHeart(cv, s, t)
    case .sweep: drawSweep(cv, s, t)
    case .talk: drawTalk(cv, s, t)
    case .sing: drawSing(cv, s, t)
    case .beat, .rap: drawBeat(cv, s, t)
    case .yourTurn: drawYourTurn(cv, s, t)
    case .touch: drawTouch(cv, s, t)
    case .say: drawSay(cv, s, t)
    case .outro: drawOutro(cv, s, t)
    case .midi: drawMidi(cv, s, t)
    default: break
    }

    // Status bar: the part, the motor, and the proof.
    let badge = s.scene == .midi ? " MIDI " : String(format: " %02d/%02d ", s.part, partCount)
    let statusLabel = s.scene == .midi ? (s.midiPaused ? "PAUSED" : s.midiRepeat ? "LOOP" : "SINGING") : s.partName
    cv.text(1, 21, badge, paperC, bg: inkC, bold: true)
    cv.text(1 + badge.count + 1, 21, statusLabel, inkC, bold: true)
    let active = t - s.lastPlay < 0.08
    cv.text(24, 21, "motor", dimC)
    cv.text(30, 21, active ? String(format: "%4.0f hz", s.hz) : "idle", active ? inkC : dimC, bold: active)
    cv.text(38, 21, asciiBar(active ? s.level : 0, width: 10), bodyC)
    if let muted = s.muted {
        let chip = muted ? " SPEAKERS MUTED " : " SPEAKERS ON · MUTE "
        let blink = !muted && Int(t * 2.5) % 2 == 0
        cv.text(79 - chip.count, 21, chip, blink ? inkC : paperC, bg: blink ? faintC : inkC, bold: true)
    }
    cv.text(2, 22, s.scene == .midi ? "space pause · r repeat · q quit" : "space skip · q end", faintC)
    // Scroller.
    let chars = Array(scrollText)
    for x in 0..<80 {
        let c = chars[(x + marquee) % chars.count]
        cv.put(x, 23, c, shimmer((x + marquee) / 2), bold: true)
    }
}

func drawSplash(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let x = 10, done = s.stepDone
    cv.text(x, 11, "$", midC); cv.text(x + 2, 11, typed("./nospeaker", since: s.started, cps: 30, at: t), inkC, bold: true)
    func line(_ y: Int, _ label: String, _ value: String) {
        let d = dots(label, value, width: 56)
        cv.text(x + 2, y, d, midC); cv.text(x + 2 + d.count, y, value, inkC, bold: true)
    }
    if done >= 1 { line(12, "loading the trackpad's haptics", mt != nil ? "ok" : "missing") }
    if done >= 2 { line(13, preferExternal ? "connecting to the external trackpad" : motorBuiltIn ? "connecting to the built-in trackpad" : "connecting to the trackpad", "ready") }
    if done >= 2 {
        let total = max(1, s.stepTotal - 2), voices = max(0, min(total, done - 2))
        if voices < total {
            let width = 28, fill = Int(Double(width) * Double(voices) / Double(total))
            let barText = String(repeating: "=", count: max(0, fill - 1)) + (fill > 0 ? ">" : "") + String(repeating: " ", count: width - fill)
            cv.text(x + 2, 14, "preparing the voice [\(barText)] \(voices)/\(total) " + ["|", "/", "-", "\\"][Int(t * 10) % 4], bodyC)
        } else {
            line(14, "preparing the voice", "ready")
        }
    }
    drawProof(cv, s, t, y: 17)
    cv.centered(19, "keep your hands off the trackpad until the end", dimC)
    let ready = s.stepTotal > 0 && done >= s.stepTotal
    cv.centered(22, ready && s.muted != true ? "space to start anyway  ·  q end" : "space skip  ·  q end", dimC)
}

/// The proof, as an inverted banner: muted, or a blinking reminder to mute.
func drawProof(_ cv: Canvas, _ s: LiveState, _ t: Double, y: Int) {
    guard let muted = s.muted else { return }
    let text = "   " + (muted ? "SPEAKERS MUTED  ·  EVERY SOUND YOU HEAR IS THE TRACKPAD" : "SPEAKERS ARE ON  ·  MUTE YOUR MAC FIRST") + "   "
    let blink = !muted && Int(t * 2.5) % 2 == 0
    cv.text((80 - text.count) / 2, y, text, blink ? inkC : paperC, bg: blink ? faintC : inkC, bold: true)
}

let heartArt = [",d88b.d88b,", "88888888888", "`Y8888888Y'", "  `Y888Y'", "    `Y'"]
func drawHeart(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let pulse = max(0, 1 - (t - s.lastPlay) / 0.35) * s.level
    let shades: [UInt8] = [236, 238, 240, 243, 246, 249, 252, 255]
    let color = shades[min(shades.count - 1, Int(pulse * Double(shades.count - 1) + 0.5))]
    for (y, row) in heartArt.enumerated() { cv.text(34, 11 + y, row, color, bold: pulse > 0.3) }
    cv.centered(19, "waking up the motor", pulse > 0.3 ? inkC : dimC, bold: pulse > 0.3)
}

func xForHz(_ f: Double) -> Int { 3 + Int(log(max(100, min(4000, f)) / 100) / log(40) * 73) }

func drawSweep(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let f = t - s.lastPlay < 0.1 ? s.hz : 0
    drawSlant(cv, f > 0 ? String(Int(f)) + " Hz" : "100 Hz", y: 10)
    // A live wave: more cycles as the pitch climbs.
    let levels: [Character] = ["_", ".", "-", "~", "^"]
    let cycles = 1 + 22 * log(max(100, f) / 100) / log(40)
    for x in 0..<76 {
        let v = f > 0 ? sin(2 * .pi * cycles * Double(x) / 76 - t * 12) : 0
        cv.put(2 + x, 16, f > 0 ? levels[min(4, Int((v + 1) / 2 * 4.99))] : "-", f > 0 ? shimmer(x / 3 + Int(t * 10)) : faintC, bold: true)
    }
    // Ruler, 100 Hz to 4 kHz (log), with a marker.
    for x in 3...76 { cv.put(x, 18, "-", faintC) }
    for (mark, name) in [(100.0, "100"), (250, "250"), (500, "500"), (1000, "1k"), (2000, "2k"), (4000, "4k")] {
        let x = xForHz(mark)
        cv.put(x, 18, "+", dimC)
        cv.text(max(2, x - name.count / 2), 19, name, midC)
    }
    if f > 0 { cv.put(xForHz(f), 17, "v", inkC, bold: true) }
}

func drawCaption(_ cv: Canvas, _ s: LiveState, _ t: Double, y: Int) {
    let progress = min(1, (t - s.captionStart) / max(0.2, s.captionDur) * 1.15)
    let shown = String(s.caption.prefix(Int(Double(s.caption.count) * progress)))
    // A blinking caret while it types; the closing quote once the line is done.
    let caret = progress >= 1 ? "”" : Int(t * 3) % 2 == 0 ? "█" : " "
    var lines: [String] = [], line = ""
    for word in shown.split(separator: " ", omittingEmptySubsequences: false) {
        if line.count + word.count + 1 > 64 { lines.append(line); line = String(word) } else { line += line.isEmpty ? String(word) : " " + word }
    }
    lines.append(line + caret)
    // Quotes hug the words on both ends: “like this”.
    let shown2 = Array(lines.suffix(2))
    for (i, l) in shown2.enumerated() {
        if i == 0 && lines.count <= 2 { cv.text(7, y, "“", midC, bold: true) }
        cv.text(8, y + i, l, inkC, bold: true)
    }
}

func meter(_ cv: Canvas, y: Int, label: String, value: Double, lo: Double, hi: Double) {
    cv.text(6, y, label, inkC, bold: true)
    let v = value > 0 ? (value - lo) / (hi - lo) : 0
    cv.text(10, y, asciiBar(v, width: 46), bodyC)
    cv.text(57, y, value > 0 ? String(format: "%5.0f hz", value) : "    -   ", value > 0 ? inkC : dimC)
}

func drawTalk(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.text(6, 10, "▸ SPEAKING", inkC, bold: true)
    drawCaption(cv, s, t, y: 11)
    let on = t - s.lastPlay < 0.08
    meter(cv, y: 14, label: "F0", value: on ? s.f0 : 0, lo: 60, hi: 260)
    meter(cv, y: 15, label: "F1", value: on ? s.f1 : 0, lo: 150, hi: 1000)
    meter(cv, y: 16, label: "F2", value: on ? s.f2 : 0, lo: 600, hi: 2800)
    // The two formants as peaks on a log frequency strip.
    for x in 3...76 {
        let fx = 100 * pow(40, Double(x - 3) / 73)
        var v = 0.0
        if on {
            for (f, a) in [(s.f1, 1.0), (s.f2, 0.8)] where f > 0 { v += a * exp(-pow(log(fx / f) / 0.12, 2)) }
            v *= s.level
        }
        let c = shade(min(1, v))
        cv.put(x, 18, c == " " ? "." : c, c == " " ? faintC : inkC)
        cv.put(x, 19, "-", faintC)
    }
    cv.text(3, 20, "100", dimC); cv.text(xForHz(1000) - 1, 20, "1k", dimC); cv.text(74, 20, "4k", dimC)
    cv.text(25, 20, "two tones, one motor, no speaker", midC)
}

func drawSing(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    for (i, n) in rollNotes.enumerated() {
        let y = 10 + i
        cv.text(2, y, n, s.noteRow == i ? inkC : dimC, bold: s.noteRow == i)
        for x in 6..<68 { cv.put(x, y, "·", faintC) }
    }
    for (k, row) in rollHistory.enumerated() where row >= 0 {
        let isNow = k == rollHistory.count - 1
        cv.put(6 + k, 10 + row, isNow ? "o" : "=", isNow ? inkC : shimmer(k / 3), bold: true)
    }
    cv.text(70, 11, "»", inkC, bold: true)
    cv.text(72, 11, s.noteRow >= 0 ? s.noteName : "", inkC, bold: true)
    if s.noteRow >= 0 { cv.text(70, 12, String(format: "%4.0fhz", s.hz), midC) }
    cv.centered(17, "an original hook in the motor's loudest, cleanest octave", bodyC)
    cv.centered(18, "scoops · glides · vibrato", dimC)
}

func drawBeat(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let pads: [(String, Double)] = [("KICK", s.kick), ("SNARE", s.snare), ("HAT", s.hat)]
    let rapping = s.scene == .rap
    let top = 10, height = 3
    for (i, p) in pads.enumerated() {
        let x0 = 4 + i * 25, w = 22
        let hot = t - p.1 < 0.13
        for y in top..<(top + height) {
            for x in x0..<(x0 + w) {
                let edgeY = y == top || y == top + height - 1, edgeX = x == x0 || x == x0 + w - 1
                let ch: Character = edgeY && edgeX ? "+" : edgeY ? "-" : edgeX ? "|" : " "
                cv.put(x, y, ch, hot ? paperC : ruleC, bg: hot ? inkC : paperC)
            }
        }
        cv.text(x0 + (w - p.0.count) / 2, top + 1, p.0, hot ? paperC : bodyC, bg: hot ? inkC : paperC, bold: true)
    }
    // Step sequencer.
    let lanes = [("K", "X.........X..x.."), ("S", "....X.......X..."), ("H", "x.x.x.x.x.x.xxx.")]
    let ly = 14
    for (j, lane) in lanes.enumerated() {
        cv.text(8, ly + j, lane.0, inkC, bold: true)
        for (i, ch) in lane.1.enumerated() {
            let x = 11 + i * 4
            let isStep = i == s.step
            let filled = ch != "."
            cv.text(x - 1, ly + j, filled ? " x " : " . ", isStep ? paperC : filled ? inkC : dimC, bg: isStep ? (filled ? inkC : midC) : paperC, bold: filled)
        }
    }
    if rapping {
        drawCaption(cv, s, t, y: 18)
    } else {
        cv.centered(19, String(format: "%.0f bpm  ·  bar %d/%d  ·  kick, snare, hats and bass from one motor", s.bpm, s.bar + 1, s.bars), midC)
    }
}

func drawYourTurn(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.centered(11, "Y O U R   T U R N", inkC, bold: true)
    drawCaption(cv, s, t, y: 14)
    cv.centered(18, "in a moment you'll play it with your finger", midC)
}

func drawTouch(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let x0 = 3, y0 = 10, w = 38, h = 11
    let edge: UInt8 = s.touchDown ? inkC : dimC
    cv.text(x0, y0, "╭" + String(repeating: "─", count: w - 2) + "╮", edge)
    for y in (y0 + 1)..<(y0 + h - 1) { cv.put(x0, y, "│", edge); cv.put(x0 + w - 1, y, "│", edge) }
    cv.text(x0, y0 + h - 1, "╰" + String(repeating: "─", count: w - 2) + "╯", edge)
    let names = ["G5", "A5", "B5", "C6", "E6", "F6", "G6", "A6", "B6", "C7"]
    for (i, n) in names.enumerated() where i % 3 == 0 { cv.text(x0 + 2 + i * 34 / names.count, y0 + h - 2, n, ruleC) }
    for (k, p) in trail.enumerated() {
        let px = x0 + 1 + Int(p.x * Double(w - 3)), py = y0 + 1 + Int((1 - p.y) * Double(h - 3))
        let isNow = k == trail.count - 1 && s.touchDown
        cv.put(px, py, isNow ? "@" : "o", isNow ? inkC : shimmer(k), bold: true)
    }
    let rx = 45
    if s.touchMissed {
        cv.text(rx, 12, "no touch, skipping", dimC)
    } else if !s.touchSeen {
        let blink = Int(t * 3) % 2 == 0
        cv.text(rx, 11, "▶ PUT A FINGER ON", blink ? inkC : midC, bold: true)
        cv.text(rx, 12, "  THE TRACKPAD", blink ? inkC : midC, bold: true)
        cv.text(rx, 14, "glide lightly, no need to click", midC)
        cv.text(rx, 16, String(format: "waiting %.0fs", max(0, s.touchWaitUntil - t)), dimC)
    } else {
        cv.text(rx, 10, "TOUCH TO PLAY", inkC, bold: true)
        cv.text(rx, 12, "slide left/right   pitch", bodyC)
        cv.text(rx, 13, "move up            vibrato", bodyC)
        cv.text(rx, 14, "glide lightly, don't click", dimC)
        let on = s.touchDown && t - s.lastPlay < 0.08
        cv.text(rx, 16, "note", dimC); cv.text(rx + 6, 16, on ? s.noteName : "-", inkC, bold: true)
        cv.text(rx + 12, 16, on ? String(format: "%4.0f hz", s.hz) : "", midC)
        cv.text(rx, 17, asciiBar(on ? s.level : 0, width: 22), bodyC)
        let left = max(0, s.touchEnds - t)
        cv.text(rx, 19, asciiBar(left / 12, width: 22), inkC)
        cv.text(rx + 22, 19, String(format: "%2.0fs", left), dimC)
    }
}

func drawSay(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    cv.text(6, 10, "▸ SAY ANYTHING", inkC, bold: true)
    cv.text(6, 11, "type something and press return. it'll say it.", midC)
    // The input box.
    let w = 68, x0 = 6
    cv.text(x0, 12, "+" + String(repeating: "-", count: w - 2) + "+", s.inputActive ? bodyC : ruleC)
    cv.text(x0, 13, "|", s.inputActive ? bodyC : ruleC); cv.text(x0 + w - 1, 13, "|", s.inputActive ? bodyC : ruleC)
    cv.text(x0, 14, "+" + String(repeating: "-", count: w - 2) + "+", s.inputActive ? bodyC : ruleC)
    if s.inputActive {
        let caret = Int(t * 2.5) % 2 == 0 ? "_" : " "
        let shown = String(s.inputText.suffix(w - 6))
        cv.text(x0 + 2, 13, ">", midC)
        cv.text(x0 + 4, 13, shown + caret, inkC, bold: true)
        if s.inputText.isEmpty {
            cv.text(x0 + 6, 13, "try: " + saySuggestion(at: t), dimC)
            cv.text(x0 + w - 3 - 13, 13, "tab to use it", faintC)
        }
    }
    switch s.sayStatus {
    case "preparing":
        cv.text(6, 16, "preparing the voice " + ["|", "/", "-", "\\"][Int(t * 10) % 4], midC)
    case "speaking":
        drawCaption(cv, s, t, y: 16)
    default:
        if s.sayCount > 0 { cv.text(6, 16, "type another one, or finish below", midC) }
    }
    let finish = "when you're done, press  ESC  to see the credits"
    cv.text(6, 19, finish, inkC, bold: true)
    if let r = finish.range(of: " ESC ") {
        cv.text(6 + finish.distance(from: finish.startIndex, to: r.lowerBound), 19, " ESC ", paperC, bg: inkC, bold: true)
    }
    cv.text(6 + finish.count + 2, 19, "· return says it", dimC)
}

func drawOutro(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    let rows: [(String, String)] = [
        ("code · sound · design", "a90"), ("web", "a90.com"),
        ("speakers used", "0"), ("vibrations", NumberFormatter.localizedString(from: NSNumber(value: s.actuations), number: .decimal)),
        ("runtime", String(format: "%.1f s", t - s.started)),
    ]
    cv.centered(10, "C R E D I T S", inkC, bold: true)
    for (i, r) in rows.enumerated() {
        let d = dots(r.0, r.1, width: 52)
        cv.text(14, 12 + i, d, dimC)
        cv.text(14 + d.count, 12 + i, r.1, inkC, bold: true)
    }
    if s.waitingForKey {
        let line = "follow @codycollier for more  ·  press  F  to open"
        let x = (80 - line.count) / 2
        cv.text(x, 18, line, inkC, bold: true)
        if let f = line.range(of: " F ") {
            cv.text(x + line.distance(from: line.startIndex, to: f.lowerBound), 18, " F ", paperC, bg: inkC, bold: true)
        }
        if t - s.followOpenedAt < 2.5 {
            cv.centered(19, "opened x.com/codycollier in your browser", bodyC)
        } else {
            let blink = Int(t * 2) % 2 == 0
            cv.centered(19, "any other key exits", blink ? midC : dimC)
        }
    } else {
        cv.centered(19, "thanks for listening", dimC)
    }
}

func drawMidi(_ cv: Canvas, _ s: LiveState, _ t: Double) {
    // Row 10: title on left, BPM / channels / mode flags on right.
    var tags: [String] = [String(format: "%.0fbpm", s.midiBpm)]
    if s.midiChannels.count <= 4 {
        tags.append("ch " + s.midiChannels.map(String.init).joined(separator: ","))
    } else {
        tags.append("ch all(\(s.midiChannels.count))")
    }
    if s.midiTranspose != 0 { tags.append((s.midiTranspose > 0 ? "+\(s.midiTranspose)" : "\(s.midiTranspose)") + "st") }
    if s.midiPoly { tags.append("poly") }
    if s.midiVelocity { tags.append("vel") }
    let meta = tags.joined(separator: " · ")
    let maxTitleLen = max(8, 72 - meta.count)
    let titleText = s.midiTitle.count > maxTitleLen ? String(s.midiTitle.prefix(maxTitleLen - 1)) + "…" : s.midiTitle
    cv.text(2, 10, "▸ " + titleText, inkC, bold: true)
    cv.text(max(2, 78 - meta.count), 10, meta, midC)

    // Rows 11..16: 6-row x 62-col live scrolling piano roll + channel readout.
    let span = max(1, s.midiMaxNote - s.midiMinNote)
    for r in 0..<6 {
        let y = 11 + r
        let pitch = s.midiMaxNote - Int((Double(r) / 5.0 * Double(span)).rounded())
        cv.text(2, y, String(midiNoteName(pitch).prefix(4)), dimC)
        for k in 0..<62 {
            let mask = midiRollCols[k][r]
            if mask == 0 {
                cv.put(6 + k, y, "·", faintC)
            } else {
                let isNow = k == 61 && !s.midiPaused && t - s.lastPlay < 0.12
                let ch: Character
                if mask == 3 { ch = isNow ? "@" : "#" }
                else if mask == 1 { ch = isNow ? "o" : "=" }
                else { ch = isNow ? "*" : "-" }
                let color: UInt8 = isNow ? inkC : (mask == 2 ? bodyC : shimmer(k / 3))
                cv.put(6 + k, y, ch, color, bold: isNow || mask != 2)
            }
        }
    }

    let displayChannels: [Int]
    if s.midiChannels.count <= 3 {
        displayChannels = s.midiChannels
    } else {
        let active = s.midiChannels.filter { s.midiChannelNotes[$0] != nil }
        let idle = s.midiChannels.filter { s.midiChannelNotes[$0] == nil }
        displayChannels = Array((active + idle).prefix(3))
    }
    for (i, ch) in displayChannels.enumerated() {
        let y = 11 + i * 2
        if let info = s.midiChannelNotes[ch] {
            cv.text(70, y, "\(ch):", dimC)
            cv.text(73, y, String(midiNoteName(info.note).prefix(4)), inkC, bold: true)
            cv.text(70, y + 1, String(format: "%4.0fhz", info.hz), midC)
        } else {
            cv.text(70, y, "\(ch): --", faintC)
        }
    }

    // Row 18: playback progress bar.
    let dur = max(0.001, s.midiDuration)
    let frac = min(1.0, max(0.0, s.midiElapsed / dur))
    let tCur = formatTime(s.midiElapsed)
    let tTot = formatTime(s.midiDuration)
    var stateTag = ""
    if s.midiPaused {
        stateTag = "  PAUSED"
    } else if s.midiRepeat {
        stateTag = s.midiLoopCount > 1 ? "  LOOP #\(s.midiLoopCount)" : "  LOOP"
    }
    let barW = max(16, 76 - tCur.count - 1 - 1 - tTot.count - stateTag.count)
    cv.text(2, 18, tCur, bodyC)
    cv.text(2 + tCur.count + 1, 18, asciiBar(frac, width: barW), inkC)
    let totX = 2 + tCur.count + 1 + barW + 1
    cv.text(totX, 18, tTot, dimC)
    if !stateTag.isEmpty {
        cv.text(totX + tTot.count, 18, stateTag, inkC, bold: true)
    }

    // Row 19: Steam Controller Singer style active channel summary.
    func channelSummary(_ ch: Int, role: String) -> String {
        if let info = s.midiChannelNotes[ch] {
            let rawName = midiNoteName(info.note)
            let padded = rawName + String(repeating: " ", count: max(0, 4 - rawName.count))
            return "ch \(ch) (\(role))  \(padded) \(String(format: "%4.0f hz", info.hz))"
        }
        return "ch \(ch) (\(role))  --      -   "
    }
    if s.midiChannels.count == 2 {
        let line = channelSummary(s.midiChannels[0], role: "right") + "   ·   " + channelSummary(s.midiChannels[1], role: "left")
        cv.centered(19, line, bodyC)
    } else if s.midiChannels.count == 1 {
        let c0 = s.midiChannels[0]
        if let info = s.midiChannelNotes[c0] {
            let rawName = midiNoteName(info.note)
            let padded = rawName + String(repeating: " ", count: max(0, 4 - rawName.count))
            cv.centered(19, "ch \(c0)  \(padded)  \(String(format: "%4.0f hz", info.hz))", bodyC)
        } else {
            cv.centered(19, "ch \(c0)  --", dimC)
        }
    } else {
        if s.midiActiveNotes.isEmpty {
            cv.centered(19, "waiting for notes…", dimC)
        } else {
            let list = s.midiActiveNotes.prefix(6).map { "ch\($0.channel):\(midiNoteName($0.note))" }.joined(separator: "  ")
            cv.centered(19, String(list.prefix(76)), bodyC)
        }
    }

    // Row 20: subtle hint or channel fallback notice.
    if s.muted == false {
        cv.centered(20, "mute your mac to hear only the trackpad", midC)
    } else if !s.midiInfo.isEmpty {
        cv.centered(20, String(s.midiInfo.prefix(76)), dimC)
    } else {
        cv.centered(20, "steam controller singer mode · trackpad haptics", dimC)
    }
}

var renderRunning = false
/// The scroller's position: one character per step, stepped by the frame clock so every step is even.
var marquee = 0
var lastMutePoll = -9.0
func startRenderer() {
    renderRunning = true
    let th = Thread {
        let cv = Canvas()
        var lastSize = (w: 0, h: 0)
        var frameCount = 0
        var next = now()
        while renderRunning {
            let t = now()
            frameCount += 1
            let s = snapshot()
            // Screen memory: piano roll and touch trail.
            remember(s, t)
            if t - lastMutePoll > 0.5 { lastMutePoll = t; let m = speakersMuted(); live { $0.muted = m } }
            let size = terminalSize()
            var prefix = ""
            if size != lastSize { prefix = fillScreen(); lastSize = size; cv.shown = nil }
            draw(cv, s, t)
            let frame = prefix + cv.changes(originX: max(0, (size.w - 80) / 2), originY: max(0, (size.h - 24) / 2))
            if !frame.isEmpty { out(frame) }
            // A steady frame clock: 24 fps while playing (the scroller steps every other frame, 12 chars/s),
            // 8 fps while waiting on the credits (one step a frame).
            let period = s.waitingForKey ? 0.125 : 1.0 / 24
            if s.waitingForKey || frameCount % 2 == 0 { marquee += 1 }
            next += period
            let wait = next - now()
            if wait > 0 { usleep(useconds_t(wait * 1e6)) } else { next = now() }
        }
    }
    th.qualityOfService = .userInitiated
    th.start()
}
func stopRenderer() { renderRunning = false; usleep(60_000) }

/// True when a byte is ready on stdin within `ms` milliseconds.
func waitForInput(ms: Int) -> Bool {
    var fds = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    return poll(&fds, 1, Int32(ms)) > 0
}

func startKeys() {
    let th = Thread {
        var c: UInt8 = 0
        while !stopRequested {
            guard read(STDIN_FILENO, &c, 1) == 1 else { usleep(10_000); continue }
            // Typing a line for it to say: every key is text, except return, backspace, tab and esc.
            if snapshot().inputActive {
                if c == 27 {
                    if waitForInput(ms: 30) {   // a sequence (scroll, arrow): drop it
                        var b: UInt8 = 0, first = true
                        while waitForInput(ms: 30), read(STDIN_FILENO, &b, 1) == 1 {
                            if first { first = false; if b == UInt8(ascii: "[") || b == UInt8(ascii: "O") { continue } }
                            if (0x40...0x7E).contains(b) { break }
                        }
                    } else {
                        live { $0.inputDone = true }
                    }
                } else if c == 13 || c == 10 {
                    live { $0.inputSubmitted = true }
                } else if c == 9 {
                    let suggestion = saySuggestion(at: now())
                    live { if $0.inputText.isEmpty { $0.inputText = suggestion } }
                } else if c == 127 || c == 8 {
                    live { if !$0.inputText.isEmpty { $0.inputText.removeLast() } }
                } else if (32...126).contains(c) {
                    let ch = Character(UnicodeScalar(c))
                    live { if $0.inputText.count < 70 { $0.inputText.append(ch) } }
                }
                continue
            }
            if c == 27 {
                // Esc alone quits; Esc followed quickly by "[" or "O" is a sequence (a scroll, a click, an
                // arrow key): read it to its end and ignore it.
                guard waitForInput(ms: 30) else {
                    if snapshot().scene == .midi { stopRequested = true } else { requestEnd() }
                    continue
                }
                var next: UInt8 = 0
                guard read(STDIN_FILENO, &next, 1) == 1 else { continue }
                if next == UInt8(ascii: "[") || next == UInt8(ascii: "O") {
                    var b: UInt8 = 0
                    while waitForInput(ms: 30), read(STDIN_FILENO, &b, 1) == 1 { if (0x40...0x7E).contains(b) { break } }
                }
                continue
            }
            if snapshot().scene == .midi {
                if c == UInt8(ascii: "q") || c == UInt8(ascii: "Q") { stopRequested = true }
                else if c == UInt8(ascii: " ") { live { $0.midiPaused.toggle() } }
                else if c == UInt8(ascii: "r") || c == UInt8(ascii: "R") { live { $0.midiRepeat.toggle() } }
                continue
            }
            // On the credits, F opens the X profile and stays put; any other key exits.
            if c == UInt8(ascii: "f") || c == UInt8(ascii: "F"), snapshot().waitingForKey {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["https://x.com/codycollier"]
                try? p.run()
                let at = now()
                live { $0.followOpenedAt = at }
                continue
            }
            keyPressed = true
            if c == UInt8(ascii: "q") || c == UInt8(ascii: "Q") { requestEnd() }
            if c == UInt8(ascii: " ") || c == UInt8(ascii: "s") { skipRequested = true }
        }
    }
    th.start()
}

// MARK: - The show

func show(visuals: Bool) {
    let say = { (s: String) in if !visuals { print(s) } }
    live { $0.started = now() }
    if visuals { takeTerminal(); startKeys(); startRenderer() }
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)

    // 1. Intro: what's about to happen, while the voice is prepared (a real loading bar).
    enter(.intro, 1, "LOADING")
    say("a90.com presents NO SPEAKER. Your trackpad doesn't have one. In a moment it's going to talk.")
    let introStart = now()
    let rapLine = "No speaker. No wires. Just a motor and a beat."
    let turnLine = "Your turn. Be gentle."
    let byeLine = "Okay. Back to clicking."
    let greeting = greetingLine()
    let phrases = [greeting, rapLine, turnLine, byeLine]
    let steps = 2 + phrases.count
    func progress(_ done: Int, _ label: String) {
        live { $0.stepDone = done; $0.stepTotal = steps }
    }
    progress(0, "opening MultitouchSupport.framework")
    pause(0.6)
    progress(1, "connecting to the trackpad")
    pause(0.5)
    var voices: [String: [Frame]] = [:]
    for (i, line) in phrases.enumerated() where !stopRequested {
        progress(2 + i, "preparing the voice \(i + 1)/\(phrases.count)")
        voices[line] = render(line)
    }
    progress(steps, "ready")
    pause(max(0.6, 4.0 - (now() - introStart)))
    // The proof is the point: hold here until the speakers are muted (space starts anyway; 15 s at most).
    if visuals {
        let holdUntil = now() + 15
        while speakersMuted() == false && !interrupted() && now() < holdUntil { usleep(100_000) }
        if speakersMuted() == true { live { $0.muted = true }; pause(1.2) }
        skipRequested = false
    }

    // 2. It wakes up: a heartbeat, no words yet.
    if !stopRequested && !jumpToCredits { enter(.heart, 2, "WAKING UP"); pause(0.3); heartbeat() }
    // 3. Its first words: hello, who it is, what it knows (the reveal).
    if !stopRequested && !jumpToCredits { enter(.talk, 3, "FIRST WORDS"); say("“\(greeting)”"); pause(0.4); talk(voices[greeting]!, text: greeting); pause(0.9) }
    // 4. How: the sweep.
    if !stopRequested && !jumpToCredits { enter(.sweep, 4, "SWEEP"); say("sweep 100 Hz → 4 kHz"); pause(0.3); sweep(); pause(0.4) }
    // 5. Melody.
    if !stopRequested && !jumpToCredits { enter(.sing, 5, "MELODY"); say("♪ melody"); pause(0.4); sing(); pause(0.5) }
    // 6. Beat, then the rap over it.
    if !stopRequested && !jumpToCredits {
        enter(.beat, 6, "BEAT"); say("beat · then rap: “\(rapLine)”")
        groove(bars: 4, rapBar: 2, rap: voices[rapLine]!, rapText: rapLine); pause(0.5)
    }
    // 7. Your turn.
    if !stopRequested && !jumpToCredits { enter(.yourTurn, 7, "YOUR TURN"); say("“\(turnLine)”"); pause(0.3); talk(voices[turnLine]!, text: turnLine); pause(0.4) }
    // 8. Touch to play.
    if !stopRequested && !jumpToCredits { enter(.touch, 8, "TOUCH TO PLAY"); say("touch the trackpad: slide for pitch (12 s)"); touchToPlay() }
    // 9. Say anything (only with the screen: it needs typing).
    if !stopRequested && !jumpToCredits && visuals { enter(.say, 9, "SAY ANYTHING"); sayAnything() }
    // 10. Outro.
    if !stopRequested {
        jumpToCredits = false
        inCredits = true
        enter(.outro, 10, "OUTRO")
        talk(voices[byeLine] ?? render(byeLine), text: byeLine)
        live { $0.scene = .outro }
        sparkle()
        if visuals {
            keyPressed = false
            live { $0.waitingForKey = true }
            while !keyPressed && !stopRequested { usleep(20_000) }
        } else {
            pause(1.0)
        }
    }

    let s = snapshot()
    if visuals { stopRenderer(); restoreTerminal() }
    signOff(seconds: Int(now() - s.started), actuations: s.actuations)
}

func signOff(seconds: Int, actuations: Int) {
    // The sign-off: the logo stays in their terminal as a souvenir, with what to run next.
    // Plain bold and dim only, so it reads in any terminal theme.
    let esc = "\u{1B}["
    let vibrations = NumberFormatter.localizedString(from: NSNumber(value: actuations), number: .decimal)
    var me = CommandLine.arguments[0].contains("/") ? CommandLine.arguments[0] : "nospeaker"
    let home = NSHomeDirectory()
    if me.hasPrefix(home + "/") { me = "~" + me.dropFirst(home.count) }
    print("")
    let lockup = logoLockup()
    for (i, line) in lockup.enumerated() { print("  " + (i < asciiLogo.count ? "\(esc)1m" : "\(esc)2m") + line + "\(esc)0m") }
    print("")
    print("  \(esc)1m\(seconds / 60):" + String(format: "%02d", seconds % 60) + "\(esc)0m  ·  \(esc)1m\(vibrations)\(esc)0m vibrations  ·  \(esc)1m0\(esc)0m speakers used")
    print("  more        \(esc)1mx.com/codycollier\(esc)0m")
    print("  play again  \(esc)2m\(me)\(esc)0m")
    print("  say a line  \(esc)2m\(me) \"hello there\"\(esc)0m")
    print("")
}

// MARK: - Main

var args = Array(CommandLine.arguments.dropFirst())
/// The value after `flag` (and removes both), or nil if the flag isn't there. A flag with no value is a mistake.
func option(_ flag: String, example: String, allowNegative: Bool = false) -> String? {
    guard let i = args.firstIndex(of: flag) else { return nil }
    guard i + 1 < args.count else { usageError("\(flag) needs a value, like: \(flag) \(example)") }
    let next = args[i + 1]
    if next.hasPrefix("-") && !(allowNegative && Int(next) != nil) {
        usageError("\(flag) needs a value, like: \(flag) \(example)")
    }
    args.removeSubrange(i...(i + 1))
    return next
}
func flag(_ f: String) -> Bool { if let i = args.firstIndex(of: f) { args.remove(at: i); return true }; return false }

if flag("--help") || flag("-h") {
    print("""
    NO SPEAKER · a90.com presents
    Your MacBook's trackpad has no speaker. This makes it talk anyway, through its haptic motor.

      nospeaker                         the show (space skips a part, q goes to the end)
      nospeaker "any words"             just say something
      nospeaker --sweep                 a rising tone, 100 Hz to 4 kHz
      nospeaker --midi song.mid         play a MIDI file like Steam Controller Singer
      --channels 0,1                    MIDI channels to play (default 0,1, or "all")
      --transpose -12                   shift pitch in semitones (-48 to 48)
      --velocity                        scale strength by MIDI note velocity
      --poly                            allow chords within each channel (default mono)
      --repeat, -r                      loop the MIDI file until stopped
      --voice Daniel                    any voice from `say -v '?'`
      --dark                            white on black instead of black on white
      --plain                           no visuals
      --external                        play through an external Magic Trackpad

    Mute your Mac: it still talks. Put it on a table, and keep your hands off the trackpad until it asks.
    a90.com · x.com/codycollier
    """)
    exit(0)
}

voiceName = option("--voice", example: "Daniel")
if let v = voiceName, !voiceExists(v) {
    fail("There's no voice called \"\(v)\" on this Mac.\nList the voices you have with: say -v '?'", headline: "nospeaker can't use that voice.", code: 64)
}
let midiPath = option("--midi", example: "song.mid")
let channelsRaw = option("--channels", example: "0,1")
let transposeRaw = option("--transpose", example: "-12", allowNegative: true)
let midiVelocity = flag("--velocity")
let midiPoly = flag("--poly")
let midiRepeat = [flag("--repeat"), flag("-r")].contains(true)

applyTheme(light: !flag("--dark"))
let plain = flag("--plain")
let wantsSweep = flag("--sweep")
preferExternal = flag("--external")
if let unknown = args.first(where: { $0.hasPrefix("-") }) { usageError("\"\(unknown)\" isn't an option.") }

if midiPath == nil && (channelsRaw != nil || transposeRaw != nil || midiVelocity || midiPoly || midiRepeat) {
    usageError("--channels, --transpose, --velocity, --poly, and --repeat require --midi <file>.")
}

var midiSong: MidiSong? = nil
var midiOptions: MidiPlaybackOptions? = nil
if let midiPath {
    if wantsSweep || !args.isEmpty {
        usageError("--midi can't be combined with --sweep or spoken text.")
    }
    var requestedChannels: [Int]? = nil
    if let channelsRaw {
        guard let parsed = parseChannelSpec(channelsRaw) else {
            usageError("--channels must be \"all\" or comma-separated MIDI channels 0–15, like: --channels 0,1")
        }
        requestedChannels = parsed
    }
    var midiTranspose = 0
    if let transposeRaw {
        guard let n = Int(transposeRaw), (-48...48).contains(n) else {
            usageError("--transpose must be a semitone offset between -48 and 48, like: --transpose -12")
        }
        midiTranspose = n
    }

    let parsedSong: MidiSong
    do {
        parsedSong = try parseMidiFile(at: midiPath)
    } catch MidiParseError.unreadable(let msg) {
        fail("Couldn't read \"\(midiPath)\": \(msg)", headline: "nospeaker couldn't open that MIDI file.")
    } catch MidiParseError.invalidHeader {
        fail("\"\(midiPath)\" isn't a valid Standard MIDI File (expected MThd header).", headline: "nospeaker couldn't read that MIDI file.")
    } catch MidiParseError.truncated {
        fail("\"\(midiPath)\" appears incomplete or corrupted.", headline: "nospeaker couldn't read that MIDI file.")
    } catch MidiParseError.empty {
        fail("\"\(midiPath)\" doesn't contain any playable MIDI notes.", headline: "nospeaker found nothing to play.")
    } catch {
        fail("Unexpected error reading \"\(midiPath)\": \(error)", headline: "nospeaker couldn't read that MIDI file.")
    }

    let (resolvedChannels, fallbackNote) = resolveMidiChannels(parsedSong, requested: requestedChannels)
    let playableCount = parsedSong.notes.reduce(0) { $0 + (resolvedChannels.contains($1.channel) ? 1 : 0) }
    if playableCount == 0 {
        let populated = (0..<16).filter { parsedSong.channelCounts[$0] > 0 }.map(String.init)
        let available = populated.isEmpty ? "none" : populated.joined(separator: ", ")
        let chList = resolvedChannels.map(String.init).joined(separator: ", ")
        fail("No notes found on channel(s) \(chList).\nChannels with notes in this file: \(available).", headline: "nospeaker found nothing to play on those channels.")
    }

    midiSong = parsedSong
    midiOptions = MidiPlaybackOptions(
        channels: resolvedChannels,
        fallbackNote: fallbackNote,
        transpose: midiTranspose,
        useVelocity: midiVelocity,
        polyphonic: midiPoly,
        repeatSong: midiRepeat
    )
}

if midiPath != nil {
    signal(SIGINT) { _ in stopRequested = true }
} else {
    signal(SIGINT) { _ in requestEnd() }
}
signal(SIGTERM) { _ in stopRequested = true }
atexit { restoreTerminal() }

motor = openMotor()
motorPointer = Unmanaged.passUnretained(motor! as AnyObject).toOpaque()

if let midiPath, let midiSong, let midiOptions {
    let interactive = isatty(STDOUT_FILENO) == 1 && isatty(STDIN_FILENO) == 1
    let size = terminalSize()
    let visuals = !plain && interactive && size.w >= 80 && size.h >= 24
    playMidi(midiSong, path: midiPath, options: midiOptions, visuals: visuals)
} else if wantsSweep || !args.isEmpty {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    if wantsSweep { print("sweeping 100 Hz → 4 kHz…"); sweep(seconds: 5) }
    if !args.isEmpty {
        let text = args.joined(separator: " ")
        let frames = render(text)
        print("trackpad: “\(text)”")
        talk(frames, text: text)
    }
} else {
    let interactive = isatty(STDOUT_FILENO) == 1 && isatty(STDIN_FILENO) == 1
    // Too small a window: say so, and start by itself as soon as it's big enough.
    if !plain && interactive {
        var size = terminalSize()
        if size.w < 80 || size.h < 24 {
            print("\n  nospeaker needs a slightly bigger window: at least 80 × 24.")
            print("  Drag the window's corner to make it bigger, and it starts by itself.  (ctrl-c to stop)\n")
            while (size.w < 80 || size.h < 24) && !stopRequested && !jumpToCredits {
                usleep(200_000)
                size = terminalSize()
            }
            if stopRequested || jumpToCredits { exit(0) }
        }
    }
    let size = terminalSize()
    let visuals = !plain && interactive && size.w >= 80 && size.h >= 24
    show(visuals: visuals)
}
usleep(120_000)
if let motor { _ = actuatorClose?(motor) }
