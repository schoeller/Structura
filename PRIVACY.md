# Privacy

Structura runs entirely on your device.

- **No account, no sign-in.**
- **No network calls** for capture, reconstruction, optimization, or export.
  Nothing about your scans leaves the phone unless *you* share or save a file.
- **Camera + depth** are used only to build the scan you're capturing.
- **Location (optional, off by default).** If *you* enable "Geotagging," the
  device's GPS position and compass heading are read once at the start of each
  scan and stored inside the scan file on this phone — so an outdoor scan can
  be placed on a map later. The reading is **never sent anywhere**: no network
  call is made to obtain it, and turning geotagging off stops all location
  access. Scans work identically without it.
- **Photos access** is requested only when you choose "Save render to Photos,"
  and is used only to write that one image.
- **Diagnostic frame recordings (optional, off by default).** If you enable
  "Record frames," Structura persistently stores full-colour camera frames,
  depth, confidence, poses and capture metadata in its private app storage for
  replay and quality diagnostics. Manage or delete these recordings in
  Diagnostics; deleting a linked scan deletes its recording. They never leave
  the device unless you explicitly share them.
- **Files you export** go where you send them via the system share sheet
  (Files, AirDrop, another app). Structura doesn't upload them anywhere.
- **Review bundles (opt-in, local).** A "review bundle" is a zip of one scan
  you can hand to an engineer or an AI agent to review scan quality. It
  contains the mesh, diagnostics, the report, calibration, your notes and
  app/device info — **never camera frames or frame recordings**. GPS
  coordinates are included only if you explicitly tick "include location"
  for that export; by default the bundle carries none. The zip is written
  where *you* choose to save it and nothing is uploaded by the app.

There is no analytics SDK and no crash-reporting network call in the app.

## Permissions

| Permission | Why | When |
|-----------|-----|------|
| Camera | See the scene to capture depth | During a scan |
| Location (fine) | Read GPS + compass once per scan to geotag it | Only while geotagging is enabled |
| Photos (add) | Save a render you asked to save | Only on "Save to Photos" |

The Android manifest also declares the `INTERNET` permission — it is required
by Flutter's development tooling (debug builds, hot reload, DevTools); the app
itself contains no network code and makes no network requests.

© Ankur Sinha.
