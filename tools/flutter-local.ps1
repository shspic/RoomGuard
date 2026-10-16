param([Parameter(Mandatory=$true)][string[]]$FlutterArguments)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$sdkPath = Join-Path $projectRoot '.cache\sdk\flutter'
$dartPath = Join-Path $sdkPath 'bin\cache\dart-sdk\bin\dart.exe'
$snapshotPath = Join-Path $sdkPath 'bin\cache\flutter_tools.snapshot'
if (!(Test-Path -LiteralPath $dartPath) -or !(Test-Path -LiteralPath $snapshotPath)) {
    throw '缺少项目隔离 Flutter SDK，请按移动构建说明准备已锁定版本'
}
$values = @{
    CI = 'true'
    FLUTTER_SUPPRESS_ANALYTICS = 'true'
    DART_SUPPRESS_ANALYTICS = 'true'
    PUB_CACHE = (Join-Path $projectRoot '.cache\pub')
    TEMP = (Join-Path $projectRoot '.cache\tmp')
    TMP = (Join-Path $projectRoot '.cache\tmp')
}
$previous = @{}
foreach ($key in $values.Keys) {
    $previous[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    [Environment]::SetEnvironmentVariable($key, $values[$key], 'Process')
}
try {
    & $dartPath $snapshotPath --suppress-analytics @FlutterArguments
    $toolCode = $LASTEXITCODE
} finally {
    foreach ($key in $previous.Keys) {
        [Environment]::SetEnvironmentVariable($key, $previous[$key], 'Process')
    }
}
exit $toolCode
