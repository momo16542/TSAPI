using System.Net;
using System.Net.Sockets;

namespace TS.API.ExtData;

/// <summary>CIDR 白名單比對與來源 IP 取得。</summary>
public static class IpAllowList
{
    /// <summary>
    /// 來源 IP 是否落在任一 CIDR。IPv4-mapped IPv6（::ffff:a.b.c.d）一律先轉回 IPv4 再比，
    /// 否則同一台機器的 IPv4 白名單會因為連線堆疊回報成 mapped 形式而被擋。
    /// 格式錯的 CIDR 視為不符（不丟例外），一筆打錯不會讓整個白名單失效，也不會變成全開。
    /// </summary>
    public static bool Contains(IEnumerable<string> cidrs, IPAddress ip)
    {
        var a = Normalize(ip);
        foreach (var c in cidrs)
            if (TryParseCidr(c, out var net, out var len) && Match(net, len, a)) return true;
        return false;
    }

    public static bool TryParseCidr(string? cidr, out IPAddress network, out int prefix)
    {
        network = IPAddress.None;
        prefix = -1;
        if (string.IsNullOrWhiteSpace(cidr)) return false;
        var s = cidr.Trim();
        var slash = s.IndexOf('/');
        if (slash <= 0 || slash != s.LastIndexOf('/')) return false;
        if (!TryParseStrict(s[..slash], out var addr)) return false;
        if (!int.TryParse(s[(slash + 1)..], System.Globalization.NumberStyles.None,
                System.Globalization.CultureInfo.InvariantCulture, out var len)) return false;

        // 寫成 ::ffff:a.b.c.d/x 的 IPv4 規則，前綴長度要扣掉前 96 bits
        if (addr.IsIPv4MappedToIPv6)
        {
            if (len < 96) return false;
            addr = addr.MapToIPv4();
            len -= 96;
        }
        var max = addr.AddressFamily == AddressFamily.InterNetwork ? 32 : 128;
        if (len < 0 || len > max) return false;
        network = addr;
        prefix = len;
        return true;
    }

    private static IPAddress Normalize(IPAddress ip) => ip.IsIPv4MappedToIPv6 ? ip.MapToIPv4() : ip;

    private static bool Match(IPAddress network, int prefix, IPAddress ip)
    {
        if (network.AddressFamily != ip.AddressFamily) return false;
        var n = network.GetAddressBytes();
        var a = ip.GetAddressBytes();
        var full = prefix / 8;
        for (var i = 0; i < full; i++)
            if (n[i] != a[i]) return false;
        var rest = prefix % 8;
        if (rest == 0) return true;
        var mask = (byte)(0xFF << (8 - rest));
        return (n[full] & mask) == (a[full] & mask);
    }

    /// <summary>
    /// 從 X-Forwarded-For 取來源 IP：只採信**最右邊**一筆（離本服務最近的一跳，由平台前端加上）。
    /// 左邊的項目客戶端可以自己前置偽造，所以一律不看。標頭不存在或解析不了回 null（呼叫端要擋，不可放行）。
    /// 平台前端會帶連接埠（a.b.c.d:port、[v6]:port），這裡一併去掉。
    /// </summary>
    public static IPAddress? FromForwardedFor(IEnumerable<string>? headerValues)
    {
        if (headerValues is null) return null;
        string? last = null;
        foreach (var v in headerValues)
            foreach (var part in v.Split(','))
                if (!string.IsNullOrWhiteSpace(part)) last = part.Trim();
        return last is null ? null : ParseHostPort(last);
    }

    internal static IPAddress? ParseHostPort(string s)
    {
        if (s.StartsWith('['))
        {
            var end = s.IndexOf(']');
            if (end < 0) return null;
            var rest = s[(end + 1)..];
            if (rest.Length > 0 && !(rest[0] == ':' && rest.Length > 1 && rest[1..].All(char.IsAsciiDigit))) return null;
            return TryParseStrict(s[1..end], out var v6) && v6.AddressFamily == AddressFamily.InterNetworkV6 ? v6 : null;
        }
        // 只有一個冒號才是 IPv4:port；多個冒號是沒加中括號的 IPv6
        var colon = s.IndexOf(':');
        if (colon > 0 && colon == s.LastIndexOf(':'))
        {
            if (!s[(colon + 1)..].All(char.IsAsciiDigit) || colon == s.Length - 1) return null;
            s = s[..colon];
            return TryParseStrict(s, out var v4) && v4.AddressFamily == AddressFamily.InterNetwork ? v4 : null;
        }
        return TryParseStrict(s, out var ip) ? ip : null;
    }

    /// <summary>
    /// IPAddress.TryParse 會接受 "10.1"、"167772161" 這類舊式寫法並自動補成四段，
    /// 白名單打漏一段就會變成完全不同的網段；IPv4 一律要求四段點分十進位。
    /// </summary>
    private static bool TryParseStrict(string s, out IPAddress ip)
    {
        ip = IPAddress.None;
        if (!IPAddress.TryParse(s, out var p) || p is null) return false;
        if (p.AddressFamily == AddressFamily.InterNetwork && s.Count(ch => ch == '.') != 3) return false;
        if (p.AddressFamily == AddressFamily.InterNetworkV6 && s.Contains('%')) return false;
        ip = p;
        return true;
    }
}
