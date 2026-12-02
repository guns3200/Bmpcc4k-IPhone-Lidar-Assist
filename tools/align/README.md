# Lining up camera footage, screen recording and flight log

```
python3 -I tools/align/align.py --log flight-....csv --screen RPReplay_....mov --camera A002_....mp4
```

Prints, for example (Test 03, 1 Dec 2026):

```
screen -> log:    log time = screen time +3.06 s   (40 of 41 focus changes match, median difference 0.0003, ...)
camera -> screen: camera time = screen time +0.07 s   (correlation 0.68, next best 0.09)
=> camera time = log time -2.99 s   (log time = camera time +2.99 s)
```

- **Screen recording to log.** The app shows the commanded focus ("focus 0.812") at the top of the screen and the
  log's `commanded` column holds the same number. The script finds the readout by itself, reads it 8 times a
  second (tesseract) and slides it along the log. Only moments when focus is changing count, so a recording where
  focus never moves cannot be lined up this way; the report says how many changes matched.
- **Camera clip to screen recording.** Both record sound; their loudness envelopes are cross-correlated.
- Log times are the log's `t_s` (the phone camera's frame clock), so the result pairs each camera frame with the
  phone reading taken at the same moment. A result marked WEAK needs checking by eye before use.

Why it exists: the log runs longer than the clips (it starts when AF is switched on and stops after AF goes
off), so the two can't be matched by length. For Test 03 the log ran 87.6 s and the clips 69 s; the clips cover
log 3-72 s. This script reproduces the hand alignment used then to within 0.06 s (one camera frame is 0.04 s).
Needs ffmpeg/ffprobe, tesseract and numpy.
