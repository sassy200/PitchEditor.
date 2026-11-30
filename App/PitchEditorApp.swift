import Accelerate
import AVFoundation
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

// =====================================================================================
// MARK: - Lock-free mono ring buffer (input sink -> output source, same render cycle)
// =====================================================================================

final class AudioRing: @unchecked Sendable {
    private let capacity = 1 << 15
    private let mask = (1 << 15) - 1
    private let buf: UnsafeMutablePointer<Float>
    private let writeIdx = Atomic<Int>(0)
    private let readIdx = Atomic<Int>(0)

    init() {
        buf = UnsafeMutablePointer<Float>.allocate(capacity: 1 << 15)
        buf.initialize(repeating: 0, count: 1 << 15)
    }

    deinit { buf.deallocate() }

    func write(_ src: UnsafePointer<Float>, _ n: Int) {
        let w = writeIdx.load(ordering: .relaxed)
        let r = readIdx.load(ordering: .acquiring)
        let count = min(n, capacity - (w - r))
        if count <= 0 { return }
        for i in 0..<count { buf[(w + i) & mask] = src[i] }
        writeIdx.store(w + count, ordering: .releasing)
    }

    func read(_ dst: UnsafeMutablePointer<Float>, _ n: Int) {
        var r = readIdx.load(ordering: .relaxed)
        let w = writeIdx.load(ordering: .acquiring)
        var avail = w - r
        if avail > 3 * n {            // bound latency: drop the oldest samples
            r += avail - 2 * n
            avail = 2 * n
        }
        let count = max(0, min(n, avail))
        for i in 0..<count { dst[i] = buf[(r + i) & mask] }
        if count < n { memset(dst + count, 0, (n - count) * MemoryLayout<Float>.size) }
        readIdx.store(r + count, ordering: .releasing)
    }

    /// Only call while the audio engine is stopped.
    func reset() {
        let w = writeIdx.load(ordering: .acquiring)
        readIdx.store(w, ordering: .releasing)
    }
}

// =====================================================================================
// MARK: - Real-time core (everything that runs on the audio thread)
// =====================================================================================

final class AudioCore: @unchecked Sendable {

    static let chunk = 4096

    let bridge: PitchEngineBridge
    let ring = AudioRing()
    let pos = Atomic<Int>(0)                 // standalone "host" sample position
    let seek = Atomic<Int>(Int.min)          // main thread -> audio thread seek request
    let playing = Atomic<Bool>(false)
    let monitor = Atomic<Bool>(false)

    private let inBuf: UnsafeMutablePointer<Float>
    private let wBuf: UnsafeMutablePointer<Float>

    init(bridge: PitchEngineBridge) {
        self.bridge = bridge
        inBuf = UnsafeMutablePointer<Float>.allocate(capacity: AudioCore.chunk)
        inBuf.initialize(repeating: 0, count: AudioCore.chunk)
        wBuf = UnsafeMutablePointer<Float>.allocate(capacity: AudioCore.chunk)
        wBuf.initialize(repeating: 0, count: AudioCore.chunk)
    }

    deinit {
        inBuf.deallocate()
        wBuf.deallocate()
    }

    // Node factories live here (not in a MainActor type) so the render closures are not actor-isolated.

    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { [self] isSilence, _, frames, abl in
            isSilence.pointee = false
            return self.render(abl, frames)
        }
    }

    func makeSinkNode() -> AVAudioSinkNode {
        AVAudioSinkNode { [self] _, frames, abl in
            self.ingest(abl, frames)
            return noErr
        }
    }

    /// Input side: sums whatever the hardware delivers to mono and pushes it into the ring.
    func ingest(_ abl: UnsafePointer<AudioBufferList>, _ frames: UInt32) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
        let total = Int(frames)
        guard list.count > 0 else { return }
        var done = 0
        while done < total {
            let c = min(total - done, AudioCore.chunk)
            if list.count == 1 {
                guard let raw = list[0].mData else { return }
                let src = raw.assumingMemoryBound(to: Float.self)
                let ch = max(1, Int(list[0].mNumberChannels))
                if ch == 1 {
                    memcpy(wBuf, src + done, c * MemoryLayout<Float>.size)
                } else {
                    let inv = 1 / Float(ch)
                    for i in 0..<c {
                        var s: Float = 0
                        let base = (done + i) * ch
                        for k in 0..<ch { s += src[base + k] }
                        wBuf[i] = s * inv
                    }
                }
            } else {
                memset(wBuf, 0, c * MemoryLayout<Float>.size)
                var used = 0
                for b in 0..<list.count {
                    guard let raw = list[b].mData else { continue }
                    let src = raw.assumingMemoryBound(to: Float.self)
                    for i in 0..<c { wBuf[i] += src[done + i] }
                    used += 1
                }
                if used > 1 {
                    let inv = 1 / Float(used)
                    for i in 0..<c { wBuf[i] *= inv }
                }
            }
            ring.write(wBuf, c)
            done += c
        }
    }

    /// Output side: pulls mono input from the ring, runs the engine, gates the result.
    func render(_ abl: UnsafeMutablePointer<AudioBufferList>, _ frames: UInt32) -> OSStatus {
        let list = UnsafeMutableAudioBufferListPointer(abl)
        guard let first = list.first, let outRaw = first.mData else { return noErr }
        let out = outRaw.assumingMemoryBound(to: Float.self)
        let total = Int(frames)
        var done = 0
        while done < total {
            let c = min(total - done, AudioCore.chunk)
            renderBlock(out + done, c)
            done += c
        }
        if list.count > 1 {
            for i in 1..<list.count {
                if let d = list[i].mData { memcpy(d, outRaw, total * MemoryLayout<Float>.size) }
            }
        }
        return noErr
    }

    private func renderBlock(_ out: UnsafeMutablePointer<Float>, _ c: Int) {
        ring.read(inBuf, c)

        var p = pos.load(ordering: .relaxed)
        let s = seek.exchange(Int.min, ordering: .acquiringAndReleasing)
        if s != Int.min { p = s }

        var isPlaying = playing.load(ordering: .acquiring)
        let capturing = bridge.isCapturing
        var origin = 0
        var len = 0
        if isPlaying && !capturing {
            origin = Int(bridge.captureOriginHostSample)
            len = Int(bridge.captureLengthSamples)
            if bridge.loopEnabled {
                let ls = Int(bridge.loopStartSample), le = Int(bridge.loopEndSample)
                if le > ls && p - origin >= le { p = origin + ls }
            }
            if p - origin >= len {   // reached the end of the capture
                isPlaying = false
                playing.store(false, ordering: .releasing)
            }
        }

        let auditioningBefore = bridge.isAuditioning
        bridge.renderMonoInput(inBuf,
                               output: out,
                               frameCount: UInt32(c),
                               hostSamplePosition: Int64(p),
                               isPlaying: isPlaying || capturing)

        // The engine passes live input through outside the processed span. Unless Monitor is on,
        // only processed audio (playback span or audition) is audible, so there is no mic feedback.
        if !monitor.load(ordering: .relaxed) && !(auditioningBefore || bridge.isAuditioning) {
            if !isPlaying || capturing {
                memset(out, 0, c * MemoryLayout<Float>.size)
            } else {
                let lo = max(0, min(c, origin - p))
                let hi = max(lo, min(c, origin + len - p))
                if lo > 0 { memset(out, 0, lo * MemoryLayout<Float>.size) }
                if hi < c { memset(out + hi, 0, (c - hi) * MemoryLayout<Float>.size) }
            }
        }
        pos.store(p + c, ordering: .relaxed)
    }
}

// =====================================================================================
// MARK: - Audio file decoding (AVAudioConverter -> mono Float32 at the engine rate)
// =====================================================================================

struct DecodedAudio: Sendable {
    var samples: [Float]
    var sampleRate: Double
    var truncated: Bool
}

struct DecodeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum AudioDecoder {

    /// Reads a .wav/.m4a, sums to mono, and (if needed) resamples with AVAudioConverter.
    /// targetRate == nil keeps the file's own rate.
    static func decodeMono(url: URL, targetRate: Double?, maxSeconds: Double) throws -> DecodedAudio {
        let file = try AVAudioFile(forReading: url)
        let inFmt = file.processingFormat
        let srcRate = inFmt.sampleRate
        guard srcRate >= 8000, inFmt.channelCount > 0, file.length > 0 else {
            throw DecodeError(message: "The file contains no readable audio.")
        }
        let outRate = targetRate ?? srcRate
        let resample = abs(outRate - srcRate) > 0.5
        let ratio = resample ? outRate / srcRate : 1.0
        let maxOut = max(1, Int(maxSeconds * outRate))
        let wantSrc = Int((Double(maxOut) / ratio).rounded(.up)) + 8
        let total = Int(min(Int64(wantSrc), file.length))
        var truncated = file.length > Int64(wantSrc)

        let channels = Int(inFmt.channelCount)
        guard let rb = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: 16384) else {
            throw DecodeError(message: "Could not allocate a read buffer.")
        }
        var mono = [Float](repeating: 0, count: total)
        var filled = 0
        while filled < total {
            let want = AVAudioFrameCount(min(16384, total - filled))
            rb.frameLength = 0
            try file.read(into: rb, frameCount: want)
            let got = Int(rb.frameLength)
            if got == 0 { break }
            guard let data = rb.floatChannelData else {
                throw DecodeError(message: "Unsupported sample format.")
            }
            let inv = 1 / Float(channels)
            mono.withUnsafeMutableBufferPointer { dst in
                let base = dst.baseAddress! + filled
                for i in 0..<got {
                    var sum: Float = 0
                    for c in 0..<channels { sum += data[c][i] }
                    base[i] = sum * inv
                }
            }
            filled += got
        }
        guard filled > 0 else { throw DecodeError(message: "The file contains no readable audio.") }
        if filled < total { mono.removeSubrange(filled..<mono.count) }

        var result: [Float]
        if resample {
            guard
                let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: srcRate, channels: 1, interleaved: false),
                let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outRate, channels: 1, interleaved: false),
                let conv = AVAudioConverter(from: srcFmt, to: dstFmt),
                let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: AVAudioFrameCount(filled)),
                let outBuf = AVAudioPCMBuffer(pcmFormat: dstFmt,
                                              frameCapacity: AVAudioFrameCount(Double(filled) * ratio) + 4096)
            else { throw DecodeError(message: "Could not set up the sample-rate converter.") }

            conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            inBuf.frameLength = AVAudioFrameCount(filled)
            mono.withUnsafeBufferPointer { src in
                memcpy(inBuf.floatChannelData![0], src.baseAddress!, filled * MemoryLayout<Float>.size)
            }
            var supplied = false
            var convError: NSError?
            let status = conv.convert(to: outBuf, error: &convError) { _, inputStatus in
                if supplied {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return inBuf
            }
            if status == .error {
                throw convError ?? DecodeError(message: "Sample-rate conversion failed.")
            }
            let n = Int(outBuf.frameLength)
            result = Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: n))
        } else {
            result = mono
        }

        if result.count > maxOut {
            result.removeSubrange(maxOut..<result.count)
            truncated = true
        }
        guard !result.isEmpty else { throw DecodeError(message: "The file contains no readable audio.") }
        return DecodedAudio(samples: result, sampleRate: outRate, truncated: truncated)
    }
}

// =====================================================================================
// MARK: - WAV export document
// =====================================================================================

struct WavDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.wav] }
    var data: Data

    init(data: Data = Data()) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

enum ImportPurpose { case capture, ghost }

// =====================================================================================
// MARK: - Standalone engine controller (mic, transport, import, ghost, export)
// =====================================================================================

@MainActor
final class StandaloneEngine: ObservableObject {

    let bridge: PitchEngineBridge
    let model: PitchEditorModel
    private let core: AudioCore

    private var avEngine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var sinkNode: AVAudioSinkNode?
    private var configObserver: NSObjectProtocol?
    private var timer: Timer?
    private var starting = false
    private var resumeAfterInterruption = false

    @Published var micOn = false
    @Published var playing = false
    @Published var monitor = false {
        didSet { core.monitor.store(monitor, ordering: .relaxed) }
    }
    @Published var busy = false
    @Published var alertMessage: String?
    @Published var showImporter = false
    @Published var showExporter = false
    @Published var exportDocument: WavDocument?
    var importPurpose: ImportPurpose = .capture

    init() {
        let b = PitchEngineBridge()
        bridge = b
        core = AudioCore(bridge: b)
        model = PitchEditorModel(bridge: b)

        let t = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncState() }
        }
        t.tolerance = 0.1
        timer = t

        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let opt = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated { self?.handleInterruption(type: raw, options: opt) }
        }
    }

    // MARK: Housekeeping

    private func syncState() {
        let p = core.playing.load(ordering: .acquiring)
        if p && bridge.isCapturing {   // starting a capture stops playback
            core.playing.store(false, ordering: .releasing)
            playing = false
            return
        }
        if p != playing { playing = p }
    }

    private func handleInterruption(type: UInt?, options: UInt?) {
        guard let type, let t = AVAudioSession.InterruptionType(rawValue: type) else { return }
        switch t {
        case .began:
            resumeAfterInterruption = micOn
            if micOn { stopEngine() }
        case .ended:
            let o = AVAudioSession.InterruptionOptions(rawValue: options ?? 0)
            if resumeAfterInterruption && o.contains(.shouldResume) {
                resumeAfterInterruption = false
                Task { await startEngine() }
            }
        @unknown default: break
        }
    }

    private func handleConfigChange() {
        guard micOn else { return }
        stopEngine()
        Task { await startEngine() }
    }

    // MARK: Mic / audio engine

    func toggleMic() async {
        if micOn { stopEngine() } else { await startEngine() }
    }

    /// Allocates the bridge for the given rate. A different rate invalidates stored sample indices.
    private func prepareBridge(rate: Double) -> Bool {
        if bridge.isRenderAllocated && abs(bridge.sampleRate - rate) < 0.5 { return true }
        let hadAudio = bridge.isCaptureLoaded
        guard bridge.allocateRenderResources(withSampleRate: rate, maxFrames: 4096) else { return false }
        if hadAudio {
            alertMessage = "The audio device runs at a different sample rate than the loaded audio, so the audio was cleared."
            model.reload()
        }
        return true
    }

    @discardableResult
    func startEngine() async -> Bool {
        if avEngine != nil { return true }
        if starting { return false }
        starting = true
        defer { starting = false }

        guard await AVAudioApplication.requestRecordPermission() else {
            alertMessage = "Microphone access is off. Enable it in Settings > Privacy & Security > Microphone."
            return false
        }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP])
            let wanted = bridge.isRenderAllocated ? bridge.sampleRate : 48_000
            try session.setPreferredSampleRate(wanted)
            try session.setPreferredIOBufferDuration(256.0 / wanted)
            try session.setActive(true)
        } catch {
            alertMessage = "Audio session error: \(error.localizedDescription)"
            return false
        }

        let eng = AVAudioEngine()
        let inFmt = eng.inputNode.outputFormat(forBus: 0)
        guard inFmt.sampleRate >= 8000, inFmt.channelCount > 0 else {
            alertMessage = "No audio input is available."
            return false
        }
        let rate = inFmt.sampleRate
        guard prepareBridge(rate: rate) else {
            alertMessage = "Could not allocate the pitch engine."
            return false
        }
        guard let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                          channels: 1, interleaved: false) else { return false }

        core.ring.reset()
        core.pos.store(0, ordering: .relaxed)
        core.seek.store(Int.min, ordering: .relaxed)
        core.playing.store(false, ordering: .releasing)
        playing = false

        let src = core.makeSourceNode(format: monoFmt)
        let sink = core.makeSinkNode()
        eng.attach(src)
        eng.attach(sink)
        eng.connect(eng.inputNode, to: sink, format: inFmt)
        eng.connect(src, to: eng.mainMixerNode, format: monoFmt)
        eng.prepare()
        do {
            try eng.start()
        } catch {
            alertMessage = "Could not start audio: \(error.localizedDescription)"
            return false
        }

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: eng, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigChange() }
        }
        avEngine = eng
        sourceNode = src
        sinkNode = sink
        micOn = true
        return true
    }

    func stopEngine() {
        core.playing.store(false, ordering: .releasing)
        playing = false
        if let o = configObserver {
            NotificationCenter.default.removeObserver(o)
            configObserver = nil
        }
        if bridge.isCapturing { bridge.stopCapture() }   // finish and analyze a take in progress
        avEngine?.stop()
        if let s = sourceNode { avEngine?.detach(s) }
        if let s = sinkNode { avEngine?.detach(s) }
        avEngine = nil
        sourceNode = nil
        sinkNode = nil
        micOn = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Transport

    func togglePlay() async {
        if playing {
            core.playing.store(false, ordering: .releasing)
            playing = false
            return
        }
        guard bridge.isCaptureLoaded else {
            alertMessage = "Nothing to play yet. Capture or import audio first."
            return
        }
        guard !bridge.isCapturing else { return }
        if !micOn {
            guard await startEngine() else { return }
        }
        bridge.stopAudition()
        let origin = Int(bridge.captureOriginHostSample)
        let start = origin + (bridge.loopEnabled ? Int(bridge.loopStartSample) : 0)
        core.seek.store(start, ordering: .releasing)
        core.playing.store(true, ordering: .releasing)
        playing = true
    }

    // MARK: Import (audio + ghost)

    func requestImport(_ purpose: ImportPurpose) {
        importPurpose = purpose
        showImporter = true
    }

    func handleImported(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        switch importPurpose {
        case .capture: await importCapture(url)
        case .ghost: await importGhost(url)
        }
    }

    private func importCapture(_ url: URL) async {
        guard !bridge.isCapturing else {
            alertMessage = "Stop the capture before importing audio."
            return
        }
        core.playing.store(false, ordering: .releasing)
        playing = false
        bridge.stopAudition()

        if !bridge.isRenderAllocated {
            let r = AVAudioSession.sharedInstance().sampleRate
            guard bridge.allocateRenderResources(withSampleRate: r >= 8000 ? r : 48_000, maxFrames: 4096) else {
                alertMessage = "Could not allocate the pitch engine."
                return
            }
        }
        busy = true
        defer { busy = false }

        let rate = bridge.sampleRate
        let maxSeconds = Double(bridge.captureCapacitySamples) / rate
        do {
            let decoded = try await Task.detached(priority: .userInitiated) {
                try AudioDecoder.decodeMono(url: url, targetRate: rate, maxSeconds: maxSeconds)
            }.value
            model.clearAll()   // resets edits, selection and the view fit
            let ok = decoded.samples.withUnsafeBufferPointer {
                bridge.importMonoFloatSamples($0.baseAddress!, frameCount: $0.count)
            }
            guard ok else {
                alertMessage = "The engine could not load this audio."
                return
            }
            bridge.analyze(withAlgorithm: bridge.algorithm, completion: nil)
            if decoded.truncated { alertMessage = "Only the first 30 seconds were imported." }
        } catch {
            alertMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private func importGhost(_ url: URL) async {
        busy = true
        defer { busy = false }
        do {
            let decoded = try await Task.detached(priority: .userInitiated) {
                try AudioDecoder.decodeMono(url: url, targetRate: nil, maxSeconds: 60)
            }.value
            let data = decoded.samples.withUnsafeBufferPointer { Data(buffer: $0) }
            // Only the extracted f0 contour is kept. The raw reference audio is discarded.
            bridge.loadGhostTrack(fromFloatData: data, sampleRate: decoded.sampleRate) { [weak self] ok in
                if !ok { self?.alertMessage = "Could not extract a pitch contour from that file." }
            }
        } catch {
            alertMessage = "Reference import failed: \(error.localizedDescription)"
        }
    }

    func clearGhost() { bridge.clearGhost() }

    // MARK: Export

    func exportTuned(bitDepth: Int) async {
        guard bridge.isCaptureLoaded, !bridge.isCapturing else {
            alertMessage = "Nothing to export yet."
            return
        }
        busy = true
        defer { busy = false }
        let b = bridge
        let data: Data = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: b.exportProcessedWavData(withBitDepth: bitDepth))
            }
        }
        guard !data.isEmpty else {
            alertMessage = "The export produced no audio."
            return
        }
        exportDocument = WavDocument(data: data)
        showExporter = true
    }
}

// =====================================================================================
// MARK: - Toolbar accessory (Mic, Play, Monitor, Import, Ghost, Export)
// =====================================================================================

struct AppAccessory: View {
    @ObservedObject var engine: StandaloneEngine

    var body: some View {
        HStack(spacing: 8) {
            chip(engine.micOn ? "mic.fill" : "mic.slash", "Mic",
                 tint: engine.micOn ? Color.green.opacity(0.35) : nil) {
                Task { await engine.toggleMic() }
            }
            chip(engine.playing ? "stop.fill" : "play.fill", engine.playing ? "Stop" : "Play",
                 tint: engine.playing ? Theme.accent.opacity(0.45) : nil) {
                Task { await engine.togglePlay() }
            }
            chip("headphones", "Monitor", tint: engine.monitor ? Theme.accent.opacity(0.45) : nil) {
                engine.monitor.toggle()
            }
            chip("square.and.arrow.down", "Import", tint: nil) { engine.requestImport(.capture) }
            Menu {
                Button { engine.requestImport(.ghost) } label: {
                    Label("Load Reference Ghost Track…", systemImage: "waveform.path")
                }
                Button(role: .destructive) { engine.clearGhost() } label: {
                    Label("Clear Reference", systemImage: "xmark")
                }
            } label: {
                pill("waveform.path.ecg", "Ghost", tint: nil)
            }
            Menu {
                Button("Export 16-bit WAV") { Task { await engine.exportTuned(bitDepth: 16) } }
                Button("Export 24-bit WAV") { Task { await engine.exportTuned(bitDepth: 24) } }
            } label: {
                pill("square.and.arrow.up", "Export", tint: nil)
            }
            if engine.busy { ProgressView().controlSize(.small) }
            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1, height: 24)
        }
    }

    private func chip(_ symbol: String, _ title: String, tint: Color?, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { pill(symbol, title, tint: tint) }
            .buttonStyle(.plain)
    }

    private func pill(_ symbol: String, _ title: String, tint: Color?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 12))
            Text(title).font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(tint ?? Color.white.opacity(0.09)))
        .foregroundStyle(Color.primary)
    }
}

// =====================================================================================
// MARK: - App
// =====================================================================================

struct RootView: View {
    @ObservedObject var engine: StandaloneEngine

    var body: some View {
        PitchEditorView(model: engine.model) {
            AppAccessory(engine: engine)
        }
        .ignoresSafeArea(.keyboard)
        .fileImporter(isPresented: $engine.showImporter,
                      allowedContentTypes: [.wav, .mpeg4Audio]) { result in
            switch result {
            case .success(let url):
                Task { await engine.handleImported(url) }
            case .failure(let error):
                engine.alertMessage = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $engine.showExporter,
                      document: engine.exportDocument,
                      contentType: .wav,
                      defaultFilename: "Tuned Vocal") { result in
            if case .failure(let error) = result { engine.alertMessage = error.localizedDescription }
        }
        .alert("Pitch Editor",
               isPresented: Binding(get: { engine.alertMessage != nil },
                                    set: { if !$0 { engine.alertMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(engine.alertMessage ?? "")
        }
    }
}

@main
struct PitchEditorApp: App {
    @StateObject private var engine = StandaloneEngine()

    var body: some Scene {
        WindowGroup {
            RootView(engine: engine)
        }
    }
}
