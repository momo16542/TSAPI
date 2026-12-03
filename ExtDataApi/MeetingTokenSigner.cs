using System.Buffers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace TS.API.ExtData;

/// <summary>會議權杖內容（ADR 0222 附錄 A1）。欄位名與順序是 YYAPI／ERP／Worker 三方契約。</summary>
public sealed record MeetingTokenClaims(
    string Jti, string Grp, string Cid, string Uid,
    long Iat, long Exp, int LimitSec, int UsedSec, IReadOnlyList<string> Ips)
{
    public const int Version = 1;
    public const string Type = "meeting";
}

/// <summary>
/// 會議權杖：<c>base64url(payload JSON) "." base64url(簽章)</c>，ECDSA P-256＋SHA-256、IEEE P1363。
///
/// 被簽的是第一段 base64url 字串的 ASCII bytes，不是 JSON：Worker（WebCrypto）與這裡的
/// JSON 序列化細節（空白、跳脫、數字格式）不可能保證一致，簽原字串就不必約定這些。
/// 簽章格式必須是 IeeeP1363FixedFieldConcatenation：WebCrypto 只吃這種，.NET 預設的 DER 會一律驗不過。
/// 私鑰與授權簽章金鑰分開：任一把外洩或輪換，不牽動另一套。
///
/// 沒有撤銷機制：權杖一旦簽出，撤銷金鑰、停用公司、拿掉白名單 IP、調低額度都要等它過期，
/// 撤銷最長延遲＝<see cref="有效期"/>（2 小時）。要縮短延遲就縮短有效期，不要在 Worker 加查中央的撤銷清單
/// （每個請求都回呼中央，YYAPI 一停會議就全停）。
/// </summary>
public static class MeetingTokenSigner
{
    /// <summary>私鑰所在的 app setting；值＝base64(PKCS#8)。</summary>
    public const string 私鑰環境變數 = "MEETING_TOKEN_SIGNING_KEY";

    /// <summary>有效期，也是撤銷的最長延遲（見類別說明）。</summary>
    public static readonly TimeSpan 有效期 = TimeSpan.FromHours(2);

    /// <summary>NIST P-256（secp256r1）的 OID：Worker 只認這條曲線（A1）。</summary>
    private const string P256Oid = "1.2.840.10045.3.1.7";

    /// <summary>Worker 端驗 exp 時容許的時鐘誤差（只用在 <see cref="驗證"/>，對答案用）。</summary>
    public const long 時鐘誤差秒 = 60;

    /// <summary>讀私鑰；未設定回 null（呼叫端回 500，不可無簽章放行）。</summary>
    public static string? 讀私鑰Base64()
    {
        var v = Environment.GetEnvironmentVariable(私鑰環境變數);
        return string.IsNullOrWhiteSpace(v) ? null : v.Trim();
    }

    /// <summary>payload JSON（UTF-8），欄位順序固定照 A1 表。</summary>
    public static byte[] 組Payload(MeetingTokenClaims c)
    {
        var buf = new ArrayBufferWriter<byte>();
        using (var w = new Utf8JsonWriter(buf))
        {
            w.WriteStartObject();
            w.WriteNumber("v", MeetingTokenClaims.Version);
            w.WriteString("typ", MeetingTokenClaims.Type);
            w.WriteString("jti", c.Jti);
            w.WriteString("grp", c.Grp);
            w.WriteString("cid", c.Cid);
            w.WriteString("uid", c.Uid);
            w.WriteNumber("iat", c.Iat);
            w.WriteNumber("exp", c.Exp);
            w.WriteNumber("limitSec", c.LimitSec);
            w.WriteNumber("usedSec", c.UsedSec);
            w.WriteStartArray("ips");
            foreach (var ip in c.Ips) w.WriteStringValue(ip);
            w.WriteEndArray();
            w.WriteEndObject();
        }
        return buf.WrittenSpan.ToArray();
    }

    /// <summary>
    /// 私鑰是不是 base64(PKCS#8) 的 P-256 私鑰。其他曲線（例 P-384）也簽得出來，
    /// 但簽章不是 64 bytes、Worker 一律驗不過，所以在簽發前就要擋成 server_misconfigured。
    /// </summary>
    public static bool 私鑰可用(string 私鑰Base64)
    {
        try
        {
            using var k = 匯入P256私鑰(私鑰Base64);
            return true;
        }
        catch (Exception e) when (e is FormatException or CryptographicException)
        {
            return false;
        }
    }

    private static ECDsa 匯入P256私鑰(string 私鑰Base64)
    {
        var ecdsa = ECDsa.Create();
        try
        {
            ecdsa.ImportPkcs8PrivateKey(Convert.FromBase64String(私鑰Base64), out _);
            var curve = ecdsa.ExportParameters(false).Curve;
            // Windows CNG 匯出的具名曲線有時只帶 FriendlyName、沒有 OID 值，兩種寫法都認。
            var 是P256 = ecdsa.KeySize == 256 && curve.IsNamed
                && (curve.Oid.Value == P256Oid || curve.Oid.FriendlyName is "nistP256" or "ECDSA_P256" or "secp256r1");
            if (!是P256) throw new CryptographicException(私鑰環境變數 + " 不是 P-256 私鑰");
            return ecdsa;
        }
        catch
        {
            ecdsa.Dispose();
            throw;
        }
    }

    public static string 簽發(MeetingTokenClaims c, string 私鑰Base64)
    {
        var p = Base64Url編碼(組Payload(c));
        using var ecdsa = 匯入P256私鑰(私鑰Base64);
        var sig = ecdsa.SignData(Encoding.ASCII.GetBytes(p), HashAlgorithmName.SHA256,
            DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
        return p + "." + Base64Url編碼(sig);
    }

    /// <summary>
    /// 以 Worker 的規則驗權杖（簽章 → 內容 → exp＋時鐘誤差）。YYAPI 本身不驗權杖，
    /// 這支給測試與固定向量對答案用；回 null＝通過，否則回 token_invalid／token_expired。
    /// </summary>
    public static string? 驗證(string token, string 公鑰SpkiBase64, long nowSec, out JsonElement payload)
    {
        payload = default;
        var parts = token.Split('.');
        if (parts.Length != 2 || parts[0].Length == 0 || parts[1].Length == 0) return "token_invalid";

        byte[] sig, json;
        try
        {
            sig = Base64Url解碼(parts[1]);
            json = Base64Url解碼(parts[0]);
        }
        catch (FormatException) { return "token_invalid"; }
        if (sig.Length != 64) return "token_invalid";

        using var ecdsa = ECDsa.Create();
        ecdsa.ImportSubjectPublicKeyInfo(Convert.FromBase64String(公鑰SpkiBase64), out _);
        if (!ecdsa.VerifyData(Encoding.ASCII.GetBytes(parts[0]), sig, HashAlgorithmName.SHA256,
                DSASignatureFormat.IeeeP1363FixedFieldConcatenation))
            return "token_invalid";

        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("v", out var v) || v.ValueKind != JsonValueKind.Number || v.GetInt32() != MeetingTokenClaims.Version
                || !root.TryGetProperty("typ", out var typ) || typ.GetString() != MeetingTokenClaims.Type
                || !root.TryGetProperty("exp", out var exp) || exp.ValueKind != JsonValueKind.Number)
                return "token_invalid";
            if (nowSec > exp.GetInt64() + 時鐘誤差秒) return "token_expired";
            payload = root.Clone();
            return null;
        }
        catch (Exception e) when (e is JsonException or FormatException or InvalidOperationException)
        {
            return "token_invalid";
        }
    }

    public static string Base64Url編碼(ReadOnlySpan<byte> data)
        => Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public static byte[] Base64Url解碼(string s)
    {
        if (s.IndexOfAny(new[] { '+', '/', '=' }) >= 0) throw new FormatException("不是 base64url（無補位）");
        var b = s.Replace('-', '+').Replace('_', '/');
        switch (b.Length % 4)
        {
            case 2: b += "=="; break;
            case 3: b += "="; break;
            case 1: throw new FormatException("base64url 長度不合法");
        }
        return Convert.FromBase64String(b);
    }
}
