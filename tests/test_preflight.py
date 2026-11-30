import importlib.machinery
import importlib.util
import json
import os
import socket
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
_loader = importlib.machinery.SourceFileLoader("roblox_vm", str(ROOT / "bin" / "roblox-vm"))
_spec = importlib.util.spec_from_loader("roblox_vm", _loader)
rvm = importlib.util.module_from_spec(_spec)
sys.modules["roblox_vm"] = rvm
_loader.exec_module(rvm)

GOOD = dict(arch="x86_64", cpu_virt_flag=True, kvm_accessible=True,
            logical_cpus=8, mem_total_mib=16384, disk_free_gib=200.0, gpu_renderer=None)


def inv(**kw):
    return rvm.HostInventory.from_dict({**GOOD, **kw})


def status(report, name):
    return next(c.status for c in report.checks if c.name == name)


def write_inv(tmp_path, **kw):
    p = tmp_path / "inv.json"
    p.write_text(json.dumps({**GOOD, **kw}))
    return str(p)


@pytest.fixture(autouse=True)
def no_side_effects(monkeypatch):
    """Any subprocess or network use is a test failure."""
    def boom(*a, **k):
        raise AssertionError("roblox-vm must not spawn processes or open sockets")
    monkeypatch.setattr(subprocess, "run", boom)
    monkeypatch.setattr(subprocess, "Popen", boom)
    monkeypatch.setattr(socket, "socket", boom)
    monkeypatch.setattr(os, "system", boom)


def test_capable_host_passes_local():
    r = rvm.evaluate(inv(), rvm.PROFILES["local"])
    assert r.ok
    assert status(r, "memory") == rvm.PASS


def test_missing_virtualization_fails():
    r = rvm.evaluate(inv(cpu_virt_flag=False, kvm_accessible=False), rvm.PROFILES["local"])
    assert not r.ok
    assert status(r, "cpu-virtualization") == rvm.FAIL
    assert status(r, "kvm-device") == rvm.FAIL


@pytest.mark.parametrize("mem,expected", [(16384, "PASS"), (12288, "WARN"), (8192, "FAIL")])
def test_8g_guest_feasibility(mem, expected):
    r = rvm.evaluate(inv(mem_total_mib=mem), rvm.PROFILES["local"])
    assert status(r, "memory") == expected


def test_nominal_16g_host_reporting_less_memtotal_passes():
    r = rvm.evaluate(inv(mem_total_mib=16087), rvm.PROFILES["local"])
    assert status(r, "memory") == rvm.PASS


def test_4g_guest_is_always_labelled_experiment():
    r = rvm.evaluate(inv(mem_total_mib=8192), rvm.PROFILES["local-4g"])
    assert status(r, "memory") == rvm.PASS
    assert status(r, "guest-size") == rvm.WARN
    assert r.ok  # feasible, but flagged


def test_low_disk_fails():
    r = rvm.evaluate(inv(disk_free_gib=50.0), rvm.PROFILES["local"])
    assert status(r, "disk") == rvm.FAIL
    assert not r.ok


def test_graphics_and_lesson_rows_never_pass():
    for name in rvm.PROFILES:
        r = rvm.evaluate(inv(gpu_renderer="llvmpipe"), rvm.PROFILES[name])
        assert status(r, "studio-3d") == rvm.UNVERIFIED
        assert status(r, "save-reopen-reconnect") == rvm.UNVERIFIED


def test_existing_windows_profile_ignores_host_virtualization():
    r = rvm.evaluate(inv(cpu_virt_flag=False, mem_total_mib=4096, disk_free_gib=5), rvm.PROFILES["existing-windows"])
    assert r.ok


def test_invalid_profile_exits_2(tmp_path, capsys):
    assert rvm.main(["doctor", "--profile", "bogus", "--inventory", write_inv(tmp_path)]) == 2
    assert "unknown profile" in capsys.readouterr().err


def test_invalid_inventory_exits_2(tmp_path):
    p = tmp_path / "bad.json"
    p.write_text(json.dumps({"arch": "x86_64"}))
    assert rvm.main(["doctor", "--inventory", str(p)]) == 2


def test_provision_without_dry_run_refuses(tmp_path, capsys):
    assert rvm.main(["provision", "--profile", "local", "--inventory", write_inv(tmp_path)]) == 2
    assert "apply is not implemented" in capsys.readouterr().err


def test_dry_run_prints_plan_and_mutates_nothing(tmp_path, capsys, monkeypatch):
    inv_path = write_inv(tmp_path)
    home = tmp_path / "home"
    home.mkdir()
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.chdir(home)
    before = sorted(p for p in tmp_path.rglob("*"))
    assert rvm.main(["provision", "--dry-run", "--profile", "local", "--inventory", inv_path]) == 0
    out = capsys.readouterr().out
    assert "DRY RUN" in out and "nothing will be changed" in out
    assert "NAT networking only" in out
    assert sorted(p for p in tmp_path.rglob("*")) == before


def test_dry_run_on_blocked_host_exits_1_and_says_blocked(tmp_path, capsys):
    assert rvm.main(["provision", "--dry-run", "--inventory", write_inv(tmp_path, mem_total_mib=8192)]) == 1
    assert "blocked" in capsys.readouterr().out


def test_json_output(tmp_path, capsys):
    assert rvm.main(["doctor", "--json", "--inventory", write_inv(tmp_path, disk_free_gib=10)]) == 1
    data = json.loads(capsys.readouterr().out)
    assert data["ok"] is False
    assert {"name": "disk", "status": "FAIL"}.items() <= next(c for c in data["checks"] if c["name"] == "disk").items()


def test_live_collect_is_read_only(tmp_path):
    # Runs against this machine's /proc; only asserts shape and no writes.
    before = sorted(tmp_path.rglob("*"))
    i = rvm.collect(str(tmp_path))
    assert isinstance(i, rvm.HostInventory) and i.mem_total_mib >= 0
    assert sorted(tmp_path.rglob("*")) == before


@pytest.mark.parametrize("kw", [dict(cpu_virt_flag="false"), dict(kvm_accessible=1)])
def test_non_boolean_flags_exit_2(tmp_path, kw):
    assert rvm.main(["doctor", "--inventory", write_inv(tmp_path, **kw)]) == 2


@pytest.mark.parametrize("bad", ["100", -1, float("inf"), float("nan")])
def test_invalid_disk_exit_2(tmp_path, bad):
    p = tmp_path / "inv.json"
    p.write_text(json.dumps({**GOOD, "disk_free_gib": bad}, allow_nan=True))
    assert rvm.main(["doctor", "--inventory", str(p)]) == 2


@pytest.mark.parametrize("profile,floor", [("local", 12288), ("local-4g", 8192)])
def test_one_mib_below_hard_floor_exits_1(tmp_path, capsys, profile, floor):
    below = write_inv(tmp_path, mem_total_mib=floor - 1)
    assert rvm.main(["doctor", "--profile", profile, "--inventory", below]) == 1
    capsys.readouterr()
    r = rvm.evaluate(inv(mem_total_mib=floor - 1), rvm.PROFILES[profile])
    assert status(r, "memory") == "FAIL"
    r = rvm.evaluate(inv(mem_total_mib=floor), rvm.PROFILES[profile])
    assert status(r, "memory") != "FAIL"


@pytest.mark.parametrize("kw", [
    dict(mem_total_mib="16384"), dict(mem_total_mib=True), dict(logical_cpus=True),
    dict(logical_cpus="8"), dict(mem_total_mib=16384.9), dict(mem_total_mib=-5),
    dict(arch=None), dict(arch=["x86_64"]), dict(logical_cpus=0),
    dict(gpu_renderer=5),
])
def test_invalid_numeric_or_arch_fields_exit_2(tmp_path, kw):
    assert rvm.main(["doctor", "--inventory", write_inv(tmp_path, **kw)]) == 2
