#include "HostInputInjector.h"
#include "HostSystemAgent.h"
#include "DriverSetupHelper.h"
#include "UsbIpVirtualDevices.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <vector>

namespace osmium
{
    HostInputInjector::HostInputInjector(bool allowAgentForwarding)
        : m_AllowAgentForwarding(allowAgentForwarding)
    {
    }

    HostInputInjector::~HostInputInjector()
    {
        {
            std::lock_guard<std::mutex> lock(m_AgentMutex);
            CloseAgentPipeLocked();
        }
        if (m_LastInputDesk)
        {
            CloseDesktop(m_LastInputDesk);
            m_LastInputDesk = nullptr;
        }
    }

    void HostInputInjector::SetTargetDisplayRect(RECT rect)
    {
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            m_DisplayRect = rect;
            if (m_Touch) m_Touch->SetTargetDisplayRect(rect);
        }
        m_AgentRectDirty.store(true);
    }

    bool HostInputInjector::WillUseVirtualMouse(const uint8_t* data, size_t len) const
    {
        if (!m_UseVirtualMouse.load() || !m_VirtualDevices || !m_VirtualDevices->HasActiveHidConsumer())
        {
            return false;
        }
        if (!data || len < sizeof(proto::AppPacketHeader))
        {
            return false;
        }

        const auto* hdr = reinterpret_cast<const proto::AppPacketHeader*>(data);
        switch (static_cast<proto::AppPacketType>(hdr->type))
        {
        case proto::AppPacketType::InputMouseMove:
            if (len >= sizeof(proto::InputMouseMovePayload))
            {
                const auto* pkt = reinterpret_cast<const proto::InputMouseMovePayload*>(data);
                return !pkt->isAbsolute;
            }
            return false;
        case proto::AppPacketType::InputMouseButton:
            return len >= sizeof(proto::InputMouseButtonPayload);
        case proto::AppPacketType::InputMouseWheel:
            return len >= sizeof(proto::InputMouseWheelPayload);
        default:
            return false;
        }
    }

    void HostInputInjector::CloseAgentPipeLocked()
    {
        if (m_AgentPipe != INVALID_HANDLE_VALUE)
        {
            CloseHandle(m_AgentPipe);
            m_AgentPipe = INVALID_HANDLE_VALUE;
        }
    }

    bool HostInputInjector::EnsureAgentConnectedLocked()
    {
        if (!m_AllowAgentForwarding)
        {
            return false;
        }

        static const bool s_RunningAsSystem = DriverSetupHelper::IsRunningAsSystem();
        if (s_RunningAsSystem)
        {
            return false;
        }

        if (m_AgentPipe != INVALID_HANDLE_VALUE)
        {
            return true;
        }

        const uint64_t nowMs = NowMillis();
        if (m_LastAgentProbeMs != 0 && (nowMs - m_LastAgentProbeMs) < 1500)
        {
            return false;
        }
        m_LastAgentProbeMs = nowMs;

        DWORD mySid = 0;
        if (!ProcessIdToSessionId(GetCurrentProcessId(), &mySid))
        {
            return false;
        }

        std::wstring pipeName = HostSystemAgent::GetInputAgentPipeName(mySid);
        auto tryOpenPipe = [&]() -> HANDLE
        {
            HANDLE h = CreateFileW(
                pipeName.c_str(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                nullptr,
                OPEN_EXISTING,
                0,
                nullptr);
            if (h == INVALID_HANDLE_VALUE && GetLastError() == ERROR_PIPE_BUSY)
            {
                if (WaitNamedPipeW(pipeName.c_str(), 150))
                {
                    h = CreateFileW(
                        pipeName.c_str(),
                        GENERIC_READ | GENERIC_WRITE,
                        0,
                        nullptr,
                        OPEN_EXISTING,
                        0,
                        nullptr);
                }
            }
            return h;
        };

        HANDLE h = tryOpenPipe();
        if (h == INVALID_HANDLE_VALUE)
        {
            if (HostSystemAgent::RequestServiceEnsureInputAgent(1500))
            {
                h = tryOpenPipe();
            }
        }

        if (h == INVALID_HANDLE_VALUE)
        {
            return false;
        }

        DWORD mode = PIPE_READMODE_MESSAGE;
        SetNamedPipeHandleState(h, &mode, nullptr, nullptr);
        m_AgentPipe = h;
        m_AgentRectDirty.store(true);
        m_LoggedAgentErr = false;
        OSM_LOG_INFO("HostInputInjector connected to SYSTEM input agent (session=%lu)", mySid);
        return true;
    }

    bool HostInputInjector::SendAgentMessageLocked(AgentInputOp op, const void* payload, size_t payloadLen)
    {
        if (m_AgentPipe == INVALID_HANDLE_VALUE || payloadLen > 65536)
        {
            return false;
        }

        const size_t totalLen = sizeof(AgentInputMsgHeader) + payloadLen;
        AgentInputMsgHeader hdr{};
        hdr.magic = kAgentInputMagic;
        hdr.op = static_cast<uint8_t>(op);
        hdr.payloadLen = static_cast<uint32_t>(payloadLen);

        uint8_t stackBuf[512];
        std::vector<uint8_t> heapBuf;
        uint8_t* buf = stackBuf;
        if (totalLen > sizeof(stackBuf))
        {
            heapBuf.resize(totalLen);
            buf = heapBuf.data();
        }

        memcpy(buf, &hdr, sizeof(hdr));
        if (payloadLen > 0 && payload)
        {
            memcpy(buf + sizeof(hdr), payload, payloadLen);
        }

        DWORD written = 0;
        BOOL ok = WriteFile(m_AgentPipe, buf, static_cast<DWORD>(totalLen), &written, nullptr);
        if (!ok || written != static_cast<DWORD>(totalLen))
        {
            DWORD err = GetLastError();
            CloseAgentPipeLocked();
            if (!m_LoggedAgentErr)
            {
                m_LoggedAgentErr = true;
                OSM_LOG_WARN("HostInputInjector write to SYSTEM input agent failed (err=%lu), falling back locally",
                             err);
            }
            const uint64_t nowMs = NowMillis();
            m_LastAgentProbeMs = (nowMs > 1200) ? (nowMs - 1200) : 0;
            return false;
        }
        return true;
    }

    bool HostInputInjector::TryForwardPacketToAgent(const uint8_t* data, size_t len)
    {
        std::lock_guard<std::mutex> lock(m_AgentMutex);
        if (!EnsureAgentConnectedLocked())
        {
            return false;
        }

        if (m_AgentRectDirty.exchange(false))
        {
            RECT rect{};
            {
                std::lock_guard<std::mutex> rlock(m_RectMutex);
                rect = m_DisplayRect;
            }
            if (!SendAgentMessageLocked(AgentInputOp::SetDisplayRect, &rect, sizeof(rect)))
            {
                m_AgentRectDirty.store(true);
                return false;
            }
        }

        return SendAgentMessageLocked(AgentInputOp::InjectPacket, data, len);
    }

    bool HostInputInjector::TryForwardReleaseAllToAgent()
    {
        std::lock_guard<std::mutex> lock(m_AgentMutex);
        if (!EnsureAgentConnectedLocked())
        {
            return false;
        }
        return SendAgentMessageLocked(AgentInputOp::ReleaseAllInputs, nullptr, 0);
    }

    void HostInputInjector::InjectPacket(const uint8_t* data, size_t len)
    {
        if (!m_Enabled.load() || !data || len < sizeof(proto::AppPacketHeader)) return;

        const auto* hdr = reinterpret_cast<const proto::AppPacketHeader*>(data);
        const auto pktType = static_cast<proto::AppPacketType>(hdr->type);
        const bool isInputPkt =
            pktType == proto::AppPacketType::InputKey ||
            pktType == proto::AppPacketType::InputMouseMove ||
            pktType == proto::AppPacketType::InputMouseButton ||
            pktType == proto::AppPacketType::InputMouseWheel ||
            pktType == proto::AppPacketType::InputUnicodeText ||
            pktType == proto::AppPacketType::InputTouch;

        if (!isInputPkt) return;

        // Input-path diagnostics (fixes-v3): counting only. The sequence is
        // hdr->reserved, the actionSeq stamped by the control side.
        m_LastRecvSeq.store(hdr->reserved, std::memory_order_relaxed);
        switch (pktType)
        {
        case proto::AppPacketType::InputKey:
            m_InputRecvKey.fetch_add(1, std::memory_order_relaxed);
            break;
        case proto::AppPacketType::InputMouseMove:
            m_InputRecvMove.fetch_add(1, std::memory_order_relaxed);
            break;
        case proto::AppPacketType::InputMouseButton:
            m_InputRecvBtn.fetch_add(1, std::memory_order_relaxed);
            break;
        case proto::AppPacketType::InputMouseWheel:
            m_InputRecvWheel.fetch_add(1, std::memory_order_relaxed);
            break;
        default:
            m_InputRecvOther.fetch_add(1, std::memory_order_relaxed);
            break;
        }

        if (pktType == proto::AppPacketType::InputKey && len >= sizeof(proto::InputKeyPayload))
        {
            InjectKey(*reinterpret_cast<const proto::InputKeyPayload*>(data));
            return;
        }
        if (pktType == proto::AppPacketType::InputMouseButton && len >= sizeof(proto::InputMouseButtonPayload))
        {
            InjectMouseButton(*reinterpret_cast<const proto::InputMouseButtonPayload*>(data));
            return;
        }

        if (m_AllowAgentForwarding && !WillUseVirtualMouse(data, len))
        {
            if (TryForwardPacketToAgent(data, len))
            {
                return;
            }
        }

        switch (pktType)
        {
        case proto::AppPacketType::InputMouseMove:
            if (len >= sizeof(proto::InputMouseMovePayload))
            {
                HandleMouseMove(*reinterpret_cast<const proto::InputMouseMovePayload*>(data));
            }
            break;
        case proto::AppPacketType::InputMouseWheel:
            if (len >= sizeof(proto::InputMouseWheelPayload))
            {
                HandleMouseWheel(*reinterpret_cast<const proto::InputMouseWheelPayload*>(data));
            }
            break;
        case proto::AppPacketType::InputUnicodeText:
            HandleUnicodeText(data, len);
            break;
        case proto::AppPacketType::InputTouch:
            HandleTouch(data, len);
            break;
        default:
            break;
        }
    }

    namespace
    {
        uint8_t HidButtonBit(uint8_t button)
        {
            switch (button)
            {
            case 1: return 0x01;
            case 3: return 0x02;
            case 2: return 0x04;
            case 4: return 0x08;
            case 5: return 0x10;
            default: return 0;
            }
        }
    }

    HeldInputRoute HostInputInjector::RouteMouseButton(const proto::InputMouseButtonPayload& pkt,
                                                       HeldInputRoute forced)
    {
        const uint8_t hidBit = HidButtonBit(pkt.button);
        const bool useHid = (forced == HeldInputRoute::None)
                                ? (m_UseVirtualMouse.load() && m_VirtualDevices &&
                                    m_VirtualDevices->HasActiveHidConsumer())
                                : (forced == HeldInputRoute::VirtualHid);
        if (useHid && hidBit != 0 && m_VirtualDevices)
        {
            m_VirtualDevices->PushMouseButton(hidBit, pkt.isDown != 0);
            m_InputRoutedHid.fetch_add(1, std::memory_order_relaxed);
            return HeldInputRoute::VirtualHid;
        }
        if (forced != HeldInputRoute::Local && m_AllowAgentForwarding &&
            TryForwardPacketToAgent(reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)))
        {
            m_InputRoutedAgent.fetch_add(1, std::memory_order_relaxed);
            return HeldInputRoute::Agent;
        }
        HandleMouseButtonLocal(pkt);
        return HeldInputRoute::Local;
    }

    HeldInputRoute HostInputInjector::RouteKey(const proto::InputKeyPayload& pkt, HeldInputRoute forced)
    {
        if (forced != HeldInputRoute::Local && m_AllowAgentForwarding &&
            TryForwardPacketToAgent(reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)))
        {
            m_InputRoutedAgent.fetch_add(1, std::memory_order_relaxed);
            return HeldInputRoute::Agent;
        }
        HandleKey(pkt);
        return HeldInputRoute::Local;
    }

    void HostInputInjector::InjectMouseButton(const proto::InputMouseButtonPayload& pkt)
    {
        const int idx = static_cast<int>(pkt.button) - 1;
        if (idx < 0 || idx >= 8)
        {
            RouteMouseButton(pkt, HeldInputRoute::None);
            return;
        }
        if (pkt.isDown)
        {
            const HeldInputRoute route = RouteMouseButton(pkt, HeldInputRoute::None);
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            m_HeldButtons[idx] = route;
            return;
        }
        HeldInputRoute held = HeldInputRoute::None;
        {
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            held = m_HeldButtons[idx];
            m_HeldButtons[idx] = HeldInputRoute::None;
        }
        // Nothing we pressed: a duplicate/late release (already reconciled) or a button the local
        // host user is holding; injecting it would only produce a stray button-up.
        if (held == HeldInputRoute::None) return;
        RouteMouseButton(pkt, held);
    }

    void HostInputInjector::InjectKey(const proto::InputKeyPayload& pkt)
    {
        if (pkt.vkCode >= 256)
        {
            RouteKey(pkt, HeldInputRoute::None);
            return;
        }
        if (pkt.isDown)
        {
            const HeldInputRoute route = RouteKey(pkt, HeldInputRoute::None);
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            m_HeldKeys[pkt.vkCode] = {route, pkt.isExtended, pkt.scanCode};
            return;
        }
        HeldInputRoute held = HeldInputRoute::None;
        {
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            held = m_HeldKeys[pkt.vkCode].route;
            m_HeldKeys[pkt.vkCode] = {};
        }
        if (held == HeldInputRoute::None) return;
        RouteKey(pkt, held);
    }

    void HostInputInjector::ReconcileHeldInput(uint8_t heldButtons, const uint8_t* heldKeys32)
    {
        HeldInputRoute buttons[8]{};
        HeldKey keys[256]{};
        bool any = false;
        {
            std::lock_guard<std::mutex> lock(m_HeldMutex);
            for (int i = 0; i < 8; ++i)
            {
                if (m_HeldButtons[i] != HeldInputRoute::None && (heldButtons & (1U << i)) == 0)
                {
                    buttons[i] = m_HeldButtons[i];
                    m_HeldButtons[i] = HeldInputRoute::None;
                    any = true;
                }
            }
            for (int vk = 0; vk < 256; ++vk)
            {
                const bool clientHeld = heldKeys32 && (heldKeys32[vk >> 3] & (1U << (vk & 7))) != 0;
                if (m_HeldKeys[vk].route != HeldInputRoute::None && !clientHeld)
                {
                    keys[vk] = m_HeldKeys[vk];
                    m_HeldKeys[vk] = {};
                    any = true;
                }
            }
        }
        if (!any) return;

        for (int i = 0; i < 8; ++i)
        {
            if (buttons[i] == HeldInputRoute::None) continue;
            proto::InputMouseButtonPayload up{};
            up.hdr.type = static_cast<uint8_t>(proto::AppPacketType::InputMouseButton);
            up.button = static_cast<uint8_t>(i + 1);
            up.isDown = 0;
            RouteMouseButton(up, buttons[i]);
            OSM_LOG_INFO("HostInputInjector released stale mouse button %d (route=%d)", i + 1,
                         static_cast<int>(buttons[i]));
        }
        for (int vk = 0; vk < 256; ++vk)
        {
            if (keys[vk].route == HeldInputRoute::None) continue;
            proto::InputKeyPayload up{};
            up.hdr.type = static_cast<uint8_t>(proto::AppPacketType::InputKey);
            up.vkCode = static_cast<uint16_t>(vk);
            up.scanCode = keys[vk].scanCode;
            up.isExtended = keys[vk].isExtended;
            up.isDown = 0;
            RouteKey(up, keys[vk].route);
            OSM_LOG_INFO("HostInputInjector released stale key vk=0x%02X (route=%d)", vk,
                         static_cast<int>(keys[vk].route));
        }
    }

    void HostInputInjector::ReleaseHeldInput()
    {
        ReconcileHeldInput(0, nullptr);
    }

    bool HostInputInjector::HasHeldInput() const
    {
        std::lock_guard<std::mutex> lock(m_HeldMutex);
        for (const auto route : m_HeldButtons)
        {
            if (route != HeldInputRoute::None) return true;
        }
        for (const auto& key : m_HeldKeys)
        {
            if (key.route != HeldInputRoute::None) return true;
        }
        return false;
    }

    void HostInputInjector::ReleaseAllInputs()
    {
        ReleaseHeldInput();
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            if (m_Touch) m_Touch->ReleaseAll();
        }

        if (m_AllowAgentForwarding && TryForwardReleaseAllToAgent())
        {
            if (m_LastInputDesk)
            {
                CloseDesktop(m_LastInputDesk);
                m_LastInputDesk = nullptr;
            }
            return;
        }

        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        const WORD modifiers[] = {VK_LCONTROL, VK_RCONTROL, VK_LSHIFT, VK_RSHIFT, VK_LMENU, VK_RMENU, VK_LWIN, VK_RWIN};
        for (WORD vk : modifiers)
        {
            if (GetAsyncKeyState(vk) & 0x8000)
            {
                INPUT in{};
                in.type = INPUT_KEYBOARD;
                in.ki.wVk = vk;
                in.ki.dwFlags = KEYEVENTF_KEYUP | ((vk == VK_RCONTROL || vk == VK_RMENU || vk == VK_LWIN || vk ==
                                                       VK_RWIN)
                                                       ? KEYEVENTF_EXTENDEDKEY
                                                       : 0);
                SendInput(1, &in, sizeof(INPUT));
            }
        }
        if (m_LastInputDesk)
        {
            CloseDesktop(m_LastInputDesk);
            m_LastInputDesk = nullptr;
        }
    }

    namespace
    {
        UINT SendInputWithDesktopRetry(INPUT& input, HDESK* lastDesk)
        {
            UINT sent = SendInput(1, &input, sizeof(INPUT));
            if (sent == 0)
            {
                if (lastDesk && *lastDesk)
                {
                    CloseDesktop(*lastDesk);
                    *lastDesk = nullptr;
                }
                HostSystemAgent::SyncThreadDesktopToInput(lastDesk);
                sent = SendInput(1, &input, sizeof(INPUT));
            }
            return sent;
        }
    }

    void HostInputInjector::NoteInjectResult(bool ok, uint32_t err, uint64_t elapsedUs, uint16_t actionSeq,
                                             const char* what)
    {
        m_InputInjectAttempts.fetch_add(1, std::memory_order_relaxed);
        m_InputInjectTotalUs.fetch_add(elapsedUs, std::memory_order_relaxed);
        if (ok)
        {
            m_InputInjectOk.fetch_add(1, std::memory_order_relaxed);
        }
        else
        {
            const uint64_t failNo = m_InputInjectFail.fetch_add(1, std::memory_order_relaxed) + 1;
            m_LastInjectErr.store(err, std::memory_order_relaxed);
            if (failNo == 1 || (failNo % 100ULL) == 0)
            {
                OSM_LOG_WARN("[InputDiag host] SendInput(%s) FAILED (failNo=%llu actionSeq=%u err=%lu ok=%llu fail=%llu)",
                             what,
                             static_cast<unsigned long long>(failNo),
                             static_cast<unsigned>(actionSeq),
                             static_cast<unsigned long>(err),
                             static_cast<unsigned long long>(m_InputInjectOk.load(std::memory_order_relaxed)),
                             static_cast<unsigned long long>(failNo));
            }
        }
        MaybeLogInjectSummary();
    }

    void HostInputInjector::MaybeLogInjectSummary()
    {
        const uint64_t total = m_InputInjectAttempts.load(std::memory_order_relaxed);
        uint64_t mark = m_InputSummaryMark.load(std::memory_order_relaxed);
        if (total - mark < 500) return;
        if (!m_InputSummaryMark.compare_exchange_strong(mark, total, std::memory_order_relaxed)) return;
        const uint64_t avgUs = total == 0
                                   ? 0
                                   : m_InputInjectTotalUs.load(std::memory_order_relaxed) / total;
        OSM_LOG_INFO("[InputDiag host] recvKey=%llu recvBtn=%llu recvWheel=%llu recvMove=%llu recvOther=%llu lastSeq=%u injectOk=%llu injectFail=%llu routedAgent=%llu routedHid=%llu avgInjectUs=%llu lastErr=%lu",
                     static_cast<unsigned long long>(m_InputRecvKey.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputRecvBtn.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputRecvWheel.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputRecvMove.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputRecvOther.load(std::memory_order_relaxed)),
                     static_cast<unsigned>(m_LastRecvSeq.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputInjectOk.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputInjectFail.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputRoutedAgent.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(m_InputRoutedHid.load(std::memory_order_relaxed)),
                     static_cast<unsigned long long>(avgUs),
                     static_cast<unsigned long>(m_LastInjectErr.load(std::memory_order_relaxed)));
    }

    void HostInputInjector::HandleKey(const proto::InputKeyPayload& pkt)
    {
        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        INPUT input{};
        input.type = INPUT_KEYBOARD;
        input.ki.wVk = pkt.vkCode;
        input.ki.wScan = pkt.scanCode;
        if (pkt.scanCode == 0 && pkt.vkCode != 0)
        {
            input.ki.wScan = static_cast<WORD>(MapVirtualKeyW(pkt.vkCode, MAPVK_VK_TO_VSC));
        }
        DWORD flags = 0;
        if (!pkt.isDown) flags |= KEYEVENTF_KEYUP;
        if (pkt.isExtended) flags |= KEYEVENTF_EXTENDEDKEY;
        input.ki.dwFlags = flags;
        // Input-path diagnostics (fixes-v3): counting only. GetLastError is
        // read immediately after the call, before anything else can reset it.
        const uint64_t t0Us = NowMicros();
        const UINT sent = SendInputWithDesktopRetry(input, &m_LastInputDesk);
        const DWORD err = (sent == 0) ? GetLastError() : 0;
        NoteInjectResult(sent != 0, err, NowMicros() - t0Us, pkt.hdr.reserved, "key");
    }

    void HostInputInjector::HandleMouseMove(const proto::InputMouseMovePayload& pkt)
    {
        if (m_UseVirtualMouse.load() && !pkt.isAbsolute && m_VirtualDevices && m_VirtualDevices->HasActiveHidConsumer())
        {
            int32_t dx = static_cast<int32_t>(std::lround(pkt.xOrDeltaX));
            int32_t dy = static_cast<int32_t>(std::lround(pkt.yOrDeltaY));
            if (dx != 0 || dy != 0)
            {
                m_VirtualDevices->PushMouseDelta(
                    static_cast<int16_t>(std::clamp(dx, -32767, 32767)),
                    static_cast<int16_t>(std::clamp(dy, -32767, 32767)));
                m_InputRoutedHid.fetch_add(1, std::memory_order_relaxed);
            }
            return;
        }

        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        INPUT input{};
        input.type = INPUT_MOUSE;
        double targetScreenX = 0.0;
        double targetScreenY = 0.0;

        if (pkt.isAbsolute)
        {
            RECT disp{};
            {
                std::lock_guard<std::mutex> lock(m_RectMutex);
                disp = m_DisplayRect;
            }
            int dispW = std::max(1L, disp.right - disp.left);
            int dispH = std::max(1L, disp.bottom - disp.top);
            int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
            int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
            int vw = std::max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
            int vh = std::max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));

            double nx = std::clamp(static_cast<double>(pkt.xOrDeltaX), 0.0, 1.0);
            double ny = std::clamp(static_cast<double>(pkt.yOrDeltaY), 0.0, 1.0);

            targetScreenX = disp.left + nx * static_cast<double>(std::max(1, dispW - 1));
            targetScreenY = disp.top + ny * static_cast<double>(std::max(1, dispH - 1));

            const bool multiMon = (vx != 0 || vy != 0 || vw != dispW || vh != dispH || disp.left != 0 || disp.top != 0);
            if (multiMon)
            {
                LONG absX = static_cast<LONG>(std::lround(
                    ((targetScreenX - vx) * 65535.0) / static_cast<double>(std::max(1, vw - 1))));
                LONG absY = static_cast<LONG>(std::lround(
                    ((targetScreenY - vy) * 65535.0) / static_cast<double>(std::max(1, vh - 1))));
                input.mi.dx = std::clamp(absX, 0L, 65535L);
                input.mi.dy = std::clamp(absY, 0L, 65535L);
                input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
            }
            else
            {
                LONG absX = static_cast<LONG>(std::lround(
                    (targetScreenX * 65535.0) / static_cast<double>(std::max(1, dispW - 1))));
                LONG absY = static_cast<LONG>(std::lround(
                    (targetScreenY * 65535.0) / static_cast<double>(std::max(1, dispH - 1))));
                input.mi.dx = std::clamp(absX, 0L, 65535L);
                input.mi.dy = std::clamp(absY, 0L, 65535L);
                input.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE;
            }
        }
        else
        {
            input.mi.dx = static_cast<LONG>(std::lround(pkt.xOrDeltaX));
            input.mi.dy = static_cast<LONG>(std::lround(pkt.yOrDeltaY));
            input.mi.dwFlags = MOUSEEVENTF_MOVE;
        }

        // Input-path diagnostics (fixes-v3): counting only. The SetCursorPos
        // fallback below is unchanged; a failed SendInput still counts as fail
        // even when the fallback moves the cursor.
        const uint64_t t0Us = NowMicros();
        UINT sent = SendInput(1, &input, sizeof(INPUT));
        const DWORD err = (sent == 0) ? GetLastError() : 0;
        NoteInjectResult(sent != 0, err, NowMicros() - t0Us, pkt.hdr.reserved, "move");
        if (sent == 0)
        {
            if (pkt.isAbsolute)
            {
                SetCursorPos(static_cast<int>(std::lround(targetScreenX)),
                             static_cast<int>(std::lround(targetScreenY)));
            }
        }
        else if (!m_LoggedFirstMove)
        {
            m_LoggedFirstMove = true;
            OSM_LOG_INFO("Host mouse input active (abs=%d)", pkt.isAbsolute ? 1 : 0);
        }
    }

    void HostInputInjector::HandleMouseButtonLocal(const proto::InputMouseButtonPayload& pkt)
    {
        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        INPUT input{};
        input.type = INPUT_MOUSE;

        switch (pkt.button)
        {
        case 1: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP;
            break;
        case 2: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP;
            break;
        case 3: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP;
            break;
        case 4: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
            input.mi.mouseData = XBUTTON1;
            break;
        case 5: input.mi.dwFlags = pkt.isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP;
            input.mi.mouseData = XBUTTON2;
            break;
        default: return;
        }

        // Input-path diagnostics (fixes-v3): counting only.
        const uint64_t t0Us = NowMicros();
        const UINT sent = SendInputWithDesktopRetry(input, &m_LastInputDesk);
        const DWORD err = (sent == 0) ? GetLastError() : 0;
        NoteInjectResult(sent != 0, err, NowMicros() - t0Us, pkt.hdr.reserved, "button");
    }

    void HostInputInjector::HandleMouseWheel(const proto::InputMouseWheelPayload& pkt)
    {
        if (m_UseVirtualMouse.load() && m_VirtualDevices && m_VirtualDevices->HasActiveHidConsumer())
        {
            m_WheelAccumY += static_cast<int32_t>(pkt.deltaY);
            int32_t stepsY = m_WheelAccumY / WHEEL_DELTA;
            m_WheelAccumY -= stepsY * WHEEL_DELTA;

            m_WheelAccumX += static_cast<int32_t>(pkt.deltaX);
            int32_t stepsX = m_WheelAccumX / WHEEL_DELTA;
            m_WheelAccumX -= stepsX * WHEEL_DELTA;

            if (stepsY != 0 || stepsX != 0)
            {
                m_VirtualDevices->PushMouseWheel(
                    static_cast<int8_t>(std::clamp<int32_t>(stepsY, -127, 127)),
                    static_cast<int8_t>(std::clamp<int32_t>(stepsX, -127, 127)));
                m_InputRoutedHid.fetch_add(1, std::memory_order_relaxed);
            }
            return;
        }

        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        if (pkt.deltaY != 0)
        {
            INPUT input{};
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = MOUSEEVENTF_WHEEL;
            input.mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(pkt.deltaY));
            const uint64_t t0Us = NowMicros();
            const UINT sent = SendInputWithDesktopRetry(input, &m_LastInputDesk);
            const DWORD err = (sent == 0) ? GetLastError() : 0;
            NoteInjectResult(sent != 0, err, NowMicros() - t0Us, pkt.hdr.reserved, "wheel");
        }
        if (pkt.deltaX != 0)
        {
            INPUT input{};
            input.type = INPUT_MOUSE;
            input.mi.dwFlags = MOUSEEVENTF_HWHEEL;
            input.mi.mouseData = static_cast<DWORD>(static_cast<int32_t>(pkt.deltaX));
            const uint64_t t0Us = NowMicros();
            const UINT sent = SendInputWithDesktopRetry(input, &m_LastInputDesk);
            const DWORD err = (sent == 0) ? GetLastError() : 0;
            NoteInjectResult(sent != 0, err, NowMicros() - t0Us, pkt.hdr.reserved, "wheel");
        }
    }

    void HostInputInjector::HandleUnicodeText(const uint8_t* data, size_t len)
    {
        if (len <= sizeof(proto::AppPacketHeader)) return;
        HostSystemAgent::SyncThreadDesktopToInput(&m_LastInputDesk);

        const char* utf8 = reinterpret_cast<const char*>(data + sizeof(proto::AppPacketHeader));
        int utf8Len = static_cast<int>(len - sizeof(proto::AppPacketHeader));

        int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8, utf8Len, nullptr, 0);
        if (wlen <= 0) return;
        std::wstring wide(static_cast<size_t>(wlen), L'\0');
        MultiByteToWideChar(CP_UTF8, 0, utf8, utf8Len, wide.data(), wlen);

        // The logon/lock-screen credential box drops VK_PACKET; type ASCII as real keys there.
        const bool secureDesktop = HostSystemAgent::IsInputDesktopSecure();
        const HKL layout = GetKeyboardLayout(0);
        std::vector<INPUT> inputs;
        inputs.reserve(wide.size() * 4);
        auto pushKey = [&](WORD vk, bool up)
        {
            INPUT in{};
            in.type = INPUT_KEYBOARD;
            in.ki.wVk = vk;
            in.ki.wScan = static_cast<WORD>(MapVirtualKeyExW(vk, MAPVK_VK_TO_VSC, layout));
            in.ki.dwFlags = up ? KEYEVENTF_KEYUP : 0;
            inputs.push_back(in);
        };

        for (wchar_t ch : wide)
        {
            const SHORT mapped = (secureDesktop && ch >= 0x20 && ch < 0x7F) ? VkKeyScanExW(ch, layout) : -1;
            // Only plain or Shift combinations; Ctrl/Alt variants would trigger shortcuts.
            if (mapped != -1 && (HIBYTE(mapped) & ~1) == 0)
            {
                const WORD vk = LOBYTE(mapped);
                const bool shift = (HIBYTE(mapped) & 1) != 0;
                if (shift) pushKey(VK_LSHIFT, false);
                pushKey(vk, false);
                pushKey(vk, true);
                if (shift) pushKey(VK_LSHIFT, true);
                continue;
            }

            INPUT down{};
            down.type = INPUT_KEYBOARD;
            down.ki.wScan = ch;
            down.ki.dwFlags = KEYEVENTF_UNICODE;
            inputs.push_back(down);

            INPUT up = down;
            up.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
            inputs.push_back(up);
        }

        if (!inputs.empty())
        {
            // Input-path diagnostics (fixes-v3): counting only. A batch that
            // inserts at least one event counts as ok; a partial batch is not
            // distinguished from a full one.
            const uint64_t t0Us = NowMicros();
            const UINT sent = SendInput(static_cast<UINT>(inputs.size()), inputs.data(), sizeof(INPUT));
            const DWORD err = (sent == 0) ? GetLastError() : 0;
            const auto* hdr = reinterpret_cast<const proto::AppPacketHeader*>(data);
            NoteInjectResult(sent != 0, err, NowMicros() - t0Us, hdr->reserved, "text");
        }
    }

    void HostInputInjector::HandleTouch(const uint8_t* data, size_t len)
    {
        HostTouchInjector* touch = nullptr;
        {
            std::lock_guard<std::mutex> lock(m_RectMutex);
            if (!m_Touch)
            {
                if (!HostTouchInjector::IsSupported()) return;
                m_Touch = std::make_unique<HostTouchInjector>();
                m_Touch->SetTargetDisplayRect(m_DisplayRect);
            }
            touch = m_Touch.get();
        }
        touch->Submit(data, len);
    }
}
