/*============================================================================
  會議紀錄 Worker（meeting.yanyue.app）的中央身分：api_client 代號 meetingworker

  【為什麼】
    POST /v1/meeting/usage 只收 Worker 的回報。Worker 用自己的金鑰（x-api-key），
    和任何客戶的金鑰分開：撤銷或輪換 Worker 金鑰不影響客戶，客戶金鑰也打不進用量端點。

  【本檔做什麼】只建 api_client 一列（代號 meetingworker），**不發金鑰**。冪等。
    客戶群組設成 'meetingworker'（獨立一群），不開通任何 dataset：
    這把金鑰拿去打 /v1/meeting/token 會因為沒開通 meeting 被擋。

  【金鑰怎麼發（明文絕不進 repo、不進 DB、不貼在對話或工單裡）】
    1. 在自己的電腦用密碼學亂數產生 48 bytes 金鑰（PowerShell）：
         $b = [byte[]]::new(48); [Security.Cryptography.RandomNumberGenerator]::Fill($b)
         $key = [Convert]::ToBase64String($b).Replace('+','-').Replace('/','_').TrimEnd('=')
    2. 連中央庫只存雜湊：
         EXEC extdata.usp_api_key_issue @client_代號 = 'meetingworker', @api_key = N'<剛產生的金鑰>',
              @備註 = N'meeting.yanyue.app Worker';
       （usp_api_key_issue 只存 SHA2_256 雜湊與前 8 碼，明文不落地。）
       用 SSMS 執行時不要存檔；執行完關掉查詢視窗。
    3. 把同一把金鑰設成 Worker 的 secret（wrangler secret put <名稱>），之後本機變數清掉：
         Remove-Variable key, b
    4. 輪換：先發第二把（同時兩把有效）、Worker 換新、再對舊的 key_id 設 停用時間。

  【前置】20261204-001 已跑過。sqlcmd 帶 -f 65001。
============================================================================*/
SET NOCOUNT ON;
GO

IF NOT EXISTS (SELECT 1 FROM extdata.api_client WHERE 代號 = 'meetingworker')
BEGIN
    INSERT extdata.api_client (代號, 名稱, 是否啟用, 備註, 客戶群組)
    VALUES ('meetingworker', N'會議紀錄 Worker（meeting.yanyue.app）', 1,
            N'只用於 POST /v1/meeting/usage；不開通任何 dataset', 'meetingworker');
    PRINT N'  [新增] api_client meetingworker';
END
ELSE PRINT N'  [跳過] api_client meetingworker 已存在';
GO

SELECT 檢查 = N'meetingworker 存在且啟用',
       結果 = CASE WHEN EXISTS (SELECT 1 FROM extdata.api_client WHERE 代號 = 'meetingworker' AND 是否啟用 = 1)
                   THEN N'OK' ELSE N'★缺' END
UNION ALL
SELECT N'meetingworker 未開通任何 dataset',
       CASE WHEN NOT EXISTS (SELECT 1 FROM extdata.api_client_dataset d
                              JOIN extdata.api_client c ON c.client_id = d.client_id
                             WHERE c.代號 = 'meetingworker' AND d.是否啟用 = 1)
            THEN N'OK' ELSE N'★有開通，請確認' END
UNION ALL
SELECT N'meetingworker 有效金鑰把數（0＝尚未發，請照檔頭步驟發）',
       CONVERT(nvarchar(10), (SELECT COUNT(*) FROM extdata.api_key k
                               JOIN extdata.api_client c ON c.client_id = k.client_id
                              WHERE c.代號 = 'meetingworker' AND k.停用時間 IS NULL
                                AND (k.失效時間 IS NULL OR k.失效時間 > SYSUTCDATETIME())));
GO
