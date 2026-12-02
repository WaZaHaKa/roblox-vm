import importlib.machinery
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
_loader = importlib.machinery.SourceFileLoader("roblox_seat", str(ROOT / "bin" / "roblox-seat"))
_spec = importlib.util.spec_from_loader("roblox_seat", _loader)
seat = importlib.util.module_from_spec(_spec)
sys.modules["roblox_seat"] = seat
_loader.exec_module(seat)

UUID = "00000000-1111-2222-3333-444444444444"
BOOT = "boot-fake"
PREFIX = "roblox-seat-viewer-"
INVOCATION = "b" * 32


@pytest.fixture(autouse=True)
def no_real_processes(monkeypatch):
    def boom(*a, **k):
        raise AssertionError("tests must never start a real process")
    monkeypatch.setattr(subprocess, "run", boom)
    monkeypatch.setattr(subprocess, "Popen", boom)
    monkeypatch.setattr(seat, "boot_id", lambda: BOOT)
    monkeypatch.setattr(seat.shutil, "which", lambda name: None)


def profile_dict(**kw):
    base = {"schema_version": 1, "profile": "local", "viewer": "virt-viewer",
            "connection": "qemu:///system", "domain": {"uuid": UUID}}
    base.update(kw)
    return base


def write_profile(tmp_path, data, mode=0o600, name="profile.json"):
    path = tmp_path / name
    path.write_text(json.dumps(data))
    path.chmod(mode)
    return path


# ---- assess_session / inspect_unit ----------------------------------------

RECORD = {"boot_id": "boot", "description": "owned", "invocation_id": "original"}
ACTIVE = {"LoadState": "loaded", "Transient": "yes", "Description": "owned",
          "InvocationID": "original", "ActiveState": "active", "MainPID": "123"}


def test_exact_owned_invocation():
    assert seat.assess_session(RECORD, ACTIVE, "boot") == "owned"


def test_reused_unit_is_unknown():
    assert seat.assess_session(RECORD, {**ACTIVE, "InvocationID": "new"}, "boot") == "unknown"


def test_empty_recorded_invocation_is_unknown():
    assert seat.assess_session({**RECORD, "invocation_id": ""}, ACTIVE, "boot") == "unknown"


def test_other_boot_is_finished():
    assert seat.assess_session(RECORD, ACTIVE, "other") == "finished"


def test_not_found_is_finished():
    assert seat.assess_session(RECORD, {"LoadState": "not-found"}, "boot") == "finished"


def test_nontransient_is_unknown():
    assert seat.assess_session(RECORD, {**ACTIVE, "Transient": "no"}, "boot") == "unknown"


def test_dead_main_with_live_children_is_unknown():
    obs = {**ACTIVE, "ActiveState": "failed", "MainPID": "0", "ControlGroupPopulated": "1"}
    assert seat.assess_session(RECORD, obs, "boot") == "unknown"


def test_finished_requires_empty_cgroup():
    obs = {**ACTIVE, "ActiveState": "inactive", "MainPID": "0", "ControlGroupPopulated": "0"}
    assert seat.assess_session(RECORD, obs, "boot") == "finished"


def test_inspect_refuses_foreign_unit_without_running():
    def runner(args):
        raise AssertionError("must not execute")
    with pytest.raises(RuntimeError):
        seat.inspect_unit("ssh.service", runner)


# ---- viewer_argv ------------------------------------------------------------

def test_viewer_argv_kiosk_and_plain():
    prof = profile_dict()
    full = seat.viewer_argv(prof, True, "/usr/bin/virt-viewer")
    assert full == ["/usr/bin/virt-viewer", "--connect", "qemu:///system", "--attach", "--uuid",
                    "--full-screen", "--kiosk", "--kiosk-quit=on-disconnect", UUID]
    plain = seat.viewer_argv(prof, False, "/usr/bin/virt-viewer")
    assert "--kiosk" not in plain and "--kiosk-quit=on-disconnect" not in plain
    assert plain[-1] == UUID


# ---- load_profile -----------------------------------------------------------

def test_load_profile_ok(tmp_path):
    assert seat.load_profile(write_profile(tmp_path, profile_dict()))["domain"]["uuid"] == UUID


@pytest.mark.parametrize("key", ["password", "api_token", "Secret", "cookies", "PassPhrase"])
def test_load_profile_rejects_secret_keys_at_any_depth(tmp_path, key):
    for data in (profile_dict(**{key: "x"}),
                 profile_dict(extra={"deep": [{key: "x"}]})):
        with pytest.raises(RuntimeError):
            seat.load_profile(write_profile(tmp_path, data))


def test_load_profile_rejects_symlink(tmp_path):
    real = write_profile(tmp_path, profile_dict(), name="real.json")
    link = tmp_path / "link.json"
    link.symlink_to(real)
    with pytest.raises(RuntimeError):
        seat.load_profile(link)


@pytest.mark.parametrize("mode", [0o644, 0o640, 0o700, 0o400])
def test_load_profile_rejects_non_0600(tmp_path, mode):
    with pytest.raises(RuntimeError):
        seat.load_profile(write_profile(tmp_path, profile_dict(), mode=mode))


def test_load_profile_rejects_other_viewer(tmp_path):
    with pytest.raises(RuntimeError):
        seat.load_profile(write_profile(tmp_path, profile_dict(viewer="remote-viewer")))


@pytest.mark.parametrize("bad", ["", "not-a-uuid", "AAAAAAAA-1111-2222-3333-44444444444B", UUID + "0", "0000-1111"])
def test_load_profile_rejects_bad_uuid(tmp_path, bad):
    with pytest.raises(RuntimeError):
        seat.load_profile(write_profile(tmp_path, profile_dict(domain={"uuid": bad})))


# ---- open_viewer ------------------------------------------------------------

class FakeSystem:
    """Fake runner for virsh/systemd-run/systemctl; never starts a process."""

    def __init__(self, domstate="running", invocation=INVOCATION):
        self.domstate, self.invocation = domstate, invocation
        self.calls, self.unit, self.description, self.active = [], None, None, False

    def __call__(self, args):
        self.calls.append(list(args))
        if args[0] == "virsh":
            assert args[1:4] == ["--readonly", "-c", "qemu:///system"]
            assert args[4:] == ["domstate", UUID]
            return self.domstate + "\n"
        if args[0] == "systemd-run":
            self.unit = args[args.index("--unit") + 1]
            self.description = args[args.index("--description") + 1]
            self.active = True
            return ""
        if args[:3] == ["systemctl", "--user", "show"]:
            if not self.active:
                return "LoadState=not-found\nActiveState=inactive\nMainPID=0\n"
            return "\n".join([
                "LoadState=loaded", "ActiveState=active", "SubState=running",
                "Description=" + self.description, "Transient=yes",
                "InvocationID=" + self.invocation, "MainPID=4242", "ControlGroup="])
        if args[:3] == ["systemctl", "--user", "stop"]:
            self.active = False
            return ""
        raise AssertionError("unexpected command " + repr(args))


def test_open_refuses_when_domain_not_running(tmp_path):
    p = write_profile(tmp_path, profile_dict())
    fake = FakeSystem(domstate="shut off")
    with pytest.raises(RuntimeError):
        seat.open_viewer(p, tmp_path / "state", runner=fake)
    assert not any(c[0] == "systemd-run" for c in fake.calls)


def test_open_existing_windows_is_rejected(tmp_path):
    p = write_profile(tmp_path, {"schema_version": 1, "profile": "existing-windows", "viewer": "virt-viewer"})
    fake = FakeSystem()
    with pytest.raises(RuntimeError, match="Use direct Studio or facilitator screen-share until P0 confirms a remote route."):
        seat.open_viewer(p, tmp_path / "state", runner=fake)
    assert fake.calls == []


def test_open_launches_owned_unit_and_records_invocation(tmp_path, monkeypatch):
    for name in ("DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "DBUS_SESSION_BUS_ADDRESS", "HOME", "SECRET_THING"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("DISPLAY", ":0")
    monkeypatch.setenv("SECRET_THING", "x")
    monkeypatch.setattr(seat.shutil, "which", lambda n: "/usr/bin/virt-viewer" if n == "virt-viewer" else None)
    p = write_profile(tmp_path, profile_dict())
    state = tmp_path / "state"
    fake = FakeSystem()
    result = seat.open_viewer(p, state, kiosk=True, runner=fake)
    assert result["status"] == "owned"
    launch = next(c for c in fake.calls if c[0] == "systemd-run")
    unit = launch[launch.index("--unit") + 1]
    assert re.fullmatch(r"roblox-seat-viewer-[0-9a-f]{32}\.service", unit)
    cut = launch.index("--")
    assert launch[:cut] == [
        "systemd-run", "--user", "--quiet", "--collect", "--expand-environment=no",
        "--unit", unit, "--description", "Roblox seat owned viewer " + unit,
        "--service-type=exec", "--property=KillMode=control-group", "--property=SendSIGKILL=no",
        "--property=TimeoutStopSec=15s", "--property=Restart=no", "--setenv=DISPLAY"]
    for part in ("--user", "--quiet", "--collect", "--service-type=exec",
                 "--property=KillMode=control-group", "--property=SendSIGKILL=no",
                 "--property=TimeoutStopSec=15s", "--property=Restart=no", "--description"):
        assert part in launch
    assert [a for a in launch if a.startswith("--setenv=")] == ["--setenv=DISPLAY"]
    assert not any("SECRET_THING" in a for a in launch)
    rec_path = state / "viewer.json"
    assert rec_path.stat().st_mode & 0o777 == 0o600
    rec = json.loads(rec_path.read_text())
    assert rec["invocation_id"] == INVOCATION and rec["unit"] == unit and rec["uid"] == os.getuid()
    assert rec["argv"] == seat.viewer_argv(profile_dict(), True, "/usr/bin/virt-viewer")
    assert (state.stat().st_mode & 0o777) == 0o700


@pytest.mark.parametrize("which", ["owned", "unknown"])
def test_open_refuses_when_previous_session_owned_or_unknown(tmp_path, monkeypatch, which):
    monkeypatch.setattr(seat.shutil, "which", lambda n: "/usr/bin/virt-viewer" if n == "virt-viewer" else None)
    p = write_profile(tmp_path, profile_dict())
    state = tmp_path / "state"
    fake = FakeSystem()
    seat.open_viewer(p, state, runner=fake)
    if which == "unknown":
        fake.invocation = "c" * 32  # unit reused by a different invocation
    fake.calls.clear()
    with pytest.raises(RuntimeError):
        seat.open_viewer(p, state, runner=fake)
    assert not any(c[0] == "systemd-run" for c in fake.calls)


# ---- collect ----------------------------------------------------------------

def make_state(tmp_path, runner_active=True):
    state = tmp_path / "state"
    unit = PREFIX + "a" * 32 + ".service"
    record = {"schema_version": 1, "uid": os.getuid(), "unit": unit,
              "description": "Roblox seat owned viewer " + unit, "boot_id": BOOT,
              "invocation_id": INVOCATION, "launch_token": "c" * 32, "argv": ["/usr/bin/true"]}
    seat.private_write(state / "viewer.json", record)
    return state, record


def observed_text(record, **ch):
    v = {"LoadState": "loaded", "ActiveState": "active", "SubState": "running",
         "Description": record["description"], "Transient": "yes",
         "InvocationID": INVOCATION, "MainPID": "99", "ControlGroup": ""}
    v.update(ch)
    return "\n".join(k + "=" + x for k, x in v.items())


def test_collect_owned_without_stop_is_retained_untouched(tmp_path):
    state, record = make_state(tmp_path)
    calls = []
    def runner(args):
        calls.append(args)
        assert "stop" not in args
        return observed_text(record)
    out = seat.collect(state, runner=runner)
    assert out["status"] == "owned"
    assert (state / "viewer.json").is_file() and not (state / "receipts").exists()


def test_collect_stop_reinspects_then_stops_only_the_unit(tmp_path):
    state, record = make_state(tmp_path)
    calls = []
    stopped = []
    def runner(args):
        calls.append(list(args))
        if args[:3] == ["systemctl", "--user", "stop"]:
            stopped.append(args)
            return ""
        if stopped:
            return "LoadState=not-found\nActiveState=inactive\nMainPID=0\n"
        return observed_text(record)
    out = seat.collect(state, stop=True, runner=runner)
    assert stopped == [["systemctl", "--user", "stop", record["unit"]]]
    shows = [i for i, c in enumerate(calls) if c[2] == "show"]
    stop_at = calls.index(stopped[0])
    assert len([i for i in shows if i < stop_at]) >= 2  # inspected, then re-inspected
    assert out["status"] == "collected"
    assert all(c[0] == "systemctl" for c in calls)


def test_collect_changed_identity_before_stop_retained(tmp_path):
    state, record = make_state(tmp_path)
    answers = iter([observed_text(record), observed_text(record, InvocationID="d" * 32)])
    def runner(args):
        assert "stop" not in args
        return next(answers)
    with pytest.raises(RuntimeError, match="identity changed"):
        seat.collect(state, stop=True, runner=runner)
    assert (state / "viewer.json").is_file()


def test_collect_finished_writes_private_receipt_and_removes_record(tmp_path):
    state, record = make_state(tmp_path)
    out = seat.collect(state, runner=lambda a: "LoadState=not-found\nActiveState=inactive\nMainPID=0\n")
    assert out["status"] == "collected"
    receipt = state / "receipts" / (record["unit"] + ".json")
    assert receipt.stat().st_mode & 0o777 == 0o600
    assert json.loads(receipt.read_text())["record"] == record
    assert not (state / "viewer.json").exists()


def test_collect_prunes_oldest_receipts_only_matching_regular_files(tmp_path):
    state = tmp_path / "state"
    state.mkdir(mode=0o700)
    rdir = state / "receipts"
    rdir.mkdir(mode=0o700)
    names = [PREFIX + format(i, "x").rjust(32, "0") + ".service.json" for i in range(6)]
    for i, n in enumerate(names):
        f = rdir / n
        f.write_text("{}")
        os.utime(f, (1000 + i, 1000 + i))
    other = rdir / "notes.txt"
    other.write_text("keep")
    target = tmp_path / "outside.json"
    target.write_text("keep")
    link = rdir / (PREFIX + "f" * 32 + ".service.json")
    link.symlink_to(target)
    os.utime(link, (1, 1), follow_symlinks=False)
    out = seat.collect(state, keep=3, runner=lambda a: pytest.fail("no session"))
    assert out["status"] == "none"
    left = sorted(p.name for p in rdir.iterdir())
    assert names[3:] == [n for n in names if n in left]
    assert not any(n in left for n in names[:3])
    assert "notes.txt" in left and link.name in left and target.read_text() == "keep"


# ---- static guard -----------------------------------------------------------

def test_source_has_no_forced_kill_or_vm_power_actions():
    text = (ROOT / "bin" / "roblox-seat").read_text()
    text = text.replace("SendSIGKILL=no", "")  # the required guard property itself
    for banned in ("pkill", "killall", "SIGKILL", "os.kill", "virsh destroy", "shutdown"):
        assert banned not in text, banned


# ---- install-shortcut -------------------------------------------------------

def test_desktop_arg_quotes():
    assert seat.desktop_arg('a "b" $c `d` 100%\\') == '"a \\"b\\" \\$c \\`d\\` 100%%\\\\"'


def test_install_shortcut_writes_marked_entry(tmp_path):
    out = seat.install_shortcut(tmp_path / "data", runner=lambda a: pytest.fail("no commands expected"))
    path = tmp_path / "data" / "applications" / "roblox-seat.desktop"
    assert Path(out["desktop_file"]) == path
    text = path.read_text()
    assert "X-TCPMP-Managed=true" in text and "Type=Application" in text
    exec_line = next(l for l in text.splitlines() if l.startswith("Exec="))
    assert exec_line.endswith(' "open" "--kiosk"') and str(ROOT / "bin" / "roblox-seat") in exec_line
    seat.install_shortcut(tmp_path / "data", runner=lambda a: pytest.fail("no commands"))  # idempotent


def test_install_shortcut_refuses_unmarked_and_symlink(tmp_path):
    apps = tmp_path / "data" / "applications"
    apps.mkdir(parents=True)
    path = apps / "roblox-seat.desktop"
    path.write_text("[Desktop Entry]\nName=Mine\n")
    with pytest.raises(RuntimeError):
        seat.install_shortcut(tmp_path / "data", runner=lambda a: "")
    assert path.read_text() == "[Desktop Entry]\nName=Mine\n"
    path.unlink()
    target = tmp_path / "target"
    target.write_text("x")
    path.symlink_to(target)
    with pytest.raises(RuntimeError):
        seat.install_shortcut(tmp_path / "data", runner=lambda a: "")
    assert target.read_text() == "x"


def test_install_shortcut_uses_xdg_data_home_and_desktop_tools_only_if_present(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_DATA_HOME", str(tmp_path / "xdg"))
    calls = []
    monkeypatch.setattr(seat.shutil, "which", lambda n: "/usr/bin/" + n if n == "update-desktop-database" else None)
    out = seat.install_shortcut(runner=lambda a: calls.append(list(a)) or "")
    assert Path(out["desktop_file"]) == tmp_path / "xdg" / "applications" / "roblox-seat.desktop"
    assert calls == [["update-desktop-database", str(tmp_path / "xdg" / "applications")]]


# ---- CLI --------------------------------------------------------------------

ROOT_REFUSAL = "Run as the desktop user, without sudo."


@pytest.fixture
def desktop_user(monkeypatch):
    """Run main() as an ordinary desktop user even when the test runner is root.

    Only geteuid is faked: ownership checks still compare against the real
    getuid, which matches the files the test itself creates.
    """
    monkeypatch.setattr(seat.os, "geteuid", lambda: 1000)


def test_main_refuses_root(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(seat.os, "geteuid", lambda: 0)
    rc = seat.main(["audit", "--state-dir", str(tmp_path / "s")])
    assert rc == 2 and json.loads(capsys.readouterr().out)["error"] == ROOT_REFUSAL
    assert not (tmp_path / "s").exists()


def test_main_error_exits_2(tmp_path, capsys, desktop_user):
    rc = seat.main(["open", "--profile", str(tmp_path / "missing.json"), "--state-dir", str(tmp_path / "s")])
    assert rc == 2
    err = json.loads(capsys.readouterr().out)["error"]
    assert err != ROOT_REFUSAL


def test_main_audit_none(tmp_path, capsys, desktop_user):
    rc = seat.main(["audit", "--state-dir", str(tmp_path / "s")])
    assert rc == 0 and json.loads(capsys.readouterr().out)["status"] == "none"


# ---- review fixes: private state, argv shape, record shape -------------------

GOOD_ARGV = ["/usr/bin/virt-viewer", "--connect", "qemu:///system", "--attach", "--uuid",
             "--full-screen", "--kiosk", "--kiosk-quit=on-disconnect", UUID]


@pytest.mark.parametrize("mode", [0o770, 0o707, 0o755, 0o750])
def test_session_lock_rejects_non_private_state_dir(tmp_path, mode):
    state = tmp_path / "state"
    state.mkdir()
    state.chmod(mode)
    with pytest.raises(RuntimeError, match="private"):
        seat.collect(state, runner=lambda a: pytest.fail("must not run"))


def test_session_lock_rejects_symlinked_state_dir(tmp_path):
    real = tmp_path / "real"
    real.mkdir(mode=0o700)
    link = tmp_path / "link"
    link.symlink_to(real)
    with pytest.raises(RuntimeError):
        seat.inventory(link, runner=lambda a: pytest.fail("must not run"))


def test_inventory_rejects_non_0600_record(tmp_path):
    state, record = make_state(tmp_path)
    (state / "viewer.json").chmod(0o644)
    with pytest.raises(RuntimeError, match="0600"):
        seat.inventory(state, runner=lambda a: pytest.fail("must not run"))


def test_inventory_rejects_symlinked_record(tmp_path):
    state, record = make_state(tmp_path)
    real = tmp_path / "elsewhere.json"
    (state / "viewer.json").rename(real)
    (state / "viewer.json").symlink_to(real)
    with pytest.raises(RuntimeError):
        seat.inventory(state, runner=lambda a: pytest.fail("must not run"))


def exec_state(tmp_path, argv=None, invocation=""):
    state = tmp_path / "state"
    unit = PREFIX + "a" * 32 + ".service"
    record = {"schema_version": 1, "uid": os.getuid(), "unit": unit,
              "description": "Roblox seat owned viewer " + unit, "boot_id": BOOT,
              "invocation_id": invocation, "launch_token": "c" * 32, "argv": argv or GOOD_ARGV}
    seat.private_write(state / "viewer.json", record)
    return state, record


def observed_for(record, pid):
    return observed_text(record, MainPID=str(pid))


def test_record_and_exec_rejects_non_0600_record(tmp_path, monkeypatch):
    state, record = exec_state(tmp_path)
    (state / "viewer.json").chmod(0o666)
    monkeypatch.setenv("INVOCATION_ID", INVOCATION)
    with pytest.raises(RuntimeError, match="0600"):
        seat.record_and_exec(state, record["unit"], record["launch_token"],
                             runner=lambda a: pytest.fail("no"), executor=lambda *a: pytest.fail("no exec"))


def test_record_and_exec_rejects_non_private_state_dir(tmp_path, monkeypatch):
    state, record = exec_state(tmp_path)
    state.chmod(0o770)
    monkeypatch.setenv("INVOCATION_ID", INVOCATION)
    with pytest.raises(RuntimeError, match="private"):
        seat.record_and_exec(state, record["unit"], record["launch_token"],
                             runner=lambda a: pytest.fail("no"), executor=lambda *a: pytest.fail("no exec"))


@pytest.mark.parametrize("argv", [
    ["/bin/sh", "-c", "id"],
    ["/usr/bin/evil", "--connect", "qemu:///system", "--attach", "--uuid", "--full-screen", UUID],
    ["/usr/bin/virt-viewer", "--connect", "qemu+ssh://host/system", "--attach", "--uuid", "--full-screen", UUID],
    ["/usr/bin/virt-viewer", "--connect", "qemu:///system", "--attach", "--uuid", "--full-screen", "--kiosk", UUID],
    ["/usr/bin/virt-viewer", "--connect", "qemu:///system", "--attach", "--uuid", "--full-screen", "x", UUID],
    ["/usr/bin/virt-viewer", "--connect", "qemu:///system", "--attach", "--uuid", "--full-screen", "not-uuid"],
    GOOD_ARGV + ["extra"],
    ["virt-viewer", "--connect", "qemu:///system", "--attach", "--uuid", "--full-screen", UUID],
])
def test_record_and_exec_rejects_foreign_argv(tmp_path, monkeypatch, argv):
    state, record = exec_state(tmp_path, argv=argv)
    monkeypatch.setenv("INVOCATION_ID", INVOCATION)
    with pytest.raises(RuntimeError):
        seat.record_and_exec(state, record["unit"], record["launch_token"],
                             runner=lambda a: observed_for(record, os.getpid()),
                             executor=lambda *a: pytest.fail("must not exec"))


def test_record_and_exec_recovers_lost_startup_reply(tmp_path, monkeypatch):
    monkeypatch.setattr(seat.shutil, "which", lambda n: "/usr/bin/virt-viewer" if n == "virt-viewer" else None)
    p = write_profile(tmp_path, profile_dict())
    state = tmp_path / "state"
    def lost(args):
        if args[0] == "virsh":
            return "running\n"
        assert args[0] == "systemd-run" and "--record-and-exec" in args
        raise RuntimeError("startup reply lost")
    with pytest.raises(RuntimeError, match="reply lost"):
        seat.open_viewer(p, state, runner=lost)
    record = json.loads((state / "viewer.json").read_text())
    assert record["invocation_id"] == ""
    executed = []
    def execute(path, argv):
        assert json.loads((state / "viewer.json").read_text())["invocation_id"] == INVOCATION
        executed.append((path, argv))
    monkeypatch.setenv("INVOCATION_ID", INVOCATION)
    seat.record_and_exec(state, record["unit"], record["launch_token"],
                         runner=lambda a: observed_for(record, os.getpid()), executor=execute)
    assert executed == [(record["argv"][0], record["argv"])]


def test_other_process_cannot_record_or_exec(tmp_path, monkeypatch):
    state, record = exec_state(tmp_path)
    monkeypatch.setenv("INVOCATION_ID", INVOCATION)
    with pytest.raises(RuntimeError, match="not this process"):
        seat.record_and_exec(state, record["unit"], record["launch_token"],
                             runner=lambda a: observed_for(record, os.getpid() + 1),
                             executor=lambda *a: pytest.fail("must not exec"))
    assert json.loads((state / "viewer.json").read_text())["invocation_id"] == ""
    with pytest.raises(RuntimeError, match="ownership differs"):
        seat.record_and_exec(state, record["unit"], "wrong-token",
                             runner=lambda a: pytest.fail("no"), executor=lambda *a: pytest.fail("no exec"))


@pytest.mark.parametrize("bad", [[], "x", {"unit": 5}, {"unit": PREFIX + "a" * 32 + ".service", "uid": os.getuid(),
                                                         "argv": "nope", "description": "d", "boot_id": "b",
                                                         "invocation_id": ""}])
def test_malformed_record_is_clean_error(tmp_path, bad, capsys, desktop_user):
    state = tmp_path / "state"
    seat.private_write(state / "viewer.json", bad)
    rc = seat.main(["audit", "--state-dir", str(state)])
    out = json.loads(capsys.readouterr().out)
    assert rc == 2 and "error" in out and out["error"] != ROOT_REFUSAL


@pytest.mark.parametrize("ch", ["\n", "\r", "\t", "\x00"])
def test_shortcut_rejects_control_characters(tmp_path, ch):
    with pytest.raises(RuntimeError):
        seat.desktop_arg("/tmp/a" + ch + "b")
    with pytest.raises(RuntimeError):
        seat.install_shortcut(tmp_path / "d", runner=lambda a: "", profile="/tmp/p" + ch + ".json")
    assert not (tmp_path / "d").exists()


@pytest.mark.parametrize("conn", ["qemu+ext:///system", "qemu+ssh://h/system", "qemu:///system?x=1", "qemu:///other"])
def test_load_profile_restricts_connection(tmp_path, conn):
    with pytest.raises(RuntimeError):
        seat.load_profile(write_profile(tmp_path, profile_dict(connection=conn)))


def test_load_profile_allows_session_connection(tmp_path):
    assert seat.load_profile(write_profile(tmp_path, profile_dict(connection="qemu:///session")))
