/*============================================================================
  本機測試庫專用：驗 20261223-001-client-error.sql（寫入、去重、跨公司隔離、每日上限）。
  只准跑在 *meetingtest* 測試庫。全程包在交易裡，跑完回滾。
============================================================================*/
SET NOCOUNT ON;
IF DB_NAME() NOT LIKE '%meetingtest%'
BEGIN
    RAISERROR(N'03-assert-client-error.sql 只准跑在 *meetingtest* 測試庫。', 16, 1);
    SET NOEXEC ON;
END
GO

DECLARE @長堆疊 nvarchar(max) = REPLICATE(CONVERT(nvarchar(max), N'堆疊at'), 2000);   -- 8000 字，超過 nvarchar(4000)
DECLARE @a int = (SELECT client_id FROM extdata.api_client WHERE 代號 = 'ab1'),
        @b int = (SELECT client_id FROM extdata.api_client WHERE 代號 = 'ab2'),
        @j nvarchar(max), @失敗 int = 0;
DECLARE @r TABLE (新增 int, 重複 int, 超過上限 int);

IF @a IS NULL OR @b IS NULL THROW 50110, N'缺測試公司 ab1／ab2（先跑 00-seed-clients.sql）', 1;

BEGIN TRAN;

SET @j = N'[
 {"id":"11111111-1111-1111-1111-111111111111","at":"2026-12-23T01:02:03Z","count":3,"fingerprint":"0123456789abcdef","product":"CY","version":"1.0.58","os":"10.0.26200","db":"darbcycsa1","program":"ORMAST","type":"System.InvalidOperationException","sqlNumber":207,"message":"無效的資料行名稱 ''料號''","stack":"' + @長堆疊 + N'"},
 {"id":"22222222-2222-2222-2222-222222222222","at":"2026-12-23T01:02:04Z","count":1,"fingerprint":"0123456789abcdef","product":"CY","version":"1.0.58","type":"X"},
 {"id":"22222222-2222-2222-2222-222222222222","at":"2026-12-23T01:02:05Z","count":1,"fingerprint":"0123456789abcdef","product":"CY","version":"1.0.58","type":"X"}]';

INSERT @r EXEC extdata.usp_client_error_record @a, @j;
IF EXISTS (SELECT 1 FROM @r WHERE 新增 = 2 AND 重複 = 0 AND 超過上限 = 0) PRINT N'PASS 第一次寫入 2 筆（同批重複編號只算一筆）';
ELSE BEGIN PRINT N'FAIL 第一次寫入'; SET @失敗 += 1; END
DELETE @r;

IF EXISTS (SELECT 1 FROM extdata.client_error WHERE client_id = @a AND 回報編號 = '11111111-1111-1111-1111-111111111111'
            AND 次數 = 3 AND 帳套 = N'darbcycsa1' AND 程式代號 = N'ORMAST' AND 訊息 = N'無效的資料行名稱 ''料號'''
            AND 發生時間 = '2026-12-23T01:02:03' AND SQL錯誤號碼 = 207
            AND 指紋 = '0123456789abcdef' AND 產品 = N'CY' AND 版本 = N'1.0.58' AND 作業系統 = N'10.0.26200'
            AND 例外型別 = N'System.InvalidOperationException' AND 堆疊 = @長堆疊 AND LEN(堆疊) = 8000)
   AND EXISTS (SELECT 1 FROM extdata.client_error WHERE client_id = @a AND 回報編號 = '22222222-2222-2222-2222-222222222222'
            AND SQL錯誤號碼 IS NULL AND 堆疊 IS NULL AND 訊息 IS NULL)
    PRINT N'PASS 欄位逐一落庫、中文正確';
ELSE BEGIN PRINT N'FAIL 欄位內容'; SET @失敗 += 1; END

INSERT @r EXEC extdata.usp_client_error_record @a, @j;
IF EXISTS (SELECT 1 FROM @r WHERE 新增 = 0 AND 重複 = 2) PRINT N'PASS 重送不重複';
ELSE BEGIN PRINT N'FAIL 重送'; SET @失敗 += 1; END
DELETE @r;

INSERT @r EXEC extdata.usp_client_error_record @b, @j;
IF EXISTS (SELECT 1 FROM @r WHERE 新增 = 2 AND 重複 = 0) PRINT N'PASS 別家公司用同一個編號不受影響';
ELSE BEGIN PRINT N'FAIL 跨公司隔離'; SET @失敗 += 1; END
DELETE @r;

SET @j = N'[
 {"id":"33333333-3333-3333-3333-333333333333","at":"2026-12-23T01:00:00Z","count":1,"fingerprint":"0123456789abcdef","product":"CY","version":"1","type":"X"},
 {"id":"44444444-4444-4444-4444-444444444444","at":"2026-12-23T01:00:01Z","count":1,"fingerprint":"0123456789abcdef","product":"CY","version":"1","type":"X"}]';
INSERT @r EXEC extdata.usp_client_error_record @a, @j, 3;
IF EXISTS (SELECT 1 FROM @r WHERE 新增 = 1 AND 重複 = 0 AND 超過上限 = 1) PRINT N'PASS 超過每日上限的不寫、不報錯';
ELSE BEGIN PRINT N'FAIL 每日上限'; SET @失敗 += 1; END

ROLLBACK TRAN;

IF @失敗 > 0 RAISERROR(N'客戶端錯誤回報斷言失敗', 16, 1);
ELSE PRINT N'斷言全部通過（客戶端錯誤回報）';
GO

SET NOEXEC OFF;
GO
