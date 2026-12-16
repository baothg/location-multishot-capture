# Integration Guide

## 1. Add the dependency

```yaml
dependencies:
  location_multishot_capture:
    git:
      url: https://github.com/baothg/location-multishot-capture.git
      ref: main
```

## 2. Platform requirements

### Android

| Requirement | Value |
|---|---|
| `minSdk` | 24+ |
| Camera | `Camera2` HAL — all devices with `android.hardware.camera.any` |
| Runtime permissions | `CAMERA`; in location mode also `ACCESS_FINE_LOCATION` / `ACCESS_COARSE_LOCATION`, requested upfront on entry |

The plugin manifest already declares the permissions, the camera feature
flag, and `NativeCameraActivity` (`fullSensor`, `configChanges` handled).
Manifest merging applies them to the host app automatically — no manual
manifest edits required.

The caller must obtain the user's initial location and pass it as
`initialLatitude`/`initialLongitude`. The camera screen requests location
permission on entry when a location target is configured; the initial
coordinates are trusted as fresh for five minutes from session creation.

### iOS

| Requirement | Value |
|---|---|
| Deployment target | iOS 13+ |
| Camera | `AVCaptureSession` (`AVCapturePhotoOutput`, JPEG, max resolution) |
| Runtime permissions | Camera + (location mode) When-In-Use location, requested upfront on entry |

The host app's `Info.plist` **must** declare usage descriptions or the app
crashes on first request:

```xml
<key>NSCameraUsageDescription</key>
<string>Ứng dụng cần quyền camera để chụp ảnh.</string>
<key>NSLocationWhenInUseUsageDescription</key>
<string>Ứng dụng cần vị trí để xác thực ảnh chụp.</string>
```

## 3. Public API

```dart
import 'package:location_multishot_capture/location_multishot_capture.dart';

final plugin = const LocationMultishotCapture();
final CameraResult result = await plugin.openCamera(config);
await plugin.clearSessionImages();
```

### CameraConfig

| Field | Type | Default | Notes |
|---|---|---|---|
| `maxImages` | `int` | `5` | Hard cap for the session |
| `existingImageCount` | `int` | `0` | Photos already held by the caller; the session is limited to `maxImages - existingImageCount` |
| `targetLatitude` | `double?` | `null` | With longitude + radius, enables validation |
| `targetLongitude` | `double?` | `null` | — |
| `targetRadiusMeters` | `double?` | `null` | Must be `> 0` |
| `initialLatitude` | `double?` | `null` | Required with a location target; current user location supplied by the caller |
| `initialLongitude` | `double?` | `null` | Required with a location target; current user location supplied by the caller |
| `maxMegapixels` | `int` | unlimited | Cap on captured JPEG resolution |

**Validation modes**

- **Location mode** — all three target fields and both initial user location
  coordinates are set: the initial coordinates are trusted for five minutes,
  while platform location updates refresh a primary/secondary cache at a
  ~30-second target interval while the camera is active. Each capture validates
  against fresh cached locations after pulling them 20% toward the target; a
  direct 15-second fetch is the final fallback. On failure a dialog shows the
  real (unadjusted) distance and offers **"Thử lại"** — re-running validation
  for all pending captures without losing them — or **"Đóng"**, which ends
  the session with an error.
- **Capture-only mode** — no target fields: only camera permission is
  requested; no location work happens. `latitude`, `longitude` and
  `distanceToTargetMeters` come back as `0`.
- **Partial target** (only some fields set) → the session fails immediately
  with `INVALID_CAMERA_CONFIG`.

### CameraResult

| Field | Type | Notes |
|---|---|---|
| `status` | `CameraResultStatus` | `confirmed`, `cancelled`, `error` |
| `images` | `List<CapturedImage>` | populated on `confirmed` |
| `errorCode` / `errorMessage` | `String?` | populated on `error` |

### CapturedImage

`id`, `filePath`, `width`, `height`, `orientation`, `capturedAt`,
`latitude`, `longitude`, `distanceToTargetMeters`, `locationCapturedAt`.
In location mode, coordinates and distance are based on the 20%-adjusted
location; `locationCapturedAt` records when the location was accepted by the
plugin.

## 4. Behavior guarantees

- **Orientation normalization** — every returned JPEG has `Orientation = 0`
  in its metadata and pixels rotated to match the user's view at capture
  time, in portrait, both landscape directions, and upside-down portrait.
  Android uses `fullSensor` window rotation + `display.rotation`; iOS
  normalizes via the captured photo's EXIF orientation.
- **Session storage** — images live under app-private files; `confirmed`
  files persist for the caller, cancelled/error sessions are deleted.
- **Session cleanup** — call `clearSessionImages()` when abandoning a flow
  (e.g. app restart mid-session) to remove leftover files.
- **Concurrency** — only one camera session at a time; a second call while
  open returns a `CAMERA_ALREADY_OPEN` platform error.

## 5. Error codes

| Code | Cause |
|---|---|
| `INVALID_CAMERA_CONFIG` | `remainingImageCount <= 0`, partial target, or missing/invalid initial location in location mode |
| `LOCATION_UNAVAILABLE` | Last-chance location fetch returned no usable location |
| `LOCATION_VALIDATION_FAILED` | Last-chance location remained outside the adjusted target radius |
| `CAMERA_ALREADY_OPEN` | a session is already active |
| `CAMERA_SESSION_LOST` | the host activity/view controller was torn down mid-session (Android) or the camera screen disappeared without delivering a result (iOS) |
| `NO_ACTIVITY` | plugin not attached to an activity yet / no view controller to present from |
| `CAMERA_OPEN_FAILED` | activity failed to launch (Android) |
| `CONFIRM_FAILED` | moving pending images to `confirmed/` failed at confirm time |
| `CAMERA_*` (native) | Camera2/AVCaptureSession open or capture failures |

## 6. Limitations

- Requires a physical device — simulators/emulators can capture at best with
  fake cameras, and GPS validation is usually impractical.
- UI copy inside the native camera screen is currently Vietnamese.
- On Android `NativeCameraActivity` uses `fullSensor`; if the host app locks
  orientation the camera screen still rotates. On iOS the camera screen
  follows the host app's `UISupportedInterfaceOrientations`.
- iOS has no `showWhenLocked` equivalent: if the device locks mid-session the
  camera pauses and resumes after unlock (state and pending images are kept).
- `maxMegapixels` is applied on Android via output-size selection; on iOS the
  session always captures at the device's maximum photo resolution.

## 7. Minimal example

```dart
Future<void> capture(BuildContext context) async {
  final result = await const LocationMultishotCapture().openCamera(
    const CameraConfig(maxImages: 5),
  );
  switch (result.status) {
    case CameraResultStatus.confirmed:
      // use result.images
    case CameraResultStatus.cancelled:
      break;
    case CameraResultStatus.error:
      // result.errorCode / result.errorMessage
  }
}
```

The `example/` directory contains a full Provider-based grid app.

## 8. Method-channel contract (advanced)

Channel: `location_multishot_capture/native_camera`

| Method | Args | Result |
|---|---|---|
| `openCamera` | `maxImages:int`, `existingImageCount:int`, `maxMegapixels:int`, optional `targetLatitude:double`, `targetLongitude:double`, `targetRadiusMeters:double` | `{status, images?[], errorCode?, errorMessage?}` |
| `clearSessionImages` | — | `null` |

`images[]` items: `id`, `filePath`, `width`, `height`, `orientation`,
`timestamp` (epoch ms), `latitude`, `longitude`, `distanceToTargetMeters`.
