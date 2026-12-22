using System.Text;
using System.Text.Json;
using TS.API.ExtData;

namespace ExtDataApi.Tests;

[TestClass]
public class ClientErrorTests
{
    private static readonly DateTime 現在 = new(2026, 12, 23, 8, 0, 0, DateTimeKind.Utc);
    private const string 編號 = "11111111-1111-1111-1111-111111111111";

    private static ClientErrorBatch? 解析(string json) => ClientErrorParser.解析(Encoding.UTF8.GetBytes(json), 現在);

    private static string 一筆(string 其他 = "", string id = 編號)
        => $$"""{"id":"{{id}}","at":"2026-12-23T07:00:00Z","product":"CY","version":"1.0.58","type":"System.Exception"{{其他}}}""";

    private static string 包(params string[] 筆) => "{\"items\":[" + string.Join(",", 筆) + "]}";

    [TestMethod]
    public void 正常一筆_欄位齊全()
    {
        var b = 解析(包(一筆(""","count":3,"os":"10.0","db":"darbcycsa1","program":"ORMAST","sqlNumber":207,"message":"無效的資料行名稱 '料號'","stack":"   at A.B()" """)))!;
        Assert.AreEqual(0, b.不合格筆數);
        var i = b.項目.Single();
        Assert.AreEqual(Guid.Parse(編號), i.Id);
        Assert.AreEqual(new DateTime(2026, 12, 23, 7, 0, 0), i.At);
        Assert.AreEqual(3, i.Count);
        Assert.AreEqual("ORMAST", i.Program);
        Assert.AreEqual(207, i.SqlNumber);
        Assert.AreEqual("無效的資料行名稱 '料號'", i.Message);
        StringAssert.Matches(i.Fingerprint, new("^[0-9a-f]{16}$"));
    }

    [DataTestMethod]
    [DataRow("不是json")]
    [DataRow("[]")]
    [DataRow("{}")]
    [DataRow("""{"items":[]}""")]
    [DataRow("""{"items":"x"}""")]
    public void 整體形狀不對_回null(string json) => Assert.IsNull(解析(json));

    [TestMethod]
    public void 筆數上限()
    {
        Assert.AreEqual(20, 解析(包(Enumerable.Range(0, 20).Select(_ => 一筆(id: Guid.NewGuid().ToString())).ToArray()))!.項目.Count);
        Assert.IsNull(解析(包(Enumerable.Range(0, 21).Select(_ => 一筆(id: Guid.NewGuid().ToString())).ToArray())));
    }

    [TestMethod]
    public void 一筆壞的_其他照收()
    {
        var b = 解析(包(一筆(), 一筆(id: "不是guid"), "5", """{"id":"22222222-2222-2222-2222-222222222222"}"""))!;
        Assert.AreEqual(1, b.項目.Count);
        Assert.AreEqual(3, b.不合格筆數);
    }

    [TestMethod]
    public void 不成對代理字元_只略過那一筆()
    {
        var b = 解析(包(一筆(",\"message\":\"\\ud800\""), 一筆(id: "22222222-2222-2222-2222-222222222222")))!;
        Assert.AreEqual(1, b.項目.Count);
        Assert.AreEqual(1, b.不合格筆數);
    }

    [TestMethod]
    public void 開頭有BOM_照常解析()
        => Assert.AreEqual(1, ClientErrorParser.解析(Encoding.UTF8.GetPreamble().Concat(Encoding.UTF8.GetBytes(包(一筆()))).ToArray(), 現在)!.項目.Count);

    /// <summary>每個欄位都塞滿中文、用預設編碼（每字 6 位元組）的滿批，不得超過本文上限。</summary>
    [TestMethod]
    public async Task 全部合格的滿批_不會被本文上限擋下()
    {
        string 滿(int n) => new('錯', n);
        var 本文 = JsonSerializer.SerializeToUtf8Bytes(new
        {
            items = Enumerable.Range(0, 20).Select(_ => new
            {
                id = Guid.NewGuid(), at = 現在, count = 1, product = 滿(20), version = 滿(40), os = 滿(60), db = 滿(60),
                program = 滿(60), type = 滿(400), sqlNumber = 207, message = 滿(1000), stack = 滿(8000),
            }),
        });
        var 讀到 = await ClientErrorFunctions.讀本文(new MemoryStream(本文), ClientErrorFunctions.本文上限, default);
        Assert.IsNotNull(讀到, $"{本文.Length} 位元組被擋");
        Assert.AreEqual(20, ClientErrorParser.解析(讀到, 現在)!.項目.Count);
    }

    [TestMethod]
    public void 超長截斷_不切開代理字元對()
    {
        var i = 解析(包(一筆($",\"message\":\"{new string('a', 999)}😀尾\",\"stack\":\"{new string('s', 9000)}\"")))!.項目.Single();
        Assert.AreEqual(999, i.Message!.Length);
        Assert.AreEqual(8000, i.Stack!.Length);
    }

    [DataTestMethod]
    [DataRow("1999-01-01T00:00:00Z")]
    [DataRow("2030-01-01T00:00:00Z")]
    [DataRow("亂寫")]
    public void 離譜的時間_改用收到時間(string at)
        => Assert.AreEqual(現在, 解析(包(一筆().Replace("2026-12-23T07:00:00Z", at)))!.項目.Single().At);

    [DataTestMethod]
    [DataRow("-5", 1)]
    [DataRow("0", 1)]
    [DataRow("\"3\"", 1)]
    [DataRow("999999999", 100000)]
    public void 次數限制在合理範圍(string count, int 預期)
        => Assert.AreEqual(預期, 解析(包(一筆(",\"count\":" + count)))!.項目.Single().Count);

    // ───────────── 指紋 ─────────────

    private const string 堆疊 = "   at System.Linq.Enumerable.First[T](IEnumerable`1 s)\n   at LogicBll.E.OrmastBll.<Load>b__12_0(Row r) in C:\\x\\OrmastBll.cs:line 40\n   at ViewModel.E.OrmastViewModel.<Query>d__7.MoveNext()\n   at System.Threading.Tasks.Task.Run()\n   at TsERP.App.Main()";

    [TestMethod]
    public void 指紋_行號與編譯器編號改變仍相同()
    {
        var 改版後 = 堆疊.Replace("line 40", "line 99").Replace("b__12_0", "b__15_2").Replace("d__7", "d__9");
        Assert.AreEqual(ClientErrorParser.指紋("X", null, "ORMAST", 堆疊), ClientErrorParser.指紋("X", null, "ORMAST", 改版後));
    }

    [TestMethod]
    public void 指紋_型別_程式_SQL號碼_自家方法不同就不同()
    {
        var 基準 = ClientErrorParser.指紋("X", 207, "ORMAST", 堆疊);
        Assert.AreNotEqual(基準, ClientErrorParser.指紋("Y", 207, "ORMAST", 堆疊));
        Assert.AreNotEqual(基準, ClientErrorParser.指紋("X", 208, "ORMAST", 堆疊));
        Assert.AreNotEqual(基準, ClientErrorParser.指紋("X", 207, "PREORD", 堆疊));
        Assert.AreNotEqual(基準, ClientErrorParser.指紋("X", 207, "ORMAST", 堆疊.Replace("<Query>", "<Save>")));
    }

    [TestMethod]
    public void 指紋_框架層不同不影響_全是框架時取最上層()
    {
        Assert.AreEqual(ClientErrorParser.指紋("X", null, null, 堆疊),
            ClientErrorParser.指紋("X", null, null, 堆疊.Replace("System.Linq.Enumerable.First", "System.Linq.Enumerable.Single")));
        Assert.AreNotEqual(ClientErrorParser.指紋("X", null, null, "   at System.A.B()"),
            ClientErrorParser.指紋("X", null, null, "   at System.A.C()"));
        Assert.AreEqual(16, ClientErrorParser.指紋("X", null, null, null).Length);
    }

    private static string 兩層(string 最上層) => ClientErrorParser.指紋("X", null, "ORMAST", $"   at {最上層}\n   at LogicBll.Foo.Bar()");

    [DataTestMethod]
    [DataRow("lambda_method1(Closure , QueryContext )", "lambda_method37(Closure , QueryContext )")]
    [DataRow("A.B.<第二階段>g__取資料|3()", "A.B.<第二階段>g__取資料|5()")]
    [DataRow("A.B.<Run>g__Do_It|12_0()", "A.B.<Run>g__Do_It|14_1()")]
    [DataRow("A.B.<>c__DisplayClass4_0.<Run>b__1()", "A.B.<>c__DisplayClass6_0.<Run>b__2()")]
    public void 指紋_執行期與編譯器流水號不影響(string 前, string 後) => Assert.AreEqual(兩層(前), 兩層(後));

    [TestMethod]
    public void 指紋_區域函式名稱不同就不同()
        => Assert.AreNotEqual(兩層("A.B.<Run>g__取資料|3()"), 兩層("A.B.<Run>g__存資料|3()"));

    [TestMethod]
    public void 指紋_Dapper佔滿前三層時_仍分得出呼叫端()
    {
        const string dapper = "   at Dapper.SqlMapper.ExecuteCommand(X x)\n   at Dapper.SqlMapper.ExecuteImpl(X x)\n   at Dapper.SqlMapper.Execute(X x)\n";
        Assert.AreNotEqual(ClientErrorParser.指紋("X", null, "ORMAST", dapper + "   at A.甲()"),
            ClientErrorParser.指紋("X", null, "ORMAST", dapper + "   at A.乙()"));
    }

    [TestMethod, Timeout(2000)]
    public void 指紋_大量空行不拖慢()
    {
        var 空行 = new string('\n', 8000);
        for (var i = 0; i < 100; i++) ClientErrorParser.指紋("X", null, null, 空行);
    }

    [TestMethod]
    public void 例外摘要_不含訊息內容()
        => Assert.AreEqual("InvalidOperationException", ClientErrorFunctions.例外摘要(new InvalidOperationException("客戶甲 12345678")));

    // ───────────── 本文上限 ─────────────

    [TestMethod]
    public async Task 本文剛好上限可讀_多一位元組回null()
    {
        Assert.AreEqual(10_000, (await ClientErrorFunctions.讀本文(new MemoryStream(new byte[10_000]), 10_000, default))!.Length);
        Assert.IsNull(await ClientErrorFunctions.讀本文(new MemoryStream(new byte[10_001]), 10_000, default));
    }

    /// <summary>程序用固定的 JSON 欄名讀資料，屬性改名會讓欄位靜靜變成 NULL。</summary>
    [TestMethod]
    public void 送進資料庫的欄名_與程序一致()
    {
        var i = 解析(包(一筆()))!.項目;
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(i, ClientErrorFunctions.寫入選項));
        CollectionAssert.AreEquivalent(
            new[] { "id", "at", "count", "fingerprint", "product", "version", "os", "db", "program", "type", "sqlNumber", "message", "stack" },
            doc.RootElement[0].EnumerateObject().Select(p => p.Name).ToArray());
    }
}
