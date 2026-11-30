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
}


@pytest.mark.parametrize("path", SCRIPTS, ids=lambda p: p.name)
def test_powershell_51_syntax_only(path):
    code = strip_comments(read(path))
    found = [name for name, pattern in PS7_ONLY.items() if re.search(pattern, code, re.M)]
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
}


@pytest.mark.parametrize("path", SCRIPTS, ids=lambda p: p.name)
def test_no_forbidden_operations(path):
    text = read(path)
    found = [name for name, pattern in FORBIDDEN.items() if re.search(pattern, text)]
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
    text = read(SEAT)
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
    text = read(SEAT)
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
    text = read(SEAT)
    bodies = function_bodies(text)
    closes = [m.start() for m in re.finditer(r"CloseMainWindow\(\)", text)]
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


def test_power_command_is_only_run_from_power_off():
    text = read(SEAT)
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
    text = read(INSTALLER)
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
    text = read(SEAT)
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
