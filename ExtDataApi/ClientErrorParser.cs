using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace TS.API.ExtData;

/// <summary>一筆客戶端錯誤（已截長、已算指紋），屬性名轉 camelCase 後就是 usp_client_error_record 讀的 JSON 欄名。</summary>
internal sealed record ClientErrorItem(
    Guid Id, DateTime At, int Count, string Fingerprint, string Product, string Version, string? Os,
    string? Db, string? Program, string Type, int? SqlNumber, string? Message, string? Stack);

internal sealed record ClientErrorBatch(IReadOnlyList<ClientErrorItem> 項目, int 不合格筆數);

/// <summary>錯誤回報的解析與指紋計算（純函式）。</summary>
internal static class ClientErrorParser
{
    internal const int 單批上限 = 20;
    private const int 堆疊上限 = 8000;
    private const int 次數上限 = 100_000;

    /// <summary>
    /// 整體形狀不對（不是 JSON、沒有 items、空的、超過筆數）回 null。
    /// 單筆不合格只略過那一筆：客戶端收到 400 會把整批刪掉，不能因為一筆壞的丟掉其他十九筆。
    /// </summary>
    internal static ClientErrorBatch? 解析(ReadOnlyMemory<byte> json, DateTime 現在Utc)
    {
        // 開頭的 BOM 不是 JSON，先略過
        if (json.Span.StartsWith("\uFEFF"u8)) json = json[3..];
        try
        {
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind != JsonValueKind.Object
                || !doc.RootElement.TryGetProperty("items", out var items)
                || items.ValueKind != JsonValueKind.Array)
                return null;
            var 總數 = items.GetArrayLength();
            if (總數 is 0 or > 單批上限) return null;

            var 合格 = items.EnumerateArray().Select(e => 解析一筆(e, 現在Utc)).OfType<ClientErrorItem>().ToList();
            return new ClientErrorBatch(合格, 總數 - 合格.Count);
        }
        catch (JsonException) { return null; }
    }

    private static ClientErrorItem? 解析一筆(JsonElement e, DateTime 現在Utc)
    {
        try { return 解析一筆核心(e, 現在Utc); }
        // 字串含不成對的代理字元（\ud800）或無效 UTF-8 時，GetString 丟這個
        catch (InvalidOperationException) { return null; }
    }

    private static ClientErrorItem? 解析一筆核心(JsonElement e, DateTime 現在Utc)
    {
        if (e.ValueKind != JsonValueKind.Object) return null;
        if (!Guid.TryParse(字串(e, "id", 40), out var id) || id == Guid.Empty) return null;

        var type = 字串(e, "type", 400);
        var product = 字串(e, "product", 20);
        var version = 字串(e, "version", 40);
        if (type is null || product is null || version is null) return null;

        // 使用者電腦的時鐘可能差很多；離譜的時間改用收到時間，錯誤本身照收。
        if (!DateTimeOffset.TryParse(字串(e, "at", 40), CultureInfo.InvariantCulture,
                DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal, out var at)
            || at.UtcDateTime > 現在Utc.AddDays(1) || at.UtcDateTime < 現在Utc.AddDays(-90))
            at = new DateTimeOffset(現在Utc, TimeSpan.Zero);

        var count = 整數(e, "count") ?? 1;
        var program = 字串(e, "program", 60);
        var stack = 字串(e, "stack", 堆疊上限);
        var sqlNumber = 整數(e, "sqlNumber");

        return new ClientErrorItem(id, at.UtcDateTime, Math.Clamp(count, 1, 次數上限),
            指紋(type, sqlNumber, program, stack), product, version, 字串(e, "os", 60),
            字串(e, "db", 60), program, type, sqlNumber, 字串(e, "message", 1000), stack);
    }

    /// <summary>空白當成沒有；超長截斷（不切開代理字元對）；去掉 NUL。</summary>
    private static string? 字串(JsonElement e, string name, int max)
    {
        if (!e.TryGetProperty(name, out var v) || v.ValueKind != JsonValueKind.String) return null;
        var s = v.GetString()!.Replace("\0", "").Trim();
        if (s.Length == 0) return null;
        if (s.Length <= max) return s;
        return char.IsHighSurrogate(s[max - 1]) ? s[..(max - 1)] : s[..max];
    }

    private static int? 整數(JsonElement e, string name)
        => e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out var i) ? i : null;

    // ───────────────────────── 指紋 ─────────────────────────

    // lambda_method：執行期編譯的運算式，名稱帶程序內流水號（lambda_method1、2、3…），當成自家程式的話每次都是新指紋。
    private static readonly string[] 框架前綴 =
        { "System.", "Microsoft.", "MS.", "Telerik.", "FastReport.", "Interop.", "Internal.", "Newtonsoft.", "Dapper.", "lambda_method" };

    private static readonly Regex 堆疊行 = new(@"^[ \t]*(?:at|於)[ \t]+(?<m>[^(\r\n]+)", RegexOptions.Multiline | RegexOptions.CultureInvariant);

    // 編譯器產生的名稱（<Foo>b__12_3、<>c__DisplayClass4_0、<Foo>d__7、<Foo>g__取資料|3_0）編號會隨改版變動，去掉數字才能跨版本對得上。
    private static readonly Regex 編譯器編號 = new(@"(?<=__[A-Za-z]*)\d[\d_]*|\|\d[\d_]*", RegexOptions.CultureInvariant);

    /// <summary>
    /// 同一個錯誤的識別碼：例外型別＋SQL 錯誤號碼＋程式代號＋自家程式最上面三層方法名。
    /// 不含訊息與行號：訊息帶變動內容，行號隨改版移動。堆疊裡沒有自家程式時改取最上面三層。
    /// </summary>
    internal static string 指紋(string type, int? sqlNumber, string? program, string? stack)
    {
        var 全部 = 堆疊行.Matches(stack ?? "").Select(m => 編譯器編號.Replace(m.Groups["m"].Value.Trim(), "")).ToList();
        var 自家 = 全部.Where(f => !框架前綴.Any(p => f.StartsWith(p, StringComparison.Ordinal))).Take(3).ToList();
        var 層 = 自家.Count > 0 ? 自家 : 全部.Take(3).ToList();

        var 原文 = string.Join("\n", new[] { type, sqlNumber?.ToString(CultureInfo.InvariantCulture) ?? "", program ?? "" }.Concat(層));
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(原文)))[..16].ToLowerInvariant();
    }
}
