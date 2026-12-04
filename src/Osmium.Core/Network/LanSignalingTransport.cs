using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

/// <summary>
/// Minimal session-signaling surface used by the P2P session flows
/// (P2PCoordinator.ConnectToRemoteAsync and HandleIncomingConnectAsync).
/// Implemented by the cloud SignalingClient (WebSocket) and by
/// LanSignalingChannel (direct TCP). The cloud path is untouched: it keeps
/// using SignalingClient through this same interface.
///
/// LAN notes:
/// - No ltoken, no account login, no SameAccountAuthSecret: the channel never
///   sends or accepts an ltoken; authentication is fixed/temporary access code
///   only (HMAC tag, verified by P2PCoordinator exactly as on the cloud path).
/// - No STUN / relay: the channel reports no STUN host and no relay token, so
///   the flows fall back to direct KCP over the LAN candidates.
/// - The channel plays the cloud server's fan-out role for three messages the
///   flows wait for: on receiving "session_version_report" it computes version
///   compatibility locally and raises VersionCheckResultReceived on both sides;
///   on receiving "bridge_candidates" it raises BridgeReady locally with the
///   peer's candidates (KcpEnabled=true); on receiving "session_confirm" it
///   raises SessionEstablishedReceived locally.
/// </summary>
public interface ISessionSignaling
{
    bool IsConnected { get; }

    event Action<IncomingConnectEventArgs>? IncomingConnect;
    event Action<ConnectChallengeEventArgs>? ConnectChallengeReceived;
    event Action<ConnectAuthEventArgs>? ConnectAuthReceived;
    event Action<ConnectAuthVerifiedEventArgs>? ConnectAuthVerified;
    event Action<VersionCheckResultEventArgs>? VersionCheckResultReceived;
    event Action<BridgeReadyEventArgs>? BridgeReady;
    event Action<RelayFallbackEventArgs>? RelayFallbackReceived;
    event Action<WebRtcSdpEventArgs>? WebRtcOfferReceived;
    event Action<WebRtcIceEventArgs>? WebRtcIceReceived;
    event Action<ConnectRejectEventArgs>? ConnectRejected;
    event Action<SessionEstablishedEventArgs>? SessionEstablishedReceived;
    event Action<string, string, string>? SessionEnded;

    Task SendConnectRequestAsync(
        string sessionId,
        string targetDeviceId,
        string clientPublicKeyBase64,
        string candidatesJson,
        bool enableEncryption = true,
        string? ltoken = null,
        bool sameAccountConnect = false,
        bool viewOnly = false);

    Task SendConnectChallengeAsync(
        string sessionId,
        string targetClientDeviceId,
        string hostPublicKeyBase64,
        string hostChallengeNonceBase64,
        bool enableEncryption = true,
        bool webrtcSupported = true);

    Task SendConnectAuthAsync(string sessionId, string targetDeviceId, string authTagBase64);

    Task SendConnectAuthVerifiedAsync(string sessionId, string targetClientDeviceId, string hostVersion);

    Task SendVersionReportAsync(string sessionId, string version);

    Task SendBridgeCandidatesAsync(string sessionId, string candidatesJson, string? audioCandidatesJson = null);

    Task SendRelayFallbackAsync(string sessionId, string channel = "video");

    Task SendSessionConfirmAsync(string sessionId);

    Task SendConnectRejectAsync(string sessionId, string targetClientDeviceId, string code, string reason);

    Task SendSessionEndAsync(string sessionId, string targetDeviceId, string reason, string? role = null,
        bool failed = false);

    Task SendWebRtcAnswerAsync(string sessionId, string sdp);

    Task SendWebRtcIceAsync(string sessionId, string candidate, string? sdpMid, int sdpMLineIndex);
}

/// <summary>
/// One direct TCP connection to a LAN peer, speaking the same JSON message
/// types as the cloud signaling path, one JSON object per line (UTF-8,
/// newline-delimited, max 64 KiB per frame). Access codes are never logged;
/// only session ids, device ids and IP addresses appear in log lines.
/// </summary>
public sealed class LanSignalingChannel : ISessionSignaling, IDisposable
{
    public const int MaxMessageBytes = 64 * 1024;

    // Bound for session_end sends only (commit 4): the peer may sit on a
    // half-dead TCP connection where WriteAsync stalls for minutes. The
    // window-close path must never wait on the peer, so a session_end send
    // is abandoned after 1s: one log line, no throw, no retry. Every other
    // send keeps the old behavior (only _receiveCts can interrupt it).
    private static readonly TimeSpan SessionEndSendTimeout = TimeSpan.FromSeconds(1);

    // Bound for Dispose's drain wait below (rework-4): 1s matches
    // SessionEndSendTimeout, so a session_end send in flight always gets
    // its full window before Dispose cancels and closes the socket.
    private static readonly TimeSpan DisposeSendDrainTimeout = TimeSpan.FromSeconds(1);

    private readonly TcpClient _tcp;
    private readonly NetworkStream _stream;
    private readonly string _localDeviceId;
    private readonly string _localDeviceName;
    private readonly LoggingService _log;
    private readonly bool _isHostSide;
    private readonly CancellationTokenSource _receiveCts = new();
    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private int _started;
    private int _disposed;

    public event Action<IncomingConnectEventArgs>? IncomingConnect;
    public event Action<ConnectChallengeEventArgs>? ConnectChallengeReceived;
    public event Action<ConnectAuthEventArgs>? ConnectAuthReceived;
    public event Action<ConnectAuthVerifiedEventArgs>? ConnectAuthVerified;
    public event Action<VersionCheckResultEventArgs>? VersionCheckResultReceived;
    public event Action<BridgeReadyEventArgs>? BridgeReady;
    public event Action<RelayFallbackEventArgs>? RelayFallbackReceived;
    public event Action<WebRtcSdpEventArgs>? WebRtcOfferReceived;
    public event Action<WebRtcIceEventArgs>? WebRtcIceReceived;
    public event Action<ConnectRejectEventArgs>? ConnectRejected;
    public event Action<SessionEstablishedEventArgs>? SessionEstablishedReceived;
    public event Action<string, string, string>? SessionEnded;

    /// <summary>Raised when this channel sends a connect_reject (code only, no reason details).</summary>
    public event Action<string>? RejectSent;

    /// <summary>Raised when this channel sends a connect_auth_verified.</summary>
    public event Action? AuthVerifiedSent;

    public IPEndPoint? RemoteEndPoint { get; }

    public IPAddress? RemoteAddress => RemoteEndPoint?.Address;

    public bool IsConnected => _disposed == 0 && _tcp.Connected;

    /// <summary>Client side: connect to a LAN host. The receive loop starts when Start() is called.</summary>
    public static async Task<LanSignalingChannel> ConnectAsync(
        IPAddress host,
        int port,
        string localDeviceId,
        string localDeviceName,
        LoggingService log,
        CancellationToken ct)
    {
        var tcp = new TcpClient { NoDelay = true };
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(TimeSpan.FromSeconds(10));
        try
        {
            await tcp.ConnectAsync(host, port, timeoutCts.Token);
        }
        catch
        {
            tcp.Dispose();
            throw;
        }

        return new LanSignalingChannel(tcp, localDeviceId, localDeviceName, log, isHostSide: false);
    }

    public LanSignalingChannel(
        TcpClient tcp,
        string localDeviceId,
        string localDeviceName,
        LoggingService log,
        bool isHostSide)
    {
        _tcp = tcp;
        _stream = tcp.GetStream();
        _localDeviceId = localDeviceId;
        _localDeviceName = localDeviceName;
        _log = log;
        _isHostSide = isHostSide;
        try
        {
            RemoteEndPoint = (IPEndPoint?)tcp.Client.RemoteEndPoint;
        }
        catch
        {
            RemoteEndPoint = null;
        }
    }

    /// <summary>Starts the background receive loop. Idempotent; must be called after subscribing.</summary>
    public void Start()
    {
        if (Interlocked.CompareExchange(ref _started, 1, 0) != 0) return;
        _ = Task.Run(ReceiveLoopAsync);
    }

    public Task SendConnectRequestAsync(
        string sessionId,
        string targetDeviceId,
        string clientPublicKeyBase64,
        string candidatesJson,
        bool enableEncryption = true,
        string? ltoken = null,
        bool sameAccountConnect = false,
        bool viewOnly = false)
    {
        // LAN never sends an ltoken and never claims same-account: access code only.
        using var candDoc = JsonDocument.Parse(string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson);
        return SendJsonAsync(new
        {
            type = "connect_request",
            sessionId,
            targetDeviceId,
            clientDeviceId = _localDeviceId,
            clientName = _localDeviceName,
            clientPublicKey = clientPublicKeyBase64,
            enableEncryption,
            viewOnly,
            clientVersion = AppVersionInfo.Current,
            candidates = candDoc.RootElement
        });
    }

    public Task SendConnectChallengeAsync(
        string sessionId,
        string targetClientDeviceId,
        string hostPublicKeyBase64,
        string hostChallengeNonceBase64,
        bool enableEncryption = true,
        bool webrtcSupported = true)
    {
        return SendJsonAsync(new
        {
            type = "connect_challenge",
            sessionId,
            targetClientDeviceId,
            hostDeviceId = _localDeviceId,
            hostName = _localDeviceName,
            hostPublicKey = hostPublicKeyBase64,
            hostChallengeNonce = hostChallengeNonceBase64,
            enableEncryption,
            hostVersion = AppVersionInfo.Current
        });
    }

    public Task SendConnectAuthAsync(string sessionId, string targetDeviceId, string authTagBase64)
    {
        return SendJsonAsync(new
        {
            type = "connect_auth",
            sessionId,
            targetDeviceId,
            clientDeviceId = _localDeviceId,
            authTag = authTagBase64
        });
    }

    public async Task SendConnectAuthVerifiedAsync(string sessionId, string targetClientDeviceId, string hostVersion)
    {
        await SendJsonAsync(new
        {
            type = "connect_auth_verified",
            sessionId,
            targetClientDeviceId,
            hostDeviceId = _localDeviceId,
            hostVersion
        });
        AuthVerifiedSent?.Invoke();
    }

    public Task SendVersionReportAsync(string sessionId, string version)
    {
        return SendJsonAsync(new
        {
            type = "session_version_report",
            sessionId,
            version
        });
    }

    public Task SendBridgeCandidatesAsync(string sessionId, string candidatesJson, string? audioCandidatesJson = null)
    {
        using var candDoc = JsonDocument.Parse(string.IsNullOrWhiteSpace(candidatesJson) ? "[]" : candidatesJson);
        using var audioCandDoc =
            JsonDocument.Parse(string.IsNullOrWhiteSpace(audioCandidatesJson) ? "[]" : audioCandidatesJson);
        return SendJsonAsync(new
        {
            type = "bridge_candidates",
            sessionId,
            candidates = candDoc.RootElement,
            audioCandidates = audioCandDoc.RootElement,
            transportCaps = new[] { "kcp-v1", "audio-sep-v2" }
        });
    }

    public async Task SendRelayFallbackAsync(string sessionId, string channel = "video")
    {
        // LAN has no relay: acknowledge immediately with an empty token so the
        // session flows fail fast instead of waiting out the 4s relay timeout.
        await SendJsonAsync(new
        {
            type = "relay_fallback",
            sessionId,
            channel = string.IsNullOrWhiteSpace(channel) ? "video" : channel
        });
        RaiseRelayFallback(sessionId, channel);
    }

    public Task SendSessionConfirmAsync(string sessionId)
    {
        return SendJsonAsync(new
        {
            type = "session_confirm",
            sessionId,
            fromDeviceId = _localDeviceId
        });
    }

    public async Task SendConnectRejectAsync(string sessionId, string targetClientDeviceId, string code, string reason)
    {
        if (string.Equals(code, "INVALID_ACCESS_CODE", StringComparison.OrdinalIgnoreCase))
        {
            // Slow down access-code guessing: one second per failed attempt.
            try
            {
                await Task.Delay(1000);
            }
            catch
            {
            }
        }

        await SendJsonAsync(new
        {
            type = "connect_reject",
            sessionId,
            targetClientDeviceId,
            code,
            reason
        });
        RejectSent?.Invoke(code);
    }

    public Task SendSessionEndAsync(string sessionId, string targetDeviceId, string reason, string? role = null,
        bool failed = false)
    {
        // 1s cap: the peer may be on a half-dead TCP connection and the
        // close path must never block on it. The cloud WebSocket path is
        // untouched (this is the LAN channel only).
        return SendJsonAsync(new
        {
            type = "session_end",
            sessionId,
            targetDeviceId,
            reason,
            role,
            failed,
            fromDeviceId = _localDeviceId
        }, SessionEndSendTimeout);
    }

    // WebRTC is not used on the LAN path (KCP direct is preferred); the
    // interface members exist only so the shared session flows compile.
    public Task SendWebRtcAnswerAsync(string sessionId, string sdp) => Task.CompletedTask;

    public Task SendWebRtcIceAsync(string sessionId, string candidate, string? sdpMid, int sdpMLineIndex)
        => Task.CompletedTask;

    private async Task SendJsonAsync(object payload, TimeSpan? timeout = null)
    {
        if (_disposed != 0) throw new InvalidOperationException("LAN signaling channel is closed");
        string json = JsonSerializer.Serialize(payload);
        byte[] bytes = Encoding.UTF8.GetBytes(json + "\n");
        if (timeout == null)
        {
            await _sendLock.WaitAsync(_receiveCts.Token);
            try
            {
                await _stream.WriteAsync(bytes, _receiveCts.Token);
                await _stream.FlushAsync(_receiveCts.Token);
            }
            finally
            {
                _sendLock.Release();
            }

            return;
        }

        // Bounded send (session_end only): a half-dead TCP peer can stall
        // the lock wait, the write, or the flush for minutes. Cap all three
        // at the timeout via a token linked to _receiveCts, then give up:
        // one log line, no throw, no retry. If the channel itself was
        // disposed, the cancellation is real and still propagates.
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(_receiveCts.Token);
        timeoutCts.CancelAfter(timeout.Value);
        try
        {
            await _sendLock.WaitAsync(timeoutCts.Token);
            try
            {
                await _stream.WriteAsync(bytes, timeoutCts.Token);
                await _stream.FlushAsync(timeoutCts.Token);
            }
            finally
            {
                _sendLock.Release();
            }
        }
        catch (OperationCanceledException)
        {
            if (_receiveCts.IsCancellationRequested) throw;
            _log.Warn($"LAN signaling send timed out after {timeout.Value.TotalSeconds}s; giving up without retry");
        }
    }

    private async Task ReceiveLoopAsync()
    {
        var buffer = new byte[4096];
        using var line = new MemoryStream();
        try
        {
            while (!_receiveCts.IsCancellationRequested)
            {
                int read = await _stream.ReadAsync(buffer, _receiveCts.Token);
                if (read == 0) break;
                for (int i = 0; i < read; i++)
                {
                    byte b = buffer[i];
                    if (b == (byte)'\n')
                    {
                        string text = Encoding.UTF8.GetString(line.ToArray());
                        line.SetLength(0);
                        if (text.Length > 0) HandleMessage(text);
                        continue;
                    }

                    if (b == (byte)'\r') continue;
                    line.WriteByte(b);
                    if (line.Length > MaxMessageBytes)
                    {
                        _log.Warn("LAN signaling frame exceeded size limit; closing connection");
                        Dispose();
                        return;
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            _log.Warn($"LAN signaling receive loop ended: {ex.Message}");
        }
    }

    private void HandleMessage(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var typeEl)) return;
            string type = typeEl.GetString() ?? string.Empty;
            string sessionId = GetString(root, "sessionId");

            switch (type)
            {
                case "connect_request":
                {
                    IncomingConnect?.Invoke(new IncomingConnectEventArgs
                    {
                        SessionId = sessionId,
                        ClientDeviceId = GetString(root, "clientDeviceId"),
                        ClientName = GetString(root, "clientName", "Remote Peer"),
                        ControllerDeviceName = GetString(root, "clientName", "Remote Peer"),
                        ClientPublicKeyBase64 = GetString(root, "clientPublicKey"),
                        EnableEncryption = GetBool(root, "enableEncryption", true),
                        SameAccountVerified = false,
                        SameAccountAuthSecret = null,
                        ViewOnlyRequested = GetBool(root, "viewOnlyRequested", false) ||
                                            GetBool(root, "viewOnly", false),
                        WebRtcRequested = false,
                        CandidatesJson = root.TryGetProperty("candidates", out var c) ? c.GetRawText() : "[]",
                        ObservedClientIp = RemoteAddress?.ToString() ?? string.Empty
                    });
                    // Remember the peer version for the version handshake below.
                    string clientVersion = GetString(root, "clientVersion");
                    if (!string.IsNullOrEmpty(sessionId) && !string.IsNullOrEmpty(clientVersion))
                        _peerVersions[sessionId] = clientVersion;
                    break;
                }
                case "connect_challenge":
                {
                    ConnectChallengeReceived?.Invoke(new ConnectChallengeEventArgs
                    {
                        SessionId = sessionId,
                        HostDeviceId = GetString(root, "hostDeviceId"),
                        HostName = GetString(root, "hostName", "Osmium Host"),
                        HostPublicKeyBase64 = GetString(root, "hostPublicKey"),
                        HostChallengeNonceBase64 = GetString(root, "hostChallengeNonce"),
                        EnableEncryption = GetBool(root, "enableEncryption", true),
                        SameAccountAuthSecret = null,
                        StunHost = string.Empty,
                        StunPort = 0
                    });
                    string hostVersion = GetString(root, "hostVersion");
                    if (!string.IsNullOrEmpty(sessionId) && !string.IsNullOrEmpty(hostVersion))
                        _peerVersions[sessionId] = hostVersion;
                    break;
                }
                case "connect_auth":
                {
                    ConnectAuthReceived?.Invoke(new ConnectAuthEventArgs
                    {
                        SessionId = sessionId,
                        ClientDeviceId = GetString(root, "clientDeviceId"),
                        AuthTagBase64 = GetString(root, "authTag")
                    });
                    break;
                }
                case "connect_auth_verified":
                {
                    ConnectAuthVerified?.Invoke(new ConnectAuthVerifiedEventArgs
                    {
                        SessionId = sessionId,
                        HostDeviceId = GetString(root, "hostDeviceId")
                    });
                    string hostVersion = GetString(root, "hostVersion");
                    if (!string.IsNullOrEmpty(sessionId) && !string.IsNullOrEmpty(hostVersion))
                        _peerVersions[sessionId] = hostVersion;
                    break;
                }
                case "session_version_report":
                {
                    // We are the "server" here: decide compatibility locally and
                    // deliver the verdict to both sides.
                    string peerVersion = GetString(root, "version");
                    bool compatible = AppVersionInfo.IsVersionSupported(peerVersion) &&
                                      AppVersionInfo.IsVersionSupported(AppVersionInfo.Current);
                    string clientVersion = _isHostSide ? peerVersion : AppVersionInfo.Current;
                    string hostVersion = _isHostSide ? AppVersionInfo.Current : peerVersion;
                    string reason = compatible
                        ? string.Empty
                        : $"Version {peerVersion} is below minimum supported {AppVersionInfo.MinimumSupported}";
                    var args = new VersionCheckResultEventArgs
                    {
                        SessionId = sessionId,
                        Compatible = compatible,
                        Code = compatible ? "OK" : "VERSION_INCOMPATIBLE",
                        ClientVersion = clientVersion,
                        HostVersion = hostVersion,
                        Reason = reason,
                        WebRtc = false,
                        StunHost = string.Empty,
                        StunPort = 0
                    };
                    VersionCheckResultReceived?.Invoke(args);
                    _ = SendJsonAsync(new
                    {
                        type = "version_check_result",
                        sessionId,
                        compatible,
                        code = args.Code,
                        clientVersion,
                        hostVersion,
                        reason,
                        webrtc = false
                    });
                    break;
                }
                case "version_check_result":
                {
                    VersionCheckResultReceived?.Invoke(new VersionCheckResultEventArgs
                    {
                        SessionId = sessionId,
                        Compatible = GetBool(root, "compatible", false),
                        Code = GetString(root, "code", "VERSION_INCOMPATIBLE"),
                        ClientVersion = GetString(root, "clientVersion"),
                        HostVersion = GetString(root, "hostVersion"),
                        Reason = GetString(root, "reason"),
                        WebRtc = false,
                        StunHost = string.Empty,
                        StunPort = 0
                    });
                    break;
                }
                case "bridge_candidates":
                {
                    // Direct peer-to-peer: the peer's candidates are the bridge.
                    BridgeReady?.Invoke(new BridgeReadyEventArgs
                    {
                        SessionId = sessionId,
                        PeerDeviceId = GetString(root, "fromDeviceId", _localDeviceId),
                        CandidatesJson = root.TryGetProperty("candidates", out var c) ? c.GetRawText() : "[]",
                        AudioCandidatesJson = root.TryGetProperty("audioCandidates", out var ac)
                            ? ac.GetRawText()
                            : "[]",
                        StunHost = string.Empty,
                        StunPort = 0,
                        RelayToken = string.Empty,
                        RelayPath = "/relay",
                        AudioRelayToken = string.Empty,
                        AudioRelayPath = "/relay-audio",
                        KcpEnabled = true
                    });
                    break;
                }
                case "relay_fallback":
                {
                    RaiseRelayFallback(sessionId, GetString(root, "channel", "video"));
                    break;
                }
                case "session_confirm":
                {
                    SessionEstablishedReceived?.Invoke(new SessionEstablishedEventArgs
                    {
                        SessionId = sessionId,
                        StartedAtUnixMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                        ClientDeviceId = _isHostSide ? GetString(root, "fromDeviceId") : _localDeviceId,
                        HostDeviceId = _isHostSide ? _localDeviceId : GetString(root, "fromDeviceId")
                    });
                    break;
                }
                case "session_end":
                {
                    SessionEnded?.Invoke(
                        sessionId,
                        GetString(root, "fromDeviceId"),
                        GetString(root, "reason", "Peer ended session"));
                    break;
                }
                case "connect_reject":
                {
                    ConnectRejected?.Invoke(new ConnectRejectEventArgs
                    {
                        SessionId = sessionId,
                        Code = GetString(root, "code", "REJECTED"),
                        Reason = GetString(root, "reason"),
                        CooldownMs = GetInt(root, "remainingMs", GetInt(root, "cooldownMs", 0)),
                        Challenge = null
                    });
                    break;
                }
            }
        }
        catch (Exception ex)
        {
            _log.Warn($"Failed to parse LAN signaling message: {ex.Message}");
        }
    }

    private void RaiseRelayFallback(string sessionId, string? channel)
    {
        RelayFallbackReceived?.Invoke(new RelayFallbackEventArgs
        {
            SessionId = sessionId,
            Channel = string.IsNullOrWhiteSpace(channel) ? "video" : channel,
            RelayToken = string.Empty,
            RelayPath = "/relay",
            AudioRelayToken = string.Empty,
            AudioRelayPath = "/relay-audio",
            FromDeviceId = string.Empty
        });
    }

    private readonly Dictionary<string, string> _peerVersions = new(StringComparer.Ordinal);

    private static string GetString(JsonElement root, string name, string fallback = "")
    {
        return root.TryGetProperty(name, out var el) && el.ValueKind == JsonValueKind.String
            ? el.GetString() ?? fallback
            : fallback;
    }

    private static bool GetBool(JsonElement root, string name, bool fallback)
    {
        return root.TryGetProperty(name, out var el) && el.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? el.GetBoolean()
            : fallback;
    }

    private static int GetInt(JsonElement root, string name, int fallback)
    {
        return root.TryGetProperty(name, out var el) && el.ValueKind == JsonValueKind.Number &&
               el.TryGetInt32(out int v)
            ? v
            : fallback;
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        // Drain first, cancel second (rework-4): an in-flight session_end
        // send holds _sendLock, and its WriteAsync runs under a token
        // linked to _receiveCts. Cancelling first — the old order —
        // aborted the write and then closed the socket under it, which
        // is exactly how a fire-and-forget close step lost the message
        // the moment the outer finally disposed the channel
        // (ConnectToLanHostAsync finally on the client, the 300ms
        // delayed ReleaseLanChannel dispose on the host). Let the send
        // finish — it is capped at SessionEndSendTimeout inside
        // SendJsonAsync — before cancelling. A send stuck behind
        // another sender still gives up on its own 1s cap, and
        // anything still holding the lock after this wait is cancelled
        // below, so the wait cannot block Dispose indefinitely.
        try
        {
            if (_sendLock.Wait(DisposeSendDrainTimeout)) _sendLock.Release();
        }
        catch
        {
        }

        try
        {
            _receiveCts.Cancel();
        }
        catch
        {
        }

        try
        {
            _stream.Close();
        }
        catch
        {
        }

        try
        {
            _tcp.Close();
        }
        catch
        {
        }

        _receiveCts.Dispose();
        _sendLock.Dispose();
    }
}

/// <summary>
/// Listens on the LAN signaling port (default TCP 47800) and hands each
/// inbound connection to P2PCoordinator as an IncomingConnect. Only private
/// network addresses are accepted. Failed access-code attempts are rate
/// limited per source IP (5 failures -> 30s block), and INVALID_ACCESS_CODE
/// rejects are additionally delayed 1s by the channel.
/// </summary>
public sealed class LanSignalingServer : IDisposable
{
    public const int MaxPendingConnections = 8;
    public const int MaxAuthFailuresBeforeBlock = 5;
    public static readonly TimeSpan AuthBlockDuration = TimeSpan.FromSeconds(30);
    public static readonly TimeSpan FirstMessageTimeout = TimeSpan.FromSeconds(10);

    private readonly SettingsService _settings;
    private readonly LoggingService _log;
    private readonly Func<IncomingConnectEventArgs, ISessionSignaling, Task> _onIncomingConnect;
    private TcpListener? _listener;
    private CancellationTokenSource? _cts;
    private Task? _acceptTask;
    private int _pendingConnections;
    private int _disposed;

    private readonly object _failLock = new();
    private readonly Dictionary<string, (int Count, DateTimeOffset BlockedUntil)> _authFailures = new(StringComparer.Ordinal);

    public bool IsRunning => _listener != null;

    public int Port { get; private set; } = LanNetwork.DefaultSignalingPort;

    public LanSignalingServer(
        SettingsService settings,
        LoggingService log,
        Func<IncomingConnectEventArgs, ISessionSignaling, Task> onIncomingConnect)
    {
        _settings = settings;
        _log = log;
        _onIncomingConnect = onIncomingConnect;
    }

    public void Start()
    {
        if (_disposed != 0 || _listener != null) return;
        int port = _settings.Settings.LanPort is >= 1 and <= 65535
            ? _settings.Settings.LanPort
            : LanNetwork.DefaultSignalingPort;
        var listener = new TcpListener(IPAddress.Any, port);
        try
        {
            listener.Start();
        }
        catch (Exception ex)
        {
            _log.Warn($"LAN signaling server failed to listen on TCP {port}: {ex.Message}");
            return;
        }

        Port = port;
        _listener = listener;
        _cts = new CancellationTokenSource();
        _acceptTask = Task.Run(() => AcceptLoopAsync(_cts.Token));
        _log.Info($"LAN signaling server listening on TCP {port}");
    }

    public void Stop()
    {
        var listener = Interlocked.Exchange(ref _listener, null);
        if (listener == null) return;
        try
        {
            _cts?.Cancel();
        }
        catch
        {
        }

        try
        {
            listener.Stop();
        }
        catch
        {
        }

        _cts?.Dispose();
        _cts = null;
        _acceptTask = null;
        _log.Info("LAN signaling server stopped");
    }

    private async Task AcceptLoopAsync(CancellationToken ct)
    {
        var listener = _listener;
        if (listener == null) return;
        while (!ct.IsCancellationRequested)
        {
            TcpClient tcp;
            try
            {
                tcp = await listener.AcceptTcpClientAsync(ct);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception ex)
            {
                _log.Warn($"LAN accept failed: {ex.Message}");
                return;
            }

            _ = Task.Run(() => HandleConnectionAsync(tcp), ct);
        }
    }

    private async Task HandleConnectionAsync(TcpClient tcp)
    {
        IPAddress? remote = null;
        try
        {
            remote = ((IPEndPoint?)tcp.Client.RemoteEndPoint)?.Address;
        }
        catch
        {
        }

        if (remote == null || !LanNetwork.IsPrivateAddress(remote))
        {
            _log.Warn("LAN connection rejected: non-private source address");
            tcp.Close();
            return;
        }

        if (IsBlocked(remote))
        {
            _log.Warn($"LAN connection rejected: {remote} is temporarily blocked after failed access codes");
            tcp.Close();
            return;
        }

        if (Interlocked.Increment(ref _pendingConnections) > MaxPendingConnections)
        {
            Interlocked.Decrement(ref _pendingConnections);
            _log.Warn("LAN connection rejected: too many pending connections");
            tcp.Close();
            return;
        }

        LanSignalingChannel? channel = null;
        bool handedOff = false;
        try
        {
            var id = _settings.Identity;
            channel = new LanSignalingChannel(tcp, id.DeviceId, id.DeviceName, _log, isHostSide: true);
            channel.RejectSent += code =>
            {
                if (remote != null && string.Equals(code, "INVALID_ACCESS_CODE", StringComparison.OrdinalIgnoreCase))
                    RecordAuthFailure(remote);
            };
            channel.AuthVerifiedSent += () =>
            {
                if (remote != null) RecordAuthSuccess(remote);
            };

            var firstRequestTcs = new TaskCompletionSource<IncomingConnectEventArgs>(
                TaskCreationOptions.RunContinuationsAsynchronously);
            void OnFirstRequest(IncomingConnectEventArgs args) => firstRequestTcs.TrySetResult(args);
            channel.IncomingConnect += OnFirstRequest;
            channel.Start();

            using var timeoutCts = new CancellationTokenSource(FirstMessageTimeout);
            using var reg = timeoutCts.Token.Register(() => firstRequestTcs.TrySetCanceled());
            IncomingConnectEventArgs args;
            try
            {
                args = await firstRequestTcs.Task;
            }
            catch (OperationCanceledException)
            {
                _log.Warn($"LAN connection from {remote} closed: no connect_request within {FirstMessageTimeout.TotalSeconds}s");
                channel.Dispose();
                channel = null;
                return;
            }

            channel.IncomingConnect -= OnFirstRequest;
            handedOff = true;
            // The pending slot is held for the whole handshake (auth, approval,
            // bridge setup) and released when the coordinator's handler finishes,
            // whatever the outcome: established, rejected, timed out, or failed.
            // Previously the slot was never released for handed-off connections,
            // so every completed LAN handshake leaked one slot and the 9th
            // connection was rejected with "too many pending connections".
            // (All handshake waits inside the handler are time-boxed, so the
            // handler task always completes and the slot cannot leak this way.)
            try
            {
                _ = _onIncomingConnect(args, channel).ContinueWith(
                    t =>
                    {
                        _ = t.Exception; // Observe; the handler already logs its own errors.
                        Interlocked.Decrement(ref _pendingConnections);
                    },
                    CancellationToken.None,
                    TaskContinuationOptions.ExecuteSynchronously,
                    TaskScheduler.Default);
            }
            catch
            {
                // The handler could not even be started: release the slot here.
                Interlocked.Decrement(ref _pendingConnections);
                throw;
            }
        }
        catch (Exception ex)
        {
            _log.Warn($"LAN connection from {remote} failed: {ex.Message}");
            channel?.Dispose();
            try
            {
                tcp.Close();
            }
            catch
            {
            }
        }
        finally
        {
            if (!handedOff) Interlocked.Decrement(ref _pendingConnections);
        }
    }

    private bool IsBlocked(IPAddress remote)
    {
        lock (_failLock)
        {
            if (_authFailures.TryGetValue(remote.ToString(), out var entry) &&
                entry.BlockedUntil > DateTimeOffset.UtcNow)
            {
                return true;
            }

            return false;
        }
    }

    private void RecordAuthFailure(IPAddress remote)
    {
        lock (_failLock)
        {
            string key = remote.ToString();
            _authFailures.TryGetValue(key, out var entry);
            int count = entry.Count + 1;
            DateTimeOffset blockedUntil = entry.BlockedUntil;
            if (count >= MaxAuthFailuresBeforeBlock)
            {
                blockedUntil = DateTimeOffset.UtcNow + AuthBlockDuration;
                count = 0;
                _log.Warn($"LAN auth rate limit: {remote} blocked for {AuthBlockDuration.TotalSeconds}s after failed access codes");
            }

            _authFailures[key] = (count, blockedUntil);
        }
    }

    private void RecordAuthSuccess(IPAddress remote)
    {
        lock (_failLock)
        {
            _authFailures.Remove(remote.ToString());
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Stop();
    }
}
