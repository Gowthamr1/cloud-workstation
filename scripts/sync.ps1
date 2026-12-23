<#
.SYNOPSIS
    Handles Google Drive / rclone persistence for Cloud Workstation.
.DESCRIPTION
    Modes:
      restore   - Non-destructively copies saved data from cloud storage into C:\Workstation
                  (and stages saved UserProfile into C:\Workstation\UserProfile).
      backup    - Syncs C:\Workstation (with versioned --backup-dir archiving) and copies
                  C:\Users\workstation (excluding OS/cache files) back to cloud storage.
                  Refuses to overwrite cloud data unless restore succeeded.
      mount     - Mounts <remote>:<folder>/drive as Z:\ inside the interactive RDP session.
      logon     - Runs inside the `workstation` RDP session on logon (restores staged
                  UserProfile into C:\Users\workstation, applies VS Code settings, mounts Z:\).
      syncnow   - Interactive manual sync triggered from the desktop shortcut.
      shutdown  - Runs final sync, marks completion, and signals the workflow to shut down cleanly.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('restore', 'backup', 'mount', 'logon', 'syncnow', 'shutdown')]
    [string]$Mode
)

$ErrorActionPreference = 'Stop'

$stateDir   = 'C:\ProgramData\cloud-workstation'
$configPath = Join-Path $stateDir 'config.json'
$rcloneConf = Join-Path $stateDir 'rclone.conf'
$restoreOk  = Join-Path $stateDir 'restore_completed.ok'
$profileOk  = Join-Path $stateDir 'profile_restored.ok'
$finalOk    = Join-Path $stateDir 'final_sync_done.ok'
$shutdownFg = Join-Path $stateDir 'shutdown.flag'
$lockFile   = Join-Path $stateDir 'sync.lock'
$logFile    = Join-Path $stateDir 'sync.log'

function Write-SyncLog([string]$Message) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Mode] $Message"
    Write-Host $line
    try {
        Add-Content -Path $logFile -Value $line -ErrorAction SilentlyContinue
    } catch {}
}

function Get-RcloneExe {
    $cmd = Get-Command rclone -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        'C:\ProgramData\chocolatey\bin\rclone.exe',
        'C:\Program Files\rclone\rclone.exe'
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { return $c }
    }
    throw 'rclone executable not found on PATH or standard install locations.'
}

function Get-Config {
    if (-not (Test-Path $configPath)) {
        throw "Persistence config not found at $configPath"
    }
    return Get-Content -Path $configPath -Raw | ConvertFrom-Json
}

function Acquire-SyncLock([int]$TimeoutSeconds = 180) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            $fs = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $sw = New-Object System.IO.StreamWriter($fs)
            $sw.WriteLine("$PID $(Get-Date -Format 'o')")
            $sw.Dispose()
            return
        } catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) {
                throw "Timed out waiting for sync lock ($lockFile)."
            }
            Start-Sleep -Seconds 2
        }
    }
}

function Release-SyncLock {
    Remove-Item -Path $lockFile -Force -ErrorAction SilentlyContinue
}

function Ensure-WorkstationFolders([string]$Root) {
    foreach ($sub in @('', 'Workspace', 'Documents', 'Downloads', 'VSCodeUser', 'UserProfile')) {
        $target = if ($sub) { Join-Path $Root $sub } else { $Root }
        if (-not (Test-Path $target)) {
            New-Item -ItemType Directory -Path $target -Force | Out-Null
        }
    }
}

function Invoke-RcloneBackup {
    param(
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][string]$Rclone
    )

    if (-not (Test-Path $restoreOk)) {
        Write-SyncLog 'SKIP backup: initial restore marker not found (protecting cloud data from accidental overwrite).'
        return
    }
    if (-not (Test-Path $rcloneConf)) {
        Write-SyncLog 'SKIP backup: rclone.conf not found.'
        return
    }

    $root = $Cfg.localRoot
    $remoteBase = "$($Cfg.remote):$($Cfg.remoteFolder)/sync"
    $archiveBase = "$($Cfg.remote):$($Cfg.remoteFolder)/archive/$($Cfg.runId)"
    $excludeFile = $Cfg.excludeFile

    # If running as `workstation`, pull latest VS Code User settings into C:\Workstation\VSCodeUser first.
    $vsCodeUserDir = Join-Path $env:APPDATA 'Code\User'
    $savedVsCode = Join-Path $root 'VSCodeUser'
    if (($env:USERNAME -ieq 'workstation') -and (Test-Path $vsCodeUserDir)) {
        New-Item -ItemType Directory -Path $savedVsCode -Force | Out-Null
        foreach ($item in @('settings.json', 'keybindings.json', 'snippets')) {
            $src = Join-Path $vsCodeUserDir $item
            if (Test-Path $src) {
                Copy-Item -Path $src -Destination $savedVsCode -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Acquire-SyncLock
    try {
        foreach ($folder in @('Workspace', 'Documents', 'VSCodeUser')) {
            $localDir = Join-Path $root $folder
            if (-not (Test-Path $localDir)) { continue }

            Write-SyncLog "Syncing $folder -> $remoteBase/$folder ..."
            $argsList = @(
                'sync', $localDir, "$remoteBase/$folder",
                '--config', $rcloneConf,
                '--backup-dir', "$archiveBase/$folder",
                '--fast-list',
                '--transfers', '4',
                '--checkers', '8',
                '--retries', '3',
                '--low-level-retries', '5',
                '--stats', '15s',
                '--stats-one-line'
            )
            if ($excludeFile -and (Test-Path $excludeFile)) {
                $argsList += @('--exclude-from', $excludeFile)
            }

            & $Rclone @argsList
            if ($LASTEXITCODE -ne 0) {
                throw "rclone sync failed for '$folder' (exit code $LASTEXITCODE)."
            }
        }

        # Back up C:\Users\workstation (sessions, dotfiles, Desktop, Documents, AppData configs/sessions)
        # using non-destructive `rclone copy --update` so locked/deleted browser files never wipe backups.
        if ($Cfg.backupProfile -eq $true) {
            $userProfileDir = 'C:\Users\workstation'
            $profileExclude = $Cfg.profileExcludeFile
            if (-not (Test-Path $profileOk)) {
                Write-SyncLog 'SKIP UserProfile backup: workstation has not logged in yet (protecting saved cloud profile).'
            } elseif (Test-Path $userProfileDir) {
                Write-SyncLog "Backing up C:\Users\workstation -> $remoteBase/UserProfile ..."
                $profileArgs = @(
                    'copy', $userProfileDir, "$remoteBase/UserProfile",
                    '--config', $rcloneConf,
                    '--update',
                    '--skip-links',
                    '--fast-list',
                    '--transfers', '4',
                    '--checkers', '8',
                    '--retries', '2',
                    '--low-level-retries', '3',
                    '--stats', '15s',
                    '--stats-one-line'
                )
                if ($profileExclude -and (Test-Path $profileExclude)) {
                    $profileArgs += @('--exclude-from', $profileExclude)
                }
                & $Rclone @profileArgs
                if ($LASTEXITCODE -ne 0) {
                    Write-SyncLog "WARN: UserProfile backup exited with code $LASTEXITCODE (some files may be locked by running apps like Chrome). Unlocked files were still copied."
                    $global:LASTEXITCODE = 0
                }
            }
        }

        Write-SyncLog 'Backup sync completed cleanly.'
    } finally {
        Release-SyncLock
    }
}

function Start-DriveMount {
    param(
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][string]$Rclone
    )

    $letter = $Cfg.driveLetter.TrimEnd(':', '\')
    $mountPoint = "${letter}:"
    if (Test-Path "${mountPoint}\") {
        Write-SyncLog "Google Drive already mounted at $mountPoint."
        return
    }
    if (-not (Test-Path $rcloneConf)) {
        Write-SyncLog 'SKIP mount: rclone.conf not found.'
        return
    }

    $cacheDir = Join-Path $env:LOCALAPPDATA 'rclone-cache'
    New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
    $mountLog = Join-Path $cacheDir 'rclone-mount.log'
    $remoteDrive = "$($Cfg.remote):$($Cfg.remoteFolder)/drive"

    Write-SyncLog "Ensuring remote drive folder exists: $remoteDrive"
    & $Rclone mkdir $remoteDrive --config $rcloneConf 2>&1 | Out-Null

    Write-SyncLog "Mounting $remoteDrive at $mountPoint ..."
    $mountArgs = @(
        'mount', "`"$remoteDrive`"", $mountPoint,
        '--config', "`"$rcloneConf`"",
        '--vfs-cache-mode', 'full',
        '--vfs-cache-max-size', '10G',
        '--vfs-cache-dir', "`"$cacheDir`"",
        '--dir-cache-time', '5m',
        '--poll-interval', '30s',
        '--network-mode',
        '--volname', 'GoogleDrive',
        '--log-file', "`"$mountLog`"",
        '--log-level', 'INFO'
    )

    Start-Process -FilePath $Rclone -ArgumentList $mountArgs -WindowStyle Hidden | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Seconds 1
        if (Test-Path "${mountPoint}\") {
            Write-SyncLog "Google Drive mounted at $mountPoint."
            return
        }
    }
    Write-SyncLog "WARN: Mount did not appear at $mountPoint within 20s. Check $mountLog"
}

$cfg = Get-Config
$rclone = Get-RcloneExe

switch ($Mode) {
    'restore' {
        Ensure-WorkstationFolders -Root $cfg.localRoot
        $remoteBase = "$($cfg.remote):$($cfg.remoteFolder)/sync"

        # Ensure root remote folders exist so first-time runs succeed cleanly.
        & $rclone mkdir "$($cfg.remote):$($cfg.remoteFolder)" --config $rcloneConf
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to access remote '$($cfg.remote):$($cfg.remoteFolder)'. Check RCLONE_CONF."
        }
        & $rclone mkdir "$($cfg.remote):$($cfg.remoteFolder)/drive" --config $rcloneConf 2>&1 | Out-Null

        foreach ($folder in @('Workspace', 'Documents', 'VSCodeUser')) {
            $localDir = Join-Path $cfg.localRoot $folder
            Write-SyncLog "Checking remote folder $remoteBase/$folder ..."
            # Copy only if remote subfolder exists.
            $lsCheck = & $rclone lsf "$remoteBase/$folder" --config $rcloneConf 2>&1
            if ($LASTEXITCODE -ne 0) {
                $global:LASTEXITCODE = 0
                Write-SyncLog "Remote folder $remoteBase/$folder does not exist yet; starting empty."
                continue
            }

            Write-SyncLog "Restoring $remoteBase/$folder -> $localDir ..."
            $argsList = @(
                'copy', "$remoteBase/$folder", $localDir,
                '--config', $rcloneConf,
                '--fast-list',
                '--transfers', '4',
                '--checkers', '8',
                '--retries', '3',
                '--low-level-retries', '5',
                '--stats', '15s',
                '--stats-one-line'
            )
            if ($cfg.excludeFile -and (Test-Path $cfg.excludeFile)) {
                $argsList += @('--exclude-from', $cfg.excludeFile)
            }
            & $rclone @argsList
            if ($LASTEXITCODE -ne 0) {
                throw "rclone restore failed for '$folder' (exit code $LASTEXITCODE)."
            }
        }

        # Stage saved C:\Users\workstation into C:\Workstation\UserProfile so we never pre-create
        # C:\Users\workstation before Windows registers the profile in ProfileList.
        if ($cfg.backupProfile -eq $true) {
            $profileStage = Join-Path $cfg.localRoot 'UserProfile'
            Write-SyncLog "Checking remote folder $remoteBase/UserProfile ..."
            $lsCheck = & $rclone lsf "$remoteBase/UserProfile" --config $rcloneConf 2>&1
            if ($LASTEXITCODE -ne 0) {
                $global:LASTEXITCODE = 0
                Write-SyncLog "Remote folder $remoteBase/UserProfile does not exist yet; starting fresh profile."
            } else {
                Write-SyncLog "Staging $remoteBase/UserProfile -> $profileStage ..."
                $stageArgs = @(
                    'copy', "$remoteBase/UserProfile", $profileStage,
                    '--config', $rcloneConf,
                    '--skip-links',
                    '--fast-list',
                    '--transfers', '4',
                    '--checkers', '8',
                    '--retries', '3',
                    '--low-level-retries', '5',
                    '--stats', '15s',
                    '--stats-one-line'
                )
                if ($cfg.profileExcludeFile -and (Test-Path $cfg.profileExcludeFile)) {
                    $stageArgs += @('--exclude-from', $cfg.profileExcludeFile)
                }
                & $rclone @stageArgs
                if ($LASTEXITCODE -ne 0) {
                    throw "rclone restore failed for 'UserProfile' (exit code $LASTEXITCODE)."
                }
            }
        }

        $global:LASTEXITCODE = 0
        "restored $(Get-Date -Format 'o')" | Set-Content -Path $restoreOk -Encoding utf8
        Write-SyncLog 'Initial restore complete. Auto-backup is now armed.'
    }

    'backup' {
        Invoke-RcloneBackup -Cfg $cfg -Rclone $rclone
    }

    'mount' {
        Start-DriveMount -Cfg $cfg -Rclone $rclone
    }

    'logon' {
        # Only run for the interactive `workstation` user.
        if ($env:USERNAME -ine 'workstation') { return }

        # Restore staged UserProfile into C:\Users\workstation once Windows has created the profile.
        if (($cfg.backupProfile -eq $true) -and -not (Test-Path $profileOk)) {
            $profileStage = Join-Path $cfg.localRoot 'UserProfile'
            if ((Test-Path $profileStage) -and (Get-ChildItem $profileStage -Force -ErrorAction SilentlyContinue)) {
                Write-SyncLog "Restoring staged UserProfile into $env:USERPROFILE ..."
                $restoreArgs = @(
                    'copy', $profileStage, $env:USERPROFILE,
                    '--skip-links',
                    '--transfers', '4',
                    '--checkers', '8'
                )
                if ($cfg.profileExcludeFile -and (Test-Path $cfg.profileExcludeFile)) {
                    $restoreArgs += @('--exclude-from', $cfg.profileExcludeFile)
                }
                & $rclone @restoreArgs
                if ($LASTEXITCODE -ne 0) {
                    Write-SyncLog "WARN: Some UserProfile files could not be restored (exit code $LASTEXITCODE)."
                    $global:LASTEXITCODE = 0
                } else {
                    Write-SyncLog 'UserProfile restore completed.'
                }
            }
            "profile_ready $(Get-Date -Format 'o')" | Set-Content -Path $profileOk -Encoding utf8
            Write-SyncLog 'UserProfile auto-backup is now armed.'
        }

        # Restore saved VS Code settings into the newly created user profile (if not already populated).
        $savedVsCode = Join-Path $cfg.localRoot 'VSCodeUser'
        $vsCodeUserDir = Join-Path $env:APPDATA 'Code\User'
        if ((Test-Path $savedVsCode) -and (Get-ChildItem $savedVsCode -ErrorAction SilentlyContinue)) {
            New-Item -ItemType Directory -Path $vsCodeUserDir -Force | Out-Null
            Copy-Item -Path (Join-Path $savedVsCode '*') -Destination $vsCodeUserDir -Recurse -Force -ErrorAction SilentlyContinue
            Write-SyncLog 'Restored VS Code User settings.'
        }

        # Mount Google Drive as Z:\ for this RDP session.
        Start-DriveMount -Cfg $cfg -Rclone $rclone
    }

    'syncnow' {
        Write-Host '========================================='
        Write-Host '  Cloud Workstation - Manual Save/Sync'
        Write-Host '========================================='
        try {
            Invoke-RcloneBackup -Cfg $cfg -Rclone $rclone
            Write-Host "`nAll synced folders (C:\Workstation + C:\Users\workstation) are saved to Google Drive." -ForegroundColor Green
        } catch {
            Write-Host "`nERROR: $($_.Exception.Message)" -ForegroundColor Red
        }
        Write-Host ''
        Read-Host 'Press Enter to close'
    }

    'shutdown' {
        Write-Host '========================================='
        Write-Host '  Save & Shut Down Cloud Workstation'
        Write-Host '========================================='
        Write-Host 'Tip: Close Chrome/VS Code first so session databases unlock cleanly.' -ForegroundColor Yellow
        Write-Host 'This will save C:\Workstation and C:\Users\workstation to Google Drive'
        Write-Host 'and then cleanly stop this GitHub Actions runner.'
        Write-Host ''
        $confirm = Read-Host 'Type Y to save and shut down (anything else cancels)'
        if ($confirm -notmatch '^(y|yes)$') {
            Write-Host 'Cancelled.'
            return
        }

        try {
            Invoke-RcloneBackup -Cfg $cfg -Rclone $rclone
            "done $(Get-Date -Format 'o')" | Set-Content -Path $finalOk -Encoding utf8
            "shutdown $(Get-Date -Format 'o')" | Set-Content -Path $shutdownFg -Encoding utf8
            Write-Host "`nSaved! Signaling GitHub Actions runner to shut down..." -ForegroundColor Green
            Write-Host 'Your RDP connection will close in ~30 seconds.'
        } catch {
            Write-Host "`nERROR during final sync: $($_.Exception.Message)" -ForegroundColor Red
            Write-Host 'Runner was NOT shut down so you can retry or rescue your files.' -ForegroundColor Yellow
        }
        Start-Sleep -Seconds 5
    }
}
