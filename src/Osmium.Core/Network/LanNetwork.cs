using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace Osmium.Core.Network;

/// <summary>
/// LAN helpers shared by the LAN signaling transport and discovery.
/// v1 is IPv4 only: only RFC 1918 private addresses and link-local addresses
/// (10/8, 172.16/12, 192.168/16, 169.254/16) are accepted as LAN peers.
/// Loopback is deliberately NOT treated as a LAN address, so a LAN session
/// always goes between two distinct machines on the same network.
/// </summary>
public static class LanNetwork
{
    public const int DefaultSignalingPort = 47800;
    public const int DiscoveryPort = 47801;

    public static bool IsPrivateAddress(IPAddress? address)
    {
        if (address == null || address.AddressFamily != AddressFamily.InterNetwork) return false;
        byte[] b = address.GetAddressBytes();
        if (b[0] == 10) return true;
        if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
        if (b[0] == 192 && b[1] == 168) return true;
        if (b[0] == 169 && b[1] == 254) return true;
        return false;
    }

    public static bool IsLinkLocalAddress(IPAddress? address)
    {
        if (address == null || address.AddressFamily != AddressFamily.InterNetwork) return false;
        byte[] b = address.GetAddressBytes();
        return b[0] == 169 && b[1] == 254;
    }

    /// <summary>All private IPv4 addresses of up, non-loopback interfaces.</summary>
    public static IReadOnlyList<IPAddress> GetLocalLanAddresses()
    {
        var result = new List<IPAddress>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            var props = nic.GetIPProperties();
            foreach (var unicast in props.UnicastAddresses)
            {
                if (unicast.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                if (!IsPrivateAddress(unicast.Address)) continue;
                if (!result.Contains(unicast.Address)) result.Add(unicast.Address);
            }
        }

        return result;
    }

    /// <summary>Broadcast address of every up interface that has a private IPv4 address.</summary>
    public static IReadOnlyList<IPAddress> GetBroadcastAddresses()
    {
        var result = new List<IPAddress>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up) continue;
            if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            var props = nic.GetIPProperties();
            foreach (var unicast in props.UnicastAddresses)
            {
                if (unicast.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                if (!IsPrivateAddress(unicast.Address)) continue;
                if (unicast.IPv4Mask == null) continue;
                byte[] ip = unicast.Address.GetAddressBytes();
                byte[] mask = unicast.IPv4Mask.GetAddressBytes();
                byte[] broadcast = new byte[4];
                for (int i = 0; i < 4; i++) broadcast[i] = (byte)(ip[i] | ~mask[i]);
                var bc = new IPAddress(broadcast);
                if (!result.Contains(bc)) result.Add(bc);
            }
        }

        if (result.Count == 0) result.Add(IPAddress.Broadcast);
        return result;
    }

    /// <summary>
    /// Parses user input such as "192.168.1.10" or "192.168.1.10:47800".
    /// The address must be a private IPv4 address; the port defaults to 47800.
    /// </summary>
    public static bool TryParseLanEndpoint(string? input, out IPAddress address, out int port)
    {
        address = IPAddress.None;
        port = DefaultSignalingPort;
        if (string.IsNullOrWhiteSpace(input)) return false;
        string text = input.Trim();
        string hostPart = text;
        string? portPart = null;
        int colon = text.LastIndexOf(':');
        if (colon >= 0)
        {
            hostPart = text[..colon];
            portPart = text[(colon + 1)..];
        }

        if (!IPAddress.TryParse(hostPart, out var parsed)) return false;
        if (!IsPrivateAddress(parsed)) return false;
        if (portPart != null)
        {
            if (!int.TryParse(portPart, out int p) || p is < 1 or > 65535) return false;
            port = p;
        }

        address = parsed;
        return true;
    }

    /// <summary>
    /// Picks the best address of a discovered peer: prefer one on the same /24
    /// as one of our own LAN addresses, otherwise the first candidate.
    /// </summary>
    public static string? PickBestAddress(IReadOnlyList<string> candidates, IReadOnlyList<IPAddress> localAddresses)
    {
        if (candidates.Count == 0) return null;
        foreach (string candidate in candidates)
        {
            if (!IPAddress.TryParse(candidate, out var ip)) continue;
            byte[] b = ip.GetAddressBytes();
            foreach (var local in localAddresses)
            {
                byte[] lb = local.GetAddressBytes();
                if (b[0] == lb[0] && b[1] == lb[1] && b[2] == lb[2]) return candidate;
            }
        }

        return candidates[0];
    }
}
