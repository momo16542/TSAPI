/*============================================================================
  本機測試庫專用：在跑 license-central-* 系列之前，種下它們預期已存在的客戶列
  （正式庫這些列本來就在；license 腳本會把 NOGI 改名 nogi01、補 nogi02～05、補 CY／LIGHT 的識別欄）。
  只准跑在測試庫（庫名必須含 meetingtest），其他庫直接中止。
============================================================================*/
SET NOCOUNT ON;
-- 用 RAISERROR＋SET NOEXEC ON 而不是 THROW：THROW 只結束當下批次，後面的批次（含 schema 層 GRANT）仍會在別的庫執行。
IF DB_NAME() NOT LIKE '%meetingtest%'
BEGIN
    RAISERROR(N'00-seed-clients.sql 只准跑在 *meetingtest* 測試庫。', 16, 1);
    SET NOEXEC ON;
END
GO

INSERT extdata.api_client (代號, 名稱)
SELECT v.代號, v.名稱
FROM (VALUES ('NOGI', N'禾久'), ('CY', N'朝陽電裝股份有限公司')) AS v(代號, 名稱)
WHERE NOT EXISTS (SELECT 1 FROM extdata.api_client c WHERE c.代號 = v.代號)
  AND NOT (v.代號 = 'NOGI' AND EXISTS (SELECT 1 FROM extdata.api_client WHERE 代號 = 'nogi01'));
PRINT N'  [種子] 測試客戶 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 筆';
GO

-- 代號主幹相同、其實不相干的兩家公司：驗證群組回填不會把它們併成一群。
INSERT extdata.api_client (代號, 名稱)
SELECT v.代號, v.名稱
FROM (VALUES ('ab1', N'測試甲公司'), ('ab2', N'測試乙公司')) AS v(代號, 名稱)
WHERE NOT EXISTS (SELECT 1 FROM extdata.api_client c WHERE c.代號 = v.代號);
GO

-- 模擬正式庫的排程作業身分（正式庫是 Entra 受控識別，這裡用 WITHOUT LOGIN 代替），
-- 授權照 ERPV2 sql/extdata-central-grant-job-identity-20260901.sql 的 schema 層 GRANT，
-- 讓 02-assert 驗證 20261204-002 的 DENY 確實壓過它。
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'extdata-job-identity')
    CREATE USER [extdata-job-identity] WITHOUT LOGIN;
GRANT SELECT, INSERT, UPDATE, DELETE, EXECUTE ON SCHEMA::extdata TO [extdata-job-identity];
GO

SET NOEXEC OFF;
GO
