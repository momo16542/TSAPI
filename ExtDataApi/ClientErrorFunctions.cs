using System.Diagnostics;
using System.Net;
using System.Text.Encodings.Web;
using System.Text.Json;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging;

namespace TS.API.ExtData;

/// <summary>
/// 客戶端錯誤自動回報：TsERP 把未處理例外（內容已在客戶端清理過）送進中央，每天彙整一次。
///
/// 請求：<c>{ "items": [ { id, at, count, product, version, os, db, program, type, sqlNumber, message, stack } ] }</c>，
/// 一次最多 <see cref="ClientErrorParser.單批上限"/> 筆、本文最多 <see cref="本文上限"/> 位元組。
/// product／version 放在每一筆而不是整批一份：待送的可能是升級前那一版留下的錯誤。
///
/// 客戶端依狀態碼決定待送檔怎麼處理，改狀態碼等於改契約：
///   200 刪除｜400、413 刪除（重送結果一樣）｜401、5xx 留著下次送｜410 這次執行不再送。
///
/// 只驗金鑰、不檢查資料集開通：開通是客服動作，忘了開就會靜靜漏收錯誤。
/// 客戶身分一律由金鑰判定，不看請求內容。用量備註只記筆數，不記錯誤內容。
/// </summary>
public class ClientErrorFunctions
{
    private const string Dataset = "client-error";
    /// <summary>
    /// 要裝得下「每一筆都合格」的滿批：20 筆 × 約 9,600 字，中文經 JSON 預設編碼每字 6 位元組，最壞約 1.15 MB。
    /// 設小了，合格的批次會被 413 擋下，而客戶端收到 413 會整批刪除。
    /// </summary>
    internal const int 本文上限 = 1536 * 1024;

    /// <summary>設成 1 就回 410 停收（中央庫吃緊或客戶端狂送時用，不必重新部署）。</summary>
    internal const string 停收環境變數 = "CLIENT_ERROR_DISABLED";

    private readonly ILogger _logger;

    public ClientErrorFunctions(ILoggerFactory loggerFactory)
        => _logger = loggerFactory.CreateLogger<ClientErrorFunctions>();

    [Function("ClientError")]
    public async Task<HttpResponseData> Report(
        [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "v1/client-error")] HttpRequestData req,
        CancellationToken ct)
    {
        var sw = Stopwatch.StartNew();

        if (Environment.GetEnvironmentVariable(停收環境變數) == "1")
            return await ApiPipeline.Json(req, HttpStatusCode.Gone, new { error = "disabled" });

        ApiCaller? caller;
        try
        {
            req.Headers.TryGetValues(ApiAuth.HeaderName, out var keys);
            caller = await ApiAuth.VerifyAsync(keys?.FirstOrDefault(), ct);
        }
        catch (Exception ex)
        {
            _logger.LogError("錯誤回報：驗金鑰失敗（多半是中央庫連不上）{例外}", 例外摘要(ex));
            await UsageLog.WriteAsync(_logger, null, Dataset, null, null, sw.ElapsedMilliseconds, 500, "驗金鑰失敗 " + 例外摘要(ex));
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_error" });
        }

        if (caller is null)
        {
            await UsageLog.WriteAsync(_logger, null, Dataset, null, null, sw.ElapsedMilliseconds, 401, "金鑰無效");
            return await ApiPipeline.Json(req, HttpStatusCode.Unauthorized, new { error = "invalid_key" });
        }

        try
        {
            var 本文 = await 讀本文(req.Body, 本文上限, ct);
            if (本文 is null)
            {
                await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, null, null, sw.ElapsedMilliseconds, 413, "本文過大");
                return await ApiPipeline.Json(req, HttpStatusCode.RequestEntityTooLarge, new { error = "too_large" });
            }

            var 批次 = ClientErrorParser.解析(本文, DateTime.UtcNow);
            if (批次 is null)
            {
                await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, null, null, sw.ElapsedMilliseconds, 400, "body 格式不符");
                return await ApiPipeline.Json(req, HttpStatusCode.BadRequest, new { error = "bad_request" });
            }

            var (新增, 重複, 超過上限) = 批次.項目.Count == 0 ? (0, 0, 0) : await 寫入(caller.ClientId, 批次.項目, ct);

            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, null, 新增, sw.ElapsedMilliseconds, 200,
                $"新增 {新增} 重複 {重複} 超過上限 {超過上限} 格式不符 {批次.不合格筆數}");
            return await ApiPipeline.Json(req, HttpStatusCode.OK,
                new { ok = true, inserted = 新增, duplicate = 重複, overLimit = 超過上限, rejected = 批次.不合格筆數 });
        }
        catch (Exception ex)
        {
            _logger.LogError("錯誤回報寫入失敗 {例外}", 例外摘要(ex));
            await UsageLog.WriteAsync(_logger, caller.ClientId, Dataset, null, null, sw.ElapsedMilliseconds, 500, 例外摘要(ex));
            return await ApiPipeline.Json(req, HttpStatusCode.InternalServerError, new { error = "server_error" });
        }
    }

    /// <summary>只記型別與 SQL 錯誤號碼：截斷、轉型失敗的 SQL 訊息會附上原值，等於把回報內容寫進記錄。</summary>
    internal static string 例外摘要(Exception ex)
        => ex is SqlException s ? $"{ex.GetType().Name} {s.Number}" : ex.GetType().Name;

    /// <summary>讀到上限就停並回 null。Content-Length 可以不帶或亂填，所以照實際讀到的量判斷。</summary>
    internal static async Task<byte[]?> 讀本文(Stream body, int 上限, CancellationToken ct)
    {
        using var ms = new MemoryStream();
        var buffer = new byte[8192];
        int n;
        while ((n = await body.ReadAsync(buffer, ct)) > 0)
        {
            if (ms.Length + n > 上限) return null;
            ms.Write(buffer, 0, n);
        }
        return ms.ToArray();
    }

    internal static readonly JsonSerializerOptions 寫入選項 = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    private static async Task<(int 新增, int 重複, int 超過上限)> 寫入(int clientId, IReadOnlyList<ClientErrorItem> 項目, CancellationToken ct)
    {
        await using var cn = await CentralDb.OpenAsync(ct);
        await using var cmd = new SqlCommand("extdata.usp_client_error_record", cn)
        {
            CommandType = System.Data.CommandType.StoredProcedure,
        };
        cmd.Parameters.Add("@client_id", System.Data.SqlDbType.Int).Value = clientId;
        cmd.Parameters.Add("@items", System.Data.SqlDbType.NVarChar, -1).Value = JsonSerializer.Serialize(項目, 寫入選項);
        await using var r = await cmd.ExecuteReaderAsync(ct);
        if (!await r.ReadAsync(ct)) throw new InvalidOperationException("usp_client_error_record 沒有回傳結果");
        return (r.GetInt32(0), r.GetInt32(1), r.GetInt32(2));
    }
}
