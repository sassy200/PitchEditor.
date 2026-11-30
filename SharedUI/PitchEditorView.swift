import SwiftUI
import UIKit
import QuartzCore

// =====================================================================================
// MARK: - Layout and theme
// =====================================================================================

enum Metrics {
    static let rulerH: CGFloat = 30
    static let gutterW: CGFloat = 46
    static let laneH: CGFloat = 44
}

enum Theme {
    static let bg = Color(red: 0.075, green: 0.078, blue: 0.09)
    static let rowWhite = Color(red: 0.118, green: 0.122, blue: 0.138)
    static let rowBlack = Color(red: 0.088, green: 0.092, blue: 0.104)
    static let ruler = Color(red: 0.14, green: 0.145, blue: 0.165)
    static let lane = Color(red: 0.06, green: 0.062, blue: 0.072)
    static let grid = Color.white.opacity(0.06)
    static let gridStrong = Color.white.opacity(0.16)
    static let accent = Color(red: 0.30, green: 0.62, blue: 1.0)
    static let harmony = Color(red: 0.72, green: 0.45, blue: 0.96)
    static let bass = Color(red: 0.20, green: 0.78, blue: 0.70)
    static let perc = Color(red: 1.0, green: 0.62, blue: 0.25)
    static let loop = Color(red: 0.30, green: 0.85, blue: 0.45)
}

// =====================================================================================
// MARK: - Small types
// =====================================================================================

enum EditTool: Int, CaseIterable, Identifiable {
    case pitch = 1, vibrato, drift, formant, volume, deEss, split
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .pitch: return "Pitch"
        case .vibrato: return "Vibrato"
        case .drift: return "Drift"
        case .formant: return "Formant"
        case .volume: return "Volume"
        case .deEss: return "De-Ess"
        case .split: return "Split"
        }
    }
    var icon: String {
        switch self {
        case .pitch: return "arrow.up.and.down"
        case .vibrato: return "waveform.path"
        case .drift: return "chart.xyaxis.line"
        case .formant: return "slider.vertical.3"
        case .volume: return "speaker.wave.2"
        case .deEss: return "wind"
        case .split: return "scissors"
        }
    }
}

enum HitZone: Equatable {
    case none, ruler, loopStart, loopEnd
    case body(Int), leftEdge(Int), rightEdge(Int), fadeIn(Int), fadeOut(Int)

    var blobId: Int? {
        switch self {
        case .body(let i), .leftEdge(let i), .rightEdge(let i), .fadeIn(let i), .fadeOut(let i): return i
        default: return nil
        }
    }
}

enum ReadoutKind: CaseIterable {
    case note, cents, formant, gain, deEss
    var title: String {
        switch self {
        case .note: return "NOTE"
        case .cents: return "CENTS"
        case .formant: return "FORMANT"
        case .gain: return "GAIN"
        case .deEss: return "DE-ESS"
        }
    }
}

enum HarmonyKind { case third, fifth, octave }
enum KeyAction { case tool(EditTool), undo, redo, selectAll, mute, nudge(Float), audition }

/// Redraw trigger for the Canvas only. Observed solely by the canvas view.
final class CanvasState: ObservableObject {
    @Published var tick = 0
    @Published var isLive = false
    func redraw() { tick &+= 1 }
}

/// Swift-side drawing cache for one blob (converted once per model change, never per frame).
struct BlobVis {
    var id = 0
    var start: Int64 = 0
    var end: Int64 = 0
    var f0: [Float] = []
    var slow: [Float] = []
    var peaks: [Float] = []
    var f0Start: Int64 = 0
    var hop = 0.005

    static func make(_ b: NoteBlobModel) -> BlobVis {
        var v = BlobVis()
        v.id = b.blobId
        v.start = b.startSample
        v.end = b.endSample
        let f0 = b.f0Points.map { $0.floatValue }
        v.f0 = f0
        v.peaks = b.waveformPeaks.map { $0.floatValue }
        v.f0Start = b.f0StartSample
        v.hop = b.f0HopSeconds
        let n = f0.count
        let halfWin = max(1, Int(0.09 / max(1e-4, b.f0HopSeconds)))
        var cum = [Double](repeating: 0, count: n + 1)
        var cnt = [Int](repeating: 0, count: n + 1)
        for i in 0..<n {
            let ok = f0[i] >= 0
            cum[i + 1] = cum[i] + (ok ? Double(f0[i]) : 0)
            cnt[i + 1] = cnt[i] + (ok ? 1 : 0)
        }
        var slow = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let lo = max(0, i - halfWin), hi = min(n, i + halfWin + 1)
            let c = cnt[hi] - cnt[lo]
            slow[i] = c > 0 ? Float((cum[hi] - cum[lo]) / Double(c)) : f0[i]
        }
        v.slow = slow
        return v
    }
}

private struct DragState {
    var zone: HitZone
    var start: CGPoint
    var moved = false
    var began = false
    var nudge = false
    var ids: [Int] = []
    var originals: [Int: NoteBlobModel] = [:]
    var marqueeBase: Set<Int> = []
    var anchorSample: Int64 = 0
}

func clampD(_ v: Double, _ lo: Double, _ hi: Double) -> Double { v < lo ? lo : (v > hi ? hi : v) }

// Selector-based calls keep these two call sites independent of Obj-C -> Swift label importing.
extension PitchEngineBridge {
    func glue(_ a: Int, with b: Int) -> Int {
        let sel = NSSelectorFromString("glueBlob:withBlob:")
        typealias Fn = @convention(c) (AnyObject, Selector, Int, Int) -> Int
        let imp: IMP = method(for: sel)
        return unsafeBitCast(imp, to: Fn.self)(self, sel, a, b)
    }

    func duplicateHarmony(_ id: Int, shift: Float) -> Int {
        let sel = NSSelectorFromString("duplicateBlobAsHarmony:semitoneShift:")
        typealias Fn = @convention(c) (AnyObject, Selector, Int, Float) -> Int
        let imp: IMP = method(for: sel)
        return unsafeBitCast(imp, to: Fn.self)(self, sel, id, shift)
    }

    func setTiming(_ id: Int, offset: Int64, stretch: Float, undo: Bool) -> Bool {
        let sel = NSSelectorFromString("setBlobTimingWithId:timeOffsetSamples:stretchRatio:registerUndo:")
        typealias Fn = @convention(c) (AnyObject, Selector, Int, Int64, Float, Bool) -> Bool
        let imp: IMP = method(for: sel)
        return unsafeBitCast(imp, to: Fn.self)(self, sel, id, offset, stretch, undo)
    }
}

// =====================================================================================
// MARK: - Model
// =====================================================================================

final class PitchEditorModel: ObservableObject {

    let bridge: PitchEngineBridge
    let canvas = CanvasState()

    // Published UI state
    @Published var tool: EditTool = .pitch
    @Published var selection: Set<Int> = []
    @Published var snapMode = 0
    @Published var keyRoot = 0
    @Published var keyMinor = false
    @Published var algorithm = 0
    @Published var armed = false
    @Published var canUndo = false
    @Published var canRedo = false
    @Published var bypass = false
    @Published var showTune = false
    @Published var confirmClear = false
    @Published var contextBlobId: Int? = nil
    @Published var toast: String? = nil
    @Published var pendingAlgorithm: Int? = nil
    @Published var tuneCenter = 100.0
    @Published var tuneDrift = 0.0
    @Published var tuneQuantize = 0.0

    // Plain state (read by the Canvas, never published)
    var blobs: [NoteBlobModel] = []
    var vis: [Int: BlobVis] = [:]
    var globalPeaks: [Float] = []
    var ghostMidi: [Float] = []
    var ghostHop = 0.005
    var sr = 48_000.0
    var peakBucket = 480
    var hover: HitZone = .none
    var marquee: CGRect? = nil
    var canvasSize = CGSize(width: 800, height: 400)

    // View transform
    var pxPerSec = 120.0
    var scrollSec = -0.1
    var pxPerSemi = 20.0
    var topMidi = 78.0

    private var drag: DragState?
    private var timer: Timer?
    private var lastRevision: UInt32 = 0
    private var lastPlayhead: Int64 = -1
    private var transportMoving = false
    private var sawCapturing = false
    private var pendingFit = false
    private var didFit = false
    private var lastPush = 0.0
    private var contextSample: Int64 = 0
    var quantizeBeatFraction = 0.5

    static let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    init(bridge: PitchEngineBridge) {
        self.bridge = bridge
        algorithm = bridge.algorithm
    }

    // MARK: Lifecycle

    func start() {
        bridge.stateChangedHandler = { [weak self] in self?.reload() }
        reload()
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.1
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        canvas.isLive = false
    }

    /// 4 Hz housekeeping. It republishes only when something changed, so an idle editor costs 0% GPU.
    private func tick() {
        if bridge.consumeAutoStop() {
            bridge.stopCapture()
            armed = false
            sawCapturing = false
            showToast("30 s limit reached. Analyzing…")
        }
        let capturing = bridge.isCapturing
        if capturing { sawCapturing = true } else if armed && sawCapturing { armed = false; sawCapturing = false }
        let ph = bridge.playheadSample
        transportMoving = (ph != lastPlayhead) && (bridge.isPlaying || bridge.isAuditioning || capturing)
        lastPlayhead = ph
        let live = capturing || transportMoving || drag != nil
        if canvas.isLive != live {
            canvas.isLive = live
            if !live { canvas.redraw() }
        }
        if bridge.modelRevision != lastRevision && drag == nil { reload() }
        if bypass != bridge.bypass { bypass = bridge.bypass }
    }

    private func refreshLive() {
        let live = drag != nil || bridge.isCapturing || transportMoving
        if canvas.isLive != live { canvas.isLive = live }
    }

    func reload() {
        sr = max(8000, bridge.sampleRate)
        peakBucket = max(1, min(2048, Int((sr / 100).rounded())))
        let models = bridge.blobModels(withContours: true)
        blobs = models
        var newVis: [Int: BlobVis] = [:]
        for b in models {
            if let old = vis[b.blobId], old.start == b.startSample, old.end == b.endSample,
               old.f0.count == b.f0Points.count, old.peaks.count == b.waveformPeaks.count {
                newVis[b.blobId] = old
            } else {
                newVis[b.blobId] = BlobVis.make(b)
            }
        }
        vis = newVis
        let ids = Set(models.map { $0.blobId })
        let kept = selection.intersection(ids)
        if kept != selection { selection = kept }
        refreshPeaks()
        ghostMidi = bridge.ghostContourMidi.map { $0.floatValue }
        ghostHop = bridge.ghostHopSeconds
        canUndo = bridge.canUndo
        canRedo = bridge.canRedo
        snapMode = bridge.scaleMode
        keyRoot = bridge.scaleRoot
        keyMinor = bridge.scaleIsMinor
        bypass = bridge.bypass
        lastRevision = bridge.modelRevision
        if !models.isEmpty && !didFit { pendingFit = true; didFit = true }
        fitIfNeeded()
        objectWillChange.send()
        canvas.redraw()
    }

    func refreshPeaks() {
        let d = bridge.waveformPeaksData()
        globalPeaks = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    func showToast(_ s: String) {
        toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            if self?.toast == s { self?.toast = nil }
        }
    }

    // MARK: Geometry

    func px(_ sec: Double) -> CGFloat { Metrics.gutterW + CGFloat((sec - scrollSec) * pxPerSec) }
    func py(_ midi: Double) -> CGFloat { Metrics.rulerH + CGFloat((topMidi - midi) * pxPerSemi) }
    func secAt(x: CGFloat) -> Double { Double(x - Metrics.gutterW) / pxPerSec + scrollSec }
    func midiAt(y: CGFloat) -> Double { topMidi - Double(y - Metrics.rulerH) / pxPerSemi }
    func sampleAt(x: CGFloat) -> Int64 { Int64((secAt(x: x) * sr).rounded()) }

    func blob(_ id: Int) -> NoteBlobModel? { blobs.first { $0.blobId == id } }

    func baseCenter(_ b: NoteBlobModel) -> Double {
        let c = Double(b.centerMidi), t = Double(b.targetMidi)
        return c + (t - c) * Double(b.pitchCenterPercent) / 100
    }
    func effCenter(_ b: NoteBlobModel) -> Double { baseCenter(b) + Double(b.pitchOffsetSemitones) }
    func nomStart(_ b: NoteBlobModel) -> Int64 { b.startSample + b.timeOffsetSamples }
    func stretchOf(_ b: NoteBlobModel) -> Double { b.algorithm == 2 ? 1.0 : Double(b.stretchRatio) }
    func outLen(_ b: NoteBlobModel) -> Int64 {
        max(1, Int64((Double(b.endSample - b.startSample) * stretchOf(b)).rounded()))
    }

    func blobFrame(_ b: NoteBlobModel) -> CGRect {
        let x0 = px(Double(nomStart(b)) / sr)
        let x1 = px(Double(nomStart(b) + outLen(b)) / sr)
        let w = max(3, x1 - x0)
        if b.algorithm == 2 {
            let top = Metrics.rulerH + 14
            let bottom = canvasSize.height - Metrics.laneH - 14
            return CGRect(x: x0, y: top, width: w, height: max(20, bottom - top))
        }
        let h = CGFloat(max(12, pxPerSemi * 0.9))
        return CGRect(x: x0, y: py(effCenter(b)) - h / 2, width: w, height: h)
    }

    func hitTest(_ p: CGPoint) -> HitZone {
        if p.y < Metrics.rulerH {
            let ls = bridge.loopStartSample, le = bridge.loopEndSample
            if le > ls {
                if abs(p.x - px(Double(ls) / sr)) <= 8 { return .loopStart }
                if abs(p.x - px(Double(le) / sr)) <= 8 { return .loopEnd }
            }
            return p.x >= Metrics.gutterW ? .ruler : .none
        }
        guard p.x >= Metrics.gutterW else { return .none }
        for b in blobs.reversed() {
            let r = blobFrame(b)
            guard r.insetBy(dx: -8, dy: 0).contains(p) else { continue }
            let id = b.blobId
            let edge = min(8, r.width / 3)
            if p.y < r.minY + 10 && r.width > 28 {
                if p.x >= r.minX && p.x - r.minX < 14 { return .fadeIn(id) }
                if p.x <= r.maxX && r.maxX - p.x < 14 { return .fadeOut(id) }
            }
            if abs(p.x - r.minX) <= edge { return .leftEdge(id) }
            if abs(p.x - r.maxX) <= edge { return .rightEdge(id) }
            return .body(id)
        }
        return .none
    }

    func canvasSizeChanged(_ size: CGSize) {
        guard abs(size.width - canvasSize.width) > 0.5 || abs(size.height - canvasSize.height) > 0.5 else { return }
        canvasSize = size
        fitIfNeeded()
    }

    /// Called at the start of every Canvas frame. Plain mutations only, so nothing is republished.
    func prepareFrame(size: CGSize) {
        canvasSize = size
        if bridge.isCapturing { refreshPeaks() }
        if (bridge.isCapturing || transportMoving) && drag == nil {
            let ph = Double(bridge.playheadSample) / sr
            let visible = Double(size.width - Metrics.gutterW) / pxPerSec
            if ph > scrollSec + visible * 0.92 || ph < scrollSec { scrollSec = ph - visible * 0.08 }
        }
    }

    private func fitIfNeeded() {
        guard pendingFit, canvasSize.height > 120 else { return }
        pendingFit = false
        let pitches = blobs.filter { $0.algorithm != 2 }.map { effCenter($0) }.sorted()
        let capSec = Double(bridge.captureLengthSamples) / sr
        pxPerSec = clampD(Double(canvasSize.width - Metrics.gutterW - 20) / max(2, capSec), 30, 400)
        pxPerSemi = 20
        let visible = Double(canvasSize.height - Metrics.rulerH - Metrics.laneH) / pxPerSemi
        if !pitches.isEmpty { topMidi = pitches[pitches.count / 2] + visible / 2 }
        scrollSec = -0.1
        clampScroll()
    }

    func clampScroll() {
        let capSec = Double(bridge.captureLengthSamples) / sr
        scrollSec = clampD(scrollSec, -1, max(capSec, 4) + 2)
        topMidi = clampD(topMidi, 36, 120)
    }

    func zoom(by f: Double, anchorX: CGFloat? = nil) {
        let ax = anchorX ?? (Metrics.gutterW + (canvasSize.width - Metrics.gutterW) / 2)
        let anchorSec = secAt(x: ax)
        pxPerSec = clampD(pxPerSec * f, 8, 6000)
        scrollSec = anchorSec - Double(ax - Metrics.gutterW) / pxPerSec
        clampScroll()
        canvas.redraw()
    }

    func zoomVertical(by f: Double, anchorY: CGFloat) {
        let am = midiAt(y: anchorY)
        pxPerSemi = clampD(pxPerSemi * f, 8, 60)
        topMidi = am + Double(anchorY - Metrics.rulerH) / pxPerSemi
        clampScroll()
        canvas.redraw()
    }

    func scrollBy(dx: CGFloat, dy: CGFloat, flags: UIKeyModifierFlags, anchor: CGPoint) {
        if flags.contains(.command) {
            let f = exp(Double(dy) * 0.008)
            if flags.contains(.alternate) { zoomVertical(by: f, anchorY: anchor.y) }
            else { zoom(by: f, anchorX: anchor.x) }
            return
        }
        scrollSec -= Double(dx) / pxPerSec
        topMidi += Double(dy) / pxPerSemi
        clampScroll()
        canvas.redraw()
    }

    // MARK: Scale helpers

    var scaleMask: Int { keyMinor ? 0x5AD : 0xAB5 }
    func inScale(_ pc: Int) -> Bool { scaleMask & (1 << (((pc - keyRoot) % 12 + 12) % 12)) != 0 }

    func nearestValid(_ m: Double) -> Double { snapMode == 0 ? m.rounded() : bridge.snapMidi(m) }

    func diatonic(from midi: Double, degrees: Int) -> Float {
        guard snapMode == 2 else { return degrees == 2 ? 4 : 7 }
        let start = Int(midi.rounded())
        var count = 0, step = 0
        while count < degrees && step < 24 {
            step += 1
            if inScale(((start + step) % 12 + 12) % 12) { count += 1 }
        }
        return Float(step)
    }

    func noteName(_ midi: Double) -> String {
        let m = Int(midi.rounded())
        let pc = ((m % 12) + 12) % 12
        let oct = Int(floor(Double(m) / 12.0)) - 1
        return "\(Self.noteNames[pc])\(oct)"
    }

    func parseNote(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if let v = Double(t), v >= 0, v <= 127 { return v }
        let a = Array(t)
        guard let first = a.first else { return nil }
        let base: [String: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        guard let b = base[String(first).uppercased()] else { return nil }
        var i = 1, acc = 0
        if i < a.count, a[i] == "#" { acc = 1; i += 1 } else if i < a.count, a[i] == "b" { acc = -1; i += 1 }
        guard i < a.count, let oct = Int(String(a[i...])) else { return nil }
        return Double((oct + 1) * 12 + b + acc)
    }

    // MARK: Top-bar actions

    var algorithmName: String { ["Melodic", "Bass", "Percussive"][max(0, min(2, algorithm))] }
    var snapName: String { ["Free", "Chromatic", "Scale"][max(0, min(2, snapMode))] }
    var keyName: String { "\(Self.noteNames[keyRoot]) \(keyMinor ? "min" : "maj")" }

    func toggleCapture() {
        if armed {
            bridge.stopCapture()
            armed = false
            sawCapturing = false
        } else {
            bridge.algorithm = algorithm
            bridge.startCapture()
            armed = true
            sawCapturing = false
            selection = []
            scrollSec = -0.1
            didFit = false
        }
        refreshLive()
        reload()
    }

    func requestAlgorithm(_ a: Int) {
        if bridge.isCaptureLoaded && !armed { pendingAlgorithm = a }
        else { algorithm = a; bridge.algorithm = a }
    }

    func confirmAlgorithm() {
        guard let a = pendingAlgorithm else { return }
        pendingAlgorithm = nil
        algorithm = a
        didFit = false
        bridge.analyze(withAlgorithm: a) { [weak self] in self?.reload() }
    }

    func setSnap(_ mode: Int) {
        bridge.setScaleMode(mode, root: keyRoot, isMinor: keyMinor)
        reload()
    }

    func setKey(root: Int, minor: Bool) {
        bridge.setScaleMode(2, root: root, isMinor: minor)
        reload()
    }

    func autoDetect() {
        if bridge.autoDetectKey() { reload() } else { showToast("No pitched notes to analyze") }
    }

    func toggleBypass() {
        bridge.bypass = !bridge.bypass
        bypass = bridge.bypass
    }

    func clearAll() {
        bridge.clearAll()
        selection = []
        armed = false
        didFit = false
        reload()
    }

    func undo() { if bridge.undo() { reload() } }
    func redo() { if bridge.redo() { reload() } }

    func applyTune() {
        let nums = selection.map { NSNumber(value: $0) }
        if tuneCenter > 0 || tuneDrift > 0 {
            bridge.applyCorrectPitchMacro(toBlobIds: nums, centerPercent: Float(tuneCenter), driftPercent: Float(tuneDrift))
        }
        if tuneQuantize > 0 {
            let r = bridge.applyQuantizeTimeMacro(toBlobIds: nums, percent: Float(tuneQuantize),
                                                  beatFraction: quantizeBeatFraction)
            if r < 0 { showToast("Quantize would exceed 3 overlapping voices") }
        }
        showTune = false
        reload()
    }

    // MARK: Inspector readouts

    var primary: NoteBlobModel? { blobs.first { selection.contains($0.blobId) } }

    func readout(_ k: ReadoutKind) -> (text: String, enabled: Bool) {
        guard let b = primary else { return ("—", false) }
        let perc = b.algorithm == 2
        switch k {
        case .note: return perc ? ("—", false) : (noteName(effCenter(b)), true)
        case .cents:
            if perc { return ("—", false) }
            let e = effCenter(b)
            return (String(format: "%+.1f", (e - e.rounded()) * 100), true)
        case .formant: return perc ? ("—", false) : (String(format: "%+.1f st", b.formantShiftSemitones), true)
        case .gain: return (String(format: "%+.1f dB", b.gainDb), true)
        case .deEss: return perc ? ("—", false) : (String(format: "%+.1f dB", b.sibilanceGainDb), true)
        }
    }

    func commit(_ k: ReadoutKind, _ raw: String) {
        let ids = blobs.filter { selection.contains($0.blobId) }.map { $0.blobId }
        guard !ids.isEmpty else { return }
        let s = raw.trimmingCharacters(in: .whitespaces)
        switch k {
        case .note:
            guard let midi = parseNote(s) else { showToast("Enter a note such as A3 or C#4"); return }
            editParams(ids) { b in b.pitchOffsetSemitones = Float(clampD(midi - self.baseCenter(b), -48, 48)) }
        case .cents:
            guard let c = Double(s) else { showToast("Enter cents, for example +12"); return }
            editParams(ids) { b in
                let e = self.effCenter(b)
                let goal = e.rounded() + c / 100
                b.pitchOffsetSemitones = Float(clampD(Double(b.pitchOffsetSemitones) + goal - e, -48, 48))
            }
        case .formant:
            guard let v = Double(s) else { return }
            editParams(ids) { $0.formantShiftSemitones = Float(clampD(v, -12, 12)) }
        case .gain:
            guard let v = Double(s) else { return }
            editParams(ids) { $0.gainDb = Float(clampD(v, -60, 12)) }
        case .deEss:
            guard let v = Double(s) else { return }
            editParams(ids) { $0.sibilanceGainDb = Float(clampD(v, -24, 6)) }
        }
    }

    func badge(_ b: NoteBlobModel) -> String {
        switch tool {
        case .pitch:
            let e = effCenter(b)
            return "\(noteName(e)) " + String(format: "%+.0f¢", (e - e.rounded()) * 100)
        case .vibrato: return "Vib \(Int(b.vibratoDepthPercent))%"
        case .drift: return "Drift \(Int(b.pitchDriftPercent))%"
        case .formant: return String(format: "Fmt %+.1f st", b.formantShiftSemitones)
        case .volume: return String(format: "%+.1f dB", b.gainDb)
        case .deEss: return String(format: "De-ess %+.1f dB", b.sibilanceGainDb)
        case .split: return "Split"
        }
    }

    var statusText: String {
        let bpm = Int(max(20, bridge.tempoBPM).rounded())
        let head: String
        if armed { head = bridge.captureLengthSamples == 0 ? "Armed. Start playback in the host." : "Recording…" }
        else if selection.isEmpty { head = "No selection" }
        else { head = "\(selection.count) selected" }
        return "\(head)  ·  \(bpm) BPM"
    }

    // MARK: Editing helpers

    func editParams(_ ids: [Int], _ change: (NoteBlobModel) -> Void) {
        guard !ids.isEmpty else { return }
        bridge.beginEdit()   // one undo checkpoint for the whole operation
        for id in ids {
            if let b = blob(id) {
                change(b)
                bridge.setBlobParameters(b, registerUndo: false)
            }
        }
        reload()
    }

    func centerPitch(_ ids: [Int]) {
        editParams(ids) { b in
            let snapped = self.nearestValid(self.effCenter(b))
            b.pitchCenterPercent = 100
            b.pitchOffsetSemitones = Float(clampD(snapped - Double(b.targetMidi), -48, 48))
        }
    }

    func toggleMute(_ ids: [Int]) {
        guard let first = ids.first.flatMap({ blob($0) }) else { return }
        let v = !first.isMuted
        editParams(ids) { $0.isMuted = v }
    }

    func toggleAudition() {
        if bridge.isAuditioning { bridge.stopAudition(); return }
        if bridge.loopEnabled && bridge.loopEndSample > bridge.loopStartSample { bridge.auditionCycleRegion(); return }
        if let id = selection.min() { bridge.auditionBlob(id) }
    }

    func handleKey(_ a: KeyAction) {
        switch a {
        case .tool(let t): tool = t
        case .undo: undo()
        case .redo: redo()
        case .selectAll:
            selection = Set(blobs.map { $0.blobId })
            canvas.redraw()
        case .mute:
            let ids = selection.isEmpty ? (hover.blobId.map { [$0] } ?? []) : Array(selection)
            toggleMute(ids)
        case .nudge(let semis):
            editParams(Array(selection)) { b in
                b.pitchOffsetSemitones = Float(clampD(Double(b.pitchOffsetSemitones) + Double(semis), -48, 48))
            }
        case .audition: toggleAudition()
        }
    }

    // MARK: Context-menu actions

    var contextBlob: NoteBlobModel? { contextBlobId.flatMap { blob($0) } }
    var contextIsMuted: Bool { contextBlob?.isMuted ?? false }
    var contextIsSolo: Bool { contextBlob?.isSolo ?? false }
    var contextIsHarmony: Bool { (contextBlob?.harmonyParentId ?? -1) >= 0 }

    func ctxTargets() -> [Int] {
        guard let id = contextBlobId else { return [] }
        return selection.contains(id) ? blobs.filter { selection.contains($0.blobId) }.map { $0.blobId } : [id]
    }

    func noteContext(_ p: CGPoint) {
        let z = hitTest(p)
        if contextBlobId != z.blobId { contextBlobId = z.blobId }
        contextSample = sampleAt(x: p.x)
        if let id = z.blobId, !selection.contains(id) { selection = [id]; canvas.redraw() }
    }

    func ctxSplit() { if let id = contextBlobId { finishSplit(id, sample: contextSample) } }

    func finishSplit(_ id: Int, sample: Int64) {
        let r = bridge.splitBlob(id, atSample: sample)
        if r < 0 { showToast("Too close to the blob edge to split") } else { selection = [r] }
        reload()
    }

    func ctxGlue() {
        guard let id = contextBlobId, let i = blobs.firstIndex(where: { $0.blobId == id }) else { return }
        let me = blobs[i]
        guard let next = blobs[(i + 1)...].first(where: { $0.harmonyParentId < 0 && $0.algorithm == me.algorithm }) else {
            showToast("No next note to glue")
            return
        }
        let r = bridge.glue(id, with: next.blobId)
        if r < 0 { showToast("Cannot glue these notes") } else { selection = [r] }
        reload()
    }

    func ctxHarmony(_ k: HarmonyKind) {
        guard let b = contextBlob else { return }
        let eff = effCenter(b)
        let shift: Float
        switch k {
        case .third: shift = diatonic(from: eff, degrees: 2)
        case .fifth: shift = diatonic(from: eff, degrees: 4)
        case .octave: shift = 12
        }
        let r = bridge.duplicateHarmony(b.blobId, shift: shift)
        if r < 0 { showToast("Maximum of 3 overlapping voices") } else { selection = [r] }
        reload()
    }

    func ctxMute() { toggleMute(ctxTargets()) }

    func ctxSolo() {
        let ids = ctxTargets()
        guard let first = ids.first.flatMap({ blob($0) }) else { return }
        let v = !first.isSolo
        editParams(ids) { $0.isSolo = v }
    }

    func ctxCenter() { centerPitch(ctxTargets()) }

    func ctxReset() {
        for id in ctxTargets() { bridge.resetBlob(id) }
        reload()
    }

    func ctxAudition() { if let id = contextBlobId { bridge.auditionBlob(id) } }

    func ctxDeleteHarmony() {
        guard let id = contextBlobId else { return }
        if bridge.removeBlob(id) { selection.remove(id); reload() }
    }

    // MARK: Pointer input (called by the UIKit input layer)

    func snapSample(x: CGFloat, fine: Bool) -> Int64 {
        var s = Int64((secAt(x: x) * sr).rounded())
        if !fine {
            let beat = sr * 60 / max(20, bridge.tempoBPM)
            let origin = Double(bridge.captureOriginHostSample)
            s = Int64((((Double(s) + origin) / beat).rounded() * beat - origin).rounded())
        }
        return max(0, s)
    }

    func hoverMoved(_ p: CGPoint) {
        guard drag == nil else { return }
        let z = hitTest(p)
        if z != hover {
            hover = z
            if contextBlobId != z.blobId { contextBlobId = z.blobId }
            canvas.redraw()
        }
    }

    func hoverEnded() {
        if hover != .none { hover = .none; canvas.redraw() }
    }

    func pointerDown(_ p: CGPoint, flags: UIKeyModifierFlags, tapCount: Int) {
        let zone = hitTest(p)
        var d = DragState(zone: zone, start: p)
        d.nudge = flags.contains(.shift)
        if contextBlobId != zone.blobId { contextBlobId = zone.blobId }
        contextSample = sampleAt(x: p.x)

        switch zone {
        case .body(let id), .leftEdge(let id), .rightEdge(let id), .fadeIn(let id), .fadeOut(let id):
            if flags.contains(.command) {
                if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            } else if !selection.contains(id) {
                selection = [id]
            }
            var ids = [id]
            if case .body = zone {
                if tool == .split { finishSplit(id, sample: sampleAt(x: p.x)); return }
                bridge.auditionBlob(id)   // single click: immediate note audition
                if selection.contains(id) { ids = Array(selection) }
            }
            d.ids = ids
            for i in ids { if let b = blob(i) { d.originals[i] = b.copy() as? NoteBlobModel } }
        case .ruler:
            d.anchorSample = snapSample(x: p.x, fine: flags.contains(.alternate))
        case .none:
            d.marqueeBase = flags.contains(.command) ? selection : []
        default:
            break
        }
        drag = d
        canvas.isLive = true
        canvas.redraw()
    }

    func pointerMoved(_ p: CGPoint, flags: UIKeyModifierFlags) {
        guard var d = drag else { hoverMoved(p); return }
        let dx = Double(p.x - d.start.x), dy = Double(p.y - d.start.y)
        if !d.moved {
            if hypot(dx, dy) < 3 { return }
            d.moved = true
            switch d.zone {
            case .body, .leftEdge, .rightEdge, .fadeIn, .fadeOut:
                bridge.beginEdit()   // a single undo checkpoint per drag gesture
                d.began = true
            default: break
            }
        }
        let fine = flags.contains(.alternate)   // Option = ultra-fine 0.1 steps
        switch d.zone {
        case .body:
            if d.nudge { applyNudge(d, dx) } else { applyToolDrag(d, dy, fine) }
        case .leftEdge: applyEdge(d, dx, left: true)
        case .rightEdge: applyEdge(d, dx, left: false)
        case .fadeIn:
            for id in d.ids {
                guard let o = d.originals[id], let live = blob(id) else { continue }
                live.fadeInMs = Float(clampD(Double(o.fadeInMs) + dx / pxPerSec * 1000, 5, 500))
                bridge.setBlobParameters(live, registerUndo: false)
            }
        case .fadeOut:
            for id in d.ids {
                guard let o = d.originals[id], let live = blob(id) else { continue }
                live.fadeOutMs = Float(clampD(Double(o.fadeOutMs) - dx / pxPerSec * 1000, 5, 500))
                bridge.setBlobParameters(live, registerUndo: false)
            }
        case .ruler:
            let s = snapSample(x: p.x, fine: fine)
            bridge.setLoopStart(min(s, d.anchorSample), end: max(s, d.anchorSample), enabled: true)
        case .loopStart:
            let e = bridge.loopEndSample
            bridge.setLoopStart(min(snapSample(x: p.x, fine: fine), e - 1), end: e, enabled: true)
        case .loopEnd:
            let s = bridge.loopStartSample
            bridge.setLoopStart(s, end: max(snapSample(x: p.x, fine: fine), s + 1), enabled: true)
        case .none:
            let r = CGRect(x: min(d.start.x, p.x), y: min(d.start.y, p.y),
                           width: abs(p.x - d.start.x), height: abs(p.y - d.start.y))
            marquee = r
            var sel = d.marqueeBase
            for b in blobs where blobFrame(b).intersects(r) { sel.insert(b.blobId) }
            if sel != selection { selection = sel }
        }
        drag = d
        let now = CACurrentMediaTime()
        if now - lastPush > 0.05 { lastPush = now; objectWillChange.send() }
        canvas.redraw()
    }

    func pointerUp(_ p: CGPoint, flags: UIKeyModifierFlags, tapCount: Int) {
        guard let d = drag else { return }
        drag = nil
        marquee = nil
        if d.moved {
            if d.began { reload() } else { objectWillChange.send() }
        } else {
            switch d.zone {
            case .body(let id):
                if !flags.contains(.command) { selection = [id] }
                if tapCount >= 2 { centerPitch([id]) }   // double-click: Pitch Center 100%
            case .none:
                if !flags.contains(.command) { selection = []; bridge.stopAudition() }
            case .ruler:
                if tapCount >= 2 {
                    bridge.setLoopStart(bridge.loopStartSample, end: bridge.loopEndSample, enabled: !bridge.loopEnabled)
                }
            default: break
            }
            objectWillChange.send()
        }
        refreshLive()
        canvas.redraw()
    }

    func abortDrag() {
        guard let d = drag else { return }
        drag = nil
        marquee = nil
        if d.began { reload() }
        refreshLive()
        canvas.redraw()
    }

    private func applyToolDrag(_ d: DragState, _ dy: Double, _ fine: Bool) {
        let k = fine ? 0.1 : 1.0
        for id in d.ids {
            guard let o = d.originals[id], let live = blob(id) else { continue }
            let perc = o.algorithm == 2
            switch tool {
            case .pitch:
                if perc { continue }
                let delta = -dy / pxPerSemi * k
                var off: Double
                if snapMode != 0 && !fine {
                    let effStart = effCenter(o)
                    off = Double(o.pitchOffsetSemitones) + (nearestValid(effStart + delta) - effStart)
                } else {
                    let step = fine ? 0.1 : 1.0
                    off = Double(o.pitchOffsetSemitones) + ((delta * 100 / step).rounded() * step) / 100
                }
                live.pitchOffsetSemitones = Float(clampD(off, -48, 48))
            case .vibrato:
                if perc { continue }
                live.vibratoDepthPercent = Float(clampD(Double(o.vibratoDepthPercent) - dy * k, 0, 200))
            case .drift:
                if perc { continue }
                live.pitchDriftPercent = Float(clampD(Double(o.pitchDriftPercent) - dy * k, 0, 100))
            case .formant:
                if perc { continue }
                live.formantShiftSemitones = Float(clampD(Double(o.formantShiftSemitones) - dy / 10 * k, -12, 12))
            case .volume:
                live.gainDb = Float(clampD(Double(o.gainDb) - dy * 0.1 * k, -60, 12))
            case .deEss:
                if perc { continue }
                live.sibilanceGainDb = Float(clampD(Double(o.sibilanceGainDb) - dy * 0.1 * k, -24, 6))
            case .split:
                continue
            }
            bridge.setBlobParameters(live, registerUndo: false)
        }
    }

    private func applyNudge(_ d: DragState, _ dx: Double) {
        let dS = Int64((dx / pxPerSec * sr).rounded())
        for id in d.ids {
            guard let o = d.originals[id], let live = blob(id) else { continue }
            let off = o.timeOffsetSamples + dS
            if bridge.setTiming(id, offset: off, stretch: o.stretchRatio, undo: false) {
                live.timeOffsetSamples = off
            }
        }
    }

    private func applyEdge(_ d: DragState, _ dx: Double, left: Bool) {
        guard let id = d.ids.first, let o = d.originals[id], let live = blob(id) else { return }
        let dS = (dx / pxPerSec * sr).rounded()
        let srcLen = Double(o.endSample - o.startSample)
        var off = o.timeOffsetSamples
        var stretch = o.stretchRatio
        if o.algorithm == 2 {
            off += Int64(dS)   // percussive blobs: timing only
        } else {
            let out0 = srcLen * Double(o.stretchRatio)
            if left {
                let newOut = clampD(out0 - dS, srcLen * 0.25, srcLen * 4)
                off = o.timeOffsetSamples + Int64((out0 - newOut).rounded())
                stretch = Float(newOut / srcLen)
            } else {
                stretch = Float(clampD(out0 + dS, srcLen * 0.25, srcLen * 4) / srcLen)
            }
        }
        if bridge.setTiming(id, offset: off, stretch: stretch, undo: false) {
            live.timeOffsetSamples = off
            live.stretchRatio = stretch
        }
    }
}

// =====================================================================================
// MARK: - Canvas renderer (piano roll, grid, waveforms, curves, ghost, ruler)
// =====================================================================================

enum PitchRenderer {

    struct Tick { let x: CGFloat; let bar: Int; let beat: Int; let isBar: Bool }

    static func line(_ c: inout GraphicsContext, _ a: CGPoint, _ b: CGPoint, _ color: Color, _ w: CGFloat = 1) {
        var p = Path()
        p.move(to: a)
        p.addLine(to: b)
        c.stroke(p, with: .color(color), lineWidth: w)
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, m: PitchEditorModel) {
        let rulerH = Metrics.rulerH, gW = Metrics.gutterW, laneH = Metrics.laneH
        let noteBottom = size.height - laneH
        guard size.width > gW + 20, noteBottom > rulerH + 20 else { return }
        m.prepareFrame(size: size)

        ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Theme.bg))
        let noteArea = CGRect(x: gW, y: rulerH, width: size.width - gW, height: noteBottom - rulerH)
        var c = ctx
        c.clip(to: Path(noteArea))

        drawRows(&c, m, noteArea)
        let ticks = beatTicks(m, size)
        for t in ticks {
            line(&c, CGPoint(x: t.x, y: rulerH), CGPoint(x: t.x, y: noteBottom), t.isBar ? Theme.gridStrong : Theme.grid)
        }
        drawLoopRegion(&c, m, noteArea)
        drawGhost(&c, m, size)
        drawBlobs(&c, m, size)

        if m.bridge.isCaptureLoaded || m.bridge.isCapturing {
            let x = m.px(Double(m.bridge.playheadSample) / m.sr)
            if x >= gW && x <= size.width {
                line(&c, CGPoint(x: x, y: rulerH), CGPoint(x: x, y: noteBottom), .white.opacity(0.9), 1.5)
            }
        }
        if let r = m.marquee {
            c.fill(Path(r), with: .color(Theme.accent.opacity(0.14)))
            c.stroke(Path(r), with: .color(Theme.accent), lineWidth: 1)
        }

        drawLane(&ctx, m, size)
        drawRuler(&ctx, m, size, ticks)
        drawGutter(&ctx, m, size)
    }

    // MARK: Piano roll rows

    static func drawRows(_ c: inout GraphicsContext, _ m: PitchEditorModel, _ area: CGRect) {
        let hi = Int(ceil(m.midiAt(y: area.minY))), lo = Int(floor(m.midiAt(y: area.maxY)))
        guard hi >= lo else { return }
        for n in lo...hi {
            let yTop = m.py(Double(n) + 0.5), yBot = m.py(Double(n) - 0.5)
            let pc = ((n % 12) + 12) % 12
            let black = [1, 3, 6, 8, 10].contains(pc)
            let r = CGRect(x: area.minX, y: yTop, width: area.width, height: yBot - yTop)
            c.fill(Path(r), with: .color(black ? Theme.rowBlack : Theme.rowWhite))
            if m.snapMode == 2 && m.inScale(pc) { c.fill(Path(r), with: .color(Theme.accent.opacity(0.07))) }
            line(&c, CGPoint(x: area.minX, y: yBot), CGPoint(x: area.maxX, y: yBot), pc == 0 ? Theme.gridStrong : Theme.grid)
        }
    }

    static func beatTicks(_ m: PitchEditorModel, _ size: CGSize) -> [Tick] {
        let bpm = max(20, m.bridge.tempoBPM)
        let beatSec = 60 / bpm
        let origin = Double(m.bridge.captureOriginHostSample) / m.sr
        let t0 = m.scrollSec, t1 = m.secAt(x: size.width)
        let k0 = Int(floor((t0 + origin) / beatSec)), k1 = Int(ceil((t1 + origin) / beatSec))
        guard k1 >= k0, k1 - k0 < 6000 else { return [] }
        let beatPx = beatSec * m.pxPerSec
        var barStep = 1
        while Double(barStep) * 4 * beatPx < 30 && barStep < 4096 { barStep *= 2 }
        var out: [Tick] = []
        for k in k0...k1 {
            let beat = ((k % 4) + 4) % 4
            let bar = Int(floor(Double(k) / 4.0))
            if beat == 0 {
                if ((bar % barStep) + barStep) % barStep != 0 { continue }
            } else if barStep > 1 || beatPx < 14 {
                continue
            }
            out.append(Tick(x: m.px(Double(k) * beatSec - origin), bar: bar + 1, beat: beat + 1, isBar: beat == 0))
        }
        return out
    }

    static func drawLoopRegion(_ c: inout GraphicsContext, _ m: PitchEditorModel, _ area: CGRect) {
        let ls = m.bridge.loopStartSample, le = m.bridge.loopEndSample
        guard le > ls else { return }
        let x0 = m.px(Double(ls) / m.sr), x1 = m.px(Double(le) / m.sr)
        let r = CGRect(x: x0, y: area.minY, width: x1 - x0, height: area.height)
        c.fill(Path(r), with: .color(Theme.loop.opacity(m.bridge.loopEnabled ? 0.09 : 0.04)))
        line(&c, CGPoint(x: x0, y: area.minY), CGPoint(x: x0, y: area.maxY), Theme.loop.opacity(0.6))
        line(&c, CGPoint(x: x1, y: area.minY), CGPoint(x: x1, y: area.maxY), Theme.loop.opacity(0.6))
    }

    static func drawGhost(_ c: inout GraphicsContext, _ m: PitchEditorModel, _ size: CGSize) {
        let g = m.ghostMidi
        guard !g.isEmpty else { return }
        let stride = max(1, Int(ceil(1.5 / max(1e-6, m.ghostHop * m.pxPerSec))))
        var p = Path()
        var open = false
        var i = 0
        while i < g.count {
            let x = m.px(Double(i) * m.ghostHop)
            if x > size.width + 10 { break }
            if g[i] < 0 {
                open = false
            } else if x >= Metrics.gutterW - 10 {
                let pt = CGPoint(x: x, y: m.py(Double(g[i])))
                if open { p.addLine(to: pt) } else { p.move(to: pt); open = true }
            }
            i += stride
        }
        c.stroke(p, with: .color(.white.opacity(0.4)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
    }

    // MARK: Blobs

    static func blobColor(_ b: NoteBlobModel) -> Color {
        if b.isMuted { return Color.gray }
        if b.harmonyParentId >= 0 { return Theme.harmony }
        switch b.algorithm {
        case 1: return Theme.bass
        case 2: return Theme.perc
        default: return Theme.accent
        }
    }

    private struct Span {
        var first: CGPoint?
        var last: CGPoint?
        var nomStart: Int64
        var nomEnd: Int64
    }

    static func drawBlobs(_ c: inout GraphicsContext, _ m: PitchEditorModel, _ size: CGSize) {
        var spans: [Span] = []
        for b in m.blobs {
            let fr = m.blobFrame(b)
            let sel = m.selection.contains(b.blobId)
            let nomS = m.nomStart(b), nomE = m.nomStart(b) + m.outLen(b)
            var first: CGPoint? = CGPoint(x: fr.minX, y: fr.midY)
            var last: CGPoint? = CGPoint(x: fr.maxX, y: fr.midY)

            if fr.maxX >= Metrics.gutterW - 20 && fr.minX <= size.width + 20 {
                let rr = Path(roundedRect: fr, cornerRadius: min(6, fr.height / 2))
                c.fill(rr, with: .color(blobColor(b).opacity(b.isMuted ? 0.25 : (sel ? 0.95 : 0.78))))
                drawWave(&c, m, b, fr)
                if b.algorithm != 2 {
                    let (f, l) = drawContour(&c, m, b, size)
                    if f != nil { first = f }
                    if l != nil { last = l }
                }
                c.stroke(rr, with: .color(sel ? .white.opacity(0.95) : .black.opacity(0.35)), lineWidth: sel ? 1.5 : 1)

                var tag = ""
                if b.isMuted { tag += "M" }
                if b.isSolo { tag += "S" }
                if !tag.isEmpty {
                    c.draw(Text(tag).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(Color.white),
                           at: CGPoint(x: fr.minX + 4, y: fr.minY + 7), anchor: .leading)
                }
                if m.hover.blobId == b.blobId || sel { drawHandles(&c, m, b, fr) }
                if sel {
                    c.draw(Text(m.badge(b)).font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(Color.white),
                           at: CGPoint(x: fr.minX + 2, y: fr.minY - 8), anchor: .leading)
                }
            }
            if b.harmonyParentId < 0 { spans.append(Span(first: first, last: last, nomStart: nomS, nomEnd: nomE)) }
        }

        // Transition curves between neighbouring original notes.
        if spans.count > 1 {
            for i in 0..<(spans.count - 1) {
                guard let l = spans[i].last, let f = spans[i + 1].first, f.x - l.x > 1 else { continue }
                let gap = Double(spans[i + 1].nomStart - spans[i].nomEnd) / m.sr
                guard gap >= 0, gap < 0.6 else { continue }
                var p = Path()
                p.move(to: l)
                let mx = (l.x + f.x) / 2
                p.addCurve(to: f, control1: CGPoint(x: mx, y: l.y), control2: CGPoint(x: mx, y: f.y))
                c.stroke(p, with: .color(Theme.perc.opacity(0.85)), lineWidth: 1.5)
            }
        }
    }

    static func drawHandles(_ c: inout GraphicsContext, _ m: PitchEditorModel, _ b: NoteBlobModel, _ fr: CGRect) {
        let id = b.blobId
        let eL = m.hover == .leftEdge(id), eR = m.hover == .rightEdge(id)
        c.fill(Path(CGRect(x: fr.minX - 1.5, y: fr.minY, width: 3, height: fr.height)), with: .color(.white.opacity(eL ? 1 : 0.4)))
        c.fill(Path(CGRect(x: fr.maxX - 1.5, y: fr.minY, width: 3, height: fr.height)), with: .color(.white.opacity(eR ? 1 : 0.4)))
        let pxMs = m.pxPerSec / 1000
        let fwIn = min(fr.width / 2, max(8, CGFloat(Double(b.fadeInMs) * pxMs)))
        let fwOut = min(fr.width / 2, max(8, CGFloat(Double(b.fadeOutMs) * pxMs)))
        var pi = Path()
        pi.move(to: CGPoint(x: fr.minX, y: fr.minY))
        pi.addLine(to: CGPoint(x: fr.minX + fwIn, y: fr.minY))
        pi.addLine(to: CGPoint(x: fr.minX, y: fr.minY + 9))
        pi.closeSubpath()
        c.fill(pi, with: .color(.white.opacity(m.hover == .fadeIn(id) ? 0.95 : 0.5)))
        var po = Path()
        po.move(to: CGPoint(x: fr.maxX, y: fr.minY))
        po.addLine(to: CGPoint(x: fr.maxX - fwOut, y: fr.minY))
        po.addLine(to: CGPoint(x: fr.maxX, y: fr.minY + 9))
        po.closeSubpath()
        c.fill(po, with: .color(.white.opacity(m.hover == .fadeOut(id) ? 0.95 : 0.5)))
    }

    static func drawWave(_ c: inout GraphicsContext, _ m: PitchEditorModel, _ b: NoteBlobModel, _ fr: CGRect) {
        guard let v = m.vis[b.blobId], !v.peaks.isEmpty else { return }
        var w = c
        w.clip(to: Path(roundedRect: fr, cornerRadius: min(6, fr.height / 2)))
        let bucket = Double(m.peakBucket)
        let stretch = m.stretchOf(b)
        let i0 = Double(b.startSample / Int64(m.peakBucket))
        let startOut = Double(m.nomStart(b))
        let pxPer = bucket / m.sr * m.pxPerSec * stretch
        let stride = max(1, Int(ceil(1.2 / max(1e-6, pxPer))))
        let mid = fr.midY
        let half = Double(fr.height) / 2 - 1.5
        let gain = pow(10, Double(b.gainDb) / 20)
        var top: [CGPoint] = [], bot: [CGPoint] = []
        let n = v.peaks.count
        var k = 0
        while k < n {
            let src = (i0 + Double(k)) * bucket
            let x = m.px((startOut + (src - Double(b.startSample)) * stretch) / m.sr)
            if x > fr.maxX + 2 { break }
            if x >= max(fr.minX, Metrics.gutterW) - 2 {
                var pk: Float = 0
                for j in k..<min(n, k + stride) { pk = max(pk, v.peaks[j]) }
                let a = CGFloat(min(half, Double(pk).squareRoot() * gain * half))
                top.append(CGPoint(x: x, y: mid - a))
                bot.append(CGPoint(x: x, y: mid + a))
            }
            k += stride
        }
        guard top.count > 1 else { return }
        var p = Path()
        p.move(to: top[0])
        for pt in top.dropFirst() { p.addLine(to: pt) }
        for pt in bot.reversed() { p.addLine(to: pt) }
        p.closeSubpath()
        w.fill(p, with: .color(.black.opacity(b.isMuted ? 0.2 : 0.38)))
    }

    /// Draws the raw f0 (faint) and the edited pitch trace using the same pitch model as the engine.
    static func drawContour(_ c: inout GraphicsContext, _ m: PitchEditorModel, _ b: NoteBlobModel,
                            _ size: CGSize) -> (CGPoint?, CGPoint?) {
        guard let v = m.vis[b.blobId], !v.f0.isEmpty else { return (nil, nil) }
        let hopS = v.hop
        let stretch = m.stretchOf(b)
        let pxPerPt = max(1e-6, hopS * m.pxPerSec * stretch)
        let stride = max(1, Int(ceil(1.5 / pxPerPt)))
        let startOut = Double(m.nomStart(b))
        let outLenD = Double(m.outLen(b))
        let cen0 = Double(b.centerMidi), tgt = Double(b.targetMidi)
        let drift = Double(b.pitchDriftPercent) / 100, vib = Double(b.vibratoDepthPercent) / 100
        let cen = Double(b.pitchCenterPercent) / 100, off = Double(b.pitchOffsetSemitones)
        let trans = max(1, Double(b.transitionTimeMs) * m.sr / 1000)

        var raw = Path(), proc = Path()
        var rawOpen = false, procOpen = false
        var first: CGPoint? = nil, last: CGPoint? = nil
        let n = v.f0.count
        var i = 0
        while i < n {
            let mm = Double(v.f0[i])
            if mm < 0 { rawOpen = false; procOpen = false; i += stride; continue }
            let srcSample = Double(v.f0Start) + Double(i) * hopS * m.sr
            let outSample = startOut + (srcSample - Double(b.startSample)) * stretch
            let x = m.px(outSample / m.sr)
            let slow = Double(v.slow[i])
            var mo = cen0 + (slow - cen0) * (1 - drift) + (mm - slow) * vib + (tgt - cen0) * cen + off
            let dEdge = min(outSample - startOut, startOut + outLenD - outSample)
            var r = clampD(dEdge / trans, 0, 1)
            r = r * r * (3 - 2 * r)
            mo = mm + (mo - mm) * r
            let pRaw = CGPoint(x: x, y: m.py(mm))
            let pProc = CGPoint(x: x, y: m.py(mo))
            if first == nil { first = pProc }
            last = pProc
            if x >= Metrics.gutterW - 30 && x <= size.width + 30 {
                if rawOpen { raw.addLine(to: pRaw) } else { raw.move(to: pRaw); rawOpen = true }
                if procOpen { proc.addLine(to: pProc) } else { proc.move(to: pProc); procOpen = true }
            }
            i += stride
        }
        c.stroke(raw, with: .color(Color.yellow.opacity(0.4)), lineWidth: 1)
        c.stroke(proc, with: .color(.white.opacity(b.isMuted ? 0.4 : 0.95)), lineWidth: 1.5)
        return (first, last)
    }

    // MARK: Overview lane, ruler, gutter

    static func drawLane(_ ctx: inout GraphicsContext, _ m: PitchEditorModel, _ size: CGSize) {
        let gW = Metrics.gutterW, laneH = Metrics.laneH
        let top = size.height - laneH
        ctx.fill(Path(CGRect(x: 0, y: top, width: size.width, height: laneH)), with: .color(Theme.lane))
        line(&ctx, CGPoint(x: 0, y: top), CGPoint(x: size.width, y: top), Theme.gridStrong)
        var c = ctx
        c.clip(to: Path(CGRect(x: gW, y: top, width: size.width - gW, height: laneH)))
        for b in m.blobs where m.selection.contains(b.blobId) {
            let fr = m.blobFrame(b)
            c.fill(Path(CGRect(x: fr.minX, y: top, width: fr.width, height: laneH)), with: .color(.white.opacity(0.10)))
        }
        let peaks = m.globalPeaks
        if peaks.count > 1 {
            let secPer = Double(m.peakBucket) / m.sr
            let stride = max(1, Int(ceil(1.2 / max(1e-6, secPer * m.pxPerSec))))
            let mid = top + laneH / 2, half = Double(laneH) / 2 - 3
            var upper: [CGPoint] = [], lower: [CGPoint] = []
            var k = 0
            while k < peaks.count {
                let x = m.px(Double(k) * secPer)
                if x > size.width + 2 { break }
                if x >= gW - 2 {
                    var pk: Float = 0
                    for j in k..<min(peaks.count, k + stride) { pk = max(pk, peaks[j]) }
                    let a = CGFloat(min(half, Double(pk).squareRoot() * half))
                    upper.append(CGPoint(x: x, y: mid - a))
                    lower.append(CGPoint(x: x, y: mid + a))
                }
                k += stride
            }
            if upper.count > 1 {
                var p = Path()
                p.move(to: upper[0])
                for pt in upper.dropFirst() { p.addLine(to: pt) }
                for pt in lower.reversed() { p.addLine(to: pt) }
                p.closeSubpath()
                c.fill(p, with: .color(Theme.accent.opacity(0.55)))
            }
        }
        ctx.fill(Path(CGRect(x: 0, y: top, width: gW, height: laneH)), with: .color(Theme.ruler))
        ctx.draw(Text("WAVE").font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundStyle(Color.white.opacity(0.5)),
                 at: CGPoint(x: gW / 2, y: top + laneH / 2), anchor: .center)
    }

    static func drawRuler(_ ctx: inout GraphicsContext, _ m: PitchEditorModel, _ size: CGSize, _ ticks: [Tick]) {
        let gW = Metrics.gutterW, rulerH = Metrics.rulerH
        ctx.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: rulerH)), with: .color(Theme.ruler))
        line(&ctx, CGPoint(x: 0, y: rulerH), CGPoint(x: size.width, y: rulerH), Theme.gridStrong)
        var c = ctx
        c.clip(to: Path(CGRect(x: gW, y: 0, width: size.width - gW, height: rulerH)))

        let beatPx = 60 / max(20, m.bridge.tempoBPM) * m.pxPerSec
        for t in ticks {
            let h: CGFloat = t.isBar ? 14 : 7
            line(&c, CGPoint(x: t.x, y: 21), CGPoint(x: t.x, y: 21 - h), .white.opacity(t.isBar ? 0.6 : 0.3))
            if t.isBar {
                c.draw(Text("\(t.bar)").font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(Color.white.opacity(0.85)),
                       at: CGPoint(x: t.x + 3, y: 7), anchor: .leading)
            } else if beatPx >= 44 {
                c.draw(Text("\(t.bar).\(t.beat)").font(.system(size: 8, design: .monospaced)).foregroundStyle(Color.white.opacity(0.45)),
                       at: CGPoint(x: t.x + 3, y: 9), anchor: .leading)
            }
        }

        // Cycle loop bar with draggable start/end markers.
        let ls = m.bridge.loopStartSample, le = m.bridge.loopEndSample
        if le > ls {
            let x0 = m.px(Double(ls) / m.sr), x1 = m.px(Double(le) / m.sr)
            let on = m.bridge.loopEnabled
            c.fill(Path(CGRect(x: x0, y: 21, width: x1 - x0, height: 9)), with: .color(Theme.loop.opacity(on ? 0.5 : 0.2)))
            c.fill(Path(CGRect(x: x0 - 2.5, y: 21, width: 5, height: 9)), with: .color(Theme.loop))
            c.fill(Path(CGRect(x: x1 - 2.5, y: 21, width: 5, height: 9)), with: .color(Theme.loop))
        }

        if m.bridge.isCaptureLoaded || m.bridge.isCapturing {
            let x = m.px(Double(m.bridge.playheadSample) / m.sr)
            if x >= gW && x <= size.width {
                var tri = Path()
                tri.move(to: CGPoint(x: x - 5, y: 0))
                tri.addLine(to: CGPoint(x: x + 5, y: 0))
                tri.addLine(to: CGPoint(x: x, y: 9))
                tri.closeSubpath()
                c.fill(tri, with: .color(.white))
            }
        }
        ctx.fill(Path(CGRect(x: 0, y: 0, width: gW, height: rulerH)), with: .color(Theme.ruler))
        ctx.draw(Text("BAR").font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundStyle(Color.white.opacity(0.5)),
                 at: CGPoint(x: gW / 2, y: rulerH / 2), anchor: .center)
    }

    static func drawGutter(_ ctx: inout GraphicsContext, _ m: PitchEditorModel, _ size: CGSize) {
        let rulerH = Metrics.rulerH, gW = Metrics.gutterW
        let noteBottom = size.height - Metrics.laneH
        var c = ctx
        c.clip(to: Path(CGRect(x: 0, y: rulerH, width: gW, height: noteBottom - rulerH)))
        let hi = Int(ceil(m.midiAt(y: rulerH))), lo = Int(floor(m.midiAt(y: noteBottom)))
        guard hi >= lo else { return }
        for n in lo...hi {
            let yTop = m.py(Double(n) + 0.5), yBot = m.py(Double(n) - 0.5)
            let pc = ((n % 12) + 12) % 12
            let black = [1, 3, 6, 8, 10].contains(pc)
            c.fill(Path(CGRect(x: 0, y: yTop, width: gW, height: yBot - yTop)), with: .color(black ? Color(white: 0.13) : Color(white: 0.82)))
            line(&c, CGPoint(x: 0, y: yBot), CGPoint(x: gW, y: yBot), .black.opacity(0.35), 0.5)
            if pc == 0 || (!black && m.pxPerSemi >= 16) {
                let label = "\(PitchEditorModel.noteNames[pc])\(Int(floor(Double(n) / 12.0)) - 1)"
                c.draw(Text(label).font(.system(size: 9, weight: .semibold, design: .monospaced)).foregroundStyle(Color(white: 0.12)),
                       at: CGPoint(x: gW - 4, y: (yTop + yBot) / 2), anchor: .trailing)
            }
        }
        line(&ctx, CGPoint(x: gW, y: rulerH), CGPoint(x: gW, y: noteBottom), Theme.gridStrong)
    }
}

// =====================================================================================
// MARK: - UIKit input layer (mouse, trackpad scroll, keyboard modifiers, shortcuts)
// =====================================================================================

final class PEInputView: UIView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {

    weak var model: PitchEditorModel?
    private var ignoreTouches = false
    private var lastPan = CGPoint.zero
    private var pinchStart = 120.0

    private lazy var commands: [UIKeyCommand] = {
        var out: [UIKeyCommand] = []
        func add(_ input: String, _ flags: UIKeyModifierFlags, _ title: String) {
            let k = UIKeyCommand(input: input, modifierFlags: flags, action: #selector(keyAction(_:)))
            k.wantsPriorityOverSystemBehavior = true
            k.discoverabilityTitle = title
            out.append(k)
        }
        for t in EditTool.allCases { add(String(t.rawValue), [], "\(t.title) Tool") }
        add("z", .command, "Undo")
        add("z", [.command, .shift], "Redo")
        add("a", .command, "Select All")
        add("m", [], "Mute Blob")
        add(UIKeyCommand.inputUpArrow, [], "Nudge +10¢")
        add(UIKeyCommand.inputDownArrow, [], "Nudge −10¢")
        add(" ", [], "Audition")
        return out
    }()

    init(model: PitchEditorModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = .clear
        isMultipleTouchEnabled = false
        setup()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? { commands }

    private func setup() {
        // Mouse wheel / trackpad scroll (non-blocking: never cancels or delays touches).
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(onScroll(_:)))
        scroll.allowedTouchTypes = []
        scroll.allowedScrollTypesMask = .all
        scroll.cancelsTouchesInView = false
        scroll.delaysTouchesBegan = false
        scroll.delegate = self
        addGestureRecognizer(scroll)

        // Two-finger touch pan and pinch zoom.
        let touchPan = UIPanGestureRecognizer(target: self, action: #selector(onTouchPan(_:)))
        touchPan.minimumNumberOfTouches = 2
        touchPan.maximumNumberOfTouches = 2
        touchPan.cancelsTouchesInView = false
        touchPan.delaysTouchesBegan = false
        touchPan.delegate = self
        addGestureRecognizer(touchPan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
        pinch.cancelsTouchesInView = false
        pinch.delaysTouchesBegan = false
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover(_:)))
        addGestureRecognizer(hover)

        addInteraction(UIPointerInteraction(delegate: self))
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    override func layoutSubviews() {
        super.layoutSubviews()
        model?.canvasSizeChanged(bounds.size)
    }

    // MARK: Gestures

    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        guard let model else { return }
        switch g.state {
        case .began: lastPan = .zero
        case .changed:
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - lastPan.x, y: t.y - lastPan.y)
            lastPan = t
            model.scrollBy(dx: d.x, dy: d.y, flags: g.modifierFlags, anchor: g.location(in: self))   // Cmd + scroll zooms
        default: break
        }
    }

    @objc private func onTouchPan(_ g: UIPanGestureRecognizer) {
        guard let model else { return }
        switch g.state {
        case .began:
            lastPan = .zero
            ignoreTouches = true
            model.abortDrag()
        case .changed:
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - lastPan.x, y: t.y - lastPan.y)
            lastPan = t
            model.scrollBy(dx: d.x, dy: d.y, flags: [], anchor: g.location(in: self))
        default: break
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        guard let model else { return }
        switch g.state {
        case .began:
            ignoreTouches = true
            model.abortDrag()
            pinchStart = model.pxPerSec
        case .changed:
            let target = pinchStart * Double(g.scale)
            model.zoom(by: target / model.pxPerSec, anchorX: g.location(in: self).x)
        default: break
        }
    }

    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        guard let model else { return }
        switch g.state {
        case .began:
            becomeFirstResponder()
            model.hoverMoved(g.location(in: self))
        case .changed: model.hoverMoved(g.location(in: self))
        case .ended, .cancelled: model.hoverEnded()
        default: break
        }
    }

    // MARK: Touches (mouse clicks, finger, Pencil)

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model, let t = touches.first else { return }
        becomeFirstResponder()
        if ignoreTouches { return }
        let p = t.location(in: self)
        if event?.buttonMask.contains(.secondary) == true {
            model.noteContext(p)   // right-click: let the SwiftUI .contextMenu take over
            return
        }
        model.pointerDown(p, flags: event?.modifierFlags ?? [], tapCount: t.tapCount)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model, let t = touches.first, !ignoreTouches else { return }
        model.pointerMoved(t.location(in: self), flags: event?.modifierFlags ?? [])
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let model, let t = touches.first else { return }
        if ignoreTouches { ignoreTouches = false; return }
        model.pointerUp(t.location(in: self), flags: event?.modifierFlags ?? [], tapCount: t.tapCount)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        ignoreTouches = false
        model?.abortDrag()
    }

    // MARK: Keyboard shortcuts (active while this view is first responder)

    @objc private func keyAction(_ s: UIKeyCommand) {
        guard let model, let input = s.input else { return }
        let cmd = s.modifierFlags.contains(.command), shift = s.modifierFlags.contains(.shift)
        if !cmd, let n = Int(input), let t = EditTool(rawValue: n) { model.handleKey(.tool(t)); return }
        switch input {
        case "z": model.handleKey(shift ? .redo : .undo)
        case "a": model.handleKey(.selectAll)
        case "m": model.handleKey(.mute)
        case " ": model.handleKey(.audition)
        case UIKeyCommand.inputUpArrow: model.handleKey(.nudge(0.1))
        case UIKeyCommand.inputDownArrow: model.handleKey(.nudge(-0.1))
        default: break
        }
    }

    // MARK: Pointer cursor

    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        guard let model else { return nil }
        let loc = request.location
        let zone = model.hitTest(loc)
        let key: String
        switch zone {
        case .none, .ruler: key = "default"
        case .loopStart, .loopEnd: key = "loop"
        case .leftEdge, .rightEdge: key = "edge"
        case .fadeIn, .fadeOut: key = "fade"
        case .body: key = model.tool == .split ? "split" : "tool"
        }
        // A small region around the pointer keeps the cursor tracking the zone under it.
        return UIPointerRegion(rect: CGRect(x: loc.x - 2, y: loc.y - 2, width: 4, height: 4), identifier: key)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        switch region.identifier as? String {
        case "edge", "loop", "split": return UIPointerStyle(shape: .verticalBeam(length: 28))
        case "fade": return UIPointerStyle(shape: .roundedRect(CGRect(x: -6, y: -6, width: 12, height: 12), radius: 3))
        case "tool": return UIPointerStyle(shape: .horizontalBeam(length: 26))
        default: return nil
        }
    }
}

struct PEInput: UIViewRepresentable {
    let model: PitchEditorModel
    func makeUIView(context: Context) -> PEInputView { PEInputView(model: model) }
    func updateUIView(_ uiView: PEInputView, context: Context) {}
}

// =====================================================================================
// MARK: - SwiftUI chrome
// =====================================================================================

struct PitchCanvasView: View {
    @ObservedObject var canvas: CanvasState
    let model: PitchEditorModel

    var body: some View {
        // The 60 Hz timeline only runs while playing, capturing or dragging. Otherwise it is paused.
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !canvas.isLive)) { tl in
            Canvas { ctx, size in
                _ = tl.date
                PitchRenderer.draw(&ctx, size: size, m: model)
            }
        }
    }
}

struct PulseDot: View {
    @State private var on = false
    var body: some View {
        Circle().fill(Color.red).frame(width: 10, height: 10)
            .opacity(on ? 1 : 0.3)
            .onAppear { withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { on = true } }
    }
}

struct ReadoutField: View {
    let title: String
    let text: String
    let enabled: Bool
    let keyboard: UIKeyboardType
    let onCommit: (String) -> Void
    @State private var editing = false
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 1) {
            Text(title).font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
            if editing {
                TextField("", text: $draft)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .keyboardType(keyboard)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .frame(width: 62)
                    .onSubmit { onCommit(draft); editing = false }
                    .onChange(of: focused) { _, f in if !f { editing = false } }
            } else {
                Button {
                    draft = text.components(separatedBy: " ").first ?? text
                    editing = true
                    DispatchQueue.main.async { focused = true }
                } label: {
                    Text(text).font(.system(size: 12, weight: .semibold, design: .monospaced)).frame(width: 62)
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
            }
        }
        .padding(.vertical, 3).padding(.horizontal, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(editing ? 0.16 : 0.07)))
        .opacity(enabled ? 1 : 0.4)
    }
}

struct TuneMacroView: View {
    @ObservedObject var model: PitchEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Tune Macro").font(.headline)
            Text(model.selection.isEmpty ? "Applies to all notes" : "Applies to \(model.selection.count) selected")
                .font(.caption).foregroundStyle(.secondary)
            row("Pitch Center", $model.tuneCenter)
            row("Pitch Drift", $model.tuneDrift)
            row("Time Quantize", $model.tuneQuantize)
            HStack {
                Button("Cancel") { model.showTune = false }
                Spacer()
                Button("Apply") { model.applyTune() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 300)
    }

    private func row(_ title: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text("\(Int(value.wrappedValue))%").font(.system(.subheadline, design: .monospaced)).foregroundStyle(.secondary)
            }
            Slider(value: value, in: 0...100, step: 1)
        }
    }
}

struct TopBar<Accessory: View>: View {
    @ObservedObject var model: PitchEditorModel
    let accessory: Accessory

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                accessory
                captureButton
                algorithmMenu
                snapPill
                Button { model.showTune.toggle() } label: {
                    pill { Label("Tune", systemImage: "slider.horizontal.3") }
                }
                .buttonStyle(.plain)
                .popover(isPresented: $model.showTune) {
                    TuneMacroView(model: model).presentationCompactAdaptation(.popover)
                }
                separator
                ForEach(ReadoutKind.allCases, id: \.self) { k in
                    let r = model.readout(k)
                    ReadoutField(title: k.title, text: r.text, enabled: r.enabled,
                                 keyboard: k == .note ? .asciiCapable : .numbersAndPunctuation) { model.commit(k, $0) }
                }
                separator
                iconButton("minus.magnifyingglass") { model.zoom(by: 1 / 1.5) }
                iconButton("plus.magnifyingglass") { model.zoom(by: 1.5) }
                iconButton("arrow.uturn.backward", enabled: model.canUndo) { model.undo() }
                iconButton("arrow.uturn.forward", enabled: model.canRedo) { model.redo() }
                iconButton("trash") { model.confirmClear = true }
                iconButton("power", active: model.bypass) { model.toggleBypass() }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .frame(height: 50)
        .background(Theme.ruler)
    }

    private var separator: some View { Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1, height: 24) }

    private var captureButton: some View {
        Button { model.toggleCapture() } label: {
            HStack(spacing: 6) {
                if model.armed { PulseDot() } else { Circle().fill(Color.red).frame(width: 10, height: 10) }
                Text(model.armed ? "Stop" : "Capture").font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Capsule().fill(model.armed ? Color.red.opacity(0.28) : Color.white.opacity(0.09)))
        }
        .buttonStyle(.plain)
    }

    private var algorithmMenu: some View {
        Menu {
            ForEach([("Melodic (Vocal)", 0), ("Bass / Low-End", 1), ("Percussive / Unpitched", 2)], id: \.1) { item in
                Button { model.requestAlgorithm(item.1) } label: {
                    if model.algorithm == item.1 { Label(item.0, systemImage: "checkmark") } else { Text(item.0) }
                }
            }
        } label: {
            pill { HStack(spacing: 4) { Text(model.algorithmName); Image(systemName: "chevron.down").font(.system(size: 9)) } }
        }
    }

    private var snapPill: some View {
        HStack(spacing: 2) {
            Menu {
                Picker("Snap", selection: Binding(get: { model.snapMode }, set: { model.setSnap($0) })) {
                    Text("Free").tag(0)
                    Text("Chromatic").tag(1)
                    Text("Scale").tag(2)
                }
            } label: { Text(model.snapName).font(.system(size: 12, weight: .medium)).padding(.horizontal, 6) }
            Menu {
                Picker("Root", selection: Binding(get: { model.keyRoot }, set: { model.setKey(root: $0, minor: model.keyMinor) })) {
                    ForEach(0..<12, id: \.self) { Text(PitchEditorModel.noteNames[$0]).tag($0) }
                }
                Picker("Mode", selection: Binding(get: { model.keyMinor }, set: { model.setKey(root: model.keyRoot, minor: $0) })) {
                    Text("Major").tag(false)
                    Text("Minor").tag(true)
                }
            } label: {
                Text(model.keyName).font(.system(size: 12, weight: .medium)).padding(.horizontal, 6)
                    .opacity(model.snapMode == 2 ? 1 : 0.5)
            }
            Button { model.autoDetect() } label: {
                Image(systemName: "wand.and.stars").font(.system(size: 13)).padding(.horizontal, 6)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 6).padding(.horizontal, 4)
        .background(Capsule().fill(Color.white.opacity(0.09)))
    }

    private func pill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Capsule().fill(Color.white.opacity(0.09)))
    }

    private func iconButton(_ symbol: String, enabled: Bool = true, active: Bool = false,
                            _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30)
                .background(Circle().fill(active ? Theme.accent.opacity(0.5) : Color.white.opacity(0.09)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

struct BottomDock: View {
    @ObservedObject var model: PitchEditorModel

    var body: some View {
        HStack(spacing: 10) {
            Text(model.statusText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(EditTool.allCases) { t in
                        Button { model.tool = t } label: {
                            VStack(spacing: 1) {
                                Image(systemName: t.icon).font(.system(size: 13))
                                Text("\(t.rawValue) \(t.title)").font(.system(size: 9, weight: .medium))
                            }
                            .frame(width: 62, height: 36)
                            .background(model.tool == t ? Theme.accent.opacity(0.4) : Color.clear)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .frame(maxWidth: 440)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Theme.ruler)
    }
}

struct PitchEditorView<Accessory: View>: View {
    @ObservedObject var model: PitchEditorModel
    private let accessory: Accessory

    init(model: PitchEditorModel, @ViewBuilder accessory: () -> Accessory) {
        self.model = model
        self.accessory = accessory()
    }

    var body: some View {
        VStack(spacing: 0) {
            TopBar(model: model, accessory: accessory)
            ZStack {
                PitchCanvasView(canvas: model.canvas, model: model)
                PEInput(model: model)
            }
            .clipped()
            .contextMenu { contextItems }
            BottomDock(model: model)
        }
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) {
            if let t = model.toast {
                Text(t)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule().fill(Color.black.opacity(0.8)))
                    .padding(.top, 58)
                    .transition(.opacity)
            }
        }
        .animation(.default, value: model.toast)
        .confirmationDialog("Clear the captured audio and all edits?", isPresented: $model.confirmClear, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { model.clearAll() }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Re-analyze with the new algorithm? This resets all edits.",
            isPresented: Binding(get: { model.pendingAlgorithm != nil }, set: { if !$0 { model.pendingAlgorithm = nil } }),
            titleVisibility: .visible
        ) {
            Button("Re-analyze", role: .destructive) { model.confirmAlgorithm() }
            Button("Cancel", role: .cancel) { model.pendingAlgorithm = nil }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    @ViewBuilder private var contextItems: some View {
        if model.contextBlobId != nil {
            Button { model.ctxSplit() } label: { Label("Split at Click", systemImage: "scissors") }
            Button { model.ctxGlue() } label: { Label("Glue with Next", systemImage: "link") }
            Menu {
                Button("+3rd") { model.ctxHarmony(.third) }
                Button("+5th") { model.ctxHarmony(.fifth) }
                Button("+Octave") { model.ctxHarmony(.octave) }
            } label: { Label("Duplicate Harmony", systemImage: "person.2") }
            Button { model.ctxMute() } label: {
                Label(model.contextIsMuted ? "Unmute Blob" : "Mute Blob", systemImage: "speaker.slash")
            }
            Button { model.ctxSolo() } label: {
                Label(model.contextIsSolo ? "Unsolo Blob" : "Solo Blob", systemImage: "headphones")
            }
            Button { model.ctxCenter() } label: { Label("Center Pitch (100%)", systemImage: "scope") }
            Button { model.ctxAudition() } label: { Label("Audition", systemImage: "play.fill") }
            Button(role: .destructive) { model.ctxReset() } label: { Label("Reset Blob", systemImage: "arrow.counterclockwise") }
            if model.contextIsHarmony {
                Button(role: .destructive) { model.ctxDeleteHarmony() } label: { Label("Delete Harmony", systemImage: "trash") }
            }
        } else {
            Button("Select All") { model.handleKey(.selectAll) }
            Button("Clear Selection") { model.selection = []; model.canvas.redraw() }
        }
    }
}

extension PitchEditorView where Accessory == EmptyView {
    init(model: PitchEditorModel) {
        self.init(model: model) { EmptyView() }
    }
}
