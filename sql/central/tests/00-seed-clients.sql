/*============================================================================
  本機測試庫專用：在跑 license-central-* 系列之前，種下它們預期已存在的客戶列
  （正式庫這些列本來就在；license 腳本會把 NOGI 改名 nogi01、補 nogi02～05、補 CY／LIGHT 的識別欄）。
  只准跑在測試庫（庫名必須含 meetingtest），其他庫直接中止。
============================================================================*/
SET NOCOUNT ON;
IF DB_NAME() NOT LIKE '%meetingtest%'
    THROW 50999, N'00-seed-clients.sql 只准跑在 *meetingtest* 測試庫。', 1;

INSERT extdata.api_client (代號, 名稱)
SELECT v.代號, v.名稱
FROM (VALUES ('NOGI', N'禾久'), ('CY', N'朝陽電裝股份有限公司')) AS v(代號, 名稱)
WHERE NOT EXISTS (SELECT 1 FROM extdata.api_client c WHERE c.代號 = v.代號)
  AND NOT (v.代號 = 'NOGI' AND EXISTS (SELECT 1 FROM extdata.api_client WHERE 代號 = 'nogi01'));
PRINT N'  [種子] 測試客戶 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 筆';
GO
