# Linux seat: `roblox-seat`

`bin/roblox-seat` opens a local libvirt VM console in `virt-viewer` and owns
exactly that one viewer session. Standard library only; no credentials anywhere.

## Setup

1. Copy `seat.example.json` to `~/.config/roblox-seat/profile.json`, replace the
   UUID with your VM's (`virsh --readonly -c qemu:///system domuuid <name>`), and
   `chmod 600` it. The tool refuses symlinks, other owners, any mode but 0600, any
   key containing `pass`, `token`, `secret` or `cookie`, any viewer except
   `virt-viewer`, and a malformed UUID.
2. `roblox-seat install-shortcut` writes `$XDG_DATA_HOME/applications/roblox-seat.desktop`
   (marker `X-TCPMP-Managed=true`; never overwrites an unmarked file or symlink).

## Commands

`roblox-seat {open [--kiosk] | audit | collect | close-viewer | install-shortcut} [--profile PATH] [--state-dir PATH]`

Defaults: profile `$XDG_CONFIG_HOME/roblox-seat/profile.json`, state
`$XDG_STATE_HOME/roblox-seat` (0700). Output is JSON; exit 0 on success, 2 on error.

- `open`: requires `virsh --readonly domstate` to report `running`, and no earlier
  session that is owned or unknown. Starts `systemd-run --user` unit
  `roblox-seat-viewer-<uuid4 hex>.service` (graceful stop, no forced kill) and
  records its `InvocationID`, boot id and uid in `viewer.json` (0600).
- `audit`: reports `none`, `owned`, `finished` or `unknown`; changes nothing.
- `collect`: archives a session proven finished to `receipts/<unit>.json` (0600) and
  removes `viewer.json`. Owned or unknown sessions are retained. Keeps the newest 50 receipts.
- `close-viewer`: re-reads identity, then runs `systemctl --user stop <unit>` for the
  owned unit only, and collects if it ended. The VM is never touched.
- `profile: "existing-windows"` is not supported (exit 2): FreeRDP cannot prompt for
  credentials from a service and none may be stored. Use direct Studio or facilitator
  screen-share until P0 confirms a remote route.

## Requirements and safety notes

- `systemd-run --expand-environment=no` needs systemd 254 or newer.
- `connection` must be exactly `qemu:///system` or `qemu:///session`.
- The state dir must be owner-only (no group/other bits) and `viewer.json` your own
  0600 regular file; otherwise the tool refuses to read it. The service wrapper only
  executes a `virt-viewer` command of the exact shape `open` records.

## Not verified without real hardware

Real `systemd-run`/`virt-viewer`/`virsh` behaviour, desktop-environment display
variable routing, and shortcut appearance are covered only by fakes in
`tests/test_seat.py`. Verify on a real seat before relying on them.
