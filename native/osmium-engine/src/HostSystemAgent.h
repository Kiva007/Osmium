#pragma once

#include "OsmiumCommon.h"
#include <cstdint>
#include <string>
#include <vector>

namespace osmium
{
    constexpr uint32_t kAgentInputMagic = 0x494D534Fu; // 'OSMI'

    enum class AgentInputOp : uint8_t
    {
        Ping = 1,
        SetDisplayRect = 2,
        InjectPacket = 3,
        ReleaseAllInputs = 4,
        CaptureSecureDesktop = 5
    };

#pragma pack(push, 1)
    struct AgentInputMsgHeader
    {
        uint32_t magic;
        uint8_t op;
        uint8_t reserved[3];
        uint32_t payloadLen;
    };

    struct AgentCaptureRequest
    {
        RECT src;
        uint8_t drawCursor;
    };

    // Followed by width * height * 4 BGRA bytes; bytes == 0 means the secure desktop isn't active.
    struct AgentCaptureReply
    {
        uint32_t magic;
        int32_t width;
        int32_t height;
        uint32_t bytes;
    };
#pragma pack(pop)

    // Lock screen / UAC prompts live on the Winlogon desktop, which only SYSTEM can read; the
    // user-mode host borrows the SYSTEM input agent's eyes while that desktop is active.
    class AgentSecureDesktopCapture
    {
    public:
        AgentSecureDesktopCapture() = default;
        ~AgentSecureDesktopCapture();
        AgentSecureDesktopCapture(const AgentSecureDesktopCapture&) = delete;
        AgentSecureDesktopCapture& operator=(const AgentSecureDesktopCapture&) = delete;

        bool Capture(RECT src, bool drawCursor, std::vector<uint8_t>& outPixels);

    private:
        bool Connect();
        void Close();
        bool Transfer(void* buf, DWORD len, bool write, DWORD* outDone, bool* outMore);

        HANDLE m_Pipe = INVALID_HANDLE_VALUE;
        HANDLE m_Event = nullptr;
        uint64_t m_LastConnectMs = 0;
    };

    class HostSystemAgent
    {
    public:
        HostSystemAgent() = default;
        ~HostSystemAgent();

        static bool SyncThreadDesktopToInput(HDESK* inOutLastDesk = nullptr);
        static bool IsSessionLocked();
        static bool IsInputDesktopSecure();
        static bool IsSmartFullscreenOrCursorLocked(RECT targetDisplayRect);

        bool SendCtrlAltDel();
        bool OpenTaskManager();

        void ResetOnDisconnect();

        static int RunSystemServiceMain();
        static int RunOneShotSasServiceMain();
        static int RunInputAgentMain();

        static bool InstallSystemService();
        static bool UninstallSystemService();
        static bool IsSystemServiceRunning();

        static std::wstring GetInputAgentPipeName(DWORD sessionId);
        static bool RequestServiceEnsureInputAgent(DWORD timeoutMs = 2000);

    private:
        bool EnsureSoftwareSasPolicyEnabled();
        void RestoreSoftwareSasPolicy();
        bool InvokeSasViaLocalSystemHelper();

        bool m_ModifiedSasReg = false;
        bool m_HadOrigSasVal = false;
        DWORD m_OrigSasVal = 0;
    };
}
