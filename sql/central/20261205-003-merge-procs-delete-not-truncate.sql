/*============================================================================
  中央庫：三支抓取合併程序清暫存表改用 DELETE（為收回 extdata-job-identity 的 ALTER 鋪路）
  ----------------------------------------------------------------------------
  【為什麼】TRUNCATE 是 DDL，呼叫者要有資料表的 ALTER，而且不走預存程序的擁有權鏈，
           所以 extdata-job-identity 一直帶著三張暫存表的 ALTER。對資料表有 ALTER 就能在表上
           建觸發程序、經擁有權鏈改授權與計費資料（20261205-002 的 DDL 守門是過渡擋法）。
           改成 DELETE 後，程序內的清除走擁有權鏈、不需要呼叫者任何權限；寫入端
           （ERPV2 TsErp.ExternalData.Central/CentralDbWriter.cs）同步改 DELETE 之後，
           20261205-004 就能把 ALTER 收回。
  【做什麼】1. 以資料庫裡的現行定義為底，只把「TRUNCATE TABLE extdata.<暫存表>」換成
              「DELETE FROM extdata.<暫存表>」，標頭 CREATE 換成 ALTER（保留既有授權），其餘一字不動。
              每支必須剛好換到一處，否則停止；已經是 DELETE 的跳過（冪等）。
           2. 三張暫存表 GRANT DELETE 給 extdata-job-identity（寫入端改 DELETE 要用）。ALTER 這裡先不收。
  【相容】  舊版作業映像（寫入端仍 TRUNCATE）在本腳本之後照常能跑：ALTER 還在。
  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫。
  【還原】  把下面 @對照 的 舊／新 對調重跑（DELETE→TRUNCATE），再 REVOKE DELETE。
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/*───────────────────────── 1. 合併程序：TRUNCATE → DELETE ─────────────────────────*/
DECLARE @對照 TABLE (序 int, 程序 sysname, 舊 nvarchar(200), 新 nvarchar(200));
INSERT @對照 VALUES
 (1, N'usp_ttvma_merge',       N'TRUNCATE TABLE extdata.ttvma_sales_stage', N'DELETE FROM extdata.ttvma_sales_stage'),
 (2, N'usp_metal_price_merge', N'TRUNCATE TABLE extdata.metal_price_stage', N'DELETE FROM extdata.metal_price_stage'),
 (3, N'usp_metal_item_merge',  N'TRUNCATE TABLE extdata.metal_item_stage',  N'DELETE FROM extdata.metal_item_stage');

DECLARE @序 int = 1, @程序 sysname, @舊 nvarchar(200), @新 nvarchar(200),
        @d nvarchar(max), @次數 int, @p int, @rev nvarchar(max), @k int, @c int, @訊息 nvarchar(2048);

WHILE @序 <= 3
BEGIN
    SELECT @程序 = 程序, @舊 = 舊, @新 = 新 FROM @對照 WHERE 序 = @序;
    SET @d = OBJECT_DEFINITION(OBJECT_ID(N'extdata.' + @程序));
    IF @d IS NULL
    BEGIN
        SET @訊息 = N'找不到程序 extdata.' + @程序 + N'，停止';
        RAISERROR(@訊息, 16, 1); SET NOEXEC ON; BREAK;
    END

    SET @次數 = (DATALENGTH(@d) - DATALENGTH(REPLACE(@d, @舊, N''))) / DATALENGTH(@舊);
    IF @次數 = 0 AND CHARINDEX(@新, @d) > 0
    BEGIN
        PRINT N'  [跳過] extdata.' + @程序 + N' 已經是 DELETE';
        SET @序 += 1; CONTINUE;
    END
    IF @次數 <> 1
    BEGIN
        SET @訊息 = N'extdata.' + @程序 + N' 的「' + @舊 + N'」出現 ' + CONVERT(nvarchar(10), @次數) + N' 次（預期 1），停止，要人工確認';
        RAISERROR(@訊息, 16, 1); SET NOEXEC ON; BREAK;
    END

    -- 標頭：找到「PROCEDURE extdata.<程序>」之前最近的 CREATE，換成 ALTER（中間只能是空白）
    SET @p = CHARINDEX(N'PROCEDURE extdata.' + @程序, @d);
    SET @rev = REVERSE(LEFT(@d, @p - 1));
    SET @k = CHARINDEX(N'ETAERC', @rev);
    SET @c = @p - @k - 5;
    IF @p = 0 OR @k = 0 OR SUBSTRING(@d, @c, 6) <> N'CREATE'
       OR LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(SUBSTRING(@d, @c + 6, @p - @c - 6), CHAR(13), N''), CHAR(10), N''), CHAR(9), N''))) <> N''
    BEGIN
        SET @訊息 = N'extdata.' + @程序 + N' 的標頭不是預期的「CREATE … PROCEDURE」，停止，要人工確認';
        RAISERROR(@訊息, 16, 1); SET NOEXEC ON; BREAK;
    END

    SET @d = STUFF(@d, @c, @p - @c, N'ALTER ');
    SET @d = REPLACE(@d, @舊, @新);
    EXEC (@d);
    PRINT N'  [完成] extdata.' + @程序 + N'：' + @舊 + N' → ' + @新;
    SET @序 += 1;
END
GO

/*───────────────────────── 2. 暫存表 DELETE 權限 ─────────────────────────*/
IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'extdata-job-identity')
BEGIN
    GRANT DELETE ON OBJECT::extdata.ttvma_sales_stage TO [extdata-job-identity];
    GRANT DELETE ON OBJECT::extdata.metal_price_stage TO [extdata-job-identity];
    GRANT DELETE ON OBJECT::extdata.metal_item_stage  TO [extdata-job-identity];
    PRINT N'  [完成] 三張暫存表 GRANT DELETE（ALTER 由 20261205-004 收回）';
END
ELSE PRINT N'  [跳過] 找不到資料庫使用者 extdata-job-identity';
GO

/*───────────────────────── 3. 事後檢查 ─────────────────────────*/
IF EXISTS (SELECT 1
             FROM (VALUES (N'usp_ttvma_merge', N'ttvma_sales_stage'), (N'usp_metal_price_merge', N'metal_price_stage'),
                          (N'usp_metal_item_merge', N'metal_item_stage')) v(程序, 表)
            WHERE CHARINDEX(N'DELETE FROM extdata.' + v.表, OBJECT_DEFINITION(OBJECT_ID(N'extdata.' + v.程序))) = 0
               OR CHARINDEX(N'TRUNCATE', OBJECT_DEFINITION(OBJECT_ID(N'extdata.' + v.程序))) > 0)
BEGIN
    RAISERROR(N'事後檢查失敗：有合併程序仍含 TRUNCATE 或沒有 DELETE', 16, 1);
    SET NOEXEC ON;
END
GO

SELECT o.name AS 程序, o.modify_date AS 修改時間,
       CASE WHEN CHARINDEX(N'TRUNCATE', m.definition) > 0 THEN N'TRUNCATE' ELSE N'DELETE' END AS 清暫存表
  FROM sys.sql_modules m JOIN sys.objects o ON o.object_id = m.object_id
 WHERE o.object_id IN (OBJECT_ID(N'extdata.usp_ttvma_merge'), OBJECT_ID(N'extdata.usp_metal_price_merge'),
                       OBJECT_ID(N'extdata.usp_metal_item_merge'));
GO

SET NOEXEC OFF;
GO
