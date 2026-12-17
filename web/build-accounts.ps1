$ErrorActionPreference = 'Stop'
Push-Location -LiteralPath $PSScriptRoot
try {
    & '.\node_modules\.bin\tsc.cmd' --noEmit
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
    & '.\node_modules\.bin\esbuild.cmd' src/accounts/main.tsx --bundle --minify --legal-comments=linked --charset=utf8 --target=es2020 --outfile=build/accounts.js
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
} finally {
    Pop-Location
}
