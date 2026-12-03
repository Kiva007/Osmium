using System.Collections.Concurrent;
using System.Net;
using Osmium.Core.Models;

namespace Osmium.Core.Network;

/// <summary>
/// LAN direct path (Win to Win v1). The client entry point opens a direct TCP
/// channel to the host and then runs the shared ConnectToRemoteAsync flow over
/// that channel instead of the cloud SignalingClient. The host entry point is
/// invoked by LanSignalingServer for each inbound connection and runs the
/// shared HandleIncomingConnectAsync flow over the accepted channel.
/// No account, no ltoken, no same-account secret: authentication is the
/// fixed/temporary access code only, exactly as verified on the cloud path.
/// </summary>
public sealed partial class P2PCoordinator : IDisposable
{
    // sessionId -> LAN channel for sessions currently running over LAN.
    // Used to route session_confirm / session_end past the cloud SignalingClient.
    private readonly ConcurrentDictionary<string, ISessionSignaling> _lanChannels = new(StringComparer.Ordinal);

    /// <summary>Called by LanSignalingServer for an inbound LAN connection.</summary>
    public Task HandleLanIncomingConnectAsync(IncomingConnectEventArgs args, ISessionSignaling channel)
        => HandleIncomingConnectAsync(args, channel, lanMode: true);

    /// <summary>
    /// Connects to a LAN host at <paramref name="hostAddress"/>:<paramref name="port"/>
    /// using only the access code. <paramref name="targetDeviceId"/> is the host's
    /// device id when known (discovery); pass null for a manual IP entry, in which
    /// case the host's real device id from the challenge is used for recent
    /// sessions and per-host profiles.
    /// </summary>
    public async Task<(bool success, string message)> ConnectToLanHostAsync(
        IPAddress hostAddress,
        int port,
        string accessCode,
        string? targetDeviceId = null,
        bool viewOnly = false,
        CancellationToken ct = default)
    {
        if (IsHostStreaming)
        {
            return (false,
                Tr("Conn_BlockedWhileHost",
                    "Cannot control other devices while this computer is being remotely controlled"));
        }

        if (!_settings.Settings.LanEnabled)
        {
            return (false, "LAN direct connection is disabled (Settings > Network > LAN)");
        }

        if (string.IsNullOrWhiteSpace(accessCode))
        {
            return (false, Tr("Conn_EmptyCode", "Please enter an access code"));
        }

        if (hostAddress == null || !LanNetwork.IsPrivateAddress(hostAddress))
        {
            return (false, "LAN target must be a private network address (10/8, 172.16/12, 192.168/16, 169.254/16)");
        }

        if (port is < 1 or > 65535)
        {
            return (false, "Invalid LAN port");
        }

        string target = string.IsNullOrWhiteSpace(targetDeviceId)
            ? string.Empty
            : DeviceIdentity.NormalizeDeviceId(targetDeviceId);

        LanSignalingChannel? channel = null;
        try
        {
            channel = await LanSignalingChannel.ConnectAsync(
                hostAddress,
                port,
                _settings.Identity.DeviceId,
                _settings.Identity.DeviceName,
                _log,
                ct);
            channel.Start();
            return await ConnectToRemoteAsync(
                target,
                accessCode,
                ct,
                sameAccountConnect: false,
                viewOnly: viewOnly,
                signalingOverride: channel,
                lanMode: true);
        }
        catch (OperationCanceledException)
        {
            return (false, Tr("Conn_Timeout", "Connection timed out or canceled"));
        }
        catch (Exception ex)
        {
            _log.Warn($"LAN connect to {hostAddress}:{port} failed: {ex.Message}");
            return (false, ex.Message);
        }
        finally
        {
            channel?.Dispose();
        }
    }

    internal void RegisterLanChannel(string sessionId, ISessionSignaling channel)
    {
        if (!string.IsNullOrEmpty(sessionId)) _lanChannels[sessionId] = channel;
    }

    internal bool TryGetLanChannel(string sessionId, out ISessionSignaling channel)
    {
        channel = null!;
        return !string.IsNullOrEmpty(sessionId) && _lanChannels.TryGetValue(sessionId, out channel!);
    }

    /// <summary>
    /// Unregisters a LAN channel and disposes it after a short delay so an
    /// in-flight session_end send is not cut off. Also unsubscribes the
    /// coordinator-level session handlers from the channel.
    /// </summary>
    internal void ReleaseLanChannel(string sessionId)
    {
        if (string.IsNullOrEmpty(sessionId)) return;
        if (!_lanChannels.TryRemove(sessionId, out var channel)) return;
        channel.SessionEstablishedReceived -= OnSignalingSessionEstablished;
        channel.SessionEnded -= OnSignalingSessionEnded;
        if (channel is IDisposable disposable)
        {
            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(300);
                }
                catch
                {
                }

                disposable.Dispose();
            });
        }
    }

    private Task SendSessionConfirmForSessionAsync(string sessionId)
    {
        if (string.IsNullOrWhiteSpace(sessionId)) return Task.CompletedTask;
        if (TryGetLanChannel(sessionId, out var lan)) return lan.SendSessionConfirmAsync(sessionId);
        return _signaling.SendSessionConfirmAsync(sessionId);
    }

    private Task SendSessionEndForSessionAsync(
        string sessionId,
        string targetDeviceId,
        string reason,
        string? role = null,
        bool failed = false)
    {
        if (TryGetLanChannel(sessionId, out var lan))
            return lan.SendSessionEndAsync(sessionId, targetDeviceId, reason, role, failed);
        return _signaling.SendSessionEndAsync(sessionId, targetDeviceId, reason, role, failed);
    }
}
