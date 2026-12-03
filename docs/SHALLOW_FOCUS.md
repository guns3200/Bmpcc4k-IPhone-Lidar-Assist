# Shallow Focus Mode: implementation report

Status: **written and unit-tested in code, not yet compiled or tested on the camera.**

## 0. Hardware (corrected 29 Nov 2026)

| | Profile 1 | Profile 2 |
|---|---|---|
| Lens | Panasonic Lumix G Vario 7-14mm f/4 | Sigma 18-35mm f/1.8 DC HSM Art (Canon EF) |
| Mount | native Micro Four Thirds, direct on the BMPCC 4K | EF, Metabones 0.71x Speed Booster Ultra to MFT |
| Maximum aperture | f/4 | f/1.8 physical (the camera may show about f/1.3 with the booster) |
| Closest focus | 25 cm (verified on the rig) | 28 cm published (enter it; not verified on the rig) |
| Focus mode | **standard** (verified in field tests) | **Shallow Focus Mode, primary target f/2.0** |
| Stress test | none needed | **f/1.8 wide open**; f/1.4 is not physically possible on this lens |
| Comparison apertures | f/4, f/5.6 | f/2.8, f/4 |

Each lens preset keeps fully separate calibration marks, closest focus, Shallow Focus settings and focus response.
Shallow Focus Mode is off by default and has never been switched on for the Panasonic presets.

**Which "f/2.0"?** With a Speed Booster the BMPCC may display the boosted f-number (lens f-number x 0.71).
The field clip labelled "Sigma 25 mm f/1.4" was therefore probably shot at **lens f/2.0** (shown as about f/1.4).
This report treats "f/2.0" as the lens setting (the harder case), and also gives lens f/2.8, which is what a camera
display of f/2.0 would correspond to. Please confirm which one you mean.

## 1. Audit: the autofocus pipeline and where delay comes from

| Stage | Where | Delay | Measurable by the app? |
|---|---|---|---|
| Frame capture | ARKit, 60 fps | up to 17 ms | yes (frame timestamp) |
| Waiting for a detection frame | `DepthTracker.session(_:didUpdate:)`: Vision runs every 3rd frame (every 6th when the phone is hot) | 0-50 ms (0-100 ms hot) | yes (readings per second) |
| Detection | Vision face/pose request + size-to-distance | typically 10-30 ms | **yes: "Frame to detection"** |
| Hand-off to the main thread | `DispatchQueue.main.async` | ~1-5 ms | **yes: "Detection to engine"** |
| Filtering (smoothing) | `FocusEngine` | the largest software delay: standard mode settles over 0.15-0.50 s | yes (indirectly: speed, predicted distance) |
| Engine to command | `FocusController.ingestEngine` + `FocusDriver` | < 1 ms | **yes: "Engine to command"** |
| Bluetooth | `BMDCamera.flush`, write-with-response, one write in flight, newer values coalesce | one round trip, often 15-50 ms | **yes: "Bluetooth write to camera ack"** |
| Camera to adapter to lens | BMPCC passes Lens/Focus to the Metabones adapter (Sigma only) | unknown | **no**: lens step test |
| Lens motor | Sigma HSM / Panasonic stepping motor | unknown | **no**: lens step test |

Field evidence (Sigma at 25 mm, probably lens f/2.0): footage sharp whenever the subject stopped (including 0.9 m),
soft while walking. That points at delay, not at calibration.

## 2. What Shallow Focus Mode changes (and what it does not)

Per lens preset (`FocusProfile.shallow`, optional, so older presets decode unchanged; off by default):

- **Settle** (`stillTau`, default 0.30 s, range 0.20-0.50; standard 0.50 s): the time constant the filter relaxes to
  when the subject looks still. Lower reacts sooner when they start moving.
- **Prediction** (`lead`, default 150 ms, range 0-250; standard 100 ms): aims ahead along the measured velocity, only
  while tracking confidence is high, capped at 15 % of the distance, off when tracking is lost or the subject is
  outside the calibrated range (unchanged rules).
- **Prediction fades as the subject slows** (`fadeLeadWithMotion`, default on): lead x (1 - stillness), so a
  sudden stop does not carry focus past the subject.
- **Clamped to the lens's limit** (`maxTargetInverse`): prediction never aims nearer than the preset's closest focus.

Standard mode keeps exactly the same settings as before (`FocusController.engineParams`, unit-tested).

## 3. Simulation results (SIMULATION ONLY)

Model: depth of field in diopters, half DOF = N_eff c / f_eff^2, c = 0.015 mm; Sigma at 25 mm with the 0.71x booster
(f_eff 17.75 mm, N_eff = 0.71 N); Panasonic at 14 mm native. "In DOF" = lens focused within the depth of field of the
subject's true distance. Calibration marks 0.9 / 1.2 / 1.5 / 2.0 / 2.6 m. Smoothing 0.15 s, max speed 2.0/s, dead
zone 0.004. 10 seeds per scenario. Reproducible with `PYTHONHASHSEED=0`. Full output: `docs/SHALLOW_FOCUS_SIM.txt`.

Overall, 120 ms command delay (in DOF / in DOF while moving / stop overshoot):

| Configuration | Standard | Shallow default |
|---|---|---|
| **Sigma, lens f/2.0 (PRIMARY)** | 80 % / 48 % / 8.7 cm | **85 % / 63 % / 8.9 cm** |
| Sigma, lens f/1.8 wide open (stress) | 77 % / 44 % | 82 % / 57 % |
| Sigma, lens f/2.8 (= display f/2.0?) | 89 % / 66 % | 93 % / 79 % |
| Panasonic 14 mm f/4, native | 99.6 % / 98.8 % | not needed |

Per test, Sigma lens f/2.0 (in DOF / while moving):

| Test | Standard | Shallow default |
|---|---|---|
| A. still, 1.5 m | 100 % | 99.7 % (about 1.6x more small corrections) |
| E. still, 0.9 m | 95 % | 96 % |
| B. slow walk toward, 1.5 to 0.9 m | 84 % / 73 % | 91 % / 82 % |
| B. walk toward, 2.6 to 0.9 m (about 1 m/s) | 58 % / 20 % | 69 % / 31 % |
| C. walk away, 0.9 to 2.6 m | 86 % / 70 % | 89 % / 76 % |
| D. sudden stop at 1.1 m | 67 % / 34 %, overshoot 8.7 cm | 77 % / 55 %, overshoot 8.9 cm |
| G. face blocked for 0.6 s | 68 % / 45 % | 77 % / 69 % |

Findings:
- **Faster settling is what helps.** More prediction alone (100 to 200 ms) changed little and raised stop overshoot
  (8.7 to 11.8 cm). So the 150 ms default works together with faster settling and the motion fade.
- **Cost: more small lens corrections on a still subject** (hunt path 0.037 to 0.059 focus units over 8 s). Whether
  that shows on the BMPCC has to be checked; the Response slider trades it back.
- **The ceiling is delay, not noise.** With perfect distance readings, a ~1 m/s walk toward the camera at lens f/2.0
  is still in focus only 53 % (standard) / 69 % (shallow) of the time while moving.
- **The Panasonic at f/4 does not need Shallow Focus Mode**: its depth of field is about 4.5x deeper (in diopters)
  than the Sigma's at f/2.0, which matches the field tests.
- A 200 ms adapter delay costs a further 3-9 points on the Sigma.

## 4. Calibration coverage

The guided calibration's last screen now has **"Add a mark at"** (any distance, default 2.6 m) with the same
steadiness gate. It adds a mark without touching the others (one within 3 % of the same distance replaces that one).
Suggested for the Sigma presets: 0.9, 1.5, 2.3, 2.6 m. Nothing is added automatically. Panasonic marks are separate.

## 5. Diagnostics

Calibrate → Diagnostics (collapsed by default) shows:
- mode, tracking confidence, measured and predicted distance, subject speed;
- readings per second, frame to detection, detection to engine, engine to command;
- Bluetooth round trip, time between commands, and the last recovery time after losing the subject.

All are medians of real timestamps (`ARFrame.timestamp` and `ProcessInfo.systemUptime`, the same clock).

**Lens step test** (for what the app cannot see): it moves focus 6 times, 2 s apart, and flashes a box at each
command. Record the phone screen and the BMPCC together with a clap. The frames from flash to picture change are the
Bluetooth, adapter and motor delay. Run it once per lens: the Sigma goes through the adapter, the Panasonic does not.

## 6. Test plan on the camera

**Sigma 18-35 + Metabones (Shallow Focus Mode):**
- Primary at lens **f/2.0**, then **f/1.8** (stress), then f/2.8 and f/4 (comparison only).
- Run Standard, then Shallow, with the same moves.
- Note eye sharpness, time to sharp after stopping, and any pulsing on a still subject.
- Moves:
  - A: still at 1.5 m
  - B: walk toward from 1.5 m
  - C: walk away from close
  - D: walk toward and stop suddenly
  - E: still at 0.9 m
  - F: at 2.3-2.6 m
  - G: face briefly blocked

**Panasonic 7-14 f/4 (standard mode, regression check only):**
- A and B at f/4, to confirm nothing changed.

Record camera + phone with a clap. Run the lens step test once on each lens.

## 7. Known limitations

- Not compiled, not run on the camera. Simulation is a model with assumed noise and delays, and a 25 mm focal length;
  at 35 mm the Sigma's depth of field is about half as deep, so expect lower numbers there.
- Acceleration is not modelled explicitly; stops are handled by the motion fade.
- The adapter and lens motor delay can only be measured with the step test.
- The prompt mentions TypeScript; this app is Swift, so type safety is the Swift compiler's.

## 8. Field result and fixes (30 Nov 2026)

**Field test (laptop face, Sigma at 25 mm, Shallow on):** tracking was smooth and steady. Eyes were sharp at
about 1.9-2 m and mostly sharp while moving, but **soft at 1.1 m and 0.9 m even when still**: the laptop
keyboard (nearer) was sharper than the screen, so focus sat in front of the face. The app sent focus 0.635 at
0.9 m, while the marks from earlier the same night said 0.726 at 0.91 m. The whole curve was about 0.08 lower:
the app was working from different marks than the earlier session. This is a calibration offset, not lag.

**Fixes in this build:**
- **Preset jump bug.** With two presets at the same focal length (e.g. "25 mm" and "25 mm copy"), "Switch
  preset by camera's zoom reading" jumped to the first one on every zoom report. It now stays on the preset
  you picked when it matches equally well (`ProfileLibrary.nearest(toMM:preferring:)`, unit-tested).
- **Re-sync** (Calibrate → Re-sync focus). An EF lens on the Metabones has no absolute focus position, so the
  same focus number can land somewhere else after a power cycle. Stand at one distance between your marks, make
  yourself sharp with the Lens focus slider, hold still, tap Re-sync. The app shows the change, then slides
  every mark of that preset (all modes) by the same amount. Distances are unchanged, other presets are not
  touched, changes over 0.25 are refused, and Undo puts the marks back.

## 9. The Sigma reports its own focus distance (30 Nov 2026)

Camera screen with the Sigma 18-35 on the Metabones 0.71x: Lens ".7x Sigma DC 18-35/1.7 HSM", 25 mm,
Focus distance 10.39 m, then "Inf" at infinity, then "56mm" at the closest end. After a power cycle it came
back with the last value, so it reads the lens's own position, not a counter that resets.
The closest-end value (56 mm) is not the real closest focus (about 28 cm), so the numbers are a position
reading, not trustworthy as absolute distances.

This build records what the lens reported with every new mark (`FocusPoint.lensReported`, optional, older
marks decode unchanged) and shows "Lens reports" live next to the focus controls. Nothing uses it for
focusing yet. Next: check that it changes when the app moves focus, and how finely; if it does, Re-sync can
become automatic (drive to a mark, compare the lens's report with the one saved at that mark, correct).

## 10. Auto-sync from the lens report (30 Nov 2026)

New Face marks (Sigma, 25 mm): 0.85 m focus 0.537 (lens said 15 cm), 1.47 m 0.639 (35 cm), 2.50 m 0.682 (59 cm).
In a slider sweep earlier in the same session the lens reported 15 cm at 0.821, 21 cm at 0.872, 35 cm at 0.915:
the same lens positions, 0.28 higher on the focus scale. So the scale slid by about 0.28 **within one session**
(the lens was pinned at its near end from 0 to about 0.45 during the sweep, so commands past the end stops are
the likely cause). The lens report itself stayed consistent: 3 independent estimates agreed within 0.01.

`LensSync` (pure, unit-tested with these numbers): estimate = focus sent - focus the marks associate with the
lens's report (interpolated in 1/report between marks). Taken only 0.8 s after the last command, at most every
0.5 s; the median of the last 7 is used once 3 agree within 0.03; slides over 0.35 are ignored. The offset is
added to every autofocus command. It resets when marks change, on Re-sync, and on preset change.
On by default (Calibrate → Re-sync focus → Auto-sync from the lens); does nothing without marks that carry a
lens report, so the Panasonic presets are unaffected.

**Field result, same day:** after a manual Re-sync made the Sigma sharp and steady at 1.5 m, switching
Auto-sync on pulled it out of focus within seconds (earlier it also hunted). So the lens's report does not
track sharp focus reliably enough on this lens/adapter (likely a stale or direction-dependent report).
Auto-sync is now **off by default and marked experimental** (new settings key, so the earlier "on" is not
carried over). Manual Re-sync is the supported method.

## 11. Directive v2, step 2: safety (30 Nov 2026)

- **1.1 End-stop guard.** Autofocus commands are clamped to the preset's marks' focus range plus 0.10
  (`FocusController.safeFocusRange`), down to 0 only when the closest-focus anchor is on. The map's own
  extrapolation (25 % past the end marks, then hold) fits inside this for the Sigma marks (unit-tested). The
  anchor's help text now says to leave it off for adapted lenses.
- **1.3 + 4.2 Focus check on connect.** On the first connection of a run, or when the camera comes back after
  5 s or more away (probably switched off), AF pauses and a "Quick focus check" sheet appears: slider, fine
  steps, lens report, Re-sync, "Done: turn autofocus on", Skip, "Don't ask for this lens" (per preset,
  `FocusProfile.checkOnConnect`, optional). A shorter radio drop-out changes nothing (no snap, no jump).
- **Already in place (checked, not changed):** one write in flight with a 0.5 s timeout, newer values replace
  waiting ones, the queue is cleared on disconnect (4.1); any manual slider move switches AF off (4.3).
  Not yet: detecting a hand turn of the focus ring.

## 12. Lens-specific calibration distances (30 Nov 2026)

`LensRecommendations` holds, per known lens and mode, WHERE to calibrate (distances only, never focus values,
never changing marks). The lens is identified from the name the camera reported the first time a preset was
used with it (`FocusProfile.lensType`, optional, recorded once) or from the preset name.

- Sigma 18-35 on the 0.71x booster: Face 0.9 / 1.5 / 2.5 m plus 0.7 and 1.2 m (field: soft at 0.8-1.1 m at the
  edge of the marks); Body 1.5 / 2.5 / 4.0 plus 3.2 m; Object 0.30 / 0.38 / 0.48 m.
- Panasonic 7-14 and unknown lenses: the existing field-tested defaults, unchanged.

The guided calibration starts from the lens's distances (unless that preset's plan was edited; edits are now
kept per preset). Recommended distances with no mark are listed in Calibrate and on the wizard's last screen,
each with an "Add a mark at" button, so a new recommendation costs one mark, not a recalibration.

## 13. First unit-test run (30 Nov 2026, GitHub Actions, iOS Simulator)

93 tests in 24 suites; 91 passed, 2 failed. All tests added since 29 Nov passed.
- `StabilityMonitorTests.testJumpyReadingsAreRejected` - **real bug**: readings flipping between two values
  were called steady, because the median absolute deviation is 0 when half the readings sit on the median.
  Scatter is now the interquartile range / 1.349 (equal to the old estimate for normal noise). Checked with a
  Python mirror: steady 0.4 % -> ok, walking -> drifting, flip-flop 42 % -> unstable.
- `OffsetShiftTests` - **test was wrong**: shifting marks in metres keeps focus exact at the marks, but the
  curve between them is interpolated in 1/distance, so it moves slightly (0.012 halfway across a 1-3 m gap for
  an 18 cm shift). The test now checks exact at marks and within 0.02 between them.

**Update:** for a known lens the guided calibration now walks through the extra recommended distances as
regular steps (Sigma Face: 0.7, 0.9, 1.2, 1.5, 2.5 m, "Mark 1 of 5"...), not as optional add-ons. Plain
3-mark lenses (Panasonic) are unchanged.

**Crash fix (30 Nov 2026, field):** with 5 Sigma steps, confirming mark 3 crashed the app twice. The mark screen
showed a distance editor for its step number, and steps 4-5 have no editor (only 3 editable distances), so it
read past the end of the plan. Now an editor is shown only when the step's distance is one of the three
editable ones, and every step index is range-checked. Marks confirmed before the crash were already saved.

## 14. Field test 30 Nov evening (child on the bed, adult in the kitchen) and fixes

FIELD, camera footage + phone status bar:
- Sharp: child facing the camera at about 2-2.6 m, sitting on the bed frame, turning; adult at about 1.5 m and
  about 1 m (the new 0.7 and 1.2 m marks helped: this range was soft earlier the same day).
- Soft 1: kitchen, about 14 s. The adult looked down and to the side; the phone showed "Face turned: holding focus"
  and held focus 0.812 (1 m, the CHILD's last distance) while she was about 1.5 m away. Cause: the body was only
  allowed to stand in within 10 s of the last straight-on face, and that face was the child's, 12 s earlier.
- Soft 2: child at about 68-72 s, phone said 1.4-1.7 m while the framing shows him much nearer: a child's face
  is smaller than the adult width assumed, so it reads too far and focus lands behind.
- Expected limits: face nearer than 0.7 m, very fast spins (motion blur).
- Phone battery was at 5 % (iOS slows down at low battery).

Fixes (DepthTracker):
- A turned face that is in view now lets the body take over at any time (`headVisible`), starting the hand-off
  afresh; the "within 1.6x of the last face" limit applies only when that face is recent (< 10 s).
- No body either: after 2 s turned, the turned face itself is used, scaled by sqrt(cos(yaw)) (at most 20 %
  nearer), at confidence 0.33 (just above the 0.30 cut-off, so heavy smoothing and little prediction).
  Heuristic, needs a field check.
- "Who you're filming: Adult / Child" (Calibrate, and the guided calibration's first screen). Child scales the
  face width by 0.85 and shoulders by 0.75 (typical proportions, about 6-10 years; starting points). Marks are
  unchanged; calibrate with Adult when using the laptop face.

## 15. Flight recorder (1 Dec 2026)

`FlightRecorder` writes a CSV per session to Documents/FlightLogs (last 20 kept, auto-stop after 60 min, buffered
writes every 2 s on a background queue). Header lines (`# ...`) record the full setup: preset, lens, mode,
person, offset, smoothing, speed, dead zone, Shallow settings, closest focus, safe focus range, and every mark of
the current mode. One row per reading: frame time, detection and hand-off delay, raw distance (with offset),
confidence, via body, lost, engine state, smoothed/target distance, speed, tau, the curve's focus, commanded
focus, whether a command was sent, AF on, lens-reported focus and distance, Bluetooth round trip, tracker status.
Event rows: AF on/off, re-sync, preset change, marks saved, camera connect/disconnect, each step-test command.
Mark rows: the user's "Mark" button (clap, start of each move).

UI: "Log" on the main screen (then "Stop log" and "Mark"), the same in the hidden-panel HUD while recording,
and Calibrate → Flight log (start/stop, share via the iOS share sheet, swipe to delete).

`tools/flightlog/analyze.py`: timing medians, readings/s, confidence/body/lost shares, events, and stretches where
focus was held while the distance changed (the kitchen pattern). Self-tested on a synthetic log.

## 16. Flight-log replay and benchmark reel (1 Dec 2026)

`tools/replay/` (see its README). Real sessions recorded with the flight recorder are replayed through
`pipeline.py`, a line-for-line port of the current engine, driver, calibration curve and controller wiring.
- **Mirror check:** replayed with the logged settings, the port must reproduce the commands the app recorded
  (the log now stores 4-5 decimals so it can). A mismatch flags the comparison as unreliable.
- **Reference distance:** two-sided robust smoother over the raw readings (Hampel outlier rejection, local
  linear fit, 0.15 s Gaussian), unknown in gaps.
- **Lens model:** logged detection + hand-off delay, half the logged Bluetooth round trip, ASSUMED adapter delay
  (30 ms) and lens lag (100 ms) until the step test measures them.
- **Scores:** time in the depth of field (overall / moving / still), median error in DOF units, stuck focus
  (> 2 DOF for >= 1 s), hunting while still, lag, commands per second. `--try` compares settings; `--plot`.
- **Bench:** `bench/manifest.json` + `baseline.json`; flags regressions beyond tolerance and exits 1; holdout
  scenes reported separately.
- **Self-test (synthetic logs with known truth), all passing:** port = reference model (0 difference); mirror
  check p95 0.00001; reference distance within 10-17 % of the half DOF; reference-based scores within 0.3-1.6
  points of truth-based scores; slower settings lag more (280 vs 490 ms); stuck focus detected (3.9 s) in a
  recorded session and not in its replay; the bench passes an unchanged engine and flags a crippled one.
- **Swift side:** `ReplayMirrorTests` (generated) feeds a 16 s session covering every branch of the wiring
  through the real Swift code and must match the port to 1e-6; it runs with the other unit tests in CI.
- **Limits:** tracking only; distance bias and calibration errors are invisible to it; footage stays the judge.

## 17. Focus-check prompt and partly turned faces (1 Dec 2026)

**Focus-check prompt (field: stopped appearing).** The check only looked at the preset that was active
at the instant the camera connected. The camera reports its focal length a moment later, and the matching
preset (e.g. the Sigma) was selected after the check had already been skipped. Now a preset that becomes
active within 20 s of a camera (re)start is checked too (once per connection). "Don't ask for this lens"
is reversible: Calibrate → Re-sync focus → "Ask for a focus check when the camera connects". The main
screen has a **Sync** button that opens the quick focus check at any time.

**Face mode handing to the body too often (field).** Since the 30 Nov change, any head turned more than
about 25° (yaw 0.45) went straight to the body. Now a partly turned face (up to about 50°, yaw 0.9) is
still followed as a face, relatively: it continues from the last straight-on distance and only the change
in face width moves it (corrected for any change in the turn), so the start of a turn never jumps. This
works whether Vision reports yaw finely or in coarse steps. The body takes over only for a head turned
further than that, or when no face is found. Unit-tested; not yet field-tested.

**Approach softness analysis (field clip t1, simulation).** Approaches went soft, moves away stayed sharp,
holds were sharp. Approach speeds were NOT higher than retreat speeds, so lag alone does not explain it.
Replaying the real trajectory (from the camera's face size) through the pipeline: a focus offset of about
0.03 D behind the subject reproduces the pattern (approach 34 % / retreat 92 % / hold 100 % in DOF).
Simulation also favours Shallow Focus prediction 200 ms, settle 0.25, fade off. Both are to be confirmed
with flight logs (Run A: Re-sync only; Run B: settings) before any default changes.

## 18. Cross-lens audit: what every lens shares (1 Dec 2026)

Rule: anything that describes the PERSON, the PHONE or the TRACKING is shared by every lens; only what
describes the LENS (focus value at each distance) is kept per preset.

| Learned / built | Where it lives | Every lens? |
|---|---|---|
| Sideways turn (torso length, head height vs shoulders), "people don't teleport", face-to-body hand-off, partly turned face, Child scale | DepthTracker (code) | yes, always was |
| Face and body widths (the person's size) | global setting | yes. **Fixed:** changing one now re-expresses that mode's marks on every preset, so other lenses keep focusing exactly as before |
| Body-to-face ratio of the person (from Body calibration) | was only inside the preset's Body marks | **Fixed:** learned from any preset with Face + Body marks (BodyFromFace) |
| Shallow Focus tuning (settle 0.30, 150 ms, fade) | per preset; the defaults are the Sigma's tuning | yes, as defaults |
| Calibration distances proven on the Sigma | were keyed to the Sigma's name | **Fixed:** any lens with Shallow Focus on gets them |
| Focus marks, Re-sync, closest-focus anchor, focus check on connect | per preset | per lens by nature |

**Body ratio (BodyFromFace).** A Body mark is (body reading, focus). On the same preset the Face curve
gives the face reading for that focus. face reading / body reading for the same person at the same spot
depends on the person and phone, not the lens. The median over every preset's Body marks inside its Face
curve (outliers beyond 12 % left out; at least 2 marks and 60 % agreeing) is used:
- Face mode: when the body stands in for the face and nothing was learned live, the ratio converts the
  body reading (no more "following body (approximate)" once Body was calibrated on any lens).
- Body mode on a lens with Face marks but under 2 Body marks: a Body curve from that lens's Face marks,
  shown in Calibrate, never saved. Real Body marks always win. Re-sync moves it with the Face marks.
The flight log header records the ratio and whether the curve was derived; the marks line holds the
curve actually used, so replays stay exact.

Unit-tested (BodyFromFaceTests); not yet field-tested.

## 19. Field test 1 Dec (evening): two children, Sigma, Face mode, checked against both clips

Screen recording and camera clip were lined up by their audio (match 0.84, offset 0.03 s) and compared
second by second: what the phone followed and read, against whether the camera image was sharp.

- Sharp about 50 of the ~65 seconds where sharp focus was possible (the rest is motion blur or no subject).
- Partly turned faces (new "Following face (turned)"): 0-19 s the boy was mostly in three-quarter view and
  the camera is sharp throughout. First field confirmation of section 17.
- **Face on a laptop screen took the box** (73-79 s): the boy blurred while moving, the laptop face was the
  only face, and "nearest to the last face" then always pointed at the laptop. The camera stayed sharp only
  because the boy happened to be at the laptop face's distance. **Fixed:** `DepthTracker.pickFace`. After
  losing the face, only a face within 0.18 of its box may take over during 0.7 s (body hand-off or hold
  meanwhile); after that only a face within 0.40 of the centre, not one at the frame edge; and a face 0.12
  nearer the centre and at least 80 % as big, held for 1 s, takes over. A switch to someone else clears
  what was remembered about the previous person. Tap-to-follow is unchanged. Unit-tested.
- **Hand over the mouth / head turning reads too far** (32-33 s: about 1.0 m read as 1.3-1.5 m; 50-51 s:
  about 1.5 m read as 2.2 m; 72 s): the face box shrinks, focus lands behind, the camera is soft. Not
  fixed yet: the planned fix cross-checks the face against the shoulders (the body does not shrink when a
  hand covers the face). Needs a flight log to tune.
- **Walking away, back to the camera** (57-59 s): no face and the body did not take over, so focus held at
  the old distance while the girl walked away. To investigate with a log.
- Switching to the girl when the camera panned (39 s): soft for about a second, sharp from 40 s.
- **Automatic flight log** added: a log starts when AF goes on and ends a minute after AF goes off (setting,
  on by default); a hand-started log is never touched; a new preset/mode/curve starts a new file so replays
  stay exact. Keeps 40 logs.

## 20. Second engineering review (1 Dec): shoulder check and raw measurements in the log

Independent distances were measured from the camera clip (the child's ear height, head width at 50.5 s),
scaled by two sharp reference moments (1.1 m: 155 px, 1.2 m: 139 px; agree within 2 %). Clips lined up by
audio (offset 0.03 s). Results: the 0.65 m reading at 28 s was right (about 0.68 m). The phone read 22-47 %
too far at 33.5-34.5 s and 50.5 s, every time in "Following face (turned)".

**Shoulder check** (`DepthTracker.shoulderVeto`, `shoulderReading`, inside `partlyTurned`): during a partial
turn the shoulders give a second, relative opinion. At the first shoulder reading of the turn the pair
(shoulders, face estimate) is stored; afterwards, if the face reads more than 12 % further than the face
estimate scaled by the shoulders' change, the shoulders' value is used. Relative, so a ratio or posture
offset present at the start cancels; one-sided, because a covered or turning face only ever reads too far;
the face reference is not moved, so when the hand comes away the face is right again by itself. Costs one
body-pose detection on at most every other frame, only while a head is partly turned (not measured).

**Flight log**: new columns before `status`: `face_px`, `yaw`, `faces`, `body_m`, `check`. They separate a real
move (face and shoulders change together) from a misread (only the face changes), and show whether a body
was found when the girl walked away (57-60 s). `tools/replay` reads them when present.

Unit-tested (`ShoulderCheckTests`); not yet field-tested. Untouched: engine smoothing and prediction,
driver, Bluetooth, calibration and plans.

## 21. Test 03 (1 Dec, evening): first log with raw measurements; calibration integrity

Log `flight-20261201-191736.csv` (87.5 s, 1749 readings) + screen recording + camera clip, lined up exactly:
log time = screen time + 3.00 s (on-screen focus matches the logged command, median 0.0003); camera = screen +
0.07 s (audio). Subject: the boy, 1.06-4.1 m, Sigma at 25 mm, Shallow Focus on; max speed set to 2.85/s by the
user; battery 15 %.

- **A mark that cannot be right.** Face marks: 0.746 m -> 1.0000 (tape 0.70), 0.893 -> 0.7343, 1.219 -> 0.8240,
  1.492 -> 0.8655, 2.311 -> 0.9123. With 0 = near and 1 = far, 0.70 m at 1.000 is impossible; the lens's own
  distance report for that mark (0.088) is nearer than the 0.90 m mark's (0.124), so the lens was near and the
  app saved the wrong value. The wizard saves the app's slider value; the camera sent no focus position in this
  session (`lens_focus` empty), so focusing by the lens ring or the camera is invisible to the app. Effect: under
  0.9 m the curve sent focus towards infinity (0.80 m -> 0.865 instead of about 0.70). The existing warning
  (`problems()`) was only text in Calibrate. **Fixed:** `FocusMap.contradict`, `inconsistentIDs`, `consistent`,
  `contradictions`: a mark that contradicts more than half of the others is left out of the live curve
  (`focusCurve`, derived Body curve, body ratio, solo Body calibration) and shown as "ignored" in Calibrate
  and on the main screen; stored marks are untouched. `markSharp` refuses a new mark that contradicts an
  existing one and says why. The wizard says to focus only with the app's controls.
- **1.1-1.2 m landed behind the subject** (log 37-42 s: face soft, wall vent and pillow behind him sharper;
  the boy's face size in the camera confirms about 1.05 m against 1.12 m read). Not explained by the bad mark
  (under 0.3 of the half depth of field there). Either the 0.90/1.20 m marks were also saved off, or the lens
  lands differently depending on the direction it last moved (the sharpest frame in that stretch, 39.4 s,
  followed a move towards far; the laptop test showed approaches soft and retreats sharp). Needs a direction
  test; nothing changed for it.
- **Shoulder check** fired on 12 readings (49.8 s turning while approaching; 57.9 s a one-frame face glitch;
  86.4-86.9 s turning at 3 m), all plausible. Shoulder readings of a still child scattered about 15 % while the
  face held within 4 %, and frames that also read the body took 88 ms instead of 66 ms. **Changed:** median of
  the last three shoulder readings (`bodyHistory`, `shoulderReading`), a new reading at most every 0.14 s, band
  12 % -> 15 % (Test 02 misreads were 22-47 %).

## 22. Independent review of Test 03 (1 Dec, night): what it got right, what changed

Inputs: flight-20261201-191736.csv, RPReplay_Final1796177946.mov, A002_08010954_F709.mp4. Alignment redone
with the new `tools/align/align.py`: log = screen + 3.06 s (40 of 41 focus changes match), camera = screen +
0.07 s (sound, correlation 0.68), so camera = log - 2.99 s (the hand alignment in section 21 was -2.93 s).
Camera frames from 64-68 s were not viewed (the child is not fully dressed there).

- **Searching 30 % of the time (review finding 1).** Correct count (518 of 1749 rows), but 464 of those rows
  were before the boy arrived (log 0-12 s) or after the clips ended (73.5-87.6 s, AF still on), 51 were the
  boy dropping out of the bottom of the frame as he came close after a fast approach (focus held, as designed), and 30
  were the operator's face at the edge, correctly refused by the centre rule (section 19). While the boy was in
  the clips (log 19-72 s): a distance on 99.1 % of rows, Searching 0 %, via body 2.9 %. No change.
- **Log longer than the videos (finding 2).** The log starts when AF goes on and stops after AF goes off; it is
  not a sync problem. The hand method (OCR of the on-screen focus readout + sound) is now a script.
- **Lens feedback (finding 3).** Section 21 said the camera sent no lens position. Wrong: `lens_focus` is
  empty, but `lens_dist_m` (metadata 12.12) is live lens feedback in 8 coarse steps (0.137 ... 10.389, unit
  unknown), 44 changes, each about 0.17 s after the app issued a command crossing that step (`analyze.py`).
  The step edges sit at the same focus values whichever way the lens arrives (within ±0.004), so the
  "direction/backlash" idea in section 21 is ruled out. **Changed:** the log now keeps three things apart:
  `commanded` (driver output) and `sent` (queued for Bluetooth on this row; a newer value can replace it),
  `tx_focus` / `tx_t_s` / `tx_ack_ms` (the packet actually written, when, its acknowledgement), and the camera's
  reports `lens_focus`, `lens_dist_m`, `lens_dist_raw` (the text exactly as sent) with `lens_focus_t_s` /
  `lens_dist_t_s` (when each last changed). Times are on the log clock. Earlier columns keep their positions.
- **Calibration (finding 4).** The first (0.70 m) mark is the bad one; the consistency filter (section 21) leaves
  it out without deleting it. Direction 0 = near, 1 = far is confirmed by the lens's own report rising with
  focus. With these marks the curve holds beyond 2.89 m (far mark 2.311 m + 25 %); the still subject at
  2.7-2.9 m sat at that limit. Add a mark near 4 m. New tests pin all of this (below).
- **Camera footage (finding 5).** Head crops every 1-2 s, cam 17-63 s: sharp at every sampled moment with phone
  readings 1.45-2.9 m (sitting far, approaching, retreating, turned at 1.7-2.9 m); soft at every sampled
  moment with readings 1.14-1.4 m (log 37.4-42.9 and 49.4-51.4), focus behind the face (pillow piping and wall
  vent behind him sharper), the boy nearly still, prediction idle, command steady; where the reading matched the 1.2 m mark
  (log 39.4-41.9 s) the lens report sat in the same step as when that mark was saved (0.178). The lens did what it was told; the instruction was wrong for that band. The
  band is centred on the 1.2 m mark, which is what a 1.2 m mark saved about one half depth of field too far
  would do; the boy's eye spacing in the camera also suggests the phone read him a few percent far there
  (uncertain ±4 %). Motion blur only at log 19.9 (arms waving). No hunting while still: far sitting 6.9 s,
  0 commands; near still 1.5-2.4 s windows, 2-3 small commands, at most one reversal. **No software change:**
  redo the 0.9 and 1.2 m marks on the person being filmed, with the app's slider, and add one at about 1.05 m.

Tests added (`ReviewRegressionTests.swift`, Test 03 marks and settings, real Swift map/engine/driver; numbers
from the Python port, which the mirror test keeps equal to the app): the curve never runs backwards from 0.3 to
8 m and passes through every trusted mark; ends extrapolate 25 % then hold; leaving the bad mark out changes
nothing from 1.2 m outwards; marks save and load exactly, the ignored one included; a still subject with 2 %
reading noise gives at most a few commands in 10 s (sim: 2 at 1.2 m, 0 at 2.8 m); a lost subject is held with
no commands (sim: coasts 0.019 towards near for 1.55 s, then holds; back in focus 0.45 s after being found);
walking 2.0 -> 1.3 m never steps the wrong way, overshoots at the stop by at most about one half depth of field
and settles within 2 s (sim: 0.8-1.0 half-DOF, 1.25-1.45 s); every mode keeps its own good marks.

Watch items (simulation only, not seen in footage yet): with 4 % reading noise at 1.2 m the command dithers
inside ±0.3 half-DOF (about 2 reversals a second); and an abrupt stop leaves focus slightly in front for about a
second. If footage ever shows either, scale the dead zone to the depth of field at the near end, or reduce the
Shallow prediction for this lens.

## 23. Tests 04-05 (2 Dec, morning): girl, kitchen; head tilt added

- Lens and Bluetooth fine: in the 08:39 log every one of 79 lens-report changes came within 0.2 s of a command,
  none on its own. The lens's step edges were identical at 07:39 and 08:39 (262/354 at about 0.866) but differ
  from 1 Dec evening (0.884): marks from one day do not carry to the next. The 07:39 log does not overlap its
  recordings (the 07:46 session's log was never sent).
- 08:39 footage: sharp at 0.87 m looking at the camera (on the 0.9 m mark); soft from 1.15 to 1.6 m, mostly
  while she looked down at her hands; at 1.5 m the counter behind her was sharper (focus behind). The 1.2 m mark
  was 0.896 at 07:39, about 0.86 at 07:46 and 0.863 at 08:39 with the same lens behaviour: the marks, judged on
  a moving child's face, are the weak point. Recommend calibrating on a printed target held under the chin.
  The face width was changed mid-test (45-49 s); the replay matches the app before that (95 % within 0.002).
- **Changed:** looking down or up now counts as turning away, like a sideways turn (`DepthTracker.headTurn`,
  `headTurnCorrection`, `turnWord`; Vision face request revision 3 for pitch). Tilt counts beyond 0.15 rad;
  the same limits apply (measured as is under 0.45, followed relatively from the last straight-on distance with
  the shoulders as a check up to 0.9, body beyond). Status says "tilted" when tilt dominates. The tilt size
  correction (at most 10 %) is a heuristic: the log's new `pitch` column is there to measure it.
- `tools/align/align.py`: the readout search now probes 12 frames and accepts the word "focus" alone.

## 24. Calibrating on a laptop face (2 Dec): marks now sit at their tape distances

The marks were made on a face shown on a laptop screen. Its size is not a real face's, so the phone's readings at
the marks were off by up to 12 % (0.615 m read at the 0.70 m tape, 1.363 m at 1.50 m), and each child was
then focused against that scale, with a generic Child factor on top. **Changed:** `FocusMap.atTapeDistances`
places every mark at its tape distance (same focus) when all marks have one; `FocusController.markBasis` /
`focusCurve` use it (setting "Marks follow the tape measure", default on; stored marks untouched; the log header
says which). The phone's reading then has to be the true distance for the person filmed, so Calibrate gains
"Measure this face": the child stands at a taped distance, looks at the phone, and the width is set so the phone
reads exactly that (`measuredWidth`, ratio limited to 0.6-1.6). Tests: `TapeDistanceTests`.
- Follow-up: **Scan a face** (Calibrate > People you film): one tap, voice-guided like solo calibration
  ("Stand at 1.2 metres... look at the phone... hold still, three, two, one... got it"). The width is stored as
  the person's real width (Adult setting), saved to a named list; tap a name to film that person. Works for
  adults and children. Face width range widened to 10-19 cm.
- Follow-up: the scan is now a **selfie with the front depth camera** (iPhone 14 has it): ARFaceTrackingConfiguration
  on the same session, distance to the eyes (minus 1.2 cm to the surface) from the face anchor, box width from the
  same Vision face detector, width = distance x box / focal (`widthFromSelfie`), the inverse of the tracking rule.
  Three seconds of level readings, median, spread under 4 % (`selfieResult`), else it asks again. One window moves
  itself on: Scan -> Name -> Done, with "Turn on autofocus" and an optional distance check (rear camera at a taped
  distance) that offers the distance value if the two differ by more than 4 %. Phones without the front depth camera
  fall back to the taped-distance scan. Unverified on the phone: the close-range selfie may read a few % differently
  from filming distance; the optional check is there to measure that.

## 25. Recognising people, stage 1: watch only (2 Dec evening)

Asked for: stay on the right person when several faces are in view. Apple's Vision has no face-identity request, so
this uses Vision feature prints of the face crop (`DepthTracker.facePrint`, `closest`). That is a general image
description, not a face-ID model, so whether it tells family members apart at filming distance is unproven.
**Stage 1 never steers focus or face choice.** It shows "looks like <name>" on the status line and logs
`who`, `who_d` (distance, smaller = more alike) and `who_next` (the next person's distance) once a second.
Prints come from the selfie scan (up to 6) and are learned while filming the selected person (only when theirs is
the only face in view, every 3 s, up to 24). Stage 2, letting it pick whom to follow, waits for logs showing
`who` right and the gap to `who_next` clear.
