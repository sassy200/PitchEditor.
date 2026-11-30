#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, PitchAlgorithm) {
    PitchAlgorithmMelodic = 0,
    PitchAlgorithmBass = 1,
    PitchAlgorithmPercussive = 2
};

typedef NS_ENUM(NSInteger, PitchSnapMode) {
    PitchSnapModeFree = 0,
    PitchSnapModeChromatic = 1,
    PitchSnapModeScale = 2
};

/// Plain data model for one Melodyne-style note blob. No audio is ever stored here.
@interface NoteBlobModel : NSObject <NSCopying>

@property (nonatomic, assign) NSInteger blobId;
@property (nonatomic, assign) NSInteger harmonyParentId;      // -1 = original take
@property (nonatomic, assign) int64_t startSample;            // capture-relative, source domain
@property (nonatomic, assign) int64_t endSample;              // exclusive
@property (nonatomic, assign) int64_t timeOffsetSamples;      // 0 = untouched
@property (nonatomic, assign) float stretchRatio;             // 1 = untouched
@property (nonatomic, assign) float centerMidi;               // mean detected pitch
@property (nonatomic, assign) float targetMidi;               // nearest valid note under current snap

@property (nonatomic, assign) float pitchOffsetSemitones;     // 0.0
@property (nonatomic, assign) float pitchCenterPercent;       // 0
@property (nonatomic, assign) float pitchDriftPercent;        // 0
@property (nonatomic, assign) float vibratoDepthPercent;      // 100
@property (nonatomic, assign) float formantShiftSemitones;    // 0.0
@property (nonatomic, assign) float gainDb;                   // 0.0
@property (nonatomic, assign) float sibilanceGainDb;          // 0.0
@property (nonatomic, assign) float fadeInMs;                 // 5.0
@property (nonatomic, assign) float fadeOutMs;                // 5.0
@property (nonatomic, assign) float transitionTimeMs;         // 25.0
@property (nonatomic, assign) BOOL isMuted;                   // NO
@property (nonatomic, assign) BOOL isSolo;                    // NO
@property (nonatomic, assign) NSInteger algorithm;            // PitchAlgorithm

/// MIDI note numbers (float) per analysis frame; -1 marks an unvoiced frame.
@property (nonatomic, copy) NSArray<NSNumber *> *f0Points;
@property (nonatomic, assign) int64_t f0StartSample;          // sample position of f0Points[0]
@property (nonatomic, assign) double f0HopSeconds;            // time between f0Points
/// Downsampled absolute peaks (0...1) at ~100 peaks per second, covering this blob's source span.
@property (nonatomic, copy) NSArray<NSNumber *> *waveformPeaks;

@end

@interface PitchEngineBridge : NSObject

#pragma mark - Lifecycle

@property (nonatomic, readonly) BOOL isRenderAllocated;
@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) NSInteger peaksPerSecond;

- (BOOL)allocateRenderResourcesWithSampleRate:(double)sampleRate maxFrames:(NSInteger)maxFrames;
- (void)deallocateRenderResources;

#pragma mark - Host integration

@property (nonatomic, copy, nullable) AUHostTransportStateBlock hostTransportBlock;
@property (nonatomic, copy, nullable) AUHostMusicalContextBlock hostMusicalContextBlock;
/// Called on the main queue after async analysis, state restore or any change the UI should redraw for.
@property (nonatomic, copy, nullable) void (^stateChangedHandler)(void);
@property (nonatomic, assign) BOOL bypass;

/// Complete AUv3 render block: pulls input, sums to mono, runs the engine, writes mono to all outputs.
- (AUInternalRenderBlock)makeInternalRenderBlock;

/// Simple mono render entry point for the standalone app.
- (void)renderMonoInput:(const float *)input
                 output:(float *)output
             frameCount:(uint32_t)frameCount
     hostSamplePosition:(int64_t)hostSamplePosition
              isPlaying:(BOOL)isPlaying;

#pragma mark - Transport read-back

@property (nonatomic, readonly) int64_t playheadSample;       // capture-relative
@property (nonatomic, readonly) BOOL isPlaying;
@property (nonatomic, readonly) double tempoBPM;
@property (nonatomic, readonly) uint32_t modelRevision;       // increments on every model change

#pragma mark - Capture

@property (nonatomic, readonly) BOOL isCapturing;
@property (nonatomic, readonly) BOOL isCaptureLoaded;
@property (nonatomic, readonly) int64_t captureLengthSamples;
@property (nonatomic, readonly) int64_t captureCapacitySamples;
@property (nonatomic, readonly) int64_t captureOriginHostSample;
@property (nonatomic, assign) NSInteger algorithm;            // used by the next analysis

- (void)startCapture;
/// Stops capture and runs analysis on a background queue (resets edits to untouched blobs).
- (void)stopCapture;
- (BOOL)consumeAutoStop;
- (BOOL)importMonoFloatSamples:(const float *)samples frameCount:(NSInteger)frameCount;
- (void)analyzeWithAlgorithm:(NSInteger)algorithm completion:(void (^_Nullable)(void))completion;
- (void)rebuildAnalysisWithAlgorithm:(NSInteger)algorithm completion:(void (^_Nullable)(void))completion;
- (void)clearAll;

#pragma mark - Blob model

- (NSArray<NoteBlobModel *> *)blobModels;
- (NSArray<NoteBlobModel *> *)blobModelsWithContours:(BOOL)includeContours;
- (nullable NoteBlobModel *)blobWithId:(NSInteger)blobId;
@property (nonatomic, readonly) NSInteger nextBlobId;
- (NSArray<NSNumber *> *)allWaveformPeaks;
- (NSData *)waveformPeaksData;                                // Float32 array, ~100 per second

#pragma mark - Edits

- (void)beginEdit;
- (BOOL)setBlobParameters:(NoteBlobModel *)model registerUndo:(BOOL)registerUndo;
- (BOOL)setBlobTimingWithId:(NSInteger)blobId
          timeOffsetSamples:(int64_t)timeOffsetSamples
               stretchRatio:(float)stretchRatio
               registerUndo:(BOOL)registerUndo;
- (NSInteger)splitBlob:(NSInteger)blobId atSample:(int64_t)timelineSample;
- (NSInteger)glueBlob:(NSInteger)blobIdA withBlob:(NSInteger)blobIdB;
- (NSInteger)duplicateBlobAsHarmony:(NSInteger)blobId semitoneShift:(float)semitoneShift;
- (BOOL)removeBlob:(NSInteger)blobId;
- (BOOL)resetBlob:(NSInteger)blobId;
- (NSInteger)applyCorrectPitchMacroToBlobIds:(NSArray<NSNumber *> *)blobIds
                               centerPercent:(float)centerPercent
                                driftPercent:(float)driftPercent;
/// beatFraction: 1.0 = quarter note, 0.5 = eighth, 0.25 = sixteenth. Returns -1 if the 3-voice cap would break.
- (NSInteger)applyQuantizeTimeMacroToBlobIds:(NSArray<NSNumber *> *)blobIds
                                     percent:(float)percent
                                beatFraction:(double)beatFraction;

- (void)restoreBlobModels:(NSArray<NoteBlobModel *> *)models nextBlobId:(NSInteger)nextBlobId;

#pragma mark - Undo / Redo (parameter snapshots only, max 20)

@property (nonatomic, readonly) BOOL canUndo;
@property (nonatomic, readonly) BOOL canRedo;
- (BOOL)undo;
- (BOOL)redo;

#pragma mark - Scale, key, loop

@property (nonatomic, readonly) NSInteger scaleMode;          // PitchSnapMode
@property (nonatomic, readonly) NSInteger scaleRoot;          // 0 = C ... 11 = B
@property (nonatomic, readonly) BOOL scaleIsMinor;
- (void)setScaleMode:(NSInteger)mode root:(NSInteger)root isMinor:(BOOL)isMinor;
- (BOOL)autoDetectKey;
- (double)snapMidi:(double)midi;

@property (nonatomic, readonly) int64_t loopStartSample;
@property (nonatomic, readonly) int64_t loopEndSample;
@property (nonatomic, readonly) BOOL loopEnabled;
- (void)setLoopStart:(int64_t)startSample end:(int64_t)endSample enabled:(BOOL)enabled;

#pragma mark - Audition (internal playhead)

@property (nonatomic, readonly) BOOL isAuditioning;
- (void)auditionBlob:(NSInteger)blobId;
- (void)auditionRegionFrom:(int64_t)startSample to:(int64_t)endSample loop:(BOOL)loop;
- (void)auditionCycleRegion;
- (void)stopAudition;

#pragma mark - Reference ghost track (f0 contour only, never audio)

- (void)loadGhostTrackFromFloatData:(NSData *)monoFloat32Data
                         sampleRate:(double)sampleRate
                         completion:(void (^_Nullable)(BOOL success))completion;
@property (nonatomic, readonly) NSArray<NSNumber *> *ghostContourMidi;   // -1 = unvoiced
@property (nonatomic, readonly) double ghostHopSeconds;
- (NSData *)ghostContourData;                                            // Float32 Hz array
- (void)restoreGhostContourData:(NSData *)hzFloat32Data hopSeconds:(double)hopSeconds;
- (void)clearGhost;

#pragma mark - Export

- (NSData *)exportProcessedWavData;                                      // 16-bit mono WAV
- (NSData *)exportProcessedWavDataWithBitDepth:(NSInteger)bitDepth;      // 16 or 24

#pragma mark - State persistence primitives

/// Borrowed view of the engine's Int16 capture. Valid only until the next capture or allocate.
- (NSData *)captureInt16Data;
- (BOOL)restoreCaptureInt16Data:(NSData *)data
               sourceSampleRate:(double)sourceSampleRate
               originHostSample:(int64_t)originHostSample;

@end

NS_ASSUME_NONNULL_END
