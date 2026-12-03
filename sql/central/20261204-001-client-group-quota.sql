/*============================================================================
  中央庫：客戶群組＋配額規則加「客戶群組」層

  【為什麼】
    同一個客戶底下有多家公司（禾久 nogi01～nogi05 各是一筆 api_client），
    會議紀錄這類服務的額度要以「客戶」為單位共用，不是每家公司各算一份。
    既有配額層只有「公司」與「全域（每家公司各自算）」兩層，這支補上中間一層。

  【做了什麼】
    1. extdata.api_client 加 客戶群組 varchar(30) NULL。只在「這次才加上這個欄位」時回填一次：
       已知對應 nogi01～nogi05→nogi、CY（朝陽）→cy；其他既有公司以自己的代號小寫為群組。
       不用「去尾端數字」之類的規則推算：代號主幹相同的公司（ab1、ab2）可能是不相干的客戶，
       併成一群會共用會議額度與 IP 白名單。
       欄位已存在時不再回填，重跑不會替新公司指派群組；之後新增公司請人工填 客戶群組，
       留 NULL 的公司不受任何群組規則管，也拿不到會議權杖。
    2. extdata.api_quota 加 客戶群組 varchar(30) NULL；同一列不可同時指定 client_id 與 客戶群組。
    3. 新增 extdata.ufn_quota_select：配額規則「選取＋算已用」的唯一一份實作。
       usp_quota_check 改為呼叫它；會議權杖的額度查詢也用它（只認 dataset 完全相符的規則，見下）。
    4. extdata.ufn_quota_status 同步認得群組規則（週報、vw_api_quota_status 都經過它）。
    5. 新增 extdata.ufn_quota_lastweek，usp_usage_weekly_report 第④段改讀它，群組規則顯示群組合計。

  【規則選取（取代 extdata-central-quota-20260920.sql 檔頭那一段的具體度排序）】
    分組方式不變：(期間, 計量, provider 範圍)。同組內比具體度：
      公司（client_id 有值）> 客戶群組（客戶群組 有值）> 全域；其次 dataset 有值 > NULL；
      再同分取 quota_id 大者。
    已用量：公司規則與全域規則＝該公司自己的計數器（與原本相同）；
            群組規則＝該群組所有公司（含停用中的公司）計數器合計。
    計數器（api_usage_counter）仍然只記公司層，usp_quota_consume 不必改，也沒有改。

  【dataset 隔離：meeting】
    會議用量不得影響其他 dataset 的配額，反之亦然（ADR 0222 附錄 A2）。分三處做：
      · 會議用量不寫計數器的 dataset '' 彙總列（20261204-002 的 usp_meeting_usage_record 自己累加，
        不經 usp_quota_consume），所以 dataset 為 NULL 的規則看不到會議的秒數、次數、tokens。
      · 會議權杖的額度只認 dataset = 'meeting' 的規則（ufn_quota_select 的 @只認此dataset = 1）：
        dataset 為 NULL 的規則不會蓋過會議額度，別的 dataset 的筆數也不會被當成會議秒數。
      · ufn_quota_status：dataset 為 NULL 的規則不算「取代」dataset meeting 的規則。
    usp_quota_check 行為不變（112 情境回歸逐案相同）；會議端點不呼叫它。

  【既有行為不變】
    既有規則的 客戶群組 都是 NULL：候選條件多出的那一項恆真；
    具體度由「client 1/0」改成「client 2／群組 1／全域 0」，對只有 client／全域的規則排序結果相同；
    已用量對非群組規則仍是同一列計數器。回歸測試：sql/central/tests/02-assert-meeting-quota.sql
    以舊版程序的副本逐案比對（ufn_quota_status 只有 dataset meeting 的列因上述隔離而不同）。
    usp_usage_weekly_report 整支以本檔版本覆蓋：只有第④段改讀 ufn_quota_lastweek，其餘照原文。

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
-- 加欄位與回填在同一個交易：中途失敗整段退回，重跑時欄位仍不存在、會再回填一次。
-- 欄位已存在就不回填，重跑才不會替之後新增的公司自動指派群組。
-- 回填用動態 SQL：同一批次內新加的欄位，靜態 UPDATE 編譯時會找不到。
IF COL_LENGTH('extdata.api_client', N'客戶群組') IS NULL
BEGIN
    SET XACT_ABORT ON;
    BEGIN TRAN;
    ALTER TABLE extdata.api_client ADD 客戶群組 varchar(30) NULL;
    DECLARE @回填 int;
    EXEC sys.sp_executesql N'
        UPDATE extdata.api_client
           SET 客戶群組 = CASE
                            WHEN LOWER(代號) IN (''nogi01'', ''nogi02'', ''nogi03'', ''nogi04'', ''nogi05'') THEN ''nogi''
                            WHEN LOWER(代號) = ''cy'' THEN ''cy''
                            ELSE LOWER(代號)
                          END
         WHERE 客戶群組 IS NULL;
        SET @n = @@ROWCOUNT;', N'@n int OUTPUT', @n = @回填 OUTPUT;
    COMMIT TRAN;
    PRINT N'  [新增] api_client.客戶群組，回填 ' + CONVERT(nvarchar(20), @回填) + N' 列（下方驗收段列出結果，請人工核對）';
END
ELSE PRINT N'  [跳過] api_client.客戶群組 已存在（不回填；新公司請人工指定群組）';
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
-- @只認此dataset = 1：只考慮 dataset = @dataset 的規則，dataset 為 NULL 的「不分 dataset」規則不參選。
--   會議額度用這個模式：NULL 規則的已用量讀的是 dataset '' 彙總列（會議不寫進去），
--   讓它參選會蓋過會議額度、還把別的 dataset 的量當成會議秒數。usp_quota_check 傳 0（原行為）。
CREATE OR ALTER FUNCTION extdata.ufn_quota_select
(
    @client_id     int,
    @dataset       varchar(30),
    @provider      varchar(20),
    @tw_date       date,
    @只認此dataset bit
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
          AND (q.dataset = @dataset OR (q.dataset IS NULL AND ISNULL(@只認此dataset, 0) = 0))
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
    -- 群組規則會加總多家公司：計數器的 次數／筆數 是 int，SUM(int) 也是 int，各公司都沒滿、合計超過就會溢位。
    OUTER APPLY (
        SELECT 次數 = SUM(CONVERT(bigint, x.次數)), 筆數 = SUM(CONVERT(bigint, x.筆數)), tokens = SUM(x.tokens), 成本金額 = SUM(x.成本金額)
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
            FROM extdata.ufn_quota_select(@client_id, @dataset, @provider, @tw_date, 0);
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
-- 原版條件「q2.dataset IS NULL OR q2.dataset = q.dataset」在 q.dataset 為 NULL 時只容許 q2 為 NULL，
-- 改寫後仍相同；唯一差別是 q.dataset = 'meeting' 時 NULL 規則不再算候選。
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
                              -- dataset NULL 的規則不取代 meeting 規則：會議額度只認 dataset meeting（見檔頭隔離段）
                              AND (q2.dataset = q.dataset
                                   OR (q2.dataset IS NULL AND ISNULL(q.dataset, '') <> 'meeting'))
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
            SELECT 次數 = SUM(CONVERT(bigint, x.次數)), 筆數 = SUM(CONVERT(bigint, x.筆數)), tokens = SUM(x.tokens), 成本金額 = SUM(x.成本金額)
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

/*───────────────────────── 5-1. ufn_quota_lastweek（週報第④段） ─────────────────────────*/
-- 欄位與原版週報第④段相同。規則清單與第③段同源（ufn_quota_status，只取實際生效的規則）。
-- D 規則：上週七天中「單日最高」的已用與使用率（counter 有逐日列）。
-- M 規則：counter 只存目前累計、沒有歷史快照，無法重建「上週日當下的月累計」，
--         回的是上週所屬月份的目前累計，基準日說明欄已標明。
-- 群組規則：已用＝群組內所有公司（含停用中的公司）的合計，與 ufn_quota_select 的口徑相同；
--           每家啟用中的公司各一列、數字相同。單日最高是「群組合計」的單日最高，不是各公司各自的最高。
CREATE OR ALTER FUNCTION extdata.ufn_quota_lastweek
(
    @週起日   date,
    @現在_utc datetime2
)
RETURNS TABLE
AS
RETURN
(
    WITH 期 AS (
        SELECT 上週起日 = DATEADD(day, -7, @週起日),
               上週迄日 = DATEADD(day, -1, @週起日),
               上週月   = DATEFROMPARTS(YEAR(DATEADD(day, -7, @週起日)), MONTH(DATEADD(day, -7, @週起日)), 1)
    ),
    規則公司 AS (
        SELECT s.quota_id, s.dataset, s.provider, s.期間, s.計量, s.上限,
               s.client_id, s.client代號, s.client名稱, q.客戶群組
        FROM extdata.ufn_quota_status(NULL, @現在_utc) s
        JOIN extdata.api_quota q ON q.quota_id = s.quota_id
        WHERE s.是否生效 = 'Y'
    ),
    彙總 AS (
        SELECT g.quota_id, g.client_id, g.client代號, g.client名稱, g.dataset, g.provider, g.期間, g.計量, g.上限,
               基準日 = u.期間起日,
               已用 = CONVERT(decimal(18,6), SUM(CASE g.計量
                                                   WHEN 'CALL'  THEN CONVERT(decimal(18,6), u.次數)
                                                   WHEN 'ROW'   THEN CONVERT(decimal(18,6), u.筆數)
                                                   WHEN 'TOKEN' THEN CONVERT(decimal(18,6), u.tokens)
                                                   WHEN 'COST'  THEN u.成本金額
                                                END))
        FROM 規則公司 g
        CROSS JOIN 期 p
        JOIN extdata.api_usage_counter u
          ON u.dataset  = ISNULL(g.dataset, '')
         AND u.provider = ISNULL(g.provider, '')
         AND u.期間類型 = g.期間
         AND (   (g.期間 = 'D' AND u.期間起日 BETWEEN p.上週起日 AND p.上週迄日)
              OR (g.期間 = 'M' AND u.期間起日 = p.上週月))
         AND (   (g.客戶群組 IS NULL AND u.client_id = g.client_id)
              OR (g.客戶群組 IS NOT NULL
                  AND u.client_id IN (SELECT c.client_id FROM extdata.api_client c WHERE c.客戶群組 = g.客戶群組)))
        GROUP BY g.quota_id, g.client_id, g.client代號, g.client名稱, g.dataset, g.provider, g.期間, g.計量, g.上限,
                 u.期間起日
    ),
    排名 AS (
        SELECT *, rn = ROW_NUMBER() OVER (PARTITION BY quota_id, client_id ORDER BY 已用 DESC, 基準日)
        FROM 彙總
    )
    SELECT 期間 = CONVERT(varchar(1), r.期間), r.quota_id, r.client代號, r.client名稱, r.dataset, r.provider,
           r.計量, r.上限, r.已用,
           使用率百分比 = CONVERT(decimal(18,2), r.已用 * 100.0 / NULLIF(r.上限, 0)),
           r.基準日,
           基準日說明 = CASE r.期間
                          WHEN 'D' THEN N'上週（' + CONVERT(varchar(10), p.上週起日, 23) + N'~'
                                        + CONVERT(varchar(10), p.上週迄日, 23) + N'）單日最高'
                          ELSE N'該月目前累計（counter 無歷史快照，非上週日當下值）'
                        END
    FROM 排名 r
    CROSS JOIN 期 p
    WHERE r.rn = 1
);
GO
PRINT N'  [建立/更新] extdata.ufn_quota_lastweek';
GO

/*───────────────────────── 5-2. usp_usage_weekly_report（第④段改讀 ufn_quota_lastweek） ─────────────────────────*/
-- 參數與五個結果集的順序、欄位完全沿用原版（extdata-central-quota-20260920.sql 第 14 節），
-- ①②③⑤ 照原文；第④段原本直接讀公司計數器，群組規則只顯示各公司自己的量。
CREATE OR ALTER PROCEDURE extdata.usp_usage_weekly_report
    @週起日   date,              -- 台灣時間的週一
    @現在_utc datetime2 = NULL   -- 只影響第③段「目前配額狀態」的期間判定
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @本週起 datetime = extdata.ufn_tw_date_to_utc_start(@週起日);
    DECLARE @本週迄 datetime = extdata.ufn_tw_date_to_utc_start(DATEADD(day, 7, @週起日));
    DECLARE @上週起 datetime = extdata.ufn_tw_date_to_utc_start(DATEADD(day, -7, @週起日));
    DECLARE @上週迄 datetime = @本週起;
    DECLARE @上週起日 date = DATEADD(day, -7, @週起日);
    DECLARE @上週迄日 date = DATEADD(day, -1, @週起日);

    ------------------------------------------------------------------ ① 本週：公司×資料集×服務來源
    -- 成本／售價 的 SUM 對 NULL 靜默略過，所以另外回「未定價筆數」，讓報表分得出
    -- 「未定價（NULL）」與「真的 0 元」（審查 L3）。
    SELECT c.代號 AS client代號, c.名稱 AS client名稱, u.dataset, u.provider,
           次數     = COUNT(*),
           筆數     = SUM(ISNULL(u.回傳筆數, 0)),
           tokens   = SUM(CONVERT(bigint, ISNULL(u.input_tokens, 0)) + ISNULL(u.output_tokens, 0)),
           成功數   = SUM(CASE WHEN u.狀態碼 < 400 THEN 1 ELSE 0 END),
           失敗數   = SUM(CASE WHEN u.狀態碼 >= 400 THEN 1 ELSE 0 END),
           次數429  = SUM(CASE WHEN u.狀態碼 = 429 THEN 1 ELSE 0 END),
           成本     = SUM(u.成本金額),
           售價     = SUM(u.售價金額),
           成本未定價筆數 = SUM(CASE WHEN u.成本金額 IS NULL THEN 1 ELSE 0 END),
           售價未定價筆數 = SUM(CASE WHEN u.售價金額 IS NULL THEN 1 ELSE 0 END),
           超額次數 = SUM(CASE WHEN u.是否超額 = 'Y' THEN 1 ELSE 0 END),
           超額售價 = SUM(CASE WHEN u.是否超額 = 'Y' THEN ISNULL(u.售價金額, 0) ELSE 0 END)
    FROM extdata.api_usage u
    LEFT JOIN extdata.api_client c ON c.client_id = u.client_id
    WHERE u.時間 >= @本週起 AND u.時間 < @本週迄
    GROUP BY c.代號, c.名稱, u.dataset, u.provider
    ORDER BY c.代號, u.dataset, u.provider;

    ------------------------------------------------------------------ ② 上週（同形狀，供比較）
    SELECT c.代號 AS client代號, c.名稱 AS client名稱, u.dataset, u.provider,
           次數     = COUNT(*),
           筆數     = SUM(ISNULL(u.回傳筆數, 0)),
           tokens   = SUM(CONVERT(bigint, ISNULL(u.input_tokens, 0)) + ISNULL(u.output_tokens, 0)),
           成功數   = SUM(CASE WHEN u.狀態碼 < 400 THEN 1 ELSE 0 END),
           失敗數   = SUM(CASE WHEN u.狀態碼 >= 400 THEN 1 ELSE 0 END),
           次數429  = SUM(CASE WHEN u.狀態碼 = 429 THEN 1 ELSE 0 END),
           成本     = SUM(u.成本金額),
           售價     = SUM(u.售價金額),
           成本未定價筆數 = SUM(CASE WHEN u.成本金額 IS NULL THEN 1 ELSE 0 END),
           售價未定價筆數 = SUM(CASE WHEN u.售價金額 IS NULL THEN 1 ELSE 0 END),
           超額次數 = SUM(CASE WHEN u.是否超額 = 'Y' THEN 1 ELSE 0 END),
           超額售價 = SUM(CASE WHEN u.是否超額 = 'Y' THEN ISNULL(u.售價金額, 0) ELSE 0 END)
    FROM extdata.api_usage u
    LEFT JOIN extdata.api_client c ON c.client_id = u.client_id
    WHERE u.時間 >= @上週起 AND u.時間 < @上週迄
    GROUP BY c.代號, c.名稱, u.dataset, u.provider
    ORDER BY c.代號, u.dataset, u.provider;

    ------------------------------------------------------------------ ③ 目前配額狀態（實際生效的規則 × 全部啟用公司）
    -- 只取 是否生效='Y'：被更具體規則取代的列不進報表，否則同一家公司同一個 dataset 會出現
    -- 兩個差很多倍的使用率百分比，「使用率 Top」就沒有意義了（第二輪審查 中1）。
    SELECT client代號, client名稱, quota_id, dataset, provider, 期間, 計量,
           上限, 已用, 剩餘, 使用率百分比, 警告百分比, 狀態, 超額處理,
           期間起日, 重置時間_台灣, 重置時間_utc
    FROM extdata.ufn_quota_status(NULL, @現在_utc)
    WHERE 是否生效 = 'Y'
    ORDER BY 使用率百分比 DESC, client代號, 期間, 計量;

    ------------------------------------------------------------------ ④ 上週的配額使用率
    -- 口徑見 extdata.ufn_quota_lastweek（D 規則＝上週單日最高；M 規則＝該月目前累計；群組規則＝群組合計）。
    SELECT 期間, quota_id, client代號, client名稱, dataset, provider, 計量, 上限,
           已用, 使用率百分比, 基準日, 基準日說明
    FROM extdata.ufn_quota_lastweek(@週起日, @現在_utc)
    ORDER BY 使用率百分比 DESC, client代號;

    ------------------------------------------------------------------ ⑤ client_id 為 NULL 的 401 次數（本週）
    SELECT 次數401 = COUNT(*)
    FROM extdata.api_usage
    WHERE client_id IS NULL AND 狀態碼 = 401
      AND 時間 >= @本週起 AND 時間 < @本週迄;
END
GO
PRINT N'  [建立/更新] extdata.usp_usage_weekly_report';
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
UNION ALL SELECT N'ufn_quota_lastweek',  CASE WHEN OBJECT_ID('extdata.ufn_quota_lastweek', 'IF') IS NOT NULL THEN N'OK' ELSE N'★缺' END
UNION ALL SELECT N'usp_usage_weekly_report 第④段改讀 ufn_quota_lastweek',
                 CASE WHEN OBJECT_DEFINITION(OBJECT_ID('extdata.usp_usage_weekly_report')) LIKE N'%ufn_quota_lastweek%' THEN N'OK' ELSE N'★未更新' END;
GO

-- 群組回填結果供人工核對（客戶群組 NULL＝不受群組規則管、拿不到會議權杖，新公司要人工指定）。
SELECT 代號, 名稱, 客戶群組 = ISNULL(客戶群組, N'(NULL)'), 是否啟用
FROM extdata.api_client
ORDER BY ISNULL(客戶群組, N'~'), 代號;
GO
