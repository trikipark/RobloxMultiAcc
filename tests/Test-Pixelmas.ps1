$ErrorActionPreference = 'Stop'
$exe = Join-Path $env:ProgramFiles 'AutoHotkey\v2\AutoHotkey64.exe'
if (!(Test-Path -LiteralPath $exe)) { throw 'Install 64-bit AutoHotkey v2 first.' }
& $exe /ErrorStdOut /Validate "$PSScriptRoot\..\BossRush.ahk" | Out-Host
if ($LASTEXITCODE -ne 0) { throw 'Worker validation failed' }
# A tiled, a tall (two clients) and a maximized window, side by side because the retries wait in real time.
# Each size runs in two halves.
$jobs = foreach ($size in '928x599', '944x1001', '1904x1001') { foreach ($part in 1, 2) {
    Start-Job -ArgumentList $exe, "$PSScriptRoot\Test-Pixelmas.ahk", $size, $part { param($exe, $file, $size, $part) & $exe /ErrorStdOut $file $size $part | ForEach-Object { "$_" }; if ($LASTEXITCODE) { throw "Pixelmas replay failed at $size, part $part" } }
} }
$jobs | Receive-Job -Wait -AutoRemoveJob
