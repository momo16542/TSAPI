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
    "第 $round 輪新腳本完成" | Tee-Object -FilePath $log -Append
}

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

if (-not $KeepDb) {
    & sqlcmd -S $Server -E -Q "ALTER DATABASE [$Db] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$Db];" | Out-Null
}
