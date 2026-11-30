# Real-device acceptance (P3)

`roblox-vm doctor` checks prerequisites only. Every row below is **unverified** until the Academy operator runs it on the actual seat and records the result. Use synthetic or cleared fixtures only; record no learner data, account names or hardware IDs.

Record for each run: date, profile (`existing-windows`, `local`, `local-4g`, or the seat tiers `low`, `medium`, `high`, `ultra`; `auto` picks one for the host), viewer used, Studio version, and the renderer Studio reports (File > Studio Settings > Rendering, or the MicroProfiler header). A software renderer (e.g. Microsoft Basic Render Driver, llvmpipe, WARP) is a **fail** for row 2 even if Studio opens.

| # | Step (from the Linux endpoint) | Pass bar | Result |
|---|---|---|---|
| 1 | Select **Open Studio**; sign in once | Studio ready ≤ 90 s after sign-in | |
| 2 | Open the Obby fixture; start Playtest | Playtest ≤ 30 s; hardware renderer reported; camera and WASD usable at 1080p | |
| 3 | Obby: spawn, hit checkpoint, die, respawn at checkpoint | Works | |
| 4 | Chair fixture: take branch A, reset, take branch B | Both branches and reset work | |
| 5 | Make a marked edit (rename a Part to `ACCEPT-<date>`), save to the learner project folder, close Studio | Save completes | |
| 6 | Restart the session (sign out / reboot guest), reopen the place | `ACCEPT-<date>` present | |
| 7 | Mid-playtest, drop the network on the Linux side for 30 s, reconnect | Same session resumes; unsaved edit still present | |
| 8 | Export one file to the agreed export path | Exactly one file appears; no other host path writable | |
| 9 | From the learner session try: host folders, drive mapping, clipboard paste from host, Settings, admin prompt | All blocked | |
| 10 | 30-minute class run | No crash; controls stay usable | |
| 11 | After a Studio update, repeat 2, 5, 6 | Pass; rollback path tested without erasing row-5 save | |

Any skipped row is reported as **unverified**, not pass. Go/no-go is E.L.L.A.'s call on this evidence.

Without --profile, doctor picks the highest tier this host fits.
