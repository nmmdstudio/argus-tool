using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace Argus.Core.Sync;

/// <summary>
/// Detects local LAN and Tailscale/CGNAT IPv4 addresses from interface data
/// (no Tailscale SDK — sync-protocol-v1 §2/§4). Pure ordering logic is
/// separated for unit tests.
/// </summary>
public static class NetworkAddressDetector
{
    /// <summary>
    /// Candidate IPv4 host addresses ordered with primary LAN first, then
    /// Tailscale (<c>100.64.0.0/10</c>), then other routable addresses.
    /// </summary>
    public static IReadOnlyList<string> CandidateHostAddresses()
    {
        if (!OperatingSystem.IsWindows() && !OperatingSystem.IsLinux() && !OperatingSystem.IsMacOS())
        {
            return [];
        }

        var pairs = new List<(string Name, string IPv4)>();
        try
        {
            foreach (var networkInterface in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (networkInterface.OperationalStatus != OperationalStatus.Up ||
                    networkInterface.NetworkInterfaceType == NetworkInterfaceType.Loopback)
                {
                    continue;
                }
                foreach (var address in networkInterface.GetIPProperties().UnicastAddresses)
                {
                    if (address.Address.AddressFamily != AddressFamily.InterNetwork)
                    {
                        continue;
                    }
                    pairs.Add((networkInterface.Name, address.Address.ToString()));
                }
            }
        }
        catch (NetworkInformationException)
        {
            return [];
        }
        return ClassifyAndOrder(pairs);
    }

    /// <summary>
    /// Pure classification/ordering helper for unit tests:
    /// primary LAN private IPv4 (physical adapters) before other private LAN,
    /// before Tailscale <c>100.64.0.0/10</c>, before other routable addresses.
    /// Loopback (<c>127.0.0.0/8</c>) and link-local (<c>169.254.0.0/16</c>) are
    /// skipped; duplicates are dropped.
    /// </summary>
    public static IReadOnlyList<string> ClassifyAndOrder(IEnumerable<(string Name, string IPv4)> interfaces)
    {
        var primaryLan = new List<string>();
        var otherLan = new List<string>();
        var tailscale = new List<string>();
        var otherRoutable = new List<string>();
        var seen = new HashSet<string>();

        foreach (var (name, ipv4) in interfaces)
        {
            if (!seen.Add(ipv4)) continue;
            if (!TryGetOctets(ipv4, out var octets)) continue;

            // Ignore loopback (127.0.0.0/8) and link-local (169.254.0.0/16).
            if (octets[0] == 127 || (octets[0] == 169 && octets[1] == 254)) continue;

            if (IsTailscaleIpv4(octets))
            {
                tailscale.Add(ipv4);
            }
            else if (IsPrivateLanIpv4(octets))
            {
                if (IsPrimaryAdapterName(name))
                {
                    primaryLan.Add(ipv4);
                }
                else
                {
                    otherLan.Add(ipv4);
                }
            }
            else
            {
                otherRoutable.Add(ipv4);
            }
        }

        return [.. primaryLan, .. otherLan, .. tailscale, .. otherRoutable];
    }

    /// <summary>True if an IPv4 address falls within Tailscale's CGNAT range (<c>100.64.0.0/10</c>).</summary>
    public static bool IsTailscaleIpv4(string ipv4) =>
        TryGetOctets(ipv4, out var octets) && IsTailscaleIpv4(octets);

    private static bool IsTailscaleIpv4(byte[] octets) =>
        octets[0] == 100 && octets[1] is >= 64 and <= 127;

    private static bool IsPrivateLanIpv4(byte[] octets) =>
        octets[0] == 10
        || (octets[0] == 192 && octets[1] == 168)
        || (octets[0] == 172 && octets[1] is >= 16 and <= 31);

    /// <summary>Physical adapters report as "Ethernet"/"Wi-Fi" (localized variants excluded for now).</summary>
    private static bool IsPrimaryAdapterName(string name) =>
        name.StartsWith("Ethernet", StringComparison.OrdinalIgnoreCase)
        || name.StartsWith("Wi-Fi", StringComparison.OrdinalIgnoreCase)
        || name.StartsWith("WLAN", StringComparison.OrdinalIgnoreCase);

    private static bool TryGetOctets(string ipv4, out byte[] octets)
    {
        octets = [];
        if (!IPAddress.TryParse(ipv4, out var address) ||
            address.AddressFamily != AddressFamily.InterNetwork)
        {
            return false;
        }
        var bytes = address.GetAddressBytes();
        if (bytes.Length != 4)
        {
            return false;
        }
        octets = bytes;
        return true;
    }
}
