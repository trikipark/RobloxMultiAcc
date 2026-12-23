$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\AutoUpdate.ps1"

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("TestAutoUpdate-" + [guid]::NewGuid().ToString('N'))
try {
    $src = Join-Path $tmp 'src'
    $dst = Join-Path $tmp 'dst'
    New-Item -ItemType Directory -Path (Join-Path $src 'tests') -Force | Out-Null
    New-Item -ItemType Directory -Path $dst -Force | Out-Null

    # Populate source (simulated GitHub archive)
    Set-Content -Path (Join-Path $src 'MultiRoblox.ps1') -Value '# new version' -Encoding UTF8
    Set-Content -Path (Join-Path $src 'Raids.ahk') -Value '; new raids' -Encoding UTF8
    Set-Content -Path (Join-Path $src 'config.json') -Value '{"overwrite":true}' -Encoding UTF8
    Set-Content -Path (Join-Path $src 'tests\Test-Raids.ahk') -Value '; new test' -Encoding UTF8

    # Populate destination (user's live folder)
    Set-Content -Path (Join-Path $dst 'MultiRoblox.ps1') -Value '# old version' -Encoding UTF8
    Set-Content -Path (Join-Path $dst 'config.json') -Value '{"Accounts":[{"Name":"KeepMe"}]}' -Encoding UTF8
    Set-Content -Path (Join-Path $dst 'error.log') -Value 'keep log' -Encoding UTF8

    Copy-UpdateTree $src $dst

    if ((Get-Content (Join-Path $dst 'MultiRoblox.ps1') -Raw).Trim() -ne '# new version') { throw 'MultiRoblox.ps1 was not updated' }
    if ((Get-Content (Join-Path $dst 'Raids.ahk') -Raw).Trim() -ne '; new raids') { throw 'Raids.ahk was not copied' }
    if ((Get-Content (Join-Path $dst 'tests\Test-Raids.ahk') -Raw).Trim() -ne '; new test') { throw 'tests subfolder was not updated' }
    if ((Get-Content (Join-Path $dst 'config.json') -Raw).Trim() -ne '{"Accounts":[{"Name":"KeepMe"}]}') { throw 'config.json was overwritten!' }
    if ((Get-Content (Join-Path $dst 'error.log') -Raw).Trim() -ne 'keep log') { throw 'error.log was overwritten!' }

    # Version read/write check
    $sha = 'a' * 40
    Set-Content -Path (Get-LocalVersionPath $dst) -Value $sha -NoNewline -Encoding ASCII
    if ((Get-LocalVersion $dst) -ne $sha) { throw 'Get-LocalVersion failed' }

    # Reject invalid archive missing MultiRoblox.ps1
    $bad = Join-Path $tmp 'bad'
    New-Item -ItemType Directory -Path $bad -Force | Out-Null
    $threw = $false
    try { Copy-UpdateTree $bad $dst } catch { $threw = $true }
    if (!$threw) { throw 'Expected Copy-UpdateTree to reject archive without MultiRoblox.ps1' }

    Write-Host 'AutoUpdate checks passed'
} finally {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
