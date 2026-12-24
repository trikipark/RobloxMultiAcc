$ErrorActionPreference = 'Stop'
$exe = Join-Path $env:ProgramFiles 'AutoHotkey\v2\AutoHotkey64.exe'
if (!(Test-Path -LiteralPath $exe)) { throw 'Install 64-bit AutoHotkey v2 first.' }
& $exe /ErrorStdOut /Validate "$PSScriptRoot\..\BossRush.ahk" | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'Worker validation failed' }
& $exe /ErrorStdOut "$PSScriptRoot\Test-Food.ahk" | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'Auto Feed replay failed' }
