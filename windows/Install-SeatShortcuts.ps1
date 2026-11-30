#Requires -Version 5.1
<#
.SYNOPSIS
    Creates the current user's "Open Studio" and "Power off" shortcuts on the
    Desktop and in the Start menu.

.DESCRIPTION
    Run once as the seat (learner) account, not SYSTEM. It never starts Studio,
    never changes execution policy and never replaces a shortcut it did not
    create. Each shortcut is read back and verified after it is written; if
    verification fails, the previous shortcut is restored, or a new one is moved
    into the seat state directory for inspection (nothing is deleted).

    The shortcuts run Windows PowerShell under the machine's execution policy.
    Sign the scripts or set machine policy as described in docs/windows-seat.md.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'Shortcut installation requires Windows.' }
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try {
    if ($identity.User.Value -eq 'S-1-5-18') {
        throw 'Run this script as the seat (learner) account, not SYSTEM.'
    }
} finally {
    $identity.Dispose()
}

$seatScript = Join-Path $PSScriptRoot 'Seat.ps1'
if (-not (Test-Path -LiteralPath $seatScript -PathType Leaf)) { throw "Seat.ps1 was not found next to this installer: $seatScript" }
$seatItem = Get-Item -LiteralPath $seatScript -Force
if ($seatItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Seat.ps1 is a link; install from the real files: $seatScript" }
$seatScript = $seatItem.FullName

# Load the seat functions (paths, state directory, shortcut arguments) without running an action.
. $seatScript

function Test-SameShortcutPath {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) { return $false }
    try {
        return [string]::Equals([IO.Path]::GetFullPath($Left), [IO.Path]::GetFullPath($Right), [StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Assert-ShortcutDestination {
    param([object]$Shell, [string]$ShortcutPath, [string]$Target, [string]$Arguments, [string]$WorkingDirectory)
    # Inspect the item itself without following a link, so a dangling link is refused too.
    $attributes = Get-ItemAttributesNoFollow -Path $ShortcutPath
    if ($null -eq $attributes) { return }
    if (($attributes -band [IO.FileAttributes]::Directory) -or ($attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "The shortcut destination is a directory or link and will not be replaced: $ShortcutPath"
    }
    $existingShortcut = $null
    try {
        $existingShortcut = $Shell.CreateShortcut($ShortcutPath)
        if (-not (Test-SameShortcutPath $existingShortcut.TargetPath $Target) -or
            -not (Test-SameShortcutPath $existingShortcut.WorkingDirectory $WorkingDirectory) -or
            -not [string]::Equals([string]$existingShortcut.Arguments, $Arguments, [StringComparison]::Ordinal)) {
            throw "An existing shortcut points elsewhere or has different arguments. Preserve or rename it first: $ShortcutPath"
        }
    } finally {
        if ($null -ne $existingShortcut) {
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($existingShortcut)
        }
    }
}

function Install-VerifiedShortcut {
    param(
        [object]$Shell,
        [string]$ShortcutPath,
        [string]$Target,
        [string]$Arguments,
        [string]$WorkingDirectory,
        [string]$Name,
        [string]$Location,
        [string]$RetainedDir
    )
    # Check again immediately before writing, even after the shared preflight.
    Assert-ShortcutDestination $Shell $ShortcutPath $Target $Arguments $WorkingDirectory
    $shortcut = $null
    $readback = $null
    $previousBytes = $null
    $saveAttempted = $false
    try {
        if ($null -ne (Get-ItemAttributesNoFollow -Path $ShortcutPath)) { $previousBytes = [IO.File]::ReadAllBytes($ShortcutPath) }
        $shortcut = $Shell.CreateShortcut($ShortcutPath)
        $shortcut.TargetPath = $Target
        $shortcut.Arguments = $Arguments
        $shortcut.WorkingDirectory = $WorkingDirectory
        $shortcut.WindowStyle = 7
        $shortcut.Description = $Name
        $saveAttempted = $true
        $shortcut.Save()
        $readback = $Shell.CreateShortcut($ShortcutPath)
        if (-not (Test-Path -LiteralPath $ShortcutPath -PathType Leaf) -or
            -not (Test-SameShortcutPath $readback.TargetPath $Target) -or
            -not (Test-SameShortcutPath $readback.WorkingDirectory $WorkingDirectory) -or
            -not [string]::Equals([string]$readback.Arguments, $Arguments, [StringComparison]::Ordinal) -or
            [int]$readback.WindowStyle -ne 7) {
            throw "The saved shortcut did not match its target, arguments or working directory: $ShortcutPath"
        }
        [PSCustomObject]@{
            Location  = $Location
            Name      = $Name
            Shortcut  = $ShortcutPath
            Target    = $Target
            Arguments = $Arguments
            Verified  = $true
        }
    } catch {
        if ($saveAttempted) {
            if ($null -ne $previousBytes) {
                [IO.File]::WriteAllBytes($ShortcutPath, $previousBytes)
            } elseif (Test-Path -LiteralPath $ShortcutPath -PathType Leaf) {
                # Nothing is deleted outside the seat state directory: the rejected
                # new shortcut is moved there so an administrator can inspect it.
                $rejected = Join-Path $RetainedDir ('rejected-shortcut-' + [DateTime]::UtcNow.Ticks + '.lnk')
                Move-Item -LiteralPath $ShortcutPath -Destination $rejected
            }
        }
        throw
    } finally {
        foreach ($comObject in @($readback, $shortcut)) {
            if ($null -ne $comObject -and [Runtime.InteropServices.Marshal]::IsComObject($comObject)) {
                [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($comObject)
            }
        }
    }
}

Initialize-SeatStateDir
$paths = Get-SeatPaths
$powershellExe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $powershellExe -PathType Leaf)) { throw "Windows PowerShell was not found at $powershellExe" }
$workingDirectory = Split-Path -Parent $seatScript

$specs = @(
    [PSCustomObject]@{ Name = 'Open Studio'; SeatAction = 'Open' }
    [PSCustomObject]@{ Name = 'Power off'; SeatAction = 'PowerOff' }
)
$destinations = @(
    [PSCustomObject]@{ Location = 'Desktop'; Directory = [Environment]::GetFolderPath([Environment+SpecialFolder]::DesktopDirectory) }
    [PSCustomObject]@{ Location = 'Start menu'; Directory = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs) }
)
$plan = @()
foreach ($destination in $destinations) {
    if ([string]::IsNullOrWhiteSpace($destination.Directory) -or -not (Test-Path -LiteralPath $destination.Directory -PathType Container)) {
        throw "The current user has no available $($destination.Location) directory."
    }
    foreach ($spec in $specs) {
        $plan += [PSCustomObject]@{
            Location     = $destination.Location
            Name         = $spec.Name
            ShortcutPath = Join-Path $destination.Directory ($spec.Name + '.lnk')
            Arguments    = Get-SeatShortcutArguments -SeatScript $seatScript -Action $spec.SeatAction
        }
    }
}

$shell = $null
try {
    $shell = New-Object -ComObject WScript.Shell
    # Refuse a conflicting shortcut at any destination before changing any of them.
    foreach ($item in $plan) {
        Assert-ShortcutDestination $shell $item.ShortcutPath $powershellExe $item.Arguments $workingDirectory
    }
    $results = @(foreach ($item in $plan) {
            Install-VerifiedShortcut -Shell $shell -ShortcutPath $item.ShortcutPath -Target $powershellExe `
                -Arguments $item.Arguments -WorkingDirectory $workingDirectory -Name $item.Name `
                -Location $item.Location -RetainedDir $paths.RetainedDir
        })
    $results
} finally {
    if ($null -ne $shell) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
}
