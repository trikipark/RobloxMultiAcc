# Auto-update from GitHub main branch (works for both ZIP downloads and git clones).
$script:UpdateRepo     = 'trikipark/RobloxMultiAcc'
$script:UpdateBranch   = 'main'
$script:UpdateInterval = 300   # seconds between checks
$script:UpdateState    = @{ NextCheck = [datetime]::MinValue; Job = $null; Handle = $null; Mode = ''; PendingSha = $null; AvailableSha = $null; AvailableMsg = ''; NotifiedSha = $null; ManualInstall = $false }
$script:UpdatingRestart = $false

function Get-LocalVersionPath($root) { Join-Path $root '.version' }

function Get-LocalVersion($root) {
    $vp = Get-LocalVersionPath $root
    if (Test-Path -LiteralPath $vp) {
        $v = "$(Get-Content -LiteralPath $vp -Raw -ErrorAction SilentlyContinue)".Trim()
        if ($v -match '^[0-9a-f]{40}$') { return $v }
    }
    if (Test-Path -LiteralPath (Join-Path $root '.git')) {
        try {
            $sha = (& git -C $root rev-parse HEAD 2>$null | Out-String).Trim()
            if ($sha -match '^[0-9a-f]{40}$') { return $sha }
        } catch {}
    }
    return $null
}

function Copy-UpdateTree($sourceRoot, $targetRoot) {
    if (!(Test-Path -LiteralPath (Join-Path $sourceRoot 'MultiRoblox.ps1'))) {
        throw 'Downloaded archive is missing MultiRoblox.ps1'
    }
    $skip = @('config.json', 'error.log', '.version')
    Get-ChildItem -LiteralPath $sourceRoot -Force | ForEach-Object {
        if ($_.Name -eq '.git' -or $skip -contains $_.Name) { return }
        $dest = Join-Path $targetRoot $_.Name
        if ($_.PSIsContainer) {
            Copy-Item -LiteralPath $_.FullName -Destination $targetRoot -Recurse -Force
        } else {
            Copy-Item -LiteralPath $_.FullName -Destination $dest -Force
        }
    }
}

function Start-UpdateCheckJob {
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($repo, $branch)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $url = "https://api.github.com/repos/$repo/commits/$branch"
            $r = Invoke-RestMethod -Uri $url -Headers @{ 'User-Agent' = 'MultiRobloxManager' } -TimeoutSec 8 -ErrorAction Stop
            if ($r -and $r.sha -match '^[0-9a-f]{40}$') {
                $msg = (($r.commit.message -split "`n")[0]).Trim()
                return @{ Ok = $true; Sha = [string]$r.sha; Message = $msg }
            }
            return @{ Ok = $false; Error = 'Invalid response from GitHub' }
        } catch {
            return @{ Ok = $false; Error = $_.Exception.Message }
        }
    }).AddArgument($script:UpdateRepo).AddArgument($script:UpdateBranch)
    $script:UpdateState.Job    = $ps
    $script:UpdateState.Handle = $ps.BeginInvoke()
    $script:UpdateState.Mode   = 'check'
}

function Start-UpdateDownloadJob($targetRoot, $sha) {
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($repo, $branch, $targetRoot, $sha)
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ("MultiRobloxUpdate-" + [guid]::NewGuid().ToString('N'))
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            New-Item -ItemType Directory -Path $tmp -Force | Out-Null
            $zip = Join-Path $tmp 'main.zip'
            $url = "https://github.com/$repo/archive/$sha.zip"   # exactly the version that was offered, even if a newer one lands meanwhile
            Invoke-WebRequest -Uri $url -OutFile $zip -Headers @{ 'User-Agent' = 'MultiRobloxManager' } -TimeoutSec 30 -UseBasicParsing -ErrorAction Stop
            $ext = Join-Path $tmp 'src'
            Expand-Archive -LiteralPath $zip -DestinationPath $ext -Force
            $inner = Get-ChildItem -LiteralPath $ext -Directory | Select-Object -First 1
            if (!$inner -or !(Test-Path -LiteralPath (Join-Path $inner.FullName 'MultiRoblox.ps1'))) {
                throw 'Downloaded archive is missing MultiRoblox.ps1'
            }
            $skip = @('config.json', 'error.log', '.version')
            Get-ChildItem -LiteralPath $inner.FullName -Force | ForEach-Object {
                if ($_.Name -eq '.git' -or $skip -contains $_.Name) { return }
                if ($_.PSIsContainer) {
                    Copy-Item -LiteralPath $_.FullName -Destination $targetRoot -Recurse -Force
                } else {
                    Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $targetRoot $_.Name) -Force
                }
            }
            Set-Content -LiteralPath (Join-Path $targetRoot '.version') -Value $sha -NoNewline -Encoding ASCII
            return @{ Ok = $true; Sha = $sha }
        } catch {
            return @{ Ok = $false; Error = $_.Exception.Message }
        } finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }).AddArgument($script:UpdateRepo).AddArgument($script:UpdateBranch).AddArgument($targetRoot).AddArgument($sha)
    $script:UpdateState.Job    = $ps
    $script:UpdateState.Handle = $ps.BeginInvoke()
    $script:UpdateState.Mode   = 'download'
}

function Stop-UpdateJob {
    if ($script:UpdateState.Job) {
        try { $script:UpdateState.Job.Dispose() } catch {}
    }
    $script:UpdateState.Job    = $null
    $script:UpdateState.Handle = $null
    $script:UpdateState.Mode   = ''
}

function Restart-ManagerAfterUpdate($root) {
    $script:UpdatingRestart = $true
    $script:Boss.Abort = $true
    if ($script:recTimer) { $script:recTimer.Stop() }
    if ($script:timer) { $script:timer.Stop() }
    if (Get-Command Stop-ElementalWatch -ErrorAction SilentlyContinue) { Stop-ElementalWatch }
    Save-Config
    Disable-Lock
    $argsList = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$(Join-Path $root 'MultiRoblox.ps1')`"")
    if ($script:form -and $script:form.WindowState -eq 'Minimized') { $argsList += '-Minimized' }
    Start-Process -FilePath 'powershell.exe' -ArgumentList ($argsList -join ' ') -WindowStyle Hidden
    if ($script:form) { $script:form.Close() }
}

function Update-InstallButtonUi {
    if (!$script:btnInstallUpdate) { return }
    $downloading = [bool]($script:UpdateState.Job -and $script:UpdateState.Mode -eq 'download')
    $hasUpdate = [bool]$script:UpdateState.AvailableSha
    $script:btnInstallUpdate.Visible = ($hasUpdate -or $downloading)
    $script:btnInstallUpdate.Enabled = !$downloading
    $text = if ($downloading) { 'Installing...' } else { 'Install new update' }
    if ($script:btnInstallUpdate.Text -ne $text) {
        $script:btnInstallUpdate.Text = $text
        $script:btnInstallUpdate.Invalidate()
    }
    if ($script:Tips -and $hasUpdate) {
        $short = $script:UpdateState.AvailableSha.Substring(0, 7)
        $tip = "Install update ($short): $($script:UpdateState.AvailableMsg)"
        if ($script:Tips.GetToolTip($script:btnInstallUpdate) -ne $tip) {
            $script:Tips.SetToolTip($script:btnInstallUpdate, $tip)
        }
    }
}

function Invoke-ManualUpdate($root) {
    $sha = $script:UpdateState.AvailableSha
    if (!$sha) { return }
    if ($script:UpdateState.Job -and $script:UpdateState.Mode -eq 'download') { return }
    if ($script:UpdateState.Job) { Stop-UpdateJob }
    $script:UpdateState.PendingSha = $sha
    $script:UpdateState.ManualInstall = $true
    Write-Log "Downloading update $($sha.Substring(0, 7))..."
    Start-UpdateDownloadJob $root $sha
    Update-InstallButtonUi
}

function Update-AutoUpdate($root) {
    if ($Snapshot) { return }
    $now = Get-Date

    # Poll an in-flight background job.
    if ($script:UpdateState.Job) {
        if (!$script:UpdateState.Handle.IsCompleted) { Update-InstallButtonUi; return }
        $mode = $script:UpdateState.Mode
        $res = $null
        try { $res = $script:UpdateState.Job.EndInvoke($script:UpdateState.Handle) | Select-Object -First 1 } catch {}
        Stop-UpdateJob
        if ($mode -eq 'check') {
            $script:UpdateState.NextCheck = $now.AddSeconds($script:UpdateInterval)
            if (!$res -or !$res.Ok) { Update-InstallButtonUi; return }
            $local = Get-LocalVersion $root
            if (!$local) {
                # First run from a ZIP download: record current main SHA as baseline.
                Set-Content -LiteralPath (Get-LocalVersionPath $root) -Value $res.Sha -NoNewline -Encoding ASCII
                Update-InstallButtonUi
                return
            }
            if ($local -ne $res.Sha) {
                $script:UpdateState.AvailableSha = $res.Sha
                $script:UpdateState.AvailableMsg = $res.Message
                $short = $res.Sha.Substring(0, 7)
                if ($script:UpdateState.NotifiedSha -ne $res.Sha) {
                    Write-Log "Update available ($short): $($res.Message). Click 'Install new update' to apply."
                    $script:UpdateState.NotifiedSha = $res.Sha
                }
            } else {
                $script:UpdateState.AvailableSha = $null
                $script:UpdateState.AvailableMsg = ''
                $script:UpdateState.PendingSha = $null
            }
            Update-InstallButtonUi
        } elseif ($mode -eq 'download') {
            $script:UpdateState.PendingSha = $null
            $script:UpdateState.ManualInstall = $false
            if ($res -and $res.Ok) {
                $script:UpdateState.AvailableSha = $null
                Update-InstallButtonUi
                Write-Log "Updated to $($res.Sha.Substring(0, 7)). Restarting manager..."
                Restart-ManagerAfterUpdate $root
            } else {
                $err = if ($res) { $res.Error } else { 'unknown error' }
                Write-Log "Update failed: $err"
                $script:UpdateState.NextCheck = $now.AddSeconds($script:UpdateInterval)
                Update-InstallButtonUi
            }
        }
        return
    }

    Update-InstallButtonUi

    # Schedule periodic checks so the "Install new update" button appears when a new version is pushed.
    if ($now -ge $script:UpdateState.NextCheck) {
        Start-UpdateCheckJob
    }
}
