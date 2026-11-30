#Requires -Version 5.1
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
# Pester 5 tests for Seat.ps1. Run on Windows from the repository root:
#   Invoke-Pester -Path .\windows\Seat.Tests.ps1 -Output Detailed
# Every test uses fake trees under TestDrive: and a redirected LOCALAPPDATA.
# Nothing here starts Studio, closes a window or powers anything off.

BeforeAll {
    . (Join-Path $PSScriptRoot 'Seat.ps1')

    $script:SavedLocalAppData = $env:LOCALAPPDATA
    $script:TestStart = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc)

    function New-TestJunction {
        param([string]$Path, [string]$Target)
        try {
            $null = New-Item -ItemType Junction -Path $Path -Value $Target -ErrorAction Stop
            return $true
        } catch {
            return $false
        }
    }

    function New-TestDirectory {
        param([string]$Path)
        $null = New-Item -ItemType Directory -Path $Path
        return (Get-Item -LiteralPath $Path).FullName
    }

    function Use-TestSeatHome {
        $env:LOCALAPPDATA = New-TestDirectory (Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N')))
        $env:SEAT_TEST_FLAG = Join-Path $env:LOCALAPPDATA 'studio-closed.flag'
        Initialize-SeatStateDir
    }

    function Write-TestConfig {
        param([string]$PowerAction = 'shutdown', [switch]$MissingPlace)
        $project = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'Projects')
        $place = Join-Path $project 'Lesson.rbxl'
        if (-not $MissingPlace) { Set-Content -LiteralPath $place -Value 'place' }
        $json = [ordered]@{
            schema_version        = 1
            place_path            = $place
            project_dir           = $project
            power_action          = $PowerAction
            close_timeout_seconds = 5
        } | ConvertTo-Json
        Set-Content -LiteralPath (Get-SeatPaths).ConfigPath -Value $json -Encoding UTF8
    }

    function Write-TestRecord {
        param([long]$StartTicks = $script:TestStart.Ticks)
        Write-StateJson -Path (Get-SeatPaths).RecordPath -Value ([ordered]@{
                schema_version = 1
                pid            = 4242
                start_ticks    = $StartTicks
                process_name   = 'RobloxStudioBeta'
                place_path     = 'C:\Learner\Lesson.rbxl'
                started_utc    = '2026-11-30T10:00:00Z'
                boot_ticks     = $null
            })
    }
}

AfterAll {
    $env:LOCALAPPDATA = $script:SavedLocalAppData
    $env:SEAT_TEST_FLAG = $null
}

Describe 'Resolve-StudioPath' {
    It 'returns the newest RobloxStudioBeta.exe under the versions root' {
        $root = New-TestDirectory (Join-Path $TestDrive 'Versions-newest')
        foreach ($name in @('version-old', 'version-new', 'version-player')) { $null = New-TestDirectory (Join-Path $root $name) }
        $old = Join-Path $root 'version-old\RobloxStudioBeta.exe'
        $new = Join-Path $root 'version-new\RobloxStudioBeta.exe'
        Set-Content -LiteralPath $old -Value 'old'
        Set-Content -LiteralPath $new -Value 'new'
        Set-Content -LiteralPath (Join-Path $root 'version-player\RobloxPlayerBeta.exe') -Value 'player'
        (Get-Item -LiteralPath $old).LastWriteTimeUtc = [datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        (Get-Item -LiteralPath $new).LastWriteTimeUtc = [datetime]::new(2026, 6, 1, 0, 0, 0, [DateTimeKind]::Utc)
        Resolve-StudioPath -VersionsRoot $root | Should -Be (Get-Item -LiteralPath $new).FullName
    }

    It 'returns $null when Studio is not installed' {
        $root = New-TestDirectory (Join-Path $TestDrive 'Versions-empty')
        Resolve-StudioPath -VersionsRoot $root | Should -BeNullOrEmpty
        Resolve-StudioPath -VersionsRoot (Join-Path $TestDrive 'Versions-missing') | Should -BeNullOrEmpty
        Resolve-StudioPath -VersionsRoot 'Roblox\Versions' | Should -BeNullOrEmpty
    }

    It 'ignores a linked version folder that points outside the root' {
        $root = New-TestDirectory (Join-Path $TestDrive 'Versions-linked-child')
        $inside = New-TestDirectory (Join-Path $root 'version-real')
        $outside = New-TestDirectory (Join-Path $TestDrive 'Outside-version')
        Set-Content -LiteralPath (Join-Path $inside 'RobloxStudioBeta.exe') -Value 'real'
        Set-Content -LiteralPath (Join-Path $outside 'RobloxStudioBeta.exe') -Value 'planted'
        (Get-Item -LiteralPath (Join-Path $inside 'RobloxStudioBeta.exe')).LastWriteTimeUtc = [datetime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        (Get-Item -LiteralPath (Join-Path $outside 'RobloxStudioBeta.exe')).LastWriteTimeUtc = [datetime]::new(2026, 12, 1, 0, 0, 0, [DateTimeKind]::Utc)
        if (-not (New-TestJunction -Path (Join-Path $root 'version-link') -Target $outside)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        Resolve-StudioPath -VersionsRoot $root | Should -Be (Join-Path $inside 'RobloxStudioBeta.exe')
    }

    It 'refuses a versions root that is itself a link' {
        $real = New-TestDirectory (Join-Path $TestDrive 'Versions-real-target')
        $null = New-TestDirectory (Join-Path $real 'version-a')
        Set-Content -LiteralPath (Join-Path $real 'version-a\RobloxStudioBeta.exe') -Value 'x'
        $link = Join-Path $TestDrive 'Versions-root-link'
        if (-not (New-TestJunction -Path $link -Target $real)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        Resolve-StudioPath -VersionsRoot $link | Should -BeNullOrEmpty
    }
}

Describe 'Test-PlacePath' {
    BeforeAll {
        $script:Project = New-TestDirectory (Join-Path $TestDrive 'Project')
        $null = New-TestDirectory (Join-Path $script:Project 'Lessons')
        foreach ($name in @('Game.rbxl', 'Game.rbxlx', 'Lessons\Obby.rbxl', 'Model.rbxm', 'Notes.txt', 'Game.rbxl.txt')) {
            Set-Content -LiteralPath (Join-Path $script:Project $name) -Value 'x'
        }
        $script:Sibling = New-TestDirectory (Join-Path $TestDrive 'Project2')
        Set-Content -LiteralPath (Join-Path $script:Sibling 'Game.rbxl') -Value 'x'
    }

    It 'accepts an existing .rbxl or .rbxlx inside the project folder' {
        Test-PlacePath -Path (Join-Path $script:Project 'Game.rbxl') -ProjectDir $script:Project | Should -BeTrue
        Test-PlacePath -Path (Join-Path $script:Project 'Game.rbxlx') -ProjectDir $script:Project | Should -BeTrue
        Test-PlacePath -Path (Join-Path $script:Project 'Lessons\Obby.rbxl') -ProjectDir ($script:Project + '\') | Should -BeTrue
    }

    It 'rejects the wrong extension' {
        foreach ($name in @('Model.rbxm', 'Notes.txt', 'Game.rbxl.txt')) {
            Test-PlacePath -Path (Join-Path $script:Project $name) -ProjectDir $script:Project | Should -BeFalse
        }
    }

    It 'rejects a place outside the project folder' {
        Test-PlacePath -Path (Join-Path $script:Sibling 'Game.rbxl') -ProjectDir $script:Project | Should -BeFalse
        Test-PlacePath -Path (Join-Path $script:Project '..\Project2\Game.rbxl') -ProjectDir $script:Project | Should -BeFalse
        Test-PlacePath -Path 'Game.rbxl' -ProjectDir $script:Project | Should -BeFalse
    }

    It 'rejects a place that does not exist' {
        Test-PlacePath -Path (Join-Path $script:Project 'Missing.rbxl') -ProjectDir $script:Project | Should -BeFalse
    }

    It 'rejects a place reached through a junction inside the project folder' {
        $outside = New-TestDirectory (Join-Path $TestDrive 'Elsewhere')
        Set-Content -LiteralPath (Join-Path $outside 'Game.rbxl') -Value 'x'
        if (-not (New-TestJunction -Path (Join-Path $script:Project 'Linked') -Target $outside)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        Test-PlacePath -Path (Join-Path $script:Project 'Linked\Game.rbxl') -ProjectDir $script:Project | Should -BeFalse
    }
}

Describe 'Test-OwnedSession' {
    BeforeAll {
        $script:Record = [PSCustomObject]@{ pid = 4242; start_ticks = $script:TestStart.Ticks; started_utc = '2026-11-30T10:00:00Z' }
        function New-FakeStudio {
            param([int]$Id = 4242, [datetime]$StartUtc = $script:TestStart, [string]$Name = 'RobloxStudioBeta', [bool]$Exited = $false)
            return [PSCustomObject]@{ Id = $Id; ProcessName = $Name; StartTime = $StartUtc; HasExited = $Exited }
        }
    }

    It 'is owned when PID, name and exact start ticks match' {
        Test-OwnedSession -Record $script:Record -Process (New-FakeStudio) | Should -Be 'owned'
    }

    It 'is finished when no process has the recorded PID' {
        Test-OwnedSession -Record $script:Record -Process $null | Should -Be 'finished'
    }

    It 'is finished when the recorded process has exited' {
        Test-OwnedSession -Record $script:Record -Process (New-FakeStudio -Exited $true) | Should -Be 'finished'
    }

    It 'is unknown when the PID was reused with a different start time' {
        Test-OwnedSession -Record $script:Record -Process (New-FakeStudio -StartUtc $script:TestStart.AddTicks(1)) | Should -Be 'unknown'
    }

    It 'is unknown when the PID now belongs to a differently named process' {
        Test-OwnedSession -Record $script:Record -Process (New-FakeStudio -Name 'notepad') | Should -Be 'unknown'
    }

    It 'is unknown for a malformed record' {
        Test-OwnedSession -Record $null -Process $null | Should -Be 'unknown'
        Test-OwnedSession -Record ([PSCustomObject]@{ pid = 'abc'; start_ticks = 1 }) -Process $null | Should -Be 'unknown'
        Test-OwnedSession -Record ([PSCustomObject]@{ pid = 4242 }) -Process $null | Should -Be 'unknown'
    }

    It 'treats a reused PID from an earlier boot as finished, and the same boot as unknown' {
        $boot = [datetime]::new(2026, 11, 30, 8, 0, 0, [DateTimeKind]::Utc).Ticks
        $record = [PSCustomObject]@{ pid = 4242; start_ticks = $script:TestStart.Ticks; boot_ticks = $boot }
        $reused = New-FakeStudio -StartUtc $script:TestStart.AddHours(5)
        Test-OwnedSession -Record $record -Process $reused -CurrentBootTicks ($boot + [TimeSpan]::FromHours(4).Ticks) | Should -Be 'finished'
        Test-OwnedSession -Record $record -Process $reused -CurrentBootTicks $boot | Should -Be 'unknown'
        Test-OwnedSession -Record $record -Process (New-FakeStudio) -CurrentBootTicks ($boot + [TimeSpan]::FromHours(4).Ticks) | Should -Be 'owned'
    }

    It 'separates a provably reused PID from an unverifiable identity' {
        (Get-SessionAssessment -Record $script:Record -Process (New-FakeStudio -StartUtc $script:TestStart.AddTicks(1))).reason | Should -Be 'reused'
        (Get-SessionAssessment -Record $script:Record -Process (New-FakeStudio -Name 'notepad')).reason | Should -Be 'reused'
        $hidden = [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; HasExited = $false }
        $hidden | Add-Member -MemberType ScriptProperty -Name StartTime -Value { throw 'Access is denied.' }
        $assessment = Get-SessionAssessment -Record $script:Record -Process $hidden
        $assessment.status | Should -Be 'unknown'
        $assessment.reason | Should -Be 'unverifiable'
        $exitUnknown = [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = $script:TestStart }
        $exitUnknown | Add-Member -MemberType ScriptProperty -Name HasExited -Value { throw 'Access is denied.' }
        (Get-SessionAssessment -Record $script:Record -Process $exitUnknown).reason | Should -Be 'unverifiable'
        (Get-SessionAssessment -Record ([PSCustomObject]@{ pid = 'abc'; start_ticks = 1 }) -Process $null).reason | Should -Be 'unverifiable'
        (Get-SessionAssessment -Record $script:Record -Process $null).reason | Should -Be 'pid-gone'
    }

    It 'reads the exit state first, so an exited handle is finished even when its identity is unreadable' {
        $zombie = [PSCustomObject]@{ Id = 4242; HasExited = $true }
        $zombie | Add-Member -MemberType ScriptProperty -Name ProcessName -Value { throw 'The process has exited.' }
        $zombie | Add-Member -MemberType ScriptProperty -Name StartTime -Value { throw 'The process has exited.' }
        $assessment = Get-SessionAssessment -Record $script:Record -Process $zombie
        $assessment.status | Should -Be 'finished'
        $assessment.reason | Should -Be 'exited'
        $sealed = [PSCustomObject]@{ Id = 4242; ProcessName = 'notepad'; StartTime = $script:TestStart }
        $sealed | Add-Member -MemberType ScriptProperty -Name HasExited -Value { throw 'Access is denied.' }
        (Get-SessionAssessment -Record $script:Record -Process $sealed).reason | Should -Be 'reused'
    }

    It 'treats a recorded PID above Int32 as unverifiable, never finished' {
        $record = [PSCustomObject]@{ pid = 3000000000; start_ticks = $script:TestStart.Ticks }
        Test-OwnedSession -Record $record -Process $null | Should -Be 'unknown'
        (Get-SessionAssessment -Record $record -Process $null).reason | Should -Be 'unverifiable'
    }

    It 'recognises a record written by New-SessionRecord after a JSON round trip' {
        $written = New-SessionRecord -Process (New-FakeStudio) -PlacePath 'C:\Learner\Lesson.rbxl'
        $read = $written | ConvertTo-Json | ConvertFrom-Json
        Test-OwnedSession -Record $read -Process (New-FakeStudio) | Should -Be 'owned'
        $read.started_utc | Should -Be '2026-11-30T10:00:00Z'
    }
}

Describe 'Get-PowerCommand' {
    It 'shuts down immediately for "shutdown"' {
        $command = @(Get-PowerCommand -PowerAction 'shutdown')
        $command.Count | Should -Be 4
        ($command -join ' ') | Should -BeExactly 'shutdown.exe /s /t 0'
    }

    It 'signs out for "signout"' {
        $command = @(Get-PowerCommand -PowerAction 'signout')
        $command.Count | Should -Be 2
        ($command -join ' ') | Should -BeExactly 'shutdown.exe /l'
    }

    It 'never forces applications closed' {
        foreach ($action in @('shutdown', 'signout')) {
            @(Get-PowerCommand -PowerAction $action | Where-Object { $_ -match '^/(f|hybrid)$' }).Count | Should -Be 0
        }
    }

    It 'rejects anything else' {
        { Get-PowerCommand -PowerAction 'reboot' } | Should -Throw
        { Get-PowerCommand -PowerAction 'Shutdown' } | Should -Throw
    }
}

Describe 'Launch and shortcut arguments' {
    It 'passes the place path as one quoted argument (form unverified until P3)' {
        $arguments = @(Get-StudioLaunchArguments -PlacePath 'C:\Learner Projects\Lesson.rbxl')
        $arguments.Count | Should -Be 1
        $arguments[0] | Should -BeExactly '"C:\Learner Projects\Lesson.rbxl"'
        { Get-StudioLaunchArguments -PlacePath 'C:\bad"name.rbxl' } | Should -Throw
    }

    It 'builds shortcut arguments that leave execution policy alone' {
        $open = Get-SeatShortcutArguments -SeatScript 'C:\Seat Tools\Seat.ps1' -Action 'Open'
        $open | Should -BeExactly '-NoProfile -WindowStyle Hidden -File "C:\Seat Tools\Seat.ps1" -Action Open'
        Get-SeatShortcutArguments -SeatScript 'C:\Seat Tools\Seat.ps1' -Action 'PowerOff' | Should -Match '-Action PowerOff$'
        $open | Should -Not -Match 'ExecutionPolicy'
        { Get-SeatShortcutArguments -SeatScript 'Seat.ps1' -Action 'Open' } | Should -Throw
        { Get-SeatShortcutArguments -SeatScript 'C:\Seat.ps1' -Action 'Collect' } | Should -Throw
    }
}

Describe 'ConvertTo-SeatConfig' {
    It 'defaults power_action to shutdown and close_timeout_seconds to 60' {
        $config = ConvertTo-SeatConfig -Json '{"schema_version":1,"place_path":"C:\\P\\A.rbxl","project_dir":"C:\\P"}'
        $config.power_action | Should -BeExactly 'shutdown'
        $config.close_timeout_seconds | Should -Be 60
    }

    It 'accepts signout' {
        (ConvertTo-SeatConfig -Json '{"schema_version":1,"place_path":"C:\\P\\A.rbxl","project_dir":"C:\\P","power_action":"signout"}').power_action | Should -BeExactly 'signout'
    }

    It 'rejects bad values and unknown keys' {
        { ConvertTo-SeatConfig -Json '{"schema_version":2,"place_path":"C:\\P\\A.rbxl","project_dir":"C:\\P"}' } | Should -Throw
        { ConvertTo-SeatConfig -Json '{"schema_version":1,"place_path":"C:\\P\\A.rbxl","project_dir":"C:\\P","power_action":"reboot"}' } | Should -Throw
        { ConvertTo-SeatConfig -Json '{"schema_version":1,"place_path":"C:\\P\\A.rbxl","project_dir":"C:\\P","power_acton":"signout"}' } | Should -Throw
        { ConvertTo-SeatConfig -Json '{"schema_version":1,"place_path":"C:\\P\\A.rbxl","project_dir":"C:\\P","close_timeout_seconds":0}' } | Should -Throw
        { ConvertTo-SeatConfig -Json '{"schema_version":1,"place_path":"C:\\P\\A.rbxl","project_dir":"C:\\P","close_timeout_seconds":60.5}' } | Should -Throw
        { ConvertTo-SeatConfig -Json '{"schema_version":1,"project_dir":"C:\\P"}' } | Should -Throw
    }
}

Describe 'Receipt names' {
    It 'names a receipt session-<yyyyMMddTHHmmssZ>-<pid>.json' {
        $name = Get-ReceiptName -Record ([PSCustomObject]@{ pid = 4242; started_utc = '2026-11-30T10:00:00Z' })
        $name | Should -BeExactly 'session-20261130T100000Z-4242.json'
        Test-ReceiptName -Name $name | Should -BeTrue
    }

    It 'only recognises names this script writes' {
        foreach ($name in @('notes.json', 'session-x.json', 'Session-20261130T100000Z-4242.json', 'session-20261130T100000Z-4242.json.new')) {
            Test-ReceiptName -Name $name | Should -BeFalse
        }
    }
}

Describe 'State directory guards' {
    BeforeEach { Use-TestSeatHome }

    It 'writes state atomically and leaves no .new file' {
        $path = Join-Path (Get-SeatPaths).StateDir 'probe.json'
        Write-StateJson -Path $path -Value ([ordered]@{ value = 1 })
        Write-StateJson -Path $path -Value ([ordered]@{ value = 2 })
        (Read-StateJson -Path $path).value | Should -Be 2
        Test-Path -LiteralPath ($path + '.new') | Should -BeFalse
    }

    It 'refuses to write or remove outside the state directory' {
        $outside = Join-Path $env:LOCALAPPDATA 'outside.json'
        Set-Content -LiteralPath $outside -Value 'keep'
        { Write-StateJson -Path $outside -Value @{ a = 1 } } | Should -Throw
        { Remove-StateFile -Path $outside } | Should -Throw
        { Remove-StateFile -Path (Join-Path (Get-SeatPaths).StateDir '..\..\..\outside.json') } | Should -Throw
        Get-Content -LiteralPath $outside | Should -Be 'keep'
    }

    It 'removes a file inside the state directory' {
        $inside = Join-Path (Get-SeatPaths).StateDir 'old.json'
        Set-Content -LiteralPath $inside -Value 'x'
        Remove-StateFile -Path $inside
        Test-Path -LiteralPath $inside | Should -BeFalse
    }

    It 'refuses to remove anything when the state directory is a link' {
        $env:LOCALAPPDATA = New-TestDirectory (Join-Path $TestDrive ('linked-home-' + [guid]::NewGuid().ToString('N')))
        $target = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'real-state')
        Set-Content -LiteralPath (Join-Path $target 'session.json') -Value 'keep'
        $null = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'TCPMP\Seat')
        if (-not (New-TestJunction -Path (Get-SeatPaths).StateDir -Target $target)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        { Remove-StateFile -Path (Get-SeatPaths).RecordPath } | Should -Throw
        { Initialize-SeatStateDir } | Should -Throw
        (Get-SeatInventory).status | Should -Be 'unknown'
        Test-Path -LiteralPath (Join-Path $target 'session.json') | Should -BeTrue
    }

    It 'treats a dangling link at session.json.new as a link and refuses to write through it' {
        $paths = Get-SeatPaths
        $target = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'link-target')
        if (-not (New-TestJunction -Path ($paths.RecordPath + '.new') -Target $target)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        Move-Item -LiteralPath $target -Destination (Join-Path $env:LOCALAPPDATA 'moved-away')
        $null -ne (Get-ItemAttributesNoFollow -Path ($paths.RecordPath + '.new')) | Should -BeTrue
        Test-ReparseFree -Root $paths.StateDir -Path ($paths.RecordPath + '.new') | Should -BeFalse
        { Write-StateJson -Path $paths.RecordPath -Value @{ a = 1 } } | Should -Throw
        Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'link-target') | Should -BeFalse
    }

    It 'reports a dangling link at session.json as unverifiable, not as no session' {
        $paths = Get-SeatPaths
        $target = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'record-target')
        if (-not (New-TestJunction -Path $paths.RecordPath -Target $target)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        Move-Item -LiteralPath $target -Destination (Join-Path $env:LOCALAPPDATA 'record-moved')
        $inventory = Get-SeatInventory
        $inventory.status | Should -Be 'unknown'
        $inventory.unknown_reason | Should -Be 'unverifiable'
    }

    It 'prunes receipts to the 50 newest and ignores other names' {
        $receipts = (Get-SeatPaths).ReceiptsDir
        $base = [datetime]::new(2026, 11, 1, 0, 0, 0, [DateTimeKind]::Utc)
        for ($i = 1; $i -le 53; $i++) {
            $name = 'session-' + $base.AddMinutes($i).ToString("yyyyMMdd'T'HHmmss'Z'", [Globalization.CultureInfo]::InvariantCulture) + '-' + (1000 + $i) + '.json'
            Set-Content -LiteralPath (Join-Path $receipts $name) -Value '{}'
        }
        Set-Content -LiteralPath (Join-Path $receipts 'notes.txt') -Value 'keep'
        Set-Content -LiteralPath (Join-Path $receipts 'session-bad.json') -Value 'keep'
        $result = Remove-OldReceipts
        @($result.removed).Count | Should -Be 3
        $left = @(Get-ChildItem -LiteralPath $receipts -File | ForEach-Object { $_.Name })
        @($left | Where-Object { Test-ReceiptName -Name $_ }).Count | Should -Be 50
        $left | Should -Contain 'notes.txt'
        $left | Should -Contain 'session-bad.json'
        $left | Should -Not -Contain ('session-' + $base.AddMinutes(1).ToString("yyyyMMdd'T'HHmmss'Z'", [Globalization.CultureInfo]::InvariantCulture) + '-1001.json')
    }
}

Describe 'Request-StudioClose' {
    It 'reports success only when the process really exits' {
        $stays = [PSCustomObject]@{ HasExited = $false }
        $stays | Add-Member -MemberType ScriptMethod -Name CloseMainWindow -Value { $true }
        $stays | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($milliseconds) $false }
        Request-StudioClose -Process $stays -TimeoutSeconds 1 | Should -BeFalse

        $noWindow = [PSCustomObject]@{ HasExited = $false }
        $noWindow | Add-Member -MemberType ScriptMethod -Name CloseMainWindow -Value { $false }
        Request-StudioClose -Process $noWindow -TimeoutSeconds 1 | Should -BeFalse

        $closes = [PSCustomObject]@{ HasExited = $false }
        $closes | Add-Member -MemberType ScriptMethod -Name CloseMainWindow -Value { $true }
        $closes | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { param($milliseconds) $true }
        Request-StudioClose -Process $closes -TimeoutSeconds 1 | Should -BeTrue
    }
}

Describe 'Invoke-SeatOpen' {
    BeforeEach {
        Use-TestSeatHome
        Write-TestConfig
        Mock Get-CurrentBootTicks { $null }
        Mock Resolve-StudioPath { 'C:\Fake\Versions\version-test\RobloxStudioBeta.exe' }
        Mock Show-StudioWindow { }
        Mock Show-SeatMessage { }
        Mock Start-StudioProcess {
            [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc); HasExited = $false }
        }
    }

    It 'starts Studio and records its identity' {
        Invoke-SeatOpen | Should -Be 'started'
        Should -Invoke Start-StudioProcess -Times 1 -Exactly
        $record = Read-StateJson -Path (Get-SeatPaths).RecordPath
        $record.pid | Should -Be 4242
        [long]$record.start_ticks | Should -Be $script:TestStart.Ticks
        $record.started_utc | Should -Be '2026-11-30T10:00:00Z'
    }

    It 'opening twice while Studio runs leaves one Studio and brings it forward' {
        Mock Get-SeatProcess {
            [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc); HasExited = $false }
        }
        Invoke-SeatOpen | Should -Be 'started'
        Invoke-SeatOpen | Should -Be 'focused'
        Should -Invoke Start-StudioProcess -Times 1 -Exactly
        Should -Invoke Show-StudioWindow -Times 1 -Exactly
    }

    It 'collects a finished session into a receipt before starting again' {
        Mock Get-SeatProcess { $null }
        Invoke-SeatOpen | Should -Be 'started'
        Invoke-SeatOpen | Should -Be 'started'
        Should -Invoke Start-StudioProcess -Times 2 -Exactly
        Test-Path -LiteralPath (Join-Path (Get-SeatPaths).ReceiptsDir 'session-20261130T100000Z-4242.json') | Should -BeTrue
    }

    It 'keeps an unknown record in retained instead of overwriting it' {
        Write-TestRecord -StartTicks ($script:TestStart.Ticks - 1)
        Mock Get-SeatProcess {
            [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc); HasExited = $false }
        }
        Invoke-SeatOpen | Should -Be 'started'
        @(Get-ChildItem -LiteralPath (Get-SeatPaths).RetainedDir -File).Count | Should -Be 1
    }

    It 'starts nothing and explains when the place is missing' {
        Use-TestSeatHome
        Write-TestConfig -MissingPlace
        Invoke-SeatOpen | Should -Be 'place-missing'
        Should -Invoke Start-StudioProcess -Times 0 -Exactly
        Should -Invoke Show-SeatMessage -Times 1 -Exactly
    }

    It 'refuses a junction at session.json: throws, asks for help, starts nothing' {
        $paths = Get-SeatPaths
        $target = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'record-target')
        if (-not (New-TestJunction -Path $paths.RecordPath -Target $target)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        { Invoke-SeatOpen } | Should -Throw
        $code = 0
        Invoke-SeatEntry -Action 'Open' -ExitCode ([ref]$code)
        $code | Should -Be 1
        Should -Invoke Show-SeatMessage -Times 1 -Exactly -ParameterFilter { $Text -ceq (Get-SeatMessage -Name 'NeedsHelp') }
        Should -Invoke Start-StudioProcess -Times 0 -Exactly
        Test-Path -LiteralPath $paths.ErrorPath | Should -BeTrue
        $null -ne (Get-ItemAttributesNoFollow -Path $paths.RecordPath) | Should -BeTrue
        @(Get-ChildItem -LiteralPath $paths.RetainedDir).Count | Should -Be 0
    }

    It 'refuses a dangling link at session.json: throws, asks for help, starts nothing' {
        $paths = Get-SeatPaths
        $target = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'record-target')
        if (-not (New-TestJunction -Path $paths.RecordPath -Target $target)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        Move-Item -LiteralPath $target -Destination (Join-Path $env:LOCALAPPDATA 'record-moved')
        { Invoke-SeatOpen } | Should -Throw
        $code = 0
        Invoke-SeatEntry -Action 'Open' -ExitCode ([ref]$code)
        $code | Should -Be 1
        Should -Invoke Show-SeatMessage -Times 1 -Exactly -ParameterFilter { $Text -ceq (Get-SeatMessage -Name 'NeedsHelp') }
        Should -Invoke Start-StudioProcess -Times 0 -Exactly
        Test-Path -LiteralPath $paths.ErrorPath | Should -BeTrue
        $null -ne (Get-ItemAttributesNoFollow -Path $paths.RecordPath) | Should -BeTrue
        @(Get-ChildItem -LiteralPath $paths.RetainedDir).Count | Should -Be 0
    }

    It 'refuses a plain folder at session.json instead of retaining it silently' {
        $paths = Get-SeatPaths
        $null = New-TestDirectory $paths.RecordPath
        Set-Content -LiteralPath (Join-Path $paths.RecordPath 'inside.txt') -Value 'keep'
        { Invoke-SeatOpen } | Should -Throw
        $code = 0
        Invoke-SeatEntry -Action 'Open' -ExitCode ([ref]$code)
        $code | Should -Be 1
        Should -Invoke Show-SeatMessage -Times 1 -Exactly -ParameterFilter { $Text -ceq (Get-SeatMessage -Name 'NeedsHelp') }
        Should -Invoke Start-StudioProcess -Times 0 -Exactly
        Test-Path -LiteralPath $paths.ErrorPath | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $paths.RecordPath 'inside.txt') | Should -BeTrue
        @(Get-ChildItem -LiteralPath $paths.RetainedDir).Count | Should -Be 0
    }
}

Describe 'Invoke-SeatPowerOff' {
    BeforeEach {
        Use-TestSeatHome
        Write-TestConfig
        Mock Get-CurrentBootTicks { $null }
        Mock Show-SeatMessage { }
        Mock Invoke-PowerCommand { $true }
        Mock Show-SeatConfirm { $true }
    }

    It 'does nothing when the learner answers No' {
        Mock Show-SeatConfirm { $false }
        Invoke-SeatPowerOff | Should -Be 'cancelled'
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }

    It 'asks with the exact confirmation text' {
        Mock Show-SeatConfirm { $false } -ParameterFilter { $Text -ceq ('Turn off this computer? Save your Roblox work first ' + [char]0x2014 + ' Studio will ask if anything is unsaved.') }
        Invoke-SeatPowerOff | Should -Be 'cancelled'
    }

    It 'shuts down when no Studio session is recorded' {
        Invoke-SeatPowerOff | Should -Be 'powering-off'
        Should -Invoke Invoke-PowerCommand -Times 1 -Exactly -ParameterFilter { ($Command -join ' ') -ceq 'shutdown.exe /s /t 0' }
    }

    It 'signs out when configured for a shared PC' {
        Use-TestSeatHome
        Write-TestConfig -PowerAction 'signout'
        Invoke-SeatPowerOff | Should -Be 'powering-off'
        Should -Invoke Invoke-PowerCommand -Times 1 -Exactly -ParameterFilter { ($Command -join ' ') -ceq 'shutdown.exe /l' }
    }

    It 'does not power off while the owned Studio stays open (unsaved work)' {
        Write-TestRecord
        Mock Get-SeatProcess {
            [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc); HasExited = $false }
        }
        Mock Request-StudioClose { $false }
        Invoke-SeatPowerOff | Should -Be 'still-open'
        Should -Invoke Request-StudioClose -Times 1 -Exactly
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
        Should -Invoke Show-SeatMessage -Times 1 -Exactly -ParameterFilter { $Text -ceq ('Studio is still open ' + [char]0x2014 + ' save or close it, then press Power off again.') }
        Test-Path -LiteralPath (Get-SeatPaths).RecordPath | Should -BeTrue
    }

    It 'closes the owned Studio gracefully, writes a receipt, then powers off' {
        Write-TestRecord
        Mock Get-SeatProcess {
            if (Test-Path -LiteralPath $env:SEAT_TEST_FLAG) { return $null }
            [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc); HasExited = $false }
        }
        Mock Request-StudioClose { Set-Content -LiteralPath $env:SEAT_TEST_FLAG -Value 'closed'; $true }
        Invoke-SeatPowerOff | Should -Be 'powering-off'
        Should -Invoke Request-StudioClose -Times 1 -Exactly
        Should -Invoke Invoke-PowerCommand -Times 1 -Exactly
        $receipt = Join-Path (Get-SeatPaths).ReceiptsDir 'session-20261130T100000Z-4242.json'
        (Read-StateJson -Path $receipt).stop_requested | Should -BeTrue
        Test-Path -LiteralPath (Get-SeatPaths).RecordPath | Should -BeFalse
    }

    It 'continues past a provably reused PID' {
        Write-TestRecord -StartTicks ($script:TestStart.Ticks - 1)
        Mock Get-SeatProcess {
            [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc); HasExited = $false }
        }
        Invoke-SeatPowerOff | Should -Be 'powering-off'
        Should -Invoke Invoke-PowerCommand -Times 1 -Exactly
    }

    It 'stops with a help message when the record cannot be read' {
        Set-Content -LiteralPath (Get-SeatPaths).RecordPath -Value 'not json {'
        Invoke-SeatPowerOff | Should -Be 'unverifiable'
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
        Should -Invoke Show-SeatMessage -Times 1 -Exactly -ParameterFilter { $Text -ceq (Get-SeatMessage -Name 'NeedsHelp') }
    }

    It 'stops when the recorded PID is out of range' {
        Write-StateJson -Path (Get-SeatPaths).RecordPath -Value ([ordered]@{
                schema_version = 1; pid = 3000000000; start_ticks = $script:TestStart.Ticks
                process_name = 'RobloxStudioBeta'; place_path = 'C:\Learner\Lesson.rbxl'; started_utc = '2026-11-30T10:00:00Z'; boot_ticks = $null
            })
        Invoke-SeatPowerOff | Should -Be 'unverifiable'
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }

    It 'stops when the process identity cannot be read' {
        Write-TestRecord
        Mock Get-SeatProcess {
            $hidden = [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; HasExited = $false }
            $hidden | Add-Member -MemberType ScriptProperty -Name StartTime -Value { throw 'Access is denied.' }
            $hidden
        }
        Mock Request-StudioClose { $true }
        Invoke-SeatPowerOff | Should -Be 'unverifiable'
        Should -Invoke Request-StudioClose -Times 0 -Exactly
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }

    It 'stops when session.json is a link, even a dangling one' {
        $paths = Get-SeatPaths
        $target = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'record-target')
        if (-not (New-TestJunction -Path $paths.RecordPath -Target $target)) {
            Set-ItResult -Skipped -Because 'this filesystem cannot create directory junctions'
            return
        }
        Invoke-SeatPowerOff | Should -Be 'unverifiable'
        Move-Item -LiteralPath $target -Destination (Join-Path $env:LOCALAPPDATA 'record-moved')
        Invoke-SeatPowerOff | Should -Be 'unverifiable'
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }
}

Describe 'Invoke-SeatPowerOff -DryRun' {
    BeforeEach {
        Use-TestSeatHome
        Write-TestConfig
        Mock Get-CurrentBootTicks { $null }
        Mock Show-SeatMessage { }
        Mock Invoke-PowerCommand { $true }
        Mock Show-SeatConfirm { $true }
        Mock Request-StudioClose { $true }
        Mock Invoke-SeatCollectCore { throw 'a dry run must not collect' }
    }

    It 'rejects -TestDecision without -DryRun, and anything but Yes or No' {
        { Invoke-SeatPowerOff -TestDecision 'Yes' } | Should -Throw
        { Invoke-SeatPowerOff -DryRun -TestDecision 'Maybe' } | Should -Throw
        Should -Invoke Show-SeatConfirm -Times 0 -Exactly
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }

    It 'answers No without showing the dialog' {
        (Invoke-SeatPowerOff -DryRun -TestDecision 'No').outcome | Should -Be 'cancelled'
        Should -Invoke Show-SeatConfirm -Times 0 -Exactly
    }

    It 'reports what would happen with no session, changing nothing' {
        $result = Invoke-SeatPowerOff -DryRun -TestDecision 'Yes'
        $result.outcome | Should -Be 'dry-run'
        $result.would_close_studio | Should -BeFalse
        $result.would_collect | Should -BeFalse
        $result.power_command | Should -BeExactly 'shutdown.exe /s /t 0'
        Should -Invoke Show-SeatConfirm -Times 0 -Exactly
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
        Test-Path -LiteralPath (Get-SeatPaths).LockPath | Should -BeFalse
    }

    It 'leaves an owned Studio and its session.json untouched' {
        Write-TestRecord
        Mock Get-SeatProcess {
            [PSCustomObject]@{ Id = 4242; ProcessName = 'RobloxStudioBeta'; StartTime = [datetime]::new(2026, 11, 30, 10, 0, 0, [DateTimeKind]::Utc); HasExited = $false }
        }
        $paths = Get-SeatPaths
        $before = [IO.File]::ReadAllText($paths.RecordPath)
        $result = Invoke-SeatPowerOff -DryRun -TestDecision 'Yes'
        $result.outcome | Should -Be 'dry-run'
        $result.would_close_studio | Should -BeTrue
        $result.would_collect | Should -BeTrue
        Should -Invoke Request-StudioClose -Times 0 -Exactly
        Should -Invoke Invoke-SeatCollectCore -Times 0 -Exactly
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
        Should -Invoke Show-SeatMessage -Times 0 -Exactly
        [IO.File]::ReadAllText($paths.RecordPath) | Should -BeExactly $before
        @(Get-ChildItem -LiteralPath $paths.ReceiptsDir -File).Count | Should -Be 0
        Test-Path -LiteralPath $paths.LockPath | Should -BeFalse
    }

    It 'still stops on an unverifiable record, without touching it' {
        Set-Content -LiteralPath (Get-SeatPaths).RecordPath -Value 'not json {'
        (Invoke-SeatPowerOff -DryRun -TestDecision 'Yes').outcome | Should -Be 'unverifiable'
        Get-Content -LiteralPath (Get-SeatPaths).RecordPath | Should -Be 'not json {'
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }

    It 'creates no state directory when none exists yet' {
        $env:LOCALAPPDATA = New-TestDirectory (Join-Path $TestDrive ('fresh-' + [guid]::NewGuid().ToString('N')))
        $project = New-TestDirectory (Join-Path $env:LOCALAPPDATA 'Projects')
        Set-Content -LiteralPath (Join-Path $project 'Lesson.rbxl') -Value 'place'
        $config = Join-Path $env:LOCALAPPDATA 'seat-config.json'
        $json = [ordered]@{
            schema_version = 1; place_path = (Join-Path $project 'Lesson.rbxl'); project_dir = $project
            power_action = 'shutdown'; close_timeout_seconds = 5
        } | ConvertTo-Json
        Set-Content -LiteralPath $config -Value $json -Encoding UTF8
        $result = Invoke-SeatPowerOff -ConfigPath $config -DryRun -TestDecision 'Yes'
        $result.outcome | Should -Be 'dry-run'
        Test-Path -LiteralPath (Get-SeatPaths).VendorDir | Should -BeFalse
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }

    It 'labels the dialog as a test when it asks' {
        Mock Show-SeatConfirm { $false } -ParameterFilter {
            $Text.StartsWith('TEST ONLY - this computer will stay on.') -and $Text.Contains('Turn off this computer? Save your Roblox work first')
        }
        (Invoke-SeatPowerOff -DryRun).outcome | Should -Be 'cancelled'
        Should -Invoke Invoke-PowerCommand -Times 0 -Exactly
    }
}
