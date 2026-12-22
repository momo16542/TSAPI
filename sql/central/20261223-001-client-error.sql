/*============================================================================
  中央庫：客戶端錯誤自動回報（POST /v1/client-error）

  【為什麼】TsERP 未處理例外只寫在使用者電腦的記錄檔，客戶不開口就沒人知道。
    客戶端清理過內容後送進來，每天彙整一次。

  【物件】
    extdata.client_error              回報明細；(client_id, 回報編號) 唯一＝去重鍵，重送不重複
    extdata.usp_client_error_record   整批寫入（JSON），回傳 新增／重複／超過每日上限 筆數

  【去重鍵含 client_id】回報編號由客戶端產生；只用編號的話，一家客戶就能占用別家的編號讓回報被當成重複。
  【每日上限】每家公司每個 UTC 日最多 300 列，超過的不寫（回傳筆數、不報錯）；堆疊壓縮存放。
    中央庫只有 2GB，還放著授權與配額，單一客戶的錯誤迴圈不能把它灌滿。
  【保留】180 天，清除由每日彙整作業負責（另一支腳本）。

  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫；sqlcmd 帶 -f 65001。
  【安全性】冪等；只新增物件，不刪任何資料列。
  【還原】DROP PROCEDURE extdata.usp_client_error_record; DROP TABLE extdata.client_error;（會刪掉已收到的回報）
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

PRINT N'=== 客戶端錯誤回報物件：' + DB_NAME() + N' ===';
GO

IF OBJECT_ID('extdata.api_client', 'U') IS NULL
    THROW 50100, N'找不到 extdata.api_client，這不是中央庫，停止。', 1;
GO

/*───────────────────────── 1. 明細表 ─────────────────────────*/
IF OBJECT_ID('extdata.client_error', 'U') IS NULL
BEGIN
    CREATE TABLE extdata.client_error
    (
        id          bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_client_error PRIMARY KEY CLUSTERED,
        client_id   int              NOT NULL CONSTRAINT FK_client_error_client REFERENCES extdata.api_client (client_id),
        回報編號    uniqueidentifier NOT NULL,
        收到時間    datetime2(0)     NOT NULL CONSTRAINT DF_client_error_收到時間 DEFAULT SYSUTCDATETIME(),
        發生時間    datetime2(0)     NOT NULL,
        次數        int              NOT NULL CONSTRAINT CK_client_error_次數 CHECK (次數 >= 1),
        指紋        char(16)         NOT NULL,
        產品        nvarchar(20)     NOT NULL,
        版本        nvarchar(40)     NOT NULL,
        作業系統    nvarchar(60)     NULL,
        帳套        nvarchar(60)     NULL,
        程式代號    nvarchar(60)     NULL,
        例外型別    nvarchar(400)    NOT NULL,
        SQL錯誤號碼 int              NULL,
        訊息        nvarchar(1000)   NULL,
        堆疊壓縮    varbinary(max)   NULL,
        堆疊        AS CONVERT(nvarchar(max), DECOMPRESS(堆疊壓縮)),   -- 查詢用，不佔空間
        CONSTRAINT UQ_client_error_回報編號 UNIQUE (client_id, 回報編號)
    );
    PRINT N'  [建立] extdata.client_error';
END
ELSE PRINT N'  [跳過] extdata.client_error 已存在';
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('extdata.client_error') AND name = 'IX_client_error_收到時間')
    CREATE INDEX IX_client_error_收到時間 ON extdata.client_error (收到時間) INCLUDE (client_id, 指紋, 次數);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('extdata.client_error') AND name = 'IX_client_error_指紋')
    CREATE INDEX IX_client_error_指紋 ON extdata.client_error (指紋, 收到時間);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('extdata.client_error') AND name = 'IX_client_error_客戶收到時間')
    CREATE INDEX IX_client_error_客戶收到時間 ON extdata.client_error (client_id, 收到時間);
GO

/*───────────────────────── 2. 整批寫入 ─────────────────────────*/
CREATE OR ALTER PROCEDURE extdata.usp_client_error_record
    @client_id int,
    @items     nvarchar(max),
    @每日上限  int = 300
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @收到 int, @重複 int, @新增 int, @今日 int, @鎖 int,
            @資源 nvarchar(60) = N'client_error:' + CONVERT(nvarchar(12), @client_id);

    -- 同一批裡編號重複只留第一筆
    SELECT x.回報編號, x.發生時間, x.次數, x.指紋, x.產品, x.版本, x.作業系統, x.帳套,
           x.程式代號, x.例外型別, x.SQL錯誤號碼, x.訊息, x.堆疊,
           序 = ROW_NUMBER() OVER (ORDER BY x.發生時間, x.回報編號)
      INTO #新
      FROM (SELECT j.*, 第幾筆 = ROW_NUMBER() OVER (PARTITION BY j.回報編號 ORDER BY j.發生時間)
              FROM OPENJSON(@items) WITH (
                    回報編號    uniqueidentifier '$.id',
                    發生時間    datetime2(0)     '$.at',
                    次數        int              '$.count',
                    指紋        char(16)         '$.fingerprint',
                    產品        nvarchar(20)     '$.product',
                    版本        nvarchar(40)     '$.version',
                    作業系統    nvarchar(60)     '$.os',
                    帳套        nvarchar(60)     '$.db',
                    程式代號    nvarchar(60)     '$.program',
                    例外型別    nvarchar(400)    '$.type',
                    SQL錯誤號碼 int              '$.sqlNumber',
                    訊息        nvarchar(1000)   '$.message',
                    堆疊        nvarchar(max)    '$.stack') j) x
     WHERE x.第幾筆 = 1;
    SET @收到 = @@ROWCOUNT;

    BEGIN TRY
        BEGIN TRAN;

        -- 同一家公司的寫入排隊：兩台電腦同時重送同一筆時不撞唯一鍵，每日上限也不會各算各的。
        -- 等待上限要短：等鎖的連線也佔中央庫的同時要求數，拖久會連累其他客戶驗金鑰；失敗的客戶端下次再送。
        EXEC @鎖 = sys.sp_getapplock @Resource = @資源, @LockMode = 'Exclusive', @LockOwner = 'Transaction', @LockTimeout = 3000;
        IF @鎖 < 0 THROW 50101, N'取不到寫入鎖，請稍後重送。', 1;

        DELETE n
          FROM #新 n
         WHERE EXISTS (SELECT 1 FROM extdata.client_error e WHERE e.client_id = @client_id AND e.回報編號 = n.回報編號);
        SET @重複 = @@ROWCOUNT;

        SELECT @今日 = COUNT(*)
          FROM extdata.client_error
         WHERE client_id = @client_id AND 收到時間 >= CONVERT(datetime2(0), CONVERT(date, SYSUTCDATETIME()));

        INSERT extdata.client_error (client_id, 回報編號, 發生時間, 次數, 指紋, 產品, 版本, 作業系統, 帳套,
                                     程式代號, 例外型別, SQL錯誤號碼, 訊息, 堆疊壓縮)
        SELECT TOP (CASE WHEN @每日上限 > @今日 THEN @每日上限 - @今日 ELSE 0 END)
               @client_id, 回報編號, 發生時間, 次數, 指紋, 產品, 版本, 作業系統, 帳套,
               程式代號, 例外型別, SQL錯誤號碼, 訊息, COMPRESS(堆疊)
          FROM #新
         ORDER BY 序;
        SET @新增 = @@ROWCOUNT;

        COMMIT TRAN;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRAN;
        THROW;
    END CATCH

    SELECT 新增 = @新增, 重複 = @重複, 超過上限 = @收到 - @重複 - @新增;
END
GO
PRINT N'  [建立/更新] extdata.usp_client_error_record';
GO

/*───────────────────────── 3. 授權 ─────────────────────────*/
-- API 身分只給程序的 EXECUTE，不給表：端點只需要寫入，讀不到別家的錯誤內容。
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'YYAPI')
BEGIN
    GRANT EXECUTE ON OBJECT::extdata.usp_client_error_record TO [YYAPI];
    PRINT N'  [授權] YYAPI EXECUTE usp_client_error_record';
END
ELSE PRINT N'  [跳過授權] 找不到資料庫使用者 YYAPI（本機測試庫預期如此）';
GO

/*───────────────────────── 4. 驗收（實查） ─────────────────────────*/
SELECT 物件 = v.名稱, 結果 = CASE WHEN OBJECT_ID(v.名稱) IS NOT NULL THEN N'OK' ELSE N'★缺' END
  FROM (VALUES (N'extdata.client_error'), (N'extdata.usp_client_error_record')) v(名稱);

SELECT 身分 = p.name, dp.state_desc, dp.permission_name, 對象 = OBJECT_NAME(dp.major_id)
  FROM sys.database_permissions dp
  JOIN sys.database_principals p ON p.principal_id = dp.grantee_principal_id
 WHERE dp.major_id IN (OBJECT_ID('extdata.client_error'), OBJECT_ID('extdata.usp_client_error_record'));
GO
