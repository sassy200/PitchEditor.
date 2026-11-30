#include "PitchEngine.hpp"

#include <Accelerate/Accelerate.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <thread>

namespace pitcheditor {

// =====================================================================================
// Scratch
// =====================================================================================

void Scratch::allocate(int frames, int maxPeriod) {
    maxFrames = frames;
    const size_t f = (size_t)frames;
    mix.assign(f, 0.f);
    rawSeg.assign(f, 0.f);
    acc.assign(f, 0.f);
    mask.assign(f, 0.f);
    tmp.assign(f, 0.f);
    const size_t gOut = (size_t)(2 * maxPeriod + 16);
    const size_t gSrc = (size_t)(4 * maxPeriod + 32);   // formant shift up to +12 st widens the source grain 2x
    grain.assign(gSrc, 0.f);
    srcGrain.assign(gSrc, 0.f);
    window.assign(gOut, 0.f);
    ctrl.assign(gSrc, 0.f);
    for (auto& c : chains) c = Chain();
    victim = 0;
}

void Scratch::release() {
    std::vector<float>().swap(mix);
    std::vector<float>().swap(rawSeg);
    std::vector<float>().swap(acc);
    std::vector<float>().swap(mask);
    std::vector<float>().swap(tmp);
    std::vector<float>().swap(grain);
    std::vector<float>().swap(srcGrain);
    std::vector<float>().swap(window);
    std::vector<float>().swap(ctrl);
    for (auto& c : chains) c = Chain();
    maxFrames = 0;
}

// =====================================================================================
// Helpers (file-local)
// =====================================================================================

namespace {

constexpr float kInt16Scale = 1.0f / 32768.0f;
constexpr double kPi = 3.14159265358979323846;

struct RenderGuard {
    std::atomic<int>& c;
    explicit RenderGuard(std::atomic<int>& a) : c(a) { c.fetch_add(1, std::memory_order_acq_rel); }
    ~RenderGuard() { c.fetch_sub(1, std::memory_order_acq_rel); }
};

inline double clampd(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }
inline float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }
inline double hzToMidi(double hz) { return 69.0 + 12.0 * std::log2(hz / 440.0); }
inline double midiToHz(double m) { return 440.0 * std::pow(2.0, (m - 69.0) / 12.0); }

// 5 ms is the mandatory minimum raised-cosine edge fade on every blob.
inline int fadeSamplesFor(float ms, double sr) {
    return std::max(1, (int)std::lround((double)std::max(ms, 5.0f) * sr / 1000.0));
}

// Int16 -> Float32 on the fly with zero padding outside [0, len). Uses vDSP_vflt16.
inline void fetchInt16(const int16_t* buf, int64_t len, int64_t start, int n, float* dst) {
    if (n <= 0) return;
    const int64_t a = std::max<int64_t>(start, 0);
    const int64_t b = std::min<int64_t>(start + n, len);
    if (b <= a || buf == nullptr) { vDSP_vclr(dst, 1, (vDSP_Length)n); return; }
    const int lead = (int)(a - start);
    const int cnt = (int)(b - a);
    if (lead > 0) vDSP_vclr(dst, 1, (vDSP_Length)lead);
    vDSP_vflt16(buf + a, 1, dst + lead, 1, (vDSP_Length)cnt);
    float sc = kInt16Scale;
    vDSP_vsmul(dst + lead, 1, &sc, dst + lead, 1, (vDSP_Length)cnt);
    const int tail = n - lead - cnt;
    if (tail > 0) vDSP_vclr(dst + lead + cnt, 1, (vDSP_Length)tail);
}

// Raised-cosine edge envelope. Fades are CENTERED on the edges so abutting blobs crossfade to unity.
inline float edgeEnv(int64_t t, int64_t a, int64_t b, int fadeIn, int fadeOut) {
    double env = 1.0;
    const double tt = (double)t;
    const double ia = (double)a - 0.5 * fadeIn;
    if (tt <= ia) return 0.f;
    if (tt < ia + fadeIn) env = 0.5 * (1.0 - std::cos(kPi * (tt - ia) / fadeIn));
    const double ib = (double)b - 0.5 * fadeOut;
    if (tt >= ib + fadeOut) return 0.f;
    if (tt > ib) env *= 0.5 * (1.0 + std::cos(kPi * (tt - ib) / fadeOut));
    return (float)env;
}

inline double midiAt(const AnalysisData& an, double u) {
    const int N = an.numFrames;
    double fi = u / an.hop;
    if (fi < 0.0) fi = 0.0;
    const int i0 = (int)fi;
    if (i0 >= N - 1) return an.midi[N - 1];
    const double fr = fi - i0;
    return an.midi[i0] * (1.0 - fr) + an.midi[i0 + 1] * fr;
}

// Slow (drift) component: moving average of pitch clamped inside the blob's own frame range.
inline double slowAt(const AnalysisData& an, double u, int fa, int fb, double fallback) {
    const int N = an.numFrames;
    const int ic = (int)std::lround(std::max(0.0, u / an.hop));
    const int lo = std::max(fa, ic - an.slowHalfWin);
    const int hi = std::min(std::min(fb, N), ic + an.slowHalfWin + 1);
    if (hi <= lo) return fallback;
    return (an.cumMidi[(size_t)hi] - an.cumMidi[(size_t)lo]) / (double)(hi - lo);
}

// Linear interpolation of voiced flags gives a ~5 ms voiced/unvoiced crossfade for free.
inline float voicedWeightAt(const AnalysisData& an, double u) {
    const int N = an.numFrames;
    double fi = u / an.hop;
    if (fi < 0.0) fi = 0.0;
    const int i0 = (int)fi;
    if (i0 >= N - 1) return an.voiced[N - 1] ? 1.f : 0.f;
    const float fr = (float)(fi - i0);
    return (an.voiced[i0] ? 1.f - fr : 0.f) + (an.voiced[i0 + 1] ? fr : 0.f);
}

inline double centerOf(const AnalysisData& an, int64_t s, int64_t e, double fallback) {
    if (an.numFrames <= 0) return fallback;
    const int fa = (int)std::max<int64_t>(0, s / an.hop);
    const int fb = (int)std::min<int64_t>(an.numFrames, (e + an.hop - 1) / an.hop);
    double sum = 0.0;
    int c = 0;
    for (int i = fa; i < fb; ++i) {
        if (an.voiced[i]) { sum += an.midi[i]; ++c; }
    }
    return c > 0 ? sum / c : fallback;
}

inline double snapMidiToScale(double m, const ScaleSettings& sc) {
    if (sc.mode <= 1) return std::round(m);   // Free uses the nearest semitone for macros / Center Pitch
    const int base = (int)std::lround(m);
    double best = std::round(m);
    double bd = 1e9;
    for (int c = base - 3; c <= base + 3; ++c) {
        const int pc = (((c - sc.root) % 12) + 12) % 12;
        if (sc.mask & (1 << pc)) {
            const double dd = std::fabs((double)c - m);
            if (dd < bd) { bd = dd; best = (double)c; }
        }
    }
    return best;
}

inline BlobParams sanitize(BlobParams p) {
    p.pitchOffsetSemitones = clampf(p.pitchOffsetSemitones, -48.f, 48.f);
    p.pitchCenterPercent = clampf(p.pitchCenterPercent, 0.f, 100.f);
    p.pitchDriftPercent = clampf(p.pitchDriftPercent, 0.f, 100.f);
    p.vibratoDepthPercent = clampf(p.vibratoDepthPercent, 0.f, 200.f);
    p.formantShiftSemitones = clampf(p.formantShiftSemitones, -12.f, 12.f);
    p.gainDb = clampf(p.gainDb, -60.f, 12.f);
    p.sibilanceGainDb = clampf(p.sibilanceGainDb, -24.f, 6.f);
    p.fadeInMs = clampf(p.fadeInMs, 5.f, 500.f);
    p.fadeOutMs = clampf(p.fadeOutMs, 5.f, 500.f);
    p.transitionTimeMs = clampf(p.transitionTimeMs, 1.f, 500.f);
    if (p.algorithm < 0 || p.algorithm > 2) p.algorithm = kAlgoMelodic;
    return p;
}

// ------------------------------------------------------------------------------------
// YIN f0 analysis (parabolic sub-sample, aperiodicity/HNR + zero-crossing-rate voicing)
// ------------------------------------------------------------------------------------

struct F0Frames {
    int hop = 0;
    int numFrames = 0;
    std::vector<float> hz;        // 0 when unvoiced
    std::vector<float> rmsDb;
    std::vector<uint8_t> voiced;
};

// Fetch(int64 start, int count, float* dst) must fill dst with zero padding outside the signal.
template <class Fetch>
void runYin(Fetch&& fetch, int64_t n, double sr, int algorithm, F0Frames& r) {
    const bool pitched = (algorithm != kAlgoPercussive);
    const double fmin = (algorithm == kAlgoBass) ? 40.0 : 70.0;
    const double fmax = (algorithm == kAlgoBass) ? 400.0 : 1100.0;
    const int hop = std::max(64, (int)std::lround(sr * 0.005));
    const int tauMax = pitched ? (int)(sr / fmin) + 2 : 0;
    const int tauMin = pitched ? std::max(2, (int)(sr / fmax)) : 0;
    const int Wn = std::max(tauMax, 2 * hop + 2);
    const int bufLen = Wn + tauMax + 2;

    r.hop = hop;
    r.numFrames = (int)(n / hop) + 1;
    r.hz.assign((size_t)r.numFrames, 0.f);
    r.rmsDb.assign((size_t)r.numFrames, -120.f);
    r.voiced.assign((size_t)r.numFrames, 0);

    std::vector<float> x((size_t)bufLen), cs((size_t)bufLen + 1);
    std::vector<float> d((size_t)tauMax + 2, 0.f), dn((size_t)tauMax + 2, 1.f);

    for (int i = 0; i < r.numFrames; ++i) {
        const int64_t c = (int64_t)i * hop;
        fetch(c - Wn / 2, bufLen, x.data());

        const float* mid = x.data() + (Wn / 2 - hop);
        float rms = 0.f;
        vDSP_rmsqv(mid, 1, &rms, (vDSP_Length)(2 * hop));
        const float db = 20.f * std::log10(rms + 1e-9f);
        r.rmsDb[(size_t)i] = db;
        if (!pitched || db < -55.f) continue;

        int zc = 0;
        for (int k = 1; k < 2 * hop; ++k) {
            if ((mid[k - 1] < 0.f) != (mid[k] < 0.f)) ++zc;
        }
        const float zcr = (float)zc / (float)(2 * hop);

        cs[0] = 0.f;
        for (int k = 0; k < bufLen; ++k) cs[(size_t)k + 1] = cs[(size_t)k] + x[(size_t)k] * x[(size_t)k];
        const float e0 = cs[(size_t)Wn] - cs[0];

        for (int tau = 1; tau <= tauMax; ++tau) {
            float rr = 0.f;
            vDSP_dotpr(x.data(), 1, x.data() + tau, 1, &rr, (vDSP_Length)Wn);
            const float v = e0 + (cs[(size_t)(tau + Wn)] - cs[(size_t)tau]) - 2.f * rr;
            d[(size_t)tau] = v > 0.f ? v : 0.f;
        }

        dn[0] = 1.f;
        float run = 0.f;
        for (int tau = 1; tau <= tauMax; ++tau) {
            run += d[(size_t)tau];
            dn[(size_t)tau] = run > 1e-9f ? d[(size_t)tau] * (float)tau / run : 1.f;
        }

        int best = -1;
        for (int tau = tauMin; tau < tauMax; ++tau) {
            if (dn[(size_t)tau] < 0.15f) {
                while (tau + 1 < tauMax && dn[(size_t)tau + 1] < dn[(size_t)tau]) ++tau;
                best = tau;
                break;
            }
        }
        if (best < 0) {
            float mn = 1e9f;
            for (int tau = tauMin; tau < tauMax; ++tau) {
                if (dn[(size_t)tau] < mn) { mn = dn[(size_t)tau]; best = tau; }
            }
        }
        if (best < 1) continue;

        const float ap = dn[(size_t)best];   // YIN aperiodicity; HNR(dB) = 10 log10((1-ap)/ap)
        double refined = (double)best;
        if (best > 1 && best < tauMax) {
            const double a = dn[(size_t)best - 1], b = dn[(size_t)best], c2 = dn[(size_t)best + 1];
            const double den = a - 2.0 * b + c2;
            if (std::fabs(den) > 1e-9) refined = (double)best + clampd(0.5 * (a - c2) / den, -1.0, 1.0);
        }
        const double f0 = sr / refined;
        const bool voiced = (ap < 0.28f) && (zcr < 0.30f) && (f0 >= fmin) && (f0 <= fmax);
        if (voiced) {
            r.hz[(size_t)i] = (float)f0;
            r.voiced[(size_t)i] = 1;
        }
    }
}

void postProcess(F0Frames& r) {
    const int N = r.numFrames;
    std::vector<float> m(r.hz);
    for (int i = 1; i + 1 < N; ++i) {
        if (r.voiced[(size_t)i - 1] && r.voiced[(size_t)i] && r.voiced[(size_t)i + 1]) {
            const float a = r.hz[(size_t)i - 1], b = r.hz[(size_t)i], c = r.hz[(size_t)i + 1];
            m[(size_t)i] = std::max(std::min(a, b), std::min(std::max(a, b), c));
        }
    }
    r.hz.swap(m);
    int i = 0;
    while (i < N) {
        if (r.voiced[(size_t)i]) { ++i; continue; }
        int j = i;
        while (j < N && !r.voiced[(size_t)j]) ++j;
        if (i > 0 && j < N && (j - i) <= 2) {
            const float h0 = r.hz[(size_t)i - 1], h1 = r.hz[(size_t)j];
            for (int k = i; k < j; ++k) {
                const float fr = (float)(k - i + 1) / (float)(j - i + 1);
                r.hz[(size_t)k] = h0 + (h1 - h0) * fr;
                r.voiced[(size_t)k] = 1;
            }
        }
        i = j;
    }
}

// ------------------------------------------------------------------------------------
// Glottal pulse epoch detection (pitch-guided peak picking, vDSP max/min search)
// ------------------------------------------------------------------------------------

template <class Fetch>
void detectEpochs(Fetch&& fetch, int64_t n, double sr, const F0Frames& f, std::vector<int32_t>& epochs) {
    const int hop = f.hop, N = f.numFrames;
    auto hzAt = [&](double pos) -> double {
        const double fi = clampd(pos / hop, 0.0, (double)(N - 1));
        const int i0 = (int)fi;
        const int i1 = std::min(i0 + 1, N - 1);
        const double fr = fi - i0;
        const double h0 = f.hz[(size_t)i0], h1 = f.hz[(size_t)i1];
        double h;
        if (h0 <= 0.0) h = h1;
        else if (h1 <= 0.0) h = h0;
        else h = h0 + (h1 - h0) * fr;
        return std::max(h, 20.0);
    };

    std::vector<float> buf((size_t)(3.0 * sr / 40.0) + 64);
    int i = 0;
    while (i < N) {
        if (!f.voiced[(size_t)i]) { ++i; continue; }
        int j = i;
        while (j < N && f.voiced[(size_t)j]) ++j;

        const int64_t a = std::max<int64_t>(0, (int64_t)i * hop - hop / 2);
        const int64_t bnd = std::min<int64_t>(n, (int64_t)(j - 1) * hop + hop / 2);
        i = j;
        if (bnd - a < 16) continue;

        const double T0 = sr / hzAt((double)a);
        const int segLen = (int)std::min<int64_t>({ bnd - a, (int64_t)(3.0 * T0), (int64_t)buf.size() });
        if (segLen < 8) continue;
        fetch(a, segLen, buf.data());

        float mx = 0.f, mn = 0.f;
        vDSP_maxv(buf.data(), 1, &mx, (vDSP_Length)segLen);
        vDSP_minv(buf.data(), 1, &mn, (vDSP_Length)segLen);
        const bool positive = (mx >= -mn);

        const int win = std::max(2, std::min((int)T0 + 1, segLen));
        vDSP_Length idx = 0;
        float val = 0.f;
        if (positive) vDSP_maxvi(buf.data(), 1, &val, &idx, (vDSP_Length)win);
        else vDSP_minvi(buf.data(), 1, &val, &idx, (vDSP_Length)win);

        int64_t e = a + (int64_t)idx;
        epochs.push_back((int32_t)e);

        for (;;) {
            const double T = sr / hzAt((double)e);
            const int64_t lo = e + (int64_t)(0.7 * T);
            int64_t hi = e + (int64_t)(1.3 * T) + 1;
            if (lo >= bnd) break;
            hi = std::min(hi, bnd);
            int len = (int)(hi - lo);
            if (len < 2) break;
            if (len > (int)buf.size()) len = (int)buf.size();
            fetch(lo, len, buf.data());
            vDSP_Length k = 0;
            float v = 0.f;
            if (positive) vDSP_maxvi(buf.data(), 1, &v, &k, (vDSP_Length)len);
            else vDSP_minvi(buf.data(), 1, &v, &k, (vDSP_Length)len);
            const int64_t en = lo + (int64_t)k;
            if (en <= e) break;
            epochs.push_back((int32_t)en);
            e = en;
        }
    }
}

void fillAnalysis(AnalysisData& an, const F0Frames& fr, double sr) {
    an.sampleRate = sr;
    an.hop = fr.hop;
    an.numFrames = fr.numFrames;
    an.voiced = fr.voiced;
    const int N = fr.numFrames;
    an.midi.assign((size_t)N, 60.f);
    int first = -1;
    for (int i = 0; i < N; ++i) {
        if (fr.voiced[(size_t)i] && fr.hz[(size_t)i] > 0.f) { first = i; break; }
    }
    if (first >= 0) {
        double last = hzToMidi((double)fr.hz[(size_t)first]);
        for (int i = 0; i < N; ++i) {
            if (fr.voiced[(size_t)i] && fr.hz[(size_t)i] > 0.f) last = hzToMidi((double)fr.hz[(size_t)i]);
            an.midi[(size_t)i] = (float)last;
        }
    }
    an.cumMidi.assign((size_t)N + 1, 0.0);
    for (int i = 0; i < N; ++i) an.cumMidi[(size_t)i + 1] = an.cumMidi[(size_t)i] + (double)an.midi[(size_t)i];
    an.slowHalfWin = std::max(1, (int)std::lround(0.09 * sr / (double)fr.hop));
}

// ------------------------------------------------------------------------------------
// Blob segmentation
// ------------------------------------------------------------------------------------

std::vector<std::pair<int, int>> pitchSegments(const AnalysisData& an) {
    std::vector<std::pair<int, int>> segs;
    const int N = an.numFrames;
    int i = 0;
    while (i < N) {
        if (!an.voiced[(size_t)i]) { ++i; continue; }
        const int a = i;
        while (i < N && an.voiced[(size_t)i]) ++i;
        const int b = i;
        int segStart = a, off = 0, cnt = 0;
        double sum = 0.0;
        for (int f = a; f < b; ++f) {
            const double m = an.midi[(size_t)f];
            bool split = false;
            if (cnt >= 6) {
                const double mean = sum / cnt;
                if (std::fabs(m - mean) > 0.75) { if (++off >= 4) split = true; }
                else off = 0;
            }
            if (split) {
                const int at = f - off + 1;
                segs.emplace_back(segStart, at);
                segStart = at;
                sum = 0.0;
                cnt = 0;
                off = 0;
                for (int g = at; g <= f; ++g) { sum += an.midi[(size_t)g]; ++cnt; }
                continue;
            }
            sum += m;
            ++cnt;
        }
        segs.emplace_back(segStart, b);
    }
    std::vector<std::pair<int, int>> out;
    for (const auto& s : segs) {
        const int len = s.second - s.first;
        if (len < 5) {
            if (!out.empty() && out.back().second == s.first) out.back().second = s.second;
            else if (len >= 3) out.push_back(s);
            continue;
        }
        out.push_back(s);
    }
    return out;
}

std::vector<std::pair<int, int>> percussiveSegments(const std::vector<float>& rmsDb, int N) {
    std::vector<std::pair<int, int>> segs;
    int i = 1;
    while (i < N) {
        float prevMin = 1e9f;
        for (int k = std::max(0, i - 4); k < i; ++k) prevMin = std::min(prevMin, rmsDb[(size_t)k]);
        if (rmsDb[(size_t)i] > -45.f && rmsDb[(size_t)i] - prevMin > 8.f) {
            const int a = std::max(0, i - 1);
            float peak = rmsDb[(size_t)i];
            int j = i;
            while (j < N && j - a < 100) {
                peak = std::max(peak, rmsDb[(size_t)j]);
                if (rmsDb[(size_t)j] < peak - 24.f || rmsDb[(size_t)j] < -55.f) break;
                ++j;
            }
            if (j - a >= 3) segs.emplace_back(a, j);
            i = std::max(j, i + 1);
        } else {
            ++i;
        }
    }
    return segs;
}

std::vector<NoteBlob> buildBlobList(const AnalysisData& an, const std::vector<float>& rmsDb,
                                    int algorithm, int64_t captureLen, int32_t& nextId) {
    const int N = an.numFrames, hop = an.hop;
    std::vector<std::pair<int, int>> segs =
        (algorithm == kAlgoPercussive) ? percussiveSegments(rmsDb, N) : pitchSegments(an);

    if (algorithm != kAlgoPercussive) {
        // Attach adjacent non-silent unvoiced frames (sibilants, breaths) so per-blob De-Ess applies to them.
        std::vector<std::pair<int, int>> ext = segs;
        for (size_t k = 0; k < segs.size(); ++k) {
            const int a = segs[k].first, b = segs[k].second;
            const int prevB = (k > 0) ? segs[k - 1].second : 0;
            const int nextA = (k + 1 < segs.size()) ? segs[k + 1].first : N;
            const int midAfter = (k + 1 < segs.size()) ? (b + nextA) / 2 : nextA;
            const int midBefore = (k > 0) ? (prevB + a + 1) / 2 : 0;
            int e = b;
            while (e < midAfter && e - b < 24 && rmsDb[(size_t)e] > -50.f) ++e;
            int s = a;
            while (s > midBefore && a - s < 24 && rmsDb[(size_t)s - 1] > -50.f) --s;
            ext[k] = { s, e };
        }
        segs.swap(ext);
    }

    std::vector<NoteBlob> out;
    for (const auto& sg : segs) {
        NoteBlob nb;
        nb.startSample = (int64_t)sg.first * hop;
        nb.endSample = std::min<int64_t>((int64_t)sg.second * hop, captureLen);
        if (nb.endSample - nb.startSample < hop) continue;
        nb.id = nextId++;
        nb.p.algorithm = algorithm;
        nb.centerMidi = (algorithm == kAlgoPercussive)
                            ? 60.f
                            : (float)centerOf(an, nb.startSample, nb.endSample, 60.0);
        nb.targetMidi = nb.centerMidi;
        out.push_back(nb);
    }
    return out;
}

} // namespace

// =====================================================================================
// Lifecycle
// =====================================================================================

PitchEngine::PitchEngine() {
    for (int i = 0; i <= kHannTableSize; ++i) {
        hann_[(size_t)i] = (float)(0.5 * (1.0 - std::cos(2.0 * kPi * (double)i / (double)kHannTableSize)));
    }
}

PitchEngine::~PitchEngine() { deallocate(); }

bool PitchEngine::allocate(double sampleRate, double maxSeconds, int maxFrames) {
    if (sampleRate < 8000.0 || maxSeconds <= 0.0) return false;
    std::lock_guard<std::mutex> lk(mutex_);
    sampleRate_ = sampleRate;
    maxFrames_ = std::max(64, std::min(maxFrames, 8192));
    capacity_ = (int64_t)(sampleRate * maxSeconds);
    if ((int64_t)capture_.size() != capacity_) {
        capture_.assign((size_t)capacity_, 0);   // Int16 PCM: 2.88 MB for 30 s @ 48 kHz
        captureLen_.store(0, std::memory_order_release);
    }
    maxPeriod_ = (int)std::ceil(sampleRate / 40.0) + 4;
    audioScratch_.allocate(maxFrames_, maxPeriod_);
    isRenderAllocated_.store(true, std::memory_order_release);
    return true;
}

void PitchEngine::deallocate() {
    isRenderAllocated_.store(false, std::memory_order_release);
    for (int i = 0; i < 500 && renderInFlight_.load(std::memory_order_acquire) > 0; ++i) {
        std::this_thread::sleep_for(std::chrono::microseconds(200));
    }
    std::lock_guard<std::mutex> lk(mutex_);
    capturing_.store(false, std::memory_order_release);
    captureRequested_.store(false, std::memory_order_release);
    audActive_.store(false, std::memory_order_release);
    audioScratch_.release();   // scratch is freed; the Int16 capture survives for fullState and the UI
}

// =====================================================================================
// Real-time render
// =====================================================================================

void PitchEngine::appendCapture(const float* in, uint32_t frames) {
    int64_t len = captureLen_.load(std::memory_order_relaxed);
    uint32_t off = 0;
    float* tmp = audioScratch_.tmp.data();
    while (off < frames) {
        const int64_t room = capacity_ - len;
        if (room <= 0) break;
        const int n = (int)std::min<int64_t>({ (int64_t)(frames - off), room, (int64_t)maxFrames_ });
        float lo = -1.f, hi = 1.f, sc = 32767.f;
        vDSP_vclip(in + off, 1, &lo, &hi, tmp, 1, (vDSP_Length)n);
        vDSP_vsmul(tmp, 1, &sc, tmp, 1, (vDSP_Length)n);
        vDSP_vfixr16(tmp, 1, capture_.data() + len, 1, (vDSP_Length)n);
        len += n;
        off += (uint32_t)n;
        captureLen_.store(len, std::memory_order_release);
    }
    if (len >= capacity_) {
        capturing_.store(false, std::memory_order_release);
        autoStopped_.store(true, std::memory_order_release);
    }
}

void PitchEngine::render(const float* in, float* out, uint32_t frames,
                         int64_t hostSamplePos, bool hostPlaying, bool bypass) {
    RenderGuard guard(renderInFlight_);   // constructed BEFORE the fence check (see deallocate)
    auto passthrough = [&]() {
        if (out != in) std::memcpy(out, in, (size_t)frames * sizeof(float));
    };
    if (!isRenderAllocated_.load(std::memory_order_acquire)) { passthrough(); return; }

    if (captureRequested_.exchange(false, std::memory_order_acq_rel)) {
        captureOrigin_.store(hostSamplePos, std::memory_order_relaxed);   // captureOriginHostSample
        captureLen_.store(0, std::memory_order_release);
        autoStopped_.store(false, std::memory_order_relaxed);
        capturing_.store(true, std::memory_order_release);
    }

    // Capture active: record AND keep the live signal audible.
    if (capturing_.load(std::memory_order_acquire)) {
        appendCapture(in, frames);
        passthrough();
        playheadRel_.store(captureLen_.load(std::memory_order_relaxed), std::memory_order_relaxed);
        playing_.store(hostPlaying, std::memory_order_relaxed);
        return;
    }

    const int64_t len = captureLen_.load(std::memory_order_acquire);
    if (bypass || len <= 0) { passthrough(); return; }

    std::shared_ptr<const BlobSnapshot> snap = std::atomic_load_explicit(&snapshot_, std::memory_order_acquire);
    if (!snap) { passthrough(); return; }

    if (audActive_.load(std::memory_order_acquire)) {
        renderAudition(*snap, out, frames);
        return;
    }

    playing_.store(hostPlaying, std::memory_order_relaxed);
    if (!hostPlaying) { passthrough(); return; }

    const int64_t origin = captureOrigin_.load(std::memory_order_relaxed);
    playheadRel_.store(hostSamplePos - origin + (int64_t)frames, std::memory_order_relaxed);

    passthrough();   // outside the captured span the live track continues to pass through
    uint32_t off = 0;
    while (off < frames) {
        const int n = (int)std::min<uint32_t>(frames - off, (uint32_t)maxFrames_);
        const int64_t t0 = hostSamplePos + (int64_t)off - origin;
        const int64_t lo = std::max<int64_t>(t0, 0);
        const int64_t hi = std::min<int64_t>(t0 + n, len);
        if (hi > lo) {
            renderChunk(audioScratch_, *snap, t0, n, -1, true);
            const float cl = -1.f, ch = 1.f;
            vDSP_vclip(audioScratch_.mix.data() + (lo - t0), 1, &cl, &ch,
                       out + off + (lo - t0), 1, (vDSP_Length)(hi - lo));
        }
        off += (uint32_t)n;
    }
}

void PitchEngine::renderAudition(const BlobSnapshot& snap, float* out, uint32_t frames) {
    vDSP_vclr(out, 1, (vDSP_Length)frames);
    int64_t pos = audPos_.load(std::memory_order_relaxed);
    const int64_t start = audStart_.load(std::memory_order_relaxed);
    const int64_t end = audEnd_.load(std::memory_order_relaxed);
    const bool loop = audLoop_.load(std::memory_order_relaxed);
    const int solo = audSolo_.load(std::memory_order_relaxed);
    if (end <= start) { audActive_.store(false, std::memory_order_release); return; }

    uint32_t done = 0;
    while (done < frames) {
        if (pos >= end) {
            if (loop) pos = start;
            else { audActive_.store(false, std::memory_order_release); break; }
        }
        const int n = (int)std::min<int64_t>({ (int64_t)(frames - done), end - pos, (int64_t)maxFrames_ });
        renderChunk(audioScratch_, snap, pos, n, solo, solo < 0);
        const float cl = -1.f, ch = 1.f;
        vDSP_vclip(audioScratch_.mix.data(), 1, &cl, &ch, out + done, 1, (vDSP_Length)n);
        pos += n;
        done += (uint32_t)n;
    }
    audPos_.store(pos, std::memory_order_relaxed);
    playheadRel_.store(pos, std::memory_order_relaxed);
    playing_.store(audActive_.load(std::memory_order_relaxed), std::memory_order_relaxed);
}

// Renders F samples of the edited timeline starting at capture-relative t0 into S.mix.
void PitchEngine::renderChunk(Scratch& S, const BlobSnapshot& snap, int64_t t0, int F,
                              int soloId, bool includeBase) const {
    float* mix = S.mix.data();
    vDSP_vclr(mix, 1, (vDSP_Length)F);
    const int16_t* cap = capture_.data();
    const int64_t capLen = captureLen_.load(std::memory_order_acquire);

    // Base layer: raw capture wherever no blob originally existed (silence, room tone). Blob edge
    // fades are centered on the blob boundaries so base + blob coverage always sums to unity.
    if (includeBase) {
        fetchInt16(cap, capLen, t0, F, S.rawSeg.data());
        vDSP_vclr(S.mask.data(), 1, (vDSP_Length)F);
        for (const NoteBlob& b : snap.blobs) {
            const int fi = fadeSamplesFor(b.p.fadeInMs, sampleRate_);
            const int fo = fadeSamplesFor(b.p.fadeOutMs, sampleRate_);
            const int64_t sa = std::max<int64_t>(t0, b.startSample - fi / 2);
            const int64_t sz = std::min<int64_t>(t0 + F, b.endSample + fo / 2);
            for (int64_t t = sa; t < sz; ++t) {
                S.mask[(size_t)(t - t0)] += edgeEnv(t, b.startSample, b.endSample, fi, fo);
            }
        }
        const float lo = 0.f, hi = 1.f, m1 = -1.f, p1 = 1.f;
        vDSP_vclip(S.mask.data(), 1, &lo, &hi, S.mask.data(), 1, (vDSP_Length)F);
        vDSP_vsmsa(S.mask.data(), 1, &m1, &p1, S.mask.data(), 1, (vDSP_Length)F);   // 1 - coverage
        vDSP_vmul(S.rawSeg.data(), 1, S.mask.data(), 1, mix, 1, (vDSP_Length)F);
    }

    // Voice selection with a hard cap of kMaxVoices simultaneous voices at any sample frame.
    struct Cand { const NoteBlob* b; int64_t a; int64_t z; };
    std::array<Cand, 32> accepted;
    int na = 0;
    for (const NoteBlob& b : snap.blobs) {
        if (na >= (int)accepted.size()) break;
        if (soloId >= 0) {
            if (b.id != soloId) continue;
        } else {
            if (b.p.isMuted) continue;
            if (snap.anySolo && !b.p.isSolo) continue;
        }
        const bool perc = (b.p.algorithm == kAlgoPercussive);
        const double stretch = perc ? 1.0 : clampd((double)b.stretchRatio, 0.25, 4.0);
        const int64_t nomStart = b.startSample + b.timeOffsetSamples;
        const int64_t outLen = std::max<int64_t>(1, (int64_t)std::llround((double)(b.endSample - b.startSample) * stretch));
        const int fi = fadeSamplesFor(b.p.fadeInMs, sampleRate_);
        const int fo = fadeSamplesFor(b.p.fadeOutMs, sampleRate_);
        const int64_t a = std::max<int64_t>(t0, nomStart - fi / 2);
        const int64_t z = std::min<int64_t>(t0 + F, nomStart + outLen + fo / 2);
        if (a >= z) continue;

        bool fits = true;
        for (int i = 0; i <= na && fits; ++i) {
            const int64_t p = (i == na) ? a : accepted[(size_t)i].a;
            int count = (a <= p && p < z) ? 1 : 0;
            for (int j = 0; j < na; ++j) {
                if (accepted[(size_t)j].a <= p && p < accepted[(size_t)j].z) ++count;
            }
            if (count > kMaxVoices) fits = false;
        }
        if (!fits) continue;
        accepted[(size_t)na++] = { &b, a, z };
    }
    for (int i = 0; i < na; ++i) renderBlob(S, snap, *accepted[(size_t)i].b, t0, F);
}

void PitchEngine::renderBlob(Scratch& S, const BlobSnapshot& snap, const NoteBlob& b,
                             int64_t t0, int F) const {
    const AnalysisData* an = snap.analysis.get();
    const double sr = sampleRate_;
    const bool perc = (b.p.algorithm == kAlgoPercussive);
    const double stretch = perc ? 1.0 : clampd((double)b.stretchRatio, 0.25, 4.0);
    const int64_t nomStart = b.startSample + b.timeOffsetSamples;
    const int64_t srcLen = std::max<int64_t>(1, b.endSample - b.startSample);
    const int64_t outLen = std::max<int64_t>(1, (int64_t)std::llround((double)srcLen * stretch));
    const int fadeIn = fadeSamplesFor(b.p.fadeInMs, sr);
    const int fadeOut = fadeSamplesFor(b.p.fadeOutMs, sr);
    const int64_t spanA = nomStart - fadeIn / 2;
    const int64_t spanB = nomStart + outLen + fadeOut / 2;
    const int64_t a = std::max<int64_t>(t0, spanA);
    const int64_t z = std::min<int64_t>(t0 + F, spanB);
    if (a >= z) return;
    const int o = (int)(a - t0);
    const int n = (int)(z - a);

    const int16_t* cap = capture_.data();
    const int64_t capLen = captureLen_.load(std::memory_order_acquire);

    // Raw (unvoiced / pass-through) path: exact copy when unstretched, linear interpolation otherwise.
    float* raw = S.rawSeg.data();
    if (stretch == 1.0) {
        fetchInt16(cap, capLen, b.startSample + (a - nomStart), n, raw);
    } else {
        for (int k = 0; k < n; ++k) {
            const double u = (double)b.startSample + (double)(a + k - nomStart) / stretch;
            const int64_t i0 = (int64_t)std::floor(u);
            const float fr = (float)(u - (double)i0);
            const float s0 = (i0 >= 0 && i0 < capLen) ? (float)cap[i0] * kInt16Scale : 0.f;
            const float s1 = (i0 + 1 >= 0 && i0 + 1 < capLen) ? (float)cap[i0 + 1] * kInt16Scale : 0.f;
            raw[k] = s0 * (1.f - fr) + s1 * fr;
        }
    }

    // Voiced path: formant-decoupled TD-PSOLA.
    bool doVoiced = false;
    if (!perc && an != nullptr && !an->epochs.empty()) {
        vDSP_vclr(S.acc.data() + o, 1, (vDSP_Length)n);
        doVoiced = synthesizeVoiced(S, snap, b, t0, F, a, z, nomStart, outLen, stretch, fadeIn, spanB);
    }

    const float gainLin = std::pow(10.0f, clampf(b.p.gainDb, -60.f, 12.f) / 20.0f);
    const float sibLin = perc ? 1.0f : std::pow(10.0f, clampf(b.p.sibilanceGainDb, -24.f, 6.f) / 20.0f);
    const float* accp = S.acc.data() + o;
    float* mix = S.mix.data();
    for (int k = 0; k < n; ++k) {
        const int64_t t = a + k;
        const double u = (double)b.startSample + (double)(t - nomStart) / stretch;
        const float vw = (perc || an == nullptr || an->numFrames <= 0) ? 1.0f : voicedWeightAt(*an, u);
        const float voicedSample = doVoiced ? accp[k] : raw[k];
        // Unvoiced sibilants / breaths pass untouched (1.0x pitch/formant) with independent De-Ess gain.
        const float v = vw * voicedSample + (1.0f - vw) * raw[k] * sibLin;
        mix[o + k] += v * edgeEnv(t, nomStart, nomStart + outLen, fadeIn, fadeOut) * gainLin;
    }
}

bool PitchEngine::synthesizeVoiced(Scratch& S, const BlobSnapshot& snap, const NoteBlob& b,
                                   int64_t t0, int F, int64_t a, int64_t z, int64_t nomStart,
                                   int64_t outLen, double stretch, int fadeIn, int64_t spanB) const {
    const AnalysisData& an = *snap.analysis;
    const std::vector<int32_t>& E = an.epochs;
    const int maxP = maxPeriod_;
    const int16_t* cap = capture_.data();
    const int64_t capLen = captureLen_.load(std::memory_order_acquire);

    // Locate (or create) this blob's cached synthesis cursor.
    Chain* ch = nullptr;
    for (auto& c : S.chains) { if (c.id == b.id) { ch = &c; break; } }
    if (!ch) { for (auto& c : S.chains) { if (c.id < 0) { ch = &c; break; } } }
    if (!ch) { ch = &S.chains[(size_t)S.victim]; S.victim = (S.victim + 1) % kMaxChains; ch->id = -1; }

    const bool cont = (ch->id == b.id && ch->valid && ch->rev == snap.revision && ch->nextT0 == t0);
    double s = 0.0;
    bool wasInv = false;
    if (cont) {
        s = ch->s;
        wasInv = ch->wasInvalid;
    } else {
        const int64_t low = std::max<int64_t>(0, b.startSample - (int64_t)((double)fadeIn * 0.5 / stretch) - 1);
        auto it = std::lower_bound(E.begin(), E.end(), (int32_t)low);
        if (it == E.end() || (int64_t)*it >= b.endSample + (int64_t)fadeIn) {
            ch->id = b.id;
            ch->valid = false;
            return false;
        }
        // Chain starts exactly on an analysis epoch so an untouched blob reproduces the source.
        s = (double)nomStart + (double)((int64_t)*it - b.startSample) * stretch;
        wasInv = false;
    }

    // Per-blob pitch model.
    const double drift = clampd((double)b.p.pitchDriftPercent / 100.0, 0.0, 1.0);
    const double vib = clampd((double)b.p.vibratoDepthPercent / 100.0, 0.0, 2.0);
    const double cen = clampd((double)b.p.pitchCenterPercent / 100.0, 0.0, 1.0);
    const double off = (double)b.p.pitchOffsetSemitones;
    const bool needsPitch = (drift > 0.0) || (cen > 0.0) || (off != 0.0) || (std::fabs(vib - 1.0) > 1e-9);
    const double formant = clampd((double)b.p.formantShiftSemitones, -12.0, 12.0);
    const bool useFormant = std::fabs(formant) >= 0.01;
    const double phi = std::pow(2.0, formant / 12.0);
    const double trans = std::max(1.0, (double)b.p.transitionTimeMs * sampleRate_ / 1000.0);
    const int64_t nomEnd = nomStart + outLen;
    const int fa = (int)(b.startSample / an.hop);
    const int fb = (int)((b.endSample + an.hop - 1) / an.hop);
    const double hopD = (double)an.hop;

    const double cursorTarget = (double)(t0 + F - maxP);
    const double sLimit = (double)spanB + (double)maxP;
    bool cursorSet = false;
    double newS = s;
    bool newInv = wasInv;
    int guard = 0;

    while (s < sLimit && guard++ < 200000) {
        if (!cursorSet && s >= cursorTarget) { cursorSet = true; newS = s; newInv = wasInv; }

        double u = (double)b.startSample + (s - (double)nomStart) / stretch;
        const int32_t uI = (int32_t)std::max(0.0, std::min(u, 2.0e9));
        auto it = std::lower_bound(E.begin(), E.end(), uI);
        size_t k = (size_t)(it - E.begin());
        if (it == E.end()) k = E.size() - 1;
        else if (k > 0 && (uI - E[k - 1]) < (E[k] - uI)) k -= 1;

        const double pPrev = (k > 0 && (E[k] - E[k - 1]) <= maxP) ? (double)(E[k] - E[k - 1]) : -1.0;
        const double pNext = (k + 1 < E.size() && (E[k + 1] - E[k]) <= maxP) ? (double)(E[k + 1] - E[k]) : -1.0;
        bool valid = (pPrev > 0.0 || pNext > 0.0);
        double Tfwd = 0.0, Twin = 0.0;
        if (valid) {
            Tfwd = (pNext > 0.0) ? pNext : pPrev;
            Twin = (pPrev > 0.0 && pNext > 0.0) ? 0.5 * (pPrev + pNext) : Tfwd;
            if (std::fabs(u - (double)E[k]) > 1.25 * Twin) valid = false;
        }
        if (!valid) {   // unvoiced gap: no grains, step by one analysis hop
            wasInv = true;
            s += hopD;
            if (s >= (double)z + (double)maxP) break;
            continue;
        }
        if (wasInv) {   // re-sync the chain onto the first epoch after an unvoiced gap
            s = (double)nomStart + (double)((int64_t)E[k] - b.startSample) * stretch;
            u = (double)E[k];
            wasInv = false;
        }

        double alpha = 1.0;
        if (needsPitch) {
            const double m = midiAt(an, u);
            const double slow = slowAt(an, u, fa, fb, m);
            const double fast = m - slow;                     // vibrato component
            const double c = (double)b.centerMidi;
            double mo = c + (slow - c) * (1.0 - drift)       // Pitch Drift %: flatten slow movement
                      + fast * vib                            // Vibrato Depth %
                      + ((double)b.targetMidi - c) * cen      // Pitch Center %
                      + off;                                  // manual drag offset (incl. harmonies)
            const double dEdge = std::min(s - (double)nomStart, (double)nomEnd - s);
            double r = clampd(dEdge / trans, 0.0, 1.0);       // Transition Time: glide in from raw pitch
            r = r * r * (3.0 - 2.0 * r);
            mo = m + (mo - m) * r;
            alpha = clampd(std::pow(2.0, (mo - m) / 12.0), 0.25, 4.0);
        }
        const double Ts = std::max(Tfwd / alpha, 8.0);        // synthesis epoch spacing
        const int Ta = (int)clampd((double)std::lround(Twin), 8.0, (double)maxP);
        const int64_t sc = (int64_t)std::llround(s);

        if (sc + Ta > a && sc - Ta < z) {
            const int N = 2 * Ta;
            const int64_t c = (int64_t)E[k];
            float* g = S.grain.data();
            if (!useFormant) {
                fetchInt16(cap, capLen, c - Ta, N, g);
            } else {
                // Formant shift: read a wider/narrower source grain, resample to 2*Ta with vDSP_vlint.
                const int H = (int)std::ceil((double)Ta * phi) + 1;
                const int srcN = 2 * H + 3;
                fetchInt16(cap, capLen, c - H, srcN, S.srcGrain.data());
                float st = (float)((double)H - (double)Ta * phi);
                float stp = (float)phi;
                vDSP_vramp(&st, &stp, S.ctrl.data(), 1, (vDSP_Length)N);
                vDSP_vlint(S.srcGrain.data(), S.ctrl.data(), 1, g, 1, (vDSP_Length)N, (vDSP_Length)srcN);
                // Spectral-tilt compensation: formants up -> darken slightly, formants down -> brighten.
                const float tk = (float)clampd(formant / 12.0 * 0.5, -0.5, 0.5);
                float lp = g[0];
                for (int i = 0; i < N; ++i) {
                    lp += 0.3f * (g[i] - lp);
                    g[i] = g[i] + tk * (lp - g[i]);
                }
            }
            // Hanning window (table lookup via vDSP_vlint), centered on the glottal epoch.
            float ws = 0.f, wst = (float)kHannTableSize / (float)N;
            vDSP_vramp(&ws, &wst, S.ctrl.data(), 1, (vDSP_Length)N);
            vDSP_vlint(hann_.data(), S.ctrl.data(), 1, S.window.data(), 1, (vDSP_Length)N,
                       (vDSP_Length)(kHannTableSize + 1));
            vDSP_vmul(g, 1, S.window.data(), 1, g, 1, (vDSP_Length)N);

            const int64_t gs = sc - Ta;
            const int64_t ia = std::max<int64_t>(gs, a);
            const int64_t ib = std::min<int64_t>(gs + N, z);
            if (ib > ia) {
                const float gn = (float)clampd(Ts / Twin, 0.25, 4.0);   // OLA gain normalisation
                float* dst = S.acc.data() + (ia - t0);
                vDSP_vsma(g + (ia - gs), 1, &gn, dst, 1, dst, 1, (vDSP_Length)(ib - ia));
            }
        }

        s += Ts;
        if (s - (double)maxP >= (double)z) break;
    }
    if (!cursorSet) { newS = s; newInv = wasInv; }

    ch->id = b.id;
    ch->rev = snap.revision;
    ch->nextT0 = t0 + F;
    ch->s = newS;
    ch->wasInvalid = newInv;
    ch->valid = true;
    return true;
}

// =====================================================================================
// Capture control
// =====================================================================================

void PitchEngine::requestCapture() {
    std::lock_guard<std::mutex> lk(mutex_);
    undo_.clear();
    redo_.clear();
    blobs_.clear();
    analysis_.reset();
    commitLocked();
    captureLen_.store(0, std::memory_order_release);
    autoStopped_.store(false, std::memory_order_relaxed);
    captureRequested_.store(true, std::memory_order_release);
}

void PitchEngine::stopCapture() {
    captureRequested_.store(false, std::memory_order_release);
    capturing_.store(false, std::memory_order_release);
}

bool PitchEngine::consumeAutoStop() { return autoStopped_.exchange(false, std::memory_order_acq_rel); }

bool PitchEngine::loadFloatAudio(const float* mono, int64_t frames) {
    if (!mono || frames <= 0) return false;
    std::lock_guard<std::mutex> lk(mutex_);
    if (capacity_ <= 0 || capture_.empty()) return false;
    capturing_.store(false, std::memory_order_release);
    captureRequested_.store(false, std::memory_order_release);
    const int64_t n = std::min<int64_t>(frames, capacity_);
    std::vector<float> tmp(4096);
    int64_t done = 0;
    while (done < n) {
        const int c = (int)std::min<int64_t>(4096, n - done);
        float lo = -1.f, hi = 1.f, sc = 32767.f;
        vDSP_vclip(mono + done, 1, &lo, &hi, tmp.data(), 1, (vDSP_Length)c);
        vDSP_vsmul(tmp.data(), 1, &sc, tmp.data(), 1, (vDSP_Length)c);
        vDSP_vfixr16(tmp.data(), 1, capture_.data() + done, 1, (vDSP_Length)c);
        done += c;
    }
    captureOrigin_.store(0, std::memory_order_relaxed);
    captureLen_.store(n, std::memory_order_release);
    undo_.clear();
    redo_.clear();
    blobs_.clear();
    analysis_.reset();
    commitLocked();
    return true;
}

bool PitchEngine::restoreCapture(const int16_t* pcm, int64_t frames, int64_t originHostSample) {
    if (!pcm || frames <= 0) return false;
    std::lock_guard<std::mutex> lk(mutex_);
    if (capacity_ <= 0 || capture_.empty()) return false;
    const int64_t n = std::min<int64_t>(frames, capacity_);
    std::memcpy(capture_.data(), pcm, (size_t)n * sizeof(int16_t));
    captureOrigin_.store(originHostSample, std::memory_order_relaxed);
    captureLen_.store(n, std::memory_order_release);
    return true;
}

void PitchEngine::clearAll() {
    std::lock_guard<std::mutex> lk(mutex_);
    capturing_.store(false, std::memory_order_release);
    captureRequested_.store(false, std::memory_order_release);
    audActive_.store(false, std::memory_order_release);
    captureLen_.store(0, std::memory_order_release);
    captureOrigin_.store(0, std::memory_order_relaxed);
    undo_.clear();
    redo_.clear();
    blobs_.clear();
    analysis_.reset();
    commitLocked();
}

// =====================================================================================
// Snapshot publishing (lock-free hand-off to the audio thread)
// =====================================================================================

void PitchEngine::commitLocked() {
    for (auto& b : blobs_) b.targetMidi = (float)snapMidiToScale((double)b.centerMidi, scale_);
    std::sort(blobs_.begin(), blobs_.end(), [](const NoteBlob& x, const NoteBlob& y) {
        if (x.startSample != y.startSample) return x.startSample < y.startSample;
        return x.id < y.id;
    });
    auto snap = std::make_shared<BlobSnapshot>();
    snap->blobs = blobs_;
    snap->analysis = analysis_;
    snap->revision = ++revision_;
    snap->anySolo = false;
    for (const auto& b : blobs_) { if (b.p.isSolo) { snap->anySolo = true; break; } }

    std::shared_ptr<const BlobSnapshot> published = snap;
    std::shared_ptr<const BlobSnapshot> old =
        std::atomic_exchange_explicit(&snapshot_, published, std::memory_order_acq_rel);
    if (old) {
        // Old snapshots are retired here so the audio thread can never hold the last reference.
        retired_.push_back(std::move(old));
        if (retired_.size() > 4) retired_.erase(retired_.begin());
    }
}

void PitchEngine::pushUndoLocked() {
    undo_.push_back(UndoState{ blobs_, nextId_ });   // parameter structs only, never audio
    if ((int)undo_.size() > kMaxUndoSteps) undo_.erase(undo_.begin());
    redo_.clear();
}

NoteBlob* PitchEngine::findLocked(int id) {
    for (auto& b : blobs_) { if (b.id == id) return &b; }
    return nullptr;
}

bool PitchEngine::voiceCapOkLocked() const {
    struct Iv { int64_t a, z; };
    std::vector<Iv> iv;
    iv.reserve(blobs_.size());
    for (const auto& b : blobs_) {
        const double st = (b.p.algorithm == kAlgoPercussive) ? 1.0 : clampd((double)b.stretchRatio, 0.25, 4.0);
        const int64_t a = b.startSample + b.timeOffsetSamples;
        const int64_t z = a + std::max<int64_t>(1, (int64_t)std::llround((double)(b.endSample - b.startSample) * st));
        iv.push_back({ a, z });
    }
    for (size_t i = 0; i < iv.size(); ++i) {
        int count = 0;
        for (size_t j = 0; j < iv.size(); ++j) {
            if (iv[j].a <= iv[i].a && iv[i].a < iv[j].z) ++count;
        }
        if (count > kMaxVoices) return false;
    }
    return true;
}

// =====================================================================================
// Analysis
// =====================================================================================

void PitchEngine::analyze(int algorithm) { runAnalysis(algorithm, true); }
void PitchEngine::rebuildAnalysis(int algorithm) { runAnalysis(algorithm, false); }

void PitchEngine::runAnalysis(int algorithm, bool buildBlobs) {
    if (algorithm < 0 || algorithm > 2) algorithm = kAlgoMelodic;
    int64_t len = 0;
    double sr = 0.0;
    {
        std::lock_guard<std::mutex> lk(mutex_);
        len = captureLen_.load(std::memory_order_acquire);
        sr = sampleRate_;
    }
    if (sr <= 0.0) return;

    auto an = std::make_shared<AnalysisData>();
    std::vector<float> rms;
    if (len > 0 && capacity_ > 0) {
        const int16_t* cap = capture_.data();
        auto fetch = [cap, len](int64_t s, int n, float* d) { fetchInt16(cap, len, s, n, d); };
        F0Frames fr;
        runYin(fetch, len, sr, algorithm, fr);
        if (algorithm != kAlgoPercussive) postProcess(fr);
        fillAnalysis(*an, fr, sr);
        rms = fr.rmsDb;
        if (algorithm != kAlgoPercussive) detectEpochs(fetch, len, sr, fr, an->epochs);
    }

    std::lock_guard<std::mutex> lk(mutex_);
    analysis_ = an;
    algorithm_ = algorithm;
    if (buildBlobs) {
        undo_.clear();
        redo_.clear();
        blobs_.clear();
        if (an->numFrames > 0) blobs_ = buildBlobList(*an, rms, algorithm, len, nextId_);
    }
    commitLocked();
}

std::shared_ptr<const AnalysisData> PitchEngine::analysisData() const {
    std::lock_guard<std::mutex> lk(mutex_);
    return analysis_;
}

std::vector<float> PitchEngine::waveformPeaks(double peaksPerSecond) const {
    const int64_t len = captureLen_.load(std::memory_order_acquire);
    std::vector<float> out;
    if (len <= 0 || peaksPerSecond <= 0.0 || capture_.empty()) return out;
    const int bucket = std::max(1, (int)std::lround(sampleRate_ / peaksPerSecond));
    const size_t count = (size_t)((len + bucket - 1) / bucket);
    out.resize(count);
    std::vector<float> tmp((size_t)bucket);
    for (size_t i = 0; i < count; ++i) {
        const int64_t start = (int64_t)i * bucket;
        const int n = (int)std::min<int64_t>(bucket, len - start);
        fetchInt16(capture_.data(), len, start, n, tmp.data());
        float m = 0.f;
        vDSP_maxmgv(tmp.data(), 1, &m, (vDSP_Length)n);
        out[i] = m;
    }
    return out;
}

std::vector<float> PitchEngine::contourHz(const NoteBlob& b) const {
    std::vector<float> out;
    std::shared_ptr<const AnalysisData> an = analysisData();
    if (!an || an->numFrames <= 0) return out;
    const int fa = (int)std::max<int64_t>(0, b.startSample / an->hop);
    const int fb = (int)std::min<int64_t>(an->numFrames, (b.endSample + an->hop - 1) / an->hop);
    for (int i = fa; i < fb; ++i) {
        out.push_back(an->voiced[(size_t)i] ? (float)midiToHz((double)an->midi[(size_t)i]) : 0.f);
    }
    return out;
}

// =====================================================================================
// Ghost track
// =====================================================================================

bool PitchEngine::extractGhostContour(const float* mono, int64_t frames, double sampleRate,
                                      int algorithm, std::vector<float>& hzOut, double& hopSeconds) {
    if (!mono || frames <= 0 || sampleRate < 8000.0) return false;
    const int64_t n = std::min<int64_t>(frames, (int64_t)(sampleRate * 60.0));
    auto fetch = [mono, n](int64_t s, int cnt, float* d) {
        for (int i = 0; i < cnt; ++i) {
            const int64_t idx = s + i;
            d[i] = (idx >= 0 && idx < n) ? mono[idx] : 0.f;
        }
    };
    F0Frames fr;
    runYin(fetch, n, sampleRate, algorithm == kAlgoPercussive ? kAlgoMelodic : algorithm, fr);
    postProcess(fr);
    hzOut = fr.hz;
    hopSeconds = (double)fr.hop / sampleRate;
    return true;
}

void PitchEngine::setGhostContour(const std::vector<float>& hz, double hopSeconds) {
    std::lock_guard<std::mutex> lk(mutex_);
    ghostHz_ = hz;
    ghostHop_ = hopSeconds;
}

bool PitchEngine::getGhostContour(std::vector<float>& hz, double& hopSeconds) const {
    std::lock_guard<std::mutex> lk(mutex_);
    hz = ghostHz_;
    hopSeconds = ghostHop_;
    return !ghostHz_.empty();
}

void PitchEngine::clearGhost() {
    std::lock_guard<std::mutex> lk(mutex_);
    std::vector<float>().swap(ghostHz_);
}

// =====================================================================================
// Blob access and edits
// =====================================================================================

std::vector<NoteBlob> PitchEngine::blobs() const {
    std::lock_guard<std::mutex> lk(mutex_);
    return blobs_;
}

bool PitchEngine::getBlob(int id, NoteBlob& out) const {
    std::lock_guard<std::mutex> lk(mutex_);
    for (const auto& b : blobs_) {
        if (b.id == id) { out = b; return true; }
    }
    return false;
}

void PitchEngine::restoreBlobs(const std::vector<NoteBlob>& blobs, int nextId) {
    std::lock_guard<std::mutex> lk(mutex_);
    blobs_ = blobs;
    int32_t maxId = 0;
    for (const auto& b : blobs_) maxId = std::max(maxId, b.id);
    nextId_ = std::max<int32_t>(nextId, maxId + 1);
    undo_.clear();
    redo_.clear();
    commitLocked();
}

int PitchEngine::nextBlobId() const {
    std::lock_guard<std::mutex> lk(mutex_);
    return nextId_;
}

void PitchEngine::beginEdit() {
    std::lock_guard<std::mutex> lk(mutex_);
    pushUndoLocked();
}

bool PitchEngine::setBlobParameters(int id, const BlobParams& params, bool registerUndo) {
    std::lock_guard<std::mutex> lk(mutex_);
    NoteBlob* b = findLocked(id);
    if (!b) return false;
    if (registerUndo) pushUndoLocked();
    b = findLocked(id);
    b->p = sanitize(params);
    if (b->p.algorithm == kAlgoPercussive) b->stretchRatio = 1.0f;
    commitLocked();
    return true;
}

bool PitchEngine::setBlobTiming(int id, int64_t timeOffsetSamples, float stretchRatio, bool registerUndo) {
    std::lock_guard<std::mutex> lk(mutex_);
    NoteBlob* b = findLocked(id);
    if (!b) return false;
    const int64_t oldOffset = b->timeOffsetSamples;
    const float oldStretch = b->stretchRatio;
    b->timeOffsetSamples = timeOffsetSamples;
    b->stretchRatio = (b->p.algorithm == kAlgoPercussive) ? 1.0f : clampf(stretchRatio, 0.25f, 4.0f);
    if (!voiceCapOkLocked()) {   // never allow more than 3 simultaneous voices
        b->timeOffsetSamples = oldOffset;
        b->stretchRatio = oldStretch;
        return false;
    }
    if (registerUndo) {
        const int64_t newOffset = b->timeOffsetSamples;
        const float newStretch = b->stretchRatio;
        b->timeOffsetSamples = oldOffset;
        b->stretchRatio = oldStretch;
        pushUndoLocked();
        b = findLocked(id);
        b->timeOffsetSamples = newOffset;
        b->stretchRatio = newStretch;
    }
    commitLocked();
    return true;
}

int PitchEngine::splitBlob(int id, int64_t timelineSample) {
    std::lock_guard<std::mutex> lk(mutex_);
    NoteBlob* b = findLocked(id);
    if (!b) return -1;
    const double st = (b->p.algorithm == kAlgoPercussive) ? 1.0 : clampd((double)b->stretchRatio, 0.25, 4.0);
    const int64_t nomStart = b->startSample + b->timeOffsetSamples;
    const int64_t src = b->startSample + (int64_t)std::llround((double)(timelineSample - nomStart) / st);
    const int64_t minLen = (int64_t)(0.01 * sampleRate_);
    if (src - b->startSample < minLen || b->endSample - src < minLen) return -1;

    pushUndoLocked();
    b = findLocked(id);
    NoteBlob nb = *b;
    nb.id = nextId_++;
    nb.startSample = src;
    nb.timeOffsetSamples = b->timeOffsetSamples +
                           (int64_t)std::llround((double)(src - b->startSample) * (st - 1.0));
    b->endSample = src;
    if (analysis_ && b->p.algorithm != kAlgoPercussive) {
        b->centerMidi = (float)centerOf(*analysis_, b->startSample, b->endSample, (double)b->centerMidi);
        nb.centerMidi = (float)centerOf(*analysis_, nb.startSample, nb.endSample, (double)nb.centerMidi);
    }
    const int newId = nb.id;
    blobs_.push_back(nb);
    commitLocked();
    return newId;
}

int PitchEngine::glueBlobs(int idA, int idB) {
    std::lock_guard<std::mutex> lk(mutex_);
    if (idA == idB) return -1;
    int ia = -1, ib = -1;
    for (size_t i = 0; i < blobs_.size(); ++i) {
        if (blobs_[i].id == idA) ia = (int)i;
        if (blobs_[i].id == idB) ib = (int)i;
    }
    if (ia < 0 || ib < 0) return -1;
    if (blobs_[(size_t)ia].p.algorithm != blobs_[(size_t)ib].p.algorithm) return -1;
    if (blobs_[(size_t)ib].startSample < blobs_[(size_t)ia].startSample) std::swap(ia, ib);

    pushUndoLocked();
    NoteBlob& a = blobs_[(size_t)ia];
    const NoteBlob& b = blobs_[(size_t)ib];
    a.endSample = std::max(a.endSample, b.endSample);
    if (analysis_ && a.p.algorithm != kAlgoPercussive) {
        a.centerMidi = (float)centerOf(*analysis_, a.startSample, a.endSample, (double)a.centerMidi);
    }
    const int keep = a.id;
    blobs_.erase(blobs_.begin() + ib);
    commitLocked();
    return keep;
}

int PitchEngine::duplicateBlobAsHarmony(int id, float semitoneShift) {
    std::lock_guard<std::mutex> lk(mutex_);
    NoteBlob* src = findLocked(id);
    if (!src) return -1;
    NoteBlob nb = *src;
    nb.id = nextId_;
    nb.harmonyParentId = (src->harmonyParentId >= 0) ? src->harmonyParentId : src->id;
    nb.p.pitchOffsetSemitones = clampf(nb.p.pitchOffsetSemitones + semitoneShift, -48.f, 48.f);
    nb.p.isSolo = false;

    blobs_.push_back(nb);
    if (!voiceCapOkLocked()) {   // max 3 overlapping voices
        blobs_.pop_back();
        return -1;
    }
    blobs_.pop_back();
    pushUndoLocked();
    ++nextId_;
    blobs_.push_back(nb);
    commitLocked();
    return nb.id;
}

bool PitchEngine::removeBlob(int id) {
    std::lock_guard<std::mutex> lk(mutex_);
    for (size_t i = 0; i < blobs_.size(); ++i) {
        if (blobs_[i].id == id) {
            if (blobs_[i].harmonyParentId < 0) return false;   // only harmony voices may be removed
            pushUndoLocked();
            for (size_t j = 0; j < blobs_.size(); ++j) {
                if (blobs_[j].id == id) { blobs_.erase(blobs_.begin() + (long)j); break; }
            }
            commitLocked();
            return true;
        }
    }
    return false;
}

bool PitchEngine::resetBlob(int id) {
    std::lock_guard<std::mutex> lk(mutex_);
    if (!findLocked(id)) return false;
    pushUndoLocked();
    NoteBlob* b = findLocked(id);
    const int32_t algo = b->p.algorithm;
    b->p = BlobParams();
    b->p.algorithm = algo;
    b->timeOffsetSamples = 0;
    b->stretchRatio = 1.0f;
    commitLocked();
    return true;
}

int PitchEngine::applyCorrectPitchMacro(const int* ids, int count, float centerPct, float driftPct) {
    std::lock_guard<std::mutex> lk(mutex_);
    pushUndoLocked();
    int touched = 0;
    for (auto& b : blobs_) {
        bool sel = (count <= 0);
        for (int i = 0; i < count && !sel; ++i) { if (ids[i] == b.id) sel = true; }
        if (!sel || b.p.algorithm == kAlgoPercussive) continue;
        b.p.pitchCenterPercent = clampf(centerPct, 0.f, 100.f);
        b.p.pitchDriftPercent = clampf(driftPct, 0.f, 100.f);
        ++touched;
    }
    commitLocked();
    return touched;
}

int PitchEngine::applyQuantizeTimeMacro(const int* ids, int count, float percent, int64_t gridSamples) {
    if (gridSamples <= 0) return 0;
    std::lock_guard<std::mutex> lk(mutex_);
    const std::vector<NoteBlob> backup = blobs_;
    const int64_t origin = captureOrigin_.load(std::memory_order_relaxed);
    const double pct = clampd((double)percent, 0.0, 100.0) / 100.0;
    int touched = 0;
    for (auto& b : blobs_) {
        bool sel = (count <= 0);
        for (int i = 0; i < count && !sel; ++i) { if (ids[i] == b.id) sel = true; }
        if (!sel) continue;
        const int64_t absStart = origin + b.startSample + b.timeOffsetSamples;
        const int64_t grid = (int64_t)std::llround((double)absStart / (double)gridSamples) * gridSamples;
        b.timeOffsetSamples += (int64_t)std::llround((double)(grid - absStart) * pct);
        ++touched;
    }
    if (!voiceCapOkLocked()) {
        blobs_ = backup;
        return -1;
    }
    blobs_ = backup;           // restore so the undo checkpoint captures the pre-edit state
    pushUndoLocked();
    for (auto& b : blobs_) {
        bool sel = (count <= 0);
        for (int i = 0; i < count && !sel; ++i) { if (ids[i] == b.id) sel = true; }
        if (!sel) continue;
        const int64_t absStart = origin + b.startSample + b.timeOffsetSamples;
        const int64_t grid = (int64_t)std::llround((double)absStart / (double)gridSamples) * gridSamples;
        b.timeOffsetSamples += (int64_t)std::llround((double)(grid - absStart) * pct);
    }
    commitLocked();
    return touched;
}

bool PitchEngine::undo() {
    std::lock_guard<std::mutex> lk(mutex_);
    if (undo_.empty()) return false;
    redo_.push_back(UndoState{ blobs_, nextId_ });
    UndoState s = std::move(undo_.back());
    undo_.pop_back();
    blobs_ = std::move(s.blobs);
    commitLocked();
    return true;
}

bool PitchEngine::redo() {
    std::lock_guard<std::mutex> lk(mutex_);
    if (redo_.empty()) return false;
    undo_.push_back(UndoState{ blobs_, nextId_ });
    if ((int)undo_.size() > kMaxUndoSteps) undo_.erase(undo_.begin());
    UndoState s = std::move(redo_.back());
    redo_.pop_back();
    blobs_ = std::move(s.blobs);
    commitLocked();
    return true;
}

bool PitchEngine::canUndo() const {
    std::lock_guard<std::mutex> lk(mutex_);
    return !undo_.empty();
}

bool PitchEngine::canRedo() const {
    std::lock_guard<std::mutex> lk(mutex_);
    return !redo_.empty();
}

// =====================================================================================
// Scale / key / loop
// =====================================================================================

void PitchEngine::setScale(int mode, int root, int minor) {
    std::lock_guard<std::mutex> lk(mutex_);
    scale_.mode = std::max(0, std::min(mode, 2));
    scale_.root = ((root % 12) + 12) % 12;
    scale_.mask = minor ? 0x5AD : 0xAB5;
    commitLocked();
}

ScaleSettings PitchEngine::scale() const {
    std::lock_guard<std::mutex> lk(mutex_);
    return scale_;
}

// Krumhansl-Schmuckler pitch-class profile correlation over blob centers (weighted by duration).
bool PitchEngine::detectKey(int& root, int& minor) const {
    static const double kMajor[12] = { 6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88 };
    static const double kMinor[12] = { 6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17 };
    std::lock_guard<std::mutex> lk(mutex_);
    double w[12] = { 0 };
    double total = 0.0;
    for (const auto& b : blobs_) {
        if (b.p.algorithm == kAlgoPercussive || b.harmonyParentId >= 0) continue;
        const int pc = (((int)std::lround((double)b.centerMidi)) % 12 + 12) % 12;
        const double d = (double)(b.endSample - b.startSample);
        w[pc] += d;
        total += d;
    }
    if (total <= 0.0) return false;

    auto corr = [&](const double* prof, int rot) {
        double mw = 0.0, mp = 0.0;
        for (int i = 0; i < 12; ++i) { mw += w[(i + rot) % 12]; mp += prof[i]; }
        mw /= 12.0;
        mp /= 12.0;
        double num = 0.0, dw = 0.0, dp = 0.0;
        for (int i = 0; i < 12; ++i) {
            const double x = w[(i + rot) % 12] - mw, y = prof[i] - mp;
            num += x * y;
            dw += x * x;
            dp += y * y;
        }
        return (dw > 0.0 && dp > 0.0) ? num / std::sqrt(dw * dp) : -1.0;
    };
    double best = -2.0;
    int bestRoot = 0, bestMinor = 0;
    for (int r = 0; r < 12; ++r) {
        const double cM = corr(kMajor, r);
        const double cm = corr(kMinor, r);
        if (cM > best) { best = cM; bestRoot = r; bestMinor = 0; }
        if (cm > best) { best = cm; bestRoot = r; bestMinor = 1; }
    }
    root = bestRoot;
    minor = bestMinor;
    return true;
}

void PitchEngine::setLoop(int64_t startSample, int64_t endSample, bool enabled) {
    if (endSample < startSample) std::swap(startSample, endSample);
    loopStart_.store(std::max<int64_t>(0, startSample), std::memory_order_relaxed);
    loopEnd_.store(std::max<int64_t>(0, endSample), std::memory_order_relaxed);
    loopEnabled_.store(enabled, std::memory_order_relaxed);
}

// =====================================================================================
// Audition
// =====================================================================================

void PitchEngine::auditionBlob(int id) {
    std::lock_guard<std::mutex> lk(mutex_);
    for (const auto& b : blobs_) {
        if (b.id != id) continue;
        const double st = (b.p.algorithm == kAlgoPercussive) ? 1.0 : clampd((double)b.stretchRatio, 0.25, 4.0);
        const int64_t nomStart = b.startSample + b.timeOffsetSamples;
        const int64_t nomEnd = nomStart + (int64_t)std::llround((double)(b.endSample - b.startSample) * st);
        const int fi = fadeSamplesFor(b.p.fadeInMs, sampleRate_);
        const int fo = fadeSamplesFor(b.p.fadeOutMs, sampleRate_);
        audActive_.store(false, std::memory_order_release);
        audStart_.store(std::max<int64_t>(0, nomStart - fi / 2), std::memory_order_relaxed);
        audEnd_.store(nomEnd + fo / 2, std::memory_order_relaxed);
        audPos_.store(std::max<int64_t>(0, nomStart - fi / 2), std::memory_order_relaxed);
        audLoop_.store(false, std::memory_order_relaxed);
        audSolo_.store(id, std::memory_order_relaxed);
        audActive_.store(true, std::memory_order_release);
        return;
    }
}

void PitchEngine::auditionRegion(int64_t startSample, int64_t endSample, bool loop) {
    if (endSample < startSample) std::swap(startSample, endSample);
    audActive_.store(false, std::memory_order_release);
    audStart_.store(std::max<int64_t>(0, startSample), std::memory_order_relaxed);
    audEnd_.store(std::max<int64_t>(0, endSample), std::memory_order_relaxed);
    audPos_.store(std::max<int64_t>(0, startSample), std::memory_order_relaxed);
    audLoop_.store(loop, std::memory_order_relaxed);
    audSolo_.store(-1, std::memory_order_relaxed);
    audActive_.store(true, std::memory_order_release);
}

void PitchEngine::stopAudition() { audActive_.store(false, std::memory_order_release); }

// =====================================================================================
// Offline export
// =====================================================================================

std::vector<uint8_t> PitchEngine::exportWav(int bitDepth) {
    std::vector<uint8_t> wav;
    std::shared_ptr<const BlobSnapshot> snap = std::atomic_load_explicit(&snapshot_, std::memory_order_acquire);
    const int64_t len = captureLen_.load(std::memory_order_acquire);
    if (len <= 0 || !snap || maxFrames_ <= 0) return wav;

    const int bytes = (bitDepth == 24) ? 3 : 2;
    Scratch S;   // dedicated scratch so export can never race the live audio thread
    S.allocate(maxFrames_, maxPeriod_);

    const uint32_t dataBytes = (uint32_t)(len * bytes);
    const uint32_t sr = (uint32_t)std::lround(sampleRate_);
    wav.reserve(44 + (size_t)dataBytes);
    auto put32 = [&](uint32_t v) { for (int i = 0; i < 4; ++i) wav.push_back((uint8_t)((v >> (8 * i)) & 0xFF)); };
    auto put16 = [&](uint16_t v) { wav.push_back((uint8_t)(v & 0xFF)); wav.push_back((uint8_t)(v >> 8)); };
    auto putTag = [&](const char* t) { for (int i = 0; i < 4; ++i) wav.push_back((uint8_t)t[i]); };

    putTag("RIFF"); put32(36 + dataBytes); putTag("WAVE");
    putTag("fmt "); put32(16); put16(1); put16(1); put32(sr);
    put32(sr * (uint32_t)bytes); put16((uint16_t)bytes); put16((uint16_t)(bytes * 8));
    putTag("data"); put32(dataBytes);

    std::vector<int16_t> pcm16((size_t)maxFrames_);
    for (int64_t t0 = 0; t0 < len; t0 += maxFrames_) {
        const int n = (int)std::min<int64_t>(maxFrames_, len - t0);
        renderChunk(S, *snap, t0, n, -1, true);
        const float lo = -1.f, hi = 1.f;
        vDSP_vclip(S.mix.data(), 1, &lo, &hi, S.mix.data(), 1, (vDSP_Length)n);
        if (bytes == 2) {
            float sc = 32767.f;
            vDSP_vsmul(S.mix.data(), 1, &sc, S.tmp.data(), 1, (vDSP_Length)n);
            vDSP_vfixr16(S.tmp.data(), 1, pcm16.data(), 1, (vDSP_Length)n);
            for (int i = 0; i < n; ++i) {
                const uint16_t u = (uint16_t)pcm16[(size_t)i];
                wav.push_back((uint8_t)(u & 0xFF));
                wav.push_back((uint8_t)(u >> 8));
            }
        } else {
            float sc = 8388607.f;
            vDSP_vsmul(S.mix.data(), 1, &sc, S.tmp.data(), 1, (vDSP_Length)n);
            for (int i = 0; i < n; ++i) {
                const int32_t v = (int32_t)std::lround(S.tmp[(size_t)i]);
                wav.push_back((uint8_t)(v & 0xFF));
                wav.push_back((uint8_t)((v >> 8) & 0xFF));
                wav.push_back((uint8_t)((v >> 16) & 0xFF));
            }
        }
    }
    return wav;
}

} // namespace pitcheditor
