# RMX3830 Container app

This is the first Android controller for the RMX3830 container project. It is
modeled on the plain Java/AAPT build used by OneLineage, but it does not copy
OneLineage's Samsung-specific takeover scripts.

The app currently provides:

- root detection and engine deployment;
- kernel audit;
- layout preparation;
- guest staging and unmount;
- lifecycle status;
- explicit enter and return controls with a danger confirmation.

The APK packages the current scripts from `../bin/` at build time. The native
`root_switch` helper is still built separately with `bin/build.sh` and must be
installed at `/data/local/oneos/bin/root_switch` before entering a guest.

## Build

Install a JDK and Android SDK platform/build tools, then from the repository
root run:

```sh
ANDROID_SDK_ROOT=/path/to/android-sdk android/build_apk.sh
```

The output is `out/RMX3830-Container.apk`.

GitHub Actions builds it automatically on pushes/PRs touching the app or
engine, and publishes the APK plus SHA-256 checksum as a workflow artifact.
You can start it manually from the repository's **Actions → RMX3830 Android
app → Run workflow** menu.

The static guest helpers (`root_switch`, `key_watcher`) need an AArch64 cross
compiler. That is deliberately a separate step (`bin/build.sh`) so a slow or
flaky cross-toolchain install cannot block the APK build. If `out/root_switch`
or `out/key_watcher` exists when the APK is built, the scripts package them.

This environment currently has Android command-line utilities but no JDK, so
the APK cannot be produced here yet. The source and packaging script are ready
for a normal Android build host.

## Install

```sh
adb install -r out/RMX3830-Container.apk
```

The phone must be rooted. The app does not download or manufacture a guest
system image; place a compatible image at `/data/local/oneos/images/system.img`
before staging.
