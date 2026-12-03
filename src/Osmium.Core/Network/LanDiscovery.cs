using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Osmium.Core.Models;
using Osmium.Core.Services;

namespace Osmium.Core.Network;

/// <summary>One LAN peer seen via UDP discovery.</summary>
public sealed class LanAnnouncement
{
    public required string DeviceId { get; init; }
    public string DeviceName { get; init; } = string.Empty;
    public IReadOnlyList<string> IpAddresses { get; init; } = [];
    public int Port { get; init; } = LanNetwork.DefaultSignalingPort;
    public string Version { get; init; } = string.Empty;
    public bool AllowRemote { get; init; }
    public DateTimeOffset LastSeenUtc { get; set; } = DateTimeOffset.UtcNow;

    /// <summary>Best address to connect to from this machine (same /24 preferred).</summary>
    public string? BestAddress(IReadOnlyList<IPAddress> localAddresses)
        => LanNetwork.PickBestAddress(IpAddresses, localAddresses);
}

/// <summary>
/// UDP discovery on port 47801. One instance per process owns the single UDP
/// socket: it broadcasts our own announce every 5s (only when LAN incoming
/// connections are allowed), answers lan_discover queries with a unicast
/// announce, and collects peers' announces. Peers not seen for 15s expire.
/// Only datagrams from private addresses are accepted, and our own device id
/// is ignored.
/// </summary>
public sealed class LanDiscovery : IDisposable
{
    public static readonly TimeSpan BeaconInterval = TimeSpan.FromSeconds(5);
    public static readonly TimeSpan PeerExpiry = TimeSpan.FromSeconds(15);

    private readonly SettingsService _settings;
    private readonly LoggingService _log;
    private readonly object _peersLock = new();
    private readonly Dictionary<string, LanAnnouncement> _peers = new(StringComparer.Ordinal);
    private UdpClient? _udp;
    private CancellationTokenSource? _cts;
    private Timer? _beaconTimer;
    private Timer? _pruneTimer;
    private int _disposed;

    public event Action<LanAnnouncement>? PeerFound;
    public event Action<string>? PeerLost;

    public bool IsRunning => _udp != null;

    public IReadOnlyList<LanAnnouncement> Peers
    {
        get
        {
            lock (_peersLock)
            {
                return _peers.Values.OrderBy(p => p.DeviceName, StringComparer.OrdinalIgnoreCase).ToList();
            }
        }
    }

    public LanDiscovery(SettingsService settings, LoggingService log)
    {
        _settings = settings;
        _log = log;
    }

    public void Start()
    {
        if (_disposed != 0 || _udp != null) return;
        UdpClient udp;
        try
        {
            udp = new UdpClient();
            udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            udp.Client.Bind(new IPEndPoint(IPAddress.Any, LanNetwork.DiscoveryPort));
            udp.EnableBroadcast = true;
        }
        catch (Exception ex)
        {
            try
            {
                udp.Dispose();
            }
            catch
            {
            }

            _log.Warn($"LAN discovery unavailable (UDP {LanNetwork.DiscoveryPort}): {ex.Message}");
            return;
        }

        _udp = udp;
        _cts = new CancellationTokenSource();
        _ = Task.Run(() => ReceiveLoopAsync(_cts.Token));
        _beaconTimer = new Timer(_ => SendAnnounce(), null, TimeSpan.Zero, BeaconInterval);
        _pruneTimer = new Timer(_ => PruneStalePeers(), null, PeerExpiry, PeerExpiry);
        _log.Info($"LAN discovery listening on UDP {LanNetwork.DiscoveryPort}");
    }

    public void Stop()
    {
        var udp = Interlocked.Exchange(ref _udp, null);
        if (udp == null) return;
        try
        {
            _cts?.Cancel();
        }
        catch
        {
        }

        try
        {
            udp.Close();
        }
        catch
        {
        }

        _beaconTimer?.Dispose();
        _beaconTimer = null;
        _pruneTimer?.Dispose();
        _pruneTimer = null;
        _cts?.Dispose();
        _cts = null;
        lock (_peersLock)
        {
            _peers.Clear();
        }
    }

    /// <summary>Broadcast a discovery query and wait briefly for replies.</summary>
    public async Task RefreshAsync(TimeSpan? wait = null)
    {
        SendDiscoverQuery();
        try
        {
            await Task.Delay(wait ?? TimeSpan.FromSeconds(3));
        }
        catch
        {
        }
    }

    public void SendDiscoverQuery()
    {
        var udp = _udp;
        if (udp == null) return;
        string json = JsonSerializer.Serialize(new
        {
            type = "lan_discover",
            deviceId = _settings.Identity.DeviceId
        });
        byte[] bytes = Encoding.UTF8.GetBytes(json);
        foreach (var broadcast in LanNetwork.GetBroadcastAddresses())
        {
            SendUdpAsync(udp, bytes, new IPEndPoint(broadcast, LanNetwork.DiscoveryPort));
        }
    }

    private static async void SendUdpAsync(UdpClient udp, byte[] bytes, IPEndPoint target)
    {
        try
        {
            await udp.SendAsync(bytes, bytes.Length, target);
        }
        catch
        {
            // Best effort: discovery is advisory, never fatal.
        }
    }

    private void SendAnnounce()
    {
        var udp = _udp;
        if (udp == null) return;
        var s = _settings.Settings;
        if (!s.LanEnabled || !s.LanAllowIncoming) return;
        var ips = LanNetwork.GetLocalLanAddresses().Select(ip => ip.ToString()).ToList();
        if (ips.Count == 0) return;
        string json = JsonSerializer.Serialize(new
        {
            type = "lan_announce",
            deviceId = _settings.Identity.DeviceId,
            deviceName = _settings.Identity.DeviceName,
            ips,
            port = s.LanPort is >= 1 and <= 65535 ? s.LanPort : LanNetwork.DefaultSignalingPort,
            version = AppVersionInfo.Current,
            allowRemote = _settings.Settings.AllowRemoteControl
        });
        byte[] bytes = Encoding.UTF8.GetBytes(json);
        foreach (var broadcast in LanNetwork.GetBroadcastAddresses())
        {
            SendUdpAsync(udp, bytes, new IPEndPoint(broadcast, LanNetwork.DiscoveryPort));
        }
    }

    private void SendAnnounceUnicast(IPEndPoint target)
    {
        var udp = _udp;
        if (udp == null) return;
        var s = _settings.Settings;
        if (!s.LanEnabled) return;
        var ips = LanNetwork.GetLocalLanAddresses().Select(ip => ip.ToString()).ToList();
        if (ips.Count == 0) return;
        string json = JsonSerializer.Serialize(new
        {
            type = "lan_announce",
            deviceId = _settings.Identity.DeviceId,
            deviceName = _settings.Identity.DeviceName,
            ips,
            port = s.LanPort is >= 1 and <= 65535 ? s.LanPort : LanNetwork.DefaultSignalingPort,
            version = AppVersionInfo.Current,
            allowRemote = s.LanAllowIncoming && _settings.Settings.AllowRemoteControl
        });
        byte[] bytes = Encoding.UTF8.GetBytes(json);
        SendUdpAsync(udp, bytes, target);
    }

    private async Task ReceiveLoopAsync(CancellationToken ct)
    {
        var udp = _udp;
        if (udp == null) return;
        while (!ct.IsCancellationRequested)
        {
            UdpReceiveResult res;
            try
            {
                // No CancellationToken overload on net8.0: Stop() closes the
                // socket, which unblocks this receive with ObjectDisposedException.
                res = await udp.ReceiveAsync();
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (ObjectDisposedException)
            {
                return;
            }
            catch (Exception ex)
            {
                _log.Warn($"LAN discovery receive failed: {ex.Message}");
                return;
            }

            HandleDatagram(res.Buffer, res.RemoteEndPoint);
        }
    }

    private void HandleDatagram(byte[] data, IPEndPoint from)
    {
        if (!LanNetwork.IsPrivateAddress(from.Address)) return;
        if (data.Length is 0 or > 4096) return;
        string text;
        try
        {
            text = Encoding.UTF8.GetString(data);
        }
        catch
        {
            return;
        }

        try
        {
            using var doc = JsonDocument.Parse(text);
            var root = doc.RootElement;
            string type = root.TryGetProperty("type", out var t) && t.ValueKind == JsonValueKind.String
                ? t.GetString() ?? string.Empty
                : string.Empty;
            string senderId = root.TryGetProperty("deviceId", out var d) && d.ValueKind == JsonValueKind.String
                ? d.GetString() ?? string.Empty
                : string.Empty;
            if (string.Equals(senderId, _settings.Identity.DeviceId, StringComparison.Ordinal)) return;

            switch (type)
            {
                case "lan_discover":
                    SendAnnounceUnicast(from);
                    break;
                case "lan_announce":
                {
                    var ips = new List<string>();
                    if (root.TryGetProperty("ips", out var ipsEl) && ipsEl.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var item in ipsEl.EnumerateArray())
                        {
                            if (item.ValueKind == JsonValueKind.String &&
                                IPAddress.TryParse(item.GetString(), out var ip) &&
                                LanNetwork.IsPrivateAddress(ip))
                            {
                                ips.Add(ip.ToString());
                            }
                        }
                    }

                    if (ips.Count == 0) return;
                    var announcement = new LanAnnouncement
                    {
                        DeviceId = senderId,
                        DeviceName = root.TryGetProperty("deviceName", out var n) &&
                                     n.ValueKind == JsonValueKind.String
                            ? n.GetString() ?? senderId
                            : senderId,
                        IpAddresses = ips,
                        Port = root.TryGetProperty("port", out var p) && p.ValueKind == JsonValueKind.Number &&
                               p.TryGetInt32(out int port) && port is >= 1 and <= 65535
                            ? port
                            : LanNetwork.DefaultSignalingPort,
                        Version = root.TryGetProperty("version", out var v) && v.ValueKind == JsonValueKind.String
                            ? v.GetString() ?? string.Empty
                            : string.Empty,
                        AllowRemote = root.TryGetProperty("allowRemote", out var ar) &&
                                      ar.ValueKind == JsonValueKind.True,
                        LastSeenUtc = DateTimeOffset.UtcNow
                    };
                    lock (_peersLock)
                    {
                        _peers[announcement.DeviceId] = announcement;
                    }

                    PeerFound?.Invoke(announcement);
                    break;
                }
            }
        }
        catch
        {
            // Malformed datagrams are ignored.
        }
    }

    private void PruneStalePeers()
    {
        var now = DateTimeOffset.UtcNow;
        var expired = new List<string>();
        lock (_peersLock)
        {
            foreach (var pair in _peers)
            {
                if (now - pair.Value.LastSeenUtc > PeerExpiry) expired.Add(pair.Key);
            }

            foreach (string id in expired) _peers.Remove(id);
        }

        foreach (string id in expired) PeerLost?.Invoke(id);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Stop();
    }
}
