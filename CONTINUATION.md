# Continuation note

State at the end of this session. Read this before changing anything.

## The one thing that matters most

**None of the Swift written this session has been compiled.** There is no Swift compiler in the
environment this was written in. The first real compile is your GitHub Actions build. Expect to fix a
few compile errors (typos, a missing label, an API detail) before it passes. Bracket balance was
checked in every file and every Swift test input was re-run through a Python mirror, but that is not
a compile.

**Exact next action:** push this folder to the repo, let the GitHub build run, and paste the first
error list back. Fix those, then run the "Run unit tests" workflow and then do the physical tests below.

## Latest (1 Dec 2026, night): response to the independent review of Test 03

- Log: `commanded`/`sent` (what the app asked for), `tx_*` (what really went over Bluetooth) and `lens_*` (what
  the camera reported, incl. the raw lens-distance text) are now separate columns (`FlightRecorder.swift`,
  `BMDCamera.swift`, `FocusController.logFlight`). `tools/flightlog/analyze.py` prints the lens-report step
  table and its delay; `tools/align/align.py` lines up camera clip, screen recording and log.
- Tests: `BMPCCAutofocusTests/ReviewRegressionTests.swift` (mapping, storage, loss, settling, no hunting, modes).
- Findings and what is still open: `docs/SHALLOW_FOCUS.md` section 22. Not compiled here: the GitHub build and
  the "Run unit tests" workflow are the compile check.

## What changed

New files
- `BMPCCAutofocus/FocusEngine.swift`: `FocusEngine` (outlier gate, adaptive smoothing, velocity,
  conservative prediction, motion trend), `FocusDriver` (dead zone, rate limit, 0...1 clamp, NaN safe),
  `StabilityMonitor` (calibration steadiness gate), `EstimateFormat` (rounded "about" distances).
- `BMPCCAutofocus/CalibrationPlan.swift`: per-mode near/middle/far distances and their storage.
- `tools/simulation/`: the Python reference model, scenario simulator and mirror tests.
- `docs/SIMULATION_OUTPUT.txt`: output of those scripts.

Changed files
- `FocusMap.swift`: monotone cubic (PCHIP) curve, limited extrapolation (25 %) then hold,
  `outsideFraction`, `slope`, display-only `confirmedDistance`; `FocusPoint` gained optional
  `confirmed` and `quality` (old saved marks decode unchanged); `ProfileStore` takes a one-time
  verbatim backup (`profiles.v1.backup-before-engine`) and parks unreadable data
  (`profiles.v1.undecodable`) instead of overwriting it.
- `FocusController.swift`: one pipeline (engine -> map -> driver). The previous filter is kept as
  "classic" behind `settings.useNewEngine`. New keys: `settings.predictiveFocus` (true),
  `settings.useNewEngine` (true), `settings.useCameraMotion` (false). `markSharp` is steadiness-gated
  in the wizard and records the steady value plus the tape distance.
- `DepthTracker.swift`: `FocusReading` (distance + confidence + ego speed), per-detector confidence,
  face -> body continuity, object-box drift guard, ARKit forward-speed estimate.
- `CalibrationWizard.swift`: per-mode editable distances, requested distance and step shown, Confirm
  gated by steadiness with a reason when refused, retry/redo of a single mark, estimate wording.
- `ContentView.swift`: swipe up on the top or bottom panel hides both; a "Controls" pill and a small
  status capsule remain; estimate text with reliability and motion trend; engine settings section.
- `BMPCCAutofocusTests.swift`: about 40 new tests. `README.md`: updated.

Not touched: `BMDCamera.swift`, `BMDProtocol.swift`, every existing UserDefaults key
(`settings.smoothing`, `settings.maxSpeed`, `settings.offsetCm`, `settings.deadZone`, `profiles.v1`,
`settings.width.*`, `settings.subject`, ...). Your saved 0.15 s / 0.20 per s / 20 cm are read, never
replaced. The 20 cm offset is applied exactly as before.

## What was tested, and what each kind of test can and cannot say

1. **Simulation (Python, `tools/simulation`).** 15 scenarios (stationary near/mid/far, slow, walking
   in and out, fast approach, accel/decel, sudden stop, reversal, noisy, occlusion, dropped frames,
   irregular timestamps) x 9 mismatch cases. Against a replica of the controller you were running,
   at your settings: RMS error 0.77x, max error 0.88x, latency 0.69x, recovery 0.48x, in-tolerance
   80 % vs 62 %, wobble excess 0.16x. **This is a model of my assumptions** (noise level, outlier
   rate, 0.12 s camera delay, 0.10 s lens lag), not your camera.
2. **Python mirror of the Swift unit tests** (`mirror_tests.py`, 27 checks, all pass). It proves the
   logic the Swift tests assert is true. It does not prove the Swift compiles or behaves the same.
3. **Swift unit tests**: written, **never run**.
4. **Physical testing**: none yet.

## Findings you should know

- **The adapt 0/1/2/3 identical results were a bug in my script**, not a result: a string replace
  matched nothing, so the adaptive term was never inserted. Fixed; the new tests assert that the
  smoothing time constant really changes (still ~0.50 s, moving ~0.25 s, never below your 0.15 s).
- **The 0.20 per s max focus speed caps accuracy more than the filter does.** With perfect distance
  and the same cap, fast or close motion still has RMS error about 0.033. If fast moves look late,
  try 0.4 before blaming tracking. The saved value was not changed.
- Weak spots in simulation: at 3x the assumed noise the RMS error is about 1.0x of the old
  controller (no gain), the reversal scenario is not improved (RMS 1.03x, max 1.05x), and peak-to-peak
  wobble was 1.5-1.8x worse in a few settings because settling is counted in it.
- With your dead zone of 0.004 the engine already wins; 0.008 reduces wobble further
  (wobble excess 0.35x -> 0.14x) at a small cost. Optional, not applied.
- The calibration steadiness gate was redesigned after a mirror test showed the first version
  refused a still subject 86 % of the time. Now (assumed noise): still accepted ~99 %, 0.3 m/s walking
  accepted ~1 %. If it refuses a genuinely still subject on the rig, loosen
  `StabilityMonitor.maxStandardError` first.

## Not done, or done only partly (be honest about these)

- **Eye tracking**: not implemented (optional refinement, deferred).
- **Optical flow / structure from motion**: investigated, not built. Vision optical flow gives 2D
  image motion, not depth, and costs a lot of CPU. The size cue plus ARKit forward speed is what is
  implemented. **ARKit forward speed is experimental, default off, simulated only on a made-up rig
  walk, untested on a real rig.**
- **Cross-signal fusion** is limited to: size distance (confidence-weighted) + face->body ratio
  bridge + optional ARKit ego-motion. There is no second independent depth signal on an iPhone 14.
- **Hardware correction (29 Nov)**: Profile 1 = Panasonic 7-14 f/4, native MFT, no booster, standard mode.
  Profile 2 = Sigma 18-35 f/1.8 Art (EF) + Metabones 0.71x, Shallow Focus primary f/2.0, stress f/1.8 (f/1.4 is
  impossible on this lens). The sim's former "f/1.4 stress" case was replaced by f/1.8, a lens-f/2.8 case added (what a
  boosted "f/2.0" display would mean), and a Panasonic f/4 check (99.6 % in DOF, Shallow not needed). The app's Shallow
  Focus help text now names the Sigma and says to leave it off for the Panasonic. OPEN: whether "f/2.0" is the lens
  ring or the camera's boosted display; the "f/1.4" field clip was probably lens f/2.0.
- **Shallow Focus Mode (master prompt, f/2.0 primary)**: see docs/SHALLOW_FOCUS.md. Per-preset
  `FocusProfile.shallow` (settle 0.30 s, prediction 150 ms, prediction fades as the subject slows, clamped to closest
  focus); `FocusController.engineParams` keeps standard mode identical. Diagnostics section (real timestamps) and a
  lens step test. Guided calibration "Add a mark at" any distance. Simulation: faster settling is what helps; more
  prediction alone does not. Field motivation: Sigma 25 mm f/1.4 clip sharp when still, soft while walking. Not compiled.
- **Object mode field test (product, 30-48 cm, Panasonic 7-14mm @ 14)**: user reports it "looks really good"
  (judged by eye on the camera, no clip). All three offered modes (Face, Body, Object) are now field-tested on the
  Panasonic. Remaining: Sigma 18-35 via Metabones (narrow depth of field), optional voice "quiet / guided" switch.
- **Offset correction made safe**: user's phone is on the hot shoe directly above the sensor (3 in up, 3 in right), so
  the true axial offset is about 0-3 cm, not the saved 20 cm. Changing `offsetCm` now shifts every saved mark (all
  presets, all modes) by the same delta (`ProfileLibrary.shiftAllMarks`), which keeps focus identical for the same
  phone reading; tape (`confirmed`) distances are untouched. The 20 cm value itself was NOT changed by code: the user
  decides. With a ~0 cm offset the "product only 10 cm from the phone" concern goes away.
- **Object mode = product work (user decision)**: Object defaults are now 0.30 / 0.38 / 0.48 m (camera 1-1.5 ft from
  bottles, cologne, packaging; far a hair past 1.5 ft), with the verified 25 cm closest-focus anchor below. Plans keep
  1 cm resolution; steppers move 2 cm under 1 m and show cm and ft. A previously EDITED Object plan is kept: tap "Use
  the recommended distances" to switch. OPEN QUESTION: with the 20 cm phone-to-sensor offset, a product at 1 ft from
  the sensor is ~10 cm from the phone, inside the iPhone 14 camera's close-focus limit; the user is checking the real
  offset. If it really is 20 cm, near-range product tracking may fail and the phone may need to sit further back.
- **Voice never cuts itself off (field bug: directions were interrupted mid-sentence)**: no `stopSpeaking` anywhere.
  Directions are spoken only when the voice has finished AND 2.5 s have passed since (`voiceIsFree`), with the
  instruction first ("Step back about half a metre. You're at 2.4 metres."); the 3-2-1 countdown waits for silence;
  "Got it / complete" announcements queue behind whatever is playing.
- **Field-verified**: focus 0.0 = the Panasonic 7-14mm's closest focus (palm at 25 cm from the sensor mark was sharp),
  so the closest-focus anchor's assumption holds for this lens. User judged close-up Body tracking acceptable down to
  where the phone can still see the body; closer than that, manual focus.
- **Solo calibration pacing (user: "too fast")**: directions now say where you are ("You're at about 2.4 metres.
  Step back about half a metre."), wait 3 s before the next direction, and on the spot a spoken "Three. Two. One."
  countdown; the mark saves only after the full 3 s hold with steady readings. Leaving the spot during the countdown
  says "You moved" and restarts it. Speech 15 % slower with a short pause after each sentence.
- **Animal mode left out (user decision)**: `Subject.offered` = face, body, object drives both pickers; a saved
  `settings.subject` of "animal" falls back to Face. The Animal code, its width setting and any saved Animal marks
  are kept untouched, so it can be brought back by adding it to `offered`.
- **Status after paired tests (Panasonic 7-14mm @ 14)**: usable for people at about 1-5 m (Body and Face); soft
  under 1 m while moving (likely the focus-speed limit); Object mode and the Sigma + Metabones not yet camera-tested.
- **Lens closest-focus anchor**: per preset `closestFocusM` / `useClosestAnchor` (optional fields; 25 cm built in for
  "7-14mm @" presets, the Panasonic's published minimum focus). The live loop focuses with `focusMapForFocusing` =
  marks + (closest, focus 0.0) when the anchor is clearly nearer than the nearest mark; `focusMap` (marks only) still
  gates AF and the lists. ASSUMPTION to verify: focus 0.0 on the BMPCC = the lens's closest focus (Calibrate has a
  "Test: move the lens to its closest focus" button). Also: a zoom-mismatch note when the camera's zoom reading and
  the active preset's focal length differ by more than 1 mm.
- **Third paired test (Body, solo-calibrated, AF on)**: camera footage sharp at 1.1 m, sideways ~2 m, back turned
  2.3-3 m and facing 3.5 m; slightly soft while walking toward the camera (35 s): motion blur or focus speed limit,
  to check against the Max focus speed setting. User reports close range tends to be soft: the first solo mark had
  aimed for 0.7 m and was taken at 0.85-0.9 m with the shoulders leaving the frame. Changes (untested): first spot
  at least 1 m, spots spaced evenly in focus terms (about 1.0/1.5/3.0/4.9 m for this user), each spot is announced
  aloud ("Mark 1. Stand about 1 metre…"), and starting solo setup when Body already has marks asks
  "Replace Body marks" or "Keep them and add" (replace clears only that preset's Body marks).
- **Second paired test**: close-up sideways (1.4 m) now SHARP in the camera footage (fix confirmed). Inside the Body
  marks everything was sharp; at 0.95 m (closer than the nearest Body mark, extrapolated) the camera image was soft.
  Calibration coverage, not tracking. Solo calibration now has a **4th point** at 1.5x the furthest Face mark (at
  most 6 m): its distance is the 3rd mark's face distance scaled by the body's size change, and its focus comes from
  the Face curve extended past its far end (`FocusMap.focusExtendingFar`, up to 2x, far side only). Saved with
  quality 0.5; the user is told to check it with peaking. The near side is NOT extended (focus changes fast up close).
- **First paired test, camera + phone (Body mode, adult)**: sideways at 2 m now HOLDS (2.0-2.1 m, focus 0.80-0.81;
  before the fix it read 3.5 m). Approach to 1.1 m tracked (focus 0.80 -> 0.51); the camera footage confirms focus
  followed (background sharpness fell as focus pulled in). Failure: sideways at about 1.1 m with the hips out of
  frame read 6-10.5 m and the lens went to the far end (0.897); confirmed in the camera footage at 41-43 s (door
  sharp). Fixed (untested): a neck-to-head cue (rotation-proof, visible close up, only used when it clearly
  disagrees, 20 %) and a "people don't teleport" check in Body mode (more than 2.5 m/s plus 15 % from the last
  accepted reading holds focus; believed after 4 s). Note: at 42 s he was outside the BMPCC frame but inside the
  phone's wider view, so the framing differs.
- **Turn-proof body size**: body distance now uses max(shoulder width, torso length / learned torso-per-shoulder).
  Turning sideways shrinks only the shoulders, so the distance holds; stepping back shrinks both. The proportion is
  learned from square-on frames (starts 1.25, limited to 0.9-1.8). Facing the camera the value equals shoulder
  width, so existing Body marks stay valid. Untested on device.
- **Solo calibration voice coaching**: three target spots inside the Face map's range; spoken "step forward/back
  about X", "right there, hold still", "got it, mark N of 3", "turn to face the camera", "complete". A mark is
  only saved at the spot (within about 8-10 %) once both readings are steady.
- **Solo Body calibration (learn Body from Face)**: in Body mode with no marks, "Solo setup: learn Body from your
  Face calibration" (bottom panel and wizard step 1). The tracker also measures the same person's face each frame
  (`pairedFaceDistance`); when body and face readings have both been steady, the focus for that spot is read from
  the Face map and saved as a Body mark (3 marks, at least 20 % apart, only inside the Face map's range). Spoken
  prompts via AVSpeechSynthesizer. Accuracy is limited to the Face calibration's; untested on device.
- **Lens presets UI**: one drop-down (`LensPresetMenu.swift`) in the top bar and in Calibrate shows the active
  preset and which modes each preset is calibrated for, with New, Duplicate, Rename/focal length, Add Panasonic
  presets, and Delete (with confirmation). All preset and mark changes save automatically through
  `FocusController.persist()`, and Calibrate shows when it last saved. Storage format unchanged.
- **Lens metadata diagnostic (added on request "make programming lenses easy")**: the Blackmagic protocol has
  metadata group 12 with Lens Type (12.9) and Lens Distance (12.12) as text. The app now reads them if the camera
  broadcasts them and shows them in the Camera sheet ("What the camera reports about the lens"); they never drive
  focus. It is NOT known whether the BMPCC 4K sends Lens Distance over Bluetooth for the Panasonic 7-14 or the
  Sigma 18-35 via Metabones. If it does, and it changes with focus, the next step is automatic lens programming:
  sweep focus 0..1, record the reported distance at each step, and build the focus map with no tape measure.
  No public data maps the camera's 0..1 focus value to distance for a given lens, so presets cannot be sourced.
- **Clip 12:41 (adult walking in and out, approach, retreat, back turned)**: face tracking 2.9 m -> 1.4 m with
  focus 0.82 -> 0.69 followed well; body hand-off while walking away with the back turned tracked 1.4 -> 1.9 m.
  Weak spot: turning SIDEWAYS on the body read about 25 % too far (2.9 m -> 3.5-3.75 m), because shoulders
  look narrower side-on. Fixed (untested): the hand-off uses torso length (shoulders to hips), which does not
  change with turning, whenever the hips are visible. Not changed, by design: a person entering in profile with
  no recent face holds focus; and in untapped Face mode, once the person leaves, another face (a child at the
  frame edge, 3.75 m) is picked up. Tap a face to lock onto one person.
- **Field clip 1, second take (adult seated, looking down at a phone; also serves as clip 2)**: the
  orientation fix WORKED. Face and body swapped many times and focus stayed 0.756-0.797 (distance 1.6-2.1 m)
  with no jumps. Still-subject wobble about +/-0.01 focus across swaps. Remaining bug: after about 5 s on the
  body, its confidence faded below the engine's 0.30 cut-off, so readings were ignored ("Subject lost" with
  a green body box). Fixed (untested): confidence floor 0.36 (0.32 approximate), gentler fade, and the
  hand-off continues for as long as the body is followed without a break, not only 10 s after the face.
- **Field clip 1 (face to body hand-off)**: face tracking steady (1.5-2.2 m, focus 0.74-0.80), the status line
  was truthful, the landscape strip no longer wrapped. But the body fallback NEVER engaged ("Face turned:
  holding focus" with the back of the head showing). Root cause: `nearestBody` required the body to be
  "below" the face in camera-sensor coordinates, which depends on which way the phone is held. Fixed
  (untested): orientation-free matching (head inside or near the body box, grown 35 %), and a turned head
  now serves as the anchor. Also: the motion word (approaching/still/...) now needs 0.4 s before changing.
- **Second video (landscape build, child on a sofa)**: the build ran. Face tracking, truthful status text,
  the body hand-off and the landscape layout all worked. But the body read 2.5-4.5 m while the face read
  1.1-1.5 m (lying or curled up, the shoulders overlap and look narrow), so focus swung far (0.71 -> 0.84).
  Fix (untested): the body now takes over AT the last face distance and afterwards contributes only its
  relative size change, kept within 1.6x of the last face distance. Also fixed: button labels wrapping
  mid-word in the side column ("Cam-era"), focus value and distance wrapping in the top strip, and the
  "following the body" message appearing twice.
- **Landscape layout** (added after feedback that the panels covered most of the screen sideways): when the
  screen is wider than tall, the status becomes one slim strip along the top and the controls/wizard move
  into a narrow scrolling column on the right (about 330 pt, at most 40 % of the width). Swipe RIGHT on that
  column (or UP on the top strip) hides it. Portrait is unchanged. **Never seen on a screen: written without
  rendering.** First thing to check after the build: send a landscape screenshot.
- **Video review of Face mode (child walking, turning away)** found, and these were fixed (untested on device):
  the status line said "Following face" no matter what (now it reports the real state); a followed subject
  was declared lost after 12 detections (~0.6 s) instead of 4 seconds; losing the subject also erased the
  learned face/body ratio; the body fallback needed a learned ratio and otherwise froze focus (now it uses
  ratio 1.0 at lower trust and says "approximate"); and the on-screen distance stayed up after tracking
  dropped (now cleared). The pre-session code had no body fallback in Face mode at all.
- **Face -> body bridge** (changed after a video review reported it not triggering): the ratio is now
  learned on every 2nd face detection until known (was every 8th), and the body may stand in for up to
  10 s (was 4 s). Both changes are untested on a device. Heuristics (body must sit below the face anchor; ratio learned every 8th
  face detection). Unverified with real people, multiple people, or partial bodies.
- **Object box guard**: rejects size jumps over 1.7x or moves over 12 % of the frame per cycle (about
  70 ms), keeps the last good box and gives up after 8 rejects. Thresholds are guesses.
- **Parallax**: the app measures depth along the phone's axis, so a phone mounted above the camera
  does not change the distance, and the 20 cm axial offset is applied as before. What parallax
  changes is what the phone sees at close range (the centre of the phone's view is not the centre of
  the lens' view). Tap-to-track avoids that; centre-of-screen without a tap does not correct for it.
- Detection still runs about every 3rd frame (every 2nd for objects) with no tracker between;
  the engine coasts across the gaps. A 60 Hz output tick was not added because it was not simulated.
- The IPA build workflow is unchanged and only builds. A separate manual workflow, `run-tests.yml`
  (Actions tab -> Run unit tests -> Run workflow), runs the XCTests in the iOS Simulator. It has never
  been run either.

## Physical test plan (BMPCC4K on the rig)

Do these in order. Stop and report at the first surprise. Keep AF off until marks are in.
1. Build installs and launches. Camera still connects, manual focus slider still moves the lens,
   AF toggle still turns off when you touch the slider (manual override).
2. Settings survived: Calibrate -> Behaviour shows 0.15 s, 0.20 per s, 20 cm. Existing marks are
   still listed for each mode (they should be; a backup copy was taken).
3. Swipe up on the top bar: both panels hide, "Controls" pill appears; tap it: they return. Tap an
   object with panels hidden: tracking still locks. Start the guided calibration while hidden: the
   panels come back. Slider drags and the mode picker still work.
4. Guided calibration, Object mode: first step asks for **1 m**. Change a distance with the stepper,
   check Face is unchanged. Walk around while pressing Confirm: it should refuse and say why. Stand
   still: it should accept within about 1.5 s. Redo one mark: the other two stay.
5. Still subject, AF on, 2 minutes each for Face at 1.8 m and Object at 2.5 m: does the lens stay
   quiet? If it nudges, raise the dead zone to 0.008.
6. Walk towards and away at normal speed, then fast, then stop suddenly, then reverse. Watch for the
   focus leading the subject (turn "Anticipate movement" off to compare) and for overshoot.
7. Turn your head away in Face mode: the top bar should say it is following the body. Walk out of
   frame and back: no jump to another person.
8. Go 30 % past your furthest mark: the top bar should warn and the focus should hold, not wander.
9. Heat: 15 minutes continuous. Check the phone-hot warning still appears.
10. Fallback: Calibrate -> Focus engine -> "Use the new engine" off gives the previous behaviour, if
    anything above goes wrong in the field.

## Reproducing the simulation

```
cd tools/simulation
python3 mirror_tests.py     # engine, map and gate logic checks (27)
python3 final.py            # frozen engine vs the old controller, 9 mismatch cases
python3 perscn.py           # per scenario, plus the perfect-distance floor
python3 gate.py             # steadiness gate vs noise and walking speed
python3 mapstudy.py         # interpolation / extrapolation error of the focus curve
```
Frozen engine parameters: stillTau 0.50 s, v0 0.025, lead 0.10 s, lead cap 15 %, outlier gate 35 %,
re-acquire after 3, coast 0.5 s, lost after 1.5 s, min confidence 0.30. User tau is the saved smoothing.
