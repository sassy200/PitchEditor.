#pragma once

// Pure C++17 / STL header. No Accelerate, no Apple headers.
// Included ONLY by PitchEngine.cpp and PitchEngineBridge.mm (never by the bridging header).

#include <array>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <vector>

namespace pitcheditor {

constexpr int kAlgoMelodic = 0;
constexpr int kAlgoBass = 1;
constexpr int kAlgoPercussive = 2;

constexpr int kMaxUndoSteps = 20;
constexpr int kMaxVoices = 3;
constexpr int kMaxChains = 8;
constexpr int kHannTableSize = 2048;

// Every parameter starts untouched: no automatic pitch or timing correction is ever applied.
struct BlobParams {
    float pitchOffsetSemitones = 0.0f;
    float pitchCenterPercent = 0.0f;
    float pitchDriftPercent = 0.0f;
    float vibratoDepthPercent = 100.0f;
    float formantShiftSemitones = 0.0f;
    float gainDb = 0.0f;
    float sibilanceGainDb = 0.0f;
    float fadeInMs = 5.0f;
    float fadeOutMs = 5.0f;
    float transitionTimeMs = 25.0f;
    bool isMuted = false;
    bool isSolo = false;
    int32_t algorithm = kAlgoMelodic;
};

// Parameter struct only. Never holds audio. Undo snapshots are vectors of these.
struct NoteBlob {
    int32_t id = 0;
    int32_t harmonyParentId = -1;
    int64_t startSample = 0;         // capture-relative, source domain
    int64_t endSample = 0;           // capture-relative, exclusive
    int64_t timeOffsetSamples = 0;   // 0 = untouched
    float stretchRatio = 1.0f;       // 1 = untouched
    float centerMidi = 60.0f;        // mean detected pitch (MIDI float)
    float targetMidi = 60.0f;        // nearest valid note under current snap/scale
    BlobParams p;
};

// Immutable once published. Holds only f0-derived frame data and epochs (a few hundred KB max).
struct AnalysisData {
    double sampleRate = 48000.0;
    int hop = 240;
    int numFrames = 0;
    int slowHalfWin = 18;
    std::vector<float> midi;          // forward-filled MIDI pitch per frame
    std::vector<uint8_t> voiced;      // 1 = voiced frame
    std::vector<double> cumMidi;      // prefix sums of midi (size numFrames + 1)
    std::vector<int32_t> epochs;      // glottal pulse positions (capture-relative samples)
};

// Immutable snapshot swapped into the audio thread with atomic shared_ptr operations.
struct BlobSnapshot {
    std::vector<NoteBlob> blobs;
    std::shared_ptr<const AnalysisData> analysis;
    uint32_t revision = 0;
    bool anySolo = false;
};

struct ScaleSettings {
    int mode = 0;       // 0 = Free, 1 = Chromatic, 2 = Scale
    int root = 0;       // pitch class 0..11 (C = 0)
    int mask = 0xAB5;   // bit i = pitch class (root + i) allowed. Default: major.
};

// Cached PSOLA synthesis-epoch cursor so long blobs never re-walk from their start each block.
struct Chain {
    int32_t id = -1;
    uint32_t rev = 0;
    int64_t nextT0 = 0;
    double s = 0.0;
    bool wasInvalid = false;
    bool valid = false;
};

// All pre-allocated float scratch used by one renderer (audio thread or offline export).
struct Scratch {
    std::vector<float> mix, rawSeg, acc, mask, tmp;      // maxFrames each
    std::vector<float> grain, srcGrain, window, ctrl;    // grain-sized
    std::array<Chain, kMaxChains> chains;
    int victim = 0;
    int maxFrames = 0;
    void allocate(int frames, int maxPeriod);
    void release();
};

class PitchEngine {
public:
    PitchEngine();
    ~PitchEngine();

    // ---- Lifecycle (main thread) ----
    bool allocate(double sampleRate, double maxSeconds, int maxFrames);
    void deallocate();
    bool isRenderAllocated() const { return isRenderAllocated_.load(std::memory_order_acquire); }
    double sampleRate() const { return sampleRate_; }
    int maxFrames() const { return maxFrames_; }

    // ---- Real-time (audio thread). Mono in, mono out. Never locks or allocates. ----
    void render(const float* in, float* out, uint32_t frames,
                int64_t hostSamplePos, bool hostPlaying, bool bypass);

    // ---- Capture ----
    void requestCapture();                 // origin is latched on the next render() call
    void stopCapture();
    bool isCapturing() const { return capturing_.load(std::memory_order_acquire); }
    bool consumeAutoStop();                // true once if the 30 s buffer filled
    int64_t captureLength() const { return captureLen_.load(std::memory_order_acquire); }
    int64_t captureOrigin() const { return captureOrigin_.load(std::memory_order_relaxed); }
    int64_t captureCapacity() const { return capacity_; }
    const int16_t* captureData() const { return capture_.data(); }
    bool loadFloatAudio(const float* mono, int64_t frames);                  // import (already at engine rate)
    bool restoreCapture(const int16_t* pcm, int64_t frames, int64_t originHostSample);
    void clearAll();

    // ---- Transport read-back for UI ----
    int64_t playheadSample() const { return playheadRel_.load(std::memory_order_relaxed); }
    bool isPlaying() const { return playing_.load(std::memory_order_relaxed); }
    void setTempo(double bpm) { tempo_.store(bpm, std::memory_order_relaxed); }
    double tempo() const { return tempo_.load(std::memory_order_relaxed); }

    // ---- Analysis (call from a background queue) ----
    void analyze(int algorithm);           // re-detect f0, epochs and blobs (resets edits)
    void rebuildAnalysis(int algorithm);   // f0/epochs only, keeps existing blobs (state restore)
    int algorithm() const { return algorithm_; }
    std::shared_ptr<const AnalysisData> analysisData() const;
    std::vector<float> waveformPeaks(double peaksPerSecond) const;
    std::vector<float> contourHz(const NoteBlob& blob) const;

    // ---- Reference ghost track (f0 points only, never audio) ----
    static bool extractGhostContour(const float* mono, int64_t frames, double sampleRate,
                                    int algorithm, std::vector<float>& hzOut, double& hopSeconds);
    void setGhostContour(const std::vector<float>& hz, double hopSeconds);
    bool getGhostContour(std::vector<float>& hz, double& hopSeconds) const;
    void clearGhost();

    // ---- Blob access and edits (main thread; each publishes a new immutable snapshot) ----
    std::vector<NoteBlob> blobs() const;
    bool getBlob(int id, NoteBlob& out) const;
    void restoreBlobs(const std::vector<NoteBlob>& blobs, int nextId);
    int nextBlobId() const;

    void beginEdit();   // register one undo checkpoint before a continuous drag gesture
    bool setBlobParameters(int id, const BlobParams& params, bool registerUndo);
    bool setBlobTiming(int id, int64_t timeOffsetSamples, float stretchRatio, bool registerUndo);
    int  splitBlob(int id, int64_t timelineSample);                 // returns new blob id or -1
    int  glueBlobs(int idA, int idB);                                // returns surviving id or -1
    int  duplicateBlobAsHarmony(int id, float semitoneShift);       // returns new id or -1 (3-voice cap)
    bool removeBlob(int id);                                         // harmonies only
    bool resetBlob(int id);
    int  applyCorrectPitchMacro(const int* ids, int count, float centerPct, float driftPct);
    int  applyQuantizeTimeMacro(const int* ids, int count, float percent, int64_t gridSamples);

    bool undo();
    bool redo();
    bool canUndo() const;
    bool canRedo() const;

    // ---- Scale / key / loop ----
    void setScale(int mode, int root, int minor);
    ScaleSettings scale() const;
    bool detectKey(int& root, int& minor) const;
    void setLoop(int64_t startSample, int64_t endSample, bool enabled);
    int64_t loopStart() const { return loopStart_.load(std::memory_order_relaxed); }
    int64_t loopEnd() const { return loopEnd_.load(std::memory_order_relaxed); }
    bool loopEnabled() const { return loopEnabled_.load(std::memory_order_relaxed); }

    // ---- Audition (internal playhead, independent of host transport) ----
    void auditionBlob(int id);
    void auditionRegion(int64_t startSample, int64_t endSample, bool loop);
    void stopAudition();
    bool isAuditioning() const { return audActive_.load(std::memory_order_acquire); }

    // ---- Offline export: mono 16- or 24-bit PCM WAV of the processed result ----
    std::vector<uint8_t> exportWav(int bitDepth);

private:
    struct UndoState {
        std::vector<NoteBlob> blobs;
        int32_t nextId;
    };

    void runAnalysis(int algorithm, bool buildBlobs);
    void commitLocked();
    void pushUndoLocked();
    NoteBlob* findLocked(int id);
    bool voiceCapOkLocked() const;
    void appendCapture(const float* in, uint32_t frames);
    void renderAudition(const BlobSnapshot& snap, float* out, uint32_t frames);
    void renderChunk(Scratch& S, const BlobSnapshot& snap, int64_t t0, int F,
                     int soloId, bool includeBase) const;
    void renderBlob(Scratch& S, const BlobSnapshot& snap, const NoteBlob& b,
                    int64_t t0, int F) const;
    bool synthesizeVoiced(Scratch& S, const BlobSnapshot& snap, const NoteBlob& b,
                          int64_t t0, int F, int64_t a, int64_t z, int64_t nomStart,
                          int64_t outLen, double stretch, int fadeIn, int64_t spanB) const;

    mutable std::mutex mutex_;   // control-side only. The audio thread NEVER touches it.

    double sampleRate_ = 48000.0;
    int maxFrames_ = 0;
    int maxPeriod_ = 1204;
    int64_t capacity_ = 0;
    std::vector<int16_t> capture_;            // 30 s mono Int16 PCM (2.88 MB @ 48 kHz)

    std::atomic<bool> isRenderAllocated_{false};
    std::atomic<int> renderInFlight_{0};
    std::atomic<bool> capturing_{false};
    std::atomic<bool> captureRequested_{false};
    std::atomic<bool> autoStopped_{false};
    std::atomic<int64_t> captureLen_{0};
    std::atomic<int64_t> captureOrigin_{0};
    std::atomic<int64_t> playheadRel_{0};
    std::atomic<bool> playing_{false};
    std::atomic<double> tempo_{120.0};
    std::atomic<int64_t> loopStart_{0};
    std::atomic<int64_t> loopEnd_{0};
    std::atomic<bool> loopEnabled_{false};

    std::atomic<bool> audActive_{false};
    std::atomic<int64_t> audStart_{0};
    std::atomic<int64_t> audEnd_{0};
    std::atomic<int64_t> audPos_{0};
    std::atomic<bool> audLoop_{false};
    std::atomic<int> audSolo_{-1};

    // Accessed ONLY via std::atomic_load_explicit / std::atomic_exchange_explicit.
    std::shared_ptr<const BlobSnapshot> snapshot_;
    std::vector<std::shared_ptr<const BlobSnapshot>> retired_;   // keeps old snapshots alive off the audio thread

    std::shared_ptr<const AnalysisData> analysis_;
    std::vector<NoteBlob> blobs_;
    int32_t nextId_ = 1;
    uint32_t revision_ = 0;
    int algorithm_ = kAlgoMelodic;
    ScaleSettings scale_;
    std::vector<UndoState> undo_;
    std::vector<UndoState> redo_;

    std::vector<float> ghostHz_;
    double ghostHop_ = 0.005;

    std::array<float, kHannTableSize + 1> hann_;
    Scratch audioScratch_;
};

} // namespace pitcheditor
