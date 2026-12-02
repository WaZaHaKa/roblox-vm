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


# ---- seat tiers, recommend, global table ----

TIER_ROWS = {
    "low": (6144, 4096, 12288, 2, True),
    "medium": (8192, 4096, 16384, 4, False),
    "high": (12288, 6144, 24576, 6, False),
    "ultra": (16384, 6144, 32768, 8, False),
}
TIERS_LITERAL = """{
  "schema": 1,
  "tiers": [
    {"name": "low", "guest_ram_gib": 6, "vcpus": 2, "host_reserve_gib": 4, "qemu_overhead_gib": 2, "floor_gib": 12, "recommended_gib": 12, "cpus_needed": 4, "disk_gib": 80, "experiment": true},
    {"name": "medium", "guest_ram_gib": 8, "vcpus": 4, "host_reserve_gib": 4, "qemu_overhead_gib": 2, "floor_gib": 14, "recommended_gib": 16, "cpus_needed": 6, "disk_gib": 80, "experiment": false},
    {"name": "high", "guest_ram_gib": 12, "vcpus": 6, "host_reserve_gib": 6, "qemu_overhead_gib": 2, "floor_gib": 20, "recommended_gib": 24, "cpus_needed": 8, "disk_gib": 80, "experiment": false},
    {"name": "ultra", "guest_ram_gib": 16, "vcpus": 8, "host_reserve_gib": 6, "qemu_overhead_gib": 2, "floor_gib": 24, "recommended_gib": 32, "cpus_needed": 10, "disk_gib": 80, "experiment": false}
  ]
}"""


@pytest.mark.parametrize("name,row", TIER_ROWS.items())
def test_tier_values(name, row):
    p = rvm.PROFILES[name]
    guest, reserve, target, vcpus, exp = row
    assert (p.kind, p.guest_ram_mib, p.host_reserve_mib, p.host_ram_target_mib, p.vcpus, p.disk_gib, p.experiment) \
        == ("kvm", guest, reserve, target, vcpus, 80, exp)


def test_local_profiles_keep_default_reserve():
    assert rvm.PROFILES["local"].host_reserve_mib == rvm.PROFILES["local-4g"].host_reserve_mib == 4096


@pytest.mark.parametrize("name,row", TIER_ROWS.items())
def test_tier_floor_boundary(tmp_path, capsys, name, row):
    floor = next(t["floor_gib"] for t in rvm.TIERS if t["name"] == name) * 1024
    kw = dict(logical_cpus=16)
    assert rvm.main(["doctor", "--profile", name, "--inventory", write_inv(tmp_path, mem_total_mib=floor - 1, **kw)]) == 1
    capsys.readouterr()
    assert status(rvm.evaluate(inv(mem_total_mib=floor - 1, **kw), rvm.PROFILES[name]), "memory") == "FAIL"
    assert status(rvm.evaluate(inv(mem_total_mib=floor, **kw), rvm.PROFILES[name]), "memory") != "FAIL"


@pytest.mark.parametrize("name,row", TIER_ROWS.items())
def test_tier_target_boundary_warns(name, row):
    t = next(t for t in rvm.TIERS if t["name"] == name)
    threshold = max(t["floor_gib"], t["recommended_gib"] * 0.95) * 1024
    if threshold == t["floor_gib"] * 1024:
        pytest.skip("floor is the WARN threshold for this tier (no separate WARN band)")
    below = int(threshold) - 1
    at = -(-int(threshold * 1000) // 1000)
    assert status(rvm.evaluate(inv(mem_total_mib=below, logical_cpus=16), rvm.PROFILES[name]), "memory") == "WARN"
    assert status(rvm.evaluate(inv(mem_total_mib=at, logical_cpus=16), rvm.PROFILES[name]), "memory") == "PASS"


@pytest.mark.parametrize("name,row", TIER_ROWS.items())
def test_tier_vcpu_warn(name, row):
    v = row[3]
    assert status(rvm.evaluate(inv(mem_total_mib=65536, logical_cpus=v + 1), rvm.PROFILES[name]), "vcpus") == "WARN"
    assert status(rvm.evaluate(inv(mem_total_mib=65536, logical_cpus=v + 2), rvm.PROFILES[name]), "vcpus") == "PASS"


@pytest.mark.parametrize("name", rvm.TIER_NAMES)
def test_only_low_has_experiment_warn(name):
    r = rvm.evaluate(inv(mem_total_mib=65536, logical_cpus=16), rvm.PROFILES[name])
    assert any(c.name == "guest-size" for c in r.checks) == (name == "low")


@pytest.mark.parametrize("kw", [
    dict(), dict(mem_total_mib=12288), dict(mem_total_mib=8192), dict(mem_total_mib=16087),
    dict(logical_cpus=5), dict(disk_free_gib=50.0), dict(cpu_virt_flag=False, kvm_accessible=False),
    dict(arch="aarch64"), dict(gpu_renderer="llvmpipe"),
])
def test_medium_equals_local(kw):
    # Only the memory row differs: a tier uses the tier-table rule, local keeps its own.
    a = rvm.evaluate(inv(**kw), rvm.PROFILES["local"])
    b = rvm.evaluate(inv(**kw), rvm.PROFILES["medium"])
    rest = lambda r: [c for c in r.checks if c.name != "memory"]
    assert rest(a) == rest(b)


def test_invalid_profile_lists_new_names(tmp_path, capsys):
    assert rvm.main(["doctor", "--profile", "bogus", "--inventory", write_inv(tmp_path)]) == 2
    err = capsys.readouterr().err
    for n in ("auto", "low", "medium", "high", "ultra"):
        assert n in err


def test_json_includes_tier_only_for_tiers(tmp_path, capsys):
    rvm.main(["doctor", "--json", "--profile", "high", "--inventory", write_inv(tmp_path, mem_total_mib=32768)])
    assert json.loads(capsys.readouterr().out)["tier"] == "high"
    rvm.main(["doctor", "--json", "--profile", "local", "--inventory", write_inv(tmp_path)])
    assert "tier" not in json.loads(capsys.readouterr().out)


def test_provision_dry_run_accepts_tier(tmp_path, capsys):
    assert rvm.main(["provision", "--dry-run", "--profile", "ultra",
                     "--inventory", write_inv(tmp_path, mem_total_mib=32768, logical_cpus=12)]) == 0
    assert "profile ultra" in capsys.readouterr().out


def test_tiers_json_is_exact(capsys):
    assert rvm.main(["tiers", "--json"]) == 0
    out = capsys.readouterr().out
    assert out.endswith("\n")
    assert json.loads(out) == json.loads(TIERS_LITERAL)
    # key order and indent=2 form
    assert out == json.dumps(json.loads(TIERS_LITERAL), indent=2, sort_keys=False) + "\n"


def test_tiers_table_matches_profiles():
    for t in rvm.TIERS:
        assert t["floor_gib"] == t["guest_ram_gib"] + t["host_reserve_gib"] + t["qemu_overhead_gib"]
        assert t["cpus_needed"] == t["vcpus"] + 2


# golden: total, avail, logical, physical, other, disk -> tier, fit, limited_by, busy, disk_short
GOLDEN = [
    (11.9, None, 4, None, 0, None, None, "wont-fit", "ram", False, False),
    (11.0, None, 4, None, 0, None, None, "wont-fit", "ram", False, False),
    (15.7, None, 8, 4, 0, None, "medium", "fits", "ram", False, False),
    (31.3, None, 8, 4, 0, None, "medium", "fits", "cores", False, False),
    (31.3, None, 16, 8, 0, None, "ultra", "fits", "none", False, False),
    (24, None, 12, 6, 0, None, "high", "fits", "ram", False, False),
    (24, None, 12, 6, 8, None, "medium", "fits", "ram", False, False),
    (21.4, None, 12, None, 0, None, "medium", "fits", "ram", False, False),
    (13, None, 4, None, 0, None, "low", "fits", "ram", False, False),
    (13, None, 3, None, 0, None, None, "wont-fit", "cpu", False, False),
    (32, 10, 16, 8, 0, None, "ultra", "fits", "none", True, False),
    (16, None, 8, 4, 0, 50, "medium", "fits", "ram", False, True),
]


def _facts(total, avail, logical, physical, other, disk):
    return dict(total_gib=total, available_gib=avail, logical_cpus=logical,
                physical_cores=physical, other_vms_gib=other, disk_free_gib=disk)


@pytest.mark.parametrize("case", GOLDEN, ids=[f"golden{i + 1}" for i in range(len(GOLDEN))])
def test_golden_cases_function_and_cli(tmp_path, capsys, case):
    *facts, tier, fit, limited, busy, short = case
    res = rvm.recommend(_facts(*facts))
    assert (res["tier"], res["fit"], res["limited_by"], res["busy"], res["disk_short"], res["source"]) \
        == (tier, fit, limited, busy, short, "auto")
    assert list(res) == ["tier", "fit", "source", "limited_by", "busy", "disk_short", "reasons"]
    assert res["reasons"] and all(isinstance(x, str) for x in res["reasons"])
    f = tmp_path / "facts.json"
    f.write_text(json.dumps(_facts(*facts)))
    code = rvm.main(["recommend", "--facts", str(f), "--json"])
    assert code == 0  # R27: any valid result exits 0
    assert json.loads(capsys.readouterr().out) == res


def test_low_fits_boundary_is_its_floor():
    # low: floor 12 == recommended 12, so the 0.95 slack must not let it fit below the floor.
    at = rvm.recommend(_facts(12.0, None, 4, None, 0, None))
    assert (at["tier"], at["fit"], at["limited_by"]) == ("low", "fits", "ram")
    below = rvm.recommend(_facts(11.99, None, 4, None, 0, None))
    assert (below["tier"], below["fit"], below["limited_by"]) == (None, "wont-fit", "ram")


def test_manual_low_below_floor_is_wont_fit():
    res = rvm.recommend(_facts(11.9, None, 4, None, 0, None), "low")
    assert (res["tier"], res["fit"], res["source"], res["limited_by"]) == ("low", "wont-fit", "user", "ram")


def test_other_vms_reason_wording():
    held = rvm.recommend(_facts(24, None, 12, 6, 8, None))["reasons"][0]
    assert held == "RAM 24.0 GiB (8.0 GiB held by other VMs) -> 16.0 GiB usable"
    assert any("not inspected" in r for r in rvm.recommend(_facts(24, None, 12, 6, 0, None))["reasons"])


def test_manual_tier_source_user():
    res = rvm.recommend(_facts(24, None, 12, 6, 0, None), "ultra")
    assert res["tier"] == "ultra" and res["source"] == "user" and res["fit"] == "tight"
    assert res["limited_by"] == "ram"


def test_recommend_from_inventory_with_optional_fields(tmp_path, capsys):
    p = write_inv(tmp_path, mem_total_mib=24576, logical_cpus=12, physical_cores=6, other_vms_mib=8192,
                  mem_available_mib=20000)
    assert rvm.main(["recommend", "--inventory", p, "--json"]) == 0
    assert json.loads(capsys.readouterr().out)["tier"] == "medium"


def test_old_inventory_still_valid():
    i = inv()
    assert (i.physical_cores, i.mem_available_mib, i.other_vms_mib) == (None, None, 0)


@pytest.mark.parametrize("kw", [
    dict(physical_cores=True), dict(physical_cores="4"), dict(physical_cores=0), dict(physical_cores=2.5),
    dict(mem_available_mib=True), dict(mem_available_mib=-1), dict(mem_available_mib="9"),
    dict(other_vms_mib=True), dict(other_vms_mib=-1), dict(other_vms_mib=1.5), dict(other_vms_mib=None),
])
def test_invalid_optional_inventory_fields_exit_2(tmp_path, kw):
    assert rvm.main(["doctor", "--inventory", write_inv(tmp_path, **kw)]) == 2
    assert rvm.main(["recommend", "--inventory", write_inv(tmp_path, **kw)]) == 2


@pytest.mark.parametrize("bad", [
    dict(total_gib=True), dict(total_gib="8"), dict(logical_cpus=True), dict(logical_cpus=0),
    dict(physical_cores=False), dict(other_vms_gib=-1), dict(available_gib="1"), dict(disk_free_gib=True),
])
def test_invalid_facts_exit_2(tmp_path, bad):
    f = tmp_path / "facts.json"
    f.write_text(json.dumps({**_facts(16, None, 8, 4, 0, None), **bad}))
    assert rvm.main(["recommend", "--facts", str(f)]) == 2


def test_doctor_auto_is_default_and_evaluates_chosen(tmp_path, capsys):
    p = write_inv(tmp_path, mem_total_mib=32768, logical_cpus=16, physical_cores=8)
    assert rvm.main(["doctor", "--json", "--inventory", p]) == 0
    d = json.loads(capsys.readouterr().out)
    assert d["tier"] == "ultra" and d["recommendation"]["tier"] == "ultra"


def test_doctor_auto_nothing_fits_fails(tmp_path, capsys):
    assert rvm.main(["doctor", "--inventory", write_inv(tmp_path, mem_total_mib=8192)]) == 1


def test_live_recommend_spawns_nothing_and_notes_other_vms(capsys):
    assert rvm.main(["recommend", "--json"]) in (0, 1)
    res = json.loads(capsys.readouterr().out)
    assert any("not inspected" in r for r in res["reasons"])


# ---- doctor memory row agrees with the tier rule (R30) ----

def _mem(tmp_path, capsys, *args, **kw):
    code = rvm.main(["doctor", "--json", "--inventory", write_inv(tmp_path, **kw), *args])
    d = json.loads(capsys.readouterr().out)
    return code, next(c for c in d["checks"] if c["name"] == "memory"), d


def test_doctor_auto_119_gib_memory_fails(tmp_path, capsys):
    code, mem, d = _mem(tmp_path, capsys, mem_total_mib=round(11.9 * 1024), logical_cpus=4)
    assert code == 1 and mem["status"] == "FAIL" and d["profile"] == "low"
    assert "12" in mem["detail"]


def test_doctor_auto_125_gib_memory_passes(tmp_path, capsys):
    code, mem, d = _mem(tmp_path, capsys, mem_total_mib=round(12.5 * 1024), logical_cpus=4)
    assert d["profile"] == "low" and mem["status"] == "PASS"


def test_doctor_tier_other_vms_below_floor_fails(tmp_path, capsys):
    # 16 GiB total, 4 GiB held elsewhere -> 12 effective: medium floor is 14.
    code, mem, _ = _mem(tmp_path, capsys, "--profile", "medium", mem_total_mib=16384,
                        other_vms_mib=4096, logical_cpus=8)
    assert code == 1 and mem["status"] == "FAIL"
    assert "12.0" in mem["detail"] and "14" in mem["detail"]


def test_doctor_tier_other_vms_warn_band(tmp_path, capsys):
    # medium: effective 15.0 is >= floor 14 but < 15.2 -> WARN
    _, mem, _ = _mem(tmp_path, capsys, "--profile", "medium", mem_total_mib=16384,
                     other_vms_mib=1024, logical_cpus=8)
    assert mem["status"] == "WARN"


def test_doctor_tier_floor_is_floor_gib_not_guest_plus_reserve(tmp_path, capsys):
    # medium guest+reserve = 12 GiB, floor_gib = 14: 13 GiB must FAIL for a tier.
    _, mem, _ = _mem(tmp_path, capsys, "--profile", "medium", mem_total_mib=13 * 1024, logical_cpus=8)
    assert mem["status"] == "FAIL"


def test_non_tier_profile_memory_unchanged_by_other_vms():
    r = rvm.evaluate(inv(mem_total_mib=16384, other_vms_mib=8192), rvm.PROFILES["local"])
    assert status(r, "memory") == "PASS"
    r = rvm.evaluate(inv(mem_total_mib=12288), rvm.PROFILES["local"])
    assert status(r, "memory") == "WARN"


# ---- physical_cores must not exceed logical_cpus ----

def test_inventory_physical_cores_above_logical_exits_2(tmp_path, capsys):
    p = write_inv(tmp_path, logical_cpus=4, physical_cores=8)
    for cmd in ("doctor", "recommend"):
        assert rvm.main([cmd, "--inventory", p]) == 2
        assert "physical_cores" in capsys.readouterr().err
    assert rvm.main(["doctor", "--inventory", write_inv(tmp_path, logical_cpus=4, physical_cores=4)]) in (0, 1)


def test_facts_physical_cores_above_logical_exits_2(tmp_path, capsys):
    f = tmp_path / "facts.json"
    f.write_text(json.dumps(_facts(16, None, 4, 8, 0, None)))
    assert rvm.main(["recommend", "--facts", str(f)]) == 2
    assert "physical_cores" in capsys.readouterr().err
    f.write_text(json.dumps(_facts(16, None, 4, 4, 0, None)))
    assert rvm.main(["recommend", "--facts", str(f)]) == 0


def test_reasons_are_ascii():
    res = rvm.recommend(_facts(24, None, 12, 6, 8, 50))
    assert all(r.isascii() for r in res["reasons"])
