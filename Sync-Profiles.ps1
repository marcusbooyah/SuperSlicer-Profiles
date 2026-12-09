<#
.SYNOPSIS
    Syncs this repo with the SuperSlicer profiles on this machine, then commits and pushes.

.DESCRIPTION
    Finds the active SuperSlicer config folder (newer SuperSlicer builds keep it in a
    versioned subfolder such as %APPDATA%\SuperSlicer\SuperSlicer_2.7.62.0-beta2), mirrors
    the profile folders into the repo (new, changed and deleted profiles), strips OctoPrint
    API keys / passwords from physical printer profiles, then commits and pushes.

.PARAMETER SourceDir
    Override the SuperSlicer config folder to sync from.

.PARAMETER Message
    Commit message. Defaults to "Sync SuperSlicer profiles <date>".

.PARAMETER NoPush
    Commit locally but don't push.

.PARAMETER DryRun
    Show what would change without copying, committing or pushing.

.EXAMPLE
    .\Sync-Profiles.ps1
.EXAMPLE
    .\Sync-Profiles.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$SourceDir,
    [string]$Message,
    [switch]$NoPush,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$RepoDir = $PSScriptRoot

# Profile folders mirrored from SuperSlicer (deletions included).
$ProfileFolders = @('filament', 'print', 'printer', 'physical_printer', 'sla_print', 'sla_material', 'ui_layout', 'vendor')
# Top-level files copied as-is.
$TopLevelFiles = @('SuperSlicer.ini', 'SuperSlicer.ini.bak', 'SuperSlicer-gcodeviewer.ini', 'SuperSlicer-gcodeviewer.ini.bak')
# Keys blanked out before anything is committed (the repo is public).
$SecretKeys = @('printhost_apikey', 'printhost_password', 'printhost_user', 'printhost_cafile')

function Invoke-Git {
    & git -C $RepoDir @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed (exit $LASTEXITCODE)" }
}

# --- Locate the active SuperSlicer config folder -------------------------------------------
$RootDir = Join-Path $env:APPDATA 'SuperSlicer'
if (-not $SourceDir) {
    if (-not (Test-Path $RootDir)) { throw "SuperSlicer config folder not found: $RootDir" }
    # Pick whichever SuperSlicer.ini (root or versioned subfolder) was written most recently.
    $candidates = @($RootDir) + @(Get-ChildItem $RootDir -Directory -Filter 'SuperSlicer_*' | ForEach-Object FullName)
    $SourceDir = $candidates |
        Where-Object { Test-Path (Join-Path $_ 'SuperSlicer.ini') } |
        Sort-Object { (Get-Item (Join-Path $_ 'SuperSlicer.ini')).LastWriteTime } -Descending |
        Select-Object -First 1
    if (-not $SourceDir) { throw "No SuperSlicer.ini found under $RootDir" }
}
if (-not (Test-Path $SourceDir)) { throw "Source folder not found: $SourceDir" }
Write-Host "Syncing from: $SourceDir" -ForegroundColor Cyan
Write-Host "Into repo:    $RepoDir" -ForegroundColor Cyan
if (Get-Process -Name 'superslicer*' -ErrorAction SilentlyContinue) {
    Write-Warning 'SuperSlicer is running. Unsaved profile edits will not be synced; save them in SuperSlicer first.'
}

# --- Make sure the repo is clean and current before overwriting anything --------------------
$dirty = Invoke-Git status --porcelain --untracked-files=no
if ($dirty -and -not $DryRun) {
    throw "Repo has uncommitted changes. Commit or stash them first:`n$($dirty -join "`n")"
}
if (-not $DryRun) {
    Write-Host 'Pulling latest from remote...'
    Invoke-Git pull --ff-only
}

# --- Mirror profile folders --------------------------------------------------------------
foreach ($folder in $ProfileFolders) {
    $src = Join-Path $SourceDir $folder
    $dst = Join-Path $RepoDir $folder
    # Versioned config folders don't always carry every folder (e.g. vendor, ui_layout); fall back to the root.
    $hasFiles = { param($p) (Test-Path $p) -and (Get-ChildItem $p -Recurse -File | Select-Object -First 1) }
    if (-not (& $hasFiles $src)) { $src = Join-Path $RootDir $folder }
    if (-not (& $hasFiles $src)) {
        # Never mirror an empty/missing folder over the repo copy: that would delete everything in it.
        if (Test-Path $dst) { Write-Warning "$folder is empty or missing in SuperSlicer; leaving repo copy alone." }
        continue
    }

    $roboArgs = @($src, $dst, '/MIR', '/NJH', '/NJS', '/NDL', '/NP', '/R:1', '/W:1')
    if ($DryRun) { $roboArgs += '/L' }
    $out = & robocopy @roboArgs
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed for $folder (exit $LASTEXITCODE):`n$($out -join "`n")" }
    $out | Where-Object { $_.Trim() } | ForEach-Object { Write-Host "  [$folder] $($_.Trim())" }

    # Windows is case-insensitive, so a profile renamed only by case (e.g. "OVERTURE PETG" ->
    # "Overture PETG") wouldn't show up in git. Fix those up with git mv.
    if (-not $DryRun) {
        $srcNames = Get-ChildItem $src -Recurse -File | ForEach-Object { $_.FullName.Substring($src.Length + 1) -replace '\\', '/' }
        $tracked  = Invoke-Git ls-files -- $folder | ForEach-Object { $_.Substring($folder.Length + 1) }
        foreach ($t in $tracked) {
            $match = $srcNames | Where-Object { $_ -ieq $t -and $_ -cne $t } | Select-Object -First 1
            if ($match) {
                Write-Host "  [$folder] case rename: $t -> $match"
                Invoke-Git mv -f -- "$folder/$t" "$folder/$match"
            }
        }
    }
}

# --- Top-level files ----------------------------------------------------------------------
foreach ($file in $TopLevelFiles) {
    $src = Join-Path $SourceDir $file
    if (-not (Test-Path $src)) { $src = Join-Path $RootDir $file }
    if (-not (Test-Path $src)) { continue }
    if ($DryRun) { Write-Host "  would copy $file"; continue }
    Copy-Item $src (Join-Path $RepoDir $file) -Force
}

# --- Strip secrets ------------------------------------------------------------------------
if (-not $DryRun) {
    $pattern = '(?m)^(\s*(?:' + ($SecretKeys -join '|') + ')\s*=)[ \t]*\S.*$'
    Get-ChildItem (Join-Path $RepoDir 'physical_printer') -Filter '*.ini' -ErrorAction SilentlyContinue | ForEach-Object {
        $text = [IO.File]::ReadAllText($_.FullName)
        $clean = [regex]::Replace($text, $pattern, '$1 ')
        if ($clean -ne $text) {
            [IO.File]::WriteAllText($_.FullName, $clean)
            Write-Host "  redacted credentials in physical_printer/$($_.Name)" -ForegroundColor Yellow
        }
    }
}

if ($DryRun) {
    Write-Host "`nDry run: nothing was copied, committed or pushed." -ForegroundColor Yellow
    return
}

# --- Commit and push ----------------------------------------------------------------------
Invoke-Git add -A
$staged = Invoke-Git diff --cached --name-status
if (-not $staged) {
    Write-Host "`nAlready up to date; nothing to commit." -ForegroundColor Green
    return
}

Write-Host "`nChanges:" -ForegroundColor Cyan
$staged | ForEach-Object { Write-Host "  $_" }

if (-not $Message) { $Message = "Sync SuperSlicer profiles $(Get-Date -Format 'yyyy-MM-dd HH:mm')" }
Invoke-Git commit -m $Message

if ($NoPush) {
    Write-Host "`nCommitted locally (not pushed)." -ForegroundColor Green
} else {
    Invoke-Git push
    Write-Host "`nCommitted and pushed." -ForegroundColor Green
}
