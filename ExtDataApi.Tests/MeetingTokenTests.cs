using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using TS.API.ExtData;

namespace ExtDataApi.Tests;

[TestClass]
public class MeetingTokenTests
{
    private static (string priv, string pub) 新金鑰對()
    {
        using var k = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        return (Convert.ToBase64String(k.ExportPkcs8PrivateKey()), Convert.ToBase64String(k.ExportSubjectPublicKeyInfo()));
    }

    private static MeetingTokenClaims 範例(long iat = 1767225600) => new(
        Jti: "0123456789abcdef0123456789abcdef", Grp: "cy", Cid: "cy01", Uid: "E0001",
        Iat: iat, Exp: iat + 7200, LimitSec: 36000, UsedSec: 1200,
        Ips: new[] { "203.0.113.0/24", "2001:db8::/32" });

    [TestMethod]
    public void 私鑰檢查_只收P256()
    {
        var (priv, _) = 新金鑰對();
        Assert.IsTrue(MeetingTokenSigner.私鑰可用(priv));

        using var p384 = ECDsa.Create(ECCurve.NamedCurves.nistP384);
        var priv384 = Convert.ToBase64String(p384.ExportPkcs8PrivateKey());
        Assert.IsFalse(MeetingTokenSigner.私鑰可用(priv384));
        Assert.ThrowsException<CryptographicException>(() => MeetingTokenSigner.簽發(範例(), priv384));

        using var p521 = ECDsa.Create(ECCurve.NamedCurves.nistP521);
        Assert.IsFalse(MeetingTokenSigner.私鑰可用(Convert.ToBase64String(p521.ExportPkcs8PrivateKey())));

        using var rsa = RSA.Create(2048);
        Assert.IsFalse(MeetingTokenSigner.私鑰可用(Convert.ToBase64String(rsa.ExportPkcs8PrivateKey())));

        Assert.IsFalse(MeetingTokenSigner.私鑰可用("不是base64!!"));
        Assert.IsFalse(MeetingTokenSigner.私鑰可用(Convert.ToBase64String(new byte[] { 1, 2, 3 })));
    }

    [TestMethod]
    public void 簽章往返_驗得過且內容一致()
    {
        var (priv, pub) = 新金鑰對();
        var c = 範例();
        var token = MeetingTokenSigner.簽發(c, priv);

        Assert.IsNull(MeetingTokenSigner.驗證(token, pub, c.Iat + 10, out var p));
        Assert.AreEqual("cy", p.GetProperty("grp").GetString());
        Assert.AreEqual(1200, p.GetProperty("usedSec").GetInt32());
    }

    [TestMethod]
    public void 格式_兩段base64url無補位_簽章64位元組()
    {
        var (priv, _) = 新金鑰對();
        var token = MeetingTokenSigner.簽發(範例(), priv);
        var parts = token.Split('.');
        Assert.AreEqual(2, parts.Length);
        foreach (var part in parts)
            Assert.IsFalse(part.IndexOfAny(new[] { '+', '/', '=' }) >= 0, part);
        Assert.AreEqual(64, MeetingTokenSigner.Base64Url解碼(parts[1]).Length);
    }

    [TestMethod]
    public void 被簽的是第一段字串_外部用標準ECDSA可驗()
    {
        var (priv, pub) = 新金鑰對();
        var token = MeetingTokenSigner.簽發(範例(), priv);
        var parts = token.Split('.');
        using var k = ECDsa.Create();
        k.ImportSubjectPublicKeyInfo(Convert.FromBase64String(pub), out _);
        Assert.IsTrue(k.VerifyData(Encoding.ASCII.GetBytes(parts[0]), MeetingTokenSigner.Base64Url解碼(parts[1]),
            HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation));
    }

    [TestMethod]
    public void Payload欄位與順序照A1()
    {
        var json = Encoding.UTF8.GetString(MeetingTokenSigner.組Payload(範例()));
        using var doc = JsonDocument.Parse(json);
        var names = doc.RootElement.EnumerateObject().Select(p => p.Name).ToArray();
        CollectionAssert.AreEqual(
            new[] { "v", "typ", "jti", "grp", "cid", "uid", "iat", "exp", "limitSec", "usedSec", "ips" }, names);

        var r = doc.RootElement;
        Assert.AreEqual(1, r.GetProperty("v").GetInt32());
        Assert.AreEqual("meeting", r.GetProperty("typ").GetString());
        Assert.AreEqual(JsonValueKind.Number, r.GetProperty("iat").ValueKind);
        Assert.AreEqual(7200, r.GetProperty("exp").GetInt64() - r.GetProperty("iat").GetInt64());
        Assert.AreEqual(JsonValueKind.Number, r.GetProperty("limitSec").ValueKind);
        Assert.AreEqual(JsonValueKind.Array, r.GetProperty("ips").ValueKind);
        Assert.AreEqual(2, r.GetProperty("ips").GetArrayLength());
        Assert.AreEqual(32, r.GetProperty("jti").GetString()!.Length);
    }

    [TestMethod]
    public void 有效期是兩小時() => Assert.AreEqual(TimeSpan.FromHours(2), MeetingTokenSigner.有效期);

    [TestMethod]
    public void 竄改payload_驗不過()
    {
        var (priv, pub) = 新金鑰對();
        var c = 範例();
        var token = MeetingTokenSigner.簽發(c, priv);
        var 竄改 = 換Payload(token, c with { UsedSec = 0 });
        Assert.AreEqual("token_invalid", MeetingTokenSigner.驗證(竄改, pub, c.Iat + 10, out _));
    }

    [TestMethod]
    public void 竄改簽章或換金鑰_驗不過()
    {
        var (priv, pub) = 新金鑰對();
        var (_, 別人的公鑰) = 新金鑰對();
        var c = 範例();
        var token = MeetingTokenSigner.簽發(c, priv);

        var sig = MeetingTokenSigner.Base64Url解碼(token.Split('.')[1]);
        sig[10] ^= 0x01;
        var 改簽 = token.Split('.')[0] + "." + MeetingTokenSigner.Base64Url編碼(sig);
        Assert.AreEqual("token_invalid", MeetingTokenSigner.驗證(改簽, pub, c.Iat + 10, out _));
        Assert.AreEqual("token_invalid", MeetingTokenSigner.驗證(token, 別人的公鑰, c.Iat + 10, out _));
    }

    [TestMethod]
    public void 格式錯誤_一律token_invalid()
    {
        var (_, pub) = 新金鑰對();
        foreach (var bad in new[] { "", "abc", "a.b.c", ".x", "x.", "eyJ2IjoxfQ.AAAA", "eyJ2IjoxfQ==.AAAA" })
            Assert.AreEqual("token_invalid", MeetingTokenSigner.驗證(bad, pub, 0, out _), bad);
    }

    [TestMethod]
    public void 到期_超過時鐘誤差才算過期()
    {
        var (priv, pub) = 新金鑰對();
        var c = 範例();
        var token = MeetingTokenSigner.簽發(c, priv);
        Assert.IsNull(MeetingTokenSigner.驗證(token, pub, c.Exp + 60, out _));
        Assert.AreEqual("token_expired", MeetingTokenSigner.驗證(token, pub, c.Exp + 61, out _));
    }

    private static string 換Payload(string token, MeetingTokenClaims c)
        => MeetingTokenSigner.Base64Url編碼(MeetingTokenSigner.組Payload(c)) + "." + token.Split('.')[1];

    // ───────────────────────── 固定測試向量（三方共用） ─────────────────────────

    private static string 向量路徑 => Path.Combine(AppContext.BaseDirectory, "fixtures", "meeting-token-vector.json");

    [TestMethod]
    public void 固定向量_每個案例結果與預期相同()
    {
        Assert.IsTrue(File.Exists(向量路徑), "缺 fixtures/meeting-token-vector.json");
        var root = JsonNode.Parse(File.ReadAllText(向量路徑))!;
        var pub = root["publicKey"]!.GetValue<string>();
        var cases = root["cases"]!.AsArray();
        Assert.IsTrue(cases.Count >= 3);

        foreach (var cs in cases)
        {
            var name = cs!["name"]!.GetValue<string>();
            var err = MeetingTokenSigner.驗證(cs["token"]!.GetValue<string>(), pub, cs["nowSec"]!.GetValue<long>(), out var payload);
            if (cs["ok"]!.GetValue<bool>())
            {
                Assert.IsNull(err, name);
                foreach (var kv in cs["claims"]!.AsObject())
                    Assert.IsTrue(JsonNode.DeepEquals(kv.Value, JsonNode.Parse(payload.GetProperty(kv.Key).GetRawText())), $"{name}.{kv.Key}");
            }
            else
            {
                Assert.AreEqual(cs["error"]!.GetValue<string>(), err, name);
            }
        }
    }

    [TestMethod]
    public void 固定向量_正常案例列出全部A1欄位()
    {
        var root = JsonNode.Parse(File.ReadAllText(向量路徑))!;
        var ok = root["cases"]!.AsArray().First(c => c!["ok"]!.GetValue<bool>())!;
        CollectionAssert.AreEquivalent(
            new[] { "v", "typ", "jti", "grp", "cid", "uid", "iat", "exp", "limitSec", "usedSec", "ips" },
            ok["claims"]!.AsObject().Select(kv => kv.Key).ToArray());
    }

    /// <summary>
    /// 重產固定向量（平常不跑）：設環境變數 MEETING_VECTOR_OUT＝輸出檔路徑再執行此測試。
    /// 每次產生一組新的測試專用金鑰對，私鑰用完即丟、不寫進任何檔案；這組金鑰與正式金鑰無關。
    /// 重產後要同步複製到 meeting-notes repo 的 tests/fixtures/，兩邊內容必須相同。
    /// </summary>
    [TestMethod]
    public void 重產固定向量()
    {
        var outPath = Environment.GetEnvironmentVariable("MEETING_VECTOR_OUT");
        if (string.IsNullOrWhiteSpace(outPath)) Assert.Inconclusive("未設 MEETING_VECTOR_OUT，略過");

        var (priv, pub) = 新金鑰對();
        var c = 範例();
        var token = MeetingTokenSigner.簽發(c, priv);
        var 竄改 = 換Payload(token, c with { UsedSec = 0 });
        var sig = MeetingTokenSigner.Base64Url解碼(token.Split('.')[1]);
        sig[0] ^= 0x80;
        var 改簽 = token.Split('.')[0] + "." + MeetingTokenSigner.Base64Url編碼(sig);
        var claims = JsonNode.Parse(MeetingTokenSigner.組Payload(c))!;

        var doc = new JsonObject
        {
            ["publicKey"] = pub,
            ["cases"] = new JsonArray
            {
                new JsonObject { ["name"] = "正常", ["token"] = token, ["nowSec"] = c.Iat + 600, ["ok"] = true, ["claims"] = claims },
                new JsonObject { ["name"] = "過期", ["token"] = token, ["nowSec"] = c.Exp + 120, ["ok"] = false, ["error"] = "token_expired" },
                new JsonObject { ["name"] = "竄改", ["token"] = 竄改, ["nowSec"] = c.Iat + 600, ["ok"] = false, ["error"] = "token_invalid" },
                new JsonObject { ["name"] = "簽章竄改", ["token"] = 改簽, ["nowSec"] = c.Iat + 600, ["ok"] = false, ["error"] = "token_invalid" },
            },
        };
        File.WriteAllText(outPath, doc.ToJsonString(new JsonSerializerOptions
        {
            WriteIndented = true,
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        }) + "\n", new UTF8Encoding(false));
    }
}
