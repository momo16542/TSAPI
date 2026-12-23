/*============================================================================
  中央庫：客戶端錯誤每日彙整＋180 天清除（ExtDataJob 每天早上執行）

  【為什麼】20261223-001 只收不看；沒有人看就等於沒收。每天彙整一次新出現的錯誤，
    同時清掉過期的列（中央庫只有 2GB，還放著授權與配額）。

  【物件】
    extdata.client_error_digest             已彙整到哪個時間點（只有一列）
    extdata.usp_client_error_digest         讀：上次彙整之後收到的錯誤
    extdata.usp_client_error_digest_done    通知送出後才推進時間點；沒送成功下次會再列一次，漏跑一天也會補上
    extdata.usp_client_error_purge          清掉收到超過 180 天的列

  【新錯誤】指紋在這段時間之前沒出現過。清除後才再出現的也算新的（隔了半年，值得再看一次）。
  【排程身分】extdata-job-identity 只給三支程序的 EXECUTE，不給表。它會接觸外部網站的內容，
    所以清除天數寫死、不開放參數，也不能把時間點往回或往未來推。

  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫；sqlcmd 帶 -f 65001。先跑 20261223-001。
  【安全性】冪等；腳本本身不刪資料列。
  【還原】DROP PROCEDURE extdata.usp_client_error_digest, extdata.usp_client_error_digest_done, extdata.usp_client_error_purge;
          DROP TABLE extdata.client_error_digest;
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

PRINT N'=== 客戶端錯誤每日彙整：' + DB_NAME() + N' ===';
GO

IF OBJECT_ID('extdata.client_error', 'U') IS NULL
BEGIN
    RAISERROR(N'找不到 extdata.client_error，先跑 20261223-001，停止。', 16, 1);
    SET NOEXEC ON;
END
GO

/*───────────────────────── 1. 彙整時間點 ─────────────────────────*/
IF OBJECT_ID('extdata.client_error_digest', 'U') IS NULL
BEGIN
    CREATE TABLE extdata.client_error_digest
    (
        只有一列 tinyint      NOT NULL CONSTRAINT PK_client_error_digest PRIMARY KEY
                              CONSTRAINT DF_client_error_digest DEFAULT 1
                              CONSTRAINT CK_client_error_digest CHECK (只有一列 = 1),
        已彙整到 datetime2(0) NOT NULL
    );
    PRINT N'  [建立] extdata.client_error_digest';
END
ELSE PRINT N'  [跳過] extdata.client_error_digest 已存在';
GO

/*───────────────────────── 2. 彙整（只讀） ─────────────────────────*/
CREATE OR ALTER PROCEDURE extdata.usp_client_error_digest
AS
BEGIN
    SET NOCOUNT ON;

    -- 收到時間在寫入前就決定；留 2 分鐘，還沒提交的列才不會落在已彙整的範圍裡被漏掉
    DECLARE @起 datetime2(0) = ISNULL((SELECT 已彙整到 FROM extdata.client_error_digest), '20000101'),
            @止 datetime2(0) = DATEADD(MINUTE, -2, SYSUTCDATETIME());

    SELECT e.id, e.client_id, e.回報編號, e.發生時間, e.次數, e.指紋, e.產品, e.版本, e.程式代號, e.例外型別, e.SQL錯誤號碼
      INTO #範圍
      FROM extdata.client_error e
     WHERE e.收到時間 >= @起 AND e.收到時間 < @止;

    SELECT r.指紋,
           是新的   = CASE WHEN EXISTS (SELECT 1 FROM extdata.client_error o WHERE o.指紋 = r.指紋 AND o.收到時間 < @起) THEN 0 ELSE 1 END,
           次數     = SUM(CONVERT(bigint, r.次數)),
           公司數   = COUNT(DISTINCT r.client_id),
           最後一筆 = MAX(r.id)
      INTO #錯誤
      FROM #範圍 r
     GROUP BY r.指紋;

    SELECT 起 = @起, 止 = @止,
           次數     = ISNULL((SELECT SUM(次數) FROM #錯誤), 0),
           錯誤種類 = (SELECT COUNT(*) FROM #錯誤),
           新錯誤   = (SELECT COUNT(*) FROM #錯誤 WHERE 是新的 = 1);

    -- 新錯誤最多 20 種，舊錯誤只列次數前 10 名
    SELECT x.是新的, x.次數, x.公司數, x.例外型別, x.SQL錯誤號碼, x.程式代號, x.產品, x.版本, x.代號, x.錯誤代碼
      FROM (SELECT e.是新的, e.次數, e.公司數, r.例外型別, r.SQL錯誤號碼, r.程式代號, r.產品, r.版本, c.代號,
                   錯誤代碼 = LEFT(CONVERT(char(36), r.回報編號), 8),
                   序 = ROW_NUMBER() OVER (PARTITION BY e.是新的 ORDER BY e.次數 DESC, e.最後一筆 DESC)
              FROM #錯誤 e
              JOIN #範圍 r ON r.id = e.最後一筆
              JOIN extdata.api_client c ON c.client_id = r.client_id) x
     WHERE x.序 <= CASE WHEN x.是新的 = 1 THEN 20 ELSE 10 END
     ORDER BY x.是新的 DESC, x.序;

    SELECT TOP (30) c.代號, r.產品, r.版本, 次數 = SUM(CONVERT(bigint, r.次數)), 錯誤種類 = COUNT(DISTINCT r.指紋)
      FROM #範圍 r
      JOIN extdata.api_client c ON c.client_id = r.client_id
     GROUP BY c.代號, r.產品, r.版本
     ORDER BY 次數 DESC, c.代號, r.版本;
END
GO
PRINT N'  [建立/更新] extdata.usp_client_error_digest';
GO

/*───────────────────────── 3. 推進時間點 ─────────────────────────*/
CREATE OR ALTER PROCEDURE extdata.usp_client_error_digest_done
    @止 datetime2(0)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @止 IS NULL OR @止 > SYSUTCDATETIME() THROW 50102, N'彙整時間點不可空白或晚於現在。', 1;

    BEGIN TRAN;
    UPDATE extdata.client_error_digest WITH (UPDLOCK, HOLDLOCK) SET 已彙整到 = @止 WHERE 已彙整到 < @止;
    IF @@ROWCOUNT = 0 AND NOT EXISTS (SELECT 1 FROM extdata.client_error_digest WITH (UPDLOCK, HOLDLOCK))
        INSERT extdata.client_error_digest (已彙整到) VALUES (@止);
    COMMIT;
END
GO
PRINT N'  [建立/更新] extdata.usp_client_error_digest_done';
GO

/*───────────────────────── 4. 清除 ─────────────────────────*/
CREATE OR ALTER PROCEDURE extdata.usp_client_error_purge
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @界線 datetime2(0) = DATEADD(DAY, -180, SYSUTCDATETIME()), @本批 int = 1, @已刪 int = 0, @輪 int = 0;

    -- 分批刪：中央庫規格小，一次刪太多會卡住客戶驗金鑰。一天最多 20 批，剩的隔天再清
    WHILE @本批 > 0 AND @輪 < 20
    BEGIN
        DELETE TOP (500) FROM extdata.client_error WHERE 收到時間 < @界線;
        SET @本批 = @@ROWCOUNT;
        SET @已刪 += @本批;
        SET @輪 += 1;
        IF @本批 = 500 WAITFOR DELAY '00:00:01';
    END

    SELECT 已刪 = @已刪;
END
GO
PRINT N'  [建立/更新] extdata.usp_client_error_purge';
GO

/*───────────────────────── 5. 授權 ─────────────────────────*/
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'extdata-job-identity')
BEGIN
    GRANT EXECUTE ON OBJECT::extdata.usp_client_error_digest      TO [extdata-job-identity];
    GRANT EXECUTE ON OBJECT::extdata.usp_client_error_digest_done TO [extdata-job-identity];
    GRANT EXECUTE ON OBJECT::extdata.usp_client_error_purge       TO [extdata-job-identity];
    PRINT N'  [授權] extdata-job-identity EXECUTE 三支程序';
END
ELSE PRINT N'  [跳過授權] 找不到資料庫使用者 extdata-job-identity（本機測試庫預期如此）';
GO

/*───────────────────────── 6. 驗收（實查） ─────────────────────────*/
SELECT 物件 = v.名稱, 結果 = CASE WHEN OBJECT_ID(v.名稱) IS NOT NULL THEN N'OK' ELSE N'★缺' END
  FROM (VALUES (N'extdata.client_error_digest'), (N'extdata.usp_client_error_digest'),
               (N'extdata.usp_client_error_digest_done'), (N'extdata.usp_client_error_purge')) v(名稱);

SELECT 身分 = p.name, dp.state_desc, dp.permission_name, 對象 = OBJECT_NAME(dp.major_id)
  FROM sys.database_permissions dp
  JOIN sys.database_principals p ON p.principal_id = dp.grantee_principal_id
 WHERE dp.major_id IN (OBJECT_ID('extdata.client_error'), OBJECT_ID('extdata.client_error_digest'), OBJECT_ID('extdata.usp_client_error_digest'),
                       OBJECT_ID('extdata.usp_client_error_digest_done'), OBJECT_ID('extdata.usp_client_error_purge'));
GO

SET NOEXEC OFF;
GO
