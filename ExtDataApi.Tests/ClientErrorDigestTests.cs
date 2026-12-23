using System.Net;
using System.Text;
using ExtDataJob;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Logging.Abstractions;

namespace ExtDataApi.Tests;

[TestClass]
public class ClientErrorDigestTests
{
    private static readonly DateTime 起 = new(2026, 12, 22, 1, 0, 0), 止 = new(2026, 12, 23, 1, 0, 0);

    private static 錯誤項目 一種(bool 新, string 代碼 = "A32A5D15", int 公司數 = 1, string 型別 = "System.Exception", int? sql = null, string? 程式 = "ORMAST")
        => new(新, 3, 公司數, 型別, sql, 程式, "CY", "1.0.60", "cy", 代碼);

    [TestMethod]
    public void 訊息_新錯誤排最前_時間換成台北()
    {
        var 文 = ClientErrorDigest.組訊息(new(起, 止, 9, 2, 1,
            new[] { 一種(true, sql: 207, 公司數: 2), 一種(false, "BBBBBBBB", 程式: null) }, new[] { new 公司版本("cy", "CY", "1.0.60", 9, 2) }));
        StringAssert.StartsWith(文, "新出現 1 種錯誤；12/22 09:00～12/23 09:00 共 2 種、9 次");
        StringAssert.Contains(文, "- [A32A5D15] ORMAST System.Exception SQL 207：3 次，cy 等 2 家，CY 1.0.60");
        StringAssert.Contains(文, "- [BBBBBBBB] （不明程式） System.Exception：3 次，cy，CY 1.0.60");
        Assert.IsTrue(文.IndexOf("A32A5D15") < 文.IndexOf("BBBBBBBB"));
        StringAssert.Contains(文, "- cy　CY 1.0.60：9 次、2 種");
    }

    [TestMethod]
    public void 訊息_沒有錯誤與第一次彙整()
        => Assert.AreEqual("沒有新錯誤；開始收集～12/23 09:00 共 0 種、0 次",
            ClientErrorDigest.組訊息(new(new DateTime(2000, 1, 1), 止, 0, 0, 0, Array.Empty<錯誤項目>(), Array.Empty<公司版本>())));

    [TestMethod]
    public void 訊息_超過20種寫明總數_太長保留開頭()
    {
        var 多 = Enumerable.Range(0, 20).Select(i => 一種(true, i.ToString("D8"), 型別: new string('X', 400))).ToArray();
        var 公司 = Enumerable.Range(0, 30).Select(i => new 公司版本(new string('c', 200), "CY", "1", 1, 1)).ToArray();
        var 文 = ClientErrorDigest.組訊息(new(起, 止, 99, 25, 25, 多, 公司));
        StringAssert.StartsWith(文, "新出現 25 種錯誤");
        StringAssert.Contains(文, "共 25 種，列次數最多的 20 種");
        Assert.IsTrue(文.Length <= 7901);
    }

    [TestMethod]
    public void 訊息_客戶端送來的換行不能偽造內容()
    {
        var 文 = ClientErrorDigest.組訊息(new(起, 止, 3, 1, 1, new[] { 一種(true, 型別: "E\r\n假的一行", 程式: "A\nB") }, new[] { new 公司版本("cy", "CY", "1\n2", 3, 1) }));
        StringAssert.Contains(文, "A B E  假的一行");
        StringAssert.Contains(文, "CY 1 2：");
    }

    [TestMethod]
    public async Task 執行_清除失敗_新錯誤照樣通知_清除失敗另外通知()
    {
        using var c = 測試庫();
        執行(c, "COMMIT");
        SqlConnection 新連線() { var n = new SqlConnection(Environment.GetEnvironmentVariable("CLIENT_ERROR_TEST_DB")); n.Open(); return n; }
        using var 站 = new 假JobWatch();
        try
        {
            塞(c, "ab1", "aaaa", 小時前(3));
            塞(c, "ab1", "zzzz", "DATEADD(DAY, -181, SYSUTCDATETIME())");
            執行(c, "EXEC(N'CREATE TRIGGER extdata.測試擋刪除 ON extdata.client_error AFTER DELETE AS THROW 50999, N''擋刪除'', 1;')");
            await ClientErrorDigest.執行Async(新連線, 站.新回報, NullLogger.Instance);
            CollectionAssert.AreEqual(new[] { "start", "success", "fail", "success", "fail" }, 站.種類());
            StringAssert.Contains(站.內容()[2], "新出現");
            StringAssert.Contains(站.內容()[4], "擋刪除");
            Assert.AreEqual(1, 查(c, "SELECT COUNT(*) FROM extdata.client_error_digest"));
        }
        finally
        {
            執行(c, "DROP TRIGGER IF EXISTS extdata.測試擋刪除; DELETE extdata.client_error; DELETE extdata.client_error_digest;");
        }
    }

    // ── 以下要有本機測試庫，由 sql/central/tests/run-local.ps1 帶環境變數執行；每條都回滾 ──

    private static SqlConnection 測試庫()
    {
        var s = Environment.GetEnvironmentVariable("CLIENT_ERROR_TEST_DB");
        if (string.IsNullOrEmpty(s)) Assert.Inconclusive("沒有設定 CLIENT_ERROR_TEST_DB");
        StringAssert.Contains(s, "meetingtest");
        var c = new SqlConnection(s);
        c.Open();
        執行(c, "BEGIN TRAN; DELETE extdata.client_error; DELETE extdata.client_error_digest;");
        return c;
    }

    private static void 執行(SqlConnection c, string sql) { using var m = new SqlCommand(sql, c); m.ExecuteNonQuery(); }
    private static object? 查(SqlConnection c, string sql) { using var m = new SqlCommand(sql, c); return m.ExecuteScalar(); }

    private static void 塞(SqlConnection c, string 公司, string 指紋, string 收到, int 次數 = 1)
        => 執行(c, $@"INSERT extdata.client_error (client_id, 回報編號, 收到時間, 發生時間, 次數, 指紋, 產品, 版本, 程式代號, 例外型別)
             SELECT client_id, NEWID(), {收到}, SYSUTCDATETIME(), {次數}, '{指紋.PadRight(16, '0')}', N'CY', N'1.0.60', N'ORMAST', N'E{指紋}'
               FROM extdata.api_client WHERE 代號 = '{公司}'");

    private const string 前 = "DATEADD(HOUR, -{0}, SYSUTCDATETIME())";
    private static string 小時前(int h) => string.Format(前, h);

    [TestMethod]
    public void 彙整_分得出新舊_只算這段時間_跨公司合計()
    {
        using var c = 測試庫();
        塞(c, "ab1", "aaaa", 小時前(40));                 // 上次就彙整過
        執行(c, $"INSERT extdata.client_error_digest (已彙整到) VALUES ({小時前(24)})");
        塞(c, "ab1", "aaaa", 小時前(3), 5);
        塞(c, "ab1", "bbbb", 小時前(3), 2);
        塞(c, "ab2", "bbbb", 小時前(2), 4);
        塞(c, "ab2", "cccc", "SYSUTCDATETIME()");         // 剛收到，留給下一次

        var x = ClientErrorDigest.讀取(c);
        Assert.AreEqual((2, 1, 11L), (x.錯誤種類, x.新錯誤, x.次數));
        Assert.AreEqual((true, "Ebbbb", 6L, 2, "ab2"), (x.錯誤[0].是新的, x.錯誤[0].例外型別, x.錯誤[0].次數, x.錯誤[0].公司數, x.錯誤[0].代號));
        Assert.AreEqual((false, "Eaaaa", 5L), (x.錯誤[1].是新的, x.錯誤[1].例外型別, x.錯誤[1].次數));
        Assert.AreEqual(8, x.錯誤[0].錯誤代碼.Length);
        Assert.AreEqual("ab1:7,ab2:4", string.Join(",", x.公司.Select(g => $"{g.代號}:{g.次數}")));

        ClientErrorDigest.標記完成(c, x.止);
        var y = ClientErrorDigest.讀取(c);
        Assert.AreEqual((x.止, 0), (y.起, y.錯誤種類));
        ClientErrorDigest.標記完成(c, x.止.AddDays(-5));   // 不能往回推
        Assert.AreEqual(x.止, ClientErrorDigest.讀取(c).起);
    }

    [TestMethod]
    public void 清除_只刪超過180天的_分批刪得完()
    {
        using var c = 測試庫();
        執行(c, @"INSERT extdata.client_error (client_id, 回報編號, 收到時間, 發生時間, 次數, 指紋, 產品, 版本, 例外型別)
                  SELECT TOP (1200) (SELECT client_id FROM extdata.api_client WHERE 代號 = 'ab1'), NEWID(), DATEADD(DAY, -181, SYSUTCDATETIME()), '20260101', 1, 'x', 'CY', '1', 'E'
                    FROM sys.all_columns a CROSS JOIN sys.all_columns b");
        塞(c, "ab1", "aaaa", "DATEADD(DAY, -179, SYSUTCDATETIME())");
        Assert.AreEqual(1200, ClientErrorDigest.清除過期(c));
        Assert.AreEqual(1, 查(c, "SELECT COUNT(*) FROM extdata.client_error"));
        Assert.AreEqual(0, ClientErrorDigest.清除過期(c));
    }

    [TestMethod]
    public void 時間點不可晚於現在()
    {
        using var c = 測試庫();
        var ex = Assert.ThrowsException<SqlException>(() => ClientErrorDigest.標記完成(c, DateTime.UtcNow.AddHours(1)));
        Assert.AreEqual(50102, ex.Number);
    }

    [TestMethod]
    public async Task 執行_有新錯誤先還原再報失敗_送不到就不推進_剛彙整過就略過()
    {
        // 執行Async 會自己開關連線，這條不能靠回滾，資料真的寫進測試庫、最後清掉
        using var c = 測試庫();
        執行(c, "COMMIT");
        SqlConnection 新連線() { var n = new SqlConnection(Environment.GetEnvironmentVariable("CLIENT_ERROR_TEST_DB")); n.Open(); return n; }
        using var 站 = new 假JobWatch();
        try
        {
            塞(c, "ab1", "aaaa", 小時前(3));

            站.狀態碼 = 500;
            await ClientErrorDigest.執行Async(新連線, 站.新回報, NullLogger.Instance);
            Assert.AreEqual(0, 查(c, "SELECT COUNT(*) FROM extdata.client_error_digest"), "通知沒送到，不可推進");
            CollectionAssert.DoesNotContain(站.種類(), "fail", "還原沒送到時送失敗不會推播，不可當成已通知");

            // 只有還原那一次沒送到：重試後要能通知
            站.清空();
            站.狀態碼 = 200;
            站.壞掉的次數["success"] = 1;

            await ClientErrorDigest.執行Async(新連線, 站.新回報, NullLogger.Instance);
            CollectionAssert.AreEqual(new[] { "start", "success", "success", "fail" }, 站.種類());
            StringAssert.StartsWith(站.內容()[3], "新出現 1 種錯誤");
            Assert.AreEqual(1, 查(c, "SELECT COUNT(*) FROM extdata.client_error_digest"));

            站.清空();
            塞(c, "ab1", "bbbb", "DATEADD(MINUTE, -1, SYSUTCDATETIME())");
            await ClientErrorDigest.執行Async(新連線, 站.新回報, NullLogger.Instance);
            Assert.AreEqual(0, 站.種類().Length, "剛彙整過又重跑不可回報，會蓋掉前一次的紅燈");

            執行(c, $"DELETE extdata.client_error; UPDATE extdata.client_error_digest SET 已彙整到 = {小時前(24)}");
            await ClientErrorDigest.執行Async(新連線, 站.新回報, NullLogger.Instance);
            CollectionAssert.AreEqual(new[] { "start", "success" }, 站.種類());
        }
        finally
        {
            執行(c, "DELETE extdata.client_error; DELETE extdata.client_error_digest;");
        }
    }

    [TestMethod]
    public async Task 執行_連不上資料庫_回報失敗但不丟例外()
    {
        using var 站 = new 假JobWatch();
        await ClientErrorDigest.執行Async(() => throw new InvalidOperationException("連不上"), 站.新回報, NullLogger.Instance);
        CollectionAssert.AreEqual(new[] { "success", "fail" }, 站.種類(), "昨天的紅燈還亮著也要能通知");
        StringAssert.Contains(站.內容()[1], "彙整本身失敗");
    }

    private sealed class 假JobWatch : IDisposable
    {
        private readonly HttpListener _站 = new();
        private readonly List<(string 種類, string 內容)> _收到 = new();
        private readonly string _網址;
        public volatile int 狀態碼 = 200;
        public readonly System.Collections.Concurrent.ConcurrentDictionary<string, int> 壞掉的次數 = new();

        public 假JobWatch()
        {
            var 埠 = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0);
            埠.Start();
            _網址 = $"http://localhost:{((IPEndPoint)埠.LocalEndpoint).Port}/ping/x";
            埠.Stop();
            _站.Prefixes.Add(_網址 + "/");
            _站.Start();
            _ = Task.Run(async () =>
            {
                try
                {
                    while (true)
                    {
                        var x = await _站.GetContextAsync();
                        var 內容 = await new StreamReader(x.Request.InputStream, Encoding.UTF8).ReadToEndAsync();
                        var 種 = x.Request.Url!.Segments[^1];
                        lock (_收到) _收到.Add((種, 內容));
                        var 剩 = 壞掉的次數.GetValueOrDefault(種);
                        壞掉的次數[種] = Math.Max(0, 剩 - 1);
                        x.Response.StatusCode = 剩 > 0 ? 500 : 狀態碼;
                        x.Response.Close();
                    }
                }
                catch (Exception) when (!_站.IsListening) { }
            });
        }

        public JobWatch 新回報() => new(_網址, NullLogger.Instance);
        public string[] 種類() { lock (_收到) return _收到.Select(x => x.種類).ToArray(); }
        public string[] 內容() { lock (_收到) return _收到.Select(x => x.內容).ToArray(); }
        public void 清空() { lock (_收到) _收到.Clear(); }
        public void Dispose() => _站.Close();
    }
}
