/*============================================================================
  中央庫：會議紀錄（meeting.yanyue.app）企業模式的 IP 白名單、權杖紀錄、用量紀錄

  【為什麼】
    ERP 以帳套授權金鑰向 YYAPI 換短效簽章權杖（POST /v1/meeting/token），
    Cloudflare Worker 驗權杖後用量回報 YYAPI（POST /v1/meeting/usage）。
    額度以客戶群組為單位、IP 以客戶群組為單位限制；規格見 ERPV2 repo
    docs/decisions/0222-meeting-notes-embed-erp.md 決策三與附錄 A1、A2。

  【計量對應（沿用既有配額層，不新增計量種類）】
    dataset = 'meeting'、provider = 'GEMINI'。
    會議秒數記在計數器的「筆數」欄，所以會議額度規則寫成 計量 = 'ROW'、期間 = 'M'、上限 = 每月秒數。
    每次用量回報另計 次數 1、tokens = inputTokens + outputTokens。
    Worker 回報的 costUsd 存在 meeting_usage，不經 api_price 定價（Gemini 單價表未建，
    usp_quota_consume 算出的金額會是 NULL，計數器金額不累加），所以會議不要用 COST 規則限額。

  【物件】
    extdata.api_client_group_ip      客戶群組 IP 白名單（CIDR，IPv4／IPv6）
    extdata.meeting_token            已簽發的權杖（jti），用量回報靠它確認歸屬
    extdata.meeting_usage            用量回報明細，(jti, at, sec) 唯一＝去重鍵
    extdata.usp_meeting_token_context 發權杖前查：客戶群組、本月上限／已用、白名單
    extdata.usp_meeting_token_record  記下已簽發的權杖
    extdata.usp_meeting_usage_record  記用量（去重）＋累加配額計數器（呼叫 usp_quota_consume）

  【前置】20261204-001-client-group-quota.sql 已跑過。
  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫；sqlcmd 帶 -f 65001。
  【安全性】冪等；只新增物件與種子列，不刪任何資料列。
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
        FROM extdata.ufn_quota_select(@client_id, 'meeting', 'GEMINI', @tw_date)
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
--            MISMATCH（grp 或 cid 與簽發時不符）。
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

    IF @jti IS NULL OR @at_raw IS NULL OR @sec IS NULL OR @sec < 0
       OR ISNULL(@input_tokens, 0) < 0 OR ISNULL(@output_tokens, 0) < 0
        THROW 50201, N'usp_meeting_usage_record：jti／at／sec 必填，數量不可為負。', 1;

    DECLARE @client_id int, @群組 varchar(30), @代號 varchar(30), @簽發 datetime2(0);
    SELECT @client_id = t.client_id, @群組 = t.客戶群組, @代號 = c.代號, @簽發 = t.簽發時間_utc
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
    DECLARE @計入時間 datetime2 = CASE WHEN @at_utc >= DATEADD(minute, -10, @簽發)
                                        AND @at_utc <= DATEADD(minute, 10, @收到) THEN @at_utc
                                       ELSE @收到 END;
    DECLARE @服務項目 nvarchar(60) = LEFT(@model, 60);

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

        INSERT extdata.meeting_usage (jti, at_raw, sec, client_id, 客戶群組, input_tokens, output_tokens, model, cost_usd)
        VALUES (@jti, @at_raw, @sec, @client_id, @群組, ISNULL(@input_tokens, 0), ISNULL(@output_tokens, 0), @model, @cost_usd);
        DECLARE @新id bigint = SCOPE_IDENTITY();

        DECLARE @c decimal(18,6), @s decimal(18,6), @cur char(3), @w int;
        EXEC extdata.usp_quota_consume
             @client_id     = @client_id,
             @dataset       = 'meeting',
             @provider      = 'GEMINI',
             @服務項目      = @服務項目,
             @次數          = 1,
             @筆數          = @sec,
             @input_tokens  = @input_tokens,
             @output_tokens = @output_tokens,
             @現在_utc      = @計入時間,
             @out_成本金額  = @c OUTPUT,
             @out_售價金額  = @s OUTPUT,
             @out_幣別      = @cur OUTPUT,
             @out_回寫列數  = @w OUTPUT;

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

/*───────────────────────── 9. 驗收（實查） ─────────────────────────*/
SELECT 物件 = v.名稱,
       結果 = CASE WHEN OBJECT_ID(v.名稱) IS NOT NULL THEN N'OK' ELSE N'★缺' END
FROM (VALUES (N'extdata.api_client_group_ip'), (N'extdata.meeting_token'), (N'extdata.meeting_usage'),
             (N'extdata.usp_meeting_token_context'), (N'extdata.usp_meeting_token_record'),
             (N'extdata.usp_meeting_usage_record')) AS v(名稱)
UNION ALL
SELECT N'api_provider GEMINI', CASE WHEN EXISTS (SELECT 1 FROM extdata.api_provider WHERE 代號 = 'GEMINI') THEN N'OK' ELSE N'★缺' END;
GO
