<#
    ExtDataJob 部署（2026-09-01）

    造映像 → 推 Docker Hub → 建立/更新 Container Apps Job（排程）。可重跑。

    **不需要安裝 Docker**：用 .NET SDK 內建的容器發佈（csproj 裡的 EnableSdkContainerSupport）。
    推送憑證讀 ~/.docker/config.json——沒有 Docker 也可以只放這個檔，本腳本會在
    環境變數 DOCKERHUB_TOKEN 有值時自動幫你生成（token 只寫進檔案，不會印出來）。

    為什麼不像 BotRateJob 那樣走 GitHub Actions：
      本 job 用相對路徑引用 ERPV2（Azure DevOps 私有 repo）的四個共用專案，
      CI 要建置就得先有那個 repo 的存取權杖。改成在開發機建置推送，少一份長期憑證。
      將來要接 CI，就在 workflow 裡加一個 Azure DevOps PAT 的 secret 並 clone ERPV2。

    用法：
      $env:DOCKERHUB_TOKEN = "<Docker Hub 存取權杖，需 Read & Write>"
      .\deploy.ps1                # 造映像＋推送＋建立/更新 job
      .\deploy.ps1 -SkipPush      # 只更新 job 設定，不重造映像
      .\deploy.ps1 -RunNow        # 部署完立刻手動觸發一次
#>
[CmdletBinding()]
param(
    [switch]$SkipPush,
    [switch]$RunNow,
    [string]$DockerHubUser = 'momo16542',
    # 一律指定訂閱，不靠 az 的預設訂閱（這台的預設常是別的訂閱，會跑去那邊建一個新的 job）
    [string]$Subscription  = '7cff9333-1456-4935-bfcf-13db5f0ff4b7',   # 2026-11-06 起 CSP 訂閱（原 tworkerp 0d48a058 已搬空）
    [string]$ResourceGroup = 'Yanyue',
    [string]$Environment   = 'yanyue-aca-env',
    [string]$JobName       = 'extdata-job',
    # 每天台北 09:00（cron 為 UTC）。行情是每日報價、且沒有歷史可回補，
    # 少跑一天就永遠少一天，所以排每日；公會資料每月才更新一次，
    # 本期已抓過會回報 Skipped 走既有檔案，不會重複下載。
    [string]$Cron          = '0 1 * * *'
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$identityName = 'extdata-job-identity'
# client id 與資源 id 每次向 Azure 查，不寫死：變更目錄、搬訂閱後受控識別會重建，舊的 id 就失效了
$identity = az identity show --subscription $Subscription -g $ResourceGroup -n $identityName --query "{clientId:clientId, id:id}" -o json 2>$null | ConvertFrom-Json
if (-not $identity) { throw "找不到受控識別 $identityName（az 登入的帳號、訂閱對不對？）" }
$identityClientId = $identity.clientId
$identityResourceId = $identity.id

# 映像標籤用 git sha，才知道線上跑的是哪一版（同 botrate-job 的慣例）。
# **兩個 repo 都要帶**：映像內容同時取決於 TSAPI（job 本體）與 ERPV2（四個共用專案），
# 只用 TSAPI 的 sha 的話，改了 ERPV2 而 TSAPI 沒動就會推出同名但內容不同的映像。
$shaJob  = (git rev-parse --short=12 HEAD).Trim()
$shaCore = (git -C "$PSScriptRoot\..\..\..\ERPV2" rev-parse --short=12 HEAD).Trim()
$sha = "$shaJob-$shaCore"
$image = "docker.io/$DockerHubUser/extdatajob:$sha"

if (-not $SkipPush) {
    # ── Docker Hub 憑證：SDK 容器發佈讀 ~/.docker/config.json ──────────────
    $cfgDir = Join-Path $env:USERPROFILE '.docker'
    $cfgFile = Join-Path $cfgDir 'config.json'
    # 憑證放 Windows 認證管理員（credsStore=wincred），config.json 不留明文：
    # config.json 的 auth 欄只是 base64，檔案外洩就等於推送權限外洩。
    if ($env:DOCKERHUB_TOKEN) {
        $helper = (Get-Command docker-credential-wincred -ErrorAction SilentlyContinue).Source
        if (-not $helper) { throw "找不到 docker-credential-wincred（Docker Desktop 附帶），無法安全保存 Docker Hub 憑證。" }
        @{ ServerURL = 'https://index.docker.io/v1/'; Username = $DockerHubUser; Secret = $env:DOCKERHUB_TOKEN } |
            ConvertTo-Json -Compress | & $helper store
        if ($LASTEXITCODE -ne 0) { throw "Docker Hub 憑證存入認證管理員失敗" }
        if (-not (Test-Path $cfgDir)) { New-Item -ItemType Directory -Path $cfgDir | Out-Null }
        $cfg = if (Test-Path $cfgFile) { Get-Content $cfgFile -Raw | ConvertFrom-Json } else { [pscustomobject]@{} }
        $cfg | Add-Member -NotePropertyName credsStore -NotePropertyValue 'wincred' -Force
        $cfg | Add-Member -NotePropertyName auths -NotePropertyValue ([pscustomobject]@{ 'https://index.docker.io/v1/' = [pscustomobject]@{} }) -Force
        [IO.File]::WriteAllText($cfgFile, ($cfg | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
        Write-Host "已將 Docker Hub 憑證存入 Windows 認證管理員" -ForegroundColor DarkGray
    }
    elseif (-not (Test-Path $cfgFile)) {
        throw "找不到 $cfgFile，且環境變數 DOCKERHUB_TOKEN 未設定——無法推送映像。"
    }
    if ((Test-Path $cfgFile) -and ((Get-Content $cfgFile -Raw) -match '"auth"\s*:')) {
        throw "$cfgFile 含明文 auth；請改用 DOCKERHUB_TOKEN 重跑，讓本腳本把憑證存進認證管理員。"
    }

    Write-Host "造映像並推送 $image ..." -ForegroundColor Cyan
    dotnet publish -c Release -t:PublishContainer -p:ContainerImageTag=$sha -nologo -v:m
    if ($LASTEXITCODE -ne 0) { throw "映像建置／推送失敗" }
}

# ── 以摘要碼（sha256）指定映像，不用標籤 ─────────────────────────────────
# 標籤可以被重新推送成別的內容；job 若照標籤拉，Docker Hub 帳號或推送憑證一旦外洩，
# 對方推一個同名映像，下次排程就會以 extdata-job-identity 的身分執行。摘要碼綁定內容，換不掉。
function Get-ImageDigest([string]$repo, [string]$tag) {
    $tok = (Invoke-RestMethod "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull").token
    $accept = 'application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, ' +
              'application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'
    $resp = Invoke-WebRequest -UseBasicParsing -Method Head "https://registry-1.docker.io/v2/$repo/manifests/$tag" `
                -Headers @{ Authorization = "Bearer $tok"; Accept = $accept }
    $d = [string]$resp.Headers['Docker-Content-Digest']
    if ($d -notmatch '^sha256:[0-9a-f]{64}$') { throw "取不到 ${repo}:$tag 的摘要碼（回應：$d）" }
    $d
}
$digest = Get-ImageDigest "$DockerHubUser/extdatajob" $sha
$image = "docker.io/$DockerHubUser/extdatajob@$digest"
Write-Host "以摘要碼部署：$image（標籤 $sha）" -ForegroundColor Cyan

# ── Container Apps Job：不存在就建立，存在就更新 ──────────────────────────
# PowerShell 5.1 的兩個地雷，都會讓 az 根本沒被呼叫或誤判失敗：
#   1. 原生命令的 stderr 會包成 ErrorRecord，配上 ErrorActionPreference='Stop'
#      就算 az 回 exit 0 也會中止（containerapp 擴充每次都印一行 WARNING）。
#   2. 參數若逐個傳給函式，`-o` 會被當成 -OutVariable/-OutBuffer 的縮寫而報 ambiguous。
# 所以：自己看 $LASTEXITCODE，且參數整包當**陣列**傳，PowerShell 不去解析裡面的內容。
$ErrorActionPreference = 'Continue'
function Invoke-Az([string[]]$AzArgs) {
    $out = & az @AzArgs --subscription $Subscription 2>&1
    $clean = $out | Where-Object { "$_" -notmatch '^WARNING' }
    if ($LASTEXITCODE -ne 0) {
        $clean | ForEach-Object { Write-Host $_ }
        throw "az $($AzArgs -join ' ') 失敗（exit $LASTEXITCODE）"
    }
    $clean
}

$envVars = @(
    "CENTRAL_SQL_SERVER=yyerp.database.windows.net"
    "CENTRAL_SQL_DATABASE=YanyueCentral"
    # 使用者指派的受控識別要靠這個變數指定是哪一個，缺了就取不到 SQL 權杖
    "AZURE_CLIENT_ID=$identityClientId"
    # 容器檔案系統是暫時的，原始檔落地在這裡即可（下一次執行會重抓或走 Skipped）
    "EXTDATA_ROOT=/tmp/extdata"
    "KEY_VAULT_URL=https://yanyuekeyvault.vault.azure.net/"
    "TELEGRAM_CHAT_ID=-1003784964525"
)

& az containerapp job show --subscription $Subscription -g $ResourceGroup -n $JobName -o none 2>&1 | Out-Null
$found = ($LASTEXITCODE -eq 0)

if (-not $found) {
    Write-Host "建立 job $JobName（cron $Cron，UTC）..." -ForegroundColor Cyan
    Invoke-Az (@(
        'containerapp', 'job', 'create',
        '-g', $ResourceGroup, '-n', $JobName, '--environment', $Environment,
        '--trigger-type', 'Schedule', '--cron-expression', $Cron,
        '--replica-timeout', '1800', '--replica-retry-limit', '1',
        '--parallelism', '1', '--replica-completion-count', '1',
        '--image', $image, '--cpu', '0.5', '--memory', '1Gi',
        '--mi-user-assigned', $identityResourceId,
        '--env-vars') + $envVars + @('-o', 'none'))
}
else {
    Write-Host "更新 job $JobName ..." -ForegroundColor Cyan
    Invoke-Az (@(
        'containerapp', 'job', 'update',
        '-g', $ResourceGroup, '-n', $JobName,
        '--image', $image, '--cron-expression', $Cron,
        '--replica-timeout', '1800',
        '--set-env-vars') + $envVars + @('-o', 'none'))
}

# 沒設就不會通知、也不會推進彙整時間點，而且從沒回報過的工作 JobWatch 不算逾期，等於完全安靜
$envNames = Invoke-Az @('containerapp', 'job', 'show', '-g', $ResourceGroup, '-n', $JobName, '--query', 'properties.template.containers[0].env[].name', '-o', 'tsv')
if ($envNames -notcontains 'JOBWATCH_URL_CLIENT_ERROR') { Write-Warning '還沒設定 JOBWATCH_URL_CLIENT_ERROR：客戶端錯誤彙整不會通知（見 README）' }

Write-Host "`n目前設定：" -ForegroundColor Green
Invoke-Az @(
    'containerapp', 'job', 'show', '-g', $ResourceGroup, '-n', $JobName,
    '--query', '{name:name, cron:properties.configuration.scheduleTriggerConfig.cronExpression, timeout:properties.configuration.replicaTimeout, image:properties.template.containers[0].image}',
    '-o', 'yaml')

if ($RunNow) {
    Write-Host "`n手動觸發一次..." -ForegroundColor Cyan
    Invoke-Az @('containerapp', 'job', 'start', '-g', $ResourceGroup, '-n', $JobName, '-o', 'none')
    Write-Host "已送出。看執行狀況：" -ForegroundColor Green
    Write-Host "  az containerapp job execution list -g $ResourceGroup -n $JobName -o table"
}
