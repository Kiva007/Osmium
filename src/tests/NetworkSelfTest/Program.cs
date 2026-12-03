using System.Net;
using System.Net.Sockets;
using Osmium.Core.Network;

var window = new RelaySendWindow();
int initial = window.Available;
window.Sent(initial);
Check(window.Available == 0 && window.InFlight == initial);
Check(!window.Acknowledge(initial + 1, 100));
Check(window.Acknowledge(1024, 100));
Check(!window.Acknowledge(1024, 150));
Check(window.Available == 1024);
Check(window.Acknowledge(initial / 2, 1100));
Check(window.Available == 0);
Check(window.Acknowledge(initial, 1200));
Check(window.Available == 48 * 1024 && window.InFlight == 0);

using var listener = new TcpListener(IPAddress.Loopback, 0);
listener.Start();
using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
using var socket = await StaggeredTcpConnect.ConnectAsync(
    [IPAddress.Parse("127.0.0.2"), IPAddress.Loopback], ((IPEndPoint)listener.LocalEndpoint).Port,
    () => new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp), timeout.Token);
Check(((IPEndPoint)socket.RemoteEndPoint!).Address.Equals(IPAddress.Loopback));
Console.WriteLine("Relay send window and connection fallback passed.");


// LAN helpers: only RFC 1918 private + link-local IPv4 addresses are accepted.
Check(LanNetwork.IsPrivateAddress(IPAddress.Parse("10.0.0.5")));
Check(LanNetwork.IsPrivateAddress(IPAddress.Parse("172.16.0.1")));
Check(LanNetwork.IsPrivateAddress(IPAddress.Parse("172.31.255.255")));
Check(!LanNetwork.IsPrivateAddress(IPAddress.Parse("172.32.0.1")));
Check(LanNetwork.IsPrivateAddress(IPAddress.Parse("192.168.1.10")));
Check(LanNetwork.IsPrivateAddress(IPAddress.Parse("169.254.10.20")));
Check(!LanNetwork.IsPrivateAddress(IPAddress.Parse("8.8.8.8")));
Check(!LanNetwork.IsPrivateAddress(IPAddress.Parse("127.0.0.1")));
Check(!LanNetwork.IsPrivateAddress(IPAddress.Parse("::1")));
Check(!LanNetwork.IsPrivateAddress(null));

Check(LanNetwork.TryParseLanEndpoint("192.168.1.10", out IPAddress lanIp, out int lanPort) &&
      lanIp.ToString() == "192.168.1.10" && lanPort == 47800);
Check(LanNetwork.TryParseLanEndpoint("10.0.0.2:47801", out lanIp, out lanPort) && lanPort == 47801);
Check(!LanNetwork.TryParseLanEndpoint("8.8.8.8:47800", out _, out _));
Check(!LanNetwork.TryParseLanEndpoint("192.168.1.10:0", out _, out _));
Check(!LanNetwork.TryParseLanEndpoint("192.168.1.10:70000", out _, out _));
Check(!LanNetwork.TryParseLanEndpoint("not-an-ip", out _, out _));
Check(!LanNetwork.TryParseLanEndpoint("", out _, out _));

string? best = LanNetwork.PickBestAddress(["192.168.2.5", "192.168.1.9"], [IPAddress.Parse("192.168.1.50")]);
Check(best == "192.168.1.9");
Check(LanNetwork.PickBestAddress([], [IPAddress.Parse("192.168.1.50")]) == null);
Console.WriteLine("LAN network helpers passed.");

static void Check(bool condition)
{
    if (!condition) throw new InvalidOperationException("Network self-test failed.");
}
