/*============================================================================
  範例：替某個客戶群組開通會議紀錄企業模式（參數化，照抄改參數再跑）

  【做三件事】
    1. 群組內每家公司開通 dataset 'meeting'（api_client_dataset）——YYAPI 發權杖時逐家公司檢查。
    2. 設定群組每月額度（api_quota：客戶群組＝@群組、dataset 'meeting'、期間 M、計量 ROW、上限＝秒數）。
       已有同群組的每月 ROW 規則就改上限，不重複新增。
    3. 加 IP 白名單（api_client_group_ip）；@白名單 以逗號分隔，IPv4 與 IPv6 前綴都要填
       （WebView2 連 Cloudflare 可能走 IPv6、ERP 連 YYAPI 走 IPv4，兩邊各查一次）。
       已存在的 CIDR 會重新啟用；不在清單裡的既有 CIDR 不會被刪或停用（要停用請另外 UPDATE 是否啟用 = 0）。

  【怎麼用】改下面「參數」三行再跑。@群組 留著預設佔位字樣會直接中止，不會動到任何資料。
    範例值請換成真的：203.0.113.0/24、2001:db8::/32 是 RFC 5737／3849 的文件專用位址，不是任何客戶的 IP。
    之後群組新增公司時，重跑本檔（同參數）即可替新公司開通 dataset。

  【不做】不發任何金鑰（ERP 用帳套既有的 LICENSE_APIKEY，對應 api_key）。

  【前置】20261204-001、20261204-002 已跑過。sqlcmd 帶 -f 65001。
============================================================================*/
SET NOCOUNT ON;
SET XACT_ABORT ON;

------------------------------------------------------------------ 參數
DECLARE @群組     varchar(30)    = '<客戶群組>';                         -- 例 'cy'
DECLARE @月秒數   decimal(18,4)  = 36000;                                -- 例 10 小時
DECLARE @白名單   nvarchar(2000) = N'203.0.113.0/24,2001:db8::/32';       -- 換成真實 IP
------------------------------------------------------------------

IF @群組 = '<客戶群組>' OR NULLIF(LTRIM(RTRIM(@群組)), '') IS NULL
BEGIN
    RAISERROR(N'請先把 @群組 改成真實的客戶群組代號再跑（本次未做任何變更）', 16, 1);
    RETURN;
END
IF NOT EXISTS (SELECT 1 FROM extdata.api_client WHERE 客戶群組 = @群組 AND 是否啟用 = 1)
BEGIN
    RAISERROR(N'客戶群組 %s 底下沒有啟用中的公司（本次未做任何變更）', 16, 1, @群組);
    RETURN;
END
IF @月秒數 IS NULL OR @月秒數 <= 0
BEGIN
    RAISERROR(N'@月秒數 必須大於 0（本次未做任何變更）', 16, 1);
    RETURN;
END

BEGIN TRAN;

-- 1. dataset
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

-- 2. 每月額度
DECLARE @quota_id int = (SELECT MAX(quota_id) FROM extdata.api_quota
                          WHERE 客戶群組 = @群組 AND client_id IS NULL AND dataset = 'meeting'
                            AND provider IS NULL AND 期間 = 'M' AND 計量 = 'ROW' AND 啟用 = 'Y');
IF @quota_id IS NULL
BEGIN
    INSERT extdata.api_quota (client_id, 客戶群組, dataset, provider, 期間, 計量, 上限, 警告百分比, 超額處理, 備註)
    VALUES (NULL, @群組, 'meeting', NULL, 'M', 'ROW', @月秒數, 80, 'BLOCK', N'會議紀錄企業模式：群組每月秒數');
    PRINT N'  [額度] 新增群組每月 ' + CONVERT(varchar(30), @月秒數) + N' 秒';
END
ELSE
BEGIN
    UPDATE extdata.api_quota SET 上限 = @月秒數 WHERE quota_id = @quota_id AND 上限 <> @月秒數;
    PRINT N'  [額度] 既有規則 quota_id=' + CONVERT(varchar(10), @quota_id) + N'，上限改為 ' + CONVERT(varchar(30), @月秒數)
        + N'（影響 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 列）';
END

-- 3. IP 白名單
DECLARE @ip TABLE (cidr varchar(50) PRIMARY KEY);
INSERT @ip (cidr)
SELECT DISTINCT LTRIM(RTRIM(CONVERT(varchar(50), value)))
FROM STRING_SPLIT(@白名單, N',')
WHERE LTRIM(RTRIM(value)) <> N'';

INSERT extdata.api_client_group_ip (客戶群組, cidr, 是否啟用, 備註)
SELECT @群組, i.cidr, 1, N'會議紀錄企業模式'
FROM @ip i
WHERE NOT EXISTS (SELECT 1 FROM extdata.api_client_group_ip g WHERE g.客戶群組 = @群組 AND g.cidr = i.cidr);
PRINT N'  [白名單] 新增 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 筆';

UPDATE g SET 是否啟用 = 1
FROM extdata.api_client_group_ip g JOIN @ip i ON i.cidr = g.cidr
WHERE g.客戶群組 = @群組 AND g.是否啟用 = 0;
PRINT N'  [白名單] 重新啟用 ' + CONVERT(varchar(10), @@ROWCOUNT) + N' 筆';

COMMIT TRAN;

-- 驗收
SELECT 公司 = c.代號, c.客戶群組, 已開通meeting = CASE WHEN d.是否啟用 = 1 THEN N'OK' ELSE N'★未開通' END
FROM extdata.api_client c
LEFT JOIN extdata.api_client_dataset d ON d.client_id = c.client_id AND d.dataset = 'meeting'
WHERE c.客戶群組 = @群組 AND c.是否啟用 = 1;

SELECT quota_id, 客戶群組, dataset, 期間, 計量, 上限 FROM extdata.api_quota
WHERE 客戶群組 = @群組 AND dataset = 'meeting' AND 啟用 = 'Y';

SELECT cidr, 是否啟用 FROM extdata.api_client_group_ip WHERE 客戶群組 = @群組 ORDER BY ip_id;
GO
