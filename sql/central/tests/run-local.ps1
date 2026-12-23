# 本機從零驗證：建測試庫 → 依序跑既有中央腳本 → 快照舊版配額程序 → 跑 sql/central 新腳本兩次（冪等）→ 斷言測試。
# 只動 localhost 的 YanyueCentral_meetingtest；既有中央腳本在 ERPV2 repo 的 sql/ 根目錄（唯讀使用）。
# 用法：pwsh -File sql/central/tests/run-local.ps1 [-ErpSqlDir <ERPV2\sql>] [-KeepDb]
param(
    [string]$Server = 'localhost',
    [string]$Db = 'YanyueCentral_meetingtest',
    [string]$ErpSqlDir = (Join-Path $env:USERPROFILE 'source\repos\ERPV2\sql'),
    [switch]$KeepDb
)
$ErrorActionPreference = 'Stop'
if ($Db -notlike '*meetingtest*') { throw "只准對 *meetingtest* 測試庫執行，收到 $Db" }

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$central = Split-Path -Parent $here
$log = Join-Path $here 'run-local.log'
Remove-Item $log -ErrorAction SilentlyContinue

function Invoke-SqlFile([string]$path, [string]$database) {
    "===== $path" | Tee-Object -FilePath $log -Append | Out-Null
    # -f 65001：含中文的 UTF-8 腳本不帶這個會靜默漏建物件；-b：批次錯誤回非 0
    $out = & sqlcmd -S $Server -E -d $database -f 65001 -b -I -i $path 2>&1
    $out | Out-File -FilePath $log -Append -Encoding utf8
    if ($LASTEXITCODE -ne 0) { throw "失敗（exit $LASTEXITCODE）：$path，詳見 $log" }
    return $out
}

& sqlcmd -S $Server -E -b -Q "IF DB_ID('$Db') IS NOT NULL BEGIN ALTER DATABASE [$Db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Db]; END; CREATE DATABASE [$Db];" | Out-Null
if ($LASTEXITCODE -ne 0) { throw '建測試庫失敗' }

$existing = @(
    'extdata-central-schema-20260831.sql'
    # 抓取作業的暫存表與合併程序：20261205-001 前置檢查要求它們存在（正式庫本來就有）
    'extdata-central-stage-merge-20260831.sql'
    'extdata-central-metalprice-item-20260901.sql'
    '__seed__'
    'license-central-schema-20260905.sql'
    'license-central-rolling-20260905.sql'
    'license-central-ediid-20260911.sql'
    'license-central-nogi-companies-20260912.sql'
    'license-central-cy-registry-20260913.sql'
    'license-central-light-registry-20260918.sql'
    'extdata-central-quota-20260920.sql'
)
foreach ($f in $existing) {
    if ($f -eq '__seed__') { Invoke-SqlFile (Join-Path $here '00-seed-clients.sql') $Db | Out-Null; continue }
    Invoke-SqlFile (Join-Path $ErpSqlDir $f) $Db | Out-Null
}
Invoke-SqlFile (Join-Path $here '01-snapshot-old-quota.sql') $Db | Out-Null

$new = Get-ChildItem $central -Filter '2*.sql' | Where-Object { $_.Name -notlike '*example*' } | Sort-Object Name
foreach ($round in 1, 2) {
    foreach ($f in $new) { Invoke-SqlFile $f.FullName $Db | Out-Null }
    # Tee-Object 在 Windows PowerShell 寫 UTF-16，和 Invoke-SqlFile 的 UTF-8 混在同一檔會讀不出來，一律走 Out-File utf8。
    $msg = "第 $round 輪新腳本完成"; $msg | Out-File -FilePath $log -Append -Encoding utf8; $msg
    if ($round -eq 1) {
        # 第二輪前新增一家公司：重跑 001 不得替它指派群組（02-assert 前置項驗證仍是 NULL）
        & sqlcmd -S $Server -E -d $Db -b -I -f 65001 -Q "INSERT extdata.api_client (代號, 名稱) VALUES ('qtestnew9', N'重跑測試新公司');" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '新增 qtestnew9 失敗' }
    }
}

# 群組回填結果（供人工核對）
$grp = & sqlcmd -S $Server -E -d $Db -f 65001 -W -s '|' -Q "SET NOCOUNT ON; SELECT 代號, ISNULL(客戶群組, '(NULL)') AS 客戶群組 FROM extdata.api_client ORDER BY 客戶群組, 代號;"
$grp | Out-File -FilePath $log -Append -Encoding utf8
$grp

# 範例腳本：帶佔位參數時必須中止且不動資料；換成測試值後跑兩次
$ex = Get-ChildItem $central -Filter '*example*.sql' | Select-Object -First 1
& sqlcmd -S $Server -E -d $Db -f 65001 -b -I -i $ex.FullName 2>&1 | Out-File -FilePath $log -Append -Encoding utf8
if ($LASTEXITCODE -eq 0) { throw '範例腳本帶佔位參數時應該中止，卻成功了' }
$tmp = Join-Path $env:TEMP 'meeting-enable-example-test.sql'
(Get-Content $ex.FullName -Raw -Encoding utf8).Replace("'<客戶群組>';", "'light';") |
    Set-Content -Path $tmp -Encoding utf8
Invoke-SqlFile $tmp $Db | Out-Null
Invoke-SqlFile $tmp $Db | Out-Null
Remove-Item $tmp

$out = Invoke-SqlFile (Join-Path $here '02-assert-meeting-quota.sql') $Db
$out | Where-Object { $_ -match 'PASS|FAIL|斷言' } | ForEach-Object { $_.ToString().TrimEnd() }
$out = Invoke-SqlFile (Join-Path $here '03-assert-client-error.sql') $Db
$out | Where-Object { $_ -match 'PASS|FAIL|斷言' } | ForEach-Object { $_.ToString().TrimEnd() }

# 彙整與清除的程序會回多個結果集，SQL 斷言接不住，用排程作業的真程式驗（測試自己包交易、跑完回滾）
$env:CLIENT_ERROR_TEST_DB = "Server=$Server;Database=$Db;Integrated Security=true;TrustServerCertificate=true"
$out = & dotnet test (Join-Path $central '..\..\ExtDataApi.Tests\ExtDataApi.Tests.csproj') --filter 'FullyQualifiedName~ClientErrorDigest' -nologo 2>&1
$code = $LASTEXITCODE
Remove-Item Env:CLIENT_ERROR_TEST_DB
$out | Out-File -FilePath $log -Append -Encoding utf8
$out | Select-Object -Last 3
if ($code -ne 0) { throw "彙整測試失敗，詳見 $log" }

if (-not $KeepDb) {
    & sqlcmd -S $Server -E -Q "ALTER DATABASE [$Db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Db];" | Out-Null
}
