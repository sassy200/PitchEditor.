#import "PitchEngineBridge.h"

#include <Accelerate/Accelerate.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory>
#include <vector>

#include "PitchEngine.hpp"

using namespace pitcheditor;

static const uint32_t kBridgeMaxChunk = 8192;
static const double kPeaksPerSecond = 100.0;

// =====================================================================================
// NoteBlobModel
// =====================================================================================

@implementation NoteBlobModel

- (instancetype)init {
    self = [super init];
    if (self) {
        _blobId = 0;
        _harmonyParentId = -1;
        _startSample = 0;
        _endSample = 0;
        _timeOffsetSamples = 0;
        _stretchRatio = 1.0f;
        _centerMidi = 60.0f;
        _targetMidi = 60.0f;
        _pitchOffsetSemitones = 0.0f;
        _pitchCenterPercent = 0.0f;
        _pitchDriftPercent = 0.0f;
        _vibratoDepthPercent = 100.0f;
        _formantShiftSemitones = 0.0f;
        _gainDb = 0.0f;
        _sibilanceGainDb = 0.0f;
        _fadeInMs = 5.0f;
        _fadeOutMs = 5.0f;
        _transitionTimeMs = 25.0f;
        _isMuted = NO;
        _isSolo = NO;
        _algorithm = PitchAlgorithmMelodic;
        _f0Points = @[];
        _f0StartSample = 0;
        _f0HopSeconds = 0.005;
        _waveformPeaks = @[];
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    NoteBlobModel *m = [[[self class] allocWithZone:zone] init];
    m.blobId = _blobId;
    m.harmonyParentId = _harmonyParentId;
    m.startSample = _startSample;
    m.endSample = _endSample;
    m.timeOffsetSamples = _timeOffsetSamples;
    m.stretchRatio = _stretchRatio;
    m.centerMidi = _centerMidi;
    m.targetMidi = _targetMidi;
    m.pitchOffsetSemitones = _pitchOffsetSemitones;
    m.pitchCenterPercent = _pitchCenterPercent;
    m.pitchDriftPercent = _pitchDriftPercent;
    m.vibratoDepthPercent = _vibratoDepthPercent;
    m.formantShiftSemitones = _formantShiftSemitones;
    m.gainDb = _gainDb;
    m.sibilanceGainDb = _sibilanceGainDb;
    m.fadeInMs = _fadeInMs;
    m.fadeOutMs = _fadeOutMs;
    m.transitionTimeMs = _transitionTimeMs;
    m.isMuted = _isMuted;
    m.isSolo = _isSolo;
    m.algorithm = _algorithm;
    m.f0Points = _f0Points;
    m.f0StartSample = _f0StartSample;
    m.f0HopSeconds = _f0HopSeconds;
    m.waveformPeaks = _waveformPeaks;
    return m;
}

@end

// =====================================================================================
// Private helpers
// =====================================================================================

@interface PEVisEntry : NSObject
@property (nonatomic, assign) int64_t start;
@property (nonatomic, assign) int64_t end;
@property (nonatomic, assign) uint32_t epoch;
@property (nonatomic, assign) int64_t f0Start;
@property (nonatomic, assign) double hop;
@property (nonatomic, copy) NSArray<NSNumber *> *f0;
@property (nonatomic, copy) NSArray<NSNumber *> *peaks;
@end

@implementation PEVisEntry
@end

static NoteBlobModel *PEModelFromBlob(const NoteBlob &b) {
    NoteBlobModel *m = [[NoteBlobModel alloc] init];
    m.blobId = b.id;
    m.harmonyParentId = b.harmonyParentId;
    m.startSample = b.startSample;
    m.endSample = b.endSample;
    m.timeOffsetSamples = b.timeOffsetSamples;
    m.stretchRatio = b.stretchRatio;
    m.centerMidi = b.centerMidi;
    m.targetMidi = b.targetMidi;
    m.pitchOffsetSemitones = b.p.pitchOffsetSemitones;
    m.pitchCenterPercent = b.p.pitchCenterPercent;
    m.pitchDriftPercent = b.p.pitchDriftPercent;
    m.vibratoDepthPercent = b.p.vibratoDepthPercent;
    m.formantShiftSemitones = b.p.formantShiftSemitones;
    m.gainDb = b.p.gainDb;
    m.sibilanceGainDb = b.p.sibilanceGainDb;
    m.fadeInMs = b.p.fadeInMs;
    m.fadeOutMs = b.p.fadeOutMs;
    m.transitionTimeMs = b.p.transitionTimeMs;
    m.isMuted = b.p.isMuted;
    m.isSolo = b.p.isSolo;
    m.algorithm = b.p.algorithm;
    return m;
}

static BlobParams PEParamsFromModel(NoteBlobModel *m) {
    BlobParams p;
    p.pitchOffsetSemitones = m.pitchOffsetSemitones;
    p.pitchCenterPercent = m.pitchCenterPercent;
    p.pitchDriftPercent = m.pitchDriftPercent;
    p.vibratoDepthPercent = m.vibratoDepthPercent;
    p.formantShiftSemitones = m.formantShiftSemitones;
    p.gainDb = m.gainDb;
    p.sibilanceGainDb = m.sibilanceGainDb;
    p.fadeInMs = m.fadeInMs;
    p.fadeOutMs = m.fadeOutMs;
    p.transitionTimeMs = m.transitionTimeMs;
    p.isMuted = m.isMuted ? true : false;
    p.isSolo = m.isSolo ? true : false;
    p.algorithm = (int32_t)m.algorithm;
    return p;
}

static NoteBlob PEBlobFromModel(NoteBlobModel *m) {
    NoteBlob b;
    b.id = (int32_t)m.blobId;
    b.harmonyParentId = (int32_t)m.harmonyParentId;
    b.startSample = m.startSample;
    b.endSample = m.endSample;
    b.timeOffsetSamples = m.timeOffsetSamples;
    b.stretchRatio = m.stretchRatio;
    b.centerMidi = m.centerMidi;
    b.targetMidi = m.targetMidi;
    b.p = PEParamsFromModel(m);
    return b;
}

static std::vector<int> PEIdVector(NSArray<NSNumber *> *ids) {
    std::vector<int> v;
    v.reserve(ids.count);
    for (NSNumber *n in ids) v.push_back(n.intValue);
    return v;
}

// =====================================================================================
// PitchEngineBridge
// =====================================================================================

@interface PitchEngineBridge () {
    std::unique_ptr<PitchEngine> _engine;
    std::vector<float> _monoIn;
    std::vector<float> _monoOut;
    std::atomic<bool> _bypassFlag;
    std::atomic<uint32_t> _revision;

    dispatch_queue_t _analysisQueue;
    NSMutableDictionary<NSNumber *, PEVisEntry *> *_visCache;
    uint32_t _visEpoch;

    std::vector<float> _peaks;       // complete buckets only
    int _peakBucket;
    bool _peaksInvalid;

    NSInteger _algorithmValue;
    double _lastRate;
}
@end

@implementation PitchEngineBridge

@synthesize hostTransportBlock = _hostTransportBlock;
@synthesize hostMusicalContextBlock = _hostMusicalContextBlock;
@synthesize stateChangedHandler = _stateChangedHandler;

- (instancetype)init {
    self = [super init];
    if (self) {
        _engine.reset(new PitchEngine());
        _monoIn.assign(kBridgeMaxChunk, 0.0f);
        _monoOut.assign(kBridgeMaxChunk, 0.0f);
        _bypassFlag.store(false);
        _revision.store(1);
        dispatch_queue_attr_t attr =
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _analysisQueue = dispatch_queue_create("com.cust.pitcheditor.analysis", attr);
        _visCache = [NSMutableDictionary dictionary];
        _visEpoch = 1;
        _peakBucket = 480;
        _peaksInvalid = true;
        _algorithmValue = PitchAlgorithmMelodic;
        _lastRate = 0.0;
    }
    return self;
}

#pragma mark - Internal bookkeeping

- (void)bump {
    _revision.fetch_add(1, std::memory_order_relaxed);
}

- (void)invalidateVisuals {
    [_visCache removeAllObjects];
    _visEpoch += 1;
    _peaksInvalid = true;
    [self bump];
}

- (void)notifyChanged {
    void (^handler)(void) = _stateChangedHandler;
    if (handler == nil) return;
    if ([NSThread isMainThread]) handler();
    else dispatch_async(dispatch_get_main_queue(), handler);
}

#pragma mark - Lifecycle

- (BOOL)isRenderAllocated { return _engine->isRenderAllocated(); }
- (double)sampleRate { return _engine->sampleRate(); }
- (NSInteger)peaksPerSecond { return (NSInteger)kPeaksPerSecond; }

- (BOOL)allocateRenderResourcesWithSampleRate:(double)sampleRate maxFrames:(NSInteger)maxFrames {
    // A different host sample rate invalidates every stored sample index. The AU layer snapshots
    // its fullState first and re-applies it (resampled) right after this call.
    if (_lastRate > 0.0 && std::fabs(_lastRate - sampleRate) > 0.5) {
        _engine->clearAll();
        [self invalidateVisuals];
    }
    // Pre-allocates every Float32 scratch buffer for up to maxFrames (4096+) inside the engine.
    const bool ok = _engine->allocate(sampleRate, 30.0, (int)maxFrames);
    if (ok) _lastRate = sampleRate;
    return ok ? YES : NO;
}

- (void)deallocateRenderResources {
    _engine->deallocate();
}

#pragma mark - Host integration

- (BOOL)bypass { return _bypassFlag.load(std::memory_order_relaxed) ? YES : NO; }
- (void)setBypass:(BOOL)bypass {
    _bypassFlag.store(bypass ? true : false, std::memory_order_relaxed);
    [self bump];
}

- (void)renderMonoInput:(const float *)input
                 output:(float *)output
             frameCount:(uint32_t)frameCount
     hostSamplePosition:(int64_t)hostSamplePosition
              isPlaying:(BOOL)isPlaying {
    _engine->render(input, output, frameCount, hostSamplePosition, isPlaying ? true : false,
                    _bypassFlag.load(std::memory_order_relaxed));
}

- (AUInternalRenderBlock)makeInternalRenderBlock {
    __unsafe_unretained PitchEngineBridge *bridge = self;
    PitchEngine *engine = _engine.get();
    float *monoIn = _monoIn.data();
    float *monoOut = _monoOut.data();

    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *actionFlags,
                              const AudioTimeStamp *timestamp,
                              AUAudioFrameCount frameCount,
                              NSInteger outputBusNumber,
                              AudioBufferList *outputData,
                              const AURenderEvent *realtimeEventListHead,
                              AURenderPullInputBlock pullInputBlock) {
        if (pullInputBlock == nil) return kAudioUnitErr_NoConnection;

        // 1. Pull the live input straight into the output buffers (pass-through baseline).
        AudioUnitRenderActionFlags pullFlags = 0;
        AUAudioUnitStatus status = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData);
        if (status != noErr) return status;

        const UInt32 nb = outputData->mNumberBuffers;
        if (nb == 0 || frameCount == 0) return noErr;
        for (UInt32 b = 0; b < nb; ++b) {
            if (outputData->mBuffers[b].mData == NULL) return kAudio_ParamError;
        }

        // 2. Host timeline: samplePosition, isPlaying (AUHostTransportStateBlock) and tempo.
        int64_t hostPos = (int64_t)timestamp->mSampleTime;
        bool playing = true;   // hosts without a transport (standalone) are treated as always rolling
        AUHostTransportStateBlock transport = bridge->_hostTransportBlock;
        if (transport != nil) {
            AUHostTransportStateFlags flags = 0;
            double pos = 0.0, cycleStart = 0.0, cycleEnd = 0.0;
            if (transport(&flags, &pos, &cycleStart, &cycleEnd)) {
                hostPos = (int64_t)std::llround(pos);
                playing = (flags & AUHostTransportStateMoving) != 0;
            }
        }
        AUHostMusicalContextBlock musical = bridge->_hostMusicalContextBlock;
        if (musical != nil) {
            double tempo = 0.0;
            if (musical(&tempo, NULL, NULL, NULL, NULL, NULL) && tempo > 1.0) engine->setTempo(tempo);
        }

        const bool bypass = bridge->_bypassFlag.load(std::memory_order_relaxed);
        const bool interleaved = (nb == 1 && outputData->mBuffers[0].mNumberChannels >= 2);
        const UInt32 ich = outputData->mBuffers[0].mNumberChannels;

        UInt32 done = 0;
        while (done < frameCount) {
            const UInt32 n = std::min<UInt32>(frameCount - done, kBridgeMaxChunk);

            // 3. Sum input channels to mono (average, so stereo can never clip the capture).
            if (interleaved) {
                const float *src = (const float *)outputData->mBuffers[0].mData + (size_t)done * ich;
                const float inv = 1.0f / (float)ich;
                for (UInt32 i = 0; i < n; ++i) {
                    float s = 0.0f;
                    for (UInt32 c = 0; c < ich; ++c) s += src[(size_t)i * ich + c];
                    monoIn[i] = s * inv;
                }
            } else {
                std::memcpy(monoIn, (const float *)outputData->mBuffers[0].mData + done, (size_t)n * sizeof(float));
                if (nb > 1) {
                    for (UInt32 b = 1; b < nb; ++b) {
                        const float *src = (const float *)outputData->mBuffers[b].mData + done;
                        vDSP_vadd(monoIn, 1, src, 1, monoIn, 1, (vDSP_Length)n);
                    }
                    const float inv = 1.0f / (float)nb;
                    vDSP_vsmul(monoIn, 1, &inv, monoIn, 1, (vDSP_Length)n);
                }
            }

            // 4. Decide which samples the engine will actually replace (pre-render state).
            const int64_t pos = hostPos + (int64_t)done;
            const bool capturing = engine->isCapturing();
            const int64_t len = engine->captureLength();
            const bool auditioning = engine->isAuditioning();
            int rs = 0, re = 0;
            if (!bypass && !capturing && len > 0) {
                if (auditioning) {
                    re = (int)n;
                } else if (playing) {
                    const int64_t origin = engine->captureOrigin();
                    const int64_t lo = std::max<int64_t>(0, origin - pos);
                    const int64_t hi = std::min<int64_t>((int64_t)n, origin + len - pos);
                    if (hi > lo) { rs = (int)lo; re = (int)hi; }
                }
            }

            // 5. Engine render (mono in, mono out). Capture, passthrough and playback live in the engine.
            engine->render(monoIn, monoOut, n, pos, playing, bypass);

            // 6. Write the processed mono signal to ALL output channels where the engine replaced audio.
            //    Everywhere else the pulled stereo input stays untouched.
            if (re > rs) {
                if (interleaved) {
                    float *dst = (float *)outputData->mBuffers[0].mData + (size_t)done * ich;
                    for (int i = rs; i < re; ++i) {
                        const float v = monoOut[i];
                        for (UInt32 c = 0; c < ich; ++c) dst[(size_t)i * ich + c] = v;
                    }
                } else {
                    for (UInt32 b = 0; b < nb; ++b) {
                        float *dst = (float *)outputData->mBuffers[b].mData + done;
                        std::memcpy(dst + rs, monoOut + rs, (size_t)(re - rs) * sizeof(float));
                    }
                }
            }
            done += n;
        }
        return noErr;
    };
}

#pragma mark - Transport read-back

- (int64_t)playheadSample { return _engine->playheadSample(); }
- (BOOL)isPlaying { return _engine->isPlaying() ? YES : NO; }
- (double)tempoBPM { return _engine->tempo(); }
- (uint32_t)modelRevision { return _revision.load(std::memory_order_relaxed); }

#pragma mark - Capture

- (BOOL)isCapturing { return _engine->isCapturing() ? YES : NO; }
- (BOOL)isCaptureLoaded { return _engine->captureLength() > 0 ? YES : NO; }
- (int64_t)captureLengthSamples { return _engine->captureLength(); }
- (int64_t)captureCapacitySamples { return _engine->captureCapacity(); }
- (int64_t)captureOriginHostSample { return _engine->captureOrigin(); }
- (NSInteger)algorithm { return _algorithmValue; }
- (void)setAlgorithm:(NSInteger)algorithm {
    _algorithmValue = std::max<NSInteger>(0, std::min<NSInteger>(2, algorithm));
}

- (void)startCapture {
    _engine->stopAudition();
    _engine->requestCapture();   // clears blobs/undo; origin is latched on the next render() call
    [self invalidateVisuals];
    [self notifyChanged];
}

- (void)stopCapture {
    _engine->stopCapture();
    [self analyzeWithAlgorithm:_algorithmValue completion:nil];
}

- (BOOL)consumeAutoStop {
    return _engine->consumeAutoStop() ? YES : NO;
}

- (BOOL)importMonoFloatSamples:(const float *)samples frameCount:(NSInteger)frameCount {
    if (frameCount <= 0) return NO;
    const bool ok = _engine->loadFloatAudio(samples, (int64_t)frameCount);
    [self invalidateVisuals];
    [self notifyChanged];
    return ok ? YES : NO;
}

- (void)analyzeWithAlgorithm:(NSInteger)algorithm completion:(void (^)(void))completion {
    self.algorithm = algorithm;
    const int algo = (int)_algorithmValue;
    dispatch_async(_analysisQueue, ^{
        self->_engine->analyze(algo);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self invalidateVisuals];
            if (completion) completion();
            [self notifyChanged];
        });
    });
}

- (void)rebuildAnalysisWithAlgorithm:(NSInteger)algorithm completion:(void (^)(void))completion {
    self.algorithm = algorithm;
    const int algo = (int)_algorithmValue;
    dispatch_async(_analysisQueue, ^{
        self->_engine->rebuildAnalysis(algo);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self invalidateVisuals];
            if (completion) completion();
            [self notifyChanged];
        });
    });
}

- (void)clearAll {
    _engine->clearAll();
    [self invalidateVisuals];
    [self notifyChanged];
}

#pragma mark - Waveform peaks (incremental, ~100 per second)

- (void)updatePeaks {
    const double sr = _engine->sampleRate();
    const int bucket = std::max(1, std::min(2048, (int)std::lround(sr / kPeaksPerSecond)));
    const int64_t len = _engine->captureLength();
    const int16_t *cap = _engine->captureData();
    if (_peaksInvalid || bucket != _peakBucket || len < (int64_t)_peaks.size() * (int64_t)bucket) {
        _peaks.clear();
        _peakBucket = bucket;
        _peaksInvalid = false;
    }
    if (cap == nullptr || len <= 0) { _peaks.clear(); return; }
    if (_peaks.capacity() < 3200) _peaks.reserve(3200);

    const int64_t full = len / bucket;
    float tmp[2048];
    const float scale = 1.0f / 32768.0f;
    for (int64_t i = (int64_t)_peaks.size(); i < full; ++i) {
        vDSP_vflt16(cap + i * bucket, 1, tmp, 1, (vDSP_Length)bucket);
        float m = 0.0f;
        vDSP_maxmgv(tmp, 1, &m, (vDSP_Length)bucket);
        _peaks.push_back(m * scale);
    }
}

- (std::vector<float>)peaksSnapshot {
    std::vector<float> v(_peaks);
    const int64_t len = _engine->captureLength();
    const int16_t *cap = _engine->captureData();
    const int bucket = std::max(1, _peakBucket);
    const int rem = (int)(len % bucket);
    if (rem > 0 && cap != nullptr) {
        float tmp[2048];
        const int64_t start = (len / bucket) * bucket;
        vDSP_vflt16(cap + start, 1, tmp, 1, (vDSP_Length)rem);
        float m = 0.0f;
        vDSP_maxmgv(tmp, 1, &m, (vDSP_Length)rem);
        v.push_back(m / 32768.0f);
    }
    return v;
}

- (NSArray<NSNumber *> *)allWaveformPeaks {
    [self updatePeaks];
    const std::vector<float> snap = [self peaksSnapshot];
    NSMutableArray<NSNumber *> *out = [NSMutableArray arrayWithCapacity:snap.size()];
    for (float p : snap) [out addObject:@(p)];
    return out;
}

- (NSData *)waveformPeaksData {
    [self updatePeaks];
    const std::vector<float> snap = [self peaksSnapshot];
    return [NSData dataWithBytes:snap.data() length:snap.size() * sizeof(float)];
}

#pragma mark - Blob model

- (NSInteger)nextBlobId { return _engine->nextBlobId(); }

- (void)fillContoursForModel:(NoteBlobModel *)m
                        blob:(const NoteBlob &)b
                       peaks:(const std::vector<float> &)peaks
                    analysis:(const std::shared_ptr<const AnalysisData> &)an {
    PEVisEntry *e = _visCache[@(b.id)];
    if (e == nil || e.start != b.startSample || e.end != b.endSample || e.epoch != _visEpoch) {
        e = [[PEVisEntry alloc] init];
        e.start = b.startSample;
        e.end = b.endSample;
        e.epoch = _visEpoch;

        NSMutableArray<NSNumber *> *f0 = [NSMutableArray array];
        int64_t f0Start = b.startSample;
        double hopSeconds = 0.005;
        if (an && an->numFrames > 0 && an->hop > 0) {
            const int hop = an->hop;
            const int fa = (int)std::max<int64_t>(0, b.startSample / hop);
            const int fb = (int)std::min<int64_t>(an->numFrames, (b.endSample + hop - 1) / hop);
            for (int i = fa; i < fb; ++i) {
                [f0 addObject:an->voiced[(size_t)i] ? @(an->midi[(size_t)i]) : @(-1.0f)];
            }
            f0Start = (int64_t)fa * hop;
            hopSeconds = (double)hop / _engine->sampleRate();
        }
        e.f0 = f0;
        e.f0Start = f0Start;
        e.hop = hopSeconds;

        NSMutableArray<NSNumber *> *pk = [NSMutableArray array];
        const int bucket = std::max(1, _peakBucket);
        const int64_t i0 = std::max<int64_t>(0, b.startSample / bucket);
        const int64_t i1 = std::min<int64_t>((int64_t)peaks.size(), (b.endSample + bucket - 1) / bucket);
        for (int64_t i = i0; i < i1; ++i) [pk addObject:@(peaks[(size_t)i])];
        e.peaks = pk;

        _visCache[@(b.id)] = e;
    }
    m.f0Points = e.f0;
    m.f0StartSample = e.f0Start;
    m.f0HopSeconds = e.hop;
    m.waveformPeaks = e.peaks;
}

- (NSArray<NoteBlobModel *> *)blobModels {
    return [self blobModelsWithContours:YES];
}

- (NSArray<NoteBlobModel *> *)blobModelsWithContours:(BOOL)includeContours {
    const std::vector<NoteBlob> blobs = _engine->blobs();
    NSMutableArray<NoteBlobModel *> *out = [NSMutableArray arrayWithCapacity:blobs.size()];
    std::vector<float> peaks;
    std::shared_ptr<const AnalysisData> an;
    if (includeContours) {
        [self updatePeaks];
        peaks = [self peaksSnapshot];
        an = _engine->analysisData();
    }
    for (const NoteBlob &b : blobs) {
        NoteBlobModel *m = PEModelFromBlob(b);
        if (includeContours) [self fillContoursForModel:m blob:b peaks:peaks analysis:an];
        [out addObject:m];
    }
    return out;
}

- (NoteBlobModel *)blobWithId:(NSInteger)blobId {
    NoteBlob b;
    if (!_engine->getBlob((int)blobId, b)) return nil;
    NoteBlobModel *m = PEModelFromBlob(b);
    [self updatePeaks];
    const std::vector<float> peaks = [self peaksSnapshot];
    std::shared_ptr<const AnalysisData> an = _engine->analysisData();
    [self fillContoursForModel:m blob:b peaks:peaks analysis:an];
    return m;
}

#pragma mark - Edits

- (void)beginEdit {
    _engine->beginEdit();
    [self bump];
}

- (BOOL)setBlobParameters:(NoteBlobModel *)model registerUndo:(BOOL)registerUndo {
    const bool ok = _engine->setBlobParameters((int)model.blobId, PEParamsFromModel(model),
                                               registerUndo ? true : false);
    if (ok) [self bump];
    return ok ? YES : NO;
}

- (BOOL)setBlobTimingWithId:(NSInteger)blobId
          timeOffsetSamples:(int64_t)timeOffsetSamples
               stretchRatio:(float)stretchRatio
               registerUndo:(BOOL)registerUndo {
    const bool ok = _engine->setBlobTiming((int)blobId, timeOffsetSamples, stretchRatio,
                                           registerUndo ? true : false);
    if (ok) [self bump];
    return ok ? YES : NO;
}

- (NSInteger)splitBlob:(NSInteger)blobId atSample:(int64_t)timelineSample {
    const int id = _engine->splitBlob((int)blobId, timelineSample);
    if (id >= 0) { [self invalidateVisuals]; }
    return id;
}

- (NSInteger)glueBlob:(NSInteger)blobIdA withBlob:(NSInteger)blobIdB {
    const int id = _engine->glueBlobs((int)blobIdA, (int)blobIdB);
    if (id >= 0) { [self invalidateVisuals]; }
    return id;
}

- (NSInteger)duplicateBlobAsHarmony:(NSInteger)blobId semitoneShift:(float)semitoneShift {
    const int id = _engine->duplicateBlobAsHarmony((int)blobId, semitoneShift);
    if (id >= 0) { [self bump]; }
    return id;
}

- (BOOL)removeBlob:(NSInteger)blobId {
    const bool ok = _engine->removeBlob((int)blobId);
    if (ok) [self bump];
    return ok ? YES : NO;
}

- (BOOL)resetBlob:(NSInteger)blobId {
    const bool ok = _engine->resetBlob((int)blobId);
    if (ok) [self bump];
    return ok ? YES : NO;
}

- (NSInteger)applyCorrectPitchMacroToBlobIds:(NSArray<NSNumber *> *)blobIds
                               centerPercent:(float)centerPercent
                                driftPercent:(float)driftPercent {
    const std::vector<int> ids = PEIdVector(blobIds);   // empty = apply to all
    const int n = _engine->applyCorrectPitchMacro(ids.data(), (int)ids.size(), centerPercent, driftPercent);
    [self bump];
    return n;
}

- (NSInteger)applyQuantizeTimeMacroToBlobIds:(NSArray<NSNumber *> *)blobIds
                                     percent:(float)percent
                                beatFraction:(double)beatFraction {
    const std::vector<int> ids = PEIdVector(blobIds);
    const double bpm = std::max(20.0, _engine->tempo());
    const double grid = _engine->sampleRate() * 60.0 / bpm * std::max(0.0625, beatFraction);
    const int n = _engine->applyQuantizeTimeMacro(ids.data(), (int)ids.size(), percent,
                                                  (int64_t)std::llround(grid));
    [self bump];
    return n;
}

- (void)restoreBlobModels:(NSArray<NoteBlobModel *> *)models nextBlobId:(NSInteger)nextBlobId {
    std::vector<NoteBlob> blobs;
    blobs.reserve(models.count);
    for (NoteBlobModel *m in models) blobs.push_back(PEBlobFromModel(m));
    _engine->restoreBlobs(blobs, (int)nextBlobId);
    [self invalidateVisuals];
}

#pragma mark - Undo / Redo

- (BOOL)canUndo { return _engine->canUndo() ? YES : NO; }
- (BOOL)canRedo { return _engine->canRedo() ? YES : NO; }

- (BOOL)undo {
    const bool ok = _engine->undo();
    if (ok) [self invalidateVisuals];
    return ok ? YES : NO;
}

- (BOOL)redo {
    const bool ok = _engine->redo();
    if (ok) [self invalidateVisuals];
    return ok ? YES : NO;
}

#pragma mark - Scale, key, loop

- (NSInteger)scaleMode { return _engine->scale().mode; }
- (NSInteger)scaleRoot { return _engine->scale().root; }
- (BOOL)scaleIsMinor { return _engine->scale().mask == 0x5AD ? YES : NO; }

- (void)setScaleMode:(NSInteger)mode root:(NSInteger)root isMinor:(BOOL)isMinor {
    _engine->setScale((int)mode, (int)root, isMinor ? 1 : 0);
    [self bump];
}

- (BOOL)autoDetectKey {
    int root = 0, minor = 0;
    if (!_engine->detectKey(root, minor)) return NO;
    _engine->setScale(PitchSnapModeScale, root, minor);
    [self bump];
    [self notifyChanged];
    return YES;
}

- (double)snapMidi:(double)midi {
    const ScaleSettings sc = _engine->scale();
    if (sc.mode == PitchSnapModeFree) return midi;
    if (sc.mode == PitchSnapModeChromatic) return std::round(midi);
    const int base = (int)std::lround(midi);
    double best = std::round(midi);
    double bestDist = 1e9;
    for (int c = base - 3; c <= base + 3; ++c) {
        const int pc = (((c - sc.root) % 12) + 12) % 12;
        if (sc.mask & (1 << pc)) {
            const double d = std::fabs((double)c - midi);
            if (d < bestDist) { bestDist = d; best = (double)c; }
        }
    }
    return best;
}

- (int64_t)loopStartSample { return _engine->loopStart(); }
- (int64_t)loopEndSample { return _engine->loopEnd(); }
- (BOOL)loopEnabled { return _engine->loopEnabled() ? YES : NO; }

- (void)setLoopStart:(int64_t)startSample end:(int64_t)endSample enabled:(BOOL)enabled {
    _engine->setLoop(startSample, endSample, enabled ? true : false);
    [self bump];
}

#pragma mark - Audition

- (BOOL)isAuditioning { return _engine->isAuditioning() ? YES : NO; }

- (void)auditionBlob:(NSInteger)blobId {
    _engine->auditionBlob((int)blobId);
}

- (void)auditionRegionFrom:(int64_t)startSample to:(int64_t)endSample loop:(BOOL)loop {
    _engine->auditionRegion(startSample, endSample, loop ? true : false);
}

- (void)auditionCycleRegion {
    if (!_engine->loopEnabled() || _engine->loopEnd() <= _engine->loopStart()) return;
    _engine->auditionRegion(_engine->loopStart(), _engine->loopEnd(), true);
}

- (void)stopAudition {
    _engine->stopAudition();
}

#pragma mark - Ghost track

- (void)loadGhostTrackFromFloatData:(NSData *)monoFloat32Data
                         sampleRate:(double)sampleRate
                         completion:(void (^)(BOOL))completion {
    const int algo = (int)_algorithmValue;
    dispatch_async(_analysisQueue, ^{
        std::vector<float> hz;
        double hop = 0.005;
        const float *samples = (const float *)monoFloat32Data.bytes;
        const int64_t frames = (int64_t)(monoFloat32Data.length / sizeof(float));
        const bool ok = PitchEngine::extractGhostContour(samples, frames, sampleRate, algo, hz, hop);
        if (ok) self->_engine->setGhostContour(hz, hop);   // f0 points only, never raw audio
        dispatch_async(dispatch_get_main_queue(), ^{
            [self bump];
            if (completion) completion(ok ? YES : NO);
            [self notifyChanged];
        });
    });
}

- (NSArray<NSNumber *> *)ghostContourMidi {
    std::vector<float> hz;
    double hop = 0.005;
    if (!_engine->getGhostContour(hz, hop)) return @[];
    NSMutableArray<NSNumber *> *out = [NSMutableArray arrayWithCapacity:hz.size()];
    for (float f : hz) {
        if (f > 0.0f) [out addObject:@(69.0 + 12.0 * std::log2((double)f / 440.0))];
        else [out addObject:@(-1.0)];
    }
    return out;
}

- (double)ghostHopSeconds {
    std::vector<float> hz;
    double hop = 0.005;
    _engine->getGhostContour(hz, hop);
    return hop;
}

- (NSData *)ghostContourData {
    std::vector<float> hz;
    double hop = 0.005;
    if (!_engine->getGhostContour(hz, hop)) return [NSData data];
    return [NSData dataWithBytes:hz.data() length:hz.size() * sizeof(float)];
}

- (void)restoreGhostContourData:(NSData *)hzFloat32Data hopSeconds:(double)hopSeconds {
    const size_t count = hzFloat32Data.length / sizeof(float);
    if (count == 0) return;
    std::vector<float> hz(count);
    std::memcpy(hz.data(), hzFloat32Data.bytes, count * sizeof(float));
    _engine->setGhostContour(hz, hopSeconds);
    [self bump];
}

- (void)clearGhost {
    _engine->clearGhost();
    [self bump];
    [self notifyChanged];
}

#pragma mark - Export

- (NSData *)exportProcessedWavData {
    return [self exportProcessedWavDataWithBitDepth:16];
}

- (NSData *)exportProcessedWavDataWithBitDepth:(NSInteger)bitDepth {
    const std::vector<uint8_t> wav = _engine->exportWav(bitDepth == 24 ? 24 : 16);
    if (wav.empty()) return [NSData data];
    return [NSData dataWithBytes:wav.data() length:wav.size()];
}

#pragma mark - State persistence primitives

- (NSData *)captureInt16Data {
    const int64_t n = _engine->captureLength();
    const int16_t *p = _engine->captureData();
    if (n <= 0 || p == nullptr) return [NSData data];
    return [NSData dataWithBytesNoCopy:(void *)p
                                length:(NSUInteger)n * sizeof(int16_t)
                          freeWhenDone:NO];
}

- (BOOL)restoreCaptureInt16Data:(NSData *)data
               sourceSampleRate:(double)sourceSampleRate
               originHostSample:(int64_t)originHostSample {
    const int64_t frames = (int64_t)(data.length / sizeof(int16_t));
    if (frames <= 0) return NO;
    const int16_t *pcm = (const int16_t *)data.bytes;
    const double sr = _engine->sampleRate();
    bool ok = false;

    if (sourceSampleRate > 0.0 && std::fabs(sourceSampleRate - sr) > 0.5) {
        // Host sample rate changed since the state was saved: linear resample off the audio thread.
        const double ratio = sr / sourceSampleRate;
        const int64_t outN = std::min<int64_t>((int64_t)std::llround((double)frames * ratio),
                                               _engine->captureCapacity());
        if (outN <= 0) return NO;
        std::vector<int16_t> out((size_t)outN);
        for (int64_t i = 0; i < outN; ++i) {
            const double u = (double)i / ratio;
            const int64_t i0 = (int64_t)u;
            const int64_t i1 = std::min<int64_t>(i0 + 1, frames - 1);
            const double fr = u - (double)i0;
            const double v = (double)pcm[std::min<int64_t>(i0, frames - 1)] * (1.0 - fr) + (double)pcm[i1] * fr;
            out[(size_t)i] = (int16_t)std::lround(std::max(-32768.0, std::min(32767.0, v)));
        }
        ok = _engine->restoreCapture(out.data(), outN, (int64_t)std::llround((double)originHostSample * ratio));
    } else {
        ok = _engine->restoreCapture(pcm, frames, originHostSample);
    }
    [self invalidateVisuals];
    return ok ? YES : NO;
}

@end
