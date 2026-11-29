using System.Net;
using System.Net.Http;

namespace Osmium.Core.Network;

// Wraps the system proxy so toggling the setting applies to long-lived clients without recreating them.
// TUN/VPN adapters capture traffic below this layer and are not affected.
public sealed class LocalProxyPolicy : IWebProxy
{
    public static readonly LocalProxyPolicy Instance = new();

    public static volatile bool Bypass = true;

    public ICredentials? Credentials
    {
        get => HttpClient.DefaultProxy.Credentials;
        set => HttpClient.DefaultProxy.Credentials = value;
    }

    public Uri? GetProxy(Uri destination) => HttpClient.DefaultProxy.GetProxy(destination);

    public bool IsBypassed(Uri host) => Bypass || HttpClient.DefaultProxy.IsBypassed(host);
}
