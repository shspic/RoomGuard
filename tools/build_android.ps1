param([ValidateSet('debug','release')][string]$Mode = 'debug')
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$values = @{
    JAVA_HOME = (Join-Path $projectRoot '.cache\sdk\jdk17')
    ANDROID_HOME = (Join-Path $projectRoot '.cache\sdk\android')
    ANDROID_SDK_ROOT = (Join-Path $projectRoot '.cache\sdk\android')
    ANDROID_USER_HOME = (Join-Path $projectRoot '.cache\android-user')
    GRADLE_USER_HOME = (Join-Path $projectRoot '.cache\gradle')
}
$previous = @{}
& python -X utf8 (Join-Path $PSScriptRoot 'bootstrap_flutter_maven.py')
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
foreach ($key in $values.Keys) {
    $previous[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    [Environment]::SetEnvironmentVariable($key, $values[$key], 'Process')
}
Push-Location (Join-Path $projectRoot 'apps\mobile')
try {
    & (Join-Path $PSScriptRoot 'flutter-local.ps1') -FlutterArguments @('build','apk',"--$Mode",'--target-platform','android-arm64','--target','lib/android_main.dart')
    $buildCode = $LASTEXITCODE
} finally {
    Pop-Location
    foreach ($key in $previous.Keys) { [Environment]::SetEnvironmentVariable($key, $previous[$key], 'Process') }
}
exit $buildCode
