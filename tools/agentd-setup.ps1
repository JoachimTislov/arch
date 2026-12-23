# agentd-setup: install agentd inside WSL, and optionally on Windows, from a checkout.
#
# agentd builds from source until releases are published. This finds the
# checkout in a WSL distro (or clones it when -Repo or $env:AGENTD_REPO is set),
# runs the checkout's install.sh in the distro and, with -Windows, its
# install.ps1 on Windows through the \\wsl.localhost path (that needs Go on
# Windows). Safe to re-run: an unchanged binary is left alone. Needs no admin
# and never prompts.
#
# Usage: agentd-setup [-Distro NAME] [-Path DIR] [-Repo URL] [-Check] [-Uninstall] [-Windows]
#   -Distro     WSL distro (default: $env:AGENTD_DISTRO, else the default distro)
#   -Path       checkout, relative to the distro user's home (default: projects/agentd)
#   -Repo       clone URL, used only when the checkout is missing (default: $env:AGENTD_REPO)
#   -Check      report what would change and change nothing
#   -Uninstall  remove the installed binaries
#   -Windows    also install agentd.exe on Windows
function agentd-setup {
    param(
        [string]$Distro = $env:AGENTD_DISTRO,
        [string]$Path = 'projects/agentd',
        [string]$Repo = $env:AGENTD_REPO,
        [switch]$Check,
        [switch]$Uninstall,
        [switch]$Windows
    )
    # 'Continue': native stderr is captured below, which 'Stop' turns into errors
    # in Windows PowerShell.
    $ErrorActionPreference = 'Continue'

    # wsl.exe hands its arguments to a shell in the distro, so they must be plain words.
    if ($Path -notmatch '^[A-Za-z0-9._][A-Za-z0-9._/-]*$') {
        Write-Host "agentd-setup: -Path must be a plain relative path, got '$Path'" -ForegroundColor Red
        return
    }
    if ($Repo -and $Repo -notmatch '^[A-Za-z0-9._~:/@+=%][A-Za-z0-9._~:/@+=%-]*$') {
        Write-Host "agentd-setup: -Repo contains characters that cannot be passed through wsl.exe: '$Repo'" -ForegroundColor Red
        return
    }

    # Every call runs from the distro user's home. '~' stays a quoted literal here:
    # PowerShell 7 expands a '~' passed through a splatted array to the Windows home.
    $wsl = @()
    if ($Distro) { $wsl += @('-d', $Distro) }
    $run = { param([string[]]$Words) & wsl.exe @wsl --cd '~' -- @Words 2>&1 | ForEach-Object { "$_" } }
    $mode = if ($Check) { ' pending' } else { '' }
    $changes = 0
    $failed = @()
    $savedUtf8 = $env:WSL_UTF8
    $env:WSL_UTF8 = '1'
    try {
        # 1. WSL and the distro.
        if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
            Write-Host 'wsl: wsl.exe not found; install WSL first' -ForegroundColor Red
            Write-Host 'agentd-setup: failed: wsl'
            return
        }
        $out = @(& $run @('printenv', 'WSL_DISTRO_NAME'))
        if ($LASTEXITCODE -ne 0) {
            $which = if ($Distro) { "distro '$Distro'" } else { 'the default distro' }
            Write-Host "wsl: $which is not reachable: $(($out -join ' ').Trim())" -ForegroundColor Red
            Write-Host 'agentd-setup: failed: wsl'
            return
        }
        $name = ($out -join '').Trim()
        Write-Host "wsl: $name reachable"

        # 2. The checkout. A git worktree has a .git file, so test -e, not -d.
        & $run @('test', '-e', "$Path/.git") | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "checkout: ~/$Path present"
        } elseif (-not $Repo) {
            Write-Host "checkout: ~/$Path missing, and no repo URL was given (-Repo or `$env:AGENTD_REPO)" -ForegroundColor Yellow
            Write-Host 'agentd-setup: nothing done'
            return
        } elseif ($Uninstall) {
            Write-Host "checkout: ~/$Path missing, so there is no install.sh to uninstall with" -ForegroundColor Yellow
            Write-Host "agentd-setup: 0 change(s)$mode"
            return
        } elseif ($Check) {
            Write-Host "checkout: ~/$Path missing (would clone $Repo)"
            Write-Host 'agentd-setup: 1 change(s) pending'
            return
        } else {
            & $run @('git', 'clone', '--quiet', '--', $Repo, $Path) | ForEach-Object { "  $_" } | Out-Host
            if ($LASTEXITCODE -ne 0) {
                Write-Host "checkout: git clone of $Repo into ~/$Path failed" -ForegroundColor Red
                Write-Host 'agentd-setup: failed: checkout'
                return
            }
            $changes++
            Write-Host "checkout: cloned $Repo into ~/$Path"
        }

        # Shows an installer's output and returns its change count, read from the
        # final "install: N change(s)" line, or -1 when it failed. With -Check,
        # exit 1 plus that line means changes are pending, not a failure.
        $report = {
            param([string]$Step, [string[]]$Lines, [int]$Code)
            $Lines | ForEach-Object { "  $_" } | Out-Host
            $count = -1
            foreach ($line in $Lines) {
                if ($line -match '^(un)?install: (\d+) change') { $count = [int]$Matches[2] }
            }
            if ($Code -eq 0 -or ($Check -and $Code -eq 1 -and $count -ge 0)) {
                Write-Host "${Step}: ok"
                return [math]::Max($count, 0)
            }
            Write-Host "${Step}: failed (exit $Code)" -ForegroundColor Red
            return -1
        }

        # 3. install.sh in the distro.
        $flags = @()
        if ($Check) { $flags += '--check' }
        if ($Uninstall) { $flags += '--uninstall' }
        Write-Host ("linux: sh ~/$Path/install.sh $($flags -join ' ')".TrimEnd())
        $lines = @(& $run (@('sh', "$Path/install.sh") + $flags))
        $n = & $report 'linux' $lines $LASTEXITCODE
        if ($n -ge 0) { $changes += $n } else { $failed += 'linux' }

        # 4. install.ps1 on Windows, through the checkout's \\wsl.localhost path.
        if ($Windows) {
            $ps1 = (@(& $run @('wslpath', '-a', '-w', "$Path/install.ps1")) -join '').Trim()
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $ps1)) {
                Write-Host "windows: install.ps1 not found in ~/$Path" -ForegroundColor Red
                $failed += 'windows'
            } else {
                $psFlags = @()
                if ($Check) { $psFlags += '-Check' }
                if ($Uninstall) { $psFlags += '-Uninstall' }
                Write-Host ("windows: $ps1 $($psFlags -join ' ')".TrimEnd())
                # A child process, so its exit cannot end this session. Bypass only for
                # that process: RemoteSigned treats \\wsl.localhost as a remote zone.
                $shell = (Get-Process -Id $PID).Path
                $lines = @(& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $ps1 @psFlags 2>&1 |
                    ForEach-Object { "$_" })
                $n = & $report 'windows' $lines $LASTEXITCODE
                if ($n -ge 0) { $changes += $n } else { $failed += 'windows' }
            }
        }

        $summary = "agentd-setup: $changes change(s)$mode"
        if ($failed.Count) {
            Write-Host "$summary; failed: $($failed -join ', ')" -ForegroundColor Red
        } else {
            Write-Host $summary
        }
    } finally {
        $env:WSL_UTF8 = $savedUtf8
    }
}
