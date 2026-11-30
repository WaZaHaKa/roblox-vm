# Windows seat: Open Studio, Power off, session collector

The Windows guest (or an existing Windows PC used as a seat) gets two shortcuts for the learner: **Open Studio** and **Power off**. Both run `windows/Seat.ps1`. Everything on this page is **unverified** on a real seat until the P3 rows below are run and recorded.

| File | Purpose |
|---|---|
| `windows/Seat.ps1` | `-Action Open\|PowerOff\|Collect\|Status [-ConfigPath <path>]` |
| `windows/Install-SeatShortcuts.ps1` | Creates the two shortcuts for the current user (Desktop and Start menu) |
| `windows/Seat.Tests.ps1` | Pester 5 tests for the pure functions and the Open / Power off decisions |
| `windows/seat.example.json` | Config template |
| `tests/test_windows_static.py` | Static safety rules, runs anywhere with `python3 -m pytest -q tests` |

All scripts target Windows PowerShell 5.1 (`powershell.exe`), which every supported Windows ships.

## Rules the scripts follow

- **One owned session.** Open records the Studio it started: process id, the exact start time (UTC ticks), the process name, the place and the boot time. A later action treats Studio as "ours" only if the live process with that PID still has exactly that start time and the name `RobloxStudioBeta`. Processes are never looked up by name.
- **Never forced.** Nothing ends a process except Studio's own close request (the same as clicking the window's X). There is no force switch on `shutdown.exe` either, so Windows still lets any app with unsaved work object.
- **Audit by default.** `Collect` archives a session only when it can prove it ended: no process has the PID, the recorded process has exited, or the record is from an earlier boot. Anything else is `unknown`, retained and reported, never guessed, with `unknown_reason` `"reused"` (the PID now belongs to a process whose name or start time was read and differs) or `"unverifiable"` (nothing could be concluded).
- **Private state, nothing else touched.** State lives in `%LOCALAPPDATA%\TCPMP\Seat\state` (per-user; it inherits the profile's user-only permissions). Links and junctions anywhere in that tree are refused, including dangling ones: attributes are read from the item itself (`[IO.File]::GetAttributes`) without following the link. Writes go to `<file>.new` and are then moved onto `<file>`. The only deletions are inside this folder: the live record once its receipt is written, and receipts beyond the newest 50. The project folder, Roblox autosaves and everything else are never written or removed.
- **Plain-word confirmation.** Power off asks first, with "No" as the default button.

## Setup (administrator)

1. **Install the scripts read-only.** Copy the `windows` folder somewhere the learner can read but not change, for example `C:\Program Files\Studio Seat\windows`. If the files came from a download or a zip, run `Unblock-File` on each `.ps1`.
2. **Execution policy.** The shortcuts do **not** change or override execution policy. The Windows client default (`Restricted`) blocks them, so pick one:
   - sign `Seat.ps1` and `Install-SeatShortcuts.ps1` with a code-signing certificate the seat trusts and set machine policy `AllSigned`, or
   - set machine policy `RemoteSigned` (Group Policy: *Computer Configuration > Administrative Templates > Windows Components > Windows PowerShell > Turn on Script Execution*), with the files unblocked and read-only as above.
3. **Config.** Sign in as the seat (learner) account, copy `seat.example.json` to `%LOCALAPPDATA%\TCPMP\Seat\seat.json` and edit it:

   | Key | Meaning |
   |---|---|
   | `schema_version` | Must be `1` |
   | `project_dir` | The learner project folder. Keep it **outside** OneDrive or other cloud-synced folders: cloud placeholder files are reparse points and are refused |
   | `place_path` | The `.rbxl` or `.rbxlx` to open; must be inside `project_dir` |
   | `power_action` | `"shutdown"` (default) for a dedicated guest. Use `"signout"` on a shared existing PC so Power off only signs the learner out |
   | `close_timeout_seconds` | How long Power off waits for Studio to close after asking, 5 to 600 (default 60) |

   Unknown keys are rejected, so a typo cannot silently fall back to `"shutdown"`.
4. **Shortcuts.** Still as the seat account, from a normal (not elevated) PowerShell window:

   ```powershell
   powershell.exe -NoProfile -File "C:\Program Files\Studio Seat\windows\Install-SeatShortcuts.ps1"
   ```

   It refuses to run as SYSTEM, refuses to replace a shortcut that points anywhere else (rename or remove that one yourself), and reads every shortcut back after writing it. If a new shortcut fails that check it is moved to `state\retained\` rather than deleted. Each shortcut runs `powershell.exe -NoProfile -WindowStyle Hidden -File "<Seat.ps1>" -Action Open` (or `PowerOff`), minimized. If you later move the scripts, delete the old shortcuts by hand and run the installer again.
5. **Restricted desktop (P2 Assigned Access).** Locking the learner to these shortcuts is administrator work and is not done by these scripts. The allow-list must include `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`, `%SystemRoot%\System32\shutdown.exe` and Roblox Studio under `%LOCALAPPDATA%\Roblox\Versions\` (its folder name changes with every Studio update). Allowing `powershell.exe` is a trade-off; keep the scripts read-only and the Start menu limited to the two shortcuts.

## What each action does

- **Open:** takes the seat lock (a second click waits up to 15 s, then gives up quietly), runs Collect, and if the owned Studio is still running brings it to the front and stops. Otherwise it checks the config and place, finds the newest `RobloxStudioBeta.exe` under `%LOCALAPPDATA%\Roblox\Versions`, starts it with the place and records `{pid, start_ticks, process_name, place_path, started_utc, boot_ticks}` atomically in `state\session.json`. An `unknown` record is moved to `state\retained\` (kept for audit) before a new Studio is started; the process it pointed to is left alone. A link or folder at `session.json` (dangling links included) is never retained silently: once the config, place and Studio checks have passed, Open refuses to move it, starts nothing, records the error in `state\last-error.json`, exits 1 and shows *"Something on this computer needs fixing first. Please ask a grown-up for help."*; the administrator inspects it with `-Action Status`.
- **Power off:** shows *"Turn off this computer? Save your Roblox work first — Studio will ask if anything is unsaved."* On **Yes**, if the owned Studio is running it re-reads the identity, asks Studio to close and waits up to `close_timeout_seconds`. If Studio is still open (normally its save prompt is showing) it says *"Studio is still open — save or close it, then press Power off again."* and does **not** power off. Otherwise it runs Collect and then `shutdown.exe /s /t 0` (`"shutdown"`) or `shutdown.exe /l` (`"signout"`). An `unknown` record is handled by its reason. With `unknown_reason` `"reused"` (the recorded PID is now held by a process whose name or exact start time was read and differs) the recorded Studio has provably ended, so Power off continues; `shutdown.exe` without a force switch still lets any open app object. With `"unverifiable"` (the record is a link or folder, cannot be read, is malformed or has an out-of-range PID, or the process identity could not be read) nothing is proven, so Power off stops and shows *"Something on this computer needs fixing first. Please ask a grown-up for help."* An administrator checks `-Action Status`; the next **Open Studio** moves a readable unverifiable record to `state\retained\`.
- **Collect:** finished session → `state\receipts\session-<yyyyMMddTHHmmssZ>-<pid>.json` with the record and the decision, then the live record is removed. Receipts are pruned to the 50 newest by name; only names in that exact format are considered, and linked files are skipped and reported. Prints JSON.
- **Status:** prints the current state as JSON (`none`, `owned`, `finished`, `unknown` with `unknown_reason`), the record, retained files and the receipt count. Changes nothing and shows no window.
- **Power off dry run (for P3):** `Seat.ps1 -Action PowerOff -DryRun` is side-effect free. It shows the confirmation prefixed with "TEST ONLY - this computer will stay on." (or takes `-TestDecision Yes|No` instead, which is rejected without `-DryRun`), then does the same session read and the same `unverifiable` abort as the real Power off, and prints JSON: `outcome` (`dry-run`, `cancelled`, `unverifiable`, `config-error`), `would_close_studio`, `would_collect`, `power_command` and `executed: false`. It never asks Studio to close, never collects, writes no state (not even the lock file), shows no other message and never runs `shutdown.exe`. `would_close_studio: true` means the real Power off would ask Studio to close and would stop if it stays open; rows 13 and 14 themselves are verified with the real Power off.

Exit code is 0 unless something unexpected failed; the last error is kept in `state\last-error.json` and the learner sees a short "ask a grown-up" message.

### Studio launch argument: unverified until P3

How `RobloxStudioBeta.exe` should receive a local place file is **unverified** until the real-device P3 run. The scripts use the simplest form: the place path, quoted, as the single argument. That choice lives only in `Get-StudioLaunchArguments` in `Seat.ps1`; if P3 shows another form is needed it is a one-line change there (and in its Pester case). A good reference during P3 is the command Windows itself uses when a learner double-clicks a `.rbxl` file in Explorer (the file association Studio registers), which may put a flag before the path.

### Known limits to check in P3

- If Studio relaunches itself under a new PID (for example while updating), the recorded process ends and the next Open may start a second Studio. Row 12 checks this.
- Bringing Studio to the front uses `WScript.Shell.AppActivate`; Windows focus rules may only flash the taskbar button.
- The confirmation says "Turn off this computer?" even with `"signout"` (wording kept as specified).
- Boot detection uses `Win32_OperatingSystem.LastBootUpTime`; if it cannot be read, a reused PID stays `unknown` (`"reused"`, so Power off still works; Open retains the old record).

## Verification on Windows

None of this has been run on Windows yet; the Linux host has no PowerShell. Run these on a Windows machine from the repository root and record the results:

1. Pester 5 (Windows ships Pester 3.4, which cannot run these tests):

   ```powershell
   Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser -SkipPublisherCheck
   Import-Module Pester -MinimumVersion 5.5.0
   Invoke-Pester -Path .\windows\Seat.Tests.ps1 -Output Detailed
   ```

   The junction cases report **skipped** (with a reason) on a filesystem that cannot create junctions; that is not a pass.
2. Parser check, in both `powershell.exe` (5.1) and `pwsh` if installed:

   ```powershell
   $failed = $false
   Get-ChildItem windows -Filter *.ps1 | ForEach-Object {
     $errors = $null
     [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$errors)
     if ($errors) {
       $failed = $true
       $errors | ForEach-Object { Write-Host $_.Message }
     }
   }
   if ($failed) { exit 1 }
   ```
3. Static rules: `python3 -m pytest -q tests`.

## Acceptance rows to add to P3

To be merged into `docs/acceptance.md` (same table, same recording rules):

| # | Step (from the Linux endpoint) | Pass bar | Result |
|---|---|---|---|
| 12 | Kiosk: select **Open Studio** twice (second click while Studio is loading, then again once it is open) | Exactly one Studio; the second click brings it forward; `Seat.ps1 -Action Status` shows `owned` | |
| 13 | Make an edit, do not save, select **Power off**, answer Yes | Studio shows its save prompt; Power off reports "Studio is still open"; the guest stays on; after saving, the edit is present | |
| 14 | Save, select **Power off**, answer Yes | Guest shuts down; the Linux viewer exits (`--kiosk-quit=on-disconnect`); then `roblox-seat collect` writes a receipt | |
| 15 | Make the dashboard on the Linux endpoint exit and respawn, then check running viewers | No orphan viewer remains; exactly one viewer after relaunch | |
