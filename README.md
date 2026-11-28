# BMPCC AF: continuous autofocus for the Blackmagic Pocket Cinema Camera 4K

An iPhone app that estimates the distance to your subject and drives the focus of an electronic lens
on your BMPCC 4K over Bluetooth, continuously. With a LiDAR iPhone Pro it measures the distance.
**Without LiDAR (for example iPhone 14) it estimates it** from how big the subject looks, using the
camera's own focal length and a width you calibrate. Estimates are always shown as estimates.

**Status:** it works in field tests (face to about 3 m, object to about 3 m). The newest changes (the
predictive focus engine, per-mode calibration distances, swipe-to-hide) have been checked in a
Python simulation and by unit tests, but **not yet compiled or run on a device.** Read
`CONTINUATION.md` for exactly what is and is not verified, and what to test on the camera.

## How it works

```
Vision detection (face/body/animal) or tap-to-track (object)   ← expensive, ~20 Hz
   ─▶ distance reading + confidence (LiDAR depth, or size ÷ focal length)
   ─▶ FocusEngine: outlier gate, adaptive smoothing, velocity, conservative prediction   ← cheap maths
   ─▶ FocusMap for the current mode (distance → lens focus, monotone curve)
   ─▶ FocusDriver: dead zone, speed limit, 0…1 clamp ─▶ Bluetooth "Lens / Focus" ─▶ camera
```

- `FocusEngine.swift`: the engine, the output driver, the calibration steadiness gate and the
  estimate formatting. No allocation per reading.
- `CalibrationPlan.swift`: the near/middle/far distances the wizard asks for, one set per mode.

- `DepthTracker.swift`: ARKit scene depth plus Vision object tracking. Tap the picture to follow a
  subject; otherwise it measures the screen centre.
- `FocusMap.swift`: your calibration marks (distance → focus value), interpolated in 1/distance.
- `FocusController.swift`: smoothing, focus-speed limit (so pulls look like a focus puller, not a
  twitch), and phone-to-sensor offset.
- `BMDCamera.swift` / `BMDProtocol.swift`: Bluetooth link and Blackmagic Camera Control packets.

## Steadiness, safety checks and backup

- **Outlier gate + dead zone:** wild single readings are ignored (three in a row means the subject
  really moved), and the lens ignores tiny changes (Calibrate, "Ignore small changes") so it stops
  hunting on a still subject. The old median filter is still available: Calibrate, Focus engine,
  turn "Use the new engine" off.
- **Prediction is conservative:** about 0.1 s ahead, capped, only when tracking is confident, off
  when the subject is lost or outside your calibrated range, and corrected by every new reading.
  Calibrate, Focus engine, "Anticipate movement" turns it off.
- **Your saved settings are never replaced:** smoothing, max focus speed, dead zone and the
  phone-to-sensor offset keep their saved values and keys. The engine uses them as they are.
- **Turned heads:** in Face mode, if the head is turned more than about 25 degrees the face looks
  narrower and would read as further away, so the app holds focus instead of trusting that reading.
- **Mark checks:** Calibrate and the guided calibration warn if marks are backwards (a nearer mark
  that focuses further away) or all at similar distances.
- **Heat and battery:** the top bar warns when the phone is hot or the battery is low, and tracking
  slows down when the phone gets hot.
- **Backup:** Calibrate, Backup copies every lens setup and mark to the clipboard as text, and
  restores them from it. Do this before reinstalling the app or changing phones.

## Guided calibration

On the main screen, tap the orange "calibration points" message, or open Calibrate and tap **Start
guided calibration**. A panel appears over the bottom of the picture and walks you through:

1. **Check your setup:** camera connected, which mode you are following, lens setup (it warns if the
   camera's zoom reading doesn't match the active setup) and any marks already saved.
2. **Test the lens:** drag the focus slider and confirm the lens really moves.
3. **Near, middle and far marks.** Each mode has its own recommended distances (Face 0.8 / 1.8 /
   3.5 m, Body 1.5 / 3 / 5 m, Animal 1 / 2.5 / 4 m, Object 1 / 2.5 / 5 m). You can change them in
   step 1 or on the mark screen; they are saved for that mode only. Put the subject at the
   requested distance, focus by eye, and tap **Confirm**. The button only works when the reading
   has been steady and confident for about a second; otherwise it tells you to hold still. The mark
   records the steady median reading, not one frame. A rejected try never touches other marks, and
   you can redo any single mark from the last screen.
4. **Done:** shows your marks (with the tape distance you confirmed), the range they cover, and
   turns on autofocus.

Between your marks the focus follows a smooth curve through them. A little beyond the nearest or
furthest mark it extrapolates (25 % at most), then holds, and the top bar says so.

## Tracking modes

Pick what to follow with the Face / Body / Animal / Object switch above the buttons.

- **Face:** finds faces automatically. Distance from face size (or LiDAR). If the head turns away
  or the face is lost for a moment, the nearest body takes over (scaled by how the face and body
  estimates compared while both were visible), the top bar says "following the body", and its
  confidence is lower. Eye tracking is not implemented.
- **Body:** finds people by their pose and measures shoulder width, so it works when the face is
  turned away. Keep both shoulders in view; turning sideways makes the person read further away.
- **Animal:** finds cats and dogs automatically (an Apple Vision limit; other animals are not
  detected, use Object for those).
- **Object:** tap the thing you want to follow. It tracks it as it moves. Distance comes from how
  big it looks, so calibrate with the same object, and the object must keep roughly the same shape.

Calibration marks are kept separately for each lens setup **and** each tracking mode, so marking in
Body never touches your Face marks. The Calibrate screen says which mode you are marking, and
switching mode turns autofocus off until you have marks for that mode.

Each mode keeps its own assumed width (Calibrate, Size-based distance), which only matters on
phones without LiDAR. Set it before you mark sharp.

## Phones without LiDAR (size-based distance)

On an iPhone without LiDAR (for example the iPhone 14) the app switches to face mode by itself. It
finds faces with Vision and estimates distance from the face's size and the camera's focal length.
It only works on faces and is less precise than LiDAR, but it isn't limited to 5 m. Tap a face to
follow it, or leave it alone and it follows the face nearest the centre. Because the estimate
assumes an average face width, calibrate with the person you will actually film. The marks you
make then absorb the error. A different person will read slightly nearer or further away.

## Requirements

- iPhone with LiDAR (12 Pro or newer Pro model) for the best results, or any ARKit iPhone for face mode, iOS 16+
- A Mac with Xcode, and an Apple ID for signing to your own phone
- BMPCC 4K with an **electronic** lens (MFT or EF via adapter) that the camera can focus itself
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`

## Build

```
cd bmpcc-lidar-af
xcodegen generate
open BMPCCAutofocus.xcodeproj
```

In Xcode, select the BMPCCAutofocus target, then Signing & Capabilities, and choose your team.
Run on your iPhone. The simulator has no camera, LiDAR or Bluetooth.

## First use

1. On the camera: Setup → Bluetooth → on → Pair. In the app: Camera → pick the camera → enter the
   PIN shown on the camera.
2. Mount the phone on the rig facing forward, as close to the lens as you can. Set the
   phone-to-sensor offset in Calibrate if it is more than a few centimetres off.
3. Calibrate: put your subject at about 0.6, 1, 2, 3.5 and 5 m. At each distance, drag the focus
   slider until the camera's monitor is sharp, then tap Mark sharp. Two points is the minimum; more
   points follow your lens better.
4. Turn on AF and tap the subject. Tune Smoothing and Max focus speed to taste.

Calibration is per lens (and per aperture/zoom position for zooms). Reset and redo it when you
change lenses.

## Sigma 18-35 f/1.8 (EF) on a Metabones EF to BMPCC 4K adapter

This setup works the same way, with two differences.

- **Check first that Bluetooth can move this lens.** The Metabones adapter (firmware 3.1 or newer)
  gives the camera autofocus on EF lenses, but I couldn't confirm that the camera accepts Bluetooth
  focus-position commands through the adapter with this lens. Open Calibrate and drag the focus
  slider. If the lens focus moves, you're good. If nothing moves, this lens/adapter combination
  can't be driven this way and you'd need a focus motor (for example DJI Focus Pro).
- **It's a zoom, so the focus map changes with focal length.** Make a lens setup (Calibrate → New
  setup…) for each focal length you shoot at, such as 18, 24 and 35 mm, and calibrate each one. If
  the camera reports the focal length, turn on "Switch by camera's zoom reading" and the app picks
  the nearest setup (within 3 mm). If it doesn't report it, pick the setup by hand before the shot.
  Don't zoom mid-shot with autofocus on unless you've calibrated that focal length.

At f/1.8 the depth of field is thin, so calibrate carefully and check focus on the camera monitor.

## Panasonic Lumix 7-14mm f/4 (native MFT)

A native Micro Four Thirds lens needs no adapter, so the camera drives its focus directly.

1. Calibrate, Lens setup, **Add Panasonic 7-14mm setups**. This creates setups at 7, 10 and 14 mm.
2. Calibrate each one as usual (zoom the lens to that focal length first).
3. Turn on "Switch by camera's zoom reading" if the camera reports the right focal length. Check
   the "Camera reports" line in Calibrate against the number on the lens. If it's wrong, leave the
   toggle off and pick the setup by hand.

This lens is very wide, so depth of field is large. At 7 mm and f/4 almost everything beyond about
half a metre is already acceptably sharp, so autofocus mainly helps with close subjects, and at 14 mm
beyond about 1.6 m. The phone also sees a narrower view than the lens at 7 mm, so keep the subject
near the middle of the frame so the phone can see them too.

## Limits to know about

- LiDAR is only reliable to about 5 m. Beyond that the app holds the last focus. A far-distance
  fallback (hold at your furthest mark) would be a natural next feature.
- It measures distance, not sharpness. Glass, mirrors, thin or very dark subjects can fool LiDAR.
- Tracking follows a patch of the image, not a face or eye. Face/eye detection is a possible add-on.
- A manual-focus lens cannot be moved over Bluetooth; that needs a focus motor instead.
- Zoom lenses change their focus map as you zoom.

## Protocol notes

Blackmagic Bluetooth camera control: service `291D567A-6D75-11E6-8B77-86F30CA893D3`, write
commands to characteristic `5DD3465F-1AEE-4299-8493-D2ECA2F8E1BB`, receive state on
`B864E140-76A0-416A-BF30-5876504537D9`. Focus is category 0, parameter 0, fixed16
(value × 2048), 0.0 = near and 1.0 = far. See Blackmagic's *Camera Control* developer PDF, and
[coral/blackmagic-camera-protocol](https://github.com/coral/blackmagic-camera-protocol) for a
machine-readable version. If the camera does not respond, the first thing to check is the UUIDs and
packet layout against those references.

## Tests

In Xcode: Product → Test (⌘U). They cover packet encoding/parsing, calibration interpolation and
extrapolation, the engine (including the adaptive smoothing, outliers, lost subjects, dropped and
irregular timestamps), driver safety (never faster than the max speed, never outside 0…1, ignores
NaN), the calibration steadiness gate, per-mode calibration plans and marks, safe migration of
saved marks, and that your saved settings are not replaced by defaults.

The engine maths also exists as a Python reference in `tools/simulation/`, with a scenario simulator
(`docs/SIMULATION_OUTPUT.txt` has its results). `python3 mirror_tests.py` there runs without Xcode.
A simulation does not prove real-world autofocus performance.

## Building without a Mac (GitHub Actions + Sideloadly on Windows)

1. Create a free GitHub account and a new repository (public is simplest; macOS build minutes are
   free for public repos).
2. Upload everything in this folder to the repository, including the hidden `.github` folder
   (Add file → Upload files, drag the folder contents in, commit to `main`).
3. Open the repository's Actions tab. The "Build unsigned IPA" run starts by itself. When it
   finishes, open the run and download the `BMPCCAutofocus-ipa` artifact (a zip containing
   `BMPCCAutofocus.ipa`). If it fails, download the `xcodebuild-log` artifact and send me the
   errors.
4. On the Windows laptop, install iTunes and iCloud from Apple's own website (not the Microsoft
   Store versions) and Sideloadly from sideloadly.io.
5. On the iPhone: Settings → Privacy & Security → Developer Mode → on, then restart.
6. Plug in the iPhone, open Sideloadly, drop in the .ipa, enter your Apple ID, click Start.
7. On the iPhone: Settings → General → VPN & Device Management → trust your Apple ID.

With a free Apple ID the app expires after 7 days. Repeat steps 6 and 7 to renew it.
