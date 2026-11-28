# BMPCC AF: LiDAR continuous autofocus for the Blackmagic Pocket Cinema Camera 4K

An iPhone Pro app that measures the distance to your subject with LiDAR and drives the focus of an
electronic lens on your BMPCC 4K over Bluetooth, continuously.

**Status: first draft, written without being compiled or run on a device.** Expect a round of
build fixes and tuning. The protocol encoding and the calibration maths are checked by unit tests.

## How it works

```
LiDAR depth ─▶ subject tracking (tap to lock) ─▶ distance
   ─▶ low-pass filter ─▶ calibration map (distance → lens focus value)
   ─▶ speed limiter ─▶ Blackmagic Bluetooth "Lens / Focus" command ─▶ camera
```

- `DepthTracker.swift`: ARKit scene depth plus Vision object tracking. Tap the picture to follow a
  subject; otherwise it measures the screen centre.
- `FocusMap.swift`: your calibration marks (distance → focus value), interpolated in 1/distance.
- `FocusController.swift`: smoothing, focus-speed limit (so pulls look like a focus puller, not a
  twitch), and phone-to-sensor offset.
- `BMDCamera.swift` / `BMDProtocol.swift`: Bluetooth link and Blackmagic Camera Control packets.

## Phones without LiDAR (face mode)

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

- **Bluetooth focus pass-through is not yet verified for this exact lens/adapter/camera combination.**
  Aperture control working does not prove focus-position control works. The app now records the BLE
  characteristic capabilities, write mode, write errors/acknowledgements, incoming state packets,
  and camera-reported focus updates. A BLE acknowledgement is not proof that the lens motor moved.
  Test with the camera on a stable setup and watch the lens/monitor while moving the manual slider.
  If the camera accepts the command but the lens does not move, software cannot create a focus
  motor path that the adapter/firmware does not provide; an external follow-focus motor may be needed.
- **It's a zoom, so the focus map changes with focal length.** Make a lens setup (Calibrate → New
  setup…) for each focal length you shoot at, such as 18, 24 and 35 mm, and calibrate each one. If
  the camera reports the focal length, turn on "Switch by camera's zoom reading" and the app picks
  the nearest setup (within 3 mm). If it doesn't report it, pick the setup by hand before the shot.
  Don't zoom mid-shot with autofocus on unless you've calibrated that focal length.

At f/1.8 the depth of field is thin, so calibrate carefully and check focus on the camera monitor.

## Limits to know about

- LiDAR is only reliable to about 5 m. Beyond that the app holds the last focus. A far-distance
  fallback (hold at your furthest mark) would be a natural next feature.
- It measures distance, not sharpness. Glass, mirrors, thin or very dark subjects can fool LiDAR.
- Tracking follows a patch of the image, not a face or eye. Face/eye detection is a possible add-on.
- A manual-focus lens cannot be moved over Bluetooth; that needs a focus motor instead.
- Zoom lenses change their focus map as you zoom.

## Firmware compatibility and diagnostics

The app does not currently read a Metabones firmware version, and the Blackmagic Bluetooth service
used here does not expose a verified adapter-version field in this project. For that reason, it does
not claim support for a made-up list of firmware releases and does not send speculative alternate
packet formats. It negotiates the write mode from the BLE characteristic properties reported by the
camera (write-with-response when available, otherwise write-without-response), subscribes to state
updates when supported, and logs the observed behavior. The Blackmagic focus command encoding remains
the same tested protocol path; older/newer firmware differences must be established from real device
logs or official adapter documentation before adding a firmware-specific branch.

Open Camera while connected to see the connection log and counters. Useful evidence includes the
characteristic properties, whether notifications enable, whether writes are acknowledged, whether
state packets arrive, and whether the camera reports focus changes. None of those alone proves the
physical lens moved; verify that visually on the camera.

## Protocol notes

Blackmagic Bluetooth camera control: service `291D567A-6D75-11E6-8B77-86F30CA893D3`, write
commands to characteristic `5DD3465F-1AEE-4299-8493-D2ECA2F8E1BB`, receive state on
`B864E140-76A0-416A-BF30-5876504537D9`. Focus is category 0, parameter 0, fixed16
(value × 2048), 0.0 = near and 1.0 = far. See Blackmagic's *Camera Control* developer PDF, and
[coral/blackmagic-camera-protocol](https://github.com/coral/blackmagic-camera-protocol) for a
machine-readable version. If the camera does not respond, the first thing to check is the UUIDs and
packet layout against those references.

## Tests

In Xcode: Product → Test (⌘U). They cover packet encoding/parsing and calibration interpolation.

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
