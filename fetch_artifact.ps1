param(
    [Parameter(Mandatory=$true)][string]$RunId,
    [string]$OutDir = "."
)

$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$tokenPath = Join-Path $env:USERPROFILE ".workbuddy\pla\token"
if (-not (Test-Path $tokenPath)) {
    Write-Error "缺少 token 文件: $tokenPath"
    exit 1
}
$tok = (Get-Content -Path $tokenPath -Raw).Trim()
$headers = @{ "User-Agent"="PLA-fetch"; "Authorization"="Bearer $tok" }

$apiBase = "https://api.github.com/repos/Roxy99999/ParallelLaunchAnimation/actions/runs/$RunId"

$run = Invoke-RestMethod -Uri $apiBase -Headers $headers
if ($run.status -ne "completed" -or $run.conclusion -ne "success") {
    Write-Error "构建未成功: status=$($run.status) conclusion=$($run.conclusion)"
    exit 1
}
Write-Output "BUILD OK: $($run.html_url)"

$art = Invoke-RestMethod -Uri "$apiBase/artifacts" -Headers $headers
$a = $art.artifacts | Where-Object { $_.name -like "*rootless*" } | Select-Object -First 1
if (-not $a) {
    Write-Error "未找到 rootless artifact"
    exit 1
}
Write-Output "ARTIFACT: $($a.name) id=$($a.id) size=$($a.size)"

$zipPath = Join-Path $OutDir "pla_artifact_$RunId.zip"
$dl = Invoke-WebRequest -Uri $a.archive_download_url -Headers $headers -OutFile $zipPath -PassThru
Write-Output "DOWNLOADED: $zipPath ($((Get-Item $zipPath).Length) bytes)"

$extractDir = Join-Path $OutDir "pla_extract_$RunId"
if (Test-Path $extractDir) { Remove-Item -Recurse -Force $extractDir }
Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

$deb = Get-ChildItem -Path $extractDir -Recurse -Filter "*.deb" | Select-Object -First 1
if (-not $deb) {
    Write-Error "zip 内未找到 deb"
    exit 1
}
$finalName = "ParallelLaunchAnimation_5.0_rootless.deb"
$finalPath = Join-Path $OutDir $finalName
Copy-Item -Path $deb.FullName -Destination $finalPath -Force
Write-Output "DEB: $finalPath ($((Get-Item $finalPath).Length) bytes)"

Remove-Item -Force $zipPath
Remove-Item -Recurse -Force $extractDir
