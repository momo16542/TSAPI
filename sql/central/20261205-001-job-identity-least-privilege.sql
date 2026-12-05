/*============================================================================
  中央庫：抓取排程身分 extdata-job-identity 改成最小權限
  ----------------------------------------------------------------------------
  【為什麼】ERPV2 sql/extdata-central-grant-job-identity-20260901.sql 給它整個 extdata
           schema 的 SELECT／INSERT／UPDATE／DELETE／EXECUTE。中央庫所有東西都在這個
           schema（授權客戶與金鑰、配額、計價、用量），新物件也會自動繼承，等於抓外部網站
           的作業能改授權與計費資料。它是整個系統最常接觸不可信內容的元件，權限要收到
           只剩它真的用到的部分。
  【它實際用到】TsErp.ExternalData.Central/CentralDbWriter.cs 的 BulkThenMerge：
           TRUNCATE 暫存表 → SqlBulkCopy 寫暫存表 → 執行合併程序（程序內讀暫存表、寫正式表、
           回傳正式表總列數）。
             - 三張暫存表：SELECT、INSERT（SqlBulkCopy 先讀欄位中繼資料再寫）＋原有 ALTER
               （TRUNCATE 與 SqlBulkCopy 預設不檢查條件約束都要 ALTER）
             - 三支合併程序：EXECUTE。程序與正式表同屬 dbo，靠擁有權鏈寫正式表，
               所以正式表不必另給權限；本腳本先檢查程序內沒有動態 SQL（會斷擁有權鏈）。
  【做什麼】先補物件層授權，再收回 schema 層授權（同一交易）。12-04 會議腳本對會議表與
           會議程序下的 DENY 保留不動（多一層保險）。
  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫；身分不存在就整段跳過。
  【安全性】冪等，只動權限、不動資料與結構。
  【還原】  GRANT SELECT, INSERT, UPDATE, DELETE, EXECUTE ON SCHEMA::extdata TO [extdata-job-identity];
  【注意】  不要再重跑 ERPV2 那支 20260901 授權腳本，會把 schema 層授權加回來；
           抓取作業之後若新增寫入的表或程序，要在這裡比照補物件層授權。
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/*───────────────────────── 1. 前置檢查 ─────────────────────────*/
-- 檢查失敗用 RAISERROR＋SET NOEXEC ON：THROW 只結束當下批次，sqlcmd 沒加 -b 時後面的 GRANT／REVOKE 仍會執行。
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'extdata-job-identity')
BEGIN
    PRINT N'  [跳過] 找不到資料庫使用者 extdata-job-identity，本腳本不做任何事';
    SET NOEXEC ON;
END
GO

DECLARE @缺 nvarchar(400) = N'';
SELECT @缺 = @缺 + v.n + N' '
  FROM (VALUES (N'ttvma_sales_stage'), (N'metal_price_stage'), (N'metal_item_stage'),
               (N'usp_ttvma_merge'), (N'usp_metal_price_merge'), (N'usp_metal_item_merge')) v(n)
 WHERE OBJECT_ID(N'extdata.' + v.n) IS NULL;
IF @缺 <> N''
BEGIN
    DECLARE @訊息 nvarchar(2048) = N'缺少抓取作業要用的物件，停止：' + @缺;
    RAISERROR(@訊息, 16, 1);
    SET NOEXEC ON;
END

IF EXISTS (SELECT 1
             FROM sys.sql_modules m
            WHERE m.object_id IN (OBJECT_ID(N'extdata.usp_ttvma_merge'),
                                  OBJECT_ID(N'extdata.usp_metal_price_merge'),
                                  OBJECT_ID(N'extdata.usp_metal_item_merge'))
              AND (m.definition LIKE N'%sp[_]executesql%'
                   OR m.definition LIKE N'%EXEC%(%'
                   OR m.execute_as_principal_id IS NOT NULL))
BEGIN
    RAISERROR(N'合併程序含動態 SQL 或 EXECUTE AS，擁有權鏈不保證成立，停止（要先人工確認）', 16, 1);
    SET NOEXEC ON;
END

IF EXISTS (SELECT 1
             FROM sys.objects o
            WHERE o.object_id IN (OBJECT_ID(N'extdata.usp_ttvma_merge'), OBJECT_ID(N'extdata.usp_metal_price_merge'),
                                  OBJECT_ID(N'extdata.usp_metal_item_merge'), OBJECT_ID(N'extdata.ttvma_sales'),
                                  OBJECT_ID(N'extdata.metal_price'), OBJECT_ID(N'extdata.metal_item'))
              AND o.principal_id IS NOT NULL)
BEGIN
    RAISERROR(N'合併程序或正式表有個別擁有者（不是 schema 擁有者），擁有權鏈不保證成立，停止', 16, 1);
    SET NOEXEC ON;
END

PRINT N'  [檢查] 六個物件都在、合併程序無動態 SQL、擁有者一致';
GO

/*───────────────────────── 2. 補物件層授權、收回 schema 層授權 ─────────────────────────*/
SET XACT_ABORT ON;
BEGIN TRAN;

GRANT SELECT, INSERT, ALTER ON OBJECT::extdata.ttvma_sales_stage TO [extdata-job-identity];
GRANT SELECT, INSERT, ALTER ON OBJECT::extdata.metal_price_stage TO [extdata-job-identity];
GRANT SELECT, INSERT, ALTER ON OBJECT::extdata.metal_item_stage  TO [extdata-job-identity];
GRANT EXECUTE ON OBJECT::extdata.usp_ttvma_merge       TO [extdata-job-identity];
GRANT EXECUTE ON OBJECT::extdata.usp_metal_price_merge TO [extdata-job-identity];
GRANT EXECUTE ON OBJECT::extdata.usp_metal_item_merge  TO [extdata-job-identity];

REVOKE SELECT, INSERT, UPDATE, DELETE, EXECUTE ON SCHEMA::extdata FROM [extdata-job-identity];

COMMIT;
PRINT N'  [完成] 已改為物件層授權（三張暫存表 SELECT/INSERT/ALTER、三支合併程序 EXECUTE），schema 層授權已收回';
GO

/*───────────────────────── 3. 事後檢查 ─────────────────────────*/
IF EXISTS (SELECT 1
             FROM sys.database_permissions dp
             JOIN sys.database_principals p ON p.principal_id = dp.grantee_principal_id
            WHERE p.name = N'extdata-job-identity' AND dp.class = 3 AND dp.state IN ('G', 'W'))
    THROW 50004, N'事後檢查失敗：仍有 schema 層授權', 1;

SELECT dp.state_desc, dp.permission_name,
       OBJECT_SCHEMA_NAME(dp.major_id) + N'.' + OBJECT_NAME(dp.major_id) AS 物件
  FROM sys.database_permissions dp
  JOIN sys.database_principals p ON p.principal_id = dp.grantee_principal_id
 WHERE p.name = N'extdata-job-identity' AND dp.class = 1
 ORDER BY dp.state_desc DESC, 物件, dp.permission_name;
GO

SET NOEXEC OFF;
GO
