#include "HostCapture.h"
#include "HostSystemAgent.h"
#include "DriverSetupHelper.h"

#include <d3dcompiler.h>
#include <algorithm>
#include <cmath>
#include <cstring>
#include <mutex>

#pragma comment(lib, "d3d11.lib")
#pragma comment(lib, "dxgi.lib")
#pragma comment(lib, "d3dcompiler.lib")
#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")

namespace osmium
{
    using Microsoft::WRL::ComPtr;

    namespace
    {
        const char* kHdrTonemapVsSource = R"(
float4 main(uint vid : SV_VertexID) : SV_POSITION {
    float2 pos[4] = {
        float2(-1.0,  1.0),
        float2( 1.0,  1.0),
        float2(-1.0, -1.0),
        float2( 1.0, -1.0)
    };
    return float4(pos[vid], 0.0, 1.0);
}
)";

        const char* kHdrTonemapPsSource = R"(
cbuffer CbTonemap : register(b0) {
    float sdrScale;
    uint srcMode;
    uint outPq;
    float pad;
};
Texture2D<float4> tex0 : register(t0);

float3 PqToNits(float3 pq) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 clamped = saturate(pq);
    float3 p = pow(max(clamped, 1e-12), 1.0 / m2);
    float3 num = max(p - c1, 0.0);
    float3 den = max(c2 - c3 * p, 1e-6);
    float3 nits = 10000.0 * pow(max(num / den, 1e-12), 1.0 / m1);
    return lerp(0.0, nits, step(1e-6, clamped));
}

float3 NitsToPq(float3 nits) {
    const float m1 = 0.1593017578125;
    const float m2 = 78.84375;
    const float c1 = 0.8359375;
    const float c2 = 18.8515625;
    const float c3 = 18.6875;
    float3 L = saturate(nits / 10000.0);
    float3 Lm1 = pow(max(L, 1e-12), m1);
    float3 num = c1 + c2 * Lm1;
    float3 den = 1.0 + c3 * Lm1;
    float3 pq = pow(saturate(num / den), m2);
    return lerp(0.0, pq, step(1e-9, L));
}

float3 RollOffHighlights(float3 lin) {
    lin = max(lin, 0.0);
    const float knee = 0.95;
    float peak = max(lin.r, max(lin.g, lin.b));
    if (peak <= knee) {
        return lin;
    }
    float over = peak - knee;
    float newPeak = knee + (1.0 - knee) * (over / (over + 0.30));
    return saturate(lin * (newPeak / max(peak, 1e-6)));
}

float3 LinearToSrgb(float3 c) {
    c = saturate(c);
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(max(c, 1e-6), 1.0 / 2.4) - 0.055;
    return lerp(lo, hi, step(0.0031308, c));
}

float4 main(float4 pos : SV_POSITION) : SV_TARGET {
    float3 raw = tex0.Load(int3(int2(pos.xy), 0)).rgb;

    if (outPq != 0) {
        if (srcMode == 1) {
            return float4(saturate(raw), 1.0);
        }
        float3 scrgb = max(raw, 0.0);
        float3 bt2020Lin;
        bt2020Lin.r = dot(scrgb, float3(0.6274040, 0.3292830, 0.0433130));
        bt2020Lin.g = dot(scrgb, float3(0.0690970, 0.9195400, 0.0113620));
        bt2020Lin.b = dot(scrgb, float3(0.0163916, 0.0880132, 0.8955950));
        bt2020Lin = max(bt2020Lin, 0.0);
        return float4(NitsToPq(bt2020Lin * 80.0), 1.0);
    }

    if (srcMode == 2) {
        return float4(saturate(raw), 1.0);
    }

    float scale = max(sdrScale, 1.0);
    float3 lin = float3(0.0, 0.0, 0.0);

    if (srcMode == 1) {
        float3 bt2020 = PqToNits(saturate(raw)) / (scale * 80.0);
        lin.r = dot(bt2020, float3( 1.660491, -0.587641, -0.072850));
        lin.g = dot(bt2020, float3(-0.124550,  1.132900, -0.008349));
        lin.b = dot(bt2020, float3(-0.018151, -0.100579,  1.118730));
        lin = max(lin, 0.0);
    } else {
        lin = max(raw, 0.0) / scale;
    }

    float3 mapped = RollOffHighlights(lin);
    float3 srgb = LinearToSrgb(mapped);
    return float4(srgb, 1.0);
}
)";

        struct CbTonemapData
        {
            float sdrScale;
            uint32_t srcMode;
            uint32_t outPq;
            float pad;
        };

        // Composites any Win32 cursor (opaque, 32-bit alpha, monochrome mask, or XOR I-beam)
        // directly on GPU with zero GPU->CPU readback using the exact dual-background identity:
        //   out = B + dst * (W - B)
        // where B is the cursor drawn on black (0) and W is the cursor drawn on white (1).
        const char* kCursorCompositePsSource = R"(
cbuffer CbCursor : register(b0) {
    int2 cursorOrigin;
    int2 pad;
};
Texture2D<float4> cleanTex : register(t0);
Texture2D<float4> curBlack : register(t1);
Texture2D<float4> curWhite : register(t2);

float4 main(float4 pos : SV_POSITION) : SV_TARGET {
    int2 p = int2(pos.xy);
    int2 c = p - cursorOrigin;
    float3 dst = cleanTex.Load(int3(p, 0)).rgb;
    float3 b = curBlack.Load(int3(c, 0)).rgb;
    float3 w = curWhite.Load(int3(c, 0)).rgb;
    return float4(saturate(b + dst * (w - b)), 1.0);
}
)";

        struct CbCursorData
        {
            int32_t originX;
            int32_t originY;
            int32_t pad0;
            int32_t pad1;
        };

        // Process-wide compiled HLSL bytecode cache (plain byte vectors, zero static COM objects)
        // so reconnects skip D3DCompile overhead completely.
        const std::vector<uint8_t>& GetFullscreenQuadVsBytecode()
        {
            static std::vector<uint8_t> bytecode;
            static std::once_flag once;
            std::call_once(once, []()
            {
                ComPtr<ID3DBlob> blob, err;
                if (SUCCEEDED(D3DCompile(kHdrTonemapVsSource, strlen(kHdrTonemapVsSource), nullptr, nullptr, nullptr,
                    "main", "vs_5_0", 0, 0, &blob, &err)) && blob)
                {
                    const auto* p = static_cast<const uint8_t*>(blob->GetBufferPointer());
                    bytecode.assign(p, p + blob->GetBufferSize());
                }
            });
            return bytecode;
        }

        const std::vector<uint8_t>& GetHdrTonemapPsBytecode()
        {
            static std::vector<uint8_t> bytecode;
            static std::once_flag once;
            std::call_once(once, []()
            {
                ComPtr<ID3DBlob> blob, err;
                if (SUCCEEDED(D3DCompile(kHdrTonemapPsSource, strlen(kHdrTonemapPsSource), nullptr, nullptr, nullptr,
                    "main", "ps_5_0", 0, 0, &blob, &err)) && blob)
                {
                    const auto* p = static_cast<const uint8_t*>(blob->GetBufferPointer());
                    bytecode.assign(p, p + blob->GetBufferSize());
                }
            });
            return bytecode;
        }

        const std::vector<uint8_t>& GetCursorCompositePsBytecode()
        {
            static std::vector<uint8_t> bytecode;
            static std::once_flag once;
            std::call_once(once, []()
            {
                ComPtr<ID3DBlob> blob, err;
                if (SUCCEEDED(D3DCompile(kCursorCompositePsSource, strlen(kCursorCompositePsSource), nullptr, nullptr,
                    nullptr, "main", "ps_5_0", 0, 0, &blob, &err)) && blob)
                {
                    const auto* p = static_cast<const uint8_t*>(blob->GetBufferPointer());
                    bytecode.assign(p, p + blob->GetBufferSize());
                }
            });
            return bytecode;
        }

        // [COMMIT-1] DXGI downgrade-recovery state.
        //
        // Why this lives here instead of in HostCapture.h: this commit is scoped to
        // HostCapture.cpp only, so no new members may be added to the class. The state
        // below is therefore file-local. That is safe today because the process owns
        // exactly one live HostCapture instance (OsmiumEngine.cpp creates a single
        // local `HostCapture capture;`); Shutdown() resets this state, so a later
        // Initialize() starts from a clean baseline. If a second HostCapture instance
        // ever exists, move these fields into HostCapture as members and delete this
        // block -- do not keep the shared global.
        //
        // What it tracks (requirement 1): the *actual* backend serving frames
        // (DXGI / GDI / secure desktop), so a DuplicateOutput1 failure is never
        // again misread as "already on GDI". The two log levels are:
        //   level 1 -- a DXGI (re)build attempt failed (DuplicateOutput1 hr, legacy
        //              DuplicateOutput hr, or another InitDuplication failure);
        //   level 2 -- we actually committed to the GDI fallback (backend DXGI ->
        //              GDI transition, logged once per transition by DxgiNoteBackend).
        // GDI frames served transiently (the 4s probe, a single frame while the
        // first DXGI frame is still missing) are NOT backend switches and log nothing.
        struct DxgiRecoveryState
        {
            enum class Backend : uint8_t
            {
                Unknown,
                Dxgi,
                Gdi,
                SecureDesktop
            };
            Backend backend = Backend::Unknown;
            // Backoff step for the current GDI-fallback episode. Step 0 retries after
            // 1000 ms, then 2000 / 4000 / 8000 / 16000 ms, capped at 30000 ms
            // (DxgiBackoffDelayMs). Reset to 0 ONLY when a frame is actually acquired
            // and read back (DXGI recovery, end of CaptureNextFrame). A (re)build that
            // never yields a frame advances the step instead -- the old "reset on
            // interface built" is what let a build that kept failing at AcquireNextFrame
            // restart the 1s backoff forever (see [FIXES-V3] in InitDuplication).
            uint32_t backoffStep = 0;
            // [FIXES-V3] True while the current duplication interface has not yet
            // produced a frame that was both acquired and read back. Set when
            // InitDuplication() builds the interface; cleared only on the success
            // path at the end of CaptureNextFrame. Until it clears, the rebuild does
            // not count as a successful retry: the backoff is neither cleared nor
            // reset, and a first-frame failure advances it instead of restarting it.
            bool awaitingFirstFrame = false;
            // [FIXES-V3] Identity of the adapter/output the last InitDuplication()
            // enumeration selected, so the backend-switch / retry log lines can name
            // the capture adapter. (The Intel UHD name in the encoder log is the
            // encode card, not the adapter this output belongs to -- the two must not
            // be confused when diagnosing why duplication fails.) "unknown" until the
            // first enumeration gets far enough to stash them.
            bool hasAdapterLuid = false;
            uint32_t adapterLuidLow = 0;
            int32_t adapterLuidHigh = 0;
            char displayDeviceName[64]{};
            // [FIXES-V3] Refresh rate (Hz) of the captured display's current mode,
            // stashed with the adapter identity above; 0 means unknown. Together with
            // the resolution / color space / HDR flag it describes the display mode
            // the duplication attempt ran against.
            int lastRefreshHz = 0;
            // Topology snapshot taken at fallback entry / DXGI recovery: a change
            // means a display/desktop switch, which retries DXGI immediately instead
            // of waiting out the backoff. Only cheap signals are compared per frame:
            // GetSystemMetrics(SM_CMONITORS) plus the desktop rect already refreshed
            // once per GDI frame by RefreshMonitorBoundsForGdi(), plus the secure-
            // desktop flag already maintained (250 ms throttle) by CaptureSecureDesktop.
            // No per-frame DXGI enumeration, no per-frame OpenInputDesktop.
            bool hasSnapshot = false;
            int lastMonitorCount = -1;
            RECT lastDesktopRect{};
            int lastDesktopW = 0;
            int lastDesktopH = 0;
            bool lastSecureDesktop = false;
        };
        DxgiRecoveryState g_DxgiRecovery;

        const char* DxgiBackendName(DxgiRecoveryState::Backend backend)
        {
            switch (backend)
            {
                case DxgiRecoveryState::Backend::Dxgi: return "DXGI";
                case DxgiRecoveryState::Backend::Gdi: return "GDI";
                case DxgiRecoveryState::Backend::SecureDesktop: return "secure-desktop";
                default: return "unknown";
            }
        }

        // Backoff delay for a rebuild attempt: 1000 ms first, doubling each failure,
        // capped at 30000 ms. `step` is clamped so the shift can never overflow.
        uint64_t DxgiBackoffDelayMs(uint32_t step)
        {
            const uint64_t delayMs = 1000ULL << std::min(step, 5u);
            return delayMs > 30000ULL ? 30000ULL : delayMs;
        }

        // Record a backend change; logs exactly once per transition (level 2 for a
        // confirmed GDI/secure-desktop fallback, INFO for DXGI recovery). Repeated
        // calls with the same backend are silent, so GDI frames during a fallback
        // never spam the log.
        void DxgiNoteBackend(DxgiRecoveryState::Backend next, const char* reason)
        {
            const DxgiRecoveryState::Backend prev = g_DxgiRecovery.backend;
            g_DxgiRecovery.backend = next;
            if (prev == next) return;
            if (next == DxgiRecoveryState::Backend::Dxgi)
            {
                OSM_LOG_INFO("capture backend %s -> DXGI (%s)", DxgiBackendName(prev), reason ? reason : "");
            }
            else
            {
                OSM_LOG_WARN("capture backend %s -> %s (%s)", DxgiBackendName(prev), DxgiBackendName(next),
                             reason ? reason : "");
            }
        }

        // [FIXES-V3] Formats the stashed capture-adapter identity for the backend
        // switch / retry log lines: "adapterLuid=0xXXXXXXXX:0xXXXXXXXX display=\\.\DISPLAY1",
        // with "unknown" for any part that was never captured. The values live in the
        // recovery state so no call site has to thread the adapter/output through.
        void DxgiAdapterIdentityText(char* buf, size_t len)
        {
            if (!buf || len == 0) return;
            char luidText[32];
            if (g_DxgiRecovery.hasAdapterLuid)
            {
                snprintf(luidText, sizeof(luidText), "0x%08X:0x%08X",
                         static_cast<unsigned>(g_DxgiRecovery.adapterLuidLow),
                         static_cast<unsigned>(g_DxgiRecovery.adapterLuidHigh));
            }
            else
            {
                snprintf(luidText, sizeof(luidText), "unknown");
            }
            snprintf(buf, len, "adapterLuid=%s display=%s", luidText,
                     g_DxgiRecovery.displayDeviceName[0] ? g_DxgiRecovery.displayDeviceName : "unknown");
        }

        // [FIXES-V3] Formats the display mode the duplication attempt ran against:
        // "mode=2560x1600@60Hz cs=0 hdr=0" (refresh omitted when unknown). Call sites
        // pass plain values, so no function signature has to carry the adapter or
        // the output around.
        void DxgiModeText(char* buf, size_t len, int width, int height, int colorSpace, bool hdr, int refreshHz)
        {
            if (!buf || len == 0) return;
            if (refreshHz > 0)
            {
                snprintf(buf, len, "mode=%dx%d@%dHz cs=%d hdr=%d", width, height, refreshHz, colorSpace,
                         hdr ? 1 : 0);
            }
            else
            {
                snprintf(buf, len, "mode=%dx%d cs=%d hdr=%d", width, height, colorSpace, hdr ? 1 : 0);
            }
        }

        void DxgiSnapshotTopology(int monitorCount, const RECT& rect, int width, int height, bool secureDesktop)
        {
            g_DxgiRecovery.hasSnapshot = true;
            g_DxgiRecovery.lastMonitorCount = monitorCount;
            g_DxgiRecovery.lastDesktopRect = rect;
            g_DxgiRecovery.lastDesktopW = width;
            g_DxgiRecovery.lastDesktopH = height;
            g_DxgiRecovery.lastSecureDesktop = secureDesktop;
        }

        bool DxgiTopologyChanged(int monitorCount, const RECT& rect, int width, int height, bool secureDesktop)
        {
            if (!g_DxgiRecovery.hasSnapshot) return false;
            if (monitorCount != g_DxgiRecovery.lastMonitorCount) return true;
            if (width != g_DxgiRecovery.lastDesktopW || height != g_DxgiRecovery.lastDesktopH) return true;
            if (rect.left != g_DxgiRecovery.lastDesktopRect.left || rect.top != g_DxgiRecovery.lastDesktopRect.top ||
                rect.right != g_DxgiRecovery.lastDesktopRect.right ||
                rect.bottom != g_DxgiRecovery.lastDesktopRect.bottom)
                return true;
            // Leaving/entering the secure (Winlogon/lock) desktop is a desktop switch too.
            if (secureDesktop != g_DxgiRecovery.lastSecureDesktop) return true;
            return false;
        }

        void DxgiRecoveryReset()
        {
            g_DxgiRecovery = DxgiRecoveryState{};
        }

        // [FIXES-V5] FPS timing split -- diagnostics only, no behavior change.
        //
        // Dot's 2026-12-05 log verdict: the cloud reconnect is NOT the cause of
        // the frame-rate swing (both ends skip cloud signaling from startup;
        // the host stays on DXGI 2560x1600 @ 60Hz while the controller swings
        // 23.9-55.9 fps; host capture takes ~31 ms in low-fps windows vs ~7 ms
        // in high-fps windows, encode ~10 ms, RTT median 3 ms). What the old
        // numbers cannot say is WHERE the ~31 ms goes: the existing
        // m_DiagLastWaitMs is the configured AcquireNextFrame timeout budget,
        // not a measured wait. With a continuously moving picture, split one
        // new frame's capture cost into three measured segments:
        //
        //   1. acquire  -- AcquireNextFrame's MEASURED wait/get time, from just
        //                 before the call to just after it returns.
        //   2. interval -- gap between two consecutive NEW frames' acquire
        //                 returns (NowMicros() deltas). A pointer-only update
        //                 (LastPresentTime == 0) is not a new frame and neither
        //                 starts nor ends an interval.
        //   3. convert  -- conversion + readback after a successful acquire:
        //                 CaptureNv12 / tonemap / CopyResource /
        //                 ReadStagingPixels, up to the point the frame is ready.
        //
        // Why this lives here instead of in HostCapture.h: same reason as the
        // [COMMIT-1] block above -- this commit is scoped to HostCapture.cpp
        // only, so no new members may be added to the class. Safe for the same
        // reason (one live HostCapture instance; Shutdown() resets this state).
        // If a second instance ever exists, move these fields into HostCapture
        // as members and delete this block.
        //
        // Threading: CaptureNextFrame is called from the single capture-loop
        // thread -- the existing diag counters are plain members for the same
        // reason. This state follows that assumption; it adds no locking.
        //
        // Window / statistics: samples accumulate between 2 s diag flushes and
        // are cleared at the flush (see FpsTimingFlushLog). Mean = sum / count
        // over the window's samples; median = upper median, element [n/2] after
        // an in-place sort (the vector is cleared right after the flush). The
        // first sample after a backend switch, a rebuild, or a long
        // static-desktop stretch can be huge (it spans the gap); it moves the
        // mean of that one window but not the median -- read interval by its
        // median, not its mean. GDI frames, secure-desktop frames and
        // pointer-only updates contribute no samples; a window with no new
        // DXGI frame logs no timing line.
        struct FpsTimingWindow
        {
            // A 2 s window holds far fewer samples at any sane frame rate; the
            // cap only guards against a pathological window (flush starved for
            // minutes). Extra samples are dropped silently, never logged.
            static constexpr size_t kMaxSamples = 4096;

            std::vector<uint32_t> acquireUs;
            std::vector<uint32_t> intervalUs;
            std::vector<uint32_t> convertUs;
            uint64_t acquireSumUs = 0;
            uint64_t intervalSumUs = 0;
            uint64_t convertSumUs = 0;
            // NowMicros() stamped right after the previous new-frame acquire
            // return; hasPrevNewFrame tells whether it is valid.
            uint64_t prevNewFrameAcquireEndUs = 0;
            bool hasPrevNewFrame = false;

            bool Empty() const { return acquireUs.empty() && intervalUs.empty() && convertUs.empty(); }

            void Reset()
            {
                acquireUs.clear();
                intervalUs.clear();
                convertUs.clear();
                acquireSumUs = 0;
                intervalSumUs = 0;
                convertSumUs = 0;
                prevNewFrameAcquireEndUs = 0;
                hasPrevNewFrame = false;
            }
        };

        FpsTimingWindow g_FpsTiming;

        void FpsTimingReset()
        {
            g_FpsTiming.Reset();
        }

        void FpsTimingRecord(std::vector<uint32_t>& samples, uint64_t& sumUs, uint64_t valueUs)
        {
            if (samples.size() >= FpsTimingWindow::kMaxSamples) return;
            samples.push_back(static_cast<uint32_t>(valueUs));
            sumUs += valueUs;
        }

        // Median of one window's samples, in µs. Sorts in place -- the caller
        // clears the vector right after the flush -- so this must only be called
        // from the 2 s diag flush, never on the per-frame path. Upper median
        // for even counts. Sorting a few hundred samples once per 2 s is
        // negligible; the per-frame cost is a single push_back (see
        // FpsTimingRecord). <algorithm> (std::sort) is already included.
        uint32_t FpsTimingMedianUs(std::vector<uint32_t>& samples)
        {
            if (samples.empty()) return 0;
            std::sort(samples.begin(), samples.end());
            return samples[samples.size() / 2];
        }

        // One extra summary line per 2 s window, right after the existing [diag]
        // line, same cadence, same block. Skipped entirely when the window holds
        // no new DXGI frame (static desktop, GDI fallback, secure desktop):
        // no samples, no line, no noise. Times are ms with 0.1 ms resolution;
        // the underlying samples are µs.
        void FpsTimingFlushLog()
        {
            if (g_FpsTiming.Empty()) return;
            const auto medMs = [](std::vector<uint32_t>& samples)
            {
                return static_cast<double>(FpsTimingMedianUs(samples)) / 1000.0;
            };
            const auto meanMs = [](const std::vector<uint32_t>& samples, uint64_t sumUs)
            {
                return samples.empty() ? 0.0
                                       : static_cast<double>(sumUs) / static_cast<double>(samples.size()) / 1000.0;
            };
            OSM_LOG_INFO("[diag] fps-timing acq med=%.1fms mean=%.1fms n=%u | interval med=%.1fms mean=%.1fms n=%u | convert med=%.1fms mean=%.1fms n=%u",
                         medMs(g_FpsTiming.acquireUs), meanMs(g_FpsTiming.acquireUs, g_FpsTiming.acquireSumUs),
                         static_cast<unsigned>(g_FpsTiming.acquireUs.size()),
                         medMs(g_FpsTiming.intervalUs), meanMs(g_FpsTiming.intervalUs, g_FpsTiming.intervalSumUs),
                         static_cast<unsigned>(g_FpsTiming.intervalUs.size()),
                         medMs(g_FpsTiming.convertUs), meanMs(g_FpsTiming.convertUs, g_FpsTiming.convertSumUs),
                         static_cast<unsigned>(g_FpsTiming.convertUs.size()));
            g_FpsTiming.Reset();
        }

        std::wstring ResolveMonitorDeviceName(const wchar_t* gdiDeviceName)
        {
            if (!gdiDeviceName || !*gdiDeviceName) return L"";

            UINT32 pathCount = 0;
            UINT32 modeCount = 0;
            if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &pathCount, &modeCount) == ERROR_SUCCESS &&
                pathCount > 0 && modeCount > 0)
            {
                std::vector<DISPLAYCONFIG_PATH_INFO> paths(pathCount);
                std::vector<DISPLAYCONFIG_MODE_INFO> modes(modeCount);
                if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &pathCount, paths.data(), &modeCount, modes.data(),
                                       nullptr) == ERROR_SUCCESS)
                {
                    for (UINT32 i = 0; i < pathCount; ++i)
                    {
                        DISPLAYCONFIG_SOURCE_DEVICE_NAME srcName{};
                        srcName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
                        srcName.header.size = sizeof(srcName);
                        srcName.header.adapterId = paths[i].sourceInfo.adapterId;
                        srcName.header.id = paths[i].sourceInfo.id;
                        if (DisplayConfigGetDeviceInfo(&srcName.header) != ERROR_SUCCESS ||
                            _wcsicmp(srcName.viewGdiDeviceName, gdiDeviceName) != 0)
                        {
                            continue;
                        }

                        DISPLAYCONFIG_TARGET_DEVICE_NAME tgtName{};
                        tgtName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
                        tgtName.header.size = sizeof(tgtName);
                        tgtName.header.adapterId = paths[i].targetInfo.adapterId;
                        tgtName.header.id = paths[i].targetInfo.id;
                        if (DisplayConfigGetDeviceInfo(&tgtName.header) == ERROR_SUCCESS)
                        {
                            std::wstring friendly(tgtName.monitorFriendlyDeviceName);
                            if (!friendly.empty())
                            {
                                return friendly;
                            }
                        }
                    }
                }
            }

            DISPLAY_DEVICEW monDev{};
            monDev.cb = sizeof(monDev);
            if (EnumDisplayDevicesW(gdiDeviceName, 0, &monDev, 0) && monDev.DeviceString[0] != L'\0')
            {
                return monDev.DeviceString;
            }

            const wchar_t* shortName = wcsrchr(gdiDeviceName, L'\\');
            return shortName ? (shortName + 1) : gdiDeviceName;
        }
    }

    HostCapture::~HostCapture()
    {
        Shutdown();
    }

    std::vector<OsmiumDisplayInfo> HostCapture::EnumerateDisplays()
    {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        std::vector<OsmiumDisplayInfo> result;

        ComPtr<IDXGIFactory1> factory;
        if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory))))
        {
            return result;
        }

        int globalIndex = 0;
        for (UINT a = 0;; ++a)
        {
            ComPtr<IDXGIAdapter1> adapter;
            if (factory->EnumAdapters1(a, &adapter) == DXGI_ERROR_NOT_FOUND) break;

            for (UINT o = 0;; ++o)
            {
                ComPtr<IDXGIOutput> output;
                if (adapter->EnumOutputs(o, &output) == DXGI_ERROR_NOT_FOUND) break;

                DXGI_OUTPUT_DESC desc{};
                if (FAILED(output->GetDesc(&desc)) || !desc.AttachedToDesktop) continue;

                DEVMODEW dm{};
                dm.dmSize = sizeof(dm);
                int hz = 60;
                if (EnumDisplaySettingsW(desc.DeviceName, ENUM_CURRENT_SETTINGS, &dm) && dm.dmDisplayFrequency > 0)
                {
                    hz = static_cast<int>(dm.dmDisplayFrequency);
                }

                OsmiumDisplayInfo info{};
                info.index = globalIndex++;
                info.left = desc.DesktopCoordinates.left;
                info.top = desc.DesktopCoordinates.top;
                info.width = desc.DesktopCoordinates.right - desc.DesktopCoordinates.left;
                info.height = desc.DesktopCoordinates.bottom - desc.DesktopCoordinates.top;
                info.refreshRate = hz;
                info.isPrimary = (info.left == 0 && info.top == 0) ? 1 : 0;

                char utf8Name[128]{};
                WideCharToMultiByte(CP_UTF8, 0, desc.DeviceName, -1, utf8Name, sizeof(utf8Name), nullptr, nullptr);
                snprintf(info.name, sizeof(info.name), "Display %d (%s)", info.index + 1, utf8Name);

                std::wstring friendlyDev = ResolveMonitorDeviceName(desc.DeviceName);
                WideCharToMultiByte(CP_UTF8, 0, friendlyDev.c_str(), -1, info.deviceName, sizeof(info.deviceName),
                                    nullptr, nullptr);

                result.push_back(info);
            }
        }

        return result;
    }

    bool HostCapture::Initialize(int displayIndex, bool captureCursor)
    {
        Shutdown();
        m_DisplayIndex = displayIndex;
        SetCaptureCursor(captureCursor);

        if (InitDuplication())
        {
            OSM_LOG_INFO("HostCapture initialized DXGI Desktop Duplication on display %d (%dx%d)",
                         m_DisplayIndex, m_Width, m_Height);
            return true;
        }

        if (!RefreshMonitorBoundsForGdi())
        {
            m_DesktopRect.left = 0;
            m_DesktopRect.top = 0;
            m_Width = GetSystemMetrics(SM_CXSCREEN);
            m_Height = GetSystemMetrics(SM_CYSCREEN);
            if (m_Width <= 0) m_Width = 1920;
            if (m_Height <= 0) m_Height = 1080;
            m_DesktopRect.right = m_Width;
            m_DesktopRect.bottom = m_Height;
        }
        // [COMMIT-1] Level 2: confirmed GDI fallback. The per-attempt reason was
        // already logged as level 1 inside InitDuplication (DuplicateOutput1 hr).
        // Arm the first backoff step (retry DXGI in 1000 ms) instead of retrying
        // every 250 ms, and snapshot the topology so a display/desktop switch can
        // trigger an earlier retry. GDI keeps serving frames normally meanwhile.
        const uint64_t initNowMs = NowMillis();
        g_DxgiRecovery.backoffStep = 0;
        m_LastDuplRetryMs = initNowMs;
        m_GdiFallbackUntilMs = initNowMs + DxgiBackoffDelayMs(0);
        DxgiSnapshotTopology(GetSystemMetrics(SM_CMONITORS), m_DesktopRect, m_Width, m_Height, m_OnSecureDesktop);
        // [FIXES-V3] Name the capture adapter / display mode the startup attempt ran
        // against (stashed by the failed InitDuplication, if it got that far).
        char initAdapterText[96];
        DxgiAdapterIdentityText(initAdapterText, sizeof(initAdapterText));
        char initModeText[64];
        DxgiModeText(initModeText, sizeof(initModeText), m_Width, m_Height,
                     static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
        char initReason[384];
        snprintf(initReason, sizeof(initReason),
                 "DXGI duplication unavailable at startup; confirmed GDI fallback on display %d (%dx%d), "
                 "next DXGI retry in %llu ms, sooner on display/desktop switch (%s, %s)",
                 m_DisplayIndex, m_Width, m_Height, DxgiBackoffDelayMs(0), initAdapterText, initModeText);
        DxgiNoteBackend(DxgiRecoveryState::Backend::Gdi, initReason);
        return true;
    }

    void HostCapture::ReleaseD3DResources()
    {
        m_SrcCopySrv.Reset();
        m_SrcCopyTex.Reset();
        m_SrcCopyFmt = DXGI_FORMAT_UNKNOWN;
        m_SrcCopyW = 0;
        m_SrcCopyH = 0;
        m_TonemapRtv.Reset();
        m_TonemapRtTex.Reset();
        m_TonemapFmt = DXGI_FORMAT_UNKNOWN;
        m_TonemapW = 0;
        m_TonemapH = 0;
        m_TonemapVs.Reset();
        m_TonemapPs.Reset();
        m_TonemapCb.Reset();
        m_OutputIsHdr = false;
        m_OutputColorSpace = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
        m_SdrWhiteScale = 1.0f;
        m_LastWhiteQueryMs = 0;
        m_LastLoggedAcqFmt = DXGI_FORMAT_UNKNOWN;

        if (m_DuplicationFrameHeld)
        {
            m_Duplication->ReleaseFrame();
            m_DuplicationFrameHeld = false;
        }
        m_Duplication.Reset();
        m_StagingTex.Reset();
        m_StagingFmt = DXGI_FORMAT_UNKNOWN;
        m_Nv12 = {};
        m_DxgiPointerSeen = false;
        m_DxgiPointerVisible = false;
        m_DxgiPointerHasShape = false;
        m_DxgiPointerX = 0;
        m_DxgiPointerY = 0;
        m_DxgiPointerW = 0;
        m_DxgiPointerH = 0;
        m_DxgiPointerShapeGen = 0;
        m_DxgiPointerRawBuf.clear();
        m_DxgiPointerBlack.clear();
        m_DxgiPointerWhite.clear();
        m_Context.Reset();
        m_Device.Reset();
    }

    void HostCapture::Shutdown()
    {
        ReleaseD3DResources();
        ReleaseCursorScratch();
        m_LastFramePixels.clear();
        m_LastFrameIsHdr10Pq = false;
        m_HasLastFrame = false;
        m_LastDxgiFrameOrGdiProbeMs = 0;
        m_InitialHdrTimeouts = 0;
        m_ConsecutiveDuplFailures = 0;
        m_GdiFallbackUntilMs = 0;
        // [FIXES-V5-LOCKSCREEN] Drop the last attempt's verdict with the session.
        m_DuplicateOutput1Attempted.store(false, std::memory_order_relaxed);
        m_DuplicateOutput1Hr.store(0, std::memory_order_relaxed);
        m_DuplicateOutputAttempted.store(false, std::memory_order_relaxed);
        m_DuplicateOutputHr.store(0, std::memory_order_relaxed);
        // [COMMIT-1] A later Initialize() starts from a clean recovery baseline.
        DxgiRecoveryReset();
        // [FIXES-V5] A later Initialize() starts from a clean timing baseline
        // (in particular, no stale "previous new frame" timestamp, which would
        // otherwise produce one bogus interval sample spanning the gap).
        FpsTimingReset();
    }

    bool HostCapture::EnsureCursorScratch(int minSize)
    {
        const int clampedReq = std::clamp(minSize, kMinCursorBoxSize, kMaxCursorBoxSize);
        if (m_CursorBlackDc && m_CursorBlackBits && m_CursorWhiteDc && m_CursorWhiteBits &&
            m_CursorScratchSize >= clampedReq)
        {
            return true;
        }
        int targetSize = kMinCursorBoxSize;
        while (targetSize < clampedReq && targetSize < kMaxCursorBoxSize)
        {
            targetSize *= 2;
        }
        targetSize = std::min(targetSize, kMaxCursorBoxSize);
        ReleaseCursorScratch();

        m_CursorScreenDc = GetDC(nullptr);
        if (!m_CursorScreenDc) return false;

        BITMAPINFO bmi{};
        bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bmi.bmiHeader.biWidth = targetSize;
        bmi.bmiHeader.biHeight = -targetSize;
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;

        m_CursorBlackDc = CreateCompatibleDC(m_CursorScreenDc);
        m_CursorWhiteDc = CreateCompatibleDC(m_CursorScreenDc);
        if (!m_CursorBlackDc || !m_CursorWhiteDc)
        {
            ReleaseCursorScratch();
            return false;
        }

        m_CursorBlackBmp = CreateDIBSection(m_CursorScreenDc, &bmi, DIB_RGB_COLORS,
                                            reinterpret_cast<void**>(&m_CursorBlackBits), nullptr, 0);
        m_CursorWhiteBmp = CreateDIBSection(m_CursorScreenDc, &bmi, DIB_RGB_COLORS,
                                            reinterpret_cast<void**>(&m_CursorWhiteBits), nullptr, 0);
        if (!m_CursorBlackBmp || !m_CursorBlackBits || !m_CursorWhiteBmp || !m_CursorWhiteBits)
        {
            ReleaseCursorScratch();
            return false;
        }

        m_CursorBlackOld = SelectObject(m_CursorBlackDc, m_CursorBlackBmp);
        m_CursorWhiteOld = SelectObject(m_CursorWhiteDc, m_CursorWhiteBmp);
        m_CursorScratchSize = targetSize;
        return true;
    }

    void HostCapture::ReleaseCursorScratch()
    {
        if (m_CursorBlackDc && m_CursorBlackOld) SelectObject(m_CursorBlackDc, m_CursorBlackOld);
        if (m_CursorBlackBmp) DeleteObject(m_CursorBlackBmp);
        if (m_CursorBlackDc) DeleteDC(m_CursorBlackDc);
        if (m_CursorWhiteDc && m_CursorWhiteOld) SelectObject(m_CursorWhiteDc, m_CursorWhiteOld);
        if (m_CursorWhiteBmp) DeleteObject(m_CursorWhiteBmp);
        if (m_CursorWhiteDc) DeleteDC(m_CursorWhiteDc);
        if (m_CursorScreenDc) ReleaseDC(nullptr, m_CursorScreenDc);

        m_CursorScreenDc = nullptr;
        m_CursorBlackDc = nullptr;
        m_CursorBlackBmp = nullptr;
        m_CursorBlackOld = nullptr;
        m_CursorBlackBits = nullptr;
        m_CursorWhiteDc = nullptr;
        m_CursorWhiteBmp = nullptr;
        m_CursorWhiteOld = nullptr;
        m_CursorWhiteBits = nullptr;
        m_CursorScratchSize = 0;
        m_CursorPrevBlack.clear();
        m_CursorPrevWhite.clear();
        m_GdiAniHandle = nullptr;
        m_GdiAniStep = 0;
        m_GdiAniLastStepMs = 0;
        m_GdiAniProbedStatic = false;
        m_GdiAniStep0Snapshot.clear();
    }

    bool HostCapture::QueryGdiCursorMetrics(HCURSOR hCursor, int& outHotX, int& outHotY, int& outW, int& outH) const
    {
        if (!hCursor) return false;
        ICONINFO ii{};
        if (!GetIconInfo(hCursor, &ii)) return false;
        outHotX = static_cast<int>(ii.xHotspot);
        outHotY = static_cast<int>(ii.yHotspot);

        int bmpW = 0;
        int bmpH = 0;
        if (ii.hbmColor)
        {
            BITMAP bm{};
            if (GetObjectW(ii.hbmColor, sizeof(bm), &bm) > 0)
            {
                bmpW = bm.bmWidth;
                bmpH = std::abs(bm.bmHeight);
            }
        }
        else if (ii.hbmMask)
        {
            BITMAP bm{};
            if (GetObjectW(ii.hbmMask, sizeof(bm), &bm) > 0)
            {
                bmpW = bm.bmWidth;
                bmpH = std::abs(bm.bmHeight) / 2;
            }
        }
        if (ii.hbmMask) DeleteObject(ii.hbmMask);
        if (ii.hbmColor) DeleteObject(ii.hbmColor);

        const int sysW = GetSystemMetrics(SM_CXCURSOR);
        const int sysH = GetSystemMetrics(SM_CYCURSOR);
        outW = std::clamp(std::max({bmpW, sysW, 32}), 32, kMaxCursorBoxSize);
        outH = std::clamp(std::max({bmpH, sysH, 32}), 32, kMaxCursorBoxSize);
        return true;
    }

    UINT HostCapture::ResolveGdiAniStep(HCURSOR hCursor, int curW, int curH, uint64_t nowMs)
    {
        if (!hCursor) return 0;
        if (hCursor != m_GdiAniHandle)
        {
            m_GdiAniHandle = hCursor;
            m_GdiAniStep = 0;
            m_GdiAniLastStepMs = nowMs;
            m_GdiAniProbedStatic = false;
            m_GdiAniStep0Snapshot.clear();
            return 0;
        }
        if (m_GdiAniProbedStatic || (nowMs - m_GdiAniLastStepMs) < 66ULL)
        {
            return m_GdiAniStep;
        }

        m_GdiAniLastStepMs = nowMs;
        if (!EnsureCursorScratch(std::max(curW, curH)))
        {
            return 0;
        }

        const int stride = m_CursorScratchSize;
        if (m_GdiAniStep == 0 && m_GdiAniStep0Snapshot.empty())
        {
            for (int y = 0; y < curH; ++y)
            {
                std::memset(m_CursorBlackBits + static_cast<size_t>(y) * stride, 0x00, static_cast<size_t>(curW) * 4);
            }
            DrawIconEx(m_CursorBlackDc, 0, 0, hCursor, 0, 0, 0, nullptr, DI_NORMAL);
            GdiFlush();
            m_GdiAniStep0Snapshot.resize(static_cast<size_t>(curW) * static_cast<size_t>(curH));
            for (int y = 0; y < curH; ++y)
            {
                std::memcpy(m_GdiAniStep0Snapshot.data() + static_cast<size_t>(y) * curW,
                            m_CursorBlackBits + static_cast<size_t>(y) * stride,
                            static_cast<size_t>(curW) * 4);
            }
        }

        const UINT nextStep = m_GdiAniStep + 1U;
        for (int y = 0; y < curH; ++y)
        {
            std::memset(m_CursorBlackBits + static_cast<size_t>(y) * stride, 0x00, static_cast<size_t>(curW) * 4);
        }
        if (!DrawIconEx(m_CursorBlackDc, 0, 0, hCursor, 0, 0, nextStep, nullptr, DI_NORMAL))
        {
            // Reached end of .ani frame sequence; loop back to frame 0.
            m_GdiAniStep = 0;
            return 0;
        }
        GdiFlush();

        if (nextStep == 1U)
        {
            bool identical = (m_GdiAniStep0Snapshot.size() == static_cast<size_t>(curW) * static_cast<size_t>(curH));
            for (int y = 0; identical && y < curH; ++y)
            {
                if (std::memcmp(m_GdiAniStep0Snapshot.data() + static_cast<size_t>(y) * curW,
                                m_CursorBlackBits + static_cast<size_t>(y) * stride,
                                static_cast<size_t>(curW) * 4) != 0)
                {
                    identical = false;
                }
            }
            if (identical)
            {
                // Static .cur ignores istepIfAniCur; stop probing to avoid unnecessary GDI draws.
                m_GdiAniProbedStatic = true;
                m_GdiAniStep = 0;
                m_GdiAniStep0Snapshot.clear();
                return 0;
            }
        }

        m_GdiAniStep = nextStep;
        return m_GdiAniStep;
    }

    void HostCapture::UpdateDxgiPointer(const DXGI_OUTDUPL_FRAME_INFO& frameInfo)
    {
        if (!m_Duplication || frameInfo.LastMouseUpdateTime.QuadPart == 0)
        {
            return;
        }

        m_DxgiPointerSeen = true;
        m_DxgiPointerVisible = (frameInfo.PointerPosition.Visible != FALSE);
        m_DxgiPointerX = frameInfo.PointerPosition.Position.x;
        m_DxgiPointerY = frameInfo.PointerPosition.Position.y;

        if (frameInfo.PointerShapeBufferSize == 0)
        {
            return;
        }

        m_DxgiPointerRawBuf.resize(frameInfo.PointerShapeBufferSize);
        UINT requiredSize = 0;
        DXGI_OUTDUPL_POINTER_SHAPE_INFO shapeInfo{};
        HRESULT hr = m_Duplication->GetFramePointerShape(
            frameInfo.PointerShapeBufferSize,
            m_DxgiPointerRawBuf.data(),
            &requiredSize,
            &shapeInfo);
        if (hr == DXGI_ERROR_MORE_DATA && requiredSize > 0)
        {
            m_DxgiPointerRawBuf.resize(requiredSize);
            hr = m_Duplication->GetFramePointerShape(
                requiredSize,
                m_DxgiPointerRawBuf.data(),
                &requiredSize,
                &shapeInfo);
        }
        if (FAILED(hr) || requiredSize == 0 || shapeInfo.Width == 0 || shapeInfo.Height == 0)
        {
            return;
        }

        const bool isMono = (shapeInfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MONOCHROME);
        const int curW = static_cast<int>(shapeInfo.Width);
        const int curH = isMono ? static_cast<int>(shapeInfo.Height / 2U) : static_cast<int>(shapeInfo.Height);
        if (curW <= 0 || curH <= 0 || curW > kMaxCursorBoxSize || curH > kMaxCursorBoxSize)
        {
            return;
        }

        const size_t pixelCount = static_cast<size_t>(curW) * static_cast<size_t>(curH);
        m_DxgiPointerBlack.assign(pixelCount, 0xFF000000U);
        m_DxgiPointerWhite.assign(pixelCount, 0xFFFFFFFFU);

        const uint8_t* raw = m_DxgiPointerRawBuf.data();
        const size_t pitch = shapeInfo.Pitch;
        if (isMono)
        {
            if (pitch * static_cast<size_t>(curH) * 2U > requiredSize) return;
            for (int y = 0; y < curH; ++y)
            {
                const uint8_t* andRow = raw + static_cast<size_t>(y) * pitch;
                const uint8_t* xorRow = raw + static_cast<size_t>(y + curH) * pitch;
                for (int x = 0; x < curW; ++x)
                {
                    const uint8_t mask = static_cast<uint8_t>(0x80U >> (x & 7));
                    const bool andBit = (andRow[x >> 3] & mask) != 0;
                    const bool xorBit = (xorRow[x >> 3] & mask) != 0;
                    const uint32_t bVal = xorBit ? 0xFFFFFFFFU : 0xFF000000U;
                    const uint32_t wVal = (andBit != xorBit) ? 0xFFFFFFFFU : 0xFF000000U;
                    const size_t idx = static_cast<size_t>(y) * curW + x;
                    m_DxgiPointerBlack[idx] = bVal;
                    m_DxgiPointerWhite[idx] = wVal;
                }
            }
        }
        else if (shapeInfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_COLOR)
        {
            if (pitch * static_cast<size_t>(curH) > requiredSize) return;
            for (int y = 0; y < curH; ++y)
            {
                const uint8_t* row = raw + static_cast<size_t>(y) * pitch;
                for (int x = 0; x < curW; ++x)
                {
                    const uint8_t sb = row[x * 4 + 0];
                    const uint8_t sg = row[x * 4 + 1];
                    const uint8_t sr = row[x * 4 + 2];
                    const uint8_t sa = row[x * 4 + 3];
                    const uint32_t invA = 255U - sa;
                    const uint32_t bb = (static_cast<uint32_t>(sb) * sa + 127U) / 255U;
                    const uint32_t bg = (static_cast<uint32_t>(sg) * sa + 127U) / 255U;
                    const uint32_t br = (static_cast<uint32_t>(sr) * sa + 127U) / 255U;
                    const uint32_t wb = std::min<uint32_t>(255U, bb + invA);
                    const uint32_t wg = std::min<uint32_t>(255U, bg + invA);
                    const uint32_t wr = std::min<uint32_t>(255U, br + invA);
                    const size_t idx = static_cast<size_t>(y) * curW + x;
                    m_DxgiPointerBlack[idx] = bb | (bg << 8) | (br << 16) | 0xFF000000U;
                    m_DxgiPointerWhite[idx] = wb | (wg << 8) | (wr << 16) | 0xFF000000U;
                }
            }
        }
        else if (shapeInfo.Type == DXGI_OUTDUPL_POINTER_SHAPE_TYPE_MASKED_COLOR)
        {
            if (pitch * static_cast<size_t>(curH) > requiredSize) return;
            for (int y = 0; y < curH; ++y)
            {
                const uint8_t* row = raw + static_cast<size_t>(y) * pitch;
                for (int x = 0; x < curW; ++x)
                {
                    const uint8_t sb = row[x * 4 + 0];
                    const uint8_t sg = row[x * 4 + 1];
                    const uint8_t sr = row[x * 4 + 2];
                    const uint8_t mask = row[x * 4 + 3];
                    const size_t idx = static_cast<size_t>(y) * curW + x;
                    if (mask == 0)
                    {
                        const uint32_t opaque = uint32_t(sb) | (uint32_t(sg) << 8) | (uint32_t(sr) << 16) | 0xFF000000U;
                        m_DxgiPointerBlack[idx] = opaque;
                        m_DxgiPointerWhite[idx] = opaque;
                    }
                    else
                    {
                        m_DxgiPointerBlack[idx] = uint32_t(sb) | (uint32_t(sg) << 8) | (uint32_t(sr) << 16) |
                            0xFF000000U;
                        m_DxgiPointerWhite[idx] = uint32_t(255U - sb) | (uint32_t(255U - sg) << 8) |
                            (uint32_t(255U - sr) << 16) | 0xFF000000U;
                    }
                }
            }
        }
        else
        {
            return;
        }

        m_DxgiPointerW = curW;
        m_DxgiPointerH = curH;
        m_DxgiPointerHasShape = true;
        ++m_DxgiPointerShapeGen;
    }

    bool HostCapture::RefreshMonitorBoundsForGdi()
    {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        auto displays = EnumerateDisplays();
        for (const auto& d : displays)
        {
            if (d.index == m_DisplayIndex || (m_DisplayIndex < 0 && d.isPrimary))
            {
                if (d.width > 0 && d.height > 0)
                {
                    m_DesktopRect = {d.left, d.top, d.left + d.width, d.top + d.height};
                    m_Width = d.width;
                    m_Height = d.height;
                    return true;
                }
            }
        }
        if (!displays.empty() && displays[0].width > 0 && displays[0].height > 0)
        {
            const auto& d = displays[0];
            m_DesktopRect = {d.left, d.top, d.left + d.width, d.top + d.height};
            m_Width = d.width;
            m_Height = d.height;
            return true;
        }
        int w = GetSystemMetrics(SM_CXSCREEN);
        int h = GetSystemMetrics(SM_CYSCREEN);
        if (w > 0 && h > 0)
        {
            m_DesktopRect = {0, 0, w, h};
            m_Width = w;
            m_Height = h;
            return true;
        }
        return false;
    }

    void HostCapture::RefreshOutputHdrState()
    {
        uint64_t nowMs = NowMillis();
        if (m_LastWhiteQueryMs != 0 && (nowMs - m_LastWhiteQueryMs) < 2000)
        {
            return;
        }
        m_LastWhiteQueryMs = nowMs;
        QueryOutputHdrStateAndWhite(m_DeviceName.c_str(), m_OutputColorSpace, m_OutputIsHdr, m_SdrWhiteScale);
    }

    void HostCapture::QueryOutputHdrStateAndWhite(
        const wchar_t* gdiDeviceName,
        DXGI_COLOR_SPACE_TYPE dxgiColorSpace,
        bool& outIsHdr,
        float& outSdrScale) const
    {
        bool dxgiHdr = (dxgiColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 ||
            dxgiColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G10_NONE_P709);
        outIsHdr = dxgiHdr;
        outSdrScale = dxgiHdr ? 2.5f : 1.0f;

        if (!gdiDeviceName || !*gdiDeviceName) return;

        UINT32 numPaths = 0, numModes = 0;
        if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &numPaths, &numModes) != ERROR_SUCCESS || numPaths == 0)
        {
            return;
        }

        std::vector<DISPLAYCONFIG_PATH_INFO> paths(numPaths);
        std::vector<DISPLAYCONFIG_MODE_INFO> modes(numModes);
        if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &numPaths, paths.data(), &numModes, modes.data(), nullptr) !=
            ERROR_SUCCESS)
        {
            return;
        }

        for (UINT32 i = 0; i < numPaths; ++i)
        {
            DISPLAYCONFIG_SOURCE_DEVICE_NAME srcName{};
            srcName.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            srcName.header.size = sizeof(srcName);
            srcName.header.adapterId = paths[i].sourceInfo.adapterId;
            srcName.header.id = paths[i].sourceInfo.id;
            if (DisplayConfigGetDeviceInfo(&srcName.header) != ERROR_SUCCESS) continue;

            if (_wcsicmp(srcName.viewGdiDeviceName, gdiDeviceName) == 0)
            {
                DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO advInfo{};
                advInfo.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO;
                advInfo.header.size = sizeof(advInfo);
                advInfo.header.adapterId = paths[i].targetInfo.adapterId;
                advInfo.header.id = paths[i].targetInfo.id;
                if (DisplayConfigGetDeviceInfo(&advInfo.header) == ERROR_SUCCESS)
                {
                    outIsHdr = (advInfo.advancedColorEnabled != 0) && (advInfo.wideColorEnforced == 0);
                }

                DISPLAYCONFIG_SDR_WHITE_LEVEL whiteLevel{};
                whiteLevel.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SDR_WHITE_LEVEL;
                whiteLevel.header.size = sizeof(whiteLevel);
                whiteLevel.header.adapterId = paths[i].targetInfo.adapterId;
                whiteLevel.header.id = paths[i].targetInfo.id;
                if (DisplayConfigGetDeviceInfo(&whiteLevel.header) == ERROR_SUCCESS && whiteLevel.SDRWhiteLevel >= 1000)
                {
                    outSdrScale = std::clamp(static_cast<float>(whiteLevel.SDRWhiteLevel) / 1000.0f, 1.0f, 12.5f);
                }
                else if (outIsHdr)
                {
                    outSdrScale = 2.5f;
                }
                else
                {
                    outSdrScale = 1.0f;
                }
                break;
            }
        }
    }

    bool HostCapture::EnsureHdrTonemapPipeline(UINT width, UINT height, DXGI_FORMAT srcFmt, DXGI_FORMAT dstFmt)
    {
        if (!m_Device || !m_Context || width == 0 || height == 0) return false;

        if (!m_TonemapVs || !m_TonemapPs || !m_TonemapCb)
        {
            const auto& vsBytes = GetFullscreenQuadVsBytecode();
            const auto& psBytes = GetHdrTonemapPsBytecode();
            if (vsBytes.empty() || psBytes.empty())
            {
                OSM_LOG_ERROR("HDR tonemap shader compile failed");
                return false;
            }
            if (FAILED(m_Device->CreateVertexShader(vsBytes.data(), vsBytes.size(), nullptr, &m_TonemapVs)) ||
                FAILED(m_Device->CreatePixelShader(psBytes.data(), psBytes.size(), nullptr, &m_TonemapPs)))
            {
                return false;
            }

            D3D11_BUFFER_DESC cbd{};
            cbd.ByteWidth = sizeof(CbTonemapData);
            cbd.Usage = D3D11_USAGE_DYNAMIC;
            cbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
            cbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
            if (FAILED(m_Device->CreateBuffer(&cbd, nullptr, &m_TonemapCb)))
            {
                return false;
            }
        }

        if (!m_SrcCopyTex || m_SrcCopyFmt != srcFmt || m_SrcCopyW != width || m_SrcCopyH != height)
        {
            m_SrcCopySrv.Reset();
            m_SrcCopyTex.Reset();
            D3D11_TEXTURE2D_DESC sd{};
            sd.Width = width;
            sd.Height = height;
            sd.MipLevels = 1;
            sd.ArraySize = 1;
            sd.Format = srcFmt;
            sd.SampleDesc.Count = 1;
            sd.Usage = D3D11_USAGE_DEFAULT;
            sd.BindFlags = D3D11_BIND_SHADER_RESOURCE;
            if (FAILED(m_Device->CreateTexture2D(&sd, nullptr, &m_SrcCopyTex)) ||
                FAILED(m_Device->CreateShaderResourceView(m_SrcCopyTex.Get(), nullptr, &m_SrcCopySrv)))
            {
                return false;
            }
            m_SrcCopyFmt = srcFmt;
            m_SrcCopyW = width;
            m_SrcCopyH = height;
        }

        if (!m_TonemapRtTex || !m_TonemapRtv || m_TonemapFmt != dstFmt || m_TonemapW != width || m_TonemapH != height)
        {
            m_TonemapRtv.Reset();
            m_TonemapRtTex.Reset();
            D3D11_TEXTURE2D_DESC rtd{};
            rtd.Width = width;
            rtd.Height = height;
            rtd.MipLevels = 1;
            rtd.ArraySize = 1;
            rtd.Format = dstFmt;
            rtd.SampleDesc.Count = 1;
            rtd.Usage = D3D11_USAGE_DEFAULT;
            rtd.BindFlags = D3D11_BIND_RENDER_TARGET;
            if (FAILED(m_Device->CreateTexture2D(&rtd, nullptr, &m_TonemapRtTex)) ||
                FAILED(m_Device->CreateRenderTargetView(m_TonemapRtTex.Get(), nullptr, &m_TonemapRtv)))
            {
                return false;
            }
            m_TonemapFmt = dstFmt;
            m_TonemapW = width;
            m_TonemapH = height;
        }

        if (!m_StagingTex || m_StagingFmt != dstFmt || m_Width != static_cast<int>(width) || m_Height != static_cast<
            int>(height))
        {
            m_StagingTex.Reset();
            D3D11_TEXTURE2D_DESC stDesc{};
            stDesc.Width = width;
            stDesc.Height = height;
            stDesc.MipLevels = 1;
            stDesc.ArraySize = 1;
            stDesc.Format = dstFmt;
            stDesc.SampleDesc.Count = 1;
            stDesc.Usage = D3D11_USAGE_STAGING;
            stDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
            if (FAILED(m_Device->CreateTexture2D(&stDesc, nullptr, &m_StagingTex)))
            {
                m_StagingFmt = DXGI_FORMAT_UNKNOWN;
                return false;
            }
            m_StagingFmt = dstFmt;
            m_Width = static_cast<int>(width);
            m_Height = static_cast<int>(height);
            m_DesktopRect.right = m_DesktopRect.left + m_Width;
            m_DesktopRect.bottom = m_DesktopRect.top + m_Height;
        }

        return true;
    }

    bool HostCapture::ConvertAcquiredTexture(ID3D11Texture2D* srcTex, const D3D11_TEXTURE2D_DESC& srcDesc,
                                             bool outputPqHdr, bool copyToStaging)
    {
        DXGI_FORMAT dstFmt = outputPqHdr ? DXGI_FORMAT_R10G10B10A2_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
        if (!EnsureHdrTonemapPipeline(srcDesc.Width, srcDesc.Height, srcDesc.Format, dstFmt))
        {
            return false;
        }

        RefreshOutputHdrState();

        m_Context->CopyResource(m_SrcCopyTex.Get(), srcTex);

        uint32_t mode = 0;
        if (srcDesc.Format == DXGI_FORMAT_R10G10B10A2_UNORM)
        {
            mode = (m_OutputColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 || m_OutputIsHdr) ? 1U : 2U;
        }

        D3D11_MAPPED_SUBRESOURCE cbMap{};
        if (SUCCEEDED(m_Context->Map(m_TonemapCb.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &cbMap)))
        {
            auto* cb = static_cast<CbTonemapData*>(cbMap.pData);
            cb->sdrScale = m_SdrWhiteScale;
            cb->srcMode = mode;
            cb->outPq = outputPqHdr ? 1U : 0U;
            cb->pad = 0.0f;
            m_Context->Unmap(m_TonemapCb.Get(), 0);
        }

        m_Context->OMSetBlendState(nullptr, nullptr, 0xFFFFFFFF);
        m_Context->OMSetDepthStencilState(nullptr, 0);
        m_Context->RSSetState(nullptr);

        ID3D11RenderTargetView* rtv = m_TonemapRtv.Get();
        m_Context->OMSetRenderTargets(1, &rtv, nullptr);

        D3D11_VIEWPORT vp{};
        vp.Width = static_cast<float>(srcDesc.Width);
        vp.Height = static_cast<float>(srcDesc.Height);
        vp.MinDepth = 0.0f;
        vp.MaxDepth = 1.0f;
        m_Context->RSSetViewports(1, &vp);

        m_Context->IASetInputLayout(nullptr);
        m_Context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        m_Context->VSSetShader(m_TonemapVs.Get(), nullptr, 0);
        m_Context->PSSetShader(m_TonemapPs.Get(), nullptr, 0);
        ID3D11Buffer* cbPtr = m_TonemapCb.Get();
        m_Context->PSSetConstantBuffers(0, 1, &cbPtr);
        ID3D11ShaderResourceView* srv = m_SrcCopySrv.Get();
        m_Context->PSSetShaderResources(0, 1, &srv);
        m_Context->Draw(4, 0);

        ID3D11ShaderResourceView* nullSrv = nullptr;
        ID3D11RenderTargetView* nullRtv = nullptr;
        m_Context->PSSetShaderResources(0, 1, &nullSrv);
        m_Context->OMSetRenderTargets(1, &nullRtv, nullptr);

        if (copyToStaging)
        {
            m_Context->CopyResource(m_StagingTex.Get(), m_TonemapRtTex.Get());
        }
        return true;
    }

    bool HostCapture::InitDuplication()
    {
        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        ReleaseD3DResources();
        // [FIXES-V5-LOCKSCREEN] Fresh attempt, fresh verdict: a previous
        // attempt's HRESULTs must not survive into this one.
        m_DuplicateOutput1Attempted.store(false, std::memory_order_relaxed);
        m_DuplicateOutput1Hr.store(0, std::memory_order_relaxed);
        m_DuplicateOutputAttempted.store(false, std::memory_order_relaxed);
        m_DuplicateOutputHr.store(0, std::memory_order_relaxed);

        ComPtr<IDXGIFactory1> factory;
        // [COMMIT-1] Level 1: every InitDuplication failure now logs why, so the
        // backoff retry loop stays diagnosable instead of failing silently.
        HRESULT factoryHr = CreateDXGIFactory1(IID_PPV_ARGS(&factory));
        if (FAILED(factoryHr))
        {
            OSM_LOG_WARN("CreateDXGIFactory1 failed (hr=0x%08X); DXGI duplication unavailable for this attempt",
                         factoryHr);
            return false;
        }

        int curIndex = 0;
        ComPtr<IDXGIAdapter1> targetAdapter;
        ComPtr<IDXGIOutput> targetOutput;
        DXGI_OUTPUT_DESC targetDesc{};

        for (UINT a = 0; !targetOutput; ++a)
        {
            ComPtr<IDXGIAdapter1> adapter;
            if (factory->EnumAdapters1(a, &adapter) == DXGI_ERROR_NOT_FOUND) break;

            for (UINT o = 0;; ++o)
            {
                ComPtr<IDXGIOutput> output;
                if (adapter->EnumOutputs(o, &output) == DXGI_ERROR_NOT_FOUND) break;

                DXGI_OUTPUT_DESC desc{};
                if (FAILED(output->GetDesc(&desc)) || !desc.AttachedToDesktop) continue;

                if (curIndex == m_DisplayIndex || (m_DisplayIndex < 0 && desc.DesktopCoordinates.left == 0 && desc.
                    DesktopCoordinates.top == 0))
                {
                    targetAdapter = adapter;
                    targetOutput = output;
                    targetDesc = desc;
                    break;
                }
                curIndex++;
            }
        }

        if (!targetOutput)
        {
            OSM_LOG_WARN("no DXGI output found for display %d; DXGI duplication unavailable for this attempt",
                         m_DisplayIndex);
            return false;
        }

        // [FIXES-V3] Remember which adapter/output this enumeration selected, so the
        // backend-switch / retry log lines can name the capture adapter. (The Intel
        // UHD name that shows up in the encoder log is the encode card, not the
        // adapter this output belongs to -- the two must not be confused when
        // diagnosing why duplication fails.) Stashed here, before any failure return
        // below, so even the D3D / DuplicateOutput failure lines can name it; the
        // values read "unknown" until this point is reached.
        {
            g_DxgiRecovery.hasAdapterLuid = false;
            g_DxgiRecovery.displayDeviceName[0] = '\0';
            DXGI_ADAPTER_DESC adapterDesc{};
            if (targetAdapter && SUCCEEDED(targetAdapter->GetDesc(&adapterDesc)))
            {
                g_DxgiRecovery.hasAdapterLuid = true;
                g_DxgiRecovery.adapterLuidLow = adapterDesc.AdapterLuid.LowPart;
                g_DxgiRecovery.adapterLuidHigh = adapterDesc.AdapterLuid.HighPart;
            }
            // Narrow the GDI device name (e.g. \\.\DISPLAY1); WideCharToMultiByte is
            // already used for this elsewhere in the file (EnumerateDisplays).
            WideCharToMultiByte(CP_UTF8, 0, targetDesc.DeviceName, -1, g_DxgiRecovery.displayDeviceName,
                                static_cast<int>(sizeof(g_DxgiRecovery.displayDeviceName)), nullptr, nullptr);
            DEVMODEW dm{};
            dm.dmSize = sizeof(dm);
            if (EnumDisplaySettingsW(targetDesc.DeviceName, ENUM_CURRENT_SETTINGS, &dm) &&
                dm.dmDisplayFrequency > 0)
            {
                g_DxgiRecovery.lastRefreshHz = static_cast<int>(dm.dmDisplayFrequency);
            }
            else
            {
                g_DxgiRecovery.lastRefreshHz = 0;
            }
        }

        D3D_FEATURE_LEVEL fl;
        UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
        HRESULT hr = D3D11CreateDevice(
            targetAdapter.Get(),
            D3D_DRIVER_TYPE_UNKNOWN,
            nullptr,
            flags,
            nullptr,
            0,
            D3D11_SDK_VERSION,
            &m_Device,
            &fl,
            &m_Context);
        if (FAILED(hr))
        {
            char adapterText[96];
            DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
            OSM_LOG_WARN("D3D11CreateDevice failed (hr=0x%08X); DXGI duplication unavailable for this attempt (%s, mode=%dx%d)",
                         hr, adapterText,
                         targetDesc.DesktopCoordinates.right - targetDesc.DesktopCoordinates.left,
                         targetDesc.DesktopCoordinates.bottom - targetDesc.DesktopCoordinates.top);
            return false;
        }

        m_DeviceName = targetDesc.DeviceName;
        m_OutputColorSpace = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
        ComPtr<IDXGIOutput6> output6;
        if (SUCCEEDED(targetOutput.As(&output6)) && output6)
        {
            DXGI_OUTPUT_DESC1 desc1{};
            if (SUCCEEDED(output6->GetDesc1(&desc1)))
            {
                m_OutputColorSpace = desc1.ColorSpace;
            }
        }
        QueryOutputHdrStateAndWhite(m_DeviceName.c_str(), m_OutputColorSpace, m_OutputIsHdr, m_SdrWhiteScale);
        m_LastWhiteQueryMs = NowMillis();

        const DXGI_FORMAT kHdrCaptureFormats[] = {
            DXGI_FORMAT_R16G16B16A16_FLOAT,
            DXGI_FORMAT_R10G10B10A2_UNORM,
            DXGI_FORMAT_B8G8R8A8_UNORM
        };
        const DXGI_FORMAT kSdrCaptureFormats[] = {
            DXGI_FORMAT_B8G8R8A8_UNORM
        };
        ComPtr<IDXGIOutput5> output5;
        if (SUCCEEDED(targetOutput.As(&output5)) && output5)
        {
            if (m_OutputIsHdr)
            {
                hr = output5->DuplicateOutput1(m_Device.Get(), 0, ARRAYSIZE(kHdrCaptureFormats), kHdrCaptureFormats,
                                               &m_Duplication);
            }
            else
            {
                hr = output5->DuplicateOutput1(m_Device.Get(), 0, ARRAYSIZE(kSdrCaptureFormats), kSdrCaptureFormats,
                                               &m_Duplication);
            }
            // [FIXES-V5-LOCKSCREEN] Record this interface's verdict, success or
            // failure, for IsDesktopAccessDenied().
            m_DuplicateOutput1Attempted.store(true, std::memory_order_relaxed);
            m_DuplicateOutput1Hr.store(static_cast<int32_t>(hr), std::memory_order_relaxed);
            // [COMMIT-1] Level 1: DuplicateOutput1 failed (hr). This alone does NOT
            // mean "already on GDI" -- the legacy DXGI DuplicateOutput below is tried
            // next, and the confirmed switch to GDI is logged separately (level 2)
            // by the caller, only when it actually commits to the GDI fallback.
            if (FAILED(hr))
            {
                char adapterText[96];
                DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
                char modeText[64];
                DxgiModeText(modeText, sizeof(modeText),
                             targetDesc.DesktopCoordinates.right - targetDesc.DesktopCoordinates.left,
                             targetDesc.DesktopCoordinates.bottom - targetDesc.DesktopCoordinates.top,
                             static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
                OSM_LOG_WARN("DuplicateOutput1 failed (hr=0x%08X); trying legacy DXGI DuplicateOutput (%s, %s)",
                             hr, adapterText, modeText);
            }
        }
        else
        {
            // IDXGIOutput5 is unavailable (old OS/driver): DuplicateOutput1 was
            // never attempted, so do not log it as failed; go straight to legacy.
            hr = E_NOINTERFACE;
        }
        if (FAILED(hr))
        {
            ComPtr<IDXGIOutput1> output1;
            HRESULT output1Hr = targetOutput.As(&output1);
            if (FAILED(output1Hr))
            {
                OSM_LOG_WARN("IDXGIOutput1 unavailable (hr=0x%08X); cannot fall back to legacy DuplicateOutput",
                             output1Hr);
                ReleaseD3DResources();
                return false;
            }
            hr = output1->DuplicateOutput(m_Device.Get(), &m_Duplication);
            // [FIXES-V5-LOCKSCREEN] Record this interface's verdict, success or
            // failure, for IsDesktopAccessDenied().
            m_DuplicateOutputAttempted.store(true, std::memory_order_relaxed);
            m_DuplicateOutputHr.store(static_cast<int32_t>(hr), std::memory_order_relaxed);
            if (FAILED(hr))
            {
                char adapterText[96];
                DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
                char modeText[64];
                DxgiModeText(modeText, sizeof(modeText),
                             targetDesc.DesktopCoordinates.right - targetDesc.DesktopCoordinates.left,
                             targetDesc.DesktopCoordinates.bottom - targetDesc.DesktopCoordinates.top,
                             static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
                OSM_LOG_WARN("legacy DXGI DuplicateOutput failed (hr=0x%08X); DXGI duplication unavailable for this attempt (%s, %s)",
                             hr, adapterText, modeText);
            }
        }
        // [FIXES-V5-LOCKSCREEN] Both duplication entry points refused access:
        // Windows reports exactly this when the session is locked (or the
        // secure desktop is showing). Log it once, explicitly, so the host
        // log names the lock instead of leaving two bare HRESULT lines for
        // the reader to correlate. Capture keeps falling back to GDI below
        // (the caller's backoff/retry behaviour is unchanged); the verdict
        // itself is only consumed by IsDesktopAccessDenied().
        if (m_DuplicateOutput1Attempted.load(std::memory_order_relaxed) &&
            m_DuplicateOutput1Hr.load(std::memory_order_relaxed) == static_cast<int32_t>(E_ACCESSDENIED) &&
            m_DuplicateOutputAttempted.load(std::memory_order_relaxed) &&
            m_DuplicateOutputHr.load(std::memory_order_relaxed) == static_cast<int32_t>(E_ACCESSDENIED))
        {
            OSM_LOG_WARN("DXGI duplication denied on both interfaces (DuplicateOutput1 hr=0x80070005, legacy DuplicateOutput hr=0x80070005); desktop access denied, likely locked -- no DXGI frames until unlocked");
        }
        if (FAILED(hr))
        {
            ReleaseD3DResources();
            return false;
        }

        m_DesktopRect = targetDesc.DesktopCoordinates;
        m_Width = std::max<int>(1, m_DesktopRect.right - m_DesktopRect.left);
        m_Height = std::max<int>(1, m_DesktopRect.bottom - m_DesktopRect.top);

        D3D11_TEXTURE2D_DESC texDesc{};
        texDesc.Width = static_cast<UINT>(m_Width);
        texDesc.Height = static_cast<UINT>(m_Height);
        texDesc.MipLevels = 1;
        texDesc.ArraySize = 1;
        texDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        texDesc.SampleDesc.Count = 1;
        texDesc.Usage = D3D11_USAGE_STAGING;
        texDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;

        HRESULT stagingHr = m_Device->CreateTexture2D(&texDesc, nullptr, &m_StagingTex);
        if (FAILED(stagingHr))
        {
            OSM_LOG_WARN("DXGI staging texture creation failed (hr=0x%08X); DXGI duplication unavailable for this attempt",
                         stagingHr);
            ReleaseD3DResources();
            return false;
        }

        m_StagingFmt = DXGI_FORMAT_B8G8R8A8_UNORM;
        m_LastFrameIsHdr10Pq = false;
        m_HasLastFrame = false;
        m_LastDxgiFrameOrGdiProbeMs = 0;
        m_InitialHdrTimeouts = 0;
        // [FIXES-V3] The duplication interface is built, but that is NOT a successful
        // retry yet: the backoff deadline and step are deliberately left untouched
        // here. They are cleared only when a frame is actually acquired and read
        // back (end of CaptureNextFrame). The old code cleared both right here, so
        // a build whose first AcquireNextFrame kept failing restarted the 1s backoff
        // on every attempt and the capture loop rebuilt the interface again and again
        // instead of backing off. Only re-baseline the topology snapshot (a later
        // display/desktop switch must still be detectable), and mark this interface
        // as not yet proven by a frame.
        g_DxgiRecovery.awaitingFirstFrame = true;
        DxgiSnapshotTopology(GetSystemMetrics(SM_CMONITORS), m_DesktopRect, m_Width, m_Height, m_OnSecureDesktop);
        char adapterText[96];
        DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
        OSM_LOG_INFO("HostCapture DXGI duplication ready (%dx%d, cs=%d, hdr=%d, sdrWhite=%.2fx) %s",
                     m_Width, m_Height, static_cast<int>(m_OutputColorSpace), m_OutputIsHdr ? 1 : 0, m_SdrWhiteScale,
                     adapterText);
        return true;
    }

    bool HostCapture::IsDesktopAccessDenied() const
    {
        // Both interfaces must have been attempted in the latest
        // InitDuplication() run and both must have refused with
        // E_ACCESSDENIED. Any other combination -- one interface never
        // attempted, one succeeded, a different HRESULT (driver failure,
        // mode change, D3D device loss) -- is not a lock verdict.
        // The session-locked check is the third conjunct: it keeps a
        // non-locked denial from being reported as a locked host.
        // Residual gap, see MANIFEST: IsSessionLocked() also reports
        // true while a UAC consent prompt is showing (Winlogon
        // fallback), so that case still reads as "locked" here; the
        // user-visible text stays valid in the sense that the desktop
        // cannot be captured until the prompt is gone, but the word
        // "locked" is imprecise for it.
        if (!m_DuplicateOutput1Attempted.load(std::memory_order_relaxed) ||
            m_DuplicateOutput1Hr.load(std::memory_order_relaxed) != static_cast<int32_t>(E_ACCESSDENIED) ||
            !m_DuplicateOutputAttempted.load(std::memory_order_relaxed) ||
            m_DuplicateOutputHr.load(std::memory_order_relaxed) != static_cast<int32_t>(E_ACCESSDENIED))
        {
            return false;
        }
        return HostSystemAgent::IsSessionLocked();
    }

    bool HostCapture::PrepareNv12Conversion(int sourceWidth, int sourceHeight)
    {
        auto& nv12 = m_Nv12;
        if (nv12.sourceWidth == sourceWidth && nv12.sourceHeight == sourceHeight &&
            nv12.outputWidth == m_Nv12Width && nv12.outputHeight == m_Nv12Height)
        {
            return nv12.processor != nullptr;
        }

        if (m_LastFrameInGpu) m_HasLastFrame = false;
        nv12 = {};
        nv12.sourceWidth = sourceWidth;
        nv12.sourceHeight = sourceHeight;
        nv12.outputWidth = m_Nv12Width;
        nv12.outputHeight = m_Nv12Height;

        ComPtr<ID3D11VideoDevice> videoDevice;
        ComPtr<ID3D11VideoProcessorEnumerator> formats;
        ComPtr<ID3D11VideoProcessorEnumerator1> conversions;
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC content{};
        content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        content.InputFrameRate = {60, 1};
        content.OutputFrameRate = content.InputFrameRate;
        content.InputWidth = sourceWidth;
        content.InputHeight = sourceHeight;
        content.OutputWidth = nv12.outputWidth;
        content.OutputHeight = nv12.outputHeight;
        content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
        constexpr auto inputColor = DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709;
        constexpr auto outputColor = DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709;
        BOOL supportsConversion = FALSE;
        if (FAILED(m_Device.As(&videoDevice)) || FAILED(m_Context.As(&nv12.context)) ||
            FAILED(videoDevice->CreateVideoProcessorEnumerator(&content, &formats)) ||
            FAILED(formats.As(&conversions)) ||
            FAILED(conversions->CheckVideoProcessorFormatConversion(
                DXGI_FORMAT_B8G8R8A8_UNORM, inputColor, DXGI_FORMAT_NV12, outputColor, &supportsConversion)) ||
            !supportsConversion)
        {
            return false;
        }

        D3D11_TEXTURE2D_DESC desc{};
        desc.Width = sourceWidth;
        desc.Height = sourceHeight;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_DEFAULT;
        desc.BindFlags = D3D11_BIND_RENDER_TARGET;

        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC inView{};
        inView.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC outView{};
        outView.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;

        bool inputSupportsRtv = false;
        if (SUCCEEDED(m_Device->CreateTexture2D(&desc, nullptr, &nv12.input)) &&
            SUCCEEDED(m_Device->CreateRenderTargetView(nv12.input.Get(), nullptr, &nv12.inputRtv)) &&
            SUCCEEDED(
                videoDevice->CreateVideoProcessorInputView(nv12.input.Get(), formats.Get(), &inView, &nv12.inputView)))
        {
            inputSupportsRtv = true;
        }
        else
        {
            nv12.inputView.Reset();
            nv12.inputRtv.Reset();
            nv12.input.Reset();
            desc.BindFlags = 0;
            if (FAILED(m_Device->CreateTexture2D(&desc, nullptr, &nv12.input)) ||
                FAILED(
                    videoDevice->CreateVideoProcessorInputView(nv12.input.Get(), formats.Get(), &inView, &nv12.inputView
                    )))
            {
                return false;
            }
        }

        if (inputSupportsRtv)
        {
            D3D11_TEXTURE2D_DESC cleanDesc = desc;
            cleanDesc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
            if (SUCCEEDED(m_Device->CreateTexture2D(&cleanDesc, nullptr, &nv12.cleanInput)) &&
                SUCCEEDED(m_Device->CreateShaderResourceView(nv12.cleanInput.Get(), nullptr, &nv12.cleanInputSrv)) &&
                EnsureGpuCursorPipeline())
            {
                nv12.gpuCursorSupported = true;
            }
            else
            {
                nv12.cleanInputSrv.Reset();
                nv12.cleanInput.Reset();
                nv12.gpuCursorSupported = false;
            }
        }

        desc.Width = nv12.outputWidth;
        desc.Height = nv12.outputHeight;
        desc.Format = DXGI_FORMAT_NV12;
        desc.BindFlags = D3D11_BIND_RENDER_TARGET;
        if (FAILED(m_Device->CreateTexture2D(&desc, nullptr, &nv12.output))) return false;
        desc.Usage = D3D11_USAGE_STAGING;
        desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
        if (FAILED(m_Device->CreateTexture2D(&desc, nullptr, &nv12.readback))) return false;
        if (FAILED(m_Device->CreateTexture2D(&desc, nullptr, &nv12.readback2))) return false;
        nv12.readbackIndex = 0;
        nv12.readbackPending = false;

        if (FAILED(
                videoDevice->CreateVideoProcessorOutputView(nv12.output.Get(), formats.Get(), &outView, &nv12.outputView
                )) ||
            FAILED(videoDevice->CreateVideoProcessor(formats.Get(), 0, &nv12.processor)))
        {
            return false;
        }

        auto* processor = nv12.processor.Get();
        const RECT srcRect{0, 0, sourceWidth, sourceHeight};
        const RECT dstRect{0, 0, nv12.outputWidth, nv12.outputHeight};
        nv12.context->VideoProcessorSetStreamFrameFormat(processor, 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
        nv12.context->VideoProcessorSetStreamAutoProcessingMode(processor, 0, FALSE);
        nv12.context->VideoProcessorSetStreamSourceRect(processor, 0, TRUE, &srcRect);
        nv12.context->VideoProcessorSetStreamDestRect(processor, 0, TRUE, &dstRect);
        nv12.context->VideoProcessorSetOutputTargetRect(processor, TRUE, &dstRect);
        nv12.context->VideoProcessorSetStreamColorSpace1(processor, 0, inputColor);
        nv12.context->VideoProcessorSetOutputColorSpace1(processor, outputColor);
        OSM_LOG_INFO("HostCapture GPU NV12 conversion ready (%dx%d -> %dx%d, gpuCursor=%d)",
                     sourceWidth, sourceHeight, nv12.outputWidth, nv12.outputHeight,
                     nv12.gpuCursorSupported ? 1 : 0);
        return true;
    }

    bool HostCapture::EnsureGpuCursorTextures(int minWidth, int minHeight)
    {
        auto& nv12 = m_Nv12;
        if (!m_Device) return false;
        const int reqW = std::clamp(minWidth, kMinCursorBoxSize, kMaxCursorBoxSize);
        const int reqH = std::clamp(minHeight, kMinCursorBoxSize, kMaxCursorBoxSize);
        if (nv12.cursorBlackTex && nv12.cursorBlackSrv &&
            nv12.cursorWhiteTex && nv12.cursorWhiteSrv &&
            nv12.cursorTexWidth >= reqW && nv12.cursorTexHeight >= reqH)
        {
            return true;
        }

        int texW = kMinCursorBoxSize;
        while (texW < reqW && texW < kMaxCursorBoxSize) texW *= 2;
        int texH = kMinCursorBoxSize;
        while (texH < reqH && texH < kMaxCursorBoxSize) texH *= 2;
        texW = std::min(texW, kMaxCursorBoxSize);
        texH = std::min(texH, kMaxCursorBoxSize);

        nv12.cursorBlackSrv.Reset();
        nv12.cursorBlackTex.Reset();
        nv12.cursorWhiteSrv.Reset();
        nv12.cursorWhiteTex.Reset();
        nv12.cursorTexWidth = 0;
        nv12.cursorTexHeight = 0;
        nv12.uploadedDxgiShapeGen = 0;
        nv12.uploadedCursorHandle = nullptr;

        D3D11_TEXTURE2D_DESC ctd{};
        ctd.Width = static_cast<UINT>(texW);
        ctd.Height = static_cast<UINT>(texH);
        ctd.MipLevels = 1;
        ctd.ArraySize = 1;
        ctd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        ctd.SampleDesc.Count = 1;
        ctd.Usage = D3D11_USAGE_DEFAULT;
        ctd.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(m_Device->CreateTexture2D(&ctd, nullptr, &nv12.cursorBlackTex)) ||
            FAILED(m_Device->CreateShaderResourceView(nv12.cursorBlackTex.Get(), nullptr, &nv12.cursorBlackSrv)) ||
            FAILED(m_Device->CreateTexture2D(&ctd, nullptr, &nv12.cursorWhiteTex)) ||
            FAILED(m_Device->CreateShaderResourceView(nv12.cursorWhiteTex.Get(), nullptr, &nv12.cursorWhiteSrv)))
        {
            return false;
        }

        nv12.cursorTexWidth = texW;
        nv12.cursorTexHeight = texH;
        return true;
    }

    bool HostCapture::EnsureGpuCursorPipeline()
    {
        auto& nv12 = m_Nv12;
        if (!m_Device || !m_Context) return false;
        if (nv12.cursorVs && nv12.cursorPs && nv12.cursorCb &&
            EnsureGpuCursorTextures(kMinCursorBoxSize, kMinCursorBoxSize))
        {
            return true;
        }

        const auto& vsBytes = GetFullscreenQuadVsBytecode();
        const auto& psBytes = GetCursorCompositePsBytecode();
        if (vsBytes.empty() || psBytes.empty())
        {
            OSM_LOG_WARN("HostCapture GPU cursor shader compile failed");
            return false;
        }
        if (FAILED(m_Device->CreateVertexShader(vsBytes.data(), vsBytes.size(), nullptr, &nv12.cursorVs)) ||
            FAILED(m_Device->CreatePixelShader(psBytes.data(), psBytes.size(), nullptr, &nv12.cursorPs)))
        {
            return false;
        }

        D3D11_BUFFER_DESC cbd{};
        cbd.ByteWidth = sizeof(CbCursorData);
        cbd.Usage = D3D11_USAGE_DYNAMIC;
        cbd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
        cbd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
        if (FAILED(m_Device->CreateBuffer(&cbd, nullptr, &nv12.cursorCb))) return false;

        return EnsureGpuCursorTextures(kMinCursorBoxSize, kMinCursorBoxSize);
    }

    bool HostCapture::DrawGpuCursorOntoInput(bool freshFrame, bool& outChanged)
    {
        outChanged = false;
        auto& nv12 = m_Nv12;
        if (!nv12.gpuCursorSupported || !nv12.hasCleanInput || !nv12.inputRtv || !nv12.cleanInputSrv)
        {
            return false;
        }

        auto restoreOldBox = [&]()
        {
            if (!freshFrame && nv12.hasDrawnCursor &&
                nv12.lastBoxRight > nv12.lastBoxLeft && nv12.lastBoxBottom > nv12.lastBoxTop)
            {
                D3D11_BOX oldBox{};
                oldBox.left = static_cast<UINT>(nv12.lastBoxLeft);
                oldBox.top = static_cast<UINT>(nv12.lastBoxTop);
                oldBox.front = 0;
                oldBox.right = static_cast<UINT>(nv12.lastBoxRight);
                oldBox.bottom = static_cast<UINT>(nv12.lastBoxBottom);
                oldBox.back = 1;
                m_Context->CopySubresourceRegion(
                    nv12.input.Get(), 0, oldBox.left, oldBox.top, 0,
                    nv12.cleanInput.Get(), 0, &oldBox);
                nv12.hasDrawnCursor = false;
            }
        };

        bool shapeUpdated = false;
        int drawX = 0;
        int drawY = 0;
        int curW = 0;
        int curH = 0;
        bool cursorVisible = false;

        // Prefer native DXGI hardware pointer shape: delivers exact DWM .ani animation frames,
        // Windows Accessibility oversized pointers (up to 512x512), and avoids double-cursoring
        // when DWM already composites software cursors into the desktop surface.
        if (m_DxgiPointerSeen && (!m_DxgiPointerVisible || m_DxgiPointerHasShape))
        {
            cursorVisible = m_DxgiPointerVisible && m_DxgiPointerHasShape;
            if (cursorVisible)
            {
                drawX = m_DxgiPointerX;
                drawY = m_DxgiPointerY;
                curW = m_DxgiPointerW;
                curH = m_DxgiPointerH;
                if (!EnsureGpuCursorTextures(curW, curH)) return false;

                if (!nv12.uploadedFromDxgi || nv12.uploadedDxgiShapeGen != m_DxgiPointerShapeGen)
                {
                    D3D11_BOX dstBox{0, 0, 0, static_cast<UINT>(curW), static_cast<UINT>(curH), 1};
                    m_Context->UpdateSubresource(nv12.cursorBlackTex.Get(), 0, &dstBox,
                                                 m_DxgiPointerBlack.data(), static_cast<UINT>(curW) * 4, 0);
                    m_Context->UpdateSubresource(nv12.cursorWhiteTex.Get(), 0, &dstBox,
                                                 m_DxgiPointerWhite.data(), static_cast<UINT>(curW) * 4, 0);
                    nv12.uploadedFromDxgi = true;
                    nv12.uploadedDxgiShapeGen = m_DxgiPointerShapeGen;
                    nv12.activeCursorW = curW;
                    nv12.activeCursorH = curH;
                    shapeUpdated = true;
                }
            }
        }
        else
        {
            // Fallback before DXGI delivers its first mouse update (uses dynamic size + .ani stepping).
            CURSORINFO ci{};
            ci.cbSize = sizeof(ci);
            const bool gdiShowing = GetCursorInfo(&ci) && ((ci.flags & CURSOR_SHOWING) != 0) && (ci.hCursor != nullptr);
            if (gdiShowing)
            {
                const int cx = ci.ptScreenPos.x - m_DesktopRect.left;
                const int cy = ci.ptScreenPos.y - m_DesktopRect.top;
                if (cx >= -kMaxCursorBoxSize && cy >= -kMaxCursorBoxSize &&
                    cx < nv12.sourceWidth + kMaxCursorBoxSize && cy < nv12.sourceHeight + kMaxCursorBoxSize)
                {
                    const uint64_t nowMs = NowMillis();
                    const bool handleChanged = nv12.uploadedFromDxgi || (ci.hCursor != nv12.uploadedCursorHandle);
                    if (handleChanged)
                    {
                        int hotX = 0, hotY = 0, gw = 0, gh = 0;
                        if (!QueryGdiCursorMetrics(ci.hCursor, hotX, hotY, gw, gh))
                        {
                            if (!freshFrame && nv12.hasDrawnCursor)
                            {
                                restoreOldBox();
                                outChanged = true;
                            }
                            return true;
                        }
                        nv12.uploadedHotX = hotX;
                        nv12.uploadedHotY = hotY;
                        nv12.uploadedGdiW = gw;
                        nv12.uploadedGdiH = gh;
                    }

                    curW = std::clamp(nv12.uploadedGdiW, 32, kMaxCursorBoxSize);
                    curH = std::clamp(nv12.uploadedGdiH, 32, kMaxCursorBoxSize);
                    const UINT prevStep = m_GdiAniStep;
                    const UINT aniStep = ResolveGdiAniStep(ci.hCursor, curW, curH, nowMs);
                    const bool aniAdvanced = (!handleChanged && aniStep != prevStep);
                    const bool periodicCheck = (!handleChanged && !aniAdvanced && (nowMs - nv12.uploadedCursorMs) >=
                        120ULL);

                    if (handleChanged || aniAdvanced || periodicCheck)
                    {
                        if (!EnsureCursorScratch(std::max(curW, curH)) || !EnsureGpuCursorTextures(curW, curH))
                        {
                            return false;
                        }
                        const int stride = m_CursorScratchSize;
                        for (int y = 0; y < curH; ++y)
                        {
                            std::memset(m_CursorBlackBits + static_cast<size_t>(y) * stride, 0x00,
                                        static_cast<size_t>(curW) * 4);
                            std::memset(m_CursorWhiteBits + static_cast<size_t>(y) * stride, 0xFF,
                                        static_cast<size_t>(curW) * 4);
                        }
                        DrawIconEx(m_CursorBlackDc, 0, 0, ci.hCursor, 0, 0, aniStep, nullptr, DI_NORMAL);
                        DrawIconEx(m_CursorWhiteDc, 0, 0, ci.hCursor, 0, 0, aniStep, nullptr, DI_NORMAL);
                        GdiFlush();

                        const size_t tightCount = static_cast<size_t>(curW) * static_cast<size_t>(curH);
                        bool pixelsChanged = handleChanged || aniAdvanced ||
                            m_CursorPrevBlack.size() != tightCount || m_CursorPrevWhite.size() != tightCount;
                        if (!pixelsChanged)
                        {
                            for (int y = 0; y < curH; ++y)
                            {
                                if (std::memcmp(m_CursorPrevBlack.data() + static_cast<size_t>(y) * curW,
                                                m_CursorBlackBits + static_cast<size_t>(y) * stride,
                                                static_cast<size_t>(curW) * 4) != 0 ||
                                    std::memcmp(m_CursorPrevWhite.data() + static_cast<size_t>(y) * curW,
                                                m_CursorWhiteBits + static_cast<size_t>(y) * stride,
                                                static_cast<size_t>(curW) * 4) != 0)
                                {
                                    pixelsChanged = true;
                                    break;
                                }
                            }
                        }

                        nv12.uploadedFromDxgi = false;
                        nv12.uploadedCursorHandle = ci.hCursor;
                        nv12.uploadedCursorMs = nowMs;
                        nv12.activeCursorW = curW;
                        nv12.activeCursorH = curH;
                        if (pixelsChanged)
                        {
                            m_CursorPrevBlack.resize(tightCount);
                            m_CursorPrevWhite.resize(tightCount);
                            for (int y = 0; y < curH; ++y)
                            {
                                std::memcpy(m_CursorPrevBlack.data() + static_cast<size_t>(y) * curW,
                                            m_CursorBlackBits + static_cast<size_t>(y) * stride,
                                            static_cast<size_t>(curW) * 4);
                                std::memcpy(m_CursorPrevWhite.data() + static_cast<size_t>(y) * curW,
                                            m_CursorWhiteBits + static_cast<size_t>(y) * stride,
                                            static_cast<size_t>(curW) * 4);
                            }
                            D3D11_BOX dstBox{0, 0, 0, static_cast<UINT>(curW), static_cast<UINT>(curH), 1};
                            m_Context->UpdateSubresource(nv12.cursorBlackTex.Get(), 0, &dstBox,
                                                         m_CursorPrevBlack.data(), static_cast<UINT>(curW) * 4, 0);
                            m_Context->UpdateSubresource(nv12.cursorWhiteTex.Get(), 0, &dstBox,
                                                         m_CursorPrevWhite.data(), static_cast<UINT>(curW) * 4, 0);
                            shapeUpdated = true;
                        }
                    }

                    drawX = cx - nv12.uploadedHotX;
                    drawY = cy - nv12.uploadedHotY;
                    cursorVisible = true;
                }
            }
        }

        if (!cursorVisible)
        {
            if (!freshFrame && nv12.hasDrawnCursor)
            {
                restoreOldBox();
                outChanged = true;
            }
            return true;
        }

        const int x0 = std::clamp(drawX, 0, nv12.sourceWidth);
        const int y0 = std::clamp(drawY, 0, nv12.sourceHeight);
        const int x1 = std::clamp(drawX + curW, 0, nv12.sourceWidth);
        const int y1 = std::clamp(drawY + curH, 0, nv12.sourceHeight);
        const bool inBounds = (x1 > x0 && y1 > y0);

        if (!freshFrame)
        {
            if (!inBounds)
            {
                if (nv12.hasDrawnCursor)
                {
                    restoreOldBox();
                    outChanged = true;
                }
                return true;
            }
            if (nv12.hasDrawnCursor && !shapeUpdated &&
                drawX == nv12.lastCursorX && drawY == nv12.lastCursorY)
            {
                return true;
            }
        }

        restoreOldBox();
        if (!inBounds) return true;

        D3D11_MAPPED_SUBRESOURCE cbMap{};
        if (SUCCEEDED(m_Context->Map(nv12.cursorCb.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &cbMap)))
        {
            auto* cb = static_cast<CbCursorData*>(cbMap.pData);
            cb->originX = drawX;
            cb->originY = drawY;
            cb->pad0 = 0;
            cb->pad1 = 0;
            m_Context->Unmap(nv12.cursorCb.Get(), 0);
        }

        m_Context->OMSetBlendState(nullptr, nullptr, 0xFFFFFFFF);
        m_Context->OMSetDepthStencilState(nullptr, 0);
        m_Context->RSSetState(nullptr);

        ID3D11RenderTargetView* rtv = nv12.inputRtv.Get();
        m_Context->OMSetRenderTargets(1, &rtv, nullptr);

        D3D11_VIEWPORT vp{};
        vp.TopLeftX = static_cast<float>(x0);
        vp.TopLeftY = static_cast<float>(y0);
        vp.Width = static_cast<float>(x1 - x0);
        vp.Height = static_cast<float>(y1 - y0);
        vp.MinDepth = 0.0f;
        vp.MaxDepth = 1.0f;
        m_Context->RSSetViewports(1, &vp);

        m_Context->IASetInputLayout(nullptr);
        m_Context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        m_Context->VSSetShader(nv12.cursorVs.Get(), nullptr, 0);
        m_Context->PSSetShader(nv12.cursorPs.Get(), nullptr, 0);
        ID3D11Buffer* cbPtr = nv12.cursorCb.Get();
        m_Context->PSSetConstantBuffers(0, 1, &cbPtr);
        ID3D11ShaderResourceView* srvs[3] = {
            nv12.cleanInputSrv.Get(), nv12.cursorBlackSrv.Get(), nv12.cursorWhiteSrv.Get()
        };
        m_Context->PSSetShaderResources(0, 3, srvs);
        m_Context->Draw(4, 0);

        ID3D11ShaderResourceView* nullSrvs[3] = {nullptr, nullptr, nullptr};
        ID3D11RenderTargetView* nullRtv = nullptr;
        m_Context->PSSetShaderResources(0, 3, nullSrvs);
        m_Context->OMSetRenderTargets(1, &nullRtv, nullptr);

        nv12.hasDrawnCursor = true;
        nv12.lastCursorX = drawX;
        nv12.lastCursorY = drawY;
        nv12.lastBoxLeft = x0;
        nv12.lastBoxTop = y0;
        nv12.lastBoxRight = x1;
        nv12.lastBoxBottom = y1;
        outChanged = true;
        return true;
    }

    bool HostCapture::RefreshCachedNv12Cursor(bool keepOnGpu, bool captureCursor)
    {
        auto& nv12 = m_Nv12;
        if (!nv12.processor || !nv12.gpuCursorSupported || !nv12.hasCleanInput) return false;

        bool changed = false;
        if (captureCursor)
        {
            if (!DrawGpuCursorOntoInput(false, changed)) return false;
        }
        else if (nv12.hasDrawnCursor &&
            nv12.lastBoxRight > nv12.lastBoxLeft && nv12.lastBoxBottom > nv12.lastBoxTop)
        {
            D3D11_BOX oldBox{};
            oldBox.left = static_cast<UINT>(nv12.lastBoxLeft);
            oldBox.top = static_cast<UINT>(nv12.lastBoxTop);
            oldBox.front = 0;
            oldBox.right = static_cast<UINT>(nv12.lastBoxRight);
            oldBox.bottom = static_cast<UINT>(nv12.lastBoxBottom);
            oldBox.back = 1;
            m_Context->CopySubresourceRegion(
                nv12.input.Get(), 0, oldBox.left, oldBox.top, 0,
                nv12.cleanInput.Get(), 0, &oldBox);
            nv12.hasDrawnCursor = false;
            changed = true;
        }

        if (!changed) return true;

        D3D11_VIDEO_PROCESSOR_STREAM stream{};
        stream.Enable = TRUE;
        stream.pInputSurface = nv12.inputView.Get();
        if (FAILED(nv12.context->VideoProcessorBlt(nv12.processor.Get(), nv12.outputView.Get(), 0, 1, &stream)))
        {
            return false;
        }
        if (!keepOnGpu)
        {
            m_Context->CopyResource(nv12.readback.Get(), nv12.output.Get());
            if (!ReadStagingPixels(nv12.readback.Get(), nv12.outputWidth,
                                   static_cast<size_t>(nv12.outputHeight) * 3 / 2))
            {
                return false;
            }
            ++m_LastFrameRevision;
        }
        return true;
    }

    bool HostCapture::CaptureNv12(ID3D11Texture2D* source, bool keepOnGpu, bool captureCursor)
    {
        if (!PrepareNv12Conversion(m_Width, m_Height)) return false;
        auto& nv12 = m_Nv12;
        if (captureCursor && !nv12.gpuCursorSupported) return false;

        m_Context->CopyResource(nv12.input.Get(), source);
        if (captureCursor)
        {
            m_Context->CopyResource(nv12.cleanInput.Get(), source);
            nv12.hasCleanInput = true;
            nv12.hasDrawnCursor = false;
            bool cursorChanged = false;
            if (!DrawGpuCursorOntoInput(true, cursorChanged))
            {
                return false;
            }
        }
        else
        {
            nv12.hasCleanInput = false;
            nv12.hasDrawnCursor = false;
        }

        D3D11_VIDEO_PROCESSOR_STREAM stream{};
        stream.Enable = TRUE;
        stream.pInputSurface = nv12.inputView.Get();
        const HRESULT hr = nv12.context->VideoProcessorBlt(nv12.processor.Get(), nv12.outputView.Get(), 0, 1, &stream);
        if (SUCCEEDED(hr))
        {
            if (keepOnGpu) return true;
            const size_t rows = static_cast<size_t>(nv12.outputHeight) * 3 / 2;
            if (nv12.readback2)
            {
                // [PATCH] 双缓冲读回。VideoProcessorBlt 之后立刻 Map 当前这块，会同步等
                // GPU 把 blit 写完（实测 3~4ms，偶发 30ms 级尖峰）。改成两块 staging
                // 轮转：这一帧的结果写进 writeTex，同时读上一帧已经写完的 readTex，
                // Map 永远不会等待。代价是画面延迟一帧，远控场景可以接受。
                ID3D11Texture2D* writeTex =
                    (nv12.readbackIndex == 0) ? nv12.readback.Get() : nv12.readback2.Get();
                ID3D11Texture2D* readTex =
                    (nv12.readbackIndex == 0) ? nv12.readback2.Get() : nv12.readback.Get();
                bool ok = true;
                if (!nv12.readbackPending)
                {
                    // 第一帧没有可读的旧数据，阻塞读一次把流水线建立起来
                    m_Context->CopyResource(writeTex, nv12.output.Get());
                    ok = ReadStagingPixels(writeTex, nv12.outputWidth, rows);
                    nv12.readbackPending = true;
                }
                else
                {
                    ok = ReadStagingPixels(readTex, nv12.outputWidth, rows);
                    if (ok) m_Context->CopyResource(writeTex, nv12.output.Get());
                }
                nv12.readbackIndex ^= 1;
                if (ok) return true;
            }
            else
            {
                m_Context->CopyResource(nv12.readback.Get(), nv12.output.Get());
                if (ReadStagingPixels(nv12.readback.Get(), nv12.outputWidth,
                                      static_cast<size_t>(nv12.outputHeight) * 3 / 2))
                {
                    return true;
                }
            }
        }
        OSM_LOG_WARN("HostCapture GPU NV12 readback failed; using BGRA capture");
        if (m_LastFrameInGpu) m_HasLastFrame = false;
        nv12.processor.Reset();
        return false;
    }

    bool HostCapture::ReadStagingPixels(ID3D11Texture2D* texture, size_t rowBytes, size_t rows)
    {
        D3D11_MAPPED_SUBRESOURCE mapped{};
        if (FAILED(m_Context->Map(texture, 0, D3D11_MAP_READ, 0, &mapped))) return false;
        const auto* source = static_cast<const uint8_t*>(mapped.pData);
        m_LastFramePixels.resize(rowBytes * rows);
        if (mapped.RowPitch == rowBytes)
        {
            std::memcpy(m_LastFramePixels.data(), source, m_LastFramePixels.size());
        }
        else
        {
            for (size_t y = 0; y < rows; ++y)
            {
                std::memcpy(m_LastFramePixels.data() + y * rowBytes, source + y * mapped.RowPitch, rowBytes);
            }
        }
        m_Context->Unmap(texture, 0);
        return true;
    }

    bool HostCapture::CaptureNextFrame(CapturedFrame& outFrame, int initialWaitMs, bool preferPqHdr,
                                       const std::atomic<bool>* privacyScreenActive)
    {
        // [PATCH] 诊断：每 2 秒汇总一次 duplication 的真实行为
        {
            const uint64_t diagNow = NowMillis();
            if (m_DiagLastLogMs == 0) m_DiagLastLogMs = diagNow;
            if (diagNow - m_DiagLastLogMs >= 2000)
            {
                const double secs = static_cast<double>(diagNow - m_DiagLastLogMs) / 1000.0;
                // [FIXES-V3] Attribute the 2s summary to the capture adapter / display
                // mode, so a "backend=GDI, ~14fps" stretch can be tied to an adapter
                // instead of guessed from the encoder card.
                char diagAdapterText[96];
                DxgiAdapterIdentityText(diagAdapterText, sizeof(diagAdapterText));
                char diagModeText[64];
                DxgiModeText(diagModeText, sizeof(diagModeText), m_Width, m_Height,
                             static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
                OSM_LOG_INFO("[diag] capture calls=%.1f/s timeout=%.1f/s pointerOnly=%.1f/s newFrames=%.1f/s waitMs=%d dupl=%d held=%d backend=%s %s %s",
                             m_DiagCalls / secs, m_DiagTimeouts / secs, m_DiagPointerOnly / secs,
                             m_DiagNewFrames / secs, m_DiagLastWaitMs, m_Duplication ? 1 : 0,
                             m_DuplicationFrameHeld ? 1 : 0, DxgiBackendName(g_DxgiRecovery.backend),
                             diagAdapterText, diagModeText);
                // [FIXES-V5] Same 2 s window, one extra line (see FpsTimingFlushLog).
                FpsTimingFlushLog();
                m_DiagCalls = 0;
                m_DiagTimeouts = 0;
                m_DiagPointerOnly = 0;
                m_DiagNewFrames = 0;
                m_DiagLastLogMs = diagNow;
            }
            ++m_DiagCalls;
        }
        const bool captureCursor = m_CaptureCursor.load(std::memory_order_relaxed);
        const auto privacyActive = [&] { return privacyScreenActive && privacyScreenActive->load(); };
        const auto captureGdi = [&](bool refreshBounds)
        {
            // Only the duplication path is used while the excluded overlay is visible.
            if (privacyActive()) return false;
            if (refreshBounds) RefreshMonitorBoundsForGdi();
            return CaptureViaGdi(outFrame, captureCursor) && !privacyActive();
        };
        outFrame.captureTimeUs = NowMicros();
        outFrame.isHdr10Pq = false;
        outFrame.isNv12 = false;
        outFrame.nv12Texture.Reset();
        if (CaptureSecureDesktop(outFrame, captureCursor))
        {
            // [COMMIT-1] Track the actual backend: this frame comes from the secure
            // desktop, not from DXGI or GDI. Logged once per transition.
            DxgiNoteBackend(DxgiRecoveryState::Backend::SecureDesktop, "secure desktop active");
            return true;
        }
        if (preferPqHdr || m_OutputIsHdr)
        {
            RefreshOutputHdrState();
        }

        const uint64_t nowMs = NowMillis();
        if (m_GdiFallbackUntilMs != 0 && nowMs < m_GdiFallbackUntilMs)
        {
            // [COMMIT-1] Confirmed GDI fallback: keep serving GDI frames at full
            // quality/pace (requirement 4 -- nothing is downgraded here), but watch
            // for a display/desktop switch and retry DXGI immediately on one instead
            // of waiting out the backoff. The checks are cheap: monitor count plus
            // the desktop rect already refreshed once per GDI frame below, plus the
            // secure-desktop flag CaptureSecureDesktop already maintains. No per-frame
            // DXGI enumeration and no per-frame OpenInputDesktop.
            // (Privacy screen active: same as before -- no frame, and no refresh.)
            if (privacyActive()) return false;
            RefreshMonitorBoundsForGdi();
            const int curMonitorCount = GetSystemMetrics(SM_CMONITORS);
            if (DxgiTopologyChanged(curMonitorCount, m_DesktopRect, m_Width, m_Height, m_OnSecureDesktop))
            {
                // Consume the switch so it triggers exactly one immediate attempt;
                // a flapping monitor cannot cause a rebuild every frame.
                DxgiSnapshotTopology(curMonitorCount, m_DesktopRect, m_Width, m_Height, m_OnSecureDesktop);
                // [FIXES-V3] Log what switched, against the last known capture adapter
                // and display mode, so the immediate retry is attributable.
                char switchAdapterText[96];
                DxgiAdapterIdentityText(switchAdapterText, sizeof(switchAdapterText));
                char switchModeText[64];
                DxgiModeText(switchModeText, sizeof(switchModeText), m_Width, m_Height,
                             static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
                OSM_LOG_INFO("display/desktop switch detected during GDI fallback (monitors=%d, secureDesktop=%d, %s, %s); retrying DXGI duplication now",
                             curMonitorCount, m_OnSecureDesktop ? 1 : 0, switchAdapterText, switchModeText);
                m_LastDuplRetryMs = nowMs;
                if (InitDuplication())
                {
                    // [FIXES-V3] The interface is built, but the backoff is NOT cleared
                    // yet (see InitDuplication): only a frame actually acquired and read
                    // back below counts as a successful retry. Fall through to the
                    // acquire path, which is the first-frame probe for this rebuild.
                }
                else
                {
                    // Still unavailable: advance the backoff and stay on GDI.
                    ++g_DxgiRecovery.backoffStep;
                    const uint64_t failNowMs = NowMillis();
                    m_GdiFallbackUntilMs = failNowMs + DxgiBackoffDelayMs(g_DxgiRecovery.backoffStep);
                    return captureGdi(false);
                }
            }
            else
            {
                return captureGdi(false);
            }
        }

        if (!m_Duplication)
        {
            // [COMMIT-1] Reaching here means no backoff deadline is armed (or it
            // expired): a retry is due. The old 250 ms gate is gone -- attempts are
            // spaced by m_GdiFallbackUntilMs, which every failed rebuild re-arms
            // with exponential backoff (1s, 2s, 4s, ... capped at 30s). A failed
            // rebuild keeps GDI serving frames; it never blocks capture.
            m_LastDuplRetryMs = nowMs;
            if (!InitDuplication())
            {
                ++g_DxgiRecovery.backoffStep;
                const uint64_t failNowMs = NowMillis();
                m_GdiFallbackUntilMs = failNowMs + DxgiBackoffDelayMs(g_DxgiRecovery.backoffStep);
                // Already on GDI, so no level-2 transition to log; the failed
                // attempt itself was logged as level 1 inside InitDuplication.
                DxgiNoteBackend(DxgiRecoveryState::Backend::Gdi, "DXGI rebuild failed");
                return captureGdi(true);
            }
            // [FIXES-V3] InitDuplication() no longer clears the backoff deadline or
            // resets the step: the fall-through acquire below is the first-frame probe,
            // and only a frame actually acquired and read back clears the backoff (end
            // of this function). A build that yields no frame leaves the deadline and
            // step exactly as they were.
        }

        const bool wantPq = preferPqHdr && m_OutputIsHdr;
        // Enable zero-copy GPU NV12 conversion whenever client wants SDR — including when
        // the host monitor is HDR (GPU tonemap -> m_TonemapRtTex BGRA -> GPU NV12 -> NVENC).
        const bool wantNv12 = !wantPq &&
            m_Nv12Width > 0 && m_Nv12Height > 0 && (m_Nv12Width % 2 == 0) && (m_Nv12Height % 2 == 0);
        const bool wantGpuFrame = wantNv12 && m_EncoderDevice && m_EncoderDevice == m_Device.Get();
        const bool hasUsableCache = m_HasLastFrame && m_LastFrameIsHdr10Pq == wantPq &&
            (!m_LastFrameInGpu || wantGpuFrame) &&
            (!m_LastFrameIsNv12 || (wantNv12 && m_LastFrameWidth == m_Nv12Width && m_LastFrameHeight == m_Nv12Height &&
                (!captureCursor || m_Nv12.hasCleanInput)));
        auto copyCachedFrame = [&](bool updated)
        {
            if (m_LastFrameIsNv12 && !updated)
            {
                RefreshCachedNv12Cursor(m_LastFrameInGpu, captureCursor);
            }
            const uint64_t revision = (captureCursor && !m_LastFrameIsNv12) ? 0 : m_LastFrameRevision;
            if (m_LastFrameInGpu)
            {
                outFrame.nv12Texture = m_Nv12.output;
            }
            else if (revision == 0 || revision != outFrame.pixelRevision)
            {
                outFrame.pixels = m_LastFramePixels;
            }
            outFrame.width = m_LastFrameWidth;
            outFrame.height = m_LastFrameHeight;
            outFrame.stride = m_LastFrameIsNv12 ? m_LastFrameWidth : m_LastFrameWidth * 4;
            outFrame.pixelRevision = revision;
            outFrame.updated = updated;
            outFrame.isHdr10Pq = m_LastFrameIsHdr10Pq;
            outFrame.isNv12 = m_LastFrameIsNv12;
            if (captureCursor && !m_LastFrameIsNv12) OverlayCursor(outFrame);
            return true;
        };

        // The host loop already paces frame sampling. Reuse the cached desktop if no update is ready.
        const int minWaitMs = !m_HasLastFrame && m_OutputIsHdr ? 40 : 0;
        // [PATCH] 有缓存帧时也必须给 DXGI 一个非零等待窗口。
        // 原来这里是 `hasUsableCache ? 0 : ...`，即第一帧之后永远 AcquireNextFrame(0) 纯轮询。
        // 零超时与 DWM 的 Present 相位稍一错开就返回 WAIT_TIMEOUT，上层只会拿到缓存帧
        //（updated=false），于是 fresh fps 只有目标帧率的 1/3~1/6，画面卡成 PPT。
        // 用调用方算好的 initialWaitMs（≈一个帧间隔）等待，有 Present 时立即返回，不拖慢
        // 有帧的循环；只在桌面真的静止时才等满，而此时本来也没有新帧可发。
        int waitMs = std::max(initialWaitMs, minWaitMs);
        // [PATCH] 自适应放大等待窗口。initialWaitMs 是"一个目标帧间隔"，当目标帧率高于
        // 桌面实际的 Present 频率时（例如 240fps 目标 → 4~5ms），这个窗口短于 DWM 的
        // Present 间隔，AcquireNextFrame 会持续空转超时。连续超时就把窗口翻倍，
        // 拿到帧后立刻回落，静止时才会停在放大值（而此时本来也没有新帧可发）。
        if (m_TimeoutsSinceFrame > 0)
        {
            const int steps = std::min<int>(static_cast<int>(m_TimeoutsSinceFrame), 3);
            waitMs = std::min(33, std::max(waitMs, 4) << steps);
        }
        const UINT effectiveTimeout = static_cast<UINT>(waitMs);
        m_DiagLastWaitMs = waitMs;

        DXGI_OUTDUPL_FRAME_INFO frameInfo{};
        ComPtr<IDXGIResource> desktopRes;
        // Let DXGI coalesce desktop updates while encoding and pacing the last frame.
        if (m_DuplicationFrameHeld)
        {
            m_Duplication->ReleaseFrame();
            m_DuplicationFrameHeld = false;
        }
        // [FIXES-V5] Segment 1: stamp the call so the measured AcquireNextFrame
        // wait is recorded below. waitMs above is only the timeout budget.
        const uint64_t acquireStartUs = NowMicros();
        HRESULT hr = m_Duplication->AcquireNextFrame(effectiveTimeout, &frameInfo, &desktopRes);
        const uint64_t acquireEndUs = NowMicros();

        if (hr == DXGI_ERROR_WAIT_TIMEOUT)
        {
            ++m_TimeoutsSinceFrame;
            ++m_DiagTimeouts;
            if (hasUsableCache)
            {
                // When DXGI Desktop Duplication is healthy and simply waiting because desktop
                // pixels haven't changed, never inject GDI BitBlt CPU frames into a GPU NV12
                // pipeline (which caused periodic chroma/filter shifts and 20-40ms hitches).
                if (!wantPq && !m_LastFrameIsNv12 && nowMs - m_LastDxgiFrameOrGdiProbeMs >= 4000)
                {
                    m_LastDxgiFrameOrGdiProbeMs = nowMs;
                    if (captureGdi(false))
                    {
                        if (!captureCursor &&
                            outFrame.width == m_LastFrameWidth && outFrame.height == m_LastFrameHeight)
                        {
                            m_LastFramePixels = outFrame.pixels;
                            outFrame.pixelRevision = ++m_LastFrameRevision;
                        }
                        return true;
                    }
                }
                return copyCachedFrame(false);
            }
            if (m_HasLastFrame && !m_LastFrameIsNv12)
            {
                return false;
            }
            if (m_OutputIsHdr && ++m_InitialHdrTimeouts < 4)
            {
                return false;
            }
            return captureGdi(true);
        }

        if (FAILED(hr))
        {
            m_ConsecutiveDuplFailures++;
            // [FIXES-V3] A first-frame failure is a different fact from an interface-
            // build failure: the duplication interface was built (its build outcome is
            // logged as level 1 inside InitDuplication), but AcquireNextFrame never
            // delivered a frame from it. Log it as such -- interface up, first-frame
            // hr, backoff continues -- instead of letting it read as another failed
            // interface build. `awaitingFirstFrame` is set when a (re)build succeeds
            // and cleared only when a frame is actually acquired and read back.
            if (g_DxgiRecovery.awaitingFirstFrame)
            {
                OSM_LOG_WARN("AcquireNextFrame failed on first frame after DXGI duplication built (hr=0x%08X, count=%u); interface up, no frame yet, backoff continues",
                             hr, m_ConsecutiveDuplFailures);
            }
            else
            {
                // [COMMIT-1] Level 1: the AcquireNextFrame failure itself. The confirmed
                // switch to GDI (level 2) is logged separately below, only when we
                // actually commit to the GDI fallback.
                OSM_LOG_WARN("AcquireNextFrame failed (hr=0x%08X, count=%u); reinitializing duplication",
                             hr, m_ConsecutiveDuplFailures);
            }
            m_LastDuplRetryMs = NowMillis();
            if (m_ConsecutiveDuplFailures >= 3)
            {
                // [FIXES-V3] No frame was ever acquired and read back from this
                // interface, so this is NOT a successful retry: advance the backoff
                // instead of restarting it at 1s. (The old `backoffStep = 0` here is
                // what let a build that never yields a frame retry every second
                // forever.) The step is reset to 0 only when a frame actually comes
                // through (end of this function).
                ++g_DxgiRecovery.backoffStep;
                const uint64_t failNowMs = NowMillis();
                const uint64_t retryDelayMs = DxgiBackoffDelayMs(g_DxgiRecovery.backoffStep);
                char adapterText[96];
                DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
                char modeText[64];
                DxgiModeText(modeText, sizeof(modeText), m_Width, m_Height,
                             static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
                char reason[384];
                snprintf(reason, sizeof(reason),
                         "AcquireNextFrame failed %u times (last hr=0x%08X); confirmed GDI fallback, "
                         "next DXGI retry in %llu ms, sooner on display/desktop switch (%s, %s)",
                         m_ConsecutiveDuplFailures, hr, retryDelayMs, adapterText, modeText);
                DxgiNoteBackend(DxgiRecoveryState::Backend::Gdi, reason);
                ReleaseD3DResources();
                m_LastDuplRetryMs = failNowMs;
                m_GdiFallbackUntilMs = failNowMs + retryDelayMs;
                RefreshMonitorBoundsForGdi();
                DxgiSnapshotTopology(GetSystemMetrics(SM_CMONITORS), m_DesktopRect, m_Width, m_Height,
                                     m_OnSecureDesktop);
                m_ConsecutiveDuplFailures = 0;
                return captureGdi(true);
            }
            const bool rebuilt = InitDuplication();
            if (!rebuilt)
            {
                // [COMMIT-1] The immediate rebuild failed too: commit to GDI now
                // (level 2) instead of retrying on every frame. The rebuild failure
                // itself was logged as level 1 inside InitDuplication.
                // [FIXES-V3] Advance the backoff instead of restarting it at 1s: the
                // interface never produced a frame, so this rebuild does not count as
                // a successful retry (same rule as the count>=3 path above).
                ++g_DxgiRecovery.backoffStep;
                const uint64_t failNowMs = NowMillis();
                const uint64_t retryDelayMs = DxgiBackoffDelayMs(g_DxgiRecovery.backoffStep);
                char adapterText[96];
                DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
                char modeText[64];
                DxgiModeText(modeText, sizeof(modeText), m_Width, m_Height,
                             static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
                char reason[384];
                snprintf(reason, sizeof(reason),
                         "DXGI rebuild failed after AcquireNextFrame failure (hr=0x%08X); confirmed GDI fallback, "
                         "next DXGI retry in %llu ms, sooner on display/desktop switch (%s, %s)",
                         hr, retryDelayMs, adapterText, modeText);
                DxgiNoteBackend(DxgiRecoveryState::Backend::Gdi, reason);
                m_LastDuplRetryMs = failNowMs;
                m_GdiFallbackUntilMs = failNowMs + retryDelayMs;
                RefreshMonitorBoundsForGdi();
                DxgiSnapshotTopology(GetSystemMetrics(SM_CMONITORS), m_DesktopRect, m_Width, m_Height,
                                     m_OnSecureDesktop);
                return captureGdi(true);
            }
            if (!m_HasLastFrame)
            {
                return captureGdi(true);
            }
            return false;
        }

        // [FIXES-V5] Segments 1+2, recorded only for a genuinely new desktop
        // frame (LastPresentTime != 0). Pointer-only updates carry no new
        // picture, so they neither start nor end an interval; timeouts and
        // failures return before this point and are counted by the existing
        // timeout=/s counter instead. A new frame whose readback later fails
        // still counts here (it WAS acquired); only its convert sample is
        // missing, by design.
        if (frameInfo.LastPresentTime.QuadPart != 0)
        {
            FpsTimingRecord(g_FpsTiming.acquireUs, g_FpsTiming.acquireSumUs, acquireEndUs - acquireStartUs);
            if (g_FpsTiming.hasPrevNewFrame)
            {
                FpsTimingRecord(g_FpsTiming.intervalUs, g_FpsTiming.intervalSumUs,
                                acquireEndUs - g_FpsTiming.prevNewFrameAcquireEndUs);
            }
            g_FpsTiming.prevNewFrameAcquireEndUs = acquireEndUs;
            g_FpsTiming.hasPrevNewFrame = true;
        }

        m_DuplicationFrameHeld = true;
        m_LastDxgiFrameOrGdiProbeMs = NowMillis();
        m_InitialHdrTimeouts = 0;
        m_TimeoutsSinceFrame = 0;

        // Capture native DWM pointer updates (handles .ani frames & Accessibility oversized pointers)
        // while the DXGI duplication frame is held, even for pointer-only updates.
        UpdateDxgiPointer(frameInfo);

        // A pointer-only update can reuse the desktop unless a previous readback failed.
        if (frameInfo.LastPresentTime.QuadPart == 0 && hasUsableCache && m_ConsecutiveDuplFailures == 0)
        {
            // [PATCH] DWM 的 pointer-only 更新（桌面内容没变、只有光标位置/形状变了）。
            // 原来无条件 copyCachedFrame(false) 当"没变化"丢掉；在 240Hz 高刷屏上拖动窗口
            // 或移动鼠标时，绝大多数采样都会落进这个分支，于是 fresh fps 被压到个位数。
            // 开着光标捕获时，光标位置变了就是用户可见的画面变化：刷进缓存并标记为 updated。
            if (captureCursor && m_LastFrameIsNv12)
            {
                ++m_DiagPointerOnly;
                RefreshCachedNv12Cursor(m_LastFrameInGpu, captureCursor);
                ++m_LastFrameRevision;
                return copyCachedFrame(true);
            }
            return copyCachedFrame(false);
        }
        if (frameInfo.LastPresentTime.QuadPart == 0 && !m_HasLastFrame)
        {
            return captureGdi(true);
        }

        // [FIXES-V5] Segment 3 starts here: from the acquired texture to a
        // CPU-readable / GPU-ready frame (CaptureNv12, tonemap, CopyResource,
        // ReadStagingPixels). The As()/GetDesc/format/resize prologue below is
        // inside the window too; it is per-frame cheap except for the first
        // frame after a format change.
        const uint64_t convertStartUs = NowMicros();
        bool mapSucceeded = false;
        ComPtr<ID3D11Texture2D> acquiredTex;
        if (SUCCEEDED(desktopRes.As(&acquiredTex)))
        {
            D3D11_TEXTURE2D_DESC acqDesc{};
            acquiredTex->GetDesc(&acqDesc);

            if (acqDesc.Format != m_LastLoggedAcqFmt)
            {
                m_LastLoggedAcqFmt = acqDesc.Format;
                m_LastWhiteQueryMs = 0;
                RefreshOutputHdrState();
                OSM_LOG_INFO("HostCapture acquired frame format=%u (%ux%u, hdr=%d, sdrWhite=%.2fx)",
                             static_cast<unsigned>(acqDesc.Format), acqDesc.Width, acqDesc.Height,
                             m_OutputIsHdr ? 1 : 0, m_SdrWhiteScale);
            }

            if (acqDesc.Width > 0 && acqDesc.Height > 0 &&
                (acqDesc.Width != static_cast<UINT>(m_Width) || acqDesc.Height != static_cast<UINT>(m_Height)))
            {
                m_Width = static_cast<int>(acqDesc.Width);
                m_Height = static_cast<int>(acqDesc.Height);
                m_DesktopRect.right = m_DesktopRect.left + m_Width;
                m_DesktopRect.bottom = m_DesktopRect.top + m_Height;
                m_StagingTex.Reset();
                m_StagingFmt = DXGI_FORMAT_UNKNOWN;
            }

            bool outputNv12 = false;
            bool copied = false;
            bool outputPq = false;
            if (wantNv12 && acqDesc.Format == DXGI_FORMAT_B8G8R8A8_UNORM &&
                CaptureNv12(acquiredTex.Get(), wantGpuFrame, captureCursor))
            {
                outputNv12 = true;
                mapSucceeded = true;
            }
            else if (acqDesc.Format == DXGI_FORMAT_R16G16B16A16_FLOAT ||
                acqDesc.Format == DXGI_FORMAT_R10G10B10A2_UNORM)
            {
                outputPq = preferPqHdr && m_OutputIsHdr;
                if (!outputPq && wantNv12)
                {
                    // Zero-copy GPU HDR->SDR tonemap directly into GPU NV12 texture!
                    if (ConvertAcquiredTexture(acquiredTex.Get(), acqDesc, false, false) && m_TonemapRtTex)
                    {
                        if (CaptureNv12(m_TonemapRtTex.Get(), wantGpuFrame, captureCursor))
                        {
                            outputNv12 = true;
                            mapSucceeded = true;
                        }
                        else if (m_StagingTex)
                        {
                            m_Context->CopyResource(m_StagingTex.Get(), m_TonemapRtTex.Get());
                            copied = true;
                        }
                    }
                }
                else
                {
                    copied = ConvertAcquiredTexture(acquiredTex.Get(), acqDesc, outputPq, true);
                }
            }
            else if (acqDesc.Format == DXGI_FORMAT_B8G8R8A8_UNORM)
            {
                if (!m_StagingTex || m_StagingFmt != DXGI_FORMAT_B8G8R8A8_UNORM)
                {
                    m_StagingTex.Reset();
                    D3D11_TEXTURE2D_DESC stDesc{};
                    stDesc.Width = acqDesc.Width;
                    stDesc.Height = acqDesc.Height;
                    stDesc.MipLevels = 1;
                    stDesc.ArraySize = 1;
                    stDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
                    stDesc.SampleDesc.Count = 1;
                    stDesc.Usage = D3D11_USAGE_STAGING;
                    stDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
                    if (SUCCEEDED(m_Device->CreateTexture2D(&stDesc, nullptr, &m_StagingTex)))
                    {
                        m_StagingFmt = DXGI_FORMAT_B8G8R8A8_UNORM;
                    }
                }
                if (m_StagingTex && m_StagingFmt == acqDesc.Format)
                {
                    m_Context->CopyResource(m_StagingTex.Get(), acquiredTex.Get());
                    copied = true;
                }
                outputPq = false;
            }

            if (copied)
            {
                mapSucceeded = ReadStagingPixels(m_StagingTex.Get(), static_cast<size_t>(m_Width) * 4, m_Height);
            }
            if (mapSucceeded)
            {
                ++m_LastFrameRevision;
                m_LastFrameIsHdr10Pq = outputPq;
                m_LastFrameIsNv12 = outputNv12;
                m_LastFrameInGpu = outputNv12 && wantGpuFrame;
                m_LastFrameWidth = outputNv12 ? m_Nv12Width : m_Width;
                m_LastFrameHeight = outputNv12 ? m_Nv12Height : m_Height;
                m_HasLastFrame = true;
            }
        }

        // [FIXES-V5] Segment 3 ends here: conversion + readback for this frame
        // are done (or were skipped because desktopRes.As() failed, in which
        // case the delta is ~0 and no sample is recorded below).
        const uint64_t convertEndUs = NowMicros();

        if (!mapSucceeded)
        {
            m_ConsecutiveDuplFailures++;
            // [FIXES-V3] Readback is the second half of "acquired and read back": an
            // AcquireNextFrame success that never reads back is still a first-frame
            // failure, not a working interface. Log it distinctly while the rebuild is
            // still unproven; per-frame failures on a proven interface stay silent
            // (existing behavior).
            if (g_DxgiRecovery.awaitingFirstFrame)
            {
                OSM_LOG_WARN("DXGI frame readback failed on first frame after duplication built (attempt=%u); interface up, no frame yet, backoff continues",
                             m_ConsecutiveDuplFailures);
            }
            if (m_ConsecutiveDuplFailures >= 3)
            {
                // [FIXES-V3] Level 2: confirmed GDI fallback. No frame was ever acquired
                // and read back from this interface, so advance the backoff instead of
                // restarting it at 1s (same rule as the AcquireNextFrame path above);
                // the step is reset to 0 only when a frame actually comes through.
                ++g_DxgiRecovery.backoffStep;
                const uint64_t failNowMs = NowMillis();
                const uint64_t retryDelayMs = DxgiBackoffDelayMs(g_DxgiRecovery.backoffStep);
                char adapterText[96];
                DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
                char modeText[64];
                DxgiModeText(modeText, sizeof(modeText), m_Width, m_Height,
                             static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
                char reason[384];
                snprintf(reason, sizeof(reason),
                         "DXGI frame readback failed %u times; confirmed GDI fallback, "
                         "next DXGI retry in %llu ms, sooner on display/desktop switch (%s, %s)",
                         m_ConsecutiveDuplFailures, retryDelayMs, adapterText, modeText);
                DxgiNoteBackend(DxgiRecoveryState::Backend::Gdi, reason);
                ReleaseD3DResources();
                m_LastDuplRetryMs = failNowMs;
                m_GdiFallbackUntilMs = failNowMs + retryDelayMs;
                RefreshMonitorBoundsForGdi();
                DxgiSnapshotTopology(GetSystemMetrics(SM_CMONITORS), m_DesktopRect, m_Width, m_Height,
                                     m_OnSecureDesktop);
                m_ConsecutiveDuplFailures = 0;
            }
            return captureGdi(true);
        }

        m_ConsecutiveDuplFailures = 0;
        m_GdiFallbackUntilMs = 0;
        // [FIXES-V3] A DXGI frame was actually acquired AND read back: this -- and only
        // this -- counts as a successful retry. The fallback episode is over: clear
        // the backoff and reset the step here, not when the interface was built
        // (InitDuplication no longer touches either). Logs the DXGI recovery (backend
        // GDI -> DXGI) once per transition, naming the adapter/mode that produced it.
        g_DxgiRecovery.backoffStep = 0;
        g_DxgiRecovery.awaitingFirstFrame = false;
        if (g_DxgiRecovery.backend != DxgiRecoveryState::Backend::Dxgi)
        {
            char adapterText[96];
            DxgiAdapterIdentityText(adapterText, sizeof(adapterText));
            char modeText[64];
            DxgiModeText(modeText, sizeof(modeText), m_Width, m_Height,
                         static_cast<int>(m_OutputColorSpace), m_OutputIsHdr, g_DxgiRecovery.lastRefreshHz);
            char recovered[384];
            snprintf(recovered, sizeof(recovered), "DXGI frame acquired (%s, %s)", adapterText, modeText);
            DxgiNoteBackend(DxgiRecoveryState::Backend::Dxgi, recovered);
        }
        // [FIXES-V5] Segment 3 is sampled only when the frame was actually
        // acquired AND read back (mapSucceeded): a failed readback is a
        // different fact, already covered by the readback-failure logs above.
        FpsTimingRecord(g_FpsTiming.convertUs, g_FpsTiming.convertSumUs, convertEndUs - convertStartUs);
        ++m_DiagNewFrames;

        return copyCachedFrame(true);
    }

    bool HostCapture::CaptureViaGdi(CapturedFrame& outFrame, bool captureCursor)
    {
        outFrame.pixelRevision = 0;
        outFrame.width = m_Width;
        outFrame.height = m_Height;
        outFrame.stride = m_Width * 4;
        outFrame.isHdr10Pq = false;
        outFrame.isNv12 = false;
        HostSystemAgent::SyncThreadDesktopToInput();
        HDC hScreen = GetDC(nullptr);
        if (!hScreen) return false;

        HDC hMem = CreateCompatibleDC(hScreen);
        if (!hMem)
        {
            ReleaseDC(nullptr, hScreen);
            return false;
        }

        BITMAPINFO bmi{};
        bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bmi.bmiHeader.biWidth = m_Width;
        bmi.bmiHeader.biHeight = -m_Height;
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;

        void* bits = nullptr;
        HBITMAP hBmp = CreateDIBSection(hScreen, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
        if (!hBmp || !bits)
        {
            DeleteDC(hMem);
            ReleaseDC(nullptr, hScreen);
            return false;
        }

        HGDIOBJ oldObj = SelectObject(hMem, hBmp);
        if (!BitBlt(hMem, 0, 0, m_Width, m_Height, hScreen, m_DesktopRect.left, m_DesktopRect.top,
                    SRCCOPY | CAPTUREBLT))
        {
            SelectObject(hMem, oldObj);
            DeleteObject(hBmp);
            DeleteDC(hMem);
            ReleaseDC(nullptr, hScreen);
            return false;
        }

        if (captureCursor)
        {
            CURSORINFO ci{};
            ci.cbSize = sizeof(ci);
            if (GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING) && ci.hCursor)
            {
                int hotX = 0, hotY = 0, curW = 0, curH = 0;
                if (QueryGdiCursorMetrics(ci.hCursor, hotX, hotY, curW, curH))
                {
                    int drawX = ci.ptScreenPos.x - m_DesktopRect.left - hotX;
                    int drawY = ci.ptScreenPos.y - m_DesktopRect.top - hotY;
                    const UINT aniStep = ResolveGdiAniStep(ci.hCursor, curW, curH, NowMillis());
                    DrawIconEx(hMem, drawX, drawY, ci.hCursor, 0, 0, aniStep, nullptr, DI_NORMAL);
                }
            }
        }

        const size_t totalBytes = static_cast<size_t>(m_Width) * static_cast<size_t>(m_Height) * 4;
        outFrame.pixels.resize(totalBytes);
        memcpy(outFrame.pixels.data(), bits, totalBytes);
        outFrame.updated = true;

        SelectObject(hMem, oldObj);
        DeleteObject(hBmp);
        DeleteDC(hMem);
        ReleaseDC(nullptr, hScreen);
        return true;
    }

    bool HostCapture::CaptureSecureDesktop(CapturedFrame& outFrame, bool captureCursor)
    {
        // A SYSTEM host (service-host mode) reaches the Winlogon desktop on its own.
        static const bool s_RunningAsSystem = DriverSetupHelper::IsRunningAsSystem();
        if (s_RunningAsSystem) return false;

        const uint64_t nowMs = NowMillis();
        if (nowMs - m_LastSecureCheckMs >= 250)
        {
            m_LastSecureCheckMs = nowMs;
            const bool secure = HostSystemAgent::IsInputDesktopSecure() || HostSystemAgent::IsSessionLocked();
            if (secure && !m_OnSecureDesktop) RefreshMonitorBoundsForGdi();
            if (!secure) m_SecureFrame.clear();
            m_OnSecureDesktop = secure;
        }
        if (!m_OnSecureDesktop) return false;

        // The lock screen is nearly static; ~15 fps keeps the pipe traffic small.
        const bool fresh = m_SecureFrame.empty() || nowMs - m_LastSecureFrameMs >= 66;
        if (fresh)
        {
            if (!m_SecureCapture.Capture(m_DesktopRect, captureCursor, m_SecureFrame))
            {
                m_SecureFrame.clear();
                return false;
            }
            m_LastSecureFrameMs = nowMs;
        }
        outFrame.pixels = m_SecureFrame;
        outFrame.width = m_Width;
        outFrame.height = m_Height;
        outFrame.stride = m_Width * 4;
        outFrame.pixelRevision = 0;
        outFrame.updated = fresh;
        return true;
    }

    void HostCapture::OverlayCursor(CapturedFrame& frame)
    {
        auto pqToSrgbChan = [](double v) -> uint8_t
        {
            double c = std::clamp(v, 0.0, 1.0);
            double s = (c <= 0.0031308) ? (12.92 * c) : (1.055 * std::pow(c, 1.0 / 2.4) - 0.055);
            return static_cast<uint8_t>(std::clamp(std::lround(s * 255.0), 0L, 255L));
        };
        auto srgbToLin = [](uint8_t b) -> double
        {
            double s = static_cast<double>(b) / 255.0;
            return (s <= 0.04045) ? (s / 12.92) : std::pow((s + 0.055) / 1.055, 2.4);
        };
        auto nitsToPq10 = [](double nits) -> uint32_t
        {
            constexpr double m1 = 0.1593017578125;
            constexpr double m2 = 78.84375;
            constexpr double c1 = 0.8359375;
            constexpr double c2 = 18.8515625;
            constexpr double c3 = 18.6875;
            double L = std::clamp(nits / 10000.0, 0.0, 1.0);
            if (L <= 1e-9) return 0U;
            double Lm1 = std::pow(L, m1);
            double pq = std::pow(std::clamp((c1 + c2 * Lm1) / (1.0 + c3 * Lm1), 0.0, 1.0), m2);
            return static_cast<uint32_t>(std::clamp(std::lround(pq * 1023.0), 0L, 1023L));
        };
        auto pq10ToNits = [](uint32_t code) -> double
        {
            constexpr double m1 = 0.1593017578125;
            constexpr double m2 = 78.84375;
            constexpr double c1 = 0.8359375;
            constexpr double c2 = 18.8515625;
            constexpr double c3 = 18.6875;
            double pq = static_cast<double>(code & 0x3FFU) / 1023.0;
            if (pq <= 1e-6) return 0.0;
            double p = std::pow(pq, 1.0 / m2);
            double num = std::max(0.0, p - c1);
            double den = std::max(1e-6, c2 - c3 * p);
            return 10000.0 * std::pow(num / den, 1.0 / m1);
        };

        // Fast path when DXGI Desktop Duplication provides native pointer shape
        // (supports .ani frames and Accessibility oversized cursors in HDR / BGRA modes too).
        if (m_DxgiPointerSeen && (!m_DxgiPointerVisible || m_DxgiPointerHasShape))
        {
            if (!m_DxgiPointerVisible || !m_DxgiPointerHasShape) return;
            const int drawX = m_DxgiPointerX;
            const int drawY = m_DxgiPointerY;
            const int curW = m_DxgiPointerW;
            const int curH = m_DxgiPointerH;
            const double whiteNits = std::max(1.0f, m_SdrWhiteScale) * 80.0;

            auto blendChan = [](uint8_t dst, uint8_t b, uint8_t w) -> uint8_t
            {
                const int val = static_cast<int>(b) +
                    (static_cast<int>(dst) * (static_cast<int>(w) - static_cast<int>(b)) + 127) / 255;
                return static_cast<uint8_t>(std::clamp(val, 0, 255));
            };

            for (int y = 0; y < curH; ++y)
            {
                const int sy = drawY + y;
                if (sy < 0 || sy >= frame.height) continue;
                for (int x = 0; x < curW; ++x)
                {
                    const int sx = drawX + x;
                    if (sx < 0 || sx >= frame.width) continue;
                    const size_t idx = static_cast<size_t>(y) * curW + x;
                    const uint32_t bp = m_DxgiPointerBlack[idx];
                    const uint32_t wp = m_DxgiPointerWhite[idx];
                    if (bp == 0xFF000000U && wp == 0xFFFFFFFFU) continue; // Fully transparent pixel

                    uint8_t* dst = frame.pixels.data() + (static_cast<size_t>(sy) * frame.stride) +
                        static_cast<size_t>(sx) * 4;
                    const uint8_t bb = static_cast<uint8_t>(bp & 0xFFU);
                    const uint8_t bg = static_cast<uint8_t>((bp >> 8) & 0xFFU);
                    const uint8_t br = static_cast<uint8_t>((bp >> 16) & 0xFFU);
                    const uint8_t wb = static_cast<uint8_t>(wp & 0xFFU);
                    const uint8_t wg = static_cast<uint8_t>((wp >> 8) & 0xFFU);
                    const uint8_t wr = static_cast<uint8_t>((wp >> 16) & 0xFFU);

                    if (frame.isHdr10Pq)
                    {
                        uint32_t packed = *reinterpret_cast<const uint32_t*>(dst);
                        double r20 = pq10ToNits(packed) / whiteNits;
                        double g20 = pq10ToNits(packed >> 10) / whiteNits;
                        double b20 = pq10ToNits(packed >> 20) / whiteNits;
                        double r709 = 1.660491 * r20 - 0.587641 * g20 - 0.072850 * b20;
                        double g709 = -0.124550 * r20 + 1.132900 * g20 - 0.008349 * b20;
                        double b709 = -0.018151 * r20 - 0.100579 * g20 + 1.118730 * b20;
                        const uint8_t ob = blendChan(pqToSrgbChan(b709), bb, wb);
                        const uint8_t og = blendChan(pqToSrgbChan(g709), bg, wg);
                        const uint8_t or_ = blendChan(pqToSrgbChan(r709), br, wr);
                        double nr709 = srgbToLin(or_) * whiteNits;
                        double ng709 = srgbToLin(og) * whiteNits;
                        double nb709 = srgbToLin(ob) * whiteNits;
                        double nr20 = 0.6274040 * nr709 + 0.3292830 * ng709 + 0.0433130 * nb709;
                        double ng20 = 0.0690970 * nr709 + 0.9195400 * ng709 + 0.0113620 * nb709;
                        double nb20 = 0.0163916 * nr709 + 0.0880132 * ng709 + 0.8955950 * nb709;
                        *reinterpret_cast<uint32_t*>(dst) =
                            0xC0000000U | nitsToPq10(nr20) | (nitsToPq10(ng20) << 10) | (nitsToPq10(nb20) << 20);
                    }
                    else
                    {
                        dst[0] = blendChan(dst[0], bb, wb);
                        dst[1] = blendChan(dst[1], bg, wg);
                        dst[2] = blendChan(dst[2], br, wr);
                        dst[3] = 0xFF;
                    }
                }
            }
            return;
        }

        CURSORINFO ci{};
        ci.cbSize = sizeof(ci);
        if (!GetCursorInfo(&ci) || !(ci.flags & CURSOR_SHOWING) || !ci.hCursor) return;

        int cx = ci.ptScreenPos.x - m_DesktopRect.left;
        int cy = ci.ptScreenPos.y - m_DesktopRect.top;
        if (cx < -kMaxCursorBoxSize || cy < -kMaxCursorBoxSize ||
            cx >= frame.width + kMaxCursorBoxSize || cy >= frame.height + kMaxCursorBoxSize)
            return;

        int hotX = 0, hotY = 0, curW = 0, curH = 0;
        if (!QueryGdiCursorMetrics(ci.hCursor, hotX, hotY, curW, curH)) return;

        int drawX = cx - hotX;
        int drawY = cy - hotY;

        if (!EnsureCursorScratch(std::max(curW, curH))) return;
        const UINT aniStep = ResolveGdiAniStep(ci.hCursor, curW, curH, NowMillis());
        HDC hMem = m_CursorBlackDc;
        uint32_t* pixels = m_CursorBlackBits;
        const int stride = m_CursorScratchSize;
        {
            std::vector<uint32_t> beforePatch;
            if (frame.isHdr10Pq)
            {
                beforePatch.assign(static_cast<size_t>(curW) * static_cast<size_t>(curH), 0U);
            }

            const double whiteNits = std::max(1.0f, m_SdrWhiteScale) * 80.0;

            for (int y = 0; y < curH; ++y)
            {
                int sy = drawY + y;
                if (sy < 0 || sy >= frame.height) continue;
                for (int x = 0; x < curW; ++x)
                {
                    int sx = drawX + x;
                    if (sx < 0 || sx >= frame.width) continue;
                    const uint8_t* src = frame.pixels.data() + (static_cast<size_t>(sy) * frame.stride) + static_cast<
                        size_t>(sx) * 4;
                    if (frame.isHdr10Pq)
                    {
                        uint32_t packed = *reinterpret_cast<const uint32_t*>(src);
                        double r20 = pq10ToNits(packed) / whiteNits;
                        double g20 = pq10ToNits(packed >> 10) / whiteNits;
                        double b20 = pq10ToNits(packed >> 20) / whiteNits;
                        double r709 = 1.660491 * r20 - 0.587641 * g20 - 0.072850 * b20;
                        double g709 = -0.124550 * r20 + 1.132900 * g20 - 0.008349 * b20;
                        double b709 = -0.018151 * r20 - 0.100579 * g20 + 1.118730 * b20;
                        uint8_t rb = pqToSrgbChan(r709);
                        uint8_t gb = pqToSrgbChan(g709);
                        uint8_t bb = pqToSrgbChan(b709);
                        uint32_t bg = uint32_t(bb) | (uint32_t(gb) << 8) | (uint32_t(rb) << 16) | 0xFF000000U;
                        pixels[y * stride + x] = bg;
                        beforePatch[static_cast<size_t>(y) * curW + x] = bg;
                    }
                    else
                    {
                        uint32_t bg = uint32_t(src[0]) | (uint32_t(src[1]) << 8) | (uint32_t(src[2]) << 16) |
                            0xFF000000U;
                        pixels[y * stride + x] = bg;
                    }
                }
            }

            DrawIconEx(hMem, 0, 0, ci.hCursor, 0, 0, aniStep, nullptr, DI_NORMAL);
            GdiFlush();

            for (int y = 0; y < curH; ++y)
            {
                int sy = drawY + y;
                if (sy < 0 || sy >= frame.height) continue;
                for (int x = 0; x < curW; ++x)
                {
                    int sx = drawX + x;
                    if (sx < 0 || sx >= frame.width) continue;
                    uint32_t px = pixels[y * stride + x];
                    uint8_t* dst = frame.pixels.data() + (static_cast<size_t>(sy) * frame.stride) + static_cast<size_t>(
                        sx) * 4;
                    if (frame.isHdr10Pq)
                    {
                        if (px == beforePatch[static_cast<size_t>(y) * curW + x]) continue;
                        double r709 = srgbToLin(static_cast<uint8_t>((px >> 16) & 0xFF)) * whiteNits;
                        double g709 = srgbToLin(static_cast<uint8_t>((px >> 8) & 0xFF)) * whiteNits;
                        double b709 = srgbToLin(static_cast<uint8_t>(px & 0xFF)) * whiteNits;
                        double r20 = 0.6274040 * r709 + 0.3292830 * g709 + 0.0433130 * b709;
                        double g20 = 0.0690970 * r709 + 0.9195400 * g709 + 0.0113620 * b709;
                        double b20 = 0.0163916 * r709 + 0.0880132 * g709 + 0.8955950 * b709;
                        uint32_t packed = 0xC0000000U | nitsToPq10(r20) | (nitsToPq10(g20) << 10) | (nitsToPq10(b20) <<
                            20);
                        *reinterpret_cast<uint32_t*>(dst) = packed;
                    }
                    else
                    {
                        dst[0] = static_cast<uint8_t>(px & 0xFF);
                        dst[1] = static_cast<uint8_t>((px >> 8) & 0xFF);
                        dst[2] = static_cast<uint8_t>((px >> 16) & 0xFF);
                        dst[3] = 0xFF;
                    }
                }
            }
        }
    }
}
