# Flight-log replay

Scores real sessions recorded with the app's flight recorder (Log button) and replays them through the current
focus pipeline, so engine changes are judged on real readings instead of simulations.

```
python3 -I tools/replay/replay.py flight-20261201-180000.csv
python3 -I tools/replay/replay.py flight-....csv --try settle=0.25,prediction_ms=180 --try max_speed=3 --plot out.png
python3 -I tools/replay/replay.py bench tools/replay/bench/manifest.json [--try ...] [--update-baseline]
python3 -I tools/replay/selftest.py [--swift]
```

- `pipeline.py`: line-for-line port of the Swift engine, driver, calibration curve and controller wiring.
- `replay.py`: parses a log, checks the port reproduces the app's recorded commands (mirror check), builds an
  after-the-fact reference distance (two-sided robust smoother), simulates the lens (logged delays + ASSUMED adapter
  delay and motor lag), and scores: share of time in the depth of field (overall, moving, still), median error,
  stuck focus, hunting, lag, commands per second. `--try` compares settings; `--plot` draws the session.
- `bench/`: the benchmark reel (manifest + baseline). `bench` flags any scene that got worse beyond tolerance and
  exits 1. Holdout scenes are reported separately and are never used for tuning.
- `selftest.py`: checks all of the above on synthetic logs where the true distance is known, and regenerates
  `BMPCCAutofocusTests/ReplayMirrorTests.swift` (`--swift`), the Xcode test that feeds the same session through the
  real Swift code and must match this port to 1e-6.

`--try` keys: smoothing, max_speed, dead_zone, predictive, anchor, closest, shallow (0/1), settle, prediction_ms,
fade (0/1), and any engine parameter as `engine.NAME=value` (for example `engine.v0=0.02`).

Limits: tracking only. A biased distance estimate or a wrong calibration mark is invisible (the reference is built
from the same phone readings), gaps with no readings are not scored, and the adapter delay and lens motor lag are
assumptions until the step test measures them. Camera footage stays the judge of real sharpness.
