"""Static safety checks for the Windows seat scripts.

These run on any host without PowerShell. They do not replace Pester or the
PowerShell parser (see docs/windows-seat.md); they pin the safety rules that a
reviewer would otherwise have to re-check by eye on every change.
"""
import json
import re
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
WIN = ROOT / "windows"
SEAT = WIN / "Seat.ps1"
INSTALLER = WIN / "Install-SeatShortcuts.ps1"
PESTER = WIN / "Seat.Tests.ps1"
SCRIPTS = [SEAT, INSTALLER, PESTER]
EXAMPLE = WIN / "seat.example.json"
DOC = ROOT / "docs" / "windows-seat.md"

EM_DASH = "—"
CONFIRM = f"Turn off this computer? Save your Roblox work first {EM_DASH} Studio will ask if anything is unsaved."
STILL_OPEN = f"Studio is still open {EM_DASH} save or close it, then press Power off again."


# --------------------------------------------------------------------------
# Small PowerShell-aware text helpers (deliberately simple; tested below).
# --------------------------------------------------------------------------

def read(path):
    return path.read_text(encoding="utf-8")


def _strip_line_comment(line):
    quote = None
    for i, ch in enumerate(line):
        if quote:
            if ch == quote:
                quote = None
            continue
        if ch in "'\"":
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1].isspace() or line[i - 1] in ";{("):
            return line[:i]
    return line


def strip_comments(text):
    text = re.sub(r"<#.*?#>", "", text, flags=re.S)
    return "\n".join(_strip_line_comment(line) for line in text.splitlines())


def code_of(path):
    """Comment-free source: positional and order checks must not be satisfied by comments."""
    return strip_comments(read(path))


def strip_strings(code):
    """Empty every quoted string literal (keeps the quotes) so syntax rules ignore message text."""
    out = []
    for line in code.splitlines():
        result, quote, i = [], None, 0
        while i < len(line):
            ch = line[i]
            if quote:
                if quote == '"' and ch == "`":
                    i += 2
                    continue
                if ch == quote:
                    quote = None
                    result.append(ch)
            else:
                if ch in "'\"":
                    quote = ch
                result.append(ch)
            i += 1
        out.append("".join(result))
    return "\n".join(out)


def statements(text):
    """Comment-free logical statements: joins backtick and trailing-pipe continuations, splits on ';'."""
    code = strip_comments(text)
    code = re.sub(r"`[ \t]*\r?\n", " ", code)
    code = re.sub(r"\|[ \t]*\r?\n", "| ", code)
    for line in code.splitlines():
        for part in line.split(";"):
            if part.strip():
                yield part.strip()


# A statement "acts on a process" if it names a process cmdlet, the .NET
# Process type, or a variable whose name says it holds a process.
PROCESS_SUBJECT = re.compile(
    r"(?i)\b(?:Get|Stop|Start|Wait|Debug)-Process\b"
    r"|\[(?:System\.)?Diagnostics\.Process\]"
    r"|\$\w*process\w*\b|\$proc\b"
)
# -Force and its unambiguous prefixes (-Fo, -For, -Forc), with or without :$true.
FORCE_SWITCH = re.compile(r"(?i)(?<![\w-])-Fo(?:r(?:ce?)?)?\b")


def process_force_violations(text):
    """The precise rule: no -Force in any statement that acts on a process.

    -Force on a file move inside the state directory is not a process action
    and is allowed (Write-StateJson replaces <file>.new onto <file>).
    """
    return [s for s in statements(text) if PROCESS_SUBJECT.search(s) and FORCE_SWITCH.search(s)]


def function_bodies(text):
    """Map function name -> (start, end, body) using brace matching."""
    bodies = {}
    for match in re.finditer(r"(?im)^[ \t]*function\s+([\w-]+)\s*\{", text):
        depth, i = 1, match.end()
        while depth and i < len(text):
            if text[i] == "{":
                depth += 1
            elif text[i] == "}":
                depth -= 1
            i += 1
        assert depth == 0, f"unbalanced braces in function {match.group(1)}"
        bodies[match.group(1)] = (match.start(), i, text[match.end():i - 1])
    return bodies


def enclosing_function(bodies, position):
    inside = [(end - start, name) for name, (start, end, _) in bodies.items() if start <= position < end]
    return min(inside)[1] if inside else None


def close_window_calls(text):
    """Every CloseMainWindow mention in code (any spacing before the parentheses, comments ignored)."""
    return [m.start() for m in re.finditer(r"\bCloseMainWindow\b", strip_comments(text))]


# --------------------------------------------------------------------------
# The -Force rule is tested against itself before it is trusted.
# --------------------------------------------------------------------------

FORCE_POSITIVE = [
    "Stop-Process -Id 42 -Force",
    "Get-Process -Id $id -Force",
    "Start-Process -FilePath x.exe -Force",
    "Get-Process -Id 1 |\n    Wait-Process -Force",
    "Stop-Process -Id 42 `\n    -Force",
    "$studioProcess | Remove-Item -Force:$true",
    "[Diagnostics.Process]::GetProcessById(5) | Stop-Process -Fo",
]
FORCE_NEGATIVE = [
    "Move-Item -LiteralPath $temporary -Destination $full -Force",
    "Get-Item -LiteralPath $path -Force",
    "Get-Process -Id $Id -ErrorAction SilentlyContinue",
    "# Stop-Process -Force would be wrong here",
    "<# Get-Process -Id 1 -Force #>",
    "$process.CloseMainWindow()",
    "Write-Host $process.Id -ForegroundColor Red",
]
FORCE_IN_STRING = "$x = 'Get-Process -Force'"


@pytest.mark.parametrize("sample", FORCE_POSITIVE)
def test_force_rule_flags_process_force(sample):
    assert process_force_violations(sample), sample


@pytest.mark.parametrize("sample", FORCE_NEGATIVE)
def test_force_rule_allows_non_process_force(sample):
    assert not process_force_violations(sample), sample


def test_force_rule_is_conservative_about_strings():
    # A process cmdlet and -Force inside a string still count: false positives are fine, misses are not.
    assert process_force_violations(FORCE_IN_STRING)


# --------------------------------------------------------------------------
# Files, encoding and PowerShell 5.1 compatibility.
# --------------------------------------------------------------------------

@pytest.mark.parametrize("path", SCRIPTS, ids=lambda p: p.name)
def test_script_exists_bomless_ascii_requires_51(path):
    assert path.is_file(), f"missing {path}"
    raw = path.read_bytes()
    assert not raw.startswith(b"\xef\xbb\xbf"), "must be BOM-less"
    raw.decode("utf-8")
    # BOM-less files are read as the ANSI code page by Windows PowerShell 5.1, so
    # non-ASCII text would be mangled. Non-ASCII characters are built with [char].
    assert all(b < 0x80 for b in raw), "must be pure ASCII (build non-ASCII text with [char])"
    assert raw.decode("ascii").splitlines()[0] == "#Requires -Version 5.1"


def test_other_files_exist():
    assert EXAMPLE.is_file()
    assert DOC.is_file()


PS7_ONLY = {
    "&& chain": r"&&",
    "|| chain": r"\|\|",
    "null-coalescing": r"\?\?",
    "null-conditional": r"\$\{?\w+\}?\?[.\[]",
    "ForEach -Parallel": r"(?i)-Parallel\b",
    "using namespace": r"(?i)^\s*using\s+namespace\b",
    "ConvertFrom-Json -AsHashtable": r"(?i)-AsHashtable\b",
    "Join-Path -AdditionalChildPath": r"(?i)-AdditionalChildPath\b",
    "utf8NoBOM encoding": r"(?i)utf8NoBOM",
    "-AsByteStream": r"(?i)-AsByteStream\b",
    "$PSStyle": r"(?i)\$PSStyle\b",
    "clean block": r"(?im)^\s*clean\s*\{",
    # cond ? a : b  (a '?' after an operand, not the '| ?' Where-Object alias, then ' : ').
    "ternary": r"[\w)\]'\"]\s+\?\s+[^\s{?][^\n]*?\s:\s",
}


def ps7_violations(text):
    code = strip_strings(strip_comments(text))
    return [name for name, pattern in PS7_ONLY.items() if re.search(pattern, code, re.M)]


TERNARY_POSITIVE = [
    "$x = $flag ? 'a' : 'b'",
    "$y = ($n -gt 0) ? $n : 0",
    "$z = $list[0] ? 1 : 2",
]
TERNARY_NEGATIVE = [
    "$items | ? { $_.Name }",
    "$m = 'Is it ready? yes : no'",
    'Write-Host "Ready? Go : now"',
    "$s = $script:value",
    "# $a ? 1 : 2",
    "$t = $a ?? $b",
]


@pytest.mark.parametrize("sample", TERNARY_POSITIVE)
def test_ternary_rule_flags_ternary(sample):
    assert "ternary" in ps7_violations(sample), sample


@pytest.mark.parametrize("sample", TERNARY_NEGATIVE)
def test_ternary_rule_allows_non_ternary(sample):
    assert "ternary" not in ps7_violations(sample), sample


@pytest.mark.parametrize("path", SCRIPTS, ids=lambda p: p.name)
def test_powershell_51_syntax_only(path):
    found = ps7_violations(read(path))
    assert not found, f"{path.name}: PowerShell 6+/7 syntax {found}"


# --------------------------------------------------------------------------
# Forbidden operations.
# --------------------------------------------------------------------------

FORBIDDEN = {
    "Stop-Process": r"(?i)\bStop-Process\b",
    "taskkill": r"(?i)\btaskkill\b",
    "Kill()": r"(?i)\.Kill\s*\(",
    "Terminate": r"(?i)\bTerminate\b",
    "Invoke-CimMethod": r"(?i)\bInvoke-CimMethod\b",
    "Win32_Process": r"(?i)\bWin32_Process\b",
    "GetProcessesByName": r"(?i)GetProcessesByName",
    "GetProcesses()": r"(?i)GetProcesses\s*\(",
    "Set-ExecutionPolicy": r"(?i)\bSet-ExecutionPolicy\b",
    "-ExecutionPolicy": r"(?i)-ExecutionPolicy\b",
    "Invoke-WebRequest": r"(?i)\bInvoke-WebRequest\b",
    "Invoke-RestMethod": r"(?i)\bInvoke-RestMethod\b",
    "Start-BitsTransfer": r"(?i)\bStart-BitsTransfer\b",
    "WebClient": r"(?i)\bWebClient\b",
    "Invoke-Expression": r"(?i)\bInvoke-Expression\b",
    "iex": r"(?i)(?<![\w-])iex\b",
    "New-ItemProperty": r"(?i)\bNew-ItemProperty\b",
    "Set-ItemProperty": r"(?i)\bSet-ItemProperty\b",
    "Remove-ItemProperty": r"(?i)\bRemove-ItemProperty\b",
    "registry drive": r"(?i)\bHK(?:LM|CU|CR|U|CC):",
    "Registry::": r"(?i)Registry::",
    "reg.exe write": r"(?i)\breg(?:\.exe)?\s+(?:add|delete|import|copy|restore)\b",
    "File/Directory.Delete": r"(?i)\[(?:System\.)?IO\.(?:File|Directory)\]::Delete",
    ".Delete()": r"(?i)\.Delete\s*\(",
    "delete alias": r"(?im)(?:^|[;|{(])\s*(?:rm|del|ri|erase|rd|rmdir)\s",
    "shutdown /f": r"(?i)['\"\s]/f['\"\s]",
    # Process aliases (Stop-Process / Get-Process by name), as whole words.
    "kill alias": r"(?i)\bkill\b",
    "spps alias": r"(?i)\bspps\b",
    "gps alias": r"(?i)\bgps\b",
    "ps alias": r"(?i)\bps\b",
}


def forbidden_hits(text):
    return [name for name, pattern in FORBIDDEN.items() if re.search(pattern, text)]


ALIAS_POSITIVE = ["kill 1234", "spps -Id 5", "gps | Select-Object -First 1", "ps", "Get-Thing | ps -Id 3", "KILL -Id 4"]
ALIAS_NEGATIVE = ["Seat.ps1", "$PSScriptRoot", "Get-SeatProcess -Id 5", "skills", "Invoke-Pester -Path .\\Seat.Tests.ps1", "steps"]


@pytest.mark.parametrize("sample", ALIAS_POSITIVE)
def test_alias_rule_flags_process_aliases(sample):
    assert any(name.endswith("alias") for name in forbidden_hits(sample)), sample


@pytest.mark.parametrize("sample", ALIAS_NEGATIVE)
def test_alias_rule_allows_other_words(sample):
    assert forbidden_hits(sample) == [], sample


@pytest.mark.parametrize("path", SCRIPTS, ids=lambda p: p.name)
def test_no_forbidden_operations(path):
    found = forbidden_hits(read(path))
    assert not found, f"{path.name}: forbidden {found}"


@pytest.mark.parametrize("path", SCRIPTS, ids=lambda p: p.name)
def test_no_force_on_process_actions(path):
    assert process_force_violations(read(path)) == []


@pytest.mark.parametrize("path", SCRIPTS + [DOC, EXAMPLE], ids=lambda p: p.name)
def test_no_execution_policy_bypass_anywhere(path):
    text = read(path)
    assert not re.search(r"(?i)ExecutionPolicy\s+Bypass", text)
    assert not re.search(r"(?i)(?<![\w-])-ep\s+bypass\b", text)


@pytest.mark.parametrize("path", SCRIPTS, ids=lambda p: p.name)
def test_remove_item_always_literal_and_never_recursive(path):
    for statement in statements(read(path)):
        if re.search(r"(?i)\bRemove-Item\b", statement):
            assert re.search(r"(?i)-LiteralPath\b", statement), statement
            assert not re.search(r"(?i)-Recurse\b", statement), statement


def test_remove_item_only_in_state_dir_function():
    for path in (INSTALLER, PESTER):
        assert not re.search(r"(?i)\bRemove-Item\b", read(path)), f"{path.name} must not delete anything"
    text = code_of(SEAT)
    bodies = function_bodies(text)
    hits = [m.start() for m in re.finditer(r"(?i)\bRemove-Item\b", text)]
    assert len(hits) == 1, "exactly one Remove-Item, inside Remove-StateFile"
    assert enclosing_function(bodies, hits[0]) == "Remove-StateFile"
    body = bodies["Remove-StateFile"][2]
    remove_at = body.index("Remove-Item")
    # The state dir is derived inside the function, never passed by a caller.
    assert "(Get-SeatPaths).StateDir" in body
    assert not re.search(r"(?i)param\s*\([^)]*StateDir", body)
    for guard in ("Test-PathUnder", "Test-ReparseFree"):
        assert guard in body and body.index(guard) < remove_at, guard


def test_process_lookup_is_by_recorded_pid_only():
    text = code_of(SEAT)
    bodies = function_bodies(text)
    hits = [m.start() for m in re.finditer(r"(?i)\bGet-Process\b", text)]
    assert len(hits) == 1
    assert enclosing_function(bodies, hits[0]) == "Get-SeatProcess"
    for statement in statements(text):
        if re.search(r"(?i)\bGet-Process\b", statement):
            assert re.search(r"(?i)\bGet-Process\s+-Id\b", statement), statement
            assert not re.search(r"(?i)\s-Name\b|\s-ProcessName\b", statement), statement
    for path in (INSTALLER, PESTER):
        assert not re.search(r"(?i)\bGet-Process\b", read(path))


def test_graceful_close_only_after_identity_reread():
    text = code_of(SEAT)
    bodies = function_bodies(text)
    closes = close_window_calls(text)
    assert len(closes) == 1
    assert enclosing_function(bodies, closes[0]) == "Request-StudioClose"
    callers = {enclosing_function(bodies, m.start())
               for m in re.finditer(r"\bRequest-StudioClose\b", text)} - {"Request-StudioClose"}
    assert callers == {"Invoke-SeatPowerOff"}
    body = bodies["Invoke-SeatPowerOff"][2]
    confirm = body.index("Show-SeatConfirm")
    first = body.index("Get-SeatInventory")
    second = body.index("Get-SeatInventory", first + 1)
    close = body.index("Request-StudioClose")
    collect = body.index("Invoke-SeatCollectCore")
    power = body.index("Invoke-PowerCommand")
    assert confirm < first < second < close < collect < power
    assert close_window_calls(read(INSTALLER)) == []


def test_power_command_is_only_run_from_power_off():
    text = code_of(SEAT)
    bodies = function_bodies(text)
    callers = {enclosing_function(bodies, m.start())
               for m in re.finditer(r"\bInvoke-PowerCommand\b", text)} - {"Invoke-PowerCommand"}
    assert callers == {"Invoke-SeatPowerOff"}


def test_kid_friendly_messages_verbatim_and_winforms():
    text = read(SEAT)
    rendered = text.replace("$dash", EM_DASH)
    assert CONFIRM in rendered
    assert STILL_OPEN in rendered
    assert "[char]0x2014" in text
    assert "Add-Type -AssemblyName System.Windows.Forms" in text
    assert "MessageBox" in text


def test_shortcut_installer_refuses_system_before_writing():
    text = code_of(INSTALLER)
    match = re.search(r"if\s*\(\s*\$\w+\.User\.Value\s+-eq\s+'S-1-5-18'\s*\)\s*\{\s*throw\b", text)
    assert match, "installer must throw for S-1-5-18"
    assert match.start() < text.index("CreateShortcut")


def test_shortcut_installer_targets_and_names():
    text = read(INSTALLER)
    for needle in ("'Open Studio'", "'Power off'", "'Open'", "'PowerOff'",
                   "DesktopDirectory", "Programs", "Get-SeatShortcutArguments"):
        assert needle in text, needle
    seat = read(SEAT)
    assert "-NoProfile -WindowStyle Hidden -File" in seat


def test_studio_launch_form_is_one_named_function():
    text = code_of(SEAT)
    bodies = function_bodies(text)
    assert "Get-StudioLaunchArguments" in bodies
    uses = {enclosing_function(bodies, m.start())
            for m in re.finditer(r"\bGet-StudioLaunchArguments\b", text)} - {"Get-StudioLaunchArguments"}
    assert uses == {"Start-StudioProcess"}


def test_example_config():
    config = json.loads(read(EXAMPLE))
    assert set(config) == {"schema_version", "place_path", "project_dir", "power_action", "close_timeout_seconds"}
    assert config["schema_version"] == 1
    assert config["power_action"] == "shutdown"
    assert config["close_timeout_seconds"] == 60
    assert re.search(r"\.rbxlx?$", config["place_path"])
    assert config["place_path"].startswith(config["project_dir"].rstrip("\\") + "\\")


def test_doc_covers_verification_and_acceptance_rows():
    text = read(DOC)
    for needle in ("unverified", '"signout"', "Invoke-Pester", "Parser]::ParseFile",
                   "Get-StudioLaunchArguments", "## Acceptance rows to add to P3"):
        assert needle in text, needle
    for row in range(12, 16):
        assert re.search(rf"(?m)^\| {row} \|", text), f"acceptance row {row}"


# --------------------------------------------------------------------------
# Self-tests for the comment-stripped positional helpers.
# --------------------------------------------------------------------------

@pytest.mark.parametrize("sample", ["$p.CloseMainWindow()", "$p.CloseMainWindow( )", "$p.CloseMainWindow\t(\t)",
                                    "[void]$p.CloseMainWindow.Invoke()"])
def test_close_rule_counts_every_call_form(sample):
    assert len(close_window_calls(sample)) == 1, sample


@pytest.mark.parametrize("sample", ["# $p.CloseMainWindow()", "<# CloseMainWindow() #>", "$p.CloseMainWindowAsync()"])
def test_close_rule_ignores_comments_and_other_names(sample):
    assert close_window_calls(sample) == [], sample


ORDER_SAMPLE = """function Invoke-Sample {
    # Request-StudioClose is never called before the re-read (comment only)
    Get-SeatInventory
    Request-StudioClose
}
# function Fake-Function {
"""


def test_positional_checks_use_comment_free_text():
    raw_body = function_bodies(ORDER_SAMPLE)["Invoke-Sample"][2]
    assert raw_body.index("Request-StudioClose") < raw_body.index("Get-SeatInventory")  # raw text misleads
    body = function_bodies(strip_comments(ORDER_SAMPLE))["Invoke-Sample"][2]
    assert body.index("Get-SeatInventory") < body.index("Request-StudioClose")
    assert "Fake-Function" not in function_bodies(strip_comments(ORDER_SAMPLE))


# --------------------------------------------------------------------------
# Review fixes: unverifiable records, dangling links, dry run.
# --------------------------------------------------------------------------

def test_power_off_continues_only_on_a_provably_reused_pid():
    text = code_of(SEAT)
    body = function_bodies(text)["Invoke-SeatPowerOff"][2]
    # Allow-list, not block-list: anything that is not "reused" aborts.
    assert len(re.findall(r"unknown_reason\s+-cne\s+'reused'", body)) == 2
    assert not re.search(r"unknown_reason\s+-c?eq\s+'unverifiable'", text)
    abort = re.search(r"if \(\$outcome -eq 'unverifiable'\) \{[^}]*'NeedsHelp'[^}]*return 'unverifiable'\s*\}", body)
    assert abort, "unverifiable must show NeedsHelp and return"
    assert abort.start() < body.index("Invoke-PowerCommand")


def test_assessment_marks_reused_only_from_values_it_read():
    body = function_bodies(code_of(SEAT))["Get-SessionAssessment"][2]
    assert len(re.findall(r"'reused'", body)) == 1
    assert re.search(r"\(\$nameKnown -and \$observedName -ne 'RobloxStudioBeta'\) -or "
                     r"\(\$startKnown -and \$observedStart -ne \$recordedStart\)\)\s*\{\s*\$mismatch = 'reused'", body)
    # A PID that cannot be looked up (above Int32) is unverifiable, never "finished".
    assert re.search(r"\$recordedPid -gt \[int\]::MaxValue\)\s*\{\s*return \[PSCustomObject\]@\{ status = 'unknown'; reason = 'unverifiable' \}", body)
    assert body.index("[int]::MaxValue") < body.index("'pid-gone'")


LINK_CHECKERS = ["Test-ReparseFree", "Test-SeatStateSafe", "Initialize-SeatStateDir", "Get-SeatInventory", "Move-StateFile"]


@pytest.mark.parametrize("name", LINK_CHECKERS)
def test_link_checks_do_not_follow_links(name):
    body = function_bodies(code_of(SEAT))[name][2]
    assert not re.search(r"(?i)\bTest-Path\b(?!Under)", body), f"{name} must not use Test-Path (it follows links)"
    assert "Get-ItemAttributesNoFollow" in body


def test_no_follow_helper_reads_attributes_of_the_item_itself():
    body = function_bodies(code_of(SEAT))["Get-ItemAttributesNoFollow"][2]
    assert "[IO.File]::GetAttributes($Path)" in body
    assert not re.search(r"(?i)\bTest-Path\b(?!Under)|\bGet-Item\b(?!Attributes)", body)
    installer = function_bodies(code_of(INSTALLER))["Assert-ShortcutDestination"][2]
    assert not re.search(r"(?i)\bTest-Path\b(?!Under)", installer) and "Get-ItemAttributesNoFollow" in installer


def test_power_off_dry_run_is_side_effect_free():
    bodies = function_bodies(code_of(SEAT))
    body = bodies["Invoke-SeatPowerOff"][2]
    dry = body.index("if ($DryRun) { return (Get-PowerOffDryRunPlan -Config $config) }")
    # The dry run returns after the confirmation and before anything that changes state.
    assert body.index("Show-SeatConfirm") < dry
    for later in ("Initialize-SeatStateDir", "Enter-SeatLock", "Get-SeatInventory", "Request-StudioClose",
                  "Invoke-SeatCollectCore", "Invoke-PowerCommand"):
        assert dry < body.index(later), later
    assert "'-TestDecision is allowed only with -DryRun.'" in body
    assert body.index("'-TestDecision is allowed only with -DryRun.'") < body.index("Show-SeatConfirm")
    plan = bodies["Get-PowerOffDryRunPlan"][2]
    assert "Get-SeatInventory" in plan
    assert re.search(r"unknown_reason\s+-cne\s+'reused'", plan), "dry run keeps the unverifiable abort"
    for forbidden in ("Request-StudioClose", "Invoke-SeatCollectCore", "Invoke-PowerCommand", "Write-StateJson",
                      "Remove-StateFile", "Move-StateFile", "Move-RecordToRetained", "Initialize-SeatStateDir",
                      "Enter-SeatLock", "Show-SeatMessage", "Start-StudioProcess"):
        assert forbidden not in plan, forbidden


def test_assessment_reads_exit_state_before_identity():
    body = function_bodies(code_of(SEAT))["Get-SessionAssessment"][2]
    exited = body.index("$Process.HasExited")
    assert body.count("$Process.HasExited") == 1
    assert exited < body.index("$Process.ProcessName")
    assert exited < body.index("$Process.StartTime")
    assert re.search(r"if \(\$exitKnown -and \$exited\) \{ return \[PSCustomObject\]@\{ status = 'finished'; reason = 'exited' \} \}", body)


def test_move_state_file_refuses_folders_and_links_without_following():
    body = function_bodies(code_of(SEAT))["Move-StateFile"][2]
    check = re.search(r"\$sourceAttributes = Get-ItemAttributesNoFollow -Path \$Path", body)
    assert check, "the source must be inspected without following a link"
    refuse = re.search(r"if \(\(\$sourceAttributes -band \[IO\.FileAttributes\]::Directory\) -or "
                       r"\(\$sourceAttributes -band \[IO\.FileAttributes\]::ReparsePoint\)\) \{\s*throw\b", body)
    assert refuse, "a folder or link source must throw"
    assert check.start() < refuse.start() < body.index("Move-Item")


def test_entry_point_turns_failures_into_help_and_exit_code():
    text = code_of(SEAT)
    body = function_bodies(text)["Invoke-SeatEntry"][2]
    assert body.index("Invoke-SeatMain") < body.index("Write-SeatLastError") < body.index("'NeedsHelp'")
    assert "$ExitCode.Value = 1" in body
    assert re.search(r"Invoke-SeatEntry -Action \$Action .*-ExitCode \(\[ref\]\$seatExitCode\)\s*\n\s*exit \$seatExitCode", text)
