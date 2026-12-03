/*============================================================================
  本機測試庫專用：在跑 20261204-001 之前，把「舊版」usp_quota_check 與 ufn_quota_status
  原文複製到 qtest schema（改名 _old），供 02-assert 逐案比對新舊結果。
  已有副本就跳過，避免遷移後重跑時把新版當成舊版複製。
  （SQL Server 存的定義會把 CREATE OR ALTER 改寫成 CREATE，所以只比對 PROCEDURE／FUNCTION 之後的名稱。）
============================================================================*/
SET NOCOUNT ON;
IF DB_NAME() NOT LIKE '%meetingtest%'
    THROW 50999, N'01-snapshot-old-quota.sql 只准跑在 *meetingtest* 測試庫。', 1;
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'qtest') EXEC('CREATE SCHEMA qtest');
GO

IF OBJECT_ID('qtest.usp_quota_check_old') IS NULL
BEGIN
    DECLARE @d nvarchar(max) = OBJECT_DEFINITION(OBJECT_ID('extdata.usp_quota_check'));
    IF @d LIKE N'%ufn_quota_select%'
        THROW 50998, N'extdata.usp_quota_check 已是新版，無法取得舊版副本（請從零重建測試庫）。', 1;
    DECLARE @n nvarchar(max) = REPLACE(@d, N'PROCEDURE extdata.usp_quota_check',
                                           N'PROCEDURE qtest.usp_quota_check_old');
    IF @n = @d THROW 50997, N'找不到 usp_quota_check 的 CREATE 標頭，無法改名。', 1;
    EXEC(@n);
    PRINT N'  [副本] qtest.usp_quota_check_old';
END
ELSE PRINT N'  [跳過] qtest.usp_quota_check_old 已存在';
GO

IF OBJECT_ID('qtest.ufn_quota_status_old') IS NULL
BEGIN
    DECLARE @d nvarchar(max) = OBJECT_DEFINITION(OBJECT_ID('extdata.ufn_quota_status'));
    IF @d LIKE N'%客戶群組%'
        THROW 50998, N'extdata.ufn_quota_status 已是新版，無法取得舊版副本（請從零重建測試庫）。', 1;
    DECLARE @n nvarchar(max) = REPLACE(@d, N'FUNCTION extdata.ufn_quota_status',
                                           N'FUNCTION qtest.ufn_quota_status_old');
    IF @n = @d THROW 50997, N'找不到 ufn_quota_status 的 CREATE 標頭，無法改名。', 1;
    EXEC(@n);
    PRINT N'  [副本] qtest.ufn_quota_status_old';
END
ELSE PRINT N'  [跳過] qtest.ufn_quota_status_old 已存在';
GO
