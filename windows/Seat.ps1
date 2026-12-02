#Requires -Version 5.1
<#
.SYNOPSIS
    Kiosk seat runtime: Open Studio, Power off, Collect and Status.

.DESCRIPTION
    Owns exactly one Roblox Studio session through an identity it recorded
    itself (process id + exact start time + process name). It never looks
    processes up by name, never ends a process by force and never deletes
    anything outside its own state directory:
        $env:LOCALAPPDATA\TCPMP\Seat\state

    -Action Open      Collect, then bring the owned Studio forward or start one.
    -Action PowerOff  Confirm, ask the owned Studio to close, then shut down or
                      sign out. If Studio does not close, nothing is powered off.
    -Action Collect   Archive a provably finished session as a receipt (JSON).
    -Action Status    Print the current session state as JSON. Changes nothing.

    -DryRun (PowerOff only) reads the session and prints, as JSON, what Power off
    would do. It never asks Studio to close, writes no state and never powers
    off. -TestDecision Yes|No (only with -DryRun) answers the confirmation
    without showing it, for testing the decision path.

    Dot-source this file to load the functions without running an action.
    Compatible with Windows PowerShell 5.1. See docs/windows-seat.md.
#>
[CmdletBinding()]
param(
    # Open | PowerOff | Collect | Status (checked in Invoke-SeatMain so the file can be dot-sourced).
    [string]$Action = '',
    [string]$ConfigPath = '',
    # PowerOff only: report what Power off would do, changing nothing.
    [switch]$DryRun,
    # PowerOff -DryRun only: Yes | No answers the confirmation without showing it.
    [string]$TestDecision = ''
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Text shown to learners. Non-ASCII characters are built with [char] so this
# file stays ASCII (Windows PowerShell 5.1 reads BOM-less files as ANSI).
# ---------------------------------------------------------------------------

function Get-SeatMessage {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('ConfirmPowerOff', 'StudioStillOpen', 'NeedsHelp', 'PlaceMissing', 'StudioMissing', 'Busy', 'PowerFailed')]
        [string]$Name
    )
    $dash = [string][char]0x2014
    switch ($Name) {
        'ConfirmPowerOff' { return "Turn off this computer? Save your Roblox work first $dash Studio will ask if anything is unsaved." }
        'StudioStillOpen' { return "Studio is still open $dash save or close it, then press Power off again." }
        'NeedsHelp' { return 'Something on this computer needs fixing first. Please ask a grown-up for help.' }
        'PlaceMissing' { return 'Your Roblox project could not be found. Please ask a grown-up for help.' }
        'StudioMissing' { return 'Roblox Studio is not ready on this computer yet. Please ask a grown-up for help.' }
        'Busy' { return 'The computer is busy for a moment. Please try again.' }
        'PowerFailed' { return 'The computer could not turn off. Please ask a grown-up for help.' }
    }
}

function Show-SeatMessage {
    param([Parameter(Mandatory = $true)][string]$Text, [string]$Icon = 'Information')
    Add-Type -AssemblyName System.Windows.Forms
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    try {
        [void][System.Windows.Forms.MessageBox]::Show($owner, $Text, 'Studio seat',
            [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]$Icon)
    } finally {
        $owner.Dispose()
    }
}

function Show-SeatConfirm {
    param([Parameter(Mandatory = $true)][string]$Text)
    Add-Type -AssemblyName System.Windows.Forms
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    try {
        # "No" is the default button, so a stray Enter key does not power off.
        $answer = [System.Windows.Forms.MessageBox]::Show($owner, $Text, 'Studio seat',
            [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
    } finally {
        $owner.Dispose()
    }
    return ($answer -eq [System.Windows.Forms.DialogResult]::Yes)
}

# ---------------------------------------------------------------------------
# Paths and containment.
# ---------------------------------------------------------------------------

function Get-SeatPaths {
    param([string]$ConfigPath = '')
    if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA) -or -not [IO.Path]::IsPathRooted($env:LOCALAPPDATA)) {
        throw 'LOCALAPPDATA is not set to an absolute path.'
    }
    $vendorDir = Join-Path $env:LOCALAPPDATA 'TCPMP'
    $baseDir = Join-Path $vendorDir 'Seat'
    $stateDir = Join-Path $baseDir 'state'
    if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $ConfigPath = Join-Path $baseDir 'seat.json' }
    return [PSCustomObject]@{
        VendorDir   = $vendorDir
        BaseDir     = $baseDir
        ConfigPath  = $ConfigPath
        StateDir    = $stateDir
        ReceiptsDir = Join-Path $stateDir 'receipts'
        RetainedDir = Join-Path $stateDir 'retained'
        RecordPath  = Join-Path $stateDir 'session.json'
        LockPath    = Join-Path $stateDir 'seat.lock'
        ErrorPath   = Join-Path $stateDir 'last-error.json'
    }
}

function Test-IsReparsePoint {
    param([Parameter(Mandatory = $true)][object]$Item)
    return [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Test-PathUnder {
    # True only when Path is strictly inside Root after full-path normalization.
    param([string]$Path, [string]$Root)
    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($Root)) { return $false }
    try {
        if (-not [IO.Path]::IsPathRooted($Path) -or -not [IO.Path]::IsPathRooted($Root)) { return $false }
        $full = [IO.Path]::GetFullPath($Path)
        $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    } catch {
        return $false
    }
    return $full.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)
}

function Get-ItemAttributesNoFollow {
    # Attributes of the item itself, or $null when nothing exists at Path.
    # A link is never followed, so a dangling symlink or junction still counts
    # as an existing link (Test-Path would follow it and report nothing there).
    # Any other failure (access denied, bad path) is rethrown for the caller.
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        return [IO.File]::GetAttributes($Path)
    } catch {
        $failure = $_.Exception
        while ($failure -is [System.Management.Automation.MethodInvocationException] -and $null -ne $failure.InnerException) {
            $failure = $failure.InnerException
        }
        if ($failure -is [IO.FileNotFoundException] -or $failure -is [IO.DirectoryNotFoundException]) { return $null }
        throw
    }
}

function Test-AttributesArePlainDirectory {
    param([object]$Attributes)
    if ($null -eq $Attributes) { return $false }
    return ((($Attributes -band [IO.FileAttributes]::Directory) -ne 0) -and
        (($Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0))
}

function Test-ReparseFree {
    # True when no existing item from Path up to and including Root is a
    # reparse point (symlink, junction, mount point, cloud placeholder).
    param([string]$Root, [string]$Path)
    try {
        $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
        $current = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    } catch {
        return $false
    }
    if ($rootFull.Length -lt 4) { return $false }
    if (-not [string]::Equals($current, $rootFull, [StringComparison]::OrdinalIgnoreCase) -and
        -not (Test-PathUnder -Path $current -Root $rootFull)) { return $false }
    while ($true) {
        try { $attributes = Get-ItemAttributesNoFollow -Path $current } catch { return $false }
        if ($null -ne $attributes -and ($attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        if ([string]::Equals($current, $rootFull, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        $parent = [IO.Path]::GetDirectoryName($current)
        if ([string]::IsNullOrEmpty($parent)) { return $false }
        $current = $parent.TrimEnd('\')
    }
}

function Test-SeatStateSafe {
    $paths = Get-SeatPaths
    foreach ($dir in @($paths.VendorDir, $paths.BaseDir, $paths.StateDir, $paths.ReceiptsDir, $paths.RetainedDir)) {
        try { $attributes = Get-ItemAttributesNoFollow -Path $dir } catch { return $false }
        if ($null -eq $attributes) { continue }
        if (-not (Test-AttributesArePlainDirectory $attributes)) { return $false }
    }
    return $true
}

function Initialize-SeatStateDir {
    $paths = Get-SeatPaths
    foreach ($dir in @($paths.VendorDir, $paths.BaseDir, $paths.StateDir, $paths.ReceiptsDir, $paths.RetainedDir)) {
        if ($null -eq (Get-ItemAttributesNoFollow -Path $dir)) { [void][IO.Directory]::CreateDirectory($dir) }
        if (-not (Test-AttributesArePlainDirectory (Get-ItemAttributesNoFollow -Path $dir))) {
            throw "Seat state path is not a plain directory: $dir"
        }
    }
}

# ---------------------------------------------------------------------------
# State files. Every write and every removal stays inside the state directory,
# which each function derives itself rather than accepting from a caller.
# ---------------------------------------------------------------------------

function Write-StateJson {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][object]$Value)
    $stateDir = (Get-SeatPaths).StateDir
    if (-not (Test-PathUnder -Path $Path -Root $stateDir)) { throw "Refusing to write outside the seat state directory: $Path" }
    $full = [IO.Path]::GetFullPath($Path)
    $temporary = $full + '.new'
    if (-not (Test-SeatStateSafe) -or -not (Test-ReparseFree -Root $stateDir -Path $full) -or
        -not (Test-ReparseFree -Root $stateDir -Path $temporary)) {
        throw "Refusing to write through a link: $full"
    }
    $json = ConvertTo-Json -InputObject $Value -Depth 8
    [IO.File]::WriteAllText($temporary, $json + "`r`n", (New-Object System.Text.UTF8Encoding -ArgumentList $false))
    # A file move inside the state directory: replace the target with the finished copy.
    Move-Item -LiteralPath $temporary -Destination $full -Force
}

function Read-StateJson {
    param([Parameter(Mandatory = $true)][string]$Path)
    return ([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json)
}

function Move-StateFile {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Destination)
    $stateDir = (Get-SeatPaths).StateDir
    foreach ($candidate in @($Path, $Destination)) {
        if (-not (Test-PathUnder -Path $candidate -Root $stateDir) -or -not (Test-ReparseFree -Root $stateDir -Path $candidate)) {
            throw "Refusing to move outside the seat state directory or through a link: $candidate"
        }
    }
    # Only a plain file is ever moved. A folder or link (checked without following it)
    # fails closed so the caller stops instead of retaining something it cannot vouch for.
    $sourceAttributes = Get-ItemAttributesNoFollow -Path $Path
    if ($null -eq $sourceAttributes) { throw "Nothing to move: $Path" }
    if (($sourceAttributes -band [IO.FileAttributes]::Directory) -or ($sourceAttributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing to move a folder or link: $Path"
    }
    if ($null -ne (Get-ItemAttributesNoFollow -Path $Destination)) { throw "Refusing to replace an existing file or link: $Destination" }
    Move-Item -LiteralPath ([IO.Path]::GetFullPath($Path)) -Destination ([IO.Path]::GetFullPath($Destination))
}

function Remove-StateFile {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    $stateDir = (Get-SeatPaths).StateDir
    if (-not (Test-PathUnder -Path $Path -Root $stateDir)) {
        throw "Refusing to remove a file outside the seat state directory: $Path"
    }
    if (-not (Test-SeatStateSafe) -or -not (Test-ReparseFree -Root $stateDir -Path $Path)) {
        throw "Refusing to remove through a link: $Path"
    }
    $full = [IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return }
    Remove-Item -LiteralPath $full
}

function Enter-SeatLock {
    # Serializes Open, PowerOff and Collect across concurrent clicks. Returns an
    # open FileStream (Dispose it to release) or $null if still busy.
    param([int]$WaitSeconds = 15)
    $paths = Get-SeatPaths
    if (-not (Test-ReparseFree -Root $paths.StateDir -Path $paths.LockPath)) { throw 'Refusing a linked seat lock file.' }
    $deadline = [DateTime]::UtcNow.AddSeconds($WaitSeconds)
    while ($true) {
        try {
            return [IO.File]::Open($paths.LockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch {
            if ([DateTime]::UtcNow -ge $deadline) { return $null }
            Start-Sleep -Milliseconds 250
        }
    }
}

# ---------------------------------------------------------------------------
# Pure functions (covered by Seat.Tests.ps1).
# ---------------------------------------------------------------------------

function Resolve-StudioPath {
    # Newest Versions\<dir>\RobloxStudioBeta.exe under the root, or $null.
    # Refuses a linked root, linked version folders, linked executables and
    # anything that resolves outside the root.
    param([string]$VersionsRoot = (Join-Path $env:LOCALAPPDATA 'Roblox\Versions'))
    if ([string]::IsNullOrWhiteSpace($VersionsRoot) -or -not [IO.Path]::IsPathRooted($VersionsRoot)) { return $null }
    if (-not (Test-Path -LiteralPath $VersionsRoot -PathType Container)) { return $null }
    $rootItem = Get-Item -LiteralPath $VersionsRoot -Force
    if (Test-IsReparsePoint $rootItem) { return $null }
    $best = $null
    foreach ($dir in @(Get-ChildItem -LiteralPath $rootItem.FullName -Directory)) {
        if (Test-IsReparsePoint $dir) { continue }
        $candidate = Join-Path $dir.FullName 'RobloxStudioBeta.exe'
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $file = Get-Item -LiteralPath $candidate -Force
        if (Test-IsReparsePoint $file) { continue }
        if (-not (Test-PathUnder -Path $file.FullName -Root $rootItem.FullName)) { continue }
        if ($null -eq $best -or $file.LastWriteTimeUtc -gt $best.LastWriteTimeUtc) { $best = $file }
    }
    if ($null -eq $best) { return $null }
    return $best.FullName
}

function Test-PlacePath {
    # True only for an existing .rbxl/.rbxlx file inside ProjectDir with no
    # reparse point anywhere from the file up to and including ProjectDir.
    param([string]$Path, [string]$ProjectDir)
    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($ProjectDir)) { return $false }
    try {
        if (-not [IO.Path]::IsPathRooted($Path) -or -not [IO.Path]::IsPathRooted($ProjectDir)) { return $false }
        $full = [IO.Path]::GetFullPath($Path)
        $projectFull = [IO.Path]::GetFullPath($ProjectDir).TrimEnd('\')
    } catch {
        return $false
    }
    $extension = [IO.Path]::GetExtension($full)
    if (-not ($extension -eq '.rbxl' -or $extension -eq '.rbxlx')) { return $false }
    if (-not (Test-PathUnder -Path $full -Root $projectFull)) { return $false }
    if (-not (Test-Path -LiteralPath $projectFull -PathType Container)) { return $false }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $false }
    return (Test-ReparseFree -Root $projectFull -Path $full)
}

function Get-SessionAssessment {
    # Returns { status; reason }:
    #   owned     identity-match  the recorded process is alive: same PID, same name, exact same start ticks.
    #   finished  pid-gone        no process has the recorded PID.
    #             exited          the recorded process has exited.
    #             earlier-boot    the record is from an earlier boot; nothing from that boot can still run.
    #   unknown   reused          the PID is held by a process whose name or exact start time was READ and
    #                             differs. A PID belongs to one live process, so the recorded Studio has ended.
    #             unverifiable    the record is malformed or out of range, or the identity could not be read.
    #                             Nothing can be concluded; callers must not act as if Studio has ended.
    param([object]$Record, [object]$Process, [object]$CurrentBootTicks = $null)
    if ($null -eq $Record) { return [PSCustomObject]@{ status = 'unknown'; reason = 'unverifiable' } }
    $recordedPid = [long]0
    $recordedStart = [long]0
    if (-not [long]::TryParse([string]$Record.pid, [ref]$recordedPid) -or $recordedPid -le 0 -or $recordedPid -gt [int]::MaxValue) {
        return [PSCustomObject]@{ status = 'unknown'; reason = 'unverifiable' }
    }
    if (-not [long]::TryParse([string]$Record.start_ticks, [ref]$recordedStart) -or $recordedStart -le 0) {
        return [PSCustomObject]@{ status = 'unknown'; reason = 'unverifiable' }
    }
    if ($null -eq $Process) { return [PSCustomObject]@{ status = 'finished'; reason = 'pid-gone' } }
    $observedId = [long]0
    try { $observedId = [long]$Process.Id } catch { return [PSCustomObject]@{ status = 'unknown'; reason = 'unverifiable' } }
    if ($observedId -ne $recordedPid) { return [PSCustomObject]@{ status = 'unknown'; reason = 'unverifiable' } }
    # Exit state first: an exited process (even a leftover handle whose name and start
    # time can no longer be read) means nothing with this PID is running any more.
    $exitKnown = $false
    $exited = $false
    try {
        $exited = [bool]$Process.HasExited
        $exitKnown = $true
    } catch {
        $exitKnown = $false
    }
    if ($exitKnown -and $exited) { return [PSCustomObject]@{ status = 'finished'; reason = 'exited' } }
    $nameKnown = $false
    $observedName = ''
    try {
        $observedName = [string]$Process.ProcessName
        $nameKnown = $true
    } catch {
        $nameKnown = $false
    }
    $startKnown = $false
    $observedStart = [long]0
    try {
        $observedStart = [long]$Process.StartTime.ToUniversalTime().Ticks
        $startKnown = $true
    } catch {
        $startKnown = $false
    }
    $mismatch = $null
    if (($nameKnown -and $observedName -ne 'RobloxStudioBeta') -or ($startKnown -and $observedStart -ne $recordedStart)) {
        $mismatch = 'reused'
    } elseif (-not $nameKnown -or -not $startKnown) {
        $mismatch = 'unverifiable'
    }
    if ($null -eq $mismatch) {
        if (-not $exitKnown) { return [PSCustomObject]@{ status = 'unknown'; reason = 'unverifiable' } }
        return [PSCustomObject]@{ status = 'owned'; reason = 'identity-match' }
    }
    if ($null -ne $CurrentBootTicks -and $null -ne $Record.boot_ticks) {
        $recordedBoot = [long]0
        if ([long]::TryParse([string]$Record.boot_ticks, [ref]$recordedBoot) -and $recordedBoot -gt 0) {
            if ([Math]::Abs($recordedBoot - [long]$CurrentBootTicks) -gt [TimeSpan]::FromMinutes(5).Ticks) {
                return [PSCustomObject]@{ status = 'finished'; reason = 'earlier-boot' }
            }
        }
    }
    return [PSCustomObject]@{ status = 'unknown'; reason = $mismatch }
}

function Test-OwnedSession {
    # "owned" | "finished" | "unknown"; Get-SessionAssessment gives the reason.
    param([object]$Record, [object]$Process, [object]$CurrentBootTicks = $null)
    return (Get-SessionAssessment -Record $Record -Process $Process -CurrentBootTicks $CurrentBootTicks).status
}

function Get-PowerCommand {
    # Never includes a force switch: Windows still lets apps with unsaved work object.
    param([Parameter(Mandatory = $true)][string]$PowerAction)
    if ($PowerAction -ceq 'shutdown') { return @('shutdown.exe', '/s', '/t', '0') }
    if ($PowerAction -ceq 'signout') { return @('shutdown.exe', '/l') }
    throw "power_action must be 'shutdown' or 'signout'."
}

function Get-StudioLaunchArguments {
    # The Studio command-line form is UNVERIFIED until the real-device P3 run.
    # This is the only place that decides it: the place path, quoted, as the
    # single argument. Change this one line if P3 shows another form is needed.
    param([Parameter(Mandatory = $true)][string]$PlacePath)
    if ($PlacePath.Contains('"')) { throw 'A place path cannot contain a double quote.' }
    return @('"' + $PlacePath + '"')
}

function Get-SeatShortcutArguments {
    # Arguments for powershell.exe in the kiosk shortcuts. Execution policy is
    # left exactly as the administrator configured it.
    param(
        [Parameter(Mandatory = $true)][string]$SeatScript,
        [Parameter(Mandatory = $true)][ValidateSet('Open', 'PowerOff')][string]$Action
    )
    if ($SeatScript.Contains('"') -or -not [IO.Path]::IsPathRooted($SeatScript)) {
        throw 'The seat script path must be absolute and cannot contain a double quote.'
    }
    return '-NoProfile -WindowStyle Hidden -File "' + $SeatScript + '" -Action ' + $Action
}

function ConvertTo-SeatConfig {
    param([Parameter(Mandatory = $true)][string]$Json)
    $raw = $Json | ConvertFrom-Json
    if ($null -eq $raw -or $raw -is [array] -or -not ($raw -is [PSCustomObject])) { throw 'The seat config must be a JSON object.' }
    $allowed = @('schema_version', 'place_path', 'project_dir', 'power_action', 'close_timeout_seconds')
    foreach ($property in $raw.PSObject.Properties) {
        if ($allowed -cnotcontains $property.Name) { throw "Unknown seat config key: $($property.Name)" }
    }
    $version = $raw.schema_version
    if (-not ($version -is [int] -or $version -is [long]) -or $version -ne 1) { throw 'schema_version must be 1.' }
    foreach ($name in @('place_path', 'project_dir')) {
        $value = $raw.$name
        if (-not ($value -is [string]) -or [string]::IsNullOrWhiteSpace($value)) { throw "$name must be a non-empty string." }
    }
    $powerAction = 'shutdown'
    if ($null -ne $raw.power_action) {
        $value = $raw.power_action
        if (-not ($value -is [string]) -or -not ($value -ceq 'shutdown' -or $value -ceq 'signout')) {
            throw "power_action must be 'shutdown' or 'signout'."
        }
        $powerAction = $value
    }
    $timeout = 60
    if ($null -ne $raw.close_timeout_seconds) {
        $value = $raw.close_timeout_seconds
        if (-not ($value -is [int] -or $value -is [long]) -or $value -lt 5 -or $value -gt 600) {
            throw 'close_timeout_seconds must be a whole number from 5 to 600.'
        }
        $timeout = [int]$value
    }
    return [PSCustomObject]@{
        schema_version        = 1
        place_path            = $raw.place_path
        project_dir           = $raw.project_dir
        power_action          = $powerAction
        close_timeout_seconds = $timeout
    }
}

function Read-SeatConfig {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not [IO.Path]::IsPathRooted($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Seat config not found: $Path"
    }
    $item = Get-Item -LiteralPath $Path -Force
    if (Test-IsReparsePoint $item) { throw "Seat config is a link: $Path" }
    return (ConvertTo-SeatConfig -Json ([IO.File]::ReadAllText($item.FullName, [Text.Encoding]::UTF8)))
}

function New-SessionRecord {
    param(
        [Parameter(Mandatory = $true)][object]$Process,
        [Parameter(Mandatory = $true)][string]$PlacePath,
        [string]$StudioPath = '',
        [object]$BootTicks = $null
    )
    $startUtc = $Process.StartTime.ToUniversalTime()
    return [ordered]@{
        schema_version = 1
        pid            = [long]$Process.Id
        start_ticks    = [long]$startUtc.Ticks
        process_name   = [string]$Process.ProcessName
        place_path     = $PlacePath
        studio_path    = $StudioPath
        started_utc    = $startUtc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        boot_ticks     = $BootTicks
    }
}

function Test-SameSession {
    param([object]$Left, [object]$Right)
    if ($null -eq $Left -or $null -eq $Right) { return $false }
    return (([string]$Left.pid -eq [string]$Right.pid) -and ([string]$Left.start_ticks -eq [string]$Right.start_ticks))
}

function Get-ReceiptName {
    # session-<started_utc as yyyyMMddTHHmmssZ>-<pid>.json
    param([Parameter(Mandatory = $true)][object]$Record)
    $recordedPid = [long]0
    if (-not [long]::TryParse([string]$Record.pid, [ref]$recordedPid) -or $recordedPid -le 0) { throw 'The record has no valid pid.' }
    $value = $Record.started_utc
    if ($value -is [datetime]) {
        $started = $value.ToUniversalTime()
    } else {
        $started = [datetime]::ParseExact([string]$value, "yyyy-MM-dd'T'HH:mm:ss'Z'",
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal')
    }
    $stamp = $started.ToString("yyyyMMdd'T'HHmmss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    return ('session-' + $stamp + '-' + $recordedPid + '.json')
}

function Test-ReceiptName {
    param([string]$Name)
    return ($Name -cmatch '^session-\d{8}T\d{6}Z-\d+\.json$')
}

# ---------------------------------------------------------------------------
# Session inventory and collection.
# ---------------------------------------------------------------------------

function Get-SeatProcess {
    # Looks up the recorded PID only. Processes are never selected by name.
    param([Parameter(Mandatory = $true)][int]$Id)
    return (Get-Process -Id $Id -ErrorAction SilentlyContinue)
}

function Get-CurrentBootTicks {
    try {
        return (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime().Ticks
    } catch {
        return $null
    }
}

function Get-SeatInventory {
    # status: none | owned | finished | unknown. For unknown, unknown_reason is
    # "reused" (the recorded Studio provably ended) or "unverifiable" (no conclusion).
    $paths = Get-SeatPaths
    $result = [PSCustomObject]@{ status = 'none'; unknown_reason = ''; reason = ''; record = $null; process = $null }
    if (-not (Test-SeatStateSafe)) {
        $result.status = 'unknown'
        $result.unknown_reason = 'unverifiable'
        $result.reason = 'The seat state directory contains a link; nothing was changed.'
        return $result
    }
    $recordAttributes = $null
    try {
        $recordAttributes = Get-ItemAttributesNoFollow -Path $paths.RecordPath
    } catch {
        $result.status = 'unknown'
        $result.unknown_reason = 'unverifiable'
        $result.reason = 'The session record could not be inspected; retained.'
        return $result
    }
    if ($null -eq $recordAttributes) { return $result }
    if (($recordAttributes -band [IO.FileAttributes]::ReparsePoint) -or ($recordAttributes -band [IO.FileAttributes]::Directory) -or
        -not (Test-ReparseFree -Root $paths.StateDir -Path $paths.RecordPath)) {
        $result.status = 'unknown'
        $result.unknown_reason = 'unverifiable'
        $result.reason = 'The session record is a link or a folder; retained.'
        return $result
    }
    try {
        $result.record = Read-StateJson -Path $paths.RecordPath
    } catch {
        $result.status = 'unknown'
        $result.unknown_reason = 'unverifiable'
        $result.reason = 'The session record could not be read; retained.'
        return $result
    }
    $recordedPid = [long]0
    if ([long]::TryParse([string]$result.record.pid, [ref]$recordedPid) -and $recordedPid -gt 0 -and $recordedPid -le [int]::MaxValue) {
        $result.process = Get-SeatProcess -Id ([int]$recordedPid)
    }
    $assessment = Get-SessionAssessment -Record $result.record -Process $result.process -CurrentBootTicks (Get-CurrentBootTicks)
    $result.status = $assessment.status
    if ($assessment.status -eq 'unknown') {
        $result.unknown_reason = $assessment.reason
        if ($assessment.reason -eq 'reused') {
            $result.reason = 'The recorded PID now belongs to a different process, so the recorded Studio has ended; retained.'
        } else {
            $result.reason = 'The session record is malformed or its process identity could not be read; retained.'
        }
    }
    if ($result.status -ne 'owned') { $result.process = $null }
    return $result
}

function Remove-OldReceipts {
    # Keeps the newest receipts by name. Only names this script writes are
    # considered; linked files are reported and left alone.
    param([int]$Keep = 50)
    $paths = Get-SeatPaths
    $result = [PSCustomObject]@{ removed = @(); skipped_links = @() }
    if (-not (Test-Path -LiteralPath $paths.ReceiptsDir -PathType Container)) { return $result }
    if (-not (Test-SeatStateSafe)) { throw 'The seat state directory contains a link; receipts were not pruned.' }
    $names = @()
    foreach ($file in @(Get-ChildItem -LiteralPath $paths.ReceiptsDir -File)) {
        if (-not (Test-ReceiptName -Name $file.Name)) { continue }
        if (Test-IsReparsePoint $file) {
            $result.skipped_links += $file.Name
            continue
        }
        $names += $file.Name
    }
    $sorted = [string[]]$names
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    [Array]::Reverse($sorted)
    for ($i = $Keep; $i -lt $sorted.Count; $i++) {
        Remove-StateFile -Path (Join-Path $paths.ReceiptsDir $sorted[$i])
        $result.removed += $sorted[$i]
    }
    return $result
}

function Invoke-SeatCollectCore {
    # Caller holds the seat lock. Collects only a provably finished session.
    param([switch]$StopRequested)
    $paths = Get-SeatPaths
    $inventory = Get-SeatInventory
    $outcome = [PSCustomObject]@{
        status         = $inventory.status
        unknown_reason = $inventory.unknown_reason
        reason         = $inventory.reason
        record         = $inventory.record
        process        = $inventory.process
        receipt        = $null
        pruned         = $null
    }
    if ($inventory.status -eq 'finished') {
        $name = $null
        try { $name = Get-ReceiptName -Record $inventory.record } catch { $name = $null }
        if ($null -eq $name) {
            $outcome.status = 'unknown'
            $outcome.unknown_reason = 'unverifiable'
            $outcome.reason = 'The finished session record has no valid start time; retained.'
        } else {
            $receiptPath = Join-Path $paths.ReceiptsDir $name
            Write-StateJson -Path $receiptPath -Value ([ordered]@{
                    schema_version = 1
                    status         = 'collected'
                    collected_utc  = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                    stop_requested = [bool]$StopRequested
                    record         = $inventory.record
                    decision       = 'Owned Studio session ended; record archived. Nothing outside the seat state directory was changed and nothing was closed without asking.'
                })
            Remove-StateFile -Path $paths.RecordPath
            $outcome.status = 'collected'
            $outcome.receipt = $receiptPath
        }
    }
    $outcome.pruned = Remove-OldReceipts
    return $outcome
}

function Move-RecordToRetained {
    # Keeps an unknown record for audit instead of overwriting it.
    param([object]$Record)
    $paths = Get-SeatPaths
    $name = $null
    try { $name = Get-ReceiptName -Record $Record } catch { $name = 'session-unreadable-' + [DateTime]::UtcNow.Ticks + '.json' }
    $destination = Join-Path $paths.RetainedDir $name
    if ($null -ne (Get-ItemAttributesNoFollow -Path $destination)) {
        $destination = Join-Path $paths.RetainedDir ('retained-' + [DateTime]::UtcNow.Ticks + '-' + $name)
    }
    Move-StateFile -Path $paths.RecordPath -Destination $destination
    return $destination
}

# ---------------------------------------------------------------------------
# Process interaction (kept small so tests can replace it).
# ---------------------------------------------------------------------------

function Start-StudioProcess {
    param(
        [Parameter(Mandatory = $true)][string]$StudioPath,
        [Parameter(Mandatory = $true)][string]$PlacePath,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory
    )
    $arguments = Get-StudioLaunchArguments -PlacePath $PlacePath
    return (Start-Process -FilePath $StudioPath -ArgumentList $arguments -WorkingDirectory $WorkingDirectory -PassThru)
}

function Show-StudioWindow {
    param([Parameter(Mandatory = $true)][int]$ProcessId)
    $shell = $null
    try {
        $shell = New-Object -ComObject WScript.Shell
        [void]$shell.AppActivate($ProcessId)
    } catch {
        # Bringing the window forward is a convenience; Studio keeps running either way.
        Write-Verbose ('Could not bring Studio forward: ' + $_.Exception.Message)
    } finally {
        if ($null -ne $shell) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($shell) }
    }
}

function Request-StudioClose {
    # Asks politely, exactly like clicking the window's close button. Studio
    # shows its own save prompt for unsaved work. Returns $true only if the
    # process has really exited within the timeout; it is never ended any other way.
    param([Parameter(Mandatory = $true)][object]$Process, [Parameter(Mandatory = $true)][int]$TimeoutSeconds)
    $asked = $false
    try { $asked = [bool]$Process.CloseMainWindow() } catch { $asked = $false }
    if (-not $asked) {
        try { return [bool]$Process.HasExited } catch { return $false }
    }
    try { return [bool]$Process.WaitForExit($TimeoutSeconds * 1000) } catch { return $false }
}

function Invoke-PowerCommand {
    param([Parameter(Mandatory = $true)][string[]]$Command)
    if ($Command.Count -lt 2 -or $Command[0] -cne 'shutdown.exe') { throw 'Unexpected power command.' }
    $executable = Join-Path ([Environment]::SystemDirectory) 'shutdown.exe'
    if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) { throw "shutdown.exe was not found at $executable" }
    $arguments = @($Command | Select-Object -Skip 1)
    $null = & $executable @arguments
    return ($LASTEXITCODE -eq 0)
}

# ---------------------------------------------------------------------------
# Actions.
# ---------------------------------------------------------------------------

function Invoke-SeatOpen {
    [CmdletBinding()]
    param([string]$ConfigPath = '')
    $paths = Get-SeatPaths -ConfigPath $ConfigPath
    Initialize-SeatStateDir
    $lock = Enter-SeatLock
    if ($null -eq $lock) { return 'busy' }
    $outcome = $null
    $focusId = 0
    try {
        $collected = Invoke-SeatCollectCore
        if ($collected.status -eq 'owned') {
            $focusId = [int]$collected.process.Id
            $outcome = 'focused'
        } else {
            $config = $null
            try { $config = Read-SeatConfig -Path $paths.ConfigPath } catch { $outcome = 'config-error' }
            if ($null -eq $outcome -and -not (Test-PlacePath -Path $config.place_path -ProjectDir $config.project_dir)) {
                $outcome = 'place-missing'
            }
            $studio = $null
            if ($null -eq $outcome) {
                $studio = Resolve-StudioPath
                if ($null -eq $studio) { $outcome = 'studio-missing' }
            }
            if ($null -eq $outcome) {
                if ($collected.status -eq 'unknown') { $null = Move-RecordToRetained -Record $collected.record }
                $place = [IO.Path]::GetFullPath($config.place_path)
                $process = Start-StudioProcess -StudioPath $studio -PlacePath $place -WorkingDirectory ([IO.Path]::GetFullPath($config.project_dir))
                $record = New-SessionRecord -Process $process -PlacePath $place -StudioPath $studio -BootTicks (Get-CurrentBootTicks)
                Write-StateJson -Path $paths.RecordPath -Value $record
                $outcome = 'started'
            }
        }
    } finally {
        $lock.Dispose()
    }
    switch ($outcome) {
        'focused' { Show-StudioWindow -ProcessId $focusId }
        'config-error' { Show-SeatMessage -Text (Get-SeatMessage -Name 'NeedsHelp') -Icon 'Warning' }
        'place-missing' { Show-SeatMessage -Text (Get-SeatMessage -Name 'PlaceMissing') -Icon 'Warning' }
        'studio-missing' { Show-SeatMessage -Text (Get-SeatMessage -Name 'StudioMissing') -Icon 'Warning' }
    }
    return $outcome
}

function New-PowerOffDryRunResult {
    param([string]$Outcome, [bool]$WouldCloseStudio = $false, [bool]$WouldCollect = $false, [string]$PowerCommand = '')
    return [PSCustomObject]@{
        outcome            = $Outcome
        would_close_studio = $WouldCloseStudio
        would_collect      = $WouldCollect
        power_command      = $PowerCommand
    }
}

function Get-PowerOffDryRunPlan {
    # Read-only. The same inventory read and the same unverifiable abort as the real
    # Power off, but it never asks Studio to close, never collects or writes state,
    # never takes the lock, shows no message and never runs the power command.
    param([Parameter(Mandatory = $true)][object]$Config)
    $inventory = Get-SeatInventory
    if ($inventory.status -eq 'unknown' -and $inventory.unknown_reason -cne 'reused') {
        return (New-PowerOffDryRunResult -Outcome 'unverifiable')
    }
    $owned = ($inventory.status -eq 'owned')
    $command = (Get-PowerCommand -PowerAction $Config.power_action) -join ' '
    return (New-PowerOffDryRunResult -Outcome 'dry-run' -WouldCloseStudio $owned `
            -WouldCollect ($owned -or $inventory.status -eq 'finished') -PowerCommand $command)
}

function Invoke-SeatPowerOff {
    [CmdletBinding()]
    param([string]$ConfigPath = '', [switch]$DryRun, [string]$TestDecision = '')
    if ($TestDecision -and $TestDecision -ne 'Yes' -and $TestDecision -ne 'No') { throw "-TestDecision must be 'Yes' or 'No'." }
    if ($TestDecision -and -not $DryRun) { throw '-TestDecision is allowed only with -DryRun.' }
    $paths = Get-SeatPaths -ConfigPath $ConfigPath
    $config = $null
    try {
        $config = Read-SeatConfig -Path $paths.ConfigPath
    } catch {
        if ($DryRun) { return (New-PowerOffDryRunResult -Outcome 'config-error') }
        Show-SeatMessage -Text (Get-SeatMessage -Name 'NeedsHelp') -Icon 'Warning'
        return 'config-error'
    }
    $question = Get-SeatMessage -Name 'ConfirmPowerOff'
    if ($DryRun) { $question = 'TEST ONLY - this computer will stay on.' + "`r`n`r`n" + $question }
    if ($TestDecision) {
        $confirmed = ($TestDecision -eq 'Yes')
    } else {
        $confirmed = Show-SeatConfirm -Text $question
    }
    if (-not $confirmed) {
        if ($DryRun) { return (New-PowerOffDryRunResult -Outcome 'cancelled') }
        return 'cancelled'
    }
    # A dry run stops here: it reports what would happen and changes nothing.
    if ($DryRun) { return (Get-PowerOffDryRunPlan -Config $config) }
    Initialize-SeatStateDir
    $lock = Enter-SeatLock
    if ($null -eq $lock) {
        Show-SeatMessage -Text (Get-SeatMessage -Name 'Busy') -Icon 'Information'
        return 'busy'
    }
    $outcome = $null
    $closedStudio = $false
    try {
        $inventory = Get-SeatInventory
        if ($inventory.status -eq 'owned') {
            # Re-read the identity immediately before acting on the process.
            $again = Get-SeatInventory
            if ($again.status -ne 'owned' -or -not (Test-SameSession -Left $inventory.record -Right $again.record)) {
                $outcome = 'changed'
            } elseif (Request-StudioClose -Process $again.process -TimeoutSeconds $config.close_timeout_seconds) {
                $closedStudio = $true
            } else {
                $outcome = 'still-open'
            }
        } elseif ($inventory.status -eq 'unknown' -and $inventory.unknown_reason -cne 'reused') {
            # Only a provably reused PID shows the recorded Studio has ended. A linked,
            # unreadable or unreadable-identity record proves nothing: stop here.
            $outcome = 'unverifiable'
        }
        if ($null -eq $outcome) {
            $collected = Invoke-SeatCollectCore -StopRequested:$closedStudio
            if ($collected.status -eq 'owned') {
                $outcome = 'still-open'
            } elseif ($collected.status -eq 'unknown' -and $collected.unknown_reason -cne 'reused') {
                $outcome = 'unverifiable'
            }
        }
    } finally {
        $lock.Dispose()
    }
    if ($outcome -eq 'unverifiable') {
        Show-SeatMessage -Text (Get-SeatMessage -Name 'NeedsHelp') -Icon 'Warning'
        return 'unverifiable'
    }
    if ($null -ne $outcome) {
        # Never power off over an open Studio: the learner saves or closes it first.
        Show-SeatMessage -Text (Get-SeatMessage -Name 'StudioStillOpen') -Icon 'Warning'
        return $outcome
    }
    if (-not (Invoke-PowerCommand -Command (Get-PowerCommand -PowerAction $config.power_action))) {
        Show-SeatMessage -Text (Get-SeatMessage -Name 'PowerFailed') -Icon 'Warning'
        return 'power-failed'
    }
    return 'powering-off'
}

function Get-SeatStatusReport {
    $paths = Get-SeatPaths
    $inventory = Get-SeatInventory
    $retained = @()
    $receiptCount = 0
    if (Test-SeatStateSafe) {
        if (Test-Path -LiteralPath $paths.RetainedDir -PathType Container) {
            $retained = @(Get-ChildItem -LiteralPath $paths.RetainedDir -File | ForEach-Object { $_.Name })
        }
        if (Test-Path -LiteralPath $paths.ReceiptsDir -PathType Container) {
            $receiptCount = @(Get-ChildItem -LiteralPath $paths.ReceiptsDir -File | Where-Object { Test-ReceiptName -Name $_.Name }).Count
        }
    }
    return [ordered]@{
        action    = 'status'
        status         = $inventory.status
        unknown_reason = $inventory.unknown_reason
        reason         = $inventory.reason
        record         = $inventory.record
        retained       = $retained
        receipts       = $receiptCount
        state_dir      = $paths.StateDir
    }
}

function Write-SeatLastError {
    param([string]$Action, [string]$Message)
    try {
        Initialize-SeatStateDir
        Write-StateJson -Path (Get-SeatPaths).ErrorPath -Value ([ordered]@{
                utc     = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                action  = $Action
                message = $Message
            })
    } catch {
        [Console]::Error.WriteLine('Could not record the error: ' + $_.Exception.Message)
    }
}

function Invoke-SeatMain {
    param([string]$Action, [string]$ConfigPath, [switch]$DryRun, [string]$TestDecision = '')
    if ($env:OS -ne 'Windows_NT') { throw 'The seat scripts require Windows.' }
    if (($DryRun -or $TestDecision) -and $Action -ne 'PowerOff') { throw '-DryRun and -TestDecision apply only to -Action PowerOff.' }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        if ($identity.User.Value -eq 'S-1-5-18') { throw 'Run the seat as the learner account, not SYSTEM.' }
    } finally {
        $identity.Dispose()
    }
    switch ($Action) {
        'Status' {
            ConvertTo-Json -InputObject (Get-SeatStatusReport) -Depth 8
        }
        'Collect' {
            Initialize-SeatStateDir
            $lock = Enter-SeatLock
            if ($null -eq $lock) {
                ConvertTo-Json -InputObject ([ordered]@{ action = 'collect'; status = 'busy' }) -Depth 8
                return
            }
            try { $collected = Invoke-SeatCollectCore } finally { $lock.Dispose() }
            ConvertTo-Json -InputObject ([ordered]@{
                    action        = 'collect'
                    status        = $collected.status
                    unknown_reason = $collected.unknown_reason
                    reason        = $collected.reason
                    record        = $collected.record
                    receipt       = $collected.receipt
                    pruned        = @($collected.pruned.removed)
                    skipped_links = @($collected.pruned.skipped_links)
                }) -Depth 8
        }
        'Open' { $null = Invoke-SeatOpen -ConfigPath $ConfigPath }
        'PowerOff' {
            $result = Invoke-SeatPowerOff -ConfigPath $ConfigPath -DryRun:$DryRun -TestDecision $TestDecision
            if ($DryRun) {
                ConvertTo-Json -InputObject ([ordered]@{
                        action             = 'poweroff'
                        dry_run            = $true
                        test_decision      = $TestDecision
                        outcome            = $result.outcome
                        would_close_studio = $result.would_close_studio
                        would_collect      = $result.would_collect
                        power_command      = $result.power_command
                        executed           = $false
                    }) -Depth 8
            }
        }
        default { throw 'Usage: Seat.ps1 -Action Open|PowerOff|Collect|Status [-ConfigPath <path>] [-DryRun [-TestDecision Yes|No]]' }
    }
}

function Invoke-SeatEntry {
    # Runs one action and turns any failure into the learner-facing outcome: last-error.json,
    # the "ask a grown-up" message for Open/PowerOff (JSON for Collect/Status), exit code 1.
    param([string]$Action, [string]$ConfigPath, [switch]$DryRun, [string]$TestDecision = '', [ref]$ExitCode)
    $ExitCode.Value = 0
    try {
        Invoke-SeatMain -Action $Action -ConfigPath $ConfigPath -DryRun:$DryRun -TestDecision $TestDecision
    } catch {
        $failure = $_.Exception.Message
        Write-SeatLastError -Action $Action -Message $failure
        if ($Action -eq 'Open' -or $Action -eq 'PowerOff') {
            try { Show-SeatMessage -Text (Get-SeatMessage -Name 'NeedsHelp') -Icon 'Warning' } catch { [Console]::Error.WriteLine($failure) }
        } else {
            ConvertTo-Json -InputObject ([ordered]@{ action = $Action; status = 'error'; message = $failure }) -Depth 8
        }
        [Console]::Error.WriteLine($failure)
        $ExitCode.Value = 1
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $seatExitCode = 0
    Invoke-SeatEntry -Action $Action -ConfigPath $ConfigPath -DryRun:$DryRun -TestDecision $TestDecision -ExitCode ([ref]$seatExitCode)
    exit $seatExitCode
}
