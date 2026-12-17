# AquaSense BLE pH Monitoring

The ESP32 pH board advertises as `AQUASENSE_ESP32` and sends validated sensor
measurements through this GATT contract:

| Item | UUID / format |
| --- | --- |
| Service | `8d53dc1d-1db7-4cd3-868b-8a527460aa84` |
| pH characteristic | `5a87b4ef-3bfa-4a1c-9a3d-3d6b2f3a7201` |
| Characteristic properties | Read and notify |
| Payload | JSON with `deviceId`, `measurementId`, `bootId`, `sequence`, `ph`, `status`, and `timestamp` |

The timestamp is Unix milliseconds when the ESP32 clock is valid and `0` when
it is not. The application records the actual reception time in either case.
Only readings that pass the existing calibration, both physical buffer
verification checks, stability, ADC, and supported pH range gates are sent
with `status: valid`. The phone rejects other statuses and malformed values.

In the ESP32 serial console, complete `CAL7`, `CAL4`, `VERIFY7`, and `VERIFY4`
as before. Use `FISH` to enable validated local BLE readings and local LED
indication without cloud publishing. `LIVE` continues to add the existing
Firebase publishing behavior. `TESTBUFFER4` and `TESTBUFFER7` remain diagnostic
cloud snapshots and do not become BLE fish readings. `STOP` ends BLE fish
notifications as well as the existing fish/cloud mode.

The app remembers the selected BLE peripheral on that phone, checks its name
and service UUID before connecting, subscribes to notifications, and retries
unexpected disconnections. Disconnecting manually pauses retries until a new
connection is selected or the app is restarted. BLE data is stored in a
device-local history separate from confirmed fish/session pH records. No
continuous BLE records are uploaded to Firebase.

## Android phone setup

- Turn Bluetooth on and keep the app in the foreground while monitoring.
- Android 12 and later: allow **Nearby devices** when Android asks. If denied,
  open **Settings → Apps → AquaSense → Permissions → Nearby devices** and allow
  access.
- Android 11 and earlier: allow location access while using the app and turn
  on the phone's Location setting if the Android release requires it for BLE
  scans. AquaSense does not use BLE to determine location.
- Keep the ESP32 powered and within Bluetooth range. Wi-Fi and internet are
  not used for the BLE sensor connection.

The current firmware retains time-bounded buffer verification. On a cold ESP32
boot without a valid clock, the firmware cannot restore those dated checks and
will not mark readings valid until clock time is available. This preserves the
existing verification expiry safeguard; it means a device that loses power
while offline may need network time before validated BLE measurements resume.
BLE monitoring works without internet after the checks have been restored and
the board is in `FISH` or `LIVE` mode.

The optional cloud-sync path for these local BLE records is intentionally
inactive. Existing RTDB and Firestore records have different purposes and
security rules; no existing path is used for continuous BLE history.

## Compile the firmware

From the repository root, with Arduino CLI and the documented Espressif core
and ArduinoJson versions installed, the README's default command is:

```powershell
arduino-cli compile --fqbn esp32:esp32:esp32doit-devkit-v1 firmware/esp32_ph_sensor
```

With the current firmware this compiles the sketch but fails the default
1.25 MiB application partition size check (the linked image is about 1.82 MiB).
The source compiles and fits when the core's 3 MiB Huge APP partition is selected
for a 4 MiB flash ESP32 DevKit:

```powershell
arduino-cli compile --fqbn esp32:esp32:esp32doit-devkit-v1 --build-property build.partitions=huge_app --build-property upload.maximum_size=3145728 firmware/esp32_ph_sensor
```

Huge APP has no OTA slot. This compile result does not change a board's current
partition table or authorize flashing; confirm the board's flash size and OTA
requirements before any later firmware deployment.
