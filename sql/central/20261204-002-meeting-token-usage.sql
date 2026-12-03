/*============================================================================
  中央庫：會議紀錄（meeting.yanyue.app）企業模式的 IP 白名單、權杖紀錄、用量紀錄

  【為什麼】
    ERP 以帳套授權金鑰向 YYAPI 換短效簽章權杖（POST /v1/meeting/token），
    Cloudflare Worker 驗權杖後用量回報 YYAPI（POST /v1/meeting/usage）。
    額度以客戶群組為單位、IP 以客戶群組為單位限制；規格見 ERPV2 repo
    docs/decisions/0222-meeting-notes-embed-erp.md 決策三與附錄 A1、A2。

  【計量對應（沿用既有配額層，不新增計量種類）】
    dataset = 'meeting'、provider = 'GEMINI'。
    會議秒數記在計數器的「筆數」欄，所以會議額度規則寫成 dataset = 'meeting'、計量 = 'ROW'、
    期間 = 'M'、上限 = 每月秒數。每次用量回報另計 次數 1、tokens = inputTokens + outputTokens。
    Worker 回報的 costUsd 存在 meeting_usage；計數器金額照 api_price 定價（Gemini 單價表未建時是 0），
    所以會議不要用 COST 規則限額。

  【dataset 隔離（ADR 0222 附錄 A2：會議用量只計入 dataset meeting，不得影響其他 dataset，反之亦然）】
    · 用量只累加計數器 dataset = 'meeting' 的列（provider GEMINI／'' × 日／月，共 4 列），
      不寫 dataset '' 的彙總列，所以不經 usp_quota_consume（它固定會寫那一列）。
      dataset 為 NULL 的 ROW／CALL／TOKEN 規則因此看不到會議用量。
    · 權杖額度只認 dataset = 'meeting' 的規則（ufn_quota_select 的 @只認此dataset = 1），
      dataset 為 NULL 的規則不參選，別的 dataset 的用量也進不來。

  【用量回報防呆】
    單筆 sec 上限 600；回報時間（at 或收到時間）晚於權杖到期 7 天以上拒收（TOO_LATE）；
    累加前先確認計數器不會超過 int 上限（COUNTER_FULL，整筆不寫）。

  【權杖撤銷】
    權杖簽出後沒有撤銷機制：撤銷金鑰、停用公司、拿掉白名單 IP、調低額度，最長要等 2 小時
    （權杖有效期，MeetingTokenSigner.有效期）才全面生效。權杖內的 usedSec 是簽發當下的快照，
    擋超量靠 Worker 端依群組加月份的累計（ADR 0222 附錄 A3）。

  【物件】
    extdata.api_client_group_ip      客戶群組 IP 白名單（CIDR，IPv4／IPv6）
    extdata.meeting_token            已簽發的權杖（jti），用量回報靠它確認歸屬
    extdata.meeting_usage            用量回報明細，(jti, at, sec) 唯一＝去重鍵
    extdata.usp_meeting_token_context 發權杖前查：客戶群組、本月上限／已用、白名單
    extdata.usp_meeting_token_record  記下已簽發的權杖
    extdata.usp_meeting_usage_record  記用量（去重）＋累加 dataset meeting 的配額計數器

  【前置】20261204-001-client-group-quota.sql 已跑過。
  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫；sqlcmd 帶 -f 65001。
  【安全性】冪等；只新增物件與種子列，不刪任何資料列。
           排程作業身分 extdata-job-identity 對整個 extdata schema 有寫入權（ERPV2
           sql/extdata-central-grant-job-identity-20260901.sql）；這裡對三張新表 DENY 寫入、
           對三支會議程序 DENY EXECUTE（身分不存在就跳過）。
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

PRINT N'=== 會議紀錄企業模式物件：' + DB_NAME() + N' ===';
GO

IF OBJECT_ID('extdata.ufn_quota_select', 'IF') IS NULL
    THROW 50100, N'找不到 extdata.ufn_quota_select，請先跑 20261204-001-client-group-quota.sql。', 1;
GO

/*───────────────────────── 1. provider GEMINI ─────────────────────────*/
IF NOT EXISTS (SELECT 1 FROM extdata.api_provider WHERE 代號 = 'GEMINI')
BEGIN
    INSERT extdata.api_provider (代號, 名稱, 計費方式說明)
    VALUES ('GEMINI', N'Google Gemini', N'依 tokens 計費，經 meeting.yanyue.app（Cloudflare Worker）呼叫；用量由 Worker 回報');
    PRINT N'  [種子] api_provider GEMINI';
END
ELSE PRINT N'  [跳過] api_provider GEMINI 已存在';
GO

/*───────────────────────── 2. api_client_group_ip ─────────────────────────*/
-- CIDR 一律要寫前綴長度（單一 IP 寫 /32 或 /128），比對在 YYAPI 與 Worker 端做；
-- 這裡只擋明顯打錯的格式，不做完整解析。
IF OBJECT_ID('extdata.api_client_group_ip') IS NULL
BEGIN
    CREATE TABLE extdata.api_client_group_ip
    (
        ip_id      int           IDENTITY(1,1) NOT NULL,
        客戶群組   varchar(30)   NOT NULL,
        cidr       varchar(50)   NOT NULL,
        是否啟用   bit           NOT NULL CONSTRAINT DF_api_client_group_ip_啟用 DEFAULT (1),
        備註       nvarchar(200) NULL,
        建立時間   datetime      NOT NULL CONSTRAINT DF_api_client_group_ip_建立 DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_api_client_group_ip PRIMARY KEY CLUSTERED (ip_id),
        CONSTRAINT CK_api_client_group_ip_cidr CHECK (cidr LIKE '%_/[0-9]%' AND cidr NOT LIKE '% %')
    );
    CREATE UNIQUE INDEX UX_api_client_group_ip ON extdata.api_client_group_ip (客戶群組, cidr);
    PRINT N'  [建立] extdata.api_client_group_ip';
END
ELSE PRINT N'  [跳過] extdata.api_client_group_ip 已存在';
GO

/*───────────────────────── 3. meeting_token ─────────────────────────*/
IF OBJECT_ID('extdata.meeting_token') IS NULL
BEGIN
    CREATE TABLE extdata.meeting_token
    (
        jti           char(32)      NOT NULL,
        client_id     int           NOT NULL,
        客戶群組      varchar(30)   NOT NULL,
        uid           nvarchar(40)  NOT NULL,
        簽發時間_utc  datetime2(0)  NOT NULL,
        到期時間_utc  datetime2(0)  NOT NULL,
        limitSec      int           NOT NULL,
        usedSec       int           NOT NULL,
        來源ip        varchar(64)   NULL,
        CONSTRAINT PK_meeting_token PRIMARY KEY CLUSTERED (jti),
        CONSTRAINT FK_meeting_token_client FOREIGN KEY (client_id) REFERENCES extdata.api_client (client_id)
    );
    CREATE INDEX IX_meeting_token_群組簽發 ON extdata.meeting_token (客戶群組, 簽發時間_utc DESC);
    PRINT N'  [建立] extdata.meeting_token';
END
ELSE PRINT N'  [跳過] extdata.meeting_token 已存在';
GO

/*───────────────────────── 4. meeting_usage ─────────────────────────*/
-- at_raw 存 Worker 送來的 at 原文（ISO 8601 UTC 含毫秒，例 2026-12-04T03:15:22.123Z）：
-- 去重比的是「同一筆重送」，原文相同就是同一筆，不經解析再格式化，避免精度或時區寫法差異漏判。
-- model 可能是逗號分隔的多個模型（主備同時呼叫、兩個都計費），所以欄寬放大。
IF OBJECT_ID('extdata.meeting_usage') IS NULL
BEGIN
    CREATE TABLE extdata.meeting_usage
    (
        meeting_usage_id bigint        IDENTITY(1,1) NOT NULL,
        jti              char(32)      NOT NULL,
        at_raw           varchar(40)   NOT NULL,
        sec              int           NOT NULL,
        client_id        int           NOT NULL,
        客戶群組         varchar(30)   NOT NULL,
        input_tokens     int           NOT NULL CONSTRAINT DF_meeting_usage_in DEFAULT (0),
        output_tokens    int           NOT NULL CONSTRAINT DF_meeting_usage_out DEFAULT (0),
        model            nvarchar(200) NULL,
        cost_usd         decimal(18,6) NULL,
        收到時間_utc     datetime2(0)  NOT NULL CONSTRAINT DF_meeting_usage_收到 DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_meeting_usage PRIMARY KEY CLUSTERED (meeting_usage_id),
        CONSTRAINT FK_meeting_usage_token FOREIGN KEY (jti) REFERENCES extdata.meeting_token (jti),
        CONSTRAINT CK_meeting_usage_量 CHECK (sec >= 0 AND input_tokens >= 0 AND output_tokens >= 0)
    );
    CREATE UNIQUE INDEX UX_meeting_usage_去重 ON extdata.meeting_usage (jti, at_raw, sec);
    CREATE INDEX IX_meeting_usage_群組時間 ON extdata.meeting_usage (客戶群組, 收到時間_utc DESC);
    PRINT N'  [建立] extdata.meeting_usage';
END
ELSE PRINT N'  [跳過] extdata.meeting_usage 已存在';
GO

/*───────────────────────── 5. usp_meeting_token_context ─────────────────────────*/
-- 回傳恰一列：客戶群組、有額度規則、limitSec、usedSec、quota_id、ips（啟用中的 CIDR，逗號分隔，依建立順序）
-- 單一結果集是為了讓 T-SQL 測試能用 INSERT..EXEC 接。
-- 額度取 ufn_quota_select 對 dataset meeting 選中的「每月 ROW」規則（公司 > 群組 > 全域），
-- 只認 dataset = 'meeting' 的規則（第五個參數 1），dataset 為 NULL 的規則不參選。
-- 多條（不同 provider 範圍）時取剩餘最少的那條。沒有規則＝未開通，絕不當成無上限。
CREATE OR ALTER PROCEDURE extdata.usp_meeting_token_context
    @client_id int,
    @現在_utc  datetime2 = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @tw_date date = CASE WHEN @現在_utc IS NULL THEN CONVERT(date, extdata.ufn_tw_now())
                                 ELSE extdata.ufn_tw_date(CONVERT(datetime, @現在_utc)) END;
    DECLARE @群組 varchar(30) = (SELECT 客戶群組 FROM extdata.api_client WHERE client_id = @client_id);

    DECLARE @quota_id int, @上限 decimal(18,4), @已用 decimal(18,6);
    IF @群組 IS NOT NULL
        SELECT TOP 1 @quota_id = quota_id, @上限 = 上限, @已用 = 已用
        FROM extdata.ufn_quota_select(@client_id, 'meeting', 'GEMINI', @tw_date, 1)
        WHERE 期間 = 'M' AND 計量 = 'ROW' AND 上限 > 0
        ORDER BY 上限 - 已用 ASC, quota_id DESC;

    SELECT 客戶群組   = @群組,
           有額度規則 = CONVERT(bit, CASE WHEN @quota_id IS NULL THEN 0 ELSE 1 END),
           limitSec   = CASE WHEN @上限 IS NULL THEN 0
                             WHEN @上限 >= 2147483647 THEN 2147483647
                             ELSE CONVERT(int, FLOOR(@上限)) END,
           usedSec    = CASE WHEN @已用 IS NULL THEN 0
                             WHEN @已用 >= 2147483647 THEN 2147483647
                             ELSE CONVERT(int, CEILING(@已用)) END,
           quota_id   = @quota_id,
           ips        = (SELECT STRING_AGG(CONVERT(varchar(max), cidr), ',') WITHIN GROUP (ORDER BY ip_id)
                         FROM extdata.api_client_group_ip
                         WHERE 客戶群組 = @群組 AND 是否啟用 = 1);
END
GO
PRINT N'  [建立/更新] extdata.usp_meeting_token_context';
GO

/*───────────────────────── 6. usp_meeting_token_record ─────────────────────────*/
CREATE OR ALTER PROCEDURE extdata.usp_meeting_token_record
    @jti          char(32),
    @client_id    int,
    @客戶群組     varchar(30),
    @uid          nvarchar(40),
    @簽發時間_utc datetime2(0),
    @到期時間_utc datetime2(0),
    @limitSec     int,
    @usedSec      int,
    @來源ip       varchar(64) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    INSERT extdata.meeting_token (jti, client_id, 客戶群組, uid, 簽發時間_utc, 到期時間_utc, limitSec, usedSec, 來源ip)
    VALUES (@jti, @client_id, @客戶群組, @uid, @簽發時間_utc, @到期時間_utc, @limitSec, @usedSec, @來源ip);
END
GO
PRINT N'  [建立/更新] extdata.usp_meeting_token_record';
GO

/*───────────────────────── 7. usp_meeting_usage_record ─────────────────────────*/
-- @out_結果：OK／DUPLICATE（同 jti+at+sec 已記過，不重複計）／UNKNOWN_JTI（不是本端簽發的權杖）／
--            MISMATCH（grp 或 cid 與簽發時不符）／TOO_LATE（at 或收到時間晚於權杖到期 7 天以上；已記過的先回 DUPLICATE）／
--            COUNTER_FULL（再加會超過計數器 int 上限，整筆不寫）。
-- sec 超過 600 或為負 → THROW 50201（YYAPI 解析 body 時已先擋成 400，這裡是第二道）。
-- 歸屬一律以簽發紀錄為準，不採信回報內容的 grp／cid——回報只用來交叉核對。
-- 明細與計數器在同一個交易：明細寫進去了計數器就一定有累加，不會只記一半。
-- 計入哪個月以 @at_utc（用量發生時間）的台灣日期為準，與 Worker 端按月累計的口徑一致；
-- @at_utc 早於權杖簽發 10 分鐘以上、或晚於現在 10 分鐘以上（時鐘錯或亂填）時改用收到時間。
CREATE OR ALTER PROCEDURE extdata.usp_meeting_usage_record
    @jti           char(32),
    @at_raw        varchar(40),
    @at_utc        datetime2 = NULL,
    @sec           int,
    @grp           varchar(30),
    @cid           varchar(30),
    @input_tokens  int = 0,
    @output_tokens int = 0,
    @model         nvarchar(200) = NULL,
    @cost_usd      decimal(18,6) = NULL,
    @現在_utc      datetime2 = NULL,
    @out_結果      varchar(12) = NULL OUTPUT,
    @out_meeting_usage_id bigint = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @jti IS NULL OR @at_raw IS NULL OR @sec IS NULL OR @sec < 0 OR @sec > 600
       OR ISNULL(@input_tokens, 0) < 0 OR ISNULL(@output_tokens, 0) < 0
        THROW 50201, N'usp_meeting_usage_record：jti／at／sec 必填，sec 介於 0～600，數量不可為負。', 1;

    DECLARE @client_id int, @群組 varchar(30), @代號 varchar(30), @簽發 datetime2(0), @到期 datetime2(0);
    SELECT @client_id = t.client_id, @群組 = t.客戶群組, @代號 = c.代號, @簽發 = t.簽發時間_utc, @到期 = t.到期時間_utc
    FROM extdata.meeting_token t
    JOIN extdata.api_client c ON c.client_id = t.client_id
    WHERE t.jti = @jti;

    IF @client_id IS NULL
    BEGIN
        SELECT @out_結果 = 'UNKNOWN_JTI', @out_meeting_usage_id = NULL;
        RETURN;
    END

    -- 代號大小寫不一（CY／cy）不算不符；明確轉大寫比，不依賴資料庫定序是否區分大小寫。
    IF UPPER(ISNULL(@grp, '')) <> UPPER(@群組) OR UPPER(ISNULL(@cid, '')) <> UPPER(@代號)
    BEGIN
        SELECT @out_結果 = 'MISMATCH', @out_meeting_usage_id = NULL;
        RETURN;
    END

    DECLARE @收到 datetime2 = ISNULL(@現在_utc, SYSUTCDATETIME());

    -- 先去重再判太晚：已記過的用量過了 7 天重送，要回 DUPLICATE（Worker 結案），不能回 TOO_LATE（會被當死信）。
    -- 這裡是不鎖的快速判斷；交易內還有一次帶鎖的同款檢查，擋同時送進來的兩筆。
    DECLARE @先既有 bigint = (SELECT meeting_usage_id FROM extdata.meeting_usage
                              WHERE jti = @jti AND at_raw = @at_raw AND sec = @sec);
    IF @先既有 IS NOT NULL
    BEGIN
        SELECT @out_結果 = 'DUPLICATE', @out_meeting_usage_id = @先既有;
        RETURN;
    END

    -- 權杖到期後 Worker 仍可能補送（佇列重試），留 7 天；更晚的多半是亂填或重播，計費資料不收。
    IF @收到 > DATEADD(day, 7, @到期) OR @at_utc > DATEADD(day, 7, @到期)
    BEGIN
        SELECT @out_結果 = 'TOO_LATE', @out_meeting_usage_id = NULL;
        RETURN;
    END

    DECLARE @計入時間 datetime2 = CASE WHEN @at_utc >= DATEADD(minute, -10, @簽發)
                                        AND @at_utc <= DATEADD(minute, 10, @收到) THEN @at_utc
                                       ELSE @收到 END;
    DECLARE @服務項目 nvarchar(60) = LEFT(@model, 60);
    DECLARE @in_tok int = ISNULL(@input_tokens, 0), @out_tok int = ISNULL(@output_tokens, 0);
    DECLARE @tokens bigint = CONVERT(bigint, @in_tok) + CONVERT(bigint, @out_tok);
    DECLARE @tw_date date = extdata.ufn_tw_date(CONVERT(datetime, @計入時間));
    DECLARE @tw_month date = DATEFROMPARTS(YEAR(@tw_date), MONTH(@tw_date), 1);

    -- 定價口徑與 usp_quota_consume 相同（同一支 ufn_price_calc）；未定價時金額 NULL、計數器加 0。
    DECLARE @成本金額 decimal(18,6), @售價金額 decimal(18,6);
    SELECT @成本金額 = p.成本金額, @售價金額 = p.售價金額
    FROM extdata.ufn_price_calc('GEMINI', @服務項目, @tw_date, 1, @sec, @in_tok, @out_tok, 0) p;

    BEGIN TRY
        BEGIN TRAN;

        DECLARE @既有 bigint = (SELECT meeting_usage_id FROM extdata.meeting_usage WITH (UPDLOCK, HOLDLOCK)
                                WHERE jti = @jti AND at_raw = @at_raw AND sec = @sec);
        IF @既有 IS NOT NULL
        BEGIN
            COMMIT TRAN;
            SELECT @out_結果 = 'DUPLICATE', @out_meeting_usage_id = @既有;
            RETURN;
        END

        -- 計數器 次數／筆數 是 int：溢位會讓這家公司之後每一筆回報都失敗，所以先檢查、超過就整筆不收。
        -- 只看本筆要累加的 4 列（dataset meeting × provider GEMINI／'' × 日／月）。
        IF EXISTS (SELECT 1 FROM extdata.api_usage_counter WITH (UPDLOCK, HOLDLOCK)
                   WHERE client_id = @client_id
                     AND dataset = 'meeting'
                     AND provider IN ('GEMINI', '')
                     AND ((期間類型 = 'D' AND 期間起日 = @tw_date) OR (期間類型 = 'M' AND 期間起日 = @tw_month))
                     AND (筆數 > 2147483647 - @sec OR 次數 >= 2147483647
                          OR tokens > 9223372036854775807 - @tokens
                          OR 成本金額 > 999999999999.999999 - ISNULL(@成本金額, 0)
                          OR 售價金額 > 999999999999.999999 - ISNULL(@售價金額, 0)))
        BEGIN
            COMMIT TRAN;
            SELECT @out_結果 = 'COUNTER_FULL', @out_meeting_usage_id = NULL;
            RETURN;
        END

        INSERT extdata.meeting_usage (jti, at_raw, sec, client_id, 客戶群組, input_tokens, output_tokens, model, cost_usd)
        VALUES (@jti, @at_raw, @sec, @client_id, @群組, @in_tok, @out_tok, @model, @cost_usd);
        DECLARE @新id bigint = SCOPE_IDENTITY();

        -- 不經 usp_quota_consume：它固定另寫 dataset '' 的彙總列，會議秒數會流進「不分 dataset」的規則。
        ;WITH combos AS (
            SELECT p.period_type, p.period_start, r.provider_key
            FROM (VALUES ('D', @tw_date), ('M', @tw_month)) AS p(period_type, period_start)
            CROSS JOIN (VALUES (CONVERT(varchar(20), 'GEMINI')), (CONVERT(varchar(20), ''))) AS r(provider_key)
        )
        MERGE extdata.api_usage_counter WITH (HOLDLOCK) AS tgt
        USING combos AS src
           ON tgt.client_id = @client_id
          AND tgt.dataset   = 'meeting'
          AND tgt.provider  = src.provider_key
          AND tgt.期間類型  = src.period_type
          AND tgt.期間起日  = src.period_start
        WHEN MATCHED THEN UPDATE SET
            次數     = tgt.次數 + 1,
            筆數     = tgt.筆數 + @sec,
            tokens   = tgt.tokens + @tokens,
            成本金額 = tgt.成本金額 + ISNULL(@成本金額, 0),
            售價金額 = tgt.售價金額 + ISNULL(@售價金額, 0),
            最後更新 = SYSUTCDATETIME()
        WHEN NOT MATCHED THEN
            INSERT (client_id, dataset, provider, 期間類型, 期間起日, 次數, 筆數, tokens, 成本金額, 售價金額,
                    超額次數, 超額tokens, 超額售價金額, 最後更新)
            VALUES (@client_id, 'meeting', src.provider_key, src.period_type, src.period_start, 1, @sec, @tokens,
                    ISNULL(@成本金額, 0), ISNULL(@售價金額, 0), 0, 0, 0, SYSUTCDATETIME());

        COMMIT TRAN;
        SELECT @out_結果 = 'OK', @out_meeting_usage_id = @新id;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRAN;
        THROW;
    END CATCH
END
GO
PRINT N'  [建立/更新] extdata.usp_meeting_usage_record';
GO

/*───────────────────────── 8. 授權 YYAPI（身分存在才授） ─────────────────────────*/
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'YYAPI')
BEGIN
    GRANT EXECUTE ON OBJECT::extdata.usp_meeting_token_context TO [YYAPI];
    GRANT EXECUTE ON OBJECT::extdata.usp_meeting_token_record  TO [YYAPI];
    GRANT EXECUTE ON OBJECT::extdata.usp_meeting_usage_record  TO [YYAPI];
    PRINT N'  [授權] YYAPI EXECUTE 三支會議程序';
END
ELSE PRINT N'  [跳過授權] 找不到資料庫使用者 YYAPI（本機測試庫預期如此）';
GO

/*───────────────────────── 8-2. 排程作業身分不得寫存取控制與計費表 ─────────────────────────*/
-- extdata-job-identity 只負責抓外部資料，但既有授權是整個 extdata schema 的 INSERT／UPDATE／DELETE／EXECUTE；
-- 新表建在同一個 schema 會自動繼承。白名單、權杖、用量是存取控制與計費資料，它不該能改：
-- 表層 DENY 寫入；三支會議程序 DENY EXECUTE（否則可經擁有權鏈繞過表層 DENY 寫進去）。
-- DENY 優先於 schema 層 GRANT；重複執行 DENY 不會出錯。
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'extdata-job-identity')
BEGIN
    DENY INSERT, UPDATE, DELETE ON OBJECT::extdata.api_client_group_ip TO [extdata-job-identity];
    DENY INSERT, UPDATE, DELETE ON OBJECT::extdata.meeting_token       TO [extdata-job-identity];
    DENY INSERT, UPDATE, DELETE ON OBJECT::extdata.meeting_usage       TO [extdata-job-identity];
    DENY EXECUTE ON OBJECT::extdata.usp_meeting_token_context TO [extdata-job-identity];
    DENY EXECUTE ON OBJECT::extdata.usp_meeting_token_record  TO [extdata-job-identity];
    DENY EXECUTE ON OBJECT::extdata.usp_meeting_usage_record  TO [extdata-job-identity];
    PRINT N'  [拒絕] extdata-job-identity 對三張會議表的寫入、三支會議程序的 EXECUTE';
END
ELSE PRINT N'  [跳過] 找不到資料庫使用者 extdata-job-identity';
GO

/*───────────────────────── 9. 驗收（實查） ─────────────────────────*/
SELECT 物件 = v.名稱,
       結果 = CASE WHEN OBJECT_ID(v.名稱) IS NOT NULL THEN N'OK' ELSE N'★缺' END
FROM (VALUES (N'extdata.api_client_group_ip'), (N'extdata.meeting_token'), (N'extdata.meeting_usage'),
             (N'extdata.usp_meeting_token_context'), (N'extdata.usp_meeting_token_record'),
             (N'extdata.usp_meeting_usage_record')) AS v(名稱)
UNION ALL
SELECT N'api_provider GEMINI', CASE WHEN EXISTS (SELECT 1 FROM extdata.api_provider WHERE 代號 = 'GEMINI') THEN N'OK' ELSE N'★缺' END
UNION ALL
SELECT N'usp_meeting_usage_record 不經 usp_quota_consume（dataset 隔離）',
       CASE WHEN OBJECT_DEFINITION(OBJECT_ID('extdata.usp_meeting_usage_record')) NOT LIKE N'%EXEC extdata.usp_quota_consume%' THEN N'OK' ELSE N'★未更新' END
UNION ALL
SELECT N'extdata-job-identity 已被拒絕寫入會議表（身分不存在＝略過）',
       CASE WHEN NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'extdata-job-identity') THEN N'略過'
            WHEN (SELECT COUNT(*) FROM sys.database_permissions p
                  JOIN sys.database_principals u ON u.principal_id = p.grantee_principal_id
                  WHERE u.name = 'extdata-job-identity' AND p.state = 'D'
                    AND p.major_id IN (OBJECT_ID('extdata.api_client_group_ip'), OBJECT_ID('extdata.meeting_token'),
                                       OBJECT_ID('extdata.meeting_usage'), OBJECT_ID('extdata.usp_meeting_token_context'),
                                       OBJECT_ID('extdata.usp_meeting_token_record'), OBJECT_ID('extdata.usp_meeting_usage_record'))) = 12
            THEN N'OK' ELSE N'★缺' END;
GO
