#pragma once

#include "OsmiumCommon.h"
#include "OsmiumProtocol.h"

#include <atomic>
#include <string>
#include <vector>

struct ID3D11Device;
struct ID3D11Texture2D;

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
}

namespace osmium
{
    struct EncodedPacket
    {
        std::vector<uint8_t> data;
        bool isKeyFrame = false;
        proto::VideoCodecId codecId = proto::VideoCodecId::H264;
    };

    struct AnnexBFrameInfo
    {
        bool hasIdr = false;
        bool hasCraOrBla = false;
        bool hasParamSets = false;
    };

    class HostVideoEncoder
    {
    public:
        HostVideoEncoder() = default;
        ~HostVideoEncoder();

        static int ComputeVbvBufferBits(int bitrateKbps, int fps, bool isWanRoute);
        static AnnexBFrameInfo InspectAnnexBFrame(
            proto::VideoCodecId codecId,
            const uint8_t* data,
            size_t len);

        bool Initialize(
            int srcWidth,
            int srcHeight,
            int outWidth,
            int outHeight,
            int fps,
            int bitrateKbps,
            int codecPreference,
            int encoderPreference,
            bool enableHdr = false,
            bool enableYuv444 = false,
            ID3D11Device* captureDevice = nullptr,
            const std::string& preferredGpuId = {},
            bool allowHardwareFrames = true,
            bool isWanRoute = false);

        void Shutdown();
        void ForceKeyFrame() { m_ForceIdr.store(true); }
        void UpdateBitrate(int bitrateKbps);
        int GetActiveBitrateKbps() const { return m_ActiveBitrateKbps; }
        void ExcludeEncoderForSession(const std::string& ffmpegName);
        void ClearExcludedEncoders() { m_ExcludedEncoders.clear(); }

        // Encode outcome (rework-2 of the QSV freeze recovery): EncodeFrame()
        // used to return only bool, so the caller could not tell a fatal
        // encoder error apart from "no packet yet". The three states are:
        //   ProducedPacket - at least one packet was drained into outPackets.
        //   NoPacketYet    - no packet was produced by this call, but nothing
        //                    failed: the frame is queued inside the encoder
        //                    (hardware / B-frame delay) or the send side was
        //                    full (EAGAIN) and draining produced nothing yet.
        //                    The encoder is healthy; do NOT reopen it.
        //   FatalError     - avcodec_send_frame / avcodec_receive_packet
        //                    returned a hard error (AVERROR_INVALIDDATA, e.g.
        //                    QSV rejecting a FrameType:0 frame, or any other
        //                    negative error that is not EAGAIN/EOF), or an
        //                    encoder-side preparation step failed. Such errors
        //                    are sticky: the encoder never recovers on its own
        //                    and must be reopened.
        enum class EncodeOutcome : uint8_t
        {
            ProducedPacket,
            NoPacketYet,
            FatalError
        };

        EncodeOutcome EncodeFrameDetailed(
            const uint8_t* pixels,
            int srcStride,
            AVPixelFormat inputFormat,
            std::vector<EncodedPacket>& outPackets,
            uint64_t pixelRevision = 0,
            ID3D11Texture2D* nv12Texture = nullptr);

        // Backwards-compatible wrapper: true unless the encoder hit a fatal
        // error (i.e. true for both ProducedPacket and NoPacketYet, exactly
        // like the old bool return). New callers should use
        // EncodeFrameDetailed() so they can tell the two apart.
        bool EncodeFrame(
            const uint8_t* pixels,
            int srcStride,
            AVPixelFormat inputFormat,
            std::vector<EncodedPacket>& outPackets,
            uint64_t pixelRevision = 0,
            ID3D11Texture2D* nv12Texture = nullptr)
        {
            return EncodeFrameDetailed(pixels, srcStride, inputFormat, outPackets,
                                       pixelRevision, nv12Texture) != EncodeOutcome::FatalError;
        }

        bool EncodeBgra(
            const uint8_t* bgra,
            int srcStride,
            std::vector<EncodedPacket>& outPackets)
        {
            return EncodeFrame(bgra, srcStride, AV_PIX_FMT_BGRA, outPackets);
        }

        // Last fatal FFmpeg error code seen by EncodeFrameDetailed(), or 0 when
        // the last call did not hit a fatal error. Negative AVERROR value
        // (e.g. AVERROR_INVALIDDATA); AVERROR(EINVAL) is reported for
        // encoder-side preparation failures that carry no FFmpeg error code
        // (null context, pixel conversion / hardware-frame setup failure).
        // Only meaningful on the video thread that calls EncodeFrameDetailed().
        int GetLastEncodeError() const { return m_LastEncodeError; }
        EncodeOutcome GetLastEncodeOutcome() const { return m_LastEncodeOutcome; }

        std::string GetEncoderName() const { return m_EncoderName; }
        std::string GetCodecName() const { return m_CodecName; }
        std::string GetGpuName() const { return m_ActiveGpuName; }
        std::string GetGpuId() const { return m_ActiveGpuId; }
        proto::VideoCodecId GetCodecId() const { return m_CodecId; }
        int GetSrcWidth() const { return m_SrcWidth; }
        int GetSrcHeight() const { return m_SrcHeight; }
        int GetOutWidth() const { return m_OutWidth; }
        int GetOutHeight() const { return m_OutHeight; }
        bool IsHardwareEncoder() const { return m_IsHardware; }
        bool SupportsRuntimeBitrate() const { return m_RuntimeBitrate; }
        // NVENC resets with a forced IDR on every bitrate change and reopening does too, so those
        // changes need hysteresis; QSV retunes in place.
        bool BitrateChangeForcesIdr() const { return m_IsNvenc || !m_RuntimeBitrate; }
        bool IsWanRoute() const { return m_IsWanRoute; }
        bool IsHdrActive() const { return m_HdrActive; }
        bool IsPqHdrActive() const { return m_PqHdrActive; }
        bool IsYuv444Active() const { return m_Yuv444Active; }
        bool AcceptsNv12() const { return m_YuvFrame && m_YuvFrame->format == AV_PIX_FMT_NV12; }
        ID3D11Device* GetD3dInputDevice() const;

    private:
        struct EncoderCandidate
        {
            const char* ffmpegName;
            proto::VideoCodecId codecId;
            const char* codecDisplay;
            bool isHardware;
        };

        struct EncoderGpuTarget
        {
            ID3D11Device* device = nullptr;
            uint32_t vendorId = 0;
            int32_t vendorOrdinal = 0;
            bool isCaptureDevice = false;
            bool isUserPreferred = false;
            bool sameVendorSingleGpu = true;
            std::string gpuId;
            std::string gpuName;
        };

        bool TryOpenCandidate(const EncoderCandidate& cand, int fps, int bitrateKbps, bool wantHdr, bool wantYuv444,
                              const EncoderGpuTarget* gpuTarget, bool allowHardwareFrames, bool compatMode = false);
        bool PrepareHardwareFrame(ID3D11Texture2D* nv12Texture);
        bool EnsureSwsContext(AVPixelFormat srcFmt);
        bool FillYuvFromRgb10Pq(const uint8_t* rgb10, int srcStride);

        AVCodecContext* m_CodecCtx = nullptr;
        AVFrame* m_YuvFrame = nullptr;
        AVFrame* m_HardwareFrame = nullptr;
        AVPacket* m_Pkt = nullptr;
        SwsContext* m_SwsCtx = nullptr;
        AVPixelFormat m_SwsSrcFmt = AV_PIX_FMT_NONE;
        ID3D11Device* m_OwnedEncoderDevice = nullptr;

        int m_SrcWidth = 0;
        int m_SrcHeight = 0;
        int m_OutWidth = 0;
        int m_OutHeight = 0;
        int m_ActiveFps = 60;
        int m_ActiveBitrateKbps = 20000;
        int64_t m_Pts = 0;
        uint64_t m_ConvertedPixelRevision = 0;
        std::vector<int> m_HdrColumns;
        std::vector<int> m_HdrRows;

        std::string m_EncoderName;
        std::string m_CodecName;
        std::string m_ActiveGpuName;
        std::string m_ActiveGpuId;
        proto::VideoCodecId m_CodecId = proto::VideoCodecId::H264;
        bool m_IsHardware = false;
        bool m_IsNvenc = false;
        bool m_IsWanRoute = false;
        bool m_HdrActive = false;
        bool m_PqHdrActive = false;
        bool m_Yuv444Active = false;
        uint32_t m_ForcedIdrMissCount = 0;
        uint32_t m_ConsecutiveForcedIdrMisses = 0;
        int64_t m_PendingForcedPts = -1;
        bool m_RuntimeBitrate = false;
        int m_LastEncodeError = 0;
        EncodeOutcome m_LastEncodeOutcome = EncodeOutcome::NoPacketYet;
        std::atomic<bool> m_ForceIdr{true};
        std::vector<uint8_t> m_CachedParamSets;
        std::vector<std::string> m_ExcludedEncoders;
    };
}
