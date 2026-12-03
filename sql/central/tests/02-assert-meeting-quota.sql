/*============================================================================
  本機測試庫專用：客戶群組配額＋會議紀錄物件的斷言測試

  A. 回歸：只有公司／全域規則時，新版 usp_quota_check 與 ufn_quota_status 的輸出
     和舊版副本（qtest.*_old，01-snapshot 建立）逐案完全相同。
  B. 群組規則：群組合計、公司 > 群組 > 全域、不同群組互不影響、層級約束。
  C. 會議程序：權杖情境查詢（額度、白名單）、用量去重、未知 jti、歸屬不符。

  全部包在一個交易裡、最後 ROLLBACK，可重跑；結果存在表變數（不受 ROLLBACK 影響）。
  最後一個結果集是總表；任何一列 通過 = 0 即失敗，並以 THROW 讓 sqlcmd -b 回非 0。
============================================================================*/
SET NOCOUNT ON;
SET XACT_ABORT OFF;
IF DB_NAME() NOT LIKE '%meetingtest%'
    THROW 50999, N'02-assert 只准跑在 *meetingtest* 測試庫。', 1;
IF OBJECT_ID('qtest.usp_quota_check_old') IS NULL OR OBJECT_ID('qtest.ufn_quota_status_old') IS NULL
    THROW 50998, N'缺舊版副本，請先跑 01-snapshot-old-quota.sql（必須在 20261204-001 之前）。', 1;

DECLARE @r TABLE (序 int IDENTITY(1,1), 測項 nvarchar(200), 通過 bit, 實際 nvarchar(400));
DECLARE @t datetime2 = '2026-12-15T04:00:00';   -- UTC；台灣 12/15 12:00

IF OBJECT_ID('tempdb..#sc') IS NOT NULL DROP TABLE #sc;
IF OBJECT_ID('tempdb..#res') IS NOT NULL DROP TABLE #res;
CREATE TABLE #sc (sc int IDENTITY(1,1) PRIMARY KEY, client_id int NULL, dataset varchar(30), provider varchar(20) NULL);
CREATE TABLE #res (版 char(3), sc int NULL,
    結果 varchar(10), quota_id int, 期間 char(1), 計量 varchar(10), 上限 decimal(18,4), 已用 decimal(18,6),
    剩餘 decimal(18,6), 使用率百分比 decimal(18,2), 重置時間_台灣 datetime, 重置時間_utc datetime,
    超額處理 varchar(5), 評估規則數 int,
    o_結果 varchar(10), o_quota_id int, o_期間 char(1), o_計量 varchar(10), o_上限 decimal(18,4),
    o_已用 decimal(18,6), o_剩餘 decimal(18,6), o_重置 datetime, o_超額處理 varchar(5));

BEGIN TRAN;

DECLARE @n1 int = (SELECT client_id FROM extdata.api_client WHERE 代號 = 'nogi01');
DECLARE @n2 int = (SELECT client_id FROM extdata.api_client WHERE 代號 = 'nogi02');
DECLARE @n3 int = (SELECT client_id FROM extdata.api_client WHERE 代號 = 'nogi03');
DECLARE @cy int = (SELECT client_id FROM extdata.api_client WHERE 代號 = 'CY');
DECLARE @lt int = (SELECT client_id FROM extdata.api_client WHERE 代號 = 'LIGHT');

INSERT @r SELECT N'前置：nogi01～03、CY、LIGHT 都在且群組回填正確',
    CASE WHEN @n1 IS NOT NULL AND @n2 IS NOT NULL AND @n3 IS NOT NULL AND @cy IS NOT NULL AND @lt IS NOT NULL
          AND (SELECT COUNT(*) FROM extdata.api_client WHERE 代號 LIKE 'nogi0[1-5]' AND 客戶群組 = 'nogi') = 5
          AND (SELECT 客戶群組 FROM extdata.api_client WHERE client_id = @cy) = 'cy'
          AND (SELECT 客戶群組 FROM extdata.api_client WHERE client_id = @lt) = 'light'
         THEN 1 ELSE 0 END,
    (SELECT STRING_AGG(代號 + '=' + ISNULL(客戶群組, 'NULL'), ',') FROM extdata.api_client);

/*──────── A. 回歸：只有公司／全域規則 ────────*/
-- 清掉既有規則（交易內，最後 ROLLBACK），換成涵蓋各種組合的規則組
UPDATE extdata.api_quota SET 啟用 = 'N';
INSERT extdata.api_quota (client_id, dataset, provider, 期間, 計量, 上限, 警告百分比, 超額處理)
VALUES (NULL, 'decide',  NULL,         'D', 'CALL',  2000, 80, 'BLOCK'),
       (NULL, 'meeting', NULL,         'D', 'CALL',     5, 80, 'BLOCK'),
       (@n1,  NULL,      NULL,         'M', 'TOKEN', 1000, 50, 'BLOCK'),
       (@n2,  NULL,      NULL,         'D', 'CALL',     3, 60, 'BLOCK'),
       (NULL, NULL,      'CLOUDFLARE', 'M', 'COST',     1, 80, 'BILL'),
       (NULL, 'x',       NULL,         'D', 'ROW',     10, 80, 'BILL'),
       (@n3,  'x',       NULL,         'D', 'ROW',      4, 80, 'BLOCK'),
       (NULL, NULL,      NULL,         'M', 'CALL',   100, 90, 'BLOCK');
INSERT extdata.api_quota (client_id, dataset, provider, 期間, 計量, 上限, 啟用)
VALUES (@cy, 'meeting', NULL, 'D', 'CALL', 1, 'N');   -- 停用中的規則不得生效

INSERT extdata.api_price (provider, 服務項目, 計量, 每單位基數, 成本單價, 售價單價, 幣別, 生效日)
SELECT 'CLOUDFLARE', N'qtest', 'CALL', 1, 0.3, 0.5, 'USD', '2026-01-01'
WHERE NOT EXISTS (SELECT 1 FROM extdata.api_price WHERE provider = 'CLOUDFLARE' AND 服務項目 = N'qtest');

-- 用量
EXEC extdata.usp_quota_consume @client_id = @n1, @dataset = 'decide',  @provider = 'CLOUDFLARE', @服務項目 = N'qtest', @次數 = 3, @input_tokens = 400, @output_tokens = 200, @現在_utc = @t;
EXEC extdata.usp_quota_consume @client_id = @n2, @dataset = 'meeting', @provider = 'GEMINI', @次數 = 4, @筆數 = 50, @現在_utc = @t;
EXEC extdata.usp_quota_consume @client_id = @n3, @dataset = 'x',       @provider = 'INTERNAL', @次數 = 1, @筆數 = 4, @現在_utc = @t;
EXEC extdata.usp_quota_consume @client_id = @cy, @dataset = 'meeting', @provider = 'GEMINI', @次數 = 5, @筆數 = 9, @現在_utc = @t;
EXEC extdata.usp_quota_consume @client_id = @lt, @dataset = 'x',       @provider = NULL, @次數 = 2, @筆數 = 8, @現在_utc = @t;
EXEC extdata.usp_quota_consume @client_id = @n1, @dataset = 'decide',  @provider = 'CLOUDFLARE', @服務項目 = N'qtest', @次數 = 1, @現在_utc = '2026-12-01T03:00:00';

INSERT #sc (client_id, dataset, provider)
SELECT c.v, d.v, p.v
FROM (VALUES (@n1), (@n2), (@n3), (@cy), (@lt), (999999), (NULL)) AS c(v)
CROSS JOIN (VALUES ('decide'), ('meeting'), ('x'), ('other')) AS d(v)
CROSS JOIN (VALUES (CONVERT(varchar(20), NULL)), ('CLOUDFLARE'), ('GEMINI'), ('INTERNAL')) AS p(v);

DECLARE @sc int, @c int, @d varchar(30), @p varchar(20);
DECLARE @o1 varchar(10), @o2 int, @o3 char(1), @o4 varchar(10), @o5 decimal(18,4), @o6 decimal(18,6), @o7 decimal(18,6), @o8 datetime, @o9 varchar(5);
DECLARE cur CURSOR LOCAL FAST_FORWARD FOR SELECT sc, client_id, dataset, provider FROM #sc ORDER BY sc;
OPEN cur;
FETCH NEXT FROM cur INTO @sc, @c, @d, @p;
WHILE @@FETCH_STATUS = 0
BEGIN
    INSERT #res (結果, quota_id, 期間, 計量, 上限, 已用, 剩餘, 使用率百分比, 重置時間_台灣, 重置時間_utc, 超額處理, 評估規則數)
    EXEC qtest.usp_quota_check_old @client_id = @c, @dataset = @d, @provider = @p, @現在_utc = @t,
         @結果 = @o1 OUTPUT, @out_quota_id = @o2 OUTPUT, @out_期間 = @o3 OUTPUT, @out_計量 = @o4 OUTPUT,
         @out_上限 = @o5 OUTPUT, @out_已用 = @o6 OUTPUT, @out_剩餘 = @o7 OUTPUT, @out_重置時間_utc = @o8 OUTPUT, @out_超額處理 = @o9 OUTPUT;
    UPDATE #res SET 版 = 'old', sc = @sc, o_結果 = @o1, o_quota_id = @o2, o_期間 = @o3, o_計量 = @o4, o_上限 = @o5,
                    o_已用 = @o6, o_剩餘 = @o7, o_重置 = @o8, o_超額處理 = @o9
     WHERE sc IS NULL;

    INSERT #res (結果, quota_id, 期間, 計量, 上限, 已用, 剩餘, 使用率百分比, 重置時間_台灣, 重置時間_utc, 超額處理, 評估規則數)
    EXEC extdata.usp_quota_check @client_id = @c, @dataset = @d, @provider = @p, @現在_utc = @t,
         @結果 = @o1 OUTPUT, @out_quota_id = @o2 OUTPUT, @out_期間 = @o3 OUTPUT, @out_計量 = @o4 OUTPUT,
         @out_上限 = @o5 OUTPUT, @out_已用 = @o6 OUTPUT, @out_剩餘 = @o7 OUTPUT, @out_重置時間_utc = @o8 OUTPUT, @out_超額處理 = @o9 OUTPUT;
    UPDATE #res SET 版 = 'new', sc = @sc, o_結果 = @o1, o_quota_id = @o2, o_期間 = @o3, o_計量 = @o4, o_上限 = @o5,
                    o_已用 = @o6, o_剩餘 = @o7, o_重置 = @o8, o_超額處理 = @o9
     WHERE sc IS NULL;

    FETCH NEXT FROM cur INTO @sc, @c, @d, @p;
END
CLOSE cur; DEALLOCATE cur;

DECLARE @情境數 int = (SELECT COUNT(*) FROM #sc);
DECLARE @差異 int = (
    SELECT COUNT(*) FROM (
        (SELECT sc, 結果, quota_id, 期間, 計量, 上限, 已用, 剩餘, 使用率百分比, 重置時間_台灣, 重置時間_utc, 超額處理, 評估規則數,
                o_結果, o_quota_id, o_期間, o_計量, o_上限, o_已用, o_剩餘, o_重置, o_超額處理 FROM #res WHERE 版 = 'old'
         EXCEPT
         SELECT sc, 結果, quota_id, 期間, 計量, 上限, 已用, 剩餘, 使用率百分比, 重置時間_台灣, 重置時間_utc, 超額處理, 評估規則數,
                o_結果, o_quota_id, o_期間, o_計量, o_上限, o_已用, o_剩餘, o_重置, o_超額處理 FROM #res WHERE 版 = 'new')
        UNION ALL
        (SELECT sc, 結果, quota_id, 期間, 計量, 上限, 已用, 剩餘, 使用率百分比, 重置時間_台灣, 重置時間_utc, 超額處理, 評估規則數,
                o_結果, o_quota_id, o_期間, o_計量, o_上限, o_已用, o_剩餘, o_重置, o_超額處理 FROM #res WHERE 版 = 'new'
         EXCEPT
         SELECT sc, 結果, quota_id, 期間, 計量, 上限, 已用, 剩餘, 使用率百分比, 重置時間_台灣, 重置時間_utc, 超額處理, 評估規則數,
                o_結果, o_quota_id, o_期間, o_計量, o_上限, o_已用, o_剩餘, o_重置, o_超額處理 FROM #res WHERE 版 = 'old')
    ) x);
INSERT @r SELECT N'A1 usp_quota_check 新舊逐案相同（結果集＋9 個 OUTPUT）', CASE WHEN @差異 = 0 AND @情境數 = 112 THEN 1 ELSE 0 END,
    N'情境 ' + CONVERT(nvarchar(10), @情境數) + N'，差異列 ' + CONVERT(nvarchar(10), @差異);

-- 情境要真的打到各種結果，否則「相同」沒有說服力
INSERT @r SELECT N'A2 回歸情境涵蓋 ALLOW／WARN／BLOCK／OVERAGE',
    CASE WHEN (SELECT COUNT(DISTINCT o_結果) FROM #res WHERE 版 = 'new') = 4 THEN 1 ELSE 0 END,
    (SELECT STRING_AGG(o_結果 + ':' + CONVERT(nvarchar(10), n), ',') FROM (SELECT o_結果, n = COUNT(*) FROM #res WHERE 版 = 'new' GROUP BY o_結果) g);

DECLARE @s差異 int = (
    SELECT COUNT(*) FROM (
        (SELECT * FROM qtest.ufn_quota_status_old(NULL, @t) EXCEPT SELECT * FROM extdata.ufn_quota_status(NULL, @t))
        UNION ALL
        (SELECT * FROM extdata.ufn_quota_status(NULL, @t) EXCEPT SELECT * FROM qtest.ufn_quota_status_old(NULL, @t))
    ) x);
DECLARE @s列 int = (SELECT COUNT(*) FROM extdata.ufn_quota_status(NULL, @t));
INSERT @r SELECT N'A3 ufn_quota_status 新舊全表相同（全部公司）', CASE WHEN @s差異 = 0 AND @s列 > 0 THEN 1 ELSE 0 END,
    N'列數 ' + CONVERT(nvarchar(10), @s列) + N'，差異 ' + CONVERT(nvarchar(10), @s差異);

DECLARE @s差異2 int = (
    SELECT COUNT(*) FROM (
        (SELECT * FROM qtest.ufn_quota_status_old(@n2, @t) EXCEPT SELECT * FROM extdata.ufn_quota_status(@n2, @t))
        UNION ALL
        (SELECT * FROM extdata.ufn_quota_status(@n2, @t) EXCEPT SELECT * FROM qtest.ufn_quota_status_old(@n2, @t))
    ) x);
INSERT @r SELECT N'A4 ufn_quota_status 新舊相同（單一公司 nogi02）', CASE WHEN @s差異2 = 0 THEN 1 ELSE 0 END,
    N'差異 ' + CONVERT(nvarchar(10), @s差異2);

/*──────── B. 群組規則 ────────*/
-- 只留下會議每月秒數相關規則，避免其他分組干擾判讀
UPDATE extdata.api_quota SET 啟用 = 'N';
DECLARE @qg int, @qc int, @qall int;
INSERT extdata.api_quota (客戶群組, dataset, 期間, 計量, 上限, 超額處理) VALUES ('nogi', 'meeting', 'M', 'ROW', 100, 'BLOCK');
SET @qg = SCOPE_IDENTITY();

-- 目前 nogi02 本月 meeting 筆數 50（A 段）；再加 nogi01 30、nogi03 25 → 群組 105
EXEC extdata.usp_quota_consume @client_id = @n1, @dataset = 'meeting', @provider = 'GEMINI', @次數 = 1, @筆數 = 30, @現在_utc = @t;
EXEC extdata.usp_quota_consume @client_id = @n3, @dataset = 'meeting', @provider = 'GEMINI', @次數 = 1, @筆數 = 25, @現在_utc = @t;
-- 上個月的量不得算進來
EXEC extdata.usp_quota_consume @client_id = @n3, @dataset = 'meeting', @provider = 'GEMINI', @次數 = 1, @筆數 = 999, @現在_utc = '2026-11-20T04:00:00';

DECLARE @tw date = '2026-12-15';
INSERT @r SELECT N'B1 群組規則已用＝群組內各公司本月合計（30+50+25＝105）',
    CASE WHEN (SELECT 已用 FROM extdata.ufn_quota_select(@n2, 'meeting', 'GEMINI', @tw) WHERE quota_id = @qg) = 105 THEN 1 ELSE 0 END,
    (SELECT N'quota_id=' + CONVERT(nvarchar(10), quota_id) + N' 已用=' + CONVERT(nvarchar(30), 已用)
       FROM extdata.ufn_quota_select(@n2, 'meeting', 'GEMINI', @tw) WHERE 期間 = 'M' AND 計量 = 'ROW');

SELECT @o1 = NULL, @o2 = NULL;
EXEC extdata.usp_quota_check @client_id = @n3, @dataset = 'meeting', @provider = 'GEMINI', @現在_utc = @t,
     @結果 = @o1 OUTPUT, @out_quota_id = @o2 OUTPUT, @out_已用 = @o6 OUTPUT;
INSERT @r SELECT N'B2 群組用完 → 群組內任一公司 usp_quota_check 都 BLOCK', CASE WHEN @o1 = 'BLOCK' AND @o2 = @qg AND @o6 = 105 THEN 1 ELSE 0 END,
    N'結果=' + ISNULL(@o1, 'NULL') + N' quota=' + ISNULL(CONVERT(nvarchar(10), @o2), 'NULL') + N' 已用=' + ISNULL(CONVERT(nvarchar(30), @o6), 'NULL');

SELECT @o1 = NULL, @o2 = NULL;
EXEC extdata.usp_quota_check @client_id = @cy, @dataset = 'meeting', @provider = 'GEMINI', @現在_utc = @t,
     @結果 = @o1 OUTPUT, @out_quota_id = @o2 OUTPUT;
INSERT @r SELECT N'B3 別的群組（cy）不受 nogi 群組規則影響', CASE WHEN @o1 = 'ALLOW' AND @o2 IS NULL THEN 1 ELSE 0 END,
    N'結果=' + ISNULL(@o1, 'NULL') + N' quota=' + ISNULL(CONVERT(nvarchar(10), @o2), 'NULL');

INSERT extdata.api_quota (client_id, dataset, 期間, 計量, 上限, 超額處理) VALUES (@n1, 'meeting', 'M', 'ROW', 1000, 'BLOCK');
SET @qc = SCOPE_IDENTITY();
INSERT @r SELECT N'B4 公司規則優先於群組規則（nogi01 選公司規則、已用＝自己的 30）',
    CASE WHEN EXISTS (SELECT 1 FROM extdata.ufn_quota_select(@n1, 'meeting', 'GEMINI', @tw) WHERE quota_id = @qc AND 已用 = 30)
          AND NOT EXISTS (SELECT 1 FROM extdata.ufn_quota_select(@n1, 'meeting', 'GEMINI', @tw) WHERE quota_id = @qg)
         THEN 1 ELSE 0 END,
    (SELECT STRING_AGG(CONVERT(nvarchar(10), quota_id) + N':' + CONVERT(nvarchar(30), 已用), ',') FROM extdata.ufn_quota_select(@n1, 'meeting', 'GEMINI', @tw));

SELECT @o1 = NULL;
EXEC extdata.usp_quota_check @client_id = @n1, @dataset = 'meeting', @provider = 'GEMINI', @現在_utc = @t, @結果 = @o1 OUTPUT, @out_quota_id = @o2 OUTPUT;
INSERT @r SELECT N'B5 nogi01 有公司規則 → 群組用完也不擋', CASE WHEN @o1 = 'ALLOW' AND @o2 = @qc THEN 1 ELSE 0 END,
    N'結果=' + ISNULL(@o1, 'NULL') + N' quota=' + ISNULL(CONVERT(nvarchar(10), @o2), 'NULL');

-- 群組沒規則的客戶在這之前應判為「無會議額度」（C 段的 LIGHT 未開通情境要在加全域規則前測）
DECLARE @ctx TABLE (客戶群組 varchar(30), 有額度規則 bit, limitSec int, usedSec int, quota_id int, ips varchar(max));
INSERT @ctx EXEC extdata.usp_meeting_token_context @client_id = @lt, @現在_utc = @t;
INSERT @r SELECT N'C1 沒有任何會議額度規則的群組 → 有額度規則=0、limitSec=0',
    CASE WHEN (SELECT 有額度規則 FROM @ctx) = 0 AND (SELECT limitSec FROM @ctx) = 0 AND (SELECT 客戶群組 FROM @ctx) = 'light' THEN 1 ELSE 0 END,
    (SELECT CONCAT(客戶群組, ' ', 有額度規則, ' ', limitSec, ' ', usedSec) FROM @ctx);

INSERT extdata.api_quota (dataset, 期間, 計量, 上限, 超額處理) VALUES ('meeting', 'M', 'ROW', 50, 'BLOCK');
SET @qall = SCOPE_IDENTITY();
INSERT @r SELECT N'B6 群組規則優先於全域規則（nogi02 仍選群組規則）',
    CASE WHEN EXISTS (SELECT 1 FROM extdata.ufn_quota_select(@n2, 'meeting', 'GEMINI', @tw) WHERE quota_id = @qg)
          AND NOT EXISTS (SELECT 1 FROM extdata.ufn_quota_select(@n2, 'meeting', 'GEMINI', @tw) WHERE quota_id = @qall) THEN 1 ELSE 0 END,
    (SELECT STRING_AGG(CONVERT(nvarchar(10), quota_id), ',') FROM extdata.ufn_quota_select(@n2, 'meeting', 'GEMINI', @tw));
INSERT @r SELECT N'B7 沒有群組規則的客戶（cy）落到全域規則，已用＝自己的 9',
    CASE WHEN EXISTS (SELECT 1 FROM extdata.ufn_quota_select(@cy, 'meeting', 'GEMINI', @tw) WHERE quota_id = @qall AND 已用 = 9) THEN 1 ELSE 0 END,
    (SELECT STRING_AGG(CONVERT(nvarchar(10), quota_id) + N':' + CONVERT(nvarchar(30), 已用), ',') FROM extdata.ufn_quota_select(@cy, 'meeting', 'GEMINI', @tw));

INSERT @r SELECT N'B8 ufn_quota_status：群組規則對 nogi02～05 生效、已用 105；對 nogi01 被公司規則取代',
    CASE WHEN (SELECT COUNT(*) FROM extdata.ufn_quota_status(NULL, @t) WHERE quota_id = @qg AND 是否生效 = 'Y' AND 已用 = 105
                 AND client代號 IN ('nogi02', 'nogi03', 'nogi04', 'nogi05')) = 4
          AND EXISTS (SELECT 1 FROM extdata.ufn_quota_status(NULL, @t) WHERE quota_id = @qg AND client代號 = 'nogi01' AND 是否生效 = 'N')
          AND NOT EXISTS (SELECT 1 FROM extdata.ufn_quota_status(NULL, @t) WHERE quota_id = @qg AND client代號 NOT LIKE 'nogi0_')
         THEN 1 ELSE 0 END,
    (SELECT STRING_AGG(client代號 + ':' + 是否生效 + ':' + CONVERT(nvarchar(30), 已用), ',') FROM extdata.ufn_quota_status(NULL, @t) WHERE quota_id = @qg);
INSERT @r SELECT N'B9 ufn_quota_status：全域規則對 nogi 群組被取代、對 cy 生效',
    CASE WHEN EXISTS (SELECT 1 FROM extdata.ufn_quota_status(NULL, @t) WHERE quota_id = @qall AND client代號 = 'nogi02' AND 是否生效 = 'N')
          AND EXISTS (SELECT 1 FROM extdata.ufn_quota_status(NULL, @t) WHERE quota_id = @qall AND client代號 = 'CY' AND 是否生效 = 'Y' AND 已用 = 9)
         THEN 1 ELSE 0 END, NULL;

DECLARE @擋 bit = 0;
BEGIN TRY
    SAVE TRAN sp_ck;
    INSERT extdata.api_quota (client_id, 客戶群組, dataset, 期間, 計量, 上限) VALUES (@n1, 'nogi', 'meeting', 'M', 'ROW', 1);
END TRY
BEGIN CATCH
    SET @擋 = 1;
    IF XACT_STATE() = 1 ROLLBACK TRAN sp_ck;
END CATCH
INSERT @r SELECT N'B10 同一規則同時填 client_id 與 客戶群組 → 被 CK_api_quota_層級 擋下', @擋, NULL;

/*──────── C. 會議程序 ────────*/
INSERT extdata.api_client_group_ip (客戶群組, cidr, 是否啟用) VALUES
    ('nogi', '203.0.113.0/24', 1), ('nogi', '2001:db8::/32', 1), ('nogi', '198.51.100.7/32', 0), ('cy', '192.0.2.1/32', 1);

DELETE @ctx;
INSERT @ctx EXEC extdata.usp_meeting_token_context @client_id = @n2, @現在_utc = @t;
INSERT @r SELECT N'C2 nogi02 情境：群組 nogi、群組上限 100、已用 105、白名單只含啟用的兩筆（IPv4＋IPv6）',
    CASE WHEN (SELECT 客戶群組 FROM @ctx) = 'nogi' AND (SELECT 有額度規則 FROM @ctx) = 1
          AND (SELECT limitSec FROM @ctx) = 100 AND (SELECT usedSec FROM @ctx) = 105 AND (SELECT quota_id FROM @ctx) = @qg
          AND (SELECT ips FROM @ctx) = '203.0.113.0/24,2001:db8::/32' THEN 1 ELSE 0 END,
    (SELECT CONCAT(客戶群組, ' ', 有額度規則, ' ', limitSec, ' ', usedSec, ' ', quota_id, ' ', ips) FROM @ctx);

DELETE @ctx;
INSERT @ctx EXEC extdata.usp_meeting_token_context @client_id = @n1, @現在_utc = @t;
INSERT @r SELECT N'C3 nogi01 情境：公司規則 1000、已用 30、白名單同群組',
    CASE WHEN (SELECT limitSec FROM @ctx) = 1000 AND (SELECT usedSec FROM @ctx) = 30
          AND (SELECT ips FROM @ctx) = '203.0.113.0/24,2001:db8::/32' THEN 1 ELSE 0 END,
    (SELECT CONCAT(客戶群組, ' ', limitSec, ' ', usedSec, ' ', ips) FROM @ctx);

DELETE @ctx;
INSERT @ctx EXEC extdata.usp_meeting_token_context @client_id = @cy, @現在_utc = @t;
INSERT @r SELECT N'C4 cy 情境：白名單只有 cy 自己的',
    CASE WHEN (SELECT ips FROM @ctx) = '192.0.2.1/32' AND (SELECT 客戶群組 FROM @ctx) = 'cy' THEN 1 ELSE 0 END,
    (SELECT CONCAT(客戶群組, ' ', limitSec, ' ', usedSec, ' ', ips) FROM @ctx);

DECLARE @jti char(32) = REPLACE(CONVERT(char(36), NEWID()), '-', '');
EXEC extdata.usp_meeting_token_record @jti = @jti, @client_id = @n2, @客戶群組 = 'nogi', @uid = N'E001',
     @簽發時間_utc = '2026-12-15T04:00:00', @到期時間_utc = '2026-12-15T06:00:00', @limitSec = 100, @usedSec = 105, @來源ip = '203.0.113.9';

DECLARE @筆數前 int = (SELECT 筆數 FROM extdata.api_usage_counter WHERE client_id = @n2 AND dataset = 'meeting' AND provider = '' AND 期間類型 = 'M' AND 期間起日 = '2026-12-01');
DECLARE @u1 varchar(12), @u2 varchar(12), @u3 varchar(12), @u4 varchar(12), @u5 varchar(12), @id1 bigint, @id2 bigint;
EXEC extdata.usp_meeting_usage_record @jti = @jti, @at_raw = '2026-12-15T03:59:00.123Z', @at_utc = '2026-12-15T03:59:00.123', @sec = 60, @grp = 'nogi', @cid = 'nogi02',
     @input_tokens = 1000, @output_tokens = 200, @model = N'gemini-test', @cost_usd = 0.012, @現在_utc = @t,
     @out_結果 = @u1 OUTPUT, @out_meeting_usage_id = @id1 OUTPUT;
EXEC extdata.usp_meeting_usage_record @jti = @jti, @at_raw = '2026-12-15T03:59:00.123Z', @at_utc = '2026-12-15T03:59:00.123', @sec = 60, @grp = 'nogi', @cid = 'nogi02',
     @input_tokens = 1000, @output_tokens = 200, @model = N'gemini-test', @cost_usd = 0.012, @現在_utc = @t,
     @out_結果 = @u2 OUTPUT, @out_meeting_usage_id = @id2 OUTPUT;
DECLARE @筆數後 int = (SELECT 筆數 FROM extdata.api_usage_counter WHERE client_id = @n2 AND dataset = 'meeting' AND provider = '' AND 期間類型 = 'M' AND 期間起日 = '2026-12-01');
INSERT @r SELECT N'C5 用量第一次 OK、同 jti+at+sec 重送 DUPLICATE，計數器只加一次 60',
    CASE WHEN @u1 = 'OK' AND @u2 = 'DUPLICATE' AND @id1 = @id2 AND @筆數後 - @筆數前 = 60
          AND (SELECT COUNT(*) FROM extdata.meeting_usage WHERE jti = @jti) = 1 THEN 1 ELSE 0 END,
    CONCAT(@u1, '/', @u2, ' 前=', @筆數前, ' 後=', @筆數後);

INSERT @r SELECT N'C6 用量累加 tokens 與次數（GEMINI provider 列）',
    CASE WHEN EXISTS (SELECT 1 FROM extdata.api_usage_counter WHERE client_id = @n2 AND dataset = 'meeting' AND provider = 'GEMINI'
                        AND 期間類型 = 'M' AND 期間起日 = '2026-12-01' AND tokens = 1200 AND 筆數 = 110) THEN 1 ELSE 0 END,
    (SELECT CONCAT(次數, ' ', 筆數, ' ', tokens) FROM extdata.api_usage_counter WHERE client_id = @n2 AND dataset = 'meeting' AND provider = 'GEMINI' AND 期間類型 = 'M' AND 期間起日 = '2026-12-01');

EXEC extdata.usp_meeting_usage_record @jti = @jti, @at_raw = '2026-12-15T03:59:30.000Z', @at_utc = '2026-12-15T03:59:30', @sec = 60, @grp = 'nogi', @cid = 'nogi02', @現在_utc = @t, @out_結果 = @u3 OUTPUT;
EXEC extdata.usp_meeting_usage_record @jti = 'ffffffffffffffffffffffffffffffff', @at_raw = '1', @sec = 1, @grp = 'nogi', @cid = 'nogi02', @現在_utc = @t, @out_結果 = @u4 OUTPUT;
EXEC extdata.usp_meeting_usage_record @jti = @jti, @at_raw = '2026-12-15T03:59:40.000Z', @sec = 1, @grp = 'cy', @cid = 'nogi02', @現在_utc = @t, @out_結果 = @u5 OUTPUT;
INSERT @r SELECT N'C7 不同 at 視為新一筆 OK；未簽發的 jti → UNKNOWN_JTI；grp 不符 → MISMATCH',
    CASE WHEN @u3 = 'OK' AND @u4 = 'UNKNOWN_JTI' AND @u5 = 'MISMATCH'
          AND (SELECT COUNT(*) FROM extdata.meeting_usage WHERE jti = @jti) = 2 THEN 1 ELSE 0 END,
    CONCAT(@u3, '/', @u4, '/', @u5);

DELETE @ctx;
INSERT @ctx EXEC extdata.usp_meeting_token_context @client_id = @n3, @現在_utc = @t;
INSERT @r SELECT N'C8 用量回報後，群組已用同步增加（105＋60＋60＝225）',
    CASE WHEN (SELECT usedSec FROM @ctx) = 225 THEN 1 ELSE 0 END, (SELECT CONCAT(limitSec, ' ', usedSec) FROM @ctx);

-- 跨月：台灣 11/30 23:55 發生的用量在 12/01 00:05 才回報，要算 11 月；at 亂填（未來一天）改用收到時間
DECLARE @jti2 char(32) = REPLACE(CONVERT(char(36), NEWID()), '-', ''), @u6 varchar(12), @u7 varchar(12);
EXEC extdata.usp_meeting_token_record @jti = @jti2, @client_id = @n3, @客戶群組 = 'nogi', @uid = N'E002',
     @簽發時間_utc = '2026-11-30T15:40:00', @到期時間_utc = '2026-11-30T17:40:00', @limitSec = 100, @usedSec = 0;
DECLARE @十一月前 int = ISNULL((SELECT 筆數 FROM extdata.api_usage_counter WHERE client_id = @n3 AND dataset = 'meeting' AND provider = '' AND 期間類型 = 'M' AND 期間起日 = '2026-11-01'), 0);
DECLARE @十二月前 int = ISNULL((SELECT 筆數 FROM extdata.api_usage_counter WHERE client_id = @n3 AND dataset = 'meeting' AND provider = '' AND 期間類型 = 'M' AND 期間起日 = '2026-12-01'), 0);
EXEC extdata.usp_meeting_usage_record @jti = @jti2, @at_raw = '2026-11-30T15:55:00.000Z', @at_utc = '2026-11-30T15:55:00', @sec = 7,
     @grp = 'nogi', @cid = 'nogi03', @現在_utc = '2026-11-30T16:05:00', @out_結果 = @u6 OUTPUT;
EXEC extdata.usp_meeting_usage_record @jti = @jti2, @at_raw = '2026-12-01T16:00:00.000Z', @at_utc = '2026-12-01T16:00:00', @sec = 11,
     @grp = 'nogi', @cid = 'nogi03', @現在_utc = '2026-11-30T16:06:00', @out_結果 = @u7 OUTPUT;
DECLARE @十一月後 int = ISNULL((SELECT 筆數 FROM extdata.api_usage_counter WHERE client_id = @n3 AND dataset = 'meeting' AND provider = '' AND 期間類型 = 'M' AND 期間起日 = '2026-11-01'), 0);
DECLARE @十二月後 int = ISNULL((SELECT 筆數 FROM extdata.api_usage_counter WHERE client_id = @n3 AND dataset = 'meeting' AND provider = '' AND 期間類型 = 'M' AND 期間起日 = '2026-12-01'), 0);
INSERT @r SELECT N'C9 計入月份依 at 的台灣日期（11/30 23:55 → 11 月）；at 超出合理範圍改用收到時間（台灣 12/01 → 12 月）',
    CASE WHEN @u6 = 'OK' AND @u7 = 'OK' AND @十一月後 - @十一月前 = 7 AND @十二月後 - @十二月前 = 11 THEN 1 ELSE 0 END,
    CONCAT('11月+', @十一月後 - @十一月前, ' 12月+', @十二月後 - @十二月前);

ROLLBACK TRAN;

SELECT 序, 通過 = CASE 通過 WHEN 1 THEN N'PASS' ELSE N'FAIL' END, 測項, 實際 FROM @r ORDER BY 序;
DECLARE @fail int = (SELECT COUNT(*) FROM @r WHERE 通過 = 0), @all int = (SELECT COUNT(*) FROM @r);
PRINT N'=== 斷言 ' + CONVERT(nvarchar(10), @all) + N' 項，失敗 ' + CONVERT(nvarchar(10), @fail) + N' 項 ===';
IF @fail > 0 THROW 50990, N'有斷言失敗', 1;
GO
