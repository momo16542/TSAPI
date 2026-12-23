using System.Data;
using System.Text;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging;

namespace ExtDataJob;

/// <summary>一種錯誤（同一個指紋）在這段時間的合計；代號、版本、錯誤代碼取最後一筆的。</summary>
internal sealed record 錯誤項目(bool 是新的, long 次數, int 公司數, string 例外型別, int? SQL錯誤號碼, string? 程式代號, string 產品, string 版本, string 代號, string 錯誤代碼);

internal sealed record 公司版本(string 代號, string 產品, string 版本, long 次數, int 錯誤種類);

internal sealed record 彙整結果(DateTime 起, DateTime 止, long 次數, int 錯誤種類, int 新錯誤, IReadOnlyList<錯誤項目> 錯誤, IReadOnlyList<公司版本> 公司);

/// <summary>
/// 客戶端錯誤每日彙整：有新錯誤才讓 JobWatch 那支工作亮紅（會推播），沒有就回報成功，不吵。
/// 只列型別、程式代號和錯誤代碼；要看堆疊與訊息用代碼去中央庫查，不把內容送到通知平台。
/// </summary>
internal static class ClientErrorDigest
{
    /// <summary>作業失敗會自動重跑；剛彙整過又跑一次只會得到「沒有新錯誤」，把前一次的紅燈蓋掉。</summary>
    public static readonly TimeSpan 最短間隔 = TimeSpan.FromHours(3);

    /// <summary>彙整、通知、清除。任何失敗都不往外丟：外部資料抓取不能被它擋住。</summary>
    public static async Task 執行Async(Func<SqlConnection> 開連線, Func<JobWatch> 新回報, ILogger logger)
    {
        var 回報 = 新回報();
        try
        {
            using var conn = 開連線();
            var 結果 = 讀取(conn);
            if (結果.止 - 結果.起 < 最短間隔)
            {
                logger.LogInformation("客戶端錯誤彙整：上次彙整到 {From:MM-dd HH:mm}（UTC），略過", 結果.起);
                return;
            }

            await 回報.StartAsync();
            var 訊息 = 組訊息(結果);
            logger.LogInformation("客戶端錯誤彙整：{Text}", 訊息);

            var 送到 = 結果.新錯誤 > 0 ? await 亮紅(訊息) : await 回報.SuccessAsync(訊息);
            if (送到) 標記完成(conn, 結果.止);
            else logger.LogWarning("客戶端錯誤彙整沒有送到 JobWatch，下次會再列一次");

            // 放在通知之後：清除出錯不可以連累通知。但也不能只寫記錄，一直清不掉中央庫會滿
            try
            {
                logger.LogInformation("客戶端錯誤清除過期：{Purged} 列", 清除過期(conn));
            }
            catch (Exception ex)
            {
                logger.LogError(ex, "客戶端錯誤清除過期失敗");
                回報 = 新回報();
                await 亮紅("清除 180 天前的錯誤資料失敗：" + ex);
            }
        }
        catch (Exception ex)
        {
            logger.LogError(ex, "客戶端錯誤彙整失敗");
            await 亮紅("彙整本身失敗：" + ex);
        }

        // JobWatch 只在「由正常變失敗」時推播；之前的紅燈還亮著的話這次不會通知，所以先用另一次執行還原。
        // 還原沒送到就不送失敗：那則不會推播，卻會被當成已通知。
        async Task<bool> 亮紅(string 內容)
        {
            for (var 次 = 1; ; 次++)
            {
                if (await 新回報().SuccessAsync("還原狀態，準備回報失敗")) return await 回報.FailAsync(內容);
                if (次 == 3) return false;
                await Task.Delay(TimeSpan.FromSeconds(1));
            }
        }
    }

    public static 彙整結果 讀取(SqlConnection conn)
    {
        using var cmd = 程序(conn, "extdata.usp_client_error_digest");
        using var r = cmd.ExecuteReader();

        if (!r.Read()) throw new InvalidOperationException("usp_client_error_digest 沒有回傳摘要列");
        var 起 = (DateTime)r["起"];
        var 止 = (DateTime)r["止"];
        var 次數 = Convert.ToInt64(r["次數"]);
        var 種類 = Convert.ToInt32(r["錯誤種類"]);
        var 新錯誤 = Convert.ToInt32(r["新錯誤"]);

        var 錯誤 = new List<錯誤項目>();
        r.NextResult();
        while (r.Read())
        {
            錯誤.Add(new 錯誤項目(Convert.ToInt32(r["是新的"]) == 1, Convert.ToInt64(r["次數"]), Convert.ToInt32(r["公司數"]),
                (string)r["例外型別"], r["SQL錯誤號碼"] as int?, r["程式代號"] as string,
                (string)r["產品"], (string)r["版本"], (string)r["代號"], (string)r["錯誤代碼"]));
        }

        var 公司 = new List<公司版本>();
        r.NextResult();
        while (r.Read())
        {
            公司.Add(new 公司版本((string)r["代號"], (string)r["產品"], (string)r["版本"], Convert.ToInt64(r["次數"]), Convert.ToInt32(r["錯誤種類"])));
        }
        return new 彙整結果(起, 止, 次數, 種類, 新錯誤, 錯誤, 公司);
    }

    public static void 標記完成(SqlConnection conn, DateTime 止)
    {
        using var cmd = 程序(conn, "extdata.usp_client_error_digest_done");
        cmd.Parameters.Add("@止", SqlDbType.DateTime2).Value = 止;
        cmd.ExecuteNonQuery();
    }

    public static int 清除過期(SqlConnection conn)
    {
        using var cmd = 程序(conn, "extdata.usp_client_error_purge");
        return Convert.ToInt32(cmd.ExecuteScalar());
    }

    public static string 組訊息(彙整結果 x)
    {
        var s = new StringBuilder();
        s.Append(x.新錯誤 > 0 ? $"新出現 {x.新錯誤} 種錯誤" : "沒有新錯誤")
         .Append($"；{(x.起.Year < 2001 ? "開始收集" : 台北(x.起))}～{台北(x.止)} 共 {x.錯誤種類} 種、{x.次數} 次").AppendLine();

        列出(s, "新錯誤", x.錯誤.Where(e => e.是新的).ToList(), x.新錯誤);
        列出(s, "以前就有的", x.錯誤.Where(e => !e.是新的).ToList(), x.錯誤種類 - x.新錯誤);

        if (x.公司.Count > 0)
        {
            s.AppendLine().AppendLine("各公司各版本");
            foreach (var c in x.公司) s.AppendLine($"- {c.代號}　{單行(c.產品)} {單行(c.版本)}：{c.次數} 次、{c.錯誤種類} 種");
        }
        // JobWatch 超過 8,000 字會留後段，但重點在開頭，所以自己先截
        var 全文 = s.ToString().TrimEnd();
        return 全文.Length > 7900 ? 全文[..7900] + "…" : 全文;
    }

    private static void 列出(StringBuilder s, string 標題, List<錯誤項目> 項目, int 總數)
    {
        if (項目.Count == 0) return;
        s.AppendLine().AppendLine(總數 > 項目.Count ? $"{標題}（共 {總數} 種，列次數最多的 {項目.Count} 種）" : 標題);
        foreach (var e in 項目)
        {
            var 型別 = 單行(e.例外型別.Length > 120 ? e.例外型別[..120] + "…" : e.例外型別);
            s.Append($"- [{e.錯誤代碼}] {(string.IsNullOrEmpty(e.程式代號) ? "（不明程式）" : 單行(e.程式代號))} {型別}");
            if (e.SQL錯誤號碼 is int 號碼) s.Append($" SQL {號碼}");
            s.Append($"：{e.次數} 次，{e.代號}");
            if (e.公司數 > 1) s.Append($" 等 {e.公司數} 家");
            s.AppendLine($"，{單行(e.產品)} {單行(e.版本)}");
        }
    }

    // 這些是客戶端送來的文字，不能讓它換行偽造出另一則通知內容
    private static string 單行(string s) => string.Concat(s.Select(c => char.IsControl(c) || c is '\u2028' or '\u2029' ? ' ' : c));

    private static string 台北(DateTime utc) => utc.AddHours(8).ToString("MM/dd HH:mm");

    private static SqlCommand 程序(SqlConnection conn, string 名稱)
        => new(名稱, conn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 120 };
}
