/*============================================================================
  中央庫：收回 extdata-job-identity 對三張暫存表的 ALTER
  ----------------------------------------------------------------------------
  【為什麼】對資料表有 ALTER 就能在表上建觸發程序，觸發程序屬 dbo、經擁有權鏈能改同 schema
           的授權與計費資料（DENY 也擋不住）。ALTER 原本只為 TRUNCATE 而給；20261205-003 已把
           合併程序改成 DELETE，寫入端 CentralDbWriter 也改 DELETE，ALTER 不再需要。
           SqlBulkCopy 不檢查條件約束時要 ALTER 的前提是表上有 CHECK／外鍵／觸發程序，
           三張暫存表都沒有（本腳本會先檢查）。
  【前提】  **作業映像必須已是寫入端用 DELETE 的版本**，否則每天的抓取會在 TRUNCATE 失敗。
           本腳本無法從資料庫判斷映像版本，部署順序：003 → 新映像部署並跑成功 → 本腳本。
  【做什麼】REVOKE ALTER（三張暫存表）。20261205-002 的 DDL 守門保留當第二層。
  【跑在哪】Azure SQL Database YanyueCentral／本機測試庫；身分不存在就跳過。
  【還原】  GRANT ALTER ON OBJECT::extdata.<三張 *_stage> TO [extdata-job-identity];
============================================================================*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'extdata-job-identity')
BEGIN
    PRINT N'  [跳過] 找不到資料庫使用者 extdata-job-identity，本腳本不做任何事';
    SET NOEXEC ON;
END
GO

/*───────────────────────── 1. 前置檢查 ─────────────────────────*/
IF EXISTS (SELECT 1
             FROM (VALUES (N'usp_ttvma_merge'), (N'usp_metal_price_merge'), (N'usp_metal_item_merge')) v(程序)
            WHERE OBJECT_DEFINITION(OBJECT_ID(N'extdata.' + v.程序)) IS NULL
               OR CHARINDEX(N'TRUNCATE', OBJECT_DEFINITION(OBJECT_ID(N'extdata.' + v.程序))) > 0)
BEGIN
    RAISERROR(N'合併程序仍含 TRUNCATE（或不存在），先跑 20261205-003，停止', 16, 1);
    SET NOEXEC ON;
END

IF EXISTS (SELECT 1
             FROM sys.tables t
            WHERE t.object_id IN (OBJECT_ID(N'extdata.ttvma_sales_stage'), OBJECT_ID(N'extdata.metal_price_stage'),
                                  OBJECT_ID(N'extdata.metal_item_stage'))
              AND (EXISTS (SELECT 1 FROM sys.check_constraints c WHERE c.parent_object_id = t.object_id)
                   OR EXISTS (SELECT 1 FROM sys.foreign_keys f WHERE f.parent_object_id = t.object_id)
                   OR EXISTS (SELECT 1 FROM sys.triggers g WHERE g.parent_id = t.object_id)))
BEGIN
    RAISERROR(N'暫存表有 CHECK／外鍵／觸發程序，SqlBulkCopy 沒有 ALTER 會失敗，停止（要人工確認）', 16, 1);
    SET NOEXEC ON;
END

IF EXISTS (SELECT 1
             FROM (VALUES (N'ttvma_sales_stage'), (N'metal_price_stage'), (N'metal_item_stage')) v(表)
            WHERE HAS_PERMS_BY_NAME(N'extdata.' + v.表, 'OBJECT', 'DELETE') IS NULL)
BEGIN
    RAISERROR(N'缺少暫存表，停止', 16, 1);
    SET NOEXEC ON;
END
GO

/*───────────────────────── 2. 收回 ALTER ─────────────────────────*/
REVOKE ALTER ON OBJECT::extdata.ttvma_sales_stage FROM [extdata-job-identity];
REVOKE ALTER ON OBJECT::extdata.metal_price_stage FROM [extdata-job-identity];
REVOKE ALTER ON OBJECT::extdata.metal_item_stage  FROM [extdata-job-identity];
PRINT N'  [完成] 已收回三張暫存表的 ALTER';
GO

/*───────────────────────── 3. 事後檢查 ─────────────────────────*/
IF EXISTS (SELECT 1
             FROM sys.database_permissions dp
             JOIN sys.database_principals p ON p.principal_id = dp.grantee_principal_id
            WHERE p.name = N'extdata-job-identity' AND dp.permission_name IN (N'ALTER', N'CONTROL') AND dp.state IN ('G', 'W'))
BEGIN
    RAISERROR(N'事後檢查失敗：仍有 ALTER／CONTROL 授權', 16, 1);
    SET NOEXEC ON;
END
GO

SELECT dp.state_desc, dp.permission_name, dp.class_desc,
       CASE dp.class WHEN 1 THEN OBJECT_SCHEMA_NAME(dp.major_id) + N'.' + OBJECT_NAME(dp.major_id)
                     WHEN 3 THEN SCHEMA_NAME(dp.major_id) ELSE N'(資料庫)' END AS 對象
  FROM sys.database_permissions dp
  JOIN sys.database_principals p ON p.principal_id = dp.grantee_principal_id
 WHERE p.name = N'extdata-job-identity' AND dp.state IN ('G', 'W')
 ORDER BY 對象, dp.permission_name;
GO

SET NOEXEC OFF;
GO
