# flutterplaza_code_push

Over-the-air code push updates for Flutter apps. Ship Dart fixes to your
existing features between store releases, with signed patches and automatic
crash recovery.

This package provides the **runtime SDK** that you add to your Flutter app.
It communicates with a code-push-enabled Flutter engine (installed via the
`fcp` CLI) to check for updates, download patches, apply them, and
automatically roll back if something goes wrong.

## Before you ship

Code push updates your app's Dart code at runtime through a
virtual-machine-based update mechanism. Your app's native code, resources,
and permissions are never modified -- the app itself is only ever updated
through the store.

Store policies govern this kind of mechanism, and you are the developer of
record for your app. Review [Google Play's Device and Network Abuse
policy](https://support.google.com/googleplay/android-developer/answer/9888379)
and [App Store Review Guideline
3.3.2](https://developer.apple.com/app-store/review/guidelines/), and make
your own distribution decision. Distribution channels outside the app stores
(enterprise/MDM, alternative stores, direct APK) carry no such restriction.

If you want over-the-air updates disabled specifically for Play Store
installs, set `disableOnPlayStoreInstalls: true` when initializing the SDK
-- the app then updates only through the store on Play-installed devices,
while other channels keep code push. See
[Leaving Play Store installs to the store](#leaving-play-store-installs-to-the-store)
for what the setting covers and what it costs.

## Features

- **Automatic update checking** -- checks on launch, periodically, and on app resume
- **Live patching (iOS)** -- bytecode data modules load without restarting the app
- **Restart-based patching (Android/Desktop)** -- ELF patches applied on next cold restart
- **Crash protection with auto-rollback** -- reverts bad patches after repeated failed boots
- **RSA signature verification** -- optional cryptographic signing for patch integrity
- **SHA-256 hash verification** -- always-on integrity check for every patch
- **Debug status bar** -- opt-in overlay showing real-time code push status

## Prerequisites

1. **`fcp` CLI** installed (`dart pub global activate flutter_compile`)
2. A FlutterPlaza Code Push account -- run `fcp codepush login`
3. Code-push-enabled engine artifacts -- run `fcp codepush setup`

## Installation

```yaml
dependencies:
  flutterplaza_code_push: ^0.1.0
```

```bash
flutter pub get
```

## Quick Start

Wrap your root widget with `CodePushOverlay`. This handles the entire update
lifecycle automatically -- checking for updates, downloading patches, and
showing a restart banner when an update is ready.

```dart
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

void main() {
  runApp(
    CodePushOverlay(
      config: CodePushConfig(
        serverUrl: 'https://your-server.com',
        appId: 'your-app-id',
        releaseVersion: '1.0.0+1',
      ),
      child: MyApp(),
    ),
  );
}
```

That is the only change needed. The overlay checks for updates on launch, every
4 hours (configurable), and whenever the app returns from the background. On
Android/desktop, when a patch is downloaded and installed a banner appears
prompting the user to restart. On iOS the first patch applies live without a
restart (no banner) — see the `CodePushOverlay` reference below.

### Enable the debug status bar

During development, you can enable a small status bar at the top of the screen
that shows what code push is doing in real time:

```dart
CodePushOverlay(
  config: CodePushConfig(
    serverUrl: 'https://your-server.com',
    appId: 'your-app-id',
    releaseVersion: '1.0.0+1',
  ),
  showDebugBar: true, // Shows "CP: Checking server...", "CP: Restart to apply", etc.
  child: MyApp(),
)
```

## API Reference

### `CodePush.init()`

Starts the automatic update lifecycle. Call once at app startup. This is what
`CodePushOverlay` calls internally -- you only need this if you are **not**
using the overlay widget.

```dart
CodePush.init(
  serverUrl: 'https://your-server.com',
  appId: 'your-app-id',
  releaseVersion: '1.0.0+1',
  interval: Duration(hours: 4),    // optional, default 4 hours
  channel: 'production',           // optional, default 'production'
  onUpdateReady: () {
    // Called when a patch is installed and a restart is needed.
  },
);
```

What `init` does:

1. Runs crash protection checks (auto-rollback if needed)
2. Checks for updates immediately
3. Checks periodically at the configured interval
4. Reports launch success after a 10-second grace period

Checking when the app returns from the background is done by
`CodePushOverlay`, not by `init`. Without the overlay, call
`CodePush.checkAndInstall` from your own lifecycle observer for that.

#### Leaving Play Store installs to the store

Pass `disableOnPlayStoreInstalls: true` to `CodePush.init`, or set it in the
`CodePushConfig` you give `CodePushOverlay`, to keep code push off on builds
that were installed from the Play Store:

```dart
CodePush.init(
  appId: 'your-app-id',
  releaseVersion: '1.0.0+1',
  disableOnPlayStoreInstalls: true,
);
```

On such a build the SDK makes no update check -- not at launch, not
periodically, not when the app returns from the background, and not when you
call `CodePush.checkAndInstall` yourself. It downloads and installs nothing,
`CodePush.installPatch` included, and it sends nothing to the update server.
A patch that was installed earlier is removed (the app runs without it from
its next launch), and `CodePush.status` starts with
`OTA off (store-installed build)`. Builds installed any other way -- from
another store, or from an APK installed directly or pushed by a
device-management tool -- keep code push, and builds for other platforms are
not affected. An app delivered through managed Google Play is installed by the
Play Store, and is affected.

**What it costs.** To know where the app was installed from, the SDK asks the
device, and until the device has answered, updates are off for that build too:
nothing is checked, downloaded, installed or sent, and `CodePush.status`
starts with `OTA off (install source unknown)`. A patch that is already
installed stays where it is in the meantime, and the app keeps running it --
on a Play Store install too, until the device has answered. The answer
normally comes at once. On a device that answers late, updates start late. On
a device that never answers, a build that was *not* installed from the Play
Store gets no updates at all for as long as the setting is on.

- Once `CodePush.init` or a `CodePushOverlay` has been given
  `disableOnPlayStoreInstalls: true`, the setting holds until the app is
  restarted. A later `CodePush.init` or `CodePushOverlay` without it does not
  turn updates back on, and neither does `CodePush.dispose()`.
- `CodePushOverlay` hands the setting over when it is mounted. A new `config`
  given to an overlay that is already mounted does not set it until the
  overlay is mounted again.
- An app that calls only `CodePush.checkAndInstall`, with neither of the two,
  has not set it.
- `CodePush.installPatch` installs nothing on a Play Store install, or while
  the device has not said where the app was installed from: it throws a
  `CodePushException`. A patch that is on the device all the same -- one
  installed before the setting was given, say -- is removed as soon as the SDK
  learns that the build came from the Play Store.
- The device is given two seconds each time it is asked: when a session
  starts, at every update check and at every `CodePush.installPatch`. A device
  that has no installer on record for the app -- an APK installed directly, for
  example -- has answered: that is not the Play Store. An answer that arrives
  after the two seconds counts from the moment it arrives. If it is "the Play
  Store", an installed patch is removed and nothing is checked from then on.
  If it is anything else, updates are on from then. A session that is running
  -- a `CodePushOverlay` that is mounted, or a `CodePush.init` that
  `CodePush.dispose()` has not ended -- makes the update check that was held
  back; with no session running, the next check you make goes out.
- When crash protection has removed a patch, the next launch normally reports
  that to the update server. Once the device has said that the app was
  installed from the Play Store, it is not reported -- not in that run of the
  app and not later, by this version of the app or another: the SDK drops its
  record of the removal. While the device has not said where the app was
  installed from, the report is held back. It is sent once the device says
  that this is not a Play Store install -- by the running session when the
  answer arrives late, otherwise at a later launch -- or by a version of the
  app that no longer has the setting. A patch that the setting itself removes
  is not reported at all.
- The deprecated `CodePush.checkForUpdate`,
  `CodePush.checkForUpdatePeriodically` and `CodePush.downloadAndApply` are
  not held back by the setting: on current engines they contact nothing (see
  [Deprecated calls](#deprecated-calls)).

### `CodePush.dispose()`

Stops automatic update checking and cancels the launch timer. A check that has
already started is not interrupted by this call: it runs to completion --
including downloading and installing a patch the server offers, without
calling `onUpdateReady` -- unless a later `CodePush.init` (or a
`CodePushOverlay` being mounted) asks for a different configuration, or sets
`disableOnPlayStoreInstalls` on a build that was installed from the Play
Store, or whose device has not said where it was installed from.
`dispose` is therefore not a way to keep a patch that is already on its way
from installing.

```dart
CodePush.dispose();
```

### `CodePush.checkAndInstall()`

Runs one update check right away, on top of the checks `CodePushOverlay` or
`CodePush.init` make on their own -- from a "Check for updates" button, say,
or when the app returns from the background if you use `CodePush.init`
without the overlay. It asks the server, downloads and installs a patch if
there is one, and returns `true` if a patch was installed.

It does not start the update cycle. Without `CodePushOverlay` or
`CodePush.init` there are no automatic checks and no crash protection (see
[Crash Protection](#crash-protection)), and on iOS an installed patch is not
applied again the next time the app is launched.

Once `disableOnPlayStoreInstalls` is set it does nothing on a Play Store
install, or while the device has not said where the app was installed from: it
returns `false` and sends nothing (see
[Leaving Play Store installs to the store](#leaving-play-store-installs-to-the-store)).

```dart
final installed = await CodePush.checkAndInstall(
  serverUrl: 'https://your-server.com',
  appId: 'your-app-id',
  releaseVersion: '1.0.0+1',
  channel: 'production',
  onUpdateReady: () {
    // Prompt user to restart.
  },
);
```

On iOS, the first patch of an app run is loaded live without a restart. A
patch that arrives later in the same run — while one is running, or after one
failed to load — is saved for the next launch, and `onUpdateReady` is called
for it. On Android and desktop, `onUpdateReady` is called for every patch, so
you can prompt the user to restart.

`onUpdateReady` can also fire on a `false` return: when a patch installed
earlier in this app run still awaits its restart, the first call (per `init`
session) that passes a callback and finds it already installed is told an
update awaits — so a session that starts after the install still gets the
prompt. One announcement per session; widgets with several listeners
should observe `CodePush.status` / `CodePush.moduleResult` instead.

If the server reports that this device checked too recently, or the request is
refused with a 429, the call returns `false` with a `Rate limited` status
(`Rate limited (429)` for the refusal). That is not "no update". When the app has
not had the server's answer for this configuration since it was started --
typically on the first check after the app was reopened -- a running session
(`CodePush.init` or the overlay) repeats the check automatically once the wait
the server asked for has passed, and the status reads
`Rate limited — retrying in 600s`. While that repeat is pending, a declined
check about the same configuration that does not change when it is due ends in
`— retry pending` instead (`Rate limited — retry pending`, or
`Rate limited (429) — retry pending` for a refusal). When the app already has
that answer, the
check simply came too soon: nothing is scheduled, and the session asks again at
its next regular check. This holds across sessions: for an overlay that is
mounted again a moment after the answer, the first check is told to wait and no
repeat is scheduled. A check that reached the server and came back with an
error, or not at all, leaves the app without the latest answer -- the server
may have given one -- so the repeat is scheduled then too.

### `CodePush.checkForUpdate()`

> **Deprecated.** This call does not contact the update server, and on the
> engines available today it reports no update whether or not the server has a
> patch for your app. On an engine without code push it throws;
> `CodePush.hasCodePushEngine` tells you which engine the app runs on without
> throwing. Use `CodePush.init` or `CodePushOverlay`, or call
> `CodePush.checkAndInstall()` yourself. See
> [Deprecated calls](#deprecated-calls).

Asks the engine whether an update is available, without downloading.

```dart
final UpdateInfo info = await CodePush.checkForUpdate();
if (info.isUpdateAvailable) {
  print('Patch ${info.patchVersion} available (${info.downloadSize} bytes)');
}
```

### `CodePush.installPatch()`

Installs a patch from raw bytes. Use this when you download the patch yourself
(for example, via your own HTTP client).

```dart
final Uint8List patchBytes = await myHttpClient.downloadPatch(url);
await CodePush.installPatch(patchBytes);
```

The engine verifies patch integrity (SHA-256 hash, optional RSA signature)
before installing. The patch takes effect on the next cold restart.

Once `disableOnPlayStoreInstalls` is set, this call installs nothing on a Play
Store install, or while the device has not said where the app was installed
from: it throws a `CodePushException` (see
[Leaving Play Store installs to the store](#leaving-play-store-installs-to-the-store)).

### `CodePush.rollback()`

Rolls back to the base release by removing the active patch. Takes effect on
next cold restart.

```dart
await CodePush.rollback();
```

### `CodePush.restart()`

Triggers a cold restart of the app. On next launch, the engine loads the
installed patch.

```dart
CodePush.restart();
```

### `CodePush.isPatched`

Returns whether the app is currently running with a code push patch. Note this
reads the engine channel, which is disabled on **iOS** — it always returns
`false` on iOS even while a patch is active. For an iOS patch signal, use
`CodePush.moduleResult` (see below).

```dart
final bool patched = await CodePush.isPatched;
```

### `CodePush.currentPatch`

Returns information about the currently installed patch, or `null` if none
is active.

```dart
final PatchInfo? patch = await CodePush.currentPatch;
if (patch != null) {
  print('Version: ${patch.version}');
  print('Installed at: ${patch.installedAt}');
}
```

### `CodePush.releaseVersion`

Returns the release version string for this app build.

```dart
final String version = await CodePush.releaseVersion;
```

### `CodePush.status`

A `ValueNotifier<String>` that broadcasts what code push is currently doing —
for debug UIs and logging. Each step overwrites it, so it is a **transition**
signal, not a level you can poll.

```dart
CodePush.status.addListener(() {
  print('Code push status: ${CodePush.status.value}');
});
```

Values include: `init`, `Checking server...`, `Downloading patch...`,
`Patch active`, `No update (204)`, `Restart to apply`,
`A check is already running`, `Rate limited`,
`Rate limited — retrying in 600s`, `Rate limited — retry pending`,
`Rate limited (429)`, `OTA off (store-installed build)`,
`OTA off (install source unknown)`, `Check superseded by a newer init`, etc.

The patch-loaded value is exported as `CodePush.statusPatchActive` — compare
against that constant rather than against a copy of the string.

One ordering guarantee holds across those transitions: when `checkAndInstall`
returns `false`, the reason is that check's **final** `status` write, so
reading the value immediately after the `await` reliably explains the result.
A concurrent (losing) call stamps `A check is already running` without
disturbing the active check's terminal message. The guarantee is about which
transition a check ends on — the value still does not stay put afterwards.
The one exception is the iOS post-download load path, where the guard is
released before the load completes: its writes are best-effort ordering,
and a concurrent full check may overwrite them.

Don't use this as an app-facing "a patch loaded" signal. `CodePushOverlay`
latches the `Patch active` edge internally, but on that transition it re-keys
its child subtree, disposing any latch a widget under it holds — and the edge
never returns. For an app-facing iOS signal use `CodePush.moduleResult` (a
level, which survives the re-key), below.

### `CodePush.moduleResult`

A `ValueNotifier<Object?>` that holds the result from the last loaded bytecode
module — **the app-facing iOS patch signal**. It is a level (unlike the
`status` edge and `isPatched`, which reads `false` on iOS), so it survives the
overlay re-keying its subtree when a patch loads. Listen with a
`ValueListenableBuilder<Object?>` to drive OTA UI without a restart.

Caveat: it reads `null` in two cases — a patch that loaded with no return value
(a pure code patch), and after a revert to baseline (a deliberate rollback or
an automatic post-failure revert, while the module stays resident). So it
signals *content*, not merely that a patch is active.

```dart
ValueListenableBuilder<Object?>(
  valueListenable: CodePush.moduleResult,
  builder: (context, result, _) {
    if (result is Map<String, dynamic>) {
      // Use the patch data to update your UI.
    }
    return const SizedBox.shrink();
  },
);
```

### Deprecated calls

These calls are deprecated. They are still there, and behave as they did, so
that existing code keeps compiling -- but on the engines available today none
of them delivers an update.

| Call | What it does on current engines | Use instead |
|------|---------------------------------|-------------|
| `CodePush.checkForUpdate()` | Reports no update: it does not contact the update server. Throws on an engine without code push. | `CodePush.init`, `CodePushOverlay`, or `CodePush.checkAndInstall()` |
| `CodePush.checkForUpdatePeriodically()` | Never calls its callback: it is built on `checkForUpdate()`. | `CodePush.init` (its `interval`) or `CodePushOverlay` |
| `CodePush.downloadAndApply()` | Throws: it does not download a patch. | `CodePush.init`, `CodePushOverlay`, or `CodePush.checkAndInstall()` |
| `CodePush.patchCount` | Never returns a value: it throws. | No replacement |
| `CodePush.cleanupOldPatches()` | Never returns a value: it throws. | No replacement |

There is no check-only call: `CodePush.checkAndInstall()` asks the update
server and, when a patch is offered, downloads and installs it.

## Widgets

### `CodePushOverlay`

The recommended way to integrate code push. Wraps your app widget, manages
the full update lifecycle, and shows a restart banner when an update is ready.

```dart
CodePushOverlay(
  config: CodePushConfig(...),
  child: MyApp(),
  showDebugBar: false,       // optional, shows status bar at top
  bannerBuilder: (context, onRestart, onDismiss) {
    // optional, return a custom banner widget — must return a widget;
    // return const SizedBox.shrink() to show nothing. The builder call
    // itself is the "patch ready" signal, but it runs during build and
    // may run many times — no side effects here. To drive your own UI,
    // return your own widget and wire the handed onRestart/onDismiss to
    // your UI's actions from its initState or a post-frame callback
    // (onRestart hard-restarts the process, so gate it behind a user tap).
    return MyCustomBanner(onRestart: onRestart, onDismiss: onDismiss);
  },
)
```

The builder is the "patch ready" signal on the **Android/desktop** path. On
**iOS** the first patch of an app run is applied to the running VM without a
restart, so the builder is not invoked for it — on iOS the banner appears only
when a patch arrives later in the same run (while one is loaded, or after one
failed to load), or when a resident patch is re-offered after a rollback
reverted the app-facing content. For an app-facing iOS patch signal, listen to
`CodePush.moduleResult` (a level — it
survives the overlay re-keying its subtree when a patch loads; `null` for a
patch with no return value and after a revert to baseline, so it signals
content, not merely "a patch is active"). Don't latch on `CodePush.status` from a widget under the overlay
(`Patch active` is a fleeting edge and the re-key disposes the latch), and
don't use `CodePush.isPatched` — on iOS it always reads `false`.

The builder runs during `build` and may run many times, so keep side effects
out of it: calling `onDismiss` from inside the builder does nothing useful (the
banner lingers until the next rebuild), and `showDialog`/navigation throw
(calling `onDismiss` from a user action in your returned widget does hide the
banner). When the overlay wraps your `MaterialApp` (as above), the builder's
context has no `Navigator`/`Overlay` ancestor — drive dialogs and routes from a
`navigatorKey` on your `MaterialApp` (or a context inside the app), not the
builder's context.

Note: `CodePushOverlay` calls `CodePush.init` itself in its `initState`, so
passing `config:` to the overlay is all the setup an app needs. Calling
`CodePush.init(...)` in `main()` as well is supported: the overlay takes over
from that session — including, when both use the same configuration, a check
it still has in flight — and the banner appears for the patch that check
installs. An `onUpdateReady` passed to that `init` is called only for an
install that completes before the overlay mounts; from then on the banner is
the prompt, so show your own from `bannerBuilder`.

Mount one `CodePushOverlay`, at the root of the app. Each overlay starts the
update cycle when it mounts and ends it when it unmounts, so of two mounted at
the same time -- one per route, say -- the one that stays is left without its
periodic checks once the other goes.

To run the update cycle without the overlay, call `CodePush.init` and prompt
for the restart from its `onUpdateReady`. `CodePush.checkAndInstall` adds one
check on top of either; on its own it does not start the cycle.

### `CodePushConfig`

Configuration object for `CodePushOverlay`.

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `serverUrl` | `String` | required | Your code push server URL |
| `appId` | `String` | required | Your app's identifier |
| `releaseVersion` | `String` | required | The current release version (e.g. `1.0.0+1`) |
| `checkInterval` | `Duration` | 4 hours | How often to check for updates |
| `channel` | `String` | `production` | The update channel |
| `disableOnPlayStoreInstalls` | `bool` | `false` | When true, over-the-air updates are off on devices where the app was installed from the Play Store: nothing is checked, installed or sent, also not by your own `CodePush.checkAndInstall` and `CodePush.installPatch` calls. Other install channels keep code push. Updates are also off until the device has said where the app was installed from -- on a device that never answers, for as long as the setting is on. Once set, it holds until the app is restarted. |

### `CodePushPatchBuilder`

A widget that rebuilds when a bytecode module result becomes available. Use
this to apply OTA patches to specific parts of your UI.

```dart
CodePushPatchBuilder(
  patchKey: 'promo_banner',
  builder: (context, patchData, child) {
    if (patchData == null) return child!;
    return Text(patchData);
  },
  child: Text('Default content'),
)
```

Only *string* module results reach the builder — a `Map`/`List` payload (the
common iOS shape) yields the baseline branch (`patchData == null`). If
`patchKey` is provided, the builder only receives data from string results
that start with that key (e.g. `promo_banner:Hello World` passes
`Hello World` to the builder). If `patchKey` is null, every non-empty string
result is passed through as-is (an empty string yields the baseline branch).

## Models

### `UpdateInfo`

Returned by the deprecated `CodePush.checkForUpdate()`.

| Field | Type | Description |
|-------|------|-------------|
| `isUpdateAvailable` | `bool` | Whether an update is available |
| `patchVersion` | `String?` | Version string of the available patch |
| `downloadSize` | `int?` | Size of the patch in bytes |

### `PatchInfo`

| Field | Type | Description |
|-------|------|-------------|
| `version` | `String` | Patch version string |
| `installedAt` | `DateTime` | When the patch was installed |

### `CodePushException`

Thrown when a code push operation fails. Contains a `message` field describing
the error.

## Crash Protection

Code push includes automatic crash protection to prevent a bad patch from
bricking your app. Here is how it works:

1. **Boot counter** -- Each time the app starts with an active patch, a boot
   counter is incremented.
2. **Grace period** -- After 10 seconds of successful execution, the launch is
   marked as successful and the boot counter resets to zero.
3. **Auto-rollback** -- If the app fails to survive the grace period 3 times
   in a row, the patch is automatically removed on the next launch, reverting
   the app to its base release.

This works on all platforms and needs no configuration, but it is part of the
update cycle: it runs when your app uses `CodePushOverlay` or calls
`CodePush.init`.

An app that does neither -- one that only calls `CodePush.checkAndInstall`,
for example -- is not covered. No launch is ever marked as successful, so the
rule above counts every launch as a failed one: on Android and desktop a patch
is removed after three launches even when it is healthy. On iOS launches are
not counted at all, a patch runs only in the launch that downloaded it, and
one that was saved for the next launch does not run at all.

## Security

Every patch is verified before installation:

### SHA-256 hash verification (always on)

The engine computes a SHA-256 hash of every downloaded patch and verifies it
against the expected hash. Tampered or corrupted patches are rejected.

### RSA signature verification (optional)

For additional security, you can configure RSA signature verification. When
enabled, the engine verifies that each patch was signed with your private key
before installing it.

**iOS** -- Add your RSA public key to `Info.plist`:

```xml
<key>FLTCodePushPublicKey</key>
<string>-----BEGIN PUBLIC KEY-----
MIIBIjANBgkqhki...your key here...
-----END PUBLIC KEY-----</string>
```

**Android** -- Add your RSA public key to `codepush.yaml` in your project root:

```yaml
public_key: |
  -----BEGIN PUBLIC KEY-----
  MIIBIjANBgkqhki...your key here...
  -----END PUBLIC KEY-----
```

When a public key is configured, patches without a valid signature are rejected.
When no public key is configured, signature verification is skipped (SHA-256
hash verification still applies).

## iOS privacy manifest

The iOS plugin ships a privacy manifest (`PrivacyInfo.xcprivacy`). Xcode
includes it when it generates the privacy report for an archive of your app
(Organizer → *Generate Privacy Report*). It declares:

- **Required-reason API** -- file timestamps, reason `C617.1`. At launch the
  plugin reads the modification dates of three files in the app's own
  containers -- two in the app bundle, and a downloaded patch in the app's
  Documents directory -- to tell whether the patch predates the installed
  build.
- **Tracking** -- none, and no tracking domains.
- **Data collected**, declared as not linked to the user and not used for
  tracking:
  - *Device ID* -- a random identifier, created once per installation and sent
    with update checks (purposes: app functionality, analytics).
  - *Other diagnostic data* -- reports about a patch that failed to load, did
    not match the app, or was removed (purpose: app functionality).

The manifest describes this SDK only. Combine it with what your own code and
your other SDKs collect when you fill in your app's privacy details in App
Store Connect.

If your app links its pods statically (`use_frameworks! :linkage => :static`,
or no `use_frameworks!`), the plugin's code is linked into your app's own
executable, and App Store Connect may not match it to the plugin's manifest.
In that case, or whenever an upload still reports the file-timestamp category
for your app, add `NSPrivacyAccessedAPICategoryFileTimestamp` with reason
`C617.1` to your app's own `PrivacyInfo.xcprivacy`. If your app already
declares it, leave it in place.

## Platform Behavior

| Platform | Patch Type | Restart Required | Live Reload |
|----------|------------|------------------|-------------|
| iOS      | Bytecode   | No (data modules)| Yes         |
| Android  | ELF        | Yes              | No          |
| Desktop  | ELF        | Yes              | No          |

- **iOS**: Bytecode patches are loaded as data modules at runtime. The app does
  not need to restart for the first patch of a run; one that arrives later in
  the same run applies at the next launch. Listen to `CodePush.moduleResult`
  for any patch payload; `CodePushPatchBuilder` is a convenience wrapper for
  *string* payloads only.
- **Android and Desktop**: ELF patches are written to disk and loaded by the
  engine on the next cold restart. The `onUpdateReady` callback (or the overlay
  banner) lets you prompt the user to restart.

## Typical Workflow

```
1. fcp codepush login                                        # one-time auth
2. fcp codepush setup                                        # download engine artifacts
3. fcp codepush init                                         # register app on server
4. fcp codepush release --build --platform apk               # upload baseline
5. # ... make code changes ...
6. fcp codepush patch --build --platform apk --release-id <id>  # upload patch
7. App detects update, downloads, installs, and restarts (or live-loads on iOS)
```

## License

BSD 3-Clause. See [LICENSE](LICENSE) for details.
