/*============================================================================
  中央庫：客戶群組＋配額規則加「客戶群組」層

  【為什麼】
    同一個客戶底下有多家公司（禾久 nogi01～nogi05 各是一筆 api_client），
    會議紀錄這類服務的額度要以「客戶」為單位共用，不是每家公司各算一份。
    既有配額層只有「公司」與「全域（每家公司各自算）」兩層，這支補上中間一層。

  【做了什麼】
    1. extdata.api_client 加 客戶群組 varchar(30) NULL，回填＝代號去掉尾端數字後轉小寫
       （nogi01→nogi、CY→cy、LIGHT→light）。只回填 NULL 的列，可重跑、不覆蓋人工改過的值。
       之後新增公司請自行填 客戶群組；留 NULL 的公司不受任何群組規則管。
    2. extdata.api_quota 加 客戶群組 varchar(30) NULL；同一列不可同時指定 client_id 與 客戶群組。
    3. 新增 extdata.ufn_quota_select：配額規則「選取＋算已用」的唯一一份實作。
       usp_quota_check 改為呼叫它；會議權杖的額度查詢也用它。
    4. extdata.ufn_quota_status 同步認得群組規則（週報、vw_api_quota_status 都經過它）。

  【規則選取（取代 extdata-central-quota-20260920.sql 檔頭那一段的具體度排序）】
    分組方式不變：(期間, 計量, provider 範圍)。同組內比具體度：
      公司（client_id 有值）> 客戶群組（客戶群組 有值）> 全域；其次 dataset 有值 > NULL；
      再同分取 quota_id 大者。
    已用量：公司規則與全域規則＝該公司自己的計數器（與原本相同）；
            群組規則＝該群組所有公司（含停用中的公司）計數器合計。
    計數器（api_usage_counter）仍然只記公司層，usp_quota_consume 不必改，也沒有改。

  【既有行為不變】
    既有規則的 客戶群組 都是 NULL：候選條件多出的那一項恆真；
    具體度由「client 1/0」改成「client 2／群組 1／全域 0」，對只有 client／全域的規則排序結果相同；
    已用量對非群組規則仍是同一列計數器。回歸測試：sql/central/tests/02-assert-meeting-quota.sql
    以舊版程序的副本逐案比對。

  【已知未處理】
    usp_usage_weekly_report 的第④段（上週配額使用率）直接讀公司計數器，群組規則在那一段
    顯示的是各公司自己的量而不是群組合計；第③段（經 ufn_quota_status）是對的。

  【前置】extdata-central-schema-20260831.sql、license-central-* 系列、
          extdata-central-quota-20260920.sql（ERPV2 repo sql/ 根目錄）都已跑過。
  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫。
           sqlcmd 一定要帶 -f 65001（含中文欄名，否則靜默漏建物件還回 exit 0）。
  【安全性】冪等；只 ALTER TABLE ADD、CREATE OR ALTER，不刪任何資料列。
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

PRINT N'=== 客戶群組＋群組配額：' + DB_NAME() + N' ===';
GO

IF OBJECT_ID('extdata.api_quota') IS NULL OR OBJECT_ID('extdata.api_usage_counter') IS NULL
    THROW 50100, N'找不到 extdata.api_quota／api_usage_counter，請先跑 extdata-central-quota-20260920.sql。', 1;
GO

/*───────────────────────── 1. api_client.客戶群組 ─────────────────────────*/
IF COL_LENGTH('extdata.api_client', N'客戶群組') IS NULL
BEGIN
    ALTER TABLE extdata.api_client ADD 客戶群組 varchar(30) NULL;
    PRINT N'  [新增] api_client.客戶群組';
END
ELSE PRINT N'  [跳過] api_client.客戶群組 已存在';
GO

-- PATINDEX 對反轉字串找第一個非數字的位置：1＝尾端沒有數字；0＝全是數字（保留原代號）。
UPDATE extdata.api_client
   SET 客戶群組 = LOWER(CASE
                          WHEN PATINDEX('%[^0-9]%', REVERSE(代號)) <= 1 THEN 代號
                          ELSE LEFT(代號, LEN(代號) - (PATINDEX('%[^0-9]%', REVERSE(代號)) - 1))
                        END)
 WHERE 客戶群組 IS NULL;
PRINT N'  [回填] api_client.客戶群組 影響 ' + CONVERT(varchar(20), @@ROWCOUNT) + N' 列（重跑時應為 0）';
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_api_client_客戶群組'
                                         AND object_id = OBJECT_ID('extdata.api_client'))
BEGIN
    CREATE INDEX IX_api_client_客戶群組 ON extdata.api_client (客戶群組) INCLUDE (client_id);
    PRINT N'  [建立] IX_api_client_客戶群組';
END
ELSE PRINT N'  [跳過] IX_api_client_客戶群組 已存在';
GO

/*───────────────────────── 2. api_quota.客戶群組 ─────────────────────────*/
IF COL_LENGTH('extdata.api_quota', N'客戶群組') IS NULL
BEGIN
    ALTER TABLE extdata.api_quota ADD 客戶群組 varchar(30) NULL;
    PRINT N'  [新增] api_quota.客戶群組';
END
ELSE PRINT N'  [跳過] api_quota.客戶群組 已存在';
GO

-- 一條規則只能屬於一層；兩個都填時具體度會被算成公司層，群組那一欄形同虛設。
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_api_quota_層級')
BEGIN
    ALTER TABLE extdata.api_quota WITH CHECK
        ADD CONSTRAINT CK_api_quota_層級 CHECK (client_id IS NULL OR 客戶群組 IS NULL);
    PRINT N'  [新增] CK_api_quota_層級';
END
ELSE PRINT N'  [跳過] CK_api_quota_層級 已存在';
GO

/*───────────────────────── 3. ufn_quota_select（選規則＋算已用，唯一一份） ─────────────────────────*/
-- 回傳「這家公司、這個 dataset、這個 provider」在 @tw_date（台灣日）當下每個
-- (期間, 計量, provider 範圍) 分組選中的那一條規則，以及它的已用量。
-- 公司不存在於 api_client 時，群組規則不會命中，公司／全域規則照舊評估（與改版前相同）。
CREATE OR ALTER FUNCTION extdata.ufn_quota_select
(
    @client_id int,
    @dataset   varchar(30),
    @provider  varchar(20),
    @tw_date   date
)
RETURNS TABLE
AS
RETURN
(
    WITH 命中 AS (
        SELECT q.quota_id, q.client_id, q.客戶群組, q.dataset, q.provider, q.期間, q.計量,
               q.上限, q.警告百分比, q.超額處理,
               rn = ROW_NUMBER() OVER (
                        PARTITION BY q.期間, q.計量, ISNULL(q.provider, '')
                        ORDER BY CASE WHEN q.client_id IS NOT NULL THEN 2
                                      WHEN q.客戶群組  IS NOT NULL THEN 1
                                      ELSE 0 END DESC,
                                 CASE WHEN q.dataset   IS NOT NULL THEN 1 ELSE 0 END DESC,
                                 q.quota_id DESC)
        FROM extdata.api_quota q
        WHERE q.啟用 = 'Y'
          AND (q.client_id IS NULL OR q.client_id = @client_id)
          AND (q.客戶群組  IS NULL
               OR q.客戶群組 = (SELECT c.客戶群組 FROM extdata.api_client c WHERE c.client_id = @client_id))
          AND (q.dataset   IS NULL OR q.dataset   = @dataset)
          AND (q.provider  IS NULL OR (@provider IS NOT NULL AND q.provider = @provider))
    ),
    選中 AS (
        SELECT *, 期間起日 = CASE 期間 WHEN 'D' THEN @tw_date
                                      ELSE DATEFROMPARTS(YEAR(@tw_date), MONTH(@tw_date), 1) END
        FROM 命中 WHERE rn = 1
    )
    SELECT s.quota_id, s.client_id, s.客戶群組, s.dataset, s.provider, s.期間, s.計量,
           s.上限, s.警告百分比, s.超額處理, s.期間起日,
           已用 = CONVERT(decimal(18,6), ISNULL(CASE s.計量
                                                  WHEN 'CALL'  THEN CONVERT(decimal(18,6), u.次數)
                                                  WHEN 'ROW'   THEN CONVERT(decimal(18,6), u.筆數)
                                                  WHEN 'TOKEN' THEN CONVERT(decimal(18,6), u.tokens)
                                                  WHEN 'COST'  THEN CONVERT(decimal(18,6), u.成本金額)
                                               END, 0))
    FROM 選中 s
    OUTER APPLY (
        SELECT 次數 = SUM(x.次數), 筆數 = SUM(x.筆數), tokens = SUM(x.tokens), 成本金額 = SUM(x.成本金額)
        FROM extdata.api_usage_counter x
        WHERE x.dataset  = ISNULL(s.dataset, '')
          AND x.provider = ISNULL(s.provider, '')
          AND x.期間類型 = s.期間
          AND x.期間起日 = s.期間起日
          AND (   (s.客戶群組 IS NULL AND x.client_id = @client_id)
               OR (s.客戶群組 IS NOT NULL
                   AND x.client_id IN (SELECT g.client_id FROM extdata.api_client g WHERE g.客戶群組 = s.客戶群組)))
    ) u
);
GO
PRINT N'  [建立/更新] extdata.ufn_quota_select';
GO

/*───────────────────────── 4. usp_quota_check（改呼叫 ufn_quota_select） ─────────────────────────*/
-- 參數、OUTPUT、結果集欄位與錯誤號完全沿用原版（extdata-central-quota-20260920.sql 第 11 節），
-- 只把「選規則＋算已用」換成 ufn_quota_select。
CREATE OR ALTER PROCEDURE extdata.usp_quota_check
    @client_id int,
    @dataset   varchar(30),
    @provider  varchar(20) = NULL,
    @現在_utc  datetime2 = NULL,
    @結果         varchar(10)   = NULL OUTPUT,
    @out_quota_id int           = NULL OUTPUT,
    @out_期間     char(1)       = NULL OUTPUT,
    @out_計量     varchar(10)   = NULL OUTPUT,
    @out_上限     decimal(18,4) = NULL OUTPUT,
    @out_已用     decimal(18,6) = NULL OUTPUT,
    @out_剩餘     decimal(18,6) = NULL OUTPUT,
    @out_重置時間_utc datetime  = NULL OUTPUT,
    @out_超額處理 varchar(5)    = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    -- 傳 NULL 時如果放行，只會命中「dataset IS NULL」的規則、靜默漏掉該 dataset 的專屬上限。
    SET @dataset = NULLIF(LTRIM(RTRIM(ISNULL(@dataset, ''))), '');
    IF @dataset IS NULL
        THROW 50001, N'usp_quota_check：@dataset 不可為 NULL 或空字串（請傳這次呼叫實際使用的 dataset）。', 1;

    BEGIN TRY
        DECLARE @tw_date  date = CASE WHEN @現在_utc IS NULL THEN CONVERT(date, extdata.ufn_tw_now())
                                      ELSE extdata.ufn_tw_date(CONVERT(datetime, @現在_utc)) END;

        DECLARE @評估 TABLE (
            quota_id int, 期間 char(1), 計量 varchar(10), 上限 decimal(18,4),
            警告百分比 tinyint, 超額處理 varchar(5), 已用 decimal(18,6),
            重置時間_台灣 datetime, 重置時間_utc datetime,
            狀態 varchar(10), 嚴重度 int, 使用率 decimal(18,6));

        IF @client_id IS NOT NULL
        BEGIN
            INSERT @評估 (quota_id, 期間, 計量, 上限, 警告百分比, 超額處理, 已用,
                          重置時間_台灣, 重置時間_utc, 狀態, 嚴重度, 使用率)
            SELECT quota_id, 期間, 計量, 上限, 警告百分比, 超額處理, 已用,
                   CASE 期間 WHEN 'D' THEN CONVERT(datetime, DATEADD(day, 1, 期間起日))
                             ELSE CONVERT(datetime, DATEADD(month, 1, 期間起日)) END,
                   CASE 期間 WHEN 'D' THEN extdata.ufn_tw_date_to_utc_start(DATEADD(day, 1, 期間起日))
                             ELSE extdata.ufn_tw_date_to_utc_start(DATEADD(month, 1, 期間起日)) END,
                   -- 上限 <= 0 是髒資料：視為不生效，不擋端點也不除以零
                   狀態 = CASE
                            WHEN 上限 <= 0 THEN 'ALLOW'
                            WHEN 已用 >= 上限 THEN (CASE WHEN 超額處理 = 'BLOCK' THEN 'BLOCK' ELSE 'OVERAGE' END)
                            WHEN 已用 >= 上限 * 警告百分比 / 100.0 THEN 'WARN'
                            ELSE 'ALLOW'
                          END,
                   嚴重度 = CASE
                            WHEN 上限 <= 0 THEN 1
                            WHEN 已用 >= 上限 THEN (CASE WHEN 超額處理 = 'BLOCK' THEN 4 ELSE 3 END)
                            WHEN 已用 >= 上限 * 警告百分比 / 100.0 THEN 2
                            ELSE 1
                          END,
                   使用率 = CONVERT(decimal(18,6), ISNULL(已用 / NULLIF(上限, 0), 0))
            FROM extdata.ufn_quota_select(@client_id, @dataset, @provider, @tw_date);
        END

        DECLARE @規則數 int = (SELECT COUNT(*) FROM @評估);

        IF @規則數 = 0
        BEGIN
            SELECT @結果 = 'ALLOW', @out_quota_id = NULL, @out_期間 = NULL, @out_計量 = NULL,
                   @out_上限 = NULL, @out_已用 = NULL, @out_剩餘 = NULL,
                   @out_重置時間_utc = NULL, @out_超額處理 = NULL;

            SELECT 結果 = @結果, quota_id = NULL, 期間 = CONVERT(char(1), NULL),
                   計量 = CONVERT(varchar(10), NULL), 上限 = CONVERT(decimal(18,4), NULL),
                   已用 = CONVERT(decimal(18,6), NULL), 剩餘 = CONVERT(decimal(18,6), NULL),
                   使用率百分比 = CONVERT(decimal(18,2), NULL),
                   重置時間_台灣 = CONVERT(datetime, NULL), 重置時間_utc = CONVERT(datetime, NULL),
                   超額處理 = CONVERT(varchar(5), NULL), 評估規則數 = 0;
        END
        ELSE
        BEGIN
            SELECT TOP 1
                   @結果 = 狀態, @out_quota_id = quota_id, @out_期間 = 期間, @out_計量 = 計量,
                   @out_上限 = 上限, @out_已用 = 已用,
                   @out_剩餘 = CASE WHEN 上限 - 已用 < 0 THEN 0 ELSE 上限 - 已用 END,
                   @out_重置時間_utc = 重置時間_utc, @out_超額處理 = 超額處理
            FROM @評估
            ORDER BY 嚴重度 DESC, 使用率 DESC, quota_id DESC;

            SELECT TOP 1
                   結果 = 狀態, quota_id, 期間, 計量, 上限, 已用,
                   剩餘 = CASE WHEN 上限 - 已用 < 0 THEN 0 ELSE 上限 - 已用 END,
                   使用率百分比 = CONVERT(decimal(18,2), 使用率 * 100),
                   重置時間_台灣, 重置時間_utc, 超額處理, 評估規則數 = @規則數
            FROM @評估
            ORDER BY 嚴重度 DESC, 使用率 DESC, quota_id DESC;
        END
    END TRY
    BEGIN CATCH
        -- 只讀不寫、沒有自己開交易：原樣丟出，不 ROLLBACK（裸 ROLLBACK 會把真正的錯誤換掉）。
        THROW;
    END CATCH
END
GO
PRINT N'  [建立/更新] extdata.usp_quota_check';
GO

/*───────────────────────── 5. ufn_quota_status（認得群組規則） ─────────────────────────*/
-- 輸出欄位與原版完全相同（週報、vw_api_quota_status 依欄名讀）。
-- 具體度整數＝層級*2 + dataset有值，層級：公司 2／群組 1／全域 0，
-- 必須與 ufn_quota_select 的 ORDER BY 字典序一致，改一邊要改兩邊。
-- 「誰能取代我」的候選另外要求群組相符：群組規則只對該群組的公司是候選。
CREATE OR ALTER FUNCTION extdata.ufn_quota_status
(
    @client_id  int,
    @現在_utc   datetime2
)
RETURNS TABLE
AS
RETURN
(
    WITH 基準 AS (
        SELECT tw日 = CASE WHEN @現在_utc IS NULL THEN CONVERT(date, extdata.ufn_tw_now())
                           ELSE extdata.ufn_tw_date(CONVERT(datetime, @現在_utc)) END
    ),
    期間基準 AS (
        SELECT tw日, tw月 = DATEFROMPARTS(YEAR(tw日), MONTH(tw日), 1) FROM 基準
    ),
    規則公司 AS (
        SELECT q.quota_id, q.客戶群組, q.dataset, q.provider, q.期間, q.計量, q.上限, q.警告百分比,
               q.超額處理, c.client_id, client代號 = c.代號, client名稱 = c.名稱,
               期間起日 = CASE q.期間 WHEN 'D' THEN b.tw日 ELSE b.tw月 END,
               是否生效 = CASE WHEN EXISTS (
                            SELECT 1
                            FROM extdata.api_quota q2
                            WHERE q2.啟用 = 'Y'
                              AND q2.quota_id <> q.quota_id
                              AND q2.期間 = q.期間
                              AND q2.計量 = q.計量
                              AND ISNULL(q2.provider, '') = ISNULL(q.provider, '')
                              AND (q2.client_id IS NULL OR q2.client_id = c.client_id)
                              AND (q2.客戶群組  IS NULL OR q2.客戶群組 = c.客戶群組)
                              AND (q2.dataset IS NULL OR q2.dataset = q.dataset)
                              AND (
                                    (CASE WHEN q2.client_id IS NOT NULL THEN 4 WHEN q2.客戶群組 IS NOT NULL THEN 2 ELSE 0 END
                                   + CASE WHEN q2.dataset   IS NOT NULL THEN 1 ELSE 0 END)
                                  > (CASE WHEN q.client_id  IS NOT NULL THEN 4 WHEN q.客戶群組  IS NOT NULL THEN 2 ELSE 0 END
                                   + CASE WHEN q.dataset    IS NOT NULL THEN 1 ELSE 0 END)
                                 OR
                                    ((CASE WHEN q2.client_id IS NOT NULL THEN 4 WHEN q2.客戶群組 IS NOT NULL THEN 2 ELSE 0 END
                                    + CASE WHEN q2.dataset   IS NOT NULL THEN 1 ELSE 0 END)
                                   = (CASE WHEN q.client_id  IS NOT NULL THEN 4 WHEN q.客戶群組  IS NOT NULL THEN 2 ELSE 0 END
                                    + CASE WHEN q.dataset    IS NOT NULL THEN 1 ELSE 0 END)
                                     AND q2.quota_id > q.quota_id)
                                  )
                          ) THEN 'N' ELSE 'Y' END
        FROM extdata.api_quota q
        CROSS JOIN 期間基準 b
        JOIN extdata.api_client c
          ON (q.client_id IS NULL OR c.client_id = q.client_id)
         AND (q.客戶群組  IS NULL OR c.客戶群組 = q.客戶群組)
         AND c.是否啟用 = 1
        WHERE q.啟用 = 'Y'
          AND (@client_id IS NULL OR c.client_id = @client_id)
    ),
    已用量 AS (
        SELECT r.quota_id, r.dataset, r.provider, r.期間, r.計量, r.上限, r.警告百分比, r.超額處理,
               r.client_id, r.client代號, r.client名稱, r.期間起日, r.是否生效,
               已用 = CONVERT(decimal(18,6), ISNULL(CASE r.計量
                                                      WHEN 'CALL'  THEN CONVERT(decimal(18,6), u.次數)
                                                      WHEN 'ROW'   THEN CONVERT(decimal(18,6), u.筆數)
                                                      WHEN 'TOKEN' THEN CONVERT(decimal(18,6), u.tokens)
                                                      WHEN 'COST'  THEN CONVERT(decimal(18,6), u.成本金額)
                                                   END, 0))
        FROM 規則公司 r
        OUTER APPLY (
            SELECT 次數 = SUM(x.次數), 筆數 = SUM(x.筆數), tokens = SUM(x.tokens), 成本金額 = SUM(x.成本金額)
            FROM extdata.api_usage_counter x
            WHERE x.dataset  = ISNULL(r.dataset, '')
              AND x.provider = ISNULL(r.provider, '')
              AND x.期間類型 = r.期間
              AND x.期間起日 = r.期間起日
              AND (   (r.客戶群組 IS NULL AND x.client_id = r.client_id)
                   OR (r.客戶群組 IS NOT NULL
                       AND x.client_id IN (SELECT g.client_id FROM extdata.api_client g WHERE g.客戶群組 = r.客戶群組)))
        ) u
    )
    SELECT quota_id, client_id, client代號, client名稱, dataset, provider, 期間, 計量,
           上限, 警告百分比, 超額處理, 是否生效, 已用,
           剩餘 = CASE WHEN 上限 - 已用 < 0 THEN 0 ELSE CONVERT(decimal(18,6), 上限 - 已用) END,
           使用率百分比 = CONVERT(decimal(18,2), 已用 * 100.0 / NULLIF(上限, 0)),
           狀態 = CASE
                    WHEN 上限 <= 0 THEN 'ALLOW'
                    WHEN 已用 >= 上限 THEN (CASE WHEN 超額處理 = 'BLOCK' THEN 'BLOCK' ELSE 'OVERAGE' END)
                    WHEN 已用 >= 上限 * 警告百分比 / 100.0 THEN 'WARN'
                    ELSE 'ALLOW'
                  END,
           期間起日,
           重置時間_台灣 = CASE 期間 WHEN 'D' THEN CONVERT(datetime, DATEADD(day, 1, 期間起日))
                                     ELSE CONVERT(datetime, DATEADD(month, 1, 期間起日)) END,
           重置時間_utc  = CASE 期間 WHEN 'D' THEN extdata.ufn_tw_date_to_utc_start(DATEADD(day, 1, 期間起日))
                                     ELSE extdata.ufn_tw_date_to_utc_start(DATEADD(month, 1, 期間起日)) END
    FROM 已用量
);
GO
PRINT N'  [建立/更新] extdata.ufn_quota_status';
GO

-- 檢視依函式欄位編譯，函式改版後重新整理一次（欄位沒變，只是保險）。
IF OBJECT_ID('extdata.vw_api_quota_status') IS NOT NULL
    EXEC sys.sp_refreshview N'extdata.vw_api_quota_status';
GO

/*───────────────────────── 6. 授權（YYAPI 身分存在才授） ─────────────────────────*/
-- usp_quota_check 已授過；ufn_quota_select 只在程序內部被呼叫，依擁有權鏈不必另外授權。

/*───────────────────────── 7. 驗收（實查） ─────────────────────────*/
SELECT 檢查 = N'api_client.客戶群組',  結果 = CASE WHEN COL_LENGTH('extdata.api_client', N'客戶群組') IS NOT NULL THEN N'OK' ELSE N'★缺' END
UNION ALL SELECT N'api_quota.客戶群組',  CASE WHEN COL_LENGTH('extdata.api_quota', N'客戶群組') IS NOT NULL THEN N'OK' ELSE N'★缺' END
UNION ALL SELECT N'CK_api_quota_層級',   CASE WHEN EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_api_quota_層級') THEN N'OK' ELSE N'★缺' END
UNION ALL SELECT N'ufn_quota_select',    CASE WHEN OBJECT_ID('extdata.ufn_quota_select', 'IF') IS NOT NULL THEN N'OK' ELSE N'★缺' END
UNION ALL SELECT N'usp_quota_check 已改用 ufn_quota_select',
                 CASE WHEN OBJECT_DEFINITION(OBJECT_ID('extdata.usp_quota_check')) LIKE N'%ufn_quota_select%' THEN N'OK' ELSE N'★未更新' END
UNION ALL SELECT N'ufn_quota_status 認得群組',
                 CASE WHEN OBJECT_DEFINITION(OBJECT_ID('extdata.ufn_quota_status')) LIKE N'%客戶群組%' THEN N'OK' ELSE N'★未更新' END
UNION ALL SELECT N'api_client 客戶群組未回填列數＝0',
                 CASE WHEN (SELECT COUNT(*) FROM extdata.api_client WHERE 客戶群組 IS NULL) = 0 THEN N'OK'
                      ELSE N'★' + CONVERT(nvarchar(10), (SELECT COUNT(*) FROM extdata.api_client WHERE 客戶群組 IS NULL)) END;
GO
