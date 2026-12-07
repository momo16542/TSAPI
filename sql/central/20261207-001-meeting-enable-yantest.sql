/*============================================================================
  岩月內部測試群組（yantest）開通會議紀錄企業模式

  【為什麼】中央白名單原本只有朝陽 IP，公司內部無法驗「錄音視窗換權杖 → 存進 ERP → 用量回報」全鏈。
    使用者裁決另建內部測試群組（不掛朝陽），用量與朝陽的花費上限分開。
  【做的事】
    1. api_client 新增公司 YANTEST（客戶群組 yantest，不核發 ediid、無統編）。
    2. api_client_license：active／rolling 90 天／寬限 60 天（心跳與 LIGHT 同模式）。
    3. 開通 dataset 'meeting'、群組每月秒數額度、IP 白名單（同 20261204-003 範例）。
  【IP】公司對外是 HiNet 浮動 IPv4，會變；換了就把新 IP 加進 @白名單 重跑本檔。
    舊 IP 不會被自動停用（要停用另外 UPDATE api_client_group_ip.是否啟用 = 0）。
  【不做】不發金鑰——跑完另用核發腳本發一把（明文只出現一次，中央只存雜湊）。
  【前置】20261204-001、20261204-002 已跑過。冪等，可重跑。sqlcmd 帶 -f 65001。
============================================================================*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

------------------------------------------------------------------ 參數
DECLARE @代號     varchar(30)    = 'YANTEST';
DECLARE @名稱     nvarchar(100)  = N'岩月內部測試';
DECLARE @群組     varchar(30)    = 'yantest';
DECLARE @月秒數   decimal(18,4)  = 36000;                                          -- 10 小時
DECLARE @白名單   nvarchar(2000) = N'114.32.128.114/32,114.32.131.125/32';          -- 公司對外 IPv4（浮動）
------------------------------------------------------------------

BEGIN TRAN;

-- 1. 公司
IF NOT EXISTS (SELECT 1 FROM extdata.api_client WHERE 代號 = @代號)
BEGIN
    INSERT extdata.api_client (代號, 名稱, 是否啟用, 建立時間, 國別, 登記號, 客戶群組, 備註)
    VALUES (@代號, @名稱, 1, SYSUTCDATETIME(), N'tw', NULL, @群組,
            N'公司內部測試用（會議紀錄全鏈驗證）。無統編、不核發 ediid。');
    PRINT N'  [公司] 新增 ' + @代號;
END
ELSE
BEGIN
    UPDATE extdata.api_client SET 客戶群組 = @群組
    WHERE 代號 = @代號 AND ISNULL(客戶群組, '') <> @群組;
    PRINT N'  [公司] 已存在，群組對齊影響 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 列';
END

DECLARE @cid int = (SELECT client_id FROM extdata.api_client WHERE 代號 = @代號);

-- 2. 授權
IF NOT EXISTS (SELECT 1 FROM extdata.api_client_license WHERE client_id = @cid)
BEGIN
    INSERT extdata.api_client_license (client_id, 狀態, 模式, 滾動天數, 到期日, 寬限天數)
    VALUES (@cid, 'active', 'rolling', 90, DATEADD(DAY, 90, CAST(SYSUTCDATETIME() AS date)), 60);
    PRINT N'  [授權] 新增 active／rolling 90 天／寬限 60 天';
END
ELSE PRINT N'  [授權] 已有授權列，不動';

-- 3a. dataset
INSERT extdata.api_client_dataset (client_id, dataset, 是否啟用)
SELECT c.client_id, 'meeting', 1
FROM extdata.api_client c
WHERE c.客戶群組 = @群組 AND c.是否啟用 = 1
  AND NOT EXISTS (SELECT 1 FROM extdata.api_client_dataset d WHERE d.client_id = c.client_id AND d.dataset = 'meeting');
PRINT N'  [dataset] 新開通 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 家公司';

UPDATE d SET 是否啟用 = 1
FROM extdata.api_client_dataset d
JOIN extdata.api_client c ON c.client_id = d.client_id
WHERE c.客戶群組 = @群組 AND c.是否啟用 = 1 AND d.dataset = 'meeting' AND d.是否啟用 = 0;
PRINT N'  [dataset] 重新啟用 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 家公司';

-- 3b. 每月秒數額度
DECLARE @quota_id int = (SELECT MAX(quota_id) FROM extdata.api_quota
                          WHERE 客戶群組 = @群組 AND client_id IS NULL AND dataset = 'meeting'
                            AND provider IS NULL AND 期間 = 'M' AND 計量 = 'ROW' AND 啟用 = 'Y');
IF @quota_id IS NULL
BEGIN
    INSERT extdata.api_quota (client_id, 客戶群組, dataset, provider, 期間, 計量, 上限, 警告百分比, 超額處理, 備註)
    VALUES (NULL, @群組, 'meeting', NULL, 'M', 'ROW', @月秒數, 80, 'BLOCK', N'會議紀錄企業模式：公司內部測試');
    PRINT N'  [額度] 新增群組每月 ' + CONVERT(varchar(30), @月秒數) + N' 秒';
END
ELSE
BEGIN
    UPDATE extdata.api_quota SET 上限 = @月秒數 WHERE quota_id = @quota_id AND 上限 <> @月秒數;
    PRINT N'  [額度] 既有規則 quota_id=' + CONVERT(varchar(10), @quota_id) + N'，上限對齊影響 '
        + CONVERT(varchar(10), @@ROWCOUNT) + N' 列';
END

-- 3c. IP 白名單
DECLARE @ip TABLE (cidr varchar(50) PRIMARY KEY);
INSERT @ip (cidr)
SELECT DISTINCT LTRIM(RTRIM(CONVERT(varchar(50), value)))
FROM STRING_SPLIT(@白名單, N',')
WHERE LTRIM(RTRIM(value)) <> N'';

INSERT extdata.api_client_group_ip (客戶群組, cidr, 是否啟用, 備註)
SELECT @群組, i.cidr, 1, N'會議紀錄企業模式：公司內部測試'
FROM @ip i
WHERE NOT EXISTS (SELECT 1 FROM extdata.api_client_group_ip g WHERE g.客戶群組 = @群組 AND g.cidr = i.cidr);
PRINT N'  [白名單] 新增 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 筆';

UPDATE g SET 是否啟用 = 1
FROM extdata.api_client_group_ip g JOIN @ip i ON i.cidr = g.cidr
WHERE g.客戶群組 = @群組 AND g.是否啟用 = 0;
PRINT N'  [白名單] 重新啟用 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 筆';

COMMIT TRAN;

-- 驗收
SELECT c.client_id, c.代號, c.名稱, c.客戶群組, c.是否啟用, 授權 = l.狀態, l.模式, l.到期日,
       meeting = CASE WHEN d.是否啟用 = 1 THEN N'OK' ELSE N'★未開通' END,
       有效金鑰數 = (SELECT COUNT(*) FROM extdata.api_key k WHERE k.client_id = c.client_id AND k.停用時間 IS NULL)
FROM extdata.api_client c
LEFT JOIN extdata.api_client_license l ON l.client_id = c.client_id
LEFT JOIN extdata.api_client_dataset d ON d.client_id = c.client_id AND d.dataset = 'meeting'
WHERE c.客戶群組 = @群組;

SELECT quota_id, 客戶群組, dataset, 期間, 計量, 上限 FROM extdata.api_quota
WHERE 客戶群組 = @群組 AND dataset = 'meeting' AND 啟用 = 'Y';

SELECT 客戶群組, cidr, 是否啟用 FROM extdata.api_client_group_ip WHERE 客戶群組 IN (@群組, 'cy') ORDER BY 客戶群組, ip_id;
GO
