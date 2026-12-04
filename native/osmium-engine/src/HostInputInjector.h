#pragma once

#include "OsmiumCommon.h"
#include "OsmiumProtocol.h"
#include "HostSystemAgent.h"
#include "HostTouchInjector.h"
#include <atomic>
#include <memory>
#include <mutex>

namespace osmium
{
    class UsbIpVirtualDevices;

    // Which backend injected a held key/button. A release must leave through the same backend:
    // a SendInput LEFTDOWN followed by a virtual-HID "up" (Smart mouse mode flipping mid-drag)
    // never releases anything on the host.
    enum class HeldInputRoute : uint8_t
    {
        None = 0,
        Local = 1,
        Agent = 2,
        VirtualHid = 3
    };

    class HostInputInjector
    {
    public:
        explicit HostInputInjector(bool allowAgentForwarding = true);
        ~HostInputInjector();

        HostInputInjector(const HostInputInjector&) = delete;
        HostInputInjector& operator=(const HostInputInjector&) = delete;

        void SetTargetDisplayRect(RECT rect);
        void SetEnabled(bool enabled) { m_Enabled = enabled; }
        void SetVirtualDevices(UsbIpVirtualDevices* virtualDevices) { m_VirtualDevices = virtualDevices; }
        void SetVirtualMousePreferred(bool preferred) { m_UseVirtualMouse.store(preferred); }

        void InjectPacket(const uint8_t* data, size_t len);
        void ReleaseAllInputs();

        // Releases every key/button this injector pressed that the client snapshot no longer holds.
        // heldButtons bit (n-1) = InputMouseButtonPayload::button n; heldKeys = 256-bit VK bitmap.
        void ReconcileHeldInput(uint8_t heldButtons, const uint8_t* heldKeys32);
        void ReleaseHeldInput();
        bool HasHeldInput() const;

    private:
        bool WillUseVirtualMouse(const uint8_t* data, size_t len) const;
        bool EnsureAgentConnectedLocked();
        void CloseAgentPipeLocked();
        bool SendAgentMessageLocked(AgentInputOp op, const void* payload, size_t payloadLen);
        bool TryForwardPacketToAgent(const uint8_t* data, size_t len);
        bool TryForwardReleaseAllToAgent();

        void InjectKey(const proto::InputKeyPayload& pkt);
        void InjectMouseButton(const proto::InputMouseButtonPayload& pkt);
        HeldInputRoute RouteKey(const proto::InputKeyPayload& pkt, HeldInputRoute forced);
        HeldInputRoute RouteMouseButton(const proto::InputMouseButtonPayload& pkt, HeldInputRoute forced);

        void HandleKey(const proto::InputKeyPayload& pkt);
        void HandleMouseMove(const proto::InputMouseMovePayload& pkt);
        void HandleMouseButtonLocal(const proto::InputMouseButtonPayload& pkt);
        void HandleMouseWheel(const proto::InputMouseWheelPayload& pkt);
        void HandleUnicodeText(const uint8_t* data, size_t len);
        void HandleTouch(const uint8_t* data, size_t len);

        // Input-path diagnostics (fixes-v3): records one local SendInput attempt
        // (counting only). MaybeLogInjectSummary emits one INFO line per 500
        // attempts; failures additionally log at once (first + every 100th).
        void NoteInjectResult(bool ok, uint32_t err, uint64_t elapsedUs, uint16_t actionSeq, const char* what);
        void MaybeLogInjectSummary();

        RECT m_DisplayRect{0, 0, 1920, 1080};
        std::unique_ptr<HostTouchInjector> m_Touch;
        std::mutex m_RectMutex;
        std::atomic<bool> m_Enabled{true};
        std::atomic<bool> m_UseVirtualMouse{false};
        UsbIpVirtualDevices* m_VirtualDevices = nullptr;
        HDESK m_LastInputDesk = nullptr;
        int32_t m_WheelAccumX = 0;
        int32_t m_WheelAccumY = 0;
        bool m_LoggedFirstMove = false;

        // Input-path diagnostics (fixes-v3): counting only, no behavior change.
        // One injector lives per host session, so these counters are per-session
        // by construction. The per-event sequence is the actionSeq the control
        // side already stamped into the packet header (hdr->reserved); only the
        // packet type and the sequence are logged, never key/button identity
        // beyond the type. All counters are atomic; counting takes no lock.
        // "recv" = an input packet reached InjectPacket; "inject ok/fail" =
        // a local SendInput attempt reported > 0 / 0; "routed" = the packet left
        // through the SYSTEM agent pipe or a virtual HID device instead of a
        // local SendInput, so no Windows inject result exists for it.
        // Known deltas, by design: the host receive loop may call InjectPacket
        // twice for one press (replay-as-tap), and ReconcileHeldInput injects
        // stale releases without a received packet, so inject counts can exceed
        // recv counts by those amounts; truncated packets count as recv but
        // never reach an inject.
        std::atomic<uint64_t> m_InputRecvKey{0};
        std::atomic<uint64_t> m_InputRecvBtn{0};
        std::atomic<uint64_t> m_InputRecvWheel{0};
        std::atomic<uint64_t> m_InputRecvMove{0};
        std::atomic<uint64_t> m_InputRecvOther{0};
        std::atomic<uint16_t> m_LastRecvSeq{0};
        std::atomic<uint64_t> m_InputInjectOk{0};
        std::atomic<uint64_t> m_InputInjectFail{0};
        std::atomic<uint64_t> m_InputRoutedAgent{0};
        std::atomic<uint64_t> m_InputRoutedHid{0};
        std::atomic<uint64_t> m_InputInjectTotalUs{0};
        std::atomic<uint64_t> m_InputInjectAttempts{0};
        std::atomic<uint32_t> m_LastInjectErr{0};
        std::atomic<uint64_t> m_InputSummaryMark{0};

        bool m_AllowAgentForwarding = true;
        std::mutex m_AgentMutex;
        HANDLE m_AgentPipe = INVALID_HANDLE_VALUE;
        uint64_t m_LastAgentProbeMs = 0;
        std::atomic<bool> m_AgentRectDirty{true};
        bool m_LoggedAgentErr = false;

        struct HeldKey
        {
            HeldInputRoute route = HeldInputRoute::None;
            uint8_t isExtended = 0;
            uint16_t scanCode = 0;
        };

        mutable std::mutex m_HeldMutex;
        HeldInputRoute m_HeldButtons[8]{};
        HeldKey m_HeldKeys[256]{};
    };
}
