using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging;

namespace TS.API.ExtData;

/// <summary>
/// 會議紀錄（meeting.yanyue.app）企業模式的兩支端點，契約見 ERPV2 docs/decisions/0222 附錄 A1、A2。
///
/// /v1/meeting/token：ERP 以帳套授權金鑰換短效簽章權杖，Worker 只認權杖、不碰金鑰。
/// 檢查順序：金鑰 → 開通 → 客戶群組與額度規則 → 來源 IP → 額度 → 簽發。
/// 來源 IP 這一關是第二道：真正的 IP 關卡在 Worker（CF-Connecting-IP 由 Cloudflare 設定、客戶端改不了）；
/// 這裡只能取 X-Forwarded-For 最右邊一筆，平台是否保證它不可偽造在官方文件查無明文，所以不能單獨倚賴。
///
/// /v1/meeting/usage：只收 meetingworker 身分。歸屬一律以中央的簽發紀錄為準（回報裡的 grp／cid 只用來核對），
/// 以 jti＋at＋sec 去重，重送不重複計。
///
/// 錯誤本文一律是機器可讀的英文代碼：ERP 與 Worker 要依代碼決定顯示什麼，中文訊息不適合拿來判斷。
/// </summary>
public class MeetingFunctions
{
    internal const string Dataset = "meeting";
    internal const string WorkerClient = "meetingworker";
    private const string UsageDataset = "meeting_usage";

    /// <summary>
    /// 單筆用量回報的秒數上限（ADR 0222 附錄 A2）。Worker 每次回報的是一段處理的片長，
    /// 超過就是 bug 或偽造；不擋的話一筆就能灌爆群組額度與計數器。usp_meeting_usage_record 也擋同一個值。
    /// </summary>
    internal const int 單筆秒數上限 = 600;

    private readonly ILogger _logger;

    public MeetingFunctions(ILoggerFactory loggerFactory)
        => _logger = loggerFactory.CreateLogger<MeetingFunctions>();

    [Function("MeetingToken")]
    public async Task<HttpResponseData> Token(
        [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "v1/meeting/token")] HttpRequestData req,
        CancellationToken ct)
    {
        var sw = Stopwatch.StartNew();
        req.Headers.TryGetValues("X-Forwarded-For", out var xff);
        var 來源 = IpAllowList.FromForwardedFor(xff);
        var 參數 = "ip=" + (來源?.ToString() ?? "?");

        ApiCaller? caller;
        try
        {
            req.Headers.TryGetValues(ApiAuth.HeaderName, out var keys);
            caller = await ApiAuth.VerifyAsync(keys?.FirstOrDefault(), ct);
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "會議權杖：驗金鑰失敗（多半是中央庫連不上）");
            await UsageLog.WriteAsync(_logger, null, Dataset, 參數, null, sw.ElapsedMilliseconds, 500, "驗金鑰失敗 " + ex.GetType().Name);
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_error" });
        }

        if (caller is null)
        {
            await UsageLog.WriteAsync(_logger, null, Dataset, 參數, null, sw.ElapsedMilliseconds, 401, "金鑰無效");
            return await ApiPipeline.Json(req, HttpStatusCode.Unauthorized, new { error = "invalid_key" });
        }

        var uid = await 讀Uid(req);
        if (uid is null)
        {
            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 400, "body 缺 uid");
            return await ApiPipeline.Json(req, HttpStatusCode.BadRequest, new { error = "bad_request" });
        }
        參數 += " uid=" + uid;

        if (!caller.CanRead(Dataset))
        {
            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 403, "未開通 meeting");
            return await ApiPipeline.Json(req, HttpStatusCode.Forbidden, new { error = "not_enabled" });
        }

        var 私鑰 = MeetingTokenSigner.讀私鑰Base64();
        if (私鑰 is null)
        {
            _logger.LogError("app setting {設定} 未設定，無法簽發會議權杖", MeetingTokenSigner.私鑰環境變數);
            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 500, "缺 " + MeetingTokenSigner.私鑰環境變數);
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_misconfigured" });
        }

        // 在寫簽發紀錄之前擋：設錯曲線的金鑰簽得出來但 Worker 一律驗不過，只會留下一堆用不了的 jti、看不出原因。
        if (!MeetingTokenSigner.私鑰可用(私鑰))
        {
            _logger.LogError("app setting {設定} 不是 P-256 的 PKCS#8 私鑰，無法簽發會議權杖", MeetingTokenSigner.私鑰環境變數);
            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 500, MeetingTokenSigner.私鑰環境變數 + " 不是 P-256");
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_misconfigured" });
        }

        try
        {
            var now = DateTimeOffset.UtcNow;
            var ctx = await 查情境(caller.ClientId, ct);

            if (ctx.客戶群組 is null || !ctx.有額度規則)
            {
                await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 403,
                    ctx.客戶群組 is null ? "公司沒有客戶群組" : "群組沒有會議額度規則");
                return await ApiPipeline.Json(req, HttpStatusCode.Forbidden, new { error = "not_enabled" });
            }

            if (來源 is null || !IpAllowList.Contains(ctx.Ips, 來源))
            {
                await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 403, "IP 不在白名單");
                return await ApiPipeline.Json(req, HttpStatusCode.Forbidden, new { error = "ip_not_allowed" });
            }

            if (ctx.UsedSec >= ctx.LimitSec)
            {
                await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 429,
                    $"額度用完 {ctx.UsedSec}/{ctx.LimitSec}");
                return await ApiPipeline.Json(req, (HttpStatusCode)429, new { error = "quota_exhausted" });
            }

            var iat = now.ToUnixTimeSeconds();
            var claims = new MeetingTokenClaims(
                Jti: Guid.NewGuid().ToString("N"),
                Grp: ctx.客戶群組,
                Cid: caller.代號,
                Uid: uid,
                Iat: iat,
                Exp: iat + (long)MeetingTokenSigner.有效期.TotalSeconds,
                LimitSec: ctx.LimitSec,
                UsedSec: ctx.UsedSec,
                Ips: ctx.Ips);

            // 先記簽發紀錄再發：用量回報靠這筆確認歸屬，記不進去的權杖之後的用量會全部被拒。
            await 記簽發(claims, caller.ClientId, 來源.ToString(), ct);
            var token = MeetingTokenSigner.簽發(claims, 私鑰);

            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, 1, sw.ElapsedMilliseconds, 200,
                $"jti={claims.Jti} {ctx.UsedSec}/{ctx.LimitSec}");
            return await ApiPipeline.Json(req, HttpStatusCode.OK, new { token, exp = claims.Exp });
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "會議權杖簽發失敗");
            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, 參數, null, sw.ElapsedMilliseconds, 500, ex.GetType().Name + " " + ex.Message);
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_error" });
        }
    }

    [Function("MeetingUsage")]
    public async Task<HttpResponseData> Usage(
        [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "v1/meeting/usage")] HttpRequestData req,
        CancellationToken ct)
    {
        var sw = Stopwatch.StartNew();

        ApiCaller? caller;
        try
        {
            req.Headers.TryGetValues(ApiAuth.HeaderName, out var keys);
            caller = await ApiAuth.VerifyAsync(keys?.FirstOrDefault(), ct);
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "會議用量：驗金鑰失敗（多半是中央庫連不上）");
            await UsageLog.WriteAsync(_logger, null, UsageDataset, null, null, sw.ElapsedMilliseconds, 500, "驗金鑰失敗 " + ex.GetType().Name);
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_error" });
        }

        if (caller is null)
        {
            await UsageLog.WriteAsync(_logger, null, UsageDataset, null, null, sw.ElapsedMilliseconds, 401, "金鑰無效");
            return await ApiPipeline.Json(req, HttpStatusCode.Unauthorized, new { error = "invalid_key" });
        }

        // 客戶金鑰不准回報用量：否則客戶可以替自己灌假用量或替別人記帳。
        if (!string.Equals(caller.代號, WorkerClient, StringComparison.OrdinalIgnoreCase))
        {
            await UsageLog.WriteAsync(_logger, caller.ClientId, UsageDataset, null, null, sw.ElapsedMilliseconds, 403, "非 meetingworker");
            return await ApiPipeline.Json(req, HttpStatusCode.Forbidden, new { error = "forbidden" });
        }

        var body = await 讀用量(req);
        if (body is null)
        {
            await UsageLog.WriteAsync(_logger, caller.ClientId, UsageDataset, null, null, sw.ElapsedMilliseconds, 400, "body 格式不符");
            return await ApiPipeline.Json(req, HttpStatusCode.BadRequest, new { error = "bad_request" });
        }
        var 參數 = $"jti={body.Jti} at={body.AtRaw} sec={body.Sec}";

        try
        {
            var (結果, id) = await 記用量(body, ct);
            var (code, resp) = 結果 switch
            {
                "OK" => (HttpStatusCode.OK, (object)new { ok = true, duplicate = false }),
                "DUPLICATE" => (HttpStatusCode.OK, new { ok = true, duplicate = true }),
                "UNKNOWN_JTI" => (HttpStatusCode.NotFound, new { error = "unknown_jti" }),
                "MISMATCH" => (HttpStatusCode.Conflict, new { error = "mismatch" }),
                // 4xx 讓 Worker 不再重送：晚到 7 天以上的補送，重送幾次結果都一樣。
                "TOO_LATE" => (HttpStatusCode.BadRequest, new { error = "too_late" }),
                // 計數器逼近 int 上限是中央資料異常、不是請求格式錯，用 409 與 400 區分，要人工處理。
                "COUNTER_FULL" => (HttpStatusCode.Conflict, new { error = "counter_full" }),
                _ => throw new InvalidOperationException("usp_meeting_usage_record 回傳未知結果 " + 結果),
            };
            await UsageLog.WriteAsync(_logger, caller.ClientId, UsageDataset, 參數, id is null ? 0 : 1, sw.ElapsedMilliseconds, (int)code, 結果);
            return await ApiPipeline.Json(req, code, resp);
        }
        catch (Exception ex)
        {
            _logger.LogError(ex, "會議用量記錄失敗");
            await UsageLog.WriteAsync(_logger, caller.ClientId, UsageDataset, 參數, null, sw.ElapsedMilliseconds, 500, ex.GetType().Name + " " + ex.Message);
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_error" });
        }
    }

    // ───────────────────────── body 解析 ─────────────────────────

    private static readonly Regex JtiPattern = new("^[0-9a-f]{32}$", RegexOptions.CultureInvariant);

    private static async Task<string?> 讀Uid(HttpRequestData req)
    {
        try
        {
            using var doc = await JsonDocument.ParseAsync(req.Body);
            return 解析Uid(doc.RootElement);
        }
        catch (JsonException) { return null; }
    }

    internal static string? 解析Uid(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object || !root.TryGetProperty("uid", out var u) || u.ValueKind != JsonValueKind.String)
            return null;
        var s = u.GetString()!.Trim();
        return s.Length is >= 1 and <= 40 && !s.Any(char.IsControl) ? s : null;
    }

    internal sealed record 用量回報(string Jti, string AtRaw, DateTime AtUtc, int Sec, string Grp, string Cid,
        int InputTokens, int OutputTokens, string? Model, decimal? CostUsd);

    private static async Task<用量回報?> 讀用量(HttpRequestData req)
    {
        try
        {
            using var doc = await JsonDocument.ParseAsync(req.Body);
            return 解析用量(doc.RootElement);
        }
        catch (JsonException) { return null; }
    }

    /// <summary>
    /// 型別照 Worker 實際送出的格式：at＝ISO 8601 UTC 字串（含毫秒、尾 Z）、sec／tokens＝整數、
    /// costUsd＝小數、model＝字串（可能逗號分隔多個）。不符就整筆拒收（400），不猜。
    /// </summary>
    internal static 用量回報? 解析用量(JsonElement r)
    {
        if (r.ValueKind != JsonValueKind.Object) return null;

        var jti = 取字串(r, "jti");
        var at = 取字串(r, "at");
        var grp = 取字串(r, "grp");
        var cid = 取字串(r, "cid");
        if (jti is null || !JtiPattern.IsMatch(jti) || at is null || at.Length > 40
            || string.IsNullOrWhiteSpace(grp) || grp.Length > 30 || string.IsNullOrWhiteSpace(cid) || cid.Length > 30)
            return null;

        if (!at.EndsWith('Z')
            || !DateTimeOffset.TryParse(at, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var atDto))
            return null;

        if (!取非負整數(r, "sec", required: true, out var sec) || sec > 單筆秒數上限
            || !取非負整數(r, "inputTokens", required: false, out var inTok)
            || !取非負整數(r, "outputTokens", required: false, out var outTok))
            return null;

        string? model = null;
        if (r.TryGetProperty("model", out var m) && m.ValueKind != JsonValueKind.Null)
        {
            if (m.ValueKind != JsonValueKind.String) return null;
            model = m.GetString();
            if (model!.Length > 200) return null;
        }

        decimal? cost = null;
        if (r.TryGetProperty("costUsd", out var c) && c.ValueKind != JsonValueKind.Null)
        {
            if (c.ValueKind != JsonValueKind.Number || !c.TryGetDecimal(out var d) || d < 0 || d > 999_999_999_999m) return null;
            cost = Math.Round(d, 6, MidpointRounding.AwayFromZero);
        }

        return new 用量回報(jti, at, atDto.UtcDateTime, sec, grp, cid, inTok, outTok, model, cost);
    }

    private static string? 取字串(JsonElement r, string name)
        => r.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static bool 取非負整數(JsonElement r, string name, bool required, out int value)
    {
        value = 0;
        if (!r.TryGetProperty(name, out var v) || v.ValueKind == JsonValueKind.Null) return !required;
        return v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out value) && value >= 0;
    }

    // ───────────────────────── 中央庫 ─────────────────────────

    private sealed record 權杖情境(string? 客戶群組, bool 有額度規則, int LimitSec, int UsedSec, IReadOnlyList<string> Ips);

    private static async Task<權杖情境> 查情境(int clientId, CancellationToken ct)
    {
        await using var cn = await CentralDb.OpenAsync(ct);
        await using var cmd = new SqlCommand("extdata.usp_meeting_token_context", cn)
        {
            CommandType = System.Data.CommandType.StoredProcedure,
        };
        cmd.Parameters.AddWithValue("@client_id", clientId);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        if (!await r.ReadAsync(ct)) return new 權杖情境(null, false, 0, 0, Array.Empty<string>());

        var ips = r.IsDBNull(5)
            ? Array.Empty<string>()
            : r.GetString(5).Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        return new 權杖情境(
            r.IsDBNull(0) ? null : r.GetString(0),
            !r.IsDBNull(1) && r.GetBoolean(1),
            r.GetInt32(2),
            r.GetInt32(3),
            ips);
    }

    private static async Task 記簽發(MeetingTokenClaims c, int clientId, string 來源ip, CancellationToken ct)
    {
        await using var cn = await CentralDb.OpenAsync(ct);
        await using var cmd = new SqlCommand("extdata.usp_meeting_token_record", cn)
        {
            CommandType = System.Data.CommandType.StoredProcedure,
        };
        cmd.Parameters.AddWithValue("@jti", c.Jti);
        cmd.Parameters.AddWithValue("@client_id", clientId);
        cmd.Parameters.AddWithValue("@客戶群組", c.Grp);
        cmd.Parameters.AddWithValue("@uid", c.Uid);
        cmd.Parameters.AddWithValue("@簽發時間_utc", DateTimeOffset.FromUnixTimeSeconds(c.Iat).UtcDateTime);
        cmd.Parameters.AddWithValue("@到期時間_utc", DateTimeOffset.FromUnixTimeSeconds(c.Exp).UtcDateTime);
        cmd.Parameters.AddWithValue("@limitSec", c.LimitSec);
        cmd.Parameters.AddWithValue("@usedSec", c.UsedSec);
        cmd.Parameters.AddWithValue("@來源ip", 來源ip);
        await cmd.ExecuteNonQueryAsync(ct);
    }

    private static async Task<(string 結果, long? id)> 記用量(用量回報 b, CancellationToken ct)
    {
        await using var cn = await CentralDb.OpenAsync(ct);
        await using var cmd = new SqlCommand("extdata.usp_meeting_usage_record", cn)
        {
            CommandType = System.Data.CommandType.StoredProcedure,
        };
        cmd.Parameters.AddWithValue("@jti", b.Jti);
        cmd.Parameters.AddWithValue("@at_raw", b.AtRaw);
        cmd.Parameters.Add("@at_utc", System.Data.SqlDbType.DateTime2).Value = b.AtUtc;
        cmd.Parameters.AddWithValue("@sec", b.Sec);
        cmd.Parameters.AddWithValue("@grp", b.Grp);
        cmd.Parameters.AddWithValue("@cid", b.Cid);
        cmd.Parameters.AddWithValue("@input_tokens", b.InputTokens);
        cmd.Parameters.AddWithValue("@output_tokens", b.OutputTokens);
        cmd.Parameters.AddWithValue("@model", (object?)b.Model ?? DBNull.Value);
        var cost = cmd.Parameters.Add("@cost_usd", System.Data.SqlDbType.Decimal);
        cost.Precision = 18;
        cost.Scale = 6;
        cost.Value = (object?)b.CostUsd ?? DBNull.Value;
        var 結果 = cmd.Parameters.Add("@out_結果", System.Data.SqlDbType.VarChar, 12);
        結果.Direction = System.Data.ParameterDirection.Output;
        var id = cmd.Parameters.Add("@out_meeting_usage_id", System.Data.SqlDbType.BigInt);
        id.Direction = System.Data.ParameterDirection.Output;
        await cmd.ExecuteNonQueryAsync(ct);
        return ((string)結果.Value, id.Value is DBNull ? null : (long)id.Value);
    }
}
