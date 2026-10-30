param([string]$PrivateUrl = '')
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$python = Join-Path $projectRoot '.venv\Scripts\python.exe'
if (!(Test-Path -LiteralPath $python)) { throw '请先按 README 安装项目 Python 依赖' }
if (!(Test-Path -LiteralPath (Join-Path $projectRoot 'apps\web\dist\index.html'))) { throw '请先在 apps\web 执行 npm ci 和 npm run build' }
if ($PrivateUrl) {
    $uri = [uri]$PrivateUrl
    if ($uri.Scheme -ne 'https' -or !$uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') { throw '请传入无子路径的私网 HTTPS 地址' }
    $env:ROOMGUARD_PERSONAL_HTTPS = '1'
    $env:ROOMGUARD_TRUSTED_ORIGINS = $PrivateUrl.TrimEnd('/')
} else {
    $env:ROOMGUARD_PERSONAL_HTTPS = '0'
    $env:ROOMGUARD_TRUSTED_ORIGINS = 'http://127.0.0.1:8000,http://localhost:8000'
}
$env:PYTHONPATH = Join-Path $projectRoot 'services\api'
Push-Location $projectRoot
try {
    Write-Host 'RoomGuard 只监听 127.0.0.1:8000。按 Ctrl+C 停止这个服务。'
    if ($PrivateUrl) { Write-Host ('手机和电脑使用 ' + $PrivateUrl + '，Tailscale Serve 需由本人启用。') }
    & $python -m uvicorn roomguard.main:create_app --factory --host 127.0.0.1 --port 8000 --workers 1 --proxy-headers --forwarded-allow-ips 127.0.0.1
} finally { Pop-Location }
