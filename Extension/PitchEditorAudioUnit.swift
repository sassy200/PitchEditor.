import AudioToolbox
import AVFoundation
import Foundation

// MARK: - State keys

private enum StateKey {
    static let version = "peVersion"
    static let sampleRate = "peSampleRate"
    static let algorithm = "peAlgorithm"
    static let origin = "peCaptureOriginHostSample"
    static let frames = "peCaptureFrames"
    static let capture = "peCaptureLZFSE"
    static let nextBlobId = "peNextBlobId"
    static let blobs = "peBlobs"
    static let scale = "peScale"
    static let loop = "peLoop"
    static let ghost = "peGhostLZFSE"
    static let ghostHop = "peGhostHop"
}

// MARK: - Audio Unit

public final class PitchEditorAudioUnit: AUAudioUnit {

    /// Shared engine bridge. The view controller drives all editing through this object.
    public let bridge = PitchEngineBridge()

    private var inputBusArray: AUAudioUnitBusArray!
    private var outputBusArray: AUAudioUnitBusArray!
    private var engineRenderBlock: AUInternalRenderBlock!
    private var pendingState: [String: Any]?

    // MARK: Init

    public override init(componentDescription: AudioComponentDescription,
                         options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)

        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw NSError(domain: NSOSStatusErrorDomain,
                          code: Int(kAudioUnitErr_FormatNotSupported),
                          userInfo: nil)
        }
        let inBus = try AUAudioUnitBus(format: format)
        let outBus = try AUAudioUnitBus(format: format)
        inBus.maximumChannelCount = 2
        outBus.maximumChannelCount = 2
        inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inBus])
        outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outBus])

        maximumFramesToRender = 4096
        engineRenderBlock = bridge.makeInternalRenderBlock()
    }

    // MARK: AUAudioUnit overrides

    public override var inputBusses: AUAudioUnitBusArray { inputBusArray }
    public override var outputBusses: AUAudioUnitBusArray { outputBusArray }
    public override var internalRenderBlock: AUInternalRenderBlock { engineRenderBlock }

    /// Mono and stereo compatible: 1-in/1-out and 2-in/2-out.
    public override var channelCapabilities: [NSNumber]? {
        [NSNumber(value: 1), NSNumber(value: 1), NSNumber(value: 2), NSNumber(value: 2)]
    }

    public override var shouldBypassEffect: Bool {
        get { bridge.bypass }
        set { bridge.bypass = newValue }
    }

    public override var latency: TimeInterval { 0 }
    public override var tailTime: TimeInterval { 0 }

    public override func allocateRenderResources() throws {
        try super.allocateRenderResources()

        let sampleRate = outputBusArray[0].format.sampleRate
        let maxFrames = max(4096, Int(maximumFramesToRender))

        // A new host sample rate would invalidate every stored sample index, so keep a
        // transient copy of the compressed state and re-apply it (resampled) after allocation.
        if bridge.isCaptureLoaded,
           abs(bridge.sampleRate - sampleRate) > 0.5,
           pendingState == nil {
            pendingState = buildState()
        }

        guard bridge.allocateRenderResources(withSampleRate: sampleRate, maxFrames: maxFrames) else {
            super.deallocateRenderResources()
            throw NSError(domain: NSOSStatusErrorDomain,
                          code: Int(kAudioUnitErr_FailedInitialization),
                          userInfo: nil)
        }

        bridge.hostTransportBlock = transportStateBlock
        bridge.hostMusicalContextBlock = musicalContextBlock

        if let state = pendingState {
            pendingState = nil
            runOnMain { [weak self] in self?.apply(state: state) }
        }
    }

    public override func deallocateRenderResources() {
        bridge.deallocateRenderResources()
        bridge.hostTransportBlock = nil
        bridge.hostMusicalContextBlock = nil
        super.deallocateRenderResources()
    }

    // MARK: Compressed fullState persistence

    public override var fullState: [String: Any]? {
        get { buildState() }
        set {
            super.fullState = newValue
            guard let state = newValue, state[StateKey.version] != nil else { return }
            if bridge.isRenderAllocated {
                runOnMain { [weak self] in self?.apply(state: state) }
            } else {
                // Hosts usually restore state before allocateRenderResources(); apply it afterwards.
                pendingState = state
            }
        }
    }

    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    private func buildState() -> [String: Any]? {
        var state = super.fullState ?? [String: Any]()
        state[StateKey.version] = 1
        state[StateKey.sampleRate] = bridge.sampleRate
        state[StateKey.algorithm] = bridge.algorithm
        state[StateKey.origin] = Int(bridge.captureOriginHostSample)
        state[StateKey.nextBlobId] = bridge.nextBlobId

        let frames = Int(bridge.captureLengthSamples)
        state[StateKey.frames] = frames
        if frames > 0 {
            let pcm = bridge.captureInt16Data()
            if let packed = try? (pcm as NSData).compressed(using: .lzfse) {
                state[StateKey.capture] = packed as Data
            }
        }

        state[StateKey.blobs] = bridge.blobModels(withContours: false).map { $0.stateDictionary() }
        state[StateKey.scale] = [
            "mode": bridge.scaleMode,
            "root": bridge.scaleRoot,
            "minor": bridge.scaleIsMinor
        ] as [String: Any]
        state[StateKey.loop] = [
            "start": NSNumber(value: bridge.loopStartSample),
            "end": NSNumber(value: bridge.loopEndSample),
            "enabled": bridge.loopEnabled
        ] as [String: Any]

        let ghost = bridge.ghostContourData()
        if !ghost.isEmpty, let packed = try? (ghost as NSData).compressed(using: .lzfse) {
            state[StateKey.ghost] = packed as Data
            state[StateKey.ghostHop] = bridge.ghostHopSeconds
        }
        return state
    }

    private func apply(state: [String: Any]) {
        guard (state[StateKey.version] as? Int) == 1, bridge.isRenderAllocated else { return }

        let engineRate = bridge.sampleRate
        let savedRate = (state[StateKey.sampleRate] as? Double) ?? engineRate
        let ratio = savedRate > 0 ? engineRate / savedRate : 1.0
        func scaled(_ value: Int64) -> Int64 {
            abs(ratio - 1.0) < 1e-9 ? value : Int64((Double(value) * ratio).rounded())
        }

        if let algo = state[StateKey.algorithm] as? Int { bridge.algorithm = algo }

        // 1. Int16 capture buffer (LZFSE) + captureOriginHostSample.
        var loaded = false
        if let packed = state[StateKey.capture] as? Data,
           let frames = state[StateKey.frames] as? Int, frames > 0,
           let raw = try? (packed as NSData).decompressed(using: .lzfse),
           raw.length == frames * MemoryLayout<Int16>.size {
            let origin = Int64((state[StateKey.origin] as? Int) ?? 0)
            loaded = bridge.restoreCaptureInt16Data(raw as Data,
                                                    sourceSampleRate: savedRate,
                                                    originHostSample: origin)
        }

        // 2. Scale settings and cycle loop markers.
        if let sc = state[StateKey.scale] as? [String: Any] {
            bridge.setScaleMode((sc["mode"] as? Int) ?? 0,
                                root: (sc["root"] as? Int) ?? 0,
                                isMinor: (sc["minor"] as? Bool) ?? false)
        }
        if let lp = state[StateKey.loop] as? [String: Any] {
            let start = (lp["start"] as? NSNumber)?.int64Value ?? 0
            let end = (lp["end"] as? NSNumber)?.int64Value ?? 0
            bridge.setLoopStart(scaled(start), end: scaled(end), enabled: (lp["enabled"] as? Bool) ?? false)
        }

        // 3. Every NoteBlob edit.
        if loaded, let dicts = state[StateKey.blobs] as? [[String: Any]] {
            let models = dicts.map { NoteBlobModel(state: $0, sampleScale: ratio) }
            bridge.restoreBlobModels(models, nextBlobId: (state[StateKey.nextBlobId] as? Int) ?? 1)
        }

        // 4. Ghost contour (f0 points only).
        if let packed = state[StateKey.ghost] as? Data,
           let hop = state[StateKey.ghostHop] as? Double,
           let raw = try? (packed as NSData).decompressed(using: .lzfse) {
            bridge.restoreGhostContourData(raw as Data, hopSeconds: hop)
        }

        // 5. f0/epoch analysis is derived data: rebuild it in the background, keeping all edits.
        if loaded {
            bridge.rebuildAnalysis(withAlgorithm: bridge.algorithm, completion: nil)
        }
    }
}

// MARK: - NoteBlobModel <-> property list

extension NoteBlobModel {

    convenience init(state d: [String: Any], sampleScale r: Double) {
        self.init()
        func int64(_ key: String) -> Int64 { (d[key] as? NSNumber)?.int64Value ?? 0 }
        func float(_ key: String, _ fallback: Float) -> Float { (d[key] as? NSNumber)?.floatValue ?? fallback }
        func bool(_ key: String) -> Bool { (d[key] as? NSNumber)?.boolValue ?? false }
        func scaled(_ value: Int64) -> Int64 {
            abs(r - 1.0) < 1e-9 ? value : Int64((Double(value) * r).rounded())
        }

        blobId = (d["id"] as? NSNumber)?.intValue ?? 0
        harmonyParentId = (d["parent"] as? NSNumber)?.intValue ?? -1
        startSample = scaled(int64("start"))
        endSample = scaled(int64("end"))
        timeOffsetSamples = scaled(int64("offset"))
        stretchRatio = float("stretch", 1.0)
        centerMidi = float("center", 60.0)
        targetMidi = float("target", 60.0)
        pitchOffsetSemitones = float("pOff", 0.0)
        pitchCenterPercent = float("pCen", 0.0)
        pitchDriftPercent = float("pDrift", 0.0)
        vibratoDepthPercent = float("vib", 100.0)
        formantShiftSemitones = float("formant", 0.0)
        gainDb = float("gain", 0.0)
        sibilanceGainDb = float("sib", 0.0)
        fadeInMs = float("fin", 5.0)
        fadeOutMs = float("fout", 5.0)
        transitionTimeMs = float("trans", 25.0)
        isMuted = bool("mute")
        isSolo = bool("solo")
        algorithm = (d["algo"] as? NSNumber)?.intValue ?? 0
    }

    func stateDictionary() -> [String: Any] {
        [
            "id": blobId,
            "parent": harmonyParentId,
            "start": NSNumber(value: startSample),
            "end": NSNumber(value: endSample),
            "offset": NSNumber(value: timeOffsetSamples),
            "stretch": stretchRatio,
            "center": centerMidi,
            "target": targetMidi,
            "pOff": pitchOffsetSemitones,
            "pCen": pitchCenterPercent,
            "pDrift": pitchDriftPercent,
            "vib": vibratoDepthPercent,
            "formant": formantShiftSemitones,
            "gain": gainDb,
            "sib": sibilanceGainDb,
            "fin": fadeInMs,
            "fout": fadeOutMs,
            "trans": transitionTimeMs,
            "mute": isMuted,
            "solo": isSolo,
            "algo": algorithm
        ]
    }
}
