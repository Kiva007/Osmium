using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;
using Osmium.Core.Interop;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

public sealed class HostStatusDisplayDto
{
    [JsonPropertyName("index")]
    public int Index
    {
        get;
        set;
    }

    [JsonPropertyName("width")]
    public int Width
    {
        get;
        set;
    }

    [JsonPropertyName("height")]
    public int Height
    {
        get;
        set;
    }

    [JsonPropertyName("refreshRate")]
    public int RefreshRate
    {
        get;
        set;
    }

    [JsonPropertyName("isPrimary")]
    public bool IsPrimary
    {
        get;
        set;
    }

    [JsonPropertyName("name")]
    public string Name
    {
        get;
        set;
    } = string.Empty;

    [JsonPropertyName("deviceName")]
    public string DeviceName
    {
        get;
        set;
    } = string.Empty;
}

public sealed class HostSessionStatusDto
{
    [JsonPropertyName("activeDisplayIndex")]
    public int ActiveDisplayIndex
    {
        get;
        set;
    }

    [JsonPropertyName("nativeWidth")]
    public int NativeWidth
    {
        get;
        set;
    }

    [JsonPropertyName("nativeHeight")]
    public int NativeHeight
    {
        get;
        set;
    }

    [JsonPropertyName("streamWidth")]
    public int StreamWidth
    {
        get;
        set;
    }

    [JsonPropertyName("streamHeight")]
    public int StreamHeight
    {
        get;
        set;
    }

    [JsonPropertyName("fps")]
    public int Fps
    {
        get;
        set;
    }

    [JsonPropertyName("bitrateKbps")]
    public int BitrateKbps
    {
        get;
        set;
    }

    [JsonPropertyName("hostHdrEnabled")]
    public bool HostHdrEnabled
    {
        get;
        set;
    }

    [JsonPropertyName("hdr")]
    public bool Hdr
    {
        get;
        set;
    }

    [JsonPropertyName("yuv444")]
    public bool Yuv444
    {
        get;
        set;
    }

    [JsonPropertyName("mouseMode")]
    public int MouseMode
    {
        get;
        set;
    }

    [JsonPropertyName("virtualMouseEngaged")]
    public bool VirtualMouseEngaged
    {
        get;
        set;
    }

    [JsonPropertyName("virtualMouseHardware")]
    public bool VirtualMouseHardware
    {
        get;
        set;
    }

    [JsonPropertyName("smartFullscreenEngaged")]
    public bool SmartFullscreenEngaged
    {
        get;
        set;
    }

    [JsonPropertyName("virtualSpeakerActive")]
    public bool VirtualSpeakerActive
    {
        get;
        set;
    }

    [JsonPropertyName("virtualMicActive")]
    public bool VirtualMicActive
    {
        get;
        set;
    }

    [JsonPropertyName("screenLocked")]
    public bool ScreenLocked
    {
        get;
        set;
    }

    [JsonPropertyName("allowPrivacyScreen")]
    public bool AllowPrivacyScreen
    {
        get;
        set;
    }

    [JsonPropertyName("privacyScreenActive")]
    public bool PrivacyScreenActive
    {
        get;
        set;
    }

    [JsonPropertyName("hasUsbIpDriver")]
    public bool HasUsbIpDriver
    {
        get;
        set;
    }

    [JsonPropertyName("allowRemoteDriverMgmt")]
    public bool AllowRemoteDriverMgmt
    {
        get;
        set;
    } = true;

    [JsonPropertyName("lastAction")]
    public string LastAction
    {
        get;
        set;
    } = string.Empty;

    [JsonPropertyName("displays")]
    public List<HostStatusDisplayDto> Displays
    {
        get;
        set;
    } = [];
}

public sealed class RemoteSessionLaunchArgs
{
    public required IntPtr Transport
    {
        get;
        init;
    }

    public required string SessionId
    {
        get;
        init;
    }

    public required string TargetDeviceId
    {
        get;
        init;
    }

    public required string HostName
    {
        get;
        init;
    }

    public string TargetDeviceName
    {
        get;
        init;
    } = string.Empty;

    public required int TransportRoute
    {
        get;
        init;
    }

    public required string ActiveEndpoint
    {
        get;
        init;
    }

    public required string SignalingServerUrl
    {
        get;
        init;
    }

    public required string SignalingServerHost
    {
        get;
        init;
    }

    public required string SignalingServerIp
    {
        get;
        init;
    }

    public required OsmiumClientConfig InitialConfig
    {
        get;
        init;
    }

    public bool KcpEnabled
    {
        get;
        init;
    }

    public Action<IntPtr>? OnClientHandleReady
    {
        get;
        init;
    }
}

public sealed class HostSessionActiveInfo
{
    public required string SessionId
    {
        get;
        init;
    }

    public required string PeerDeviceId
    {
        get;
        init;
    }

    public required string PeerName
    {
        get;
        init;
    }

    public string? ControllerUserId
    {
        get;
        init;
    }

    public string ControllerDeviceName
    {
        get;
        init;
    } = string.Empty;

    public bool IsSameAccount
    {
        get;
        init;
    }

    public string ControllerDisplayName
    {
        get;
        init;
    } = string.Empty;

    public string HostDisplayName
    {
        get;
        init;
    } = string.Empty;

    public required string ActiveEndpoint
    {
        get;
        init;
    }

    public required int TransportRoute
    {
        get;
        init;
    }

    /// <summary>True when the session runs over LAN direct mode. Set from the handshake-time lanMode flag,
    /// not from the transport route value.</summary>
    public bool IsLan
    {
        get;
        init;
    }
}

public sealed partial class P2PCoordinator : IDisposable
{
    private readonly SettingsService _settings;
    private readonly SignalingClient _signaling;
    private readonly AccountService _account;
    private readonly LoggingService _log;

    private readonly object _hostLock = new();
    private IntPtr _activeHostHandle = IntPtr.Zero;
    private IntPtr _activeHostTransport = IntPtr.Zero;
    private IntPtr _activeHostAudioTransport = IntPtr.Zero;
    private CloudRelayTransport? _activeHostRelay;
    private CloudRelayTransport? _activeHostAudioRelay;
    private CancellationTokenSource? _activeHostAudioCts;
    private Task? _activeHostAudioTask;
    private WebRtcPeerTransport? _activeHostWebRtc;
    private string? _activeHostSessionId;
    private string? _activeHostPeerId;
    private volatile bool _hostSessionEstablished;
    private HostSessionActiveInfo? _pendingHostSessionInfo;
    private bool _pendingHostRefreshTempCode;
    private CancellationTokenSource? _hostConfirmTimeoutCts;
    // Last EncodedFrames value reported by the native host pipeline. Written by
    // the host stats callback, read by the confirm watchdog so a timeout can say
    // whether the capture pipeline ever produced a frame (commit-3 diagnostics).
    private long _lastHostEncodedFrames;

    // [FIXES-V5-LOCKSCREEN] session_end reason code the host sends when its
    // 15s confirm watchdog fires with zero encoded frames and the native
    // capture layer reports both DXGI interfaces E_ACCESSDENIED on a locked
    // session. A code, not display text: the controller maps it to the
    // localized message (MapPeerEndedReason) before showing it, so the wire
    // format never carries user-facing wording. The existing reason channel
    // (ISessionSignaling.SendSessionEndAsync reason) is reused unchanged --
    // no new message type, no protocol change.
    private const string HostLockedNoCaptureReason = "HOST_LOCKED_NO_CAPTURE";

    private readonly object _clientLock = new();
    private string? _activeClientSessionId;
    private bool _activeClientLanMode;
    private string? _activeClientTargetId;
    private bool _peerEndedClientSession;
    private string? _lastPeerEndedReason;
    private bool _activeClientSessionEstablished;
    private bool _activeClientDirectRoute;
    private int _activeClientSessionCount;
    private long _connectCooldownUntilTickMs;
    private readonly ReaderWriterLockSlim _hostNativeHandleLock = new(LockRecursionPolicy.NoRecursion);

    private OsmiumHostStatsDelegate? _hostStatsDelegate;
    private OsmiumHostEndedDelegate? _hostEndedDelegate;
    private OsmiumHostDriverConfirmDelegate? _hostDriverConfirmDelegate;
    private OsmiumAuxDataDelegate? _hostAuxDataDelegate;
    private AuxTransferChannel? _hostAuxChannel;
    private CancellationTokenSource? _hostClipboardWatchCts;
    private volatile bool _hostViewOnlySession;
    private volatile bool _hostRemoteSharedClipboardEnabled;
    private volatile bool _hostRemoteFileTransferEnabled;
    private volatile int _hostRemoteFileTransferDirection;
    private volatile int _hostRemoteMaxFileTransferMb = 256;
    private volatile int _hostRemoteMaxClipboardMb = 16;
    private long _lastHostWrittenClipboardSeq = -1;
    private OsmiumClientStartedDelegate? _clientStartedDelegate;
    private OsmiumClientStatsDelegate? _clientStatsDelegate;
    private OsmiumClientEndedDelegate? _clientEndedDelegate;

    public Func<IncomingConnectEventArgs, Task<bool>>? ConfirmIncomingConnectionAsync
    {
        get;
        set;
    }

    public Func<bool, string, Task<bool>>? ConfirmDriverActionAsync
    {
        get;
        set;
    }

    public Func<RemoteSessionLaunchArgs, Task>? LaunchRemoteSessionAsync
    {
        get;
        set;
    }

    public Func<AccountChallengeInfo, Task<bool>>? SolveRemoteCaptchaAsync
    {
        get;
        set;
    }

    public Func<string, object[], string>? Localizer
    {
        get;
        set;
    }

    // [FIXES-V5-LOCKSCREEN] Maps a peer session_end reason to display text.
    // Only the lock code is translated; every other reason passes through
    // verbatim, so established behaviour for all other end reasons is
    // unchanged. The empty-reason default below is the pre-existing text
    // from OnSignalingSessionEnded, moved here so both call sites share it.
    private string MapPeerEndedReason(string? reason)
    {
        if (string.Equals(reason, HostLockedNoCaptureReason, StringComparison.Ordinal))
        {
            return Tr("Conn_HostLockedNoCapture",
                "The host is locked, so nothing can be captured right now. Please unlock it and reconnect.");
        }

        return string.IsNullOrWhiteSpace(reason) ? "Host ended the session" : reason;
    }

    private string Tr(string key, string fallback, params object[] args)
    {
        if (Localizer != null)
        {
            string res = Localizer(key, args);
            if (!string.IsNullOrEmpty(res) && res != key) return res;
        }

        return args.Length > 0 ? string.Format(fallback, args) : fallback;
    }

    public event Action<HostSessionActiveInfo>? HostSessionStarted;
    public event Action<OsmiumHostStats>? HostStatsUpdated;
    public event Action<string>? HostSessionEnded;

    public event Action<string>? ClientStageUpdated;
    public event Action? ClientStreamStarted;
    public event Action<string, long>? ClientSessionEstablished;
    public event Action<OsmiumClientStats>? ClientStatsUpdated;
    public event Action<string>? ClientSessionEnded;
    public event Action<int>? ConnectCooldownChanged;
    public event Action? RemoteSessionStateChanged;

    public bool HasActiveHostPipeline => _activeHostHandle != IntPtr.Zero;
    public bool IsHostStreaming => _activeHostHandle != IntPtr.Zero && _hostSessionEstablished;
    public bool IsHostViewOnly => _hostViewOnlySession;
    public bool IsClientSessionActive => Volatile.Read(ref _activeClientSessionCount) > 0;

    /// <summary>True while this machine is controlling a peer over cloud signaling (not LAN). The UI layer
    /// uses this to ask before switching to LAN-only mode mid-session.</summary>
    public bool IsCloudClientSessionActive
    {
        get
        {
            lock (_clientLock)
            {
                return Volatile.Read(ref _activeClientSessionCount) > 0 && !_activeClientLanMode;
            }
        }
    }

    /// <summary>True while this machine is being controlled over cloud signaling (not LAN).</summary>
    public bool IsCloudHostSessionActive => IsHostStreaming && ActiveHostSessionInfo is { IsLan: false };

    /// <summary>True while any cloud remote-control session (client or host) is active.</summary>
    public bool IsCloudSessionActive => IsCloudClientSessionActive || IsCloudHostSessionActive;
    public bool IsAnyRemoteSessionActive => IsHostStreaming || IsClientSessionActive;
    public bool EffectiveAllowRemoteControl => _settings.Settings.AllowRemoteControl && !IsClientSessionActive;

    public bool IsClientSessionEstablished(string sessionId)
    {
        lock (_clientLock)
        {
            return _activeClientSessionEstablished &&
                   string.Equals(_activeClientSessionId, sessionId, StringComparison.Ordinal);
        }
    }

    public Task ConfirmClientSessionAsync(string sessionId)
        => SendSessionConfirmForSessionAsync(sessionId);

    public DateTimeOffset? HostSessionStartedAtUtc
    {
        get;
        private set;
    }

    public HostSessionActiveInfo? ActiveHostSessionInfo
    {
        get;
        private set;
    }

    public int RemainingConnectCooldownMs
    {
        get
        {
            long until = Interlocked.Read(ref _connectCooldownUntilTickMs);
            if (until <= 0) return 0;
            long remaining = until - Environment.TickCount64;
            return remaining > 0 ? (int)Math.Min(int.MaxValue, remaining) : 0;
        }
    }

    public P2PCoordinator(SettingsService settings, SignalingClient signaling, AccountService account,
        LoggingService log)
    {
        _settings = settings;
        _signaling = signaling;
        _account = account;
        _log = log;

        _signaling.IncomingConnect += OnIncomingConnect;
        _signaling.SessionEnded += OnSignalingSessionEnded;
        _signaling.SessionEstablishedReceived += OnSignalingSessionEstablished;
        _signaling.ConnectCooldownUpdated += OnSignalingConnectCooldownUpdated;
    }

    public async Task ForceDisconnectAccountDeviceAsync(string targetHostDeviceId)
    {
        string norm = DeviceIdentity.NormalizeDeviceId(targetHostDeviceId);
        await _signaling.SendAccountForceDisconnectAsync(norm);
        if (norm == _settings.Identity.DeviceId && HasActiveHostPipeline)
        {
            StopHostSession();
        }
    }

    public async Task BlacklistControllerOnDeviceAsync(string targetHostDeviceId)
    {
        string norm = DeviceIdentity.NormalizeDeviceId(targetHostDeviceId);
        await _signaling.SendAccountBlacklistUserAsync(norm);
        if (norm == _settings.Identity.DeviceId && HasActiveHostPipeline)
        {
            StopHostSession();
        }
    }

    private void OnSignalingConnectCooldownUpdated(int remainingMs, string reason)
    {
        if (remainingMs <= 0)
        {
            if (string.Equals(reason, "REGISTERED", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(reason, "CLEARED", StringComparison.OrdinalIgnoreCase))
            {
                Interlocked.Exchange(ref _connectCooldownUntilTickMs, 0);
                ConnectCooldownChanged?.Invoke(0);
            }

            return;
        }

        long until = Environment.TickCount64 + remainingMs;
        Interlocked.Exchange(ref _connectCooldownUntilTickMs, until);
        _log.Info($"Server granted controller connect cooldown: {remainingMs}ms ({reason})");
        ConnectCooldownChanged?.Invoke(remainingMs);
    }

    // Bound for the detached LAN session_end close step below (rework-4):
    // 1s, matching LanSignalingChannel.SessionEndSendTimeout. The wait only
    // stops awaiting the send; it never cancels it.
    private static readonly TimeSpan LanSessionEndCloseWait = TimeSpan.FromSeconds(1);

    /// <summary>
    /// Detached, time-limited LAN session_end close step (rework-4, per Dot
    /// review of commit 4). The channel is captured by the caller before any
    /// await, so the outer finally's _lanChannels.TryRemove can never take
    /// it away mid-send; the send runs on the thread pool with no token, so
    /// no continuation waits on the UI thread or on a native recv/render
    /// join, and no outer cancellation can reach it. The send itself is
    /// capped at 1s inside LanSignalingChannel; this wait only stops
    /// awaiting it. Never throws: a timeout is a Warn inside the channel,
    /// any other failure is logged here. The peer is going away anyway.
    /// </summary>
    private async Task SendLanSessionEndDetachedAsync(
        ISessionSignaling lanChannel,
        string sessionId,
        string targetDeviceId,
        string reason,
        string? role = null,
        bool failed = false)
    {
        var sendTask = Task.Run(async () =>
        {
            try
            {
                await lanChannel.SendSessionEndAsync(sessionId, targetDeviceId, reason, role, failed);
            }
            catch (Exception ex)
            {
                _log.Warn($"LAN session_end send failed: {ex.Message}");
            }
        }, CancellationToken.None);
        try
        {
            await Task.WhenAny(sendTask, Task.Delay(LanSessionEndCloseWait));
        }
        catch
        {
        }
    }

    private async Task SendClientSessionEndAndAwaitCooldownAsync(string sessionId, string targetDeviceId, string reason)
    {
        // LAN sessions have no server cooldown: just tell the peer and return.
        // The channel is captured here, synchronously, before any await, and
        // the send runs as the detached close step above: the outer finally
        // may remove the channel from _lanChannels and dispose it while the
        // send is in flight, but neither can take the captured reference
        // away or cancel the pool task (Dispose drains in-flight sends
        // first — see LanSignalingChannel.Dispose).
        if (TryGetLanChannel(sessionId, out var lanChannel))
        {
            await SendLanSessionEndDetachedAsync(lanChannel, sessionId, targetDeviceId, reason, role: "client");
            return;
        }

        if (_signaling.State != SignalingConnectionState.Connected)
        {
            return;
        }

        var ackTcs = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);

        void OnCooldown(int remainingMs, string _)
        {
            if (remainingMs > 0)
            {
                ackTcs.TrySetResult(remainingMs);
            }
        }

        _signaling.ConnectCooldownUpdated += OnCooldown;
        try
        {
            await _signaling.SendSessionEndAsync(sessionId, targetDeviceId, reason, role: "client");
            using var timeoutCts = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
            using var reg = timeoutCts.Token.Register(() => ackTcs.TrySetResult(0));
            await ackTcs.Task;
        }
        catch
        {
        }
        finally
        {
            _signaling.ConnectCooldownUpdated -= OnCooldown;
        }
    }

    private (string host, ushort stunPort) GetStunEndpoint()
    {
        var uri = new Uri(SignalingClient.NormalizeServerUrl(_settings.Settings.SignalingServerUrl));
        if (_settings.Settings.StunPortOverride > 0)
        {
            return (uri.Host, (ushort)_settings.Settings.StunPortOverride);
        }

        string host = !string.IsNullOrWhiteSpace(_signaling.AdvertisedStunHost)
            ? _signaling.AdvertisedStunHost
            : uri.Host;
        return (host, _signaling.AdvertisedStunPort);
    }

    private static byte[] DeriveSessionAesKey(
        ECDiffieHellman localEcdh,
        byte[] peerPublicKeyBytes,
        byte[] sessionToken16)
    {
        using var peerEcdh = ECDiffieHellman.Create();
        peerEcdh.ImportSubjectPublicKeyInfo(peerPublicKeyBytes, out _);
        byte[] rawSecret = localEcdh.DeriveRawSecretAgreement(peerEcdh.PublicKey);
        try
        {
            byte[] info = Encoding.ASCII.GetBytes("OSM1-SESSION-KEY-V1");
            return HKDF.DeriveKey(HashAlgorithmName.SHA256, rawSecret, 32, sessionToken16, info);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(rawSecret);
        }
    }

    private static byte[] DeriveAudioSessionToken(byte[] sessionToken16)
    {
        byte[] tok = (byte[])sessionToken16.Clone();
        if (tok.Length >= 16)
        {
            tok[15] ^= 0xA5;
        }
        return tok;
    }

    private static byte[] DeriveAudioAesKey(byte[] sessionAesKey32)
    {
        using var hmac = new HMACSHA256(sessionAesKey32);
        return hmac.ComputeHash(Encoding.ASCII.GetBytes("OSM2-AUDIO-KEY"));
    }

    private static byte[] ComputeAccessAuthTag(
        string accessCode,
        byte[] sessionToken16,
        byte[] challengeNonce,
        byte[] clientPub,
        byte[] hostPub)
    {
        byte[] codeBytes = Encoding.UTF8.GetBytes(accessCode.Trim().ToUpperInvariant());
        byte[] codeHash = SHA256.HashData(codeBytes);
        try
        {
            using var hmac = new HMACSHA256(codeHash);
            using var ms = new MemoryStream();
            ms.Write(sessionToken16);
            ms.Write(challengeNonce);
            ms.Write(clientPub);
            ms.Write(hostPub);
            return hmac.ComputeHash(ms.ToArray());
        }
        finally
        {
            CryptographicOperations.ZeroMemory(codeBytes);
            CryptographicOperations.ZeroMemory(codeHash);
        }
    }

    public Task<(bool success, string message)> ConnectToSameAccountDeviceAsync(
        string targetDeviceId,
        bool viewOnly,
        CancellationToken ct = default)
        => ConnectToRemoteAsync(targetDeviceId, string.Empty, ct, sameAccountConnect: true, viewOnly: viewOnly);

    private async Task<bool> RefreshSignalingAuthAsync(CancellationToken ct)
    {
        if (!_account.IsLoggedIn) return false;
        if (_signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId))
        {
            _log.Warn(
                $"Skipping connect auth refresh: account device ID {_account.BoundDeviceId} was rejected by signaling server");
            return false;
        }

        var rotate = await _account.RotateLtokenAsync();
        if (!rotate.Ok || !_account.HasLtoken) return false;
        if (_signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId)) return false;

        await _signaling.UpdateAuthTokenAsync(_account.CurrentLtoken);
        if (_signaling.State == SignalingConnectionState.Connected && !_signaling.IsAccountAuthenticated)
        {
            await _signaling.WaitForAccountAuthAsync(TimeSpan.FromSeconds(3), ct);
        }

        return _account.IsLoggedIn && _account.HasLtoken &&
               !_signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId);
    }

    public async Task<(bool success, string message)> ConnectToRemoteAsync(
        string targetDeviceId,
        string accessCode,
        CancellationToken ct = default,
        bool sameAccountConnect = false,
        bool viewOnly = false,
        bool captchaRetried = false,
        bool authRetried = false,
        ISessionSignaling? signalingOverride = null,
        bool lanMode = false)
    {
        // LAN mode runs the same flow over a direct TCP channel instead of the
        // cloud SignalingClient; cloud callers pass nothing and are unaffected.
        ISessionSignaling sig = signalingOverride ?? _signaling;

        if (IsHostStreaming)
        {
            return (false,
                Tr("Conn_BlockedWhileHost",
                    "Cannot control other devices while this computer is being remotely controlled"));
        }

        string normalizedTarget = DeviceIdentity.NormalizeDeviceId(targetDeviceId);
        if (!lanMode && normalizedTarget.Length < 6)
        {
            return (false, Tr("Conn_InvalidId", "Please enter a valid target Device ID"));
        }

        if (!sameAccountConnect && string.IsNullOrWhiteSpace(accessCode))
        {
            return (false, Tr("Conn_EmptyCode", "Please enter an access code"));
        }

        if (!sig.IsConnected)
        {
            return (false, Tr("Conn_Offline", "Device is offline; please check network connection or server URL"));
        }

        // LAN mode needs no account: access code only, no ltoken refresh.
        if (!lanMode && !_account.IsLoggedIn)
        {
            return (false,
                Tr("Conn_AccountRequired", "Please sign in to an Osmium account before initiating remote control"));
        }

        if (!lanMode && !authRetried && (_account.IsLtokenExpiringSoon || !_signaling.IsAccountAuthenticated))
        {
            await RefreshSignalingAuthAsync(ct);
        }
        else if (!lanMode && !await _account.EnsureAuthenticatedAsync())
        {
            return (false,
                Tr("Conn_AccountRequired", "Please sign in to an Osmium account before initiating remote control"));
        }

        if (!lanMode && (!_account.IsLoggedIn || !_account.HasLtoken))
        {
            return (false, Tr("Acc_ErrAuthRequired", "Session expired; please sign in again"));
        }

        if (!lanMode && _signaling.IsDeviceIdRejectedForAuth(_account.BoundDeviceId) &&
            !_signaling.IsAccountAuthenticated)
        {
            return (false, Tr("Acc_ErrAuthRequired", "Session expired; please sign in again"));
        }

        if (!lanMode && _account.IsLocked)
        {
            return (false, Tr("Acc_ErrLocked", "Account is currently locked"));
        }

        // The server-granted connect cooldown does not apply to LAN sessions.
        int activeCooldownMs = lanMode ? 0 : RemainingConnectCooldownMs;
        if (activeCooldownMs > 0)
        {
            int waitSeconds = Math.Max(1, (int)Math.Ceiling(activeCooldownMs / 1000.0));
            return (false, Tr("Conn_CooldownWait", "Please wait {0}s before connecting again", waitSeconds));
        }

        byte[] sessionToken = RandomNumberGenerator.GetBytes(16);
        byte[] audioSessionToken = DeriveAudioSessionToken(sessionToken);
        string sessionId = Convert.ToHexString(sessionToken);
        if (lanMode && signalingOverride != null)
        {
            RegisterLanChannel(sessionId, signalingOverride);
        }
        // LAN mode never uses relay or STUN: direct KCP over LAN candidates only.
        bool relayOnly = !lanMode && _settings.Settings.RelayOnly;
        var (stunHost, stunPort) = (lanMode || relayOnly) ? (null, (ushort)0) : GetStunEndpoint();
        IntPtr transport = IntPtr.Zero;
        IntPtr audioTransport = IntPtr.Zero;
        Task<(IntPtr Handle, string CandidatesJson)>? preTransportTask = null;
        Task<(IntPtr Handle, string CandidatesJson)>? preAudioTransportTask = null;
        CloudRelayTransport? clientRelay = null;
        CloudRelayTransport? clientAudioRelay = null;
        using var audioSetupCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        Task? audioConnectTask = null;
        var audioAttachLock = new object();
        IntPtr activeClientHandleForAudio = IntPtr.Zero;
        bool audioTransportConnected = false;
        bool audioTransportAttached = false;
        bool bridgeReadyReached = false;
        bool launchedSessionHandledEnd = false;

        int activeClientsAfterInc = Interlocked.Increment(ref _activeClientSessionCount);
        if (!lanMode && activeClientsAfterInc == 1)
        {
            _ = _signaling.UpdateStatusAsync(false, _settings.Identity.DeviceName);
        }

        RemoteSessionStateChanged?.Invoke();

        try
        {
            using var clientEcdh = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
            byte[] clientPubBytes = clientEcdh.PublicKey.ExportSubjectPublicKeyInfo();
            string clientPubB64 = Convert.ToBase64String(clientPubBytes);

            var challengeTcs =
                new TaskCompletionSource<ConnectChallengeEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var authVerifiedTcs =
                new TaskCompletionSource<ConnectAuthVerifiedEventArgs>(TaskCreationOptions
                    .RunContinuationsAsynchronously);
            var versionResultTcs =
                new TaskCompletionSource<VersionCheckResultEventArgs>(
                    TaskCreationOptions.RunContinuationsAsynchronously);
            var bridgeReadyTcs =
                new TaskCompletionSource<BridgeReadyEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var relayFallbackTcs =
                new TaskCompletionSource<RelayFallbackEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);
            var rejectTcs =
                new TaskCompletionSource<ConnectRejectEventArgs>(TaskCreationOptions.RunContinuationsAsynchronously);

            void OnChallenge(ConnectChallengeEventArgs c)
            {
                if (c.SessionId == sessionId) challengeTcs.TrySetResult(c);
            }

            void OnAuthVerified(ConnectAuthVerifiedEventArgs av)
            {
                if (av.SessionId == sessionId) authVerifiedTcs.TrySetResult(av);
            }

            void OnVersionResult(VersionCheckResultEventArgs vr)
            {
                if (vr.SessionId == sessionId) versionResultTcs.TrySetResult(vr);
            }

            void OnBridgeReady(BridgeReadyEventArgs br)
            {
                if (br.SessionId == sessionId) bridgeReadyTcs.TrySetResult(br);
            }

            void OnRelayFallback(RelayFallbackEventArgs rf)
            {
                if (rf.SessionId == sessionId && !string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
                {
                    relayFallbackTcs.TrySetResult(rf);
                }
            }

            void OnReject(ConnectRejectEventArgs r)
            {
                if (r.SessionId == sessionId) rejectTcs.TrySetResult(r);
            }

            sig.ConnectChallengeReceived += OnChallenge;
            sig.ConnectAuthVerified += OnAuthVerified;
            sig.VersionCheckResultReceived += OnVersionResult;
            sig.BridgeReady += OnBridgeReady;
            sig.RelayFallbackReceived += OnRelayFallback;
            sig.ConnectRejected += OnReject;

            if (lanMode)
            {
                // Mutual-confirm events arrive over the LAN channel, not the cloud socket.
                sig.SessionEstablishedReceived += OnSignalingSessionEstablished;
                sig.SessionEnded += OnSignalingSessionEnded;
            }

            byte[]? aesKey = null;
            byte[]? authTag = null;
            try
            {
                bool clientEncrypt = _settings.Settings.EnableEncryption;
                ClientStageUpdated?.Invoke(Tr("Conn_Requesting", "Connecting to {0}...",
                    DeviceIdentity.FormatDeviceId(normalizedTarget)));

                preTransportTask = Task.Run(() =>
                {
                    var sb = new StringBuilder(4096);
                    int ok = NativeMethods.Osmium_CreateTransport(stunHost, stunPort, out IntPtr h, sb, sb.Capacity);
                    return ok != 0 && h != IntPtr.Zero ? (h, sb.ToString()) : (IntPtr.Zero, string.Empty);
                });
                preAudioTransportTask = Task.Run(() =>
                {
                    var sb = new StringBuilder(4096);
                    int ok = NativeMethods.Osmium_CreateTransport(stunHost, stunPort, out IntPtr h, sb, sb.Capacity);
                    return ok != 0 && h != IntPtr.Zero ? (h, sb.ToString()) : (IntPtr.Zero, string.Empty);
                });

                await sig.SendConnectRequestAsync(
                    sessionId,
                    normalizedTarget,
                    clientPubB64,
                    "[]",
                    clientEncrypt,
                    lanMode ? null : _account.CurrentLtoken,
                    lanMode ? false : sameAccountConnect,
                    viewOnly);

                (bool rejected, string rejectMsg) FormatReject(ConnectRejectEventArgs rej)
                {
                    if (int.TryParse(rej.Code, out int numericCode))
                    {
                        switch (numericCode)
                        {
                            case OsmiumErrorCode.AccountAuthRequired:
                                return (true,
                                    Tr("Acc_ErrAuthRequired", "Session expired; please sign in again"));
                            case OsmiumErrorCode.AccountLocked:
                                return (true, Tr("Acc_ErrLocked", "Account is currently locked"));
                            case OsmiumErrorCode.BlacklistedByHost:
                                return (true,
                                    Tr("Conn_BlacklistedByHost", "Your account has been blocked by the target device"));
                            case OsmiumErrorCode.CaptchaRequired:
                                return (true,
                                    Tr("Conn_CaptchaRequired",
                                        "Daily remote control limit reached; please complete security verification"));
                            case OsmiumErrorCode.ConnectCooldown:
                            {
                                int cdMs = rej.CooldownMs > 0 ? rej.CooldownMs : RemainingConnectCooldownMs;
                                int waitSeconds = Math.Max(1, (int)Math.Ceiling(Math.Max(1000, cdMs) / 1000.0));
                                return (true,
                                    Tr("Conn_CooldownWait", "Please wait {0}s before connecting again", waitSeconds));
                            }
                            case OsmiumErrorCode.DeviceOffline:
                                return (true, Tr("Conn_TargetOffline", "Target device is currently offline"));
                            case OsmiumErrorCode.RemoteDisabled:
                                return (true,
                                    Tr("Conn_TargetRemoteDisabled", "Target device has disabled remote control"));
                            case OsmiumErrorCode.SelfConnect:
                                return (true, Tr("Conn_SelfConnect", "Cannot connect to this device itself"));
                            case OsmiumErrorCode.RateLimited:
                                return (true, Tr("Acc_ErrRateLimited", "Too many requests; please try again shortly"));
                        }
                    }

                    if (string.Equals(rej.Code, "REMOTE_DISABLED", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true, Tr("Conn_TargetRemoteDisabled", "Target device has disabled remote control"));
                    }

                    if (string.Equals(rej.Code, "ENCRYPTION_MISMATCH", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true,
                            Tr("Conn_EncryptionMismatch",
                                "Encryption setting mismatch: both host and controller must enable or disable encrypted transport"));
                    }

                    if (string.Equals(rej.Code, "INVALID_ACCESS_CODE", StringComparison.OrdinalIgnoreCase))
                    {
                        return (true, Tr("Conn_InvalidCode", "Incorrect access code"));
                    }

                    return string.IsNullOrWhiteSpace(rej.Reason)
                        ? (true, Tr("Conn_RejectedCode", "Connection rejected - {0}", rej.Code))
                        : (true, Tr("Conn_Rejected", "Connection rejected {0}: {1}", rej.Code, rej.Reason));
                }

                void ReleasePreTransportsForRetry()
                {
                    if (preTransportTask != null)
                    {
                        var orphanTask = preTransportTask;
                        preTransportTask = null;
                        _ = orphanTask.ContinueWith(t =>
                        {
                            if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                            {
                                NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                            }
                        }, TaskScheduler.Default);
                    }

                    if (preAudioTransportTask != null)
                    {
                        var orphanAudioTask = preAudioTransportTask;
                        preAudioTransportTask = null;
                        _ = orphanAudioTask.ContinueWith(t =>
                        {
                            if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                            {
                                NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                            }
                        }, TaskScheduler.Default);
                    }
                }

                ConnectChallengeEventArgs challenge;
                using (var challengeTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
                {
                    challengeTimeout.CancelAfter(TimeSpan.FromSeconds(20));
                    using var reg =
                        challengeTimeout.Token.Register(() => challengeTcs.TrySetCanceled(challengeTimeout.Token));
                    var finished = await Task.WhenAny(challengeTcs.Task, rejectTcs.Task);
                    if (finished == rejectTcs.Task)
                    {
                        var rej = await rejectTcs.Task;
                        bool hasNumericCode = int.TryParse(rej.Code, out int rejNum);
                        if (!authRetried &&
                            hasNumericCode &&
                            rejNum == OsmiumErrorCode.AccountAuthRequired &&
                            _account.IsLoggedIn)
                        {
                            _log.Warn(
                                "Connect rejected with AccountAuthRequired (2010); refreshing ltoken and retrying once");
                            bool refreshed = await RefreshSignalingAuthAsync(ct);
                            if (refreshed)
                            {
                                ReleasePreTransportsForRetry();
                                return await ConnectToRemoteAsync(
                                    targetDeviceId,
                                    accessCode,
                                    ct,
                                    sameAccountConnect,
                                    viewOnly,
                                    captchaRetried,
                                    authRetried: true);
                            }
                        }

                        bool isCaptchaReject = hasNumericCode &&
                                               rejNum == OsmiumErrorCode.CaptchaRequired;
                        if (!captchaRetried &&
                            isCaptchaReject &&
                            rej.Challenge != null &&
                            SolveRemoteCaptchaAsync != null)
                        {
                            ClientStageUpdated?.Invoke(Tr("Conn_CaptchaRequired",
                                "Daily remote control limit reached; please complete security verification"));
                            bool solved = await SolveRemoteCaptchaAsync(rej.Challenge);
                            if (solved)
                            {
                                ReleasePreTransportsForRetry();
                                return await ConnectToRemoteAsync(
                                    targetDeviceId,
                                    accessCode,
                                    ct,
                                    sameAccountConnect,
                                    viewOnly,
                                    captchaRetried: true,
                                    authRetried: authRetried);
                            }

                            return (false, Tr("Conn_CaptchaCancelled", "Security verification was canceled"));
                        }

                        var (_, msg) = FormatReject(rej);
                        return (false, msg);
                    }

                    challenge = await challengeTcs.Task;
                }

                if (challenge.EnableEncryption != clientEncrypt)
                {
                    return (false,
                        Tr("Conn_EncryptionMismatch",
                            "Encryption setting mismatch: both host and controller must enable or disable encrypted transport"));
                }

                string effectiveCode = sameAccountConnect && !string.IsNullOrEmpty(challenge.SameAccountAuthSecret)
                    ? challenge.SameAccountAuthSecret
                    : accessCode;
                if (string.IsNullOrWhiteSpace(effectiveCode))
                {
                    return (false, Tr("Conn_InvalidCode", "Incorrect access code"));
                }

                byte[] hostPubBytes = Convert.FromBase64String(challenge.HostPublicKeyBase64);
                byte[] challengeNonce = Convert.FromBase64String(challenge.HostChallengeNonceBase64);
                aesKey = DeriveSessionAesKey(clientEcdh, hostPubBytes, sessionToken);
                authTag = ComputeAccessAuthTag(effectiveCode, sessionToken, challengeNonce, clientPubBytes,
                    hostPubBytes);

                ClientStageUpdated?.Invoke(Tr("Conn_VerifyingAuth", "Verifying access code..."));
                await sig.SendConnectAuthAsync(sessionId, normalizedTarget, Convert.ToBase64String(authTag));

                using (var authTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
                {
                    authTimeout.CancelAfter(TimeSpan.FromSeconds(15));
                    using var reg = authTimeout.Token.Register(() => authVerifiedTcs.TrySetCanceled(authTimeout.Token));
                    var finished = await Task.WhenAny(authVerifiedTcs.Task, rejectTcs.Task);
                    if (finished == rejectTcs.Task)
                    {
                        var (_, msg) = FormatReject(await rejectTcs.Task);
                        return (false, msg);
                    }

                    await authVerifiedTcs.Task;
                }

                ClientStageUpdated?.Invoke(Tr("Conn_CheckingVersion", "Checking version compatibility with server..."));
                await sig.SendVersionReportAsync(sessionId, AppVersionInfo.Current);

                VersionCheckResultEventArgs versionRes;
                using (var verTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
                {
                    verTimeout.CancelAfter(TimeSpan.FromSeconds(15));
                    using var reg = verTimeout.Token.Register(() => versionResultTcs.TrySetCanceled(verTimeout.Token));
                    var finished = await Task.WhenAny(versionResultTcs.Task, rejectTcs.Task);
                    if (finished == rejectTcs.Task)
                    {
                        var (_, msg) = FormatReject(await rejectTcs.Task);
                        return (false, msg);
                    }

                    try
                    {
                        versionRes = await versionResultTcs.Task;
                    }
                    catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                    {
                        return (false, Tr("Conn_VersionTimeout", "Version compatibility check timed out"));
                    }
                }

                if (!versionRes.Compatible ||
                    !AppVersionInfo.IsVersionSupported(versionRes.ClientVersion) ||
                    !AppVersionInfo.IsVersionSupported(versionRes.HostVersion))
                {
                    string reasonText = string.IsNullOrWhiteSpace(versionRes.Reason)
                        ? $"{versionRes.ClientVersion} vs {versionRes.HostVersion}"
                        : versionRes.Reason;
                    return (false, Tr("Conn_VersionIncompatible", "Incompatible versions: {0}", reasonText));
                }

                if (!relayOnly) ClientStageUpdated?.Invoke(Tr("Conn_Probing", "Detecting network endpoints..."));
                string localCandidatesJson;
                if (preTransportTask != null)
                {
                    var pre = await preTransportTask.WaitAsync(ct);
                    preTransportTask = null;
                    transport = pre.Handle;
                    localCandidatesJson = pre.CandidatesJson;

                    string chStunHost = !string.IsNullOrWhiteSpace(challenge.StunHost) ? challenge.StunHost : (stunHost ?? string.Empty);
                    ushort chStunPort = challenge.StunPort > 0 ? challenge.StunPort : stunPort;
                    if (!lanMode && !relayOnly && transport != IntPtr.Zero &&
                        !localCandidatesJson.Contains("\"srflx\"", StringComparison.Ordinal) &&
                        (!string.Equals(chStunHost, stunHost, StringComparison.OrdinalIgnoreCase) ||
                         chStunPort != stunPort))
                    {
                        NativeMethods.Osmium_DestroyTransport(transport);
                        transport = IntPtr.Zero;
                        var candSb = new StringBuilder(4096);
                        if (NativeMethods.Osmium_CreateTransport(chStunHost, chStunPort, out transport, candSb,
                                candSb.Capacity) != 0 && transport != IntPtr.Zero)
                        {
                            localCandidatesJson = candSb.ToString();
                        }
                    }
                }
                else
                {
                    var candSb = new StringBuilder(4096);
                    if (NativeMethods.Osmium_CreateTransport(stunHost, stunPort, out transport, candSb,
                            candSb.Capacity) == 0 || transport == IntPtr.Zero)
                    {
                        return (false, Tr("Conn_BindFailed", "Unable to bind local UDP transport port"));
                    }

                    localCandidatesJson = candSb.ToString();
                }

                if (transport == IntPtr.Zero)
                {
                    return (false, Tr("Conn_BindFailed", "Unable to bind local UDP transport port"));
                }

                string localAudioCandidatesJson = "[]";
                if (preAudioTransportTask != null)
                {
                    try
                    {
                        var preAudio = await preAudioTransportTask.WaitAsync(ct);
                        preAudioTransportTask = null;
                        audioTransport = preAudio.Handle;
                        if (audioTransport != IntPtr.Zero && !string.IsNullOrWhiteSpace(preAudio.CandidatesJson))
                        {
                            localAudioCandidatesJson = preAudio.CandidatesJson;
                        }
                    }
                    catch
                    {
                        preAudioTransportTask = null;
                    }
                }

                await sig.SendBridgeCandidatesAsync(sessionId, localCandidatesJson, localAudioCandidatesJson);

                BridgeReadyEventArgs bridge;
                using (var bridgeTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct))
                {
                    bridgeTimeout.CancelAfter(TimeSpan.FromSeconds(18));
                    using var reg =
                        bridgeTimeout.Token.Register(() => bridgeReadyTcs.TrySetCanceled(bridgeTimeout.Token));
                    var waitBridgeTask = Task.WhenAny(bridgeReadyTcs.Task, rejectTcs.Task);
                    while (!waitBridgeTask.IsCompleted && !bridgeTimeout.IsCancellationRequested)
                    {
                        using var retryDelayCts = CancellationTokenSource.CreateLinkedTokenSource(bridgeTimeout.Token);
                        var retryDelay = Task.Delay(TimeSpan.FromSeconds(4), retryDelayCts.Token);
                        var step = await Task.WhenAny(waitBridgeTask, retryDelay);
                        if (step == waitBridgeTask)
                        {
                            retryDelayCts.Cancel();
                            break;
                        }

                        if (!bridgeTimeout.IsCancellationRequested)
                        {
                            await sig.SendBridgeCandidatesAsync(sessionId, localCandidatesJson,
                                localAudioCandidatesJson);
                        }
                    }

                    var finished = await waitBridgeTask;
                    if (finished == rejectTcs.Task)
                    {
                        var (_, msg) = FormatReject(await rejectTcs.Task);
                        return (false, msg);
                    }

                    try
                    {
                        bridge = await bridgeReadyTcs.Task;
                        bridgeReadyReached = true;
                    }
                    catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                    {
                        return (false, Tr("Conn_BridgeTimeout", "Timed out establishing connection bridge"));
                    }
                }

                // Configure and start independent audio channel setup IN PARALLEL with video punching
                // so audio adds ZERO connection latency and can never affect video!
                if (audioTransport != IntPtr.Zero)
                {
                    byte[] audioAesKey = DeriveAudioAesKey(aesKey);
                    try
                    {
                        NativeMethods.Osmium_SetTransportEncryption(audioTransport, clientEncrypt ? 1 : 0);
                        if (clientEncrypt)
                        {
                            NativeMethods.Osmium_SetTransportKey(audioTransport, audioAesKey);
                        }
                        NativeMethods.Osmium_SetTransportKcpEnabled(audioTransport, 0);
                    }
                    finally
                    {
                        CryptographicOperations.ZeroMemory(audioAesKey);
                    }

                    CancellationToken audioCt = audioSetupCts.Token;
                    audioConnectTask = Task.Run(async () =>
                    {
                        var audioFbTcs = new TaskCompletionSource<RelayFallbackEventArgs>(
                            TaskCreationOptions.RunContinuationsAsynchronously);
                        void OnAudioFb(RelayFallbackEventArgs rf)
                        {
                            if (rf.SessionId == sessionId &&
                                string.Equals(rf.Channel, "audio", StringComparison.OrdinalIgnoreCase))
                            {
                                audioFbTcs.TrySetResult(rf);
                            }
                        }

                        sig.RelayFallbackReceived += OnAudioFb;
                        try
                        {
                            int audioRoute = 0;
                            var audioEpSb = new StringBuilder(128);
                            int audioPunchOk = 0;
                            bool skipDirectAudio = relayOnly || string.IsNullOrWhiteSpace(bridge.AudioCandidatesJson) ||
                                bridge.AudioCandidatesJson == "[]";
                            if (!skipDirectAudio)
                            {
                                for (int aAttempt = 1; aAttempt <= 2 && !audioCt.IsCancellationRequested; aAttempt++)
                                {
                                    audioEpSb.Clear();
                                    audioPunchOk = NativeMethods.Osmium_ConnectPeerP2P(
                                        audioTransport,
                                        audioSessionToken,
                                        1,
                                        bridge.AudioCandidatesJson,
                                        1400,
                                        out audioRoute,
                                        audioEpSb,
                                        audioEpSb.Capacity);
                                    if (audioPunchOk != 0 || audioFbTcs.Task.IsCompleted) break;
                                }
                            }

                            bool audioReady = audioPunchOk != 0;
                            if (lanMode && !audioReady && !audioCt.IsCancellationRequested)
                            {
                                _log.Info("LAN mode: independent audio direct connection failed, skipping Cloud Relay fallback (video unaffected)");
                            }
                            else if (!audioReady && !audioCt.IsCancellationRequested)
                            {
                                try
                                {
                                    if (!skipDirectAudio || string.IsNullOrWhiteSpace(bridge.AudioRelayToken))
                                    {
                                        await sig.SendRelayFallbackAsync(sessionId, "audio");
                                    }
                                }
                                catch
                                {
                                }

                                string arToken = bridge.AudioRelayToken;
                                string arPath = string.IsNullOrWhiteSpace(bridge.AudioRelayPath)
                                    ? "/relay-audio"
                                    : bridge.AudioRelayPath;
                                if (string.IsNullOrWhiteSpace(arToken))
                                {
                                    using var waitTokCts = CancellationTokenSource.CreateLinkedTokenSource(audioCt);
                                    waitTokCts.CancelAfter(TimeSpan.FromSeconds(4));
                                    try
                                    {
                                        var rf = await audioFbTcs.Task.WaitAsync(waitTokCts.Token);
                                        arToken = rf.AudioRelayToken;
                                        if (!string.IsNullOrWhiteSpace(rf.AudioRelayPath)) arPath = rf.AudioRelayPath;
                                    }
                                    catch
                                    {
                                    }
                                }

                                if (!string.IsNullOrWhiteSpace(arToken) && !audioCt.IsCancellationRequested)
                                {
                                    string sigNorm = SignalingClient.NormalizeServerUrl(_settings.Settings.SignalingServerUrl);
                                    var relayUri = CloudRelayTransport.BuildRelayUri(
                                        sigNorm, arPath, sessionId, "client", arToken);
                                    string relayLabel = $"{relayUri.Host} (WSS Audio Relay)";
                                    var audioRelay = new CloudRelayTransport(audioTransport, relayLabel, _log);
                                    bool relayOk = await audioRelay.ConnectAndBindAsync(
                                        relayUri, audioSessionToken, 1, 12000, audioCt);
                                    if (relayOk && !audioCt.IsCancellationRequested)
                                    {
                                        clientAudioRelay = audioRelay;
                                        audioReady = true;
                                        _log.Info($"Client independent audio connected via {arPath}");
                                    }
                                    else
                                    {
                                        audioRelay.Dispose();
                                    }
                                }
                            }
                            else if (audioReady)
                            {
                                _log.Info($"Client independent audio connected direct (route={audioRoute}, ep={audioEpSb})");
                            }

                            if (audioReady && !audioCt.IsCancellationRequested)
                            {
                                IntPtr attachHandle = IntPtr.Zero;
                                lock (audioAttachLock)
                                {
                                    audioTransportConnected = true;
                                    if (activeClientHandleForAudio != IntPtr.Zero && !audioTransportAttached)
                                    {
                                        attachHandle = activeClientHandleForAudio;
                                        audioTransportAttached = true;
                                    }
                                }

                                if (attachHandle != IntPtr.Zero)
                                {
                                    NativeMethods.Osmium_AttachClientAudioTransport(attachHandle, audioTransport);
                                }
                            }
                        }
                        catch (Exception ex)
                        {
                            _log.Warn($"Client independent audio setup failed (video unaffected): {ex.Message}");
                        }
                        finally
                        {
                            sig.RelayFallbackReceived -= OnAudioFb;
                        }
                    }, CancellationToken.None);
                }

                bool skipDirectVideo = relayOnly || string.IsNullOrWhiteSpace(bridge.CandidatesJson) ||
                    bridge.CandidatesJson == "[]";
                const int maxDirectAttempts = 2;
                var epSb = new StringBuilder(128);
                int transportRoute = 0;
                int punchOk = 0;
                for (int attempt = 1; !skipDirectVideo && attempt <= maxDirectAttempts; attempt++)
                {
                    ct.ThrowIfCancellationRequested();
                    ClientStageUpdated?.Invoke(attempt == 1
                        ? Tr("Conn_Punching", "Establishing direct connection...")
                        : Tr("Conn_PunchRetryingFmt", "Retrying direct connection ({0}/{1})...", attempt,
                            maxDirectAttempts));

                    if (attempt > 1)
                    {
                        try
                        {
                            await sig.SendBridgeCandidatesAsync(sessionId, localCandidatesJson,
                                localAudioCandidatesJson);
                        }
                        catch
                        {
                        }
                    }

                    long attemptStartMs = Environment.TickCount64;
                    epSb.Clear();
                    punchOk = await Task.Run(() => NativeMethods.Osmium_ConnectPeerP2P(
                        transport,
                        sessionToken,
                        1,
                        bridge.CandidatesJson,
                        1400,
                        out transportRoute,
                        epSb,
                        epSb.Capacity), ct);

                    if (punchOk != 0)
                    {
                        break;
                    }

                    if (Environment.TickCount64 - attemptStartMs < 200 || relayFallbackTcs.Task.IsCompleted)
                    {
                        break;
                    }
                }

                async Task<bool> SwitchToCloudRelayAsync()
                {
                    ClientStageUpdated?.Invoke(skipDirectVideo
                        ? Tr("Conn_ConnectingRelay", "Connecting to Cloud Relay…")
                        : Tr("Conn_SwitchingRelay", "Direct connection unavailable, switching to Cloud Relay..."));
                    try
                    {
                        if (!skipDirectVideo || string.IsNullOrWhiteSpace(bridge.RelayToken))
                        {
                            await sig.SendRelayFallbackAsync(sessionId);
                        }
                    }
                    catch
                    {
                    }

                    string rToken = bridge.RelayToken;
                    string rPath = string.IsNullOrWhiteSpace(bridge.RelayPath) ? "/relay" : bridge.RelayPath;
                    if (string.IsNullOrWhiteSpace(rToken))
                    {
                        using var waitTokCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        waitTokCts.CancelAfter(TimeSpan.FromSeconds(4));
                        try
                        {
                            var rf = await relayFallbackTcs.Task.WaitAsync(waitTokCts.Token);
                            rToken = rf.RelayToken;
                            if (!string.IsNullOrWhiteSpace(rf.RelayPath)) rPath = rf.RelayPath;
                        }
                        catch
                        {
                        }
                    }

                    if (string.IsNullOrWhiteSpace(rToken))
                    {
                        return false;
                    }

                    clientRelay?.Dispose();
                    string sigNorm = SignalingClient.NormalizeServerUrl(_settings.Settings.SignalingServerUrl);
                    var relayUri = CloudRelayTransport.BuildRelayUri(sigNorm, rPath, sessionId, "client", rToken);
                    string relayLabel = $"{relayUri.Host} (WSS Relay)";
                    clientRelay = new CloudRelayTransport(transport, relayLabel, _log);
                    bool relayOk = await clientRelay.ConnectAndBindAsync(relayUri, sessionToken, 1, 12000, ct);
                    if (!relayOk)
                    {
                        clientRelay.Dispose();
                        clientRelay = null;
                        return false;
                    }

                    transportRoute = 4;
                    epSb.Clear();
                    epSb.Append(relayLabel);
                    return true;
                }

                if (punchOk == 0)
                {
                    if (lanMode)
                    {
                        return (false, Tr("Lan_DirectFailed", "LAN direct connection failed: the two devices could not establish a direct channel. Check that Windows Firewall allows Osmium's UDP traffic."));
                    }

                    if (!await SwitchToCloudRelayAsync())
                    {
                        return (false, skipDirectVideo
                            ? Tr("Conn_RelayFailed", "Could not connect to Cloud Relay")
                            : Tr("Conn_PunchFailed", "Failed to establish connection (direct and relay failed)"));
                    }
                }

                NativeMethods.Osmium_SetTransportEncryption(transport, clientEncrypt ? 1 : 0);
                if (clientEncrypt)
                {
                    NativeMethods.Osmium_SetTransportKey(transport, aesKey);
                }

                NativeMethods.Osmium_SetTransportKcpEnabled(transport,
                    (bridge.KcpEnabled && transportRoute != 4) ? 1 : 0);

                var s = _settings.Settings;
                // For manual-IP LAN entries the host's real device id (from the
                // challenge) is used for recent sessions and per-host profiles.
                string recordTarget = lanMode && !string.IsNullOrWhiteSpace(challenge.HostDeviceId)
                    ? challenge.HostDeviceId
                    : normalizedTarget;
                var profile = _settings.GetSessionProfile(recordTarget);
                int fps = profile?.Fps > 0 ? profile.Fps : s.Fps;
                int bitrateKbps = profile?.BitrateKbps > 0 ? profile.BitrateKbps : s.BitrateKbps;
                string micId = profile?.LocalMicDeviceId ?? s.PreferredLocalMicDeviceId;
                var clientCfg = new OsmiumClientConfig
                {
                    WindowTitle = $"Osmium - {challenge.HostName} ({DeviceIdentity.FormatDeviceId(normalizedTarget)})",
                    TargetWidth = profile?.TargetWidth ?? s.TargetWidth,
                    TargetHeight = profile?.TargetHeight ?? s.TargetHeight,
                    Fps = Math.Clamp(fps > 0 ? fps : 60, OsmiumSettings.MinStreamFps, OsmiumSettings.MaxStreamFps),
                    BitrateKbps = transportRoute == 4 ? Math.Min(bitrateKbps, 16000) : bitrateKbps,
                    WindowMode = (int)s.WindowMode,
                    CodecPreference = (int)s.VideoCodec,
                    DecoderPreference = (int)s.VideoDecoderMode,
                    CaptureSysKeysMode = (int)s.CaptureSysKeys,
                    EnableVsync = (profile?.EnableVsync ?? s.EnableVsync) ? 1 : 0,
                    EnableHdr = (profile?.EnableHdr ?? s.EnableHdr) ? 1 : 0,
                    EnableYuv444 = (profile?.EnableYuv444 ?? s.EnableYuv444) ? 1 : 0,
                    ShowPerformanceOverlay = 0,
                    AbsoluteMouseMode = s.AbsoluteMouseMode ? 1 : 0,
                    MouseMode = (int)(profile?.MouseMode ?? s.PreferredMouseMode),
                    AbsoluteTouchMode = s.AbsoluteTouchMode ? 1 : 0,
                    SwapMouseButtons = s.SwapMouseButtons ? 1 : 0,
                    ReverseScrollDirection = s.ReverseScrollDirection ? 1 : 0,
                    MultiController = s.MultiController ? 1 : 0,
                    SwapFaceButtons = s.SwapFaceButtons ? 1 : 0,
                    GamepadMouse = s.GamepadMouse ? 1 : 0,
                    BackgroundGamepad = s.BackgroundGamepad ? 1 : 0,
                    MuteOnFocusLoss = s.MuteOnFocusLoss ? 1 : 0,
                    KeepAwake = s.KeepAwake ? 1 : 0,
                    EnableVirtualSpeaker = (profile?.VirtualSpeaker ?? s.MuteHostSpeakers) ? 1 : 0,
                    EnableVirtualMic = profile?.VirtualMic == true ? 1 : 0,
                    LocalMicDeviceId = string.IsNullOrWhiteSpace(micId) ? null : micId,
                    PreferredDecoderGpuId = string.IsNullOrWhiteSpace(s.PreferredDecoderGpuId)
                        ? null
                        : s.PreferredDecoderGpuId.Trim()
                };

                ClientStageUpdated?.Invoke(transportRoute == 4
                    ? Tr("Conn_VerifyingRelay", "Cloud relay active, verifying access code...")
                    : Tr("Conn_VerifyingDirect", "Direct channel active, verifying access code..."));
                int authRes;
                try
                {
                    int authTimeoutMs = transportRoute == 4
                        ? 10000
                        : (relayFallbackTcs.Task.IsCompleted ? 2500 : 5000);
                    authRes = await Task.Run(
                        () => NativeMethods.Osmium_AuthenticateClient(transport, authTag, in clientCfg, authTimeoutMs),
                        ct);

                    if (authRes == 0 && transportRoute != 4 && !lanMode)
                    {
                        if (await SwitchToCloudRelayAsync())
                        {
                            clientCfg.BitrateKbps = Math.Min(clientCfg.BitrateKbps, 16000);
                            ClientStageUpdated?.Invoke(
                                Tr("Conn_VerifyingRelay", "Cloud relay active, verifying access code..."));
                            authRes = await Task.Run(
                                () => NativeMethods.Osmium_AuthenticateClient(transport, authTag, in clientCfg, 10000),
                                ct);
                        }
                    }
                }
                finally
                {
                    if (aesKey != null)
                    {
                        CryptographicOperations.ZeroMemory(aesKey);
                        aesKey = null;
                    }

                    if (authTag != null)
                    {
                        CryptographicOperations.ZeroMemory(authTag);
                        authTag = null;
                    }
                }

                if (authRes == -1)
                {
                    return (false, Tr("Conn_InvalidCode", "Incorrect access code"));
                }

                if (authRes == 0)
                {
                    return (false, Tr("Conn_AuthTimeout", "Verification timed out"));
                }

                bool isSameAccountSession = !lanMode &&
                                            (!string.IsNullOrWhiteSpace(challenge.SameAccountAuthSecret) ||
                                             _account.FindPeerDevice(normalizedTarget) != null);
                string hostWhom = isSameAccountSession
                    ? _account.ResolveAccountDeviceName(normalizedTarget, challenge.HostName)
                    : challenge.HostName;
                string targetDeviceName = hostWhom;
                if (!isSameAccountSession && !string.IsNullOrWhiteSpace(hostWhom))
                {
                    int sepIdx = hostWhom.IndexOf(" - ", StringComparison.Ordinal);
                    if (sepIdx >= 0 && sepIdx + 3 < hostWhom.Length)
                    {
                        targetDeviceName = hostWhom[(sepIdx + 3)..];
                    }
                }

                _settings.RecordRecentSession(recordTarget, hostWhom);
                ClientStageUpdated?.Invoke(Tr("Conn_Starting", "Starting remote desktop..."));

                if (LaunchRemoteSessionAsync != null)
                {
                    string sigUrl;
                    string sigHost;
                    string sigIp;
                    if (lanMode && signalingOverride is LanSignalingChannel lanChannel &&
                        lanChannel.RemoteEndPoint != null)
                    {
                        // Debug display only: point at the LAN peer, not the cloud server.
                        sigHost = lanChannel.RemoteEndPoint.Address.ToString();
                        sigIp = sigHost;
                        sigUrl = $"lan://{sigHost}:{lanChannel.RemoteEndPoint.Port}";
                    }
                    else
                    {
                        sigUrl = SignalingClient.NormalizeServerUrl(s.SignalingServerUrl);
                        sigHost = new Uri(sigUrl).Host;
                        sigIp = sigHost;
                        if (!string.IsNullOrWhiteSpace(_signaling.ResolvedServerIp))
                        {
                            sigIp = _signaling.ResolvedServerIp;
                        }
                    }
                    string controllerWho = isSameAccountSession
                        ? _account.GetEffectiveLocalDeviceName()
                        : (!string.IsNullOrWhiteSpace(_account.CurrentUsername)
                            ? _account.CurrentUsername
                            : (!string.IsNullOrWhiteSpace(challenge.ControllerUserName)
                                ? challenge.ControllerUserName
                                : _account.GetEffectiveLocalDeviceName()));
                    string displayHeader = Tr("Session_WhoControllingWhomFmt", "{0} is controlling {1}", controllerWho,
                        hostWhom);
                    var launchArgs = new RemoteSessionLaunchArgs
                    {
                        Transport = transport,
                        SessionId = sessionId,
                        TargetDeviceId = recordTarget,
                        HostName = displayHeader,
                        TargetDeviceName = targetDeviceName,
                        TransportRoute = transportRoute,
                        ActiveEndpoint = epSb.ToString(),
                        SignalingServerUrl = sigUrl,
                        SignalingServerHost = sigHost,
                        SignalingServerIp = sigIp,
                        InitialConfig = clientCfg,
                        KcpEnabled = bridge.KcpEnabled && transportRoute != 4,
                        OnClientHandleReady = handle =>
                        {
                            bool attachNow = false;
                            lock (audioAttachLock)
                            {
                                activeClientHandleForAudio = handle;
                                if (handle != IntPtr.Zero && audioTransportConnected && !audioTransportAttached &&
                                    audioTransport != IntPtr.Zero)
                                {
                                    audioTransportAttached = true;
                                    attachNow = true;
                                }
                            }

                            if (attachNow)
                            {
                                NativeMethods.Osmium_AttachClientAudioTransport(handle, audioTransport);
                            }
                        }
                    };

                    lock (_clientLock)
                    {
                        _activeClientSessionId = sessionId;
                        _activeClientLanMode = lanMode;
                        _activeClientTargetId = recordTarget;
                        _peerEndedClientSession = false;
                        _lastPeerEndedReason = null;
                        _activeClientSessionEstablished = false;
                        _activeClientDirectRoute = transportRoute != 4;
                    }

                    try
                    {
                        ClientStreamStarted?.Invoke();
                        await LaunchRemoteSessionAsync(launchArgs);
                    }
                    finally
                    {
                        launchedSessionHandledEnd = true;
                        bool peerEnded;
                        string? peerEndedReason;
                        bool wasEstablished;
                        lock (_clientLock)
                        {
                            peerEnded = _peerEndedClientSession;
                            peerEndedReason = _lastPeerEndedReason;
                            wasEstablished = _activeClientSessionEstablished;
                            _activeClientSessionId = null;
                            _activeClientLanMode = false;
                            _activeClientTargetId = null;
                            _peerEndedClientSession = false;
                            _lastPeerEndedReason = null;
                            _activeClientSessionEstablished = false;
                        }

                        if (!peerEnded)
                        {
                            if (wasEstablished)
                            {
                                // Fire-and-forget (commit 4): the send is
                                // capped at 1s inside, and the outer finally
                                // must destroy the native transport without
                                // waiting for the peer. This call never throws.
                                _ = SendClientSessionEndAndAwaitCooldownAsync(sessionId, normalizedTarget,
                                    "Client closed session");
                            }
                            else
                            {
                                await SendSessionEndForSessionAsync(sessionId, normalizedTarget,
                                    "Client closed before mutual confirmation", role: "client", failed: true);
                            }
                        }
                    }

                    // [FIXES-V5-LOCKSCREEN] The host ended the session before
                    // mutual confirmation because it is locked and produced
                    // no frames: report failure with the lock message instead
                    // of the generic "Session ended" success. Any other
                    // peer-ended reason keeps the old return unchanged.
                    if (peerEnded && !wasEstablished &&
                        string.Equals(peerEndedReason, HostLockedNoCaptureReason, StringComparison.Ordinal))
                    {
                        return (false, MapPeerEndedReason(peerEndedReason));
                    }

                    return (true, Tr("Conn_SessionEnded", "Session ended"));
                }

                _clientStartedDelegate = (w, h, codec, dec) =>
                {
                    _log.Info($"Client stream started: {w}x{h} {codec} via {dec}");
                    _ = ConfirmClientSessionAsync(sessionId);
                    ClientStreamStarted?.Invoke();
                };
                _clientStatsDelegate = (in OsmiumClientStats stats) =>
                {
                    ClientStatsUpdated?.Invoke(stats);
                };
                _clientEndedDelegate = (code, msg) =>
                {
                    _log.Info($"Client stream ended ({code}): {msg}");
                    ClientSessionEnded?.Invoke(msg);
                };

                var callbacks = new OsmiumClientCallbacks
                {
                    OnStarted =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_clientStartedDelegate),
                    OnStatsUpdated =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_clientStatsDelegate),
                    OnEnded =
                        System.Runtime.InteropServices.Marshal.GetFunctionPointerForDelegate(_clientEndedDelegate),
                    OnLog = IntPtr.Zero,
                    OnStatusJson = IntPtr.Zero
                };

                clientCfg.ShowPerformanceOverlay = s.ShowPerformanceOverlay ? 1 : 0;
                lock (_clientLock)
                {
                    _activeClientSessionId = sessionId;
                    _activeClientLanMode = lanMode;
                    _activeClientTargetId = recordTarget;
                    _peerEndedClientSession = false;
                    _lastPeerEndedReason = null;
                    _activeClientSessionEstablished = false;
                    _activeClientDirectRoute = transportRoute != 4;
                }

                try
                {
                    await Task.Run(() => NativeMethods.Osmium_RunClientSession(transport, in clientCfg, in callbacks),
                        CancellationToken.None);
                }
                finally
                {
                    launchedSessionHandledEnd = true;
                    bool peerEnded;
                    string? peerEndedReason;
                    bool wasEstablished;
                    lock (_clientLock)
                    {
                        peerEnded = _peerEndedClientSession;
                        peerEndedReason = _lastPeerEndedReason;
                        wasEstablished = _activeClientSessionEstablished;
                        _activeClientSessionId = null;
                        _activeClientLanMode = false;
                        _activeClientTargetId = null;
                        _peerEndedClientSession = false;
                        _lastPeerEndedReason = null;
                        _activeClientSessionEstablished = false;
                    }

                    if (wasEstablished)
                    {
                        // Fire-and-forget (commit 4): see the comment at the
                        // other call site above; do not let the peer delay
                        // the outer finally's Osmium_DestroyTransport.
                        _ = SendClientSessionEndAndAwaitCooldownAsync(sessionId, normalizedTarget,
                            "Client closed session");
                    }
                    else
                    {
                        await SendSessionEndForSessionAsync(sessionId, normalizedTarget,
                            "Client closed before mutual confirmation", role: "client", failed: true);
                    }
                }

                // [FIXES-V5-LOCKSCREEN] Same mapping as the WinUI path above:
                // a pre-confirm peer end with the lock code is a failure
                // with the lock message, not a generic "Session ended".
                if (peerEnded && !wasEstablished &&
                    string.Equals(peerEndedReason, HostLockedNoCaptureReason, StringComparison.Ordinal))
                {
                    return (false, MapPeerEndedReason(peerEndedReason));
                }

                return (true, Tr("Conn_SessionEnded", "Session ended"));
            }
            finally
            {
                if (aesKey != null) CryptographicOperations.ZeroMemory(aesKey);
                if (authTag != null) CryptographicOperations.ZeroMemory(authTag);
                sig.ConnectChallengeReceived -= OnChallenge;
                sig.ConnectAuthVerified -= OnAuthVerified;
                sig.VersionCheckResultReceived -= OnVersionResult;
                sig.BridgeReady -= OnBridgeReady;
                sig.RelayFallbackReceived -= OnRelayFallback;
                sig.ConnectRejected -= OnReject;
                if (lanMode)
                {
                    sig.SessionEstablishedReceived -= OnSignalingSessionEstablished;
                    sig.SessionEnded -= OnSignalingSessionEnded;
                }
            }
        }
        catch (OperationCanceledException)
        {
            return (false, Tr("Conn_Timeout", "Connection timed out or canceled"));
        }
        catch (Exception ex)
        {
            _log.Error($"ConnectToRemoteAsync error: {ex}");
            return (false, ex.Message);
        }
        finally
        {
            if (bridgeReadyReached && !launchedSessionHandledEnd)
            {
                // LAN sessions go through the detached close step
                // (rework-4): this finally immediately continues to
                // Osmium_DestroyTransport / TryRemove and the channel
                // Dispose in ConnectToLanHostAsync, none of which may kill
                // the send. Cloud sessions keep the old fire-and-forget
                // call, behaviour unchanged.
                if (TryGetLanChannel(sessionId, out var lanChannel))
                {
                    _ = SendLanSessionEndDetachedAsync(lanChannel, sessionId, normalizedTarget,
                        "Client connection failed before session established", role: "client", failed: true);
                }
                else
                {
                    _ = SendSessionEndForSessionAsync(sessionId, normalizedTarget,
                        "Client connection failed before session established", role: "client", failed: true);
                }
            }

            try
            {
                audioSetupCts.Cancel();
            }
            catch
            {
            }

            if (audioConnectTask != null)
            {
                try
                {
                    await Task.WhenAny(audioConnectTask, Task.Delay(500));
                }
                catch
                {
                }
            }

            clientRelay?.Dispose();
            if (preTransportTask != null)
            {
                var orphanTask = preTransportTask;
                preTransportTask = null;
                _ = orphanTask.ContinueWith(t =>
                {
                    if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                    {
                        NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                    }
                }, TaskScheduler.Default);
            }

            if (preAudioTransportTask != null)
            {
                var orphanAudioTask = preAudioTransportTask;
                preAudioTransportTask = null;
                _ = orphanAudioTask.ContinueWith(t =>
                {
                    if (t.IsCompletedSuccessfully && t.Result.Handle != IntPtr.Zero)
                    {
                        NativeMethods.Osmium_DestroyTransport(t.Result.Handle);
                    }
                }, TaskScheduler.Default);
            }

            if (audioTransport != IntPtr.Zero)
            {
                IntPtr audioToDestroy = audioTransport;
                audioTransport = IntPtr.Zero;
                if (audioConnectTask != null && !audioConnectTask.IsCompleted)
                {
                    _ = audioConnectTask.ContinueWith(_ =>
                    {
                        clientAudioRelay?.Dispose();
                        NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                    }, TaskScheduler.Default);
                }
                else
                {
                    clientAudioRelay?.Dispose();
                    NativeMethods.Osmium_DestroyTransport(audioToDestroy);
                }
            }
            else
            {
                clientAudioRelay?.Dispose();
            }

            if (transport != IntPtr.Zero)
            {
                NativeMethods.Osmium_DestroyTransport(transport);
            }

            int activeClientsAfterDec = Interlocked.Decrement(ref _activeClientSessionCount);
            if (!lanMode && activeClientsAfterDec == 0)
            {
                _ = _signaling.UpdateStatusAsync(_settings.Settings.AllowRemoteControl, _settings.Identity.DeviceName);
            }

            if (lanMode)
            {
                _lanChannels.TryRemove(sessionId, out _);
            }

            RemoteSessionStateChanged?.Invoke();
        }
    }
}