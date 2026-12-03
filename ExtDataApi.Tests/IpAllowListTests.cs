using System.Net;
using System.Text.Json;
using TS.API.ExtData;

namespace ExtDataApi.Tests;

[TestClass]
public class IpAllowListTests
{
    private static bool In(string ip, params string[] cidrs) => IpAllowList.Contains(cidrs, IPAddress.Parse(ip));

    [TestMethod]
    public void IPv4_前綴邊界()
    {
        Assert.IsTrue(In("203.0.113.0", "203.0.113.0/24"));
        Assert.IsTrue(In("203.0.113.255", "203.0.113.0/24"));
        Assert.IsFalse(In("203.0.114.0", "203.0.113.0/24"));
        Assert.IsTrue(In("10.20.30.40", "10.16.0.0/12"));
        Assert.IsFalse(In("10.32.0.1", "10.16.0.0/12"));
        Assert.IsTrue(In("192.0.2.7", "192.0.2.7/32"));
        Assert.IsFalse(In("192.0.2.8", "192.0.2.7/32"));
        Assert.IsTrue(In("8.8.8.8", "0.0.0.0/0"));
    }

    [TestMethod]
    public void IPv6_前綴邊界()
    {
        Assert.IsTrue(In("2001:db8::1", "2001:db8::/32"));
        Assert.IsTrue(In("2001:db8:ffff:ffff::1", "2001:db8::/32"));
        Assert.IsFalse(In("2001:db9::1", "2001:db8::/32"));
        Assert.IsTrue(In("2001:db8:0:1::5", "2001:db8:0:1::/64"));
        Assert.IsFalse(In("2001:db8:0:2::5", "2001:db8:0:1::/64"));
        Assert.IsTrue(In("2001:db8::abcd", "2001:db8::abcd/128"));
    }

    [TestMethod]
    public void IPv4MappedIPv6_當成IPv4比()
    {
        Assert.IsTrue(In("::ffff:203.0.113.9", "203.0.113.0/24"));
        Assert.IsFalse(In("::ffff:198.51.100.1", "203.0.113.0/24"));
        Assert.IsTrue(In("203.0.113.9", "::ffff:203.0.113.0/120"));
    }

    [TestMethod]
    public void 不同位址家族不互相命中()
    {
        Assert.IsFalse(In("203.0.113.9", "2001:db8::/32"));
        Assert.IsFalse(In("2001:db8::1", "0.0.0.0/0"));
    }

    [TestMethod]
    public void 格式錯的CIDR視為不符_不會變成全開()
    {
        foreach (var bad in new[] { "203.0.113.0", "203.0.113.0/33", "203.0.113.0/-1", "203.0.113/24", "10.1/8",
                                    "2001:db8::/129", "abc/24", "", " ", "1.2.3.4/24/1", "1.2.3.4/ 24" })
            Assert.IsFalse(In("203.0.113.9", bad), bad);
        Assert.IsFalse(IpAllowList.Contains(Array.Empty<string>(), IPAddress.Parse("203.0.113.9")));
    }

    [TestMethod]
    public void XForwardedFor_只取最右邊一筆_去連接埠()
    {
        Assert.AreEqual(IPAddress.Parse("198.51.100.4"), IpAllowList.FromForwardedFor(new[] { "203.0.113.9, 198.51.100.4:51234" }));
        Assert.AreEqual(IPAddress.Parse("2001:db8::7"), IpAllowList.FromForwardedFor(new[] { "203.0.113.9", "[2001:db8::7]:443" }));
        Assert.AreEqual(IPAddress.Parse("2001:db8::7"), IpAllowList.FromForwardedFor(new[] { "2001:db8::7" }));
        Assert.AreEqual(IPAddress.Parse("198.51.100.4"), IpAllowList.FromForwardedFor(new[] { "198.51.100.4" }));
    }

    [TestMethod]
    public void XForwardedFor_缺或壞_回null()
    {
        Assert.IsNull(IpAllowList.FromForwardedFor(null));
        Assert.IsNull(IpAllowList.FromForwardedFor(Array.Empty<string>()));
        Assert.IsNull(IpAllowList.FromForwardedFor(new[] { " , " }));
        Assert.IsNull(IpAllowList.FromForwardedFor(new[] { "unknown" }));
        Assert.IsNull(IpAllowList.FromForwardedFor(new[] { "1.2.3.4:abc" }));
        Assert.IsNull(IpAllowList.FromForwardedFor(new[] { "10.1:80" }));
        // 客戶端前置一筆白名單內的假 IP，最右邊（平台加的）不在白名單 → 不得放行
        var ip = IpAllowList.FromForwardedFor(new[] { "203.0.113.9, 198.51.100.4:5000" })!;
        Assert.IsFalse(IpAllowList.Contains(new[] { "203.0.113.0/24" }, ip));
    }
}

[TestClass]
public class MeetingBodyTests
{
    private static JsonElement J(string s) => JsonDocument.Parse(s).RootElement;

    [TestMethod]
    public void Uid_必填_去空白_長度上限()
    {
        Assert.AreEqual("E0001", MeetingFunctions.解析Uid(J("""{"uid":" E0001 "}""")));
        Assert.IsNull(MeetingFunctions.解析Uid(J("""{"uid":""}""")));
        Assert.IsNull(MeetingFunctions.解析Uid(J("""{"uid":123}""")));
        Assert.IsNull(MeetingFunctions.解析Uid(J("""{}""")));
        Assert.IsNull(MeetingFunctions.解析Uid(J("""{"uid":"a\u0001b"}""")));
        Assert.IsNull(MeetingFunctions.解析Uid(J("{\"uid\":\"" + new string('x', 41) + "\"}")));
    }

    private const string 正常用量 = """
        {"jti":"0123456789abcdef0123456789abcdef","grp":"cy","cid":"cy01","sec":61,
         "inputTokens":1000,"outputTokens":200,"model":"gemini-a,gemini-b","costUsd":0.0123456789,
         "at":"2026-12-04T03:15:22.123Z"}
        """;

    [TestMethod]
    public void 用量_照Worker格式解析()
    {
        var b = MeetingFunctions.解析用量(J(正常用量))!;
        Assert.IsNotNull(b);
        Assert.AreEqual("2026-12-04T03:15:22.123Z", b.AtRaw);
        Assert.AreEqual(new DateTime(2026, 12, 4, 3, 15, 22, 123, DateTimeKind.Utc), b.AtUtc);
        Assert.AreEqual(DateTimeKind.Utc, b.AtUtc.Kind);
        Assert.AreEqual(61, b.Sec);
        Assert.AreEqual(1000, b.InputTokens);
        Assert.AreEqual("gemini-a,gemini-b", b.Model);
        Assert.AreEqual(0.012346m, b.CostUsd);
    }

    [TestMethod]
    public void 用量_型別不符整筆拒收()
    {
        string 改(string from, string to) => 正常用量.Replace(from, to);
        foreach (var bad in new[]
                 {
                     改("\"sec\":61", "\"sec\":61.5"),
                     改("\"sec\":61", "\"sec\":-1"),
                     改("\"sec\":61", "\"sec\":\"61\""),
                     改("\"sec\":61,", ""),
                     改("2026-12-04T03:15:22.123Z", "2026-12-04T11:15:22.123+08:00"),
                     改("2026-12-04T03:15:22.123Z", "1764818122"),
                     改("0123456789abcdef0123456789abcdef", "0123456789ABCDEF0123456789ABCDEF"),
                     改("0123456789abcdef0123456789abcdef", "xyz"),
                     改("\"costUsd\":0.0123456789", "\"costUsd\":-1"),
                     改("\"inputTokens\":1000", "\"inputTokens\":1.5"),
                     改("\"grp\":\"cy\"", "\"grp\":\"\""),
                 })
            Assert.IsNull(MeetingFunctions.解析用量(J(bad)), bad);
    }

    [TestMethod]
    public void 用量_單筆sec上限600()
    {
        Assert.AreEqual(600, MeetingFunctions.解析用量(J(正常用量.Replace("\"sec\":61", "\"sec\":600")))!.Sec);
        Assert.IsNull(MeetingFunctions.解析用量(J(正常用量.Replace("\"sec\":61", "\"sec\":601"))));
        Assert.IsNull(MeetingFunctions.解析用量(J(正常用量.Replace("\"sec\":61", "\"sec\":2000000000"))));
        Assert.IsNull(MeetingFunctions.解析用量(J(正常用量.Replace("\"sec\":61", "\"sec\":2147483648"))));
    }

    [TestMethod]
    public void 用量_選填欄位可省略()
    {
        var b = MeetingFunctions.解析用量(J("""{"jti":"0123456789abcdef0123456789abcdef","grp":"cy","cid":"cy01","sec":0,"at":"2026-12-04T03:15:22.123Z"}"""))!;
        Assert.IsNotNull(b);
        Assert.AreEqual(0, b.InputTokens);
        Assert.IsNull(b.Model);
        Assert.IsNull(b.CostUsd);
    }
}
