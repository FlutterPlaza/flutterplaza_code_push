import 'dart:async' show Completer, Timer, TimeoutException, unawaited;
import 'dart:convert' show base64Encode, jsonDecode, jsonEncode, utf8;
import 'dart:io'
    show
        Directory,
        File,
        FileMode,
        HttpClient,
        HttpClientResponse,
        HttpHeaders,
        HttpStatus,
        Platform,
        exit;
import 'dart:math' show Random;

import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'models.dart';

/// The platform channel used to communicate with the code push engine.
const MethodChannel _channel = MethodChannel(
  'flutter/codepush',
  JSONMethodCodec(),
);

/// Channel for the SDK's own native plugin (reads Info.plist, etc.).
const MethodChannel _pluginChannel = MethodChannel('flutterplaza_code_push');

/// Outcome of the iOS loaded-session offer decision — see
/// [CodePush.debugDecideLoadedSessionOffer]. Only produced by
/// test-visible methods; not part of the supported runtime API.
@visibleForTesting
enum IosLoadedSessionDecision {
  /// The offer is already persisted on disk: nothing to write.
  skipAlreadyInstalled,

  /// The container fails the format check: refuse to overwrite the
  /// working patch.
  rejectMalformed,

  /// Persist, but the offer IS the running module (the server withdrew
  /// a pending update): no restart banner, no callback.
  persistSilently,

  /// Persist a genuinely new patch and surface restart-to-apply.
  persistAndRestart,
}

/// Outcome of the iOS cold-start reload gate — see
/// [CodePush.debugDecideReloadGate]. Only produced by
/// test-visible methods; not part of the supported runtime API.
@visibleForTesting
enum IosReloadGateDecision {
  /// The on-disk patch may be fed to the runtime.
  load,

  /// The patch records a different engine ABI than the live probe:
  /// loading risks a VM abort. Skip, release the strike, keep baseline.
  skipIncompatibleAbi,

  /// The on-disk bytes don't match the recorded hash: corruption, not a
  /// bad patch. Delete WITHOUT quarantining so re-download can heal.
  dropCorrupt,
}

/// Service for managing over-the-air code push updates.
///
/// Provides both low-level methods (check, install, rollback) and a
/// high-level [init] method that handles the entire update lifecycle
/// automatically.
///
/// ## Quick start
///
/// ```dart
/// // In your app's root widget:
/// CodePush.init(
///   serverUrl: 'https://api.codepush.flutterplaza.com',
///   appId: 'your-app-id',
///   releaseVersion: '1.0.0+1',
/// );
/// ```
///
/// Or wrap your app with [CodePushOverlay] for the update-ready banner:
///
/// ```dart
/// CodePushOverlay(
///   config: CodePushConfig(
///     serverUrl: 'https://api.codepush.flutterplaza.com',
///     appId: 'your-app-id',
///     releaseVersion: '1.0.0+1',
///   ),
///   child: MyApp(),
/// )
/// ```
abstract final class CodePush {
  /// Default code push server URL. Apps that target the FlutterPlaza
  /// production service can omit `serverUrl` in [init] and
  /// [CodePushConfig] and this constant will be used.
  static const String defaultServerUrl =
      'https://api.codepush.flutterplaza.com';

  /// The config passed to the most recent [init] call, if any.
  ///
  /// [CodePushOverlay] reads this as a fallback when its own `config`
  /// parameter is omitted, so callers that run `CodePush.init(...)` at
  /// the top of `main()` don't have to repeat the same config in their
  /// `CodePushOverlay(...)` wrapper.
  static CodePushConfig? lastConfig;

  static Timer? _timer;
  static Timer? _launchTimer;

  /// The one pending retry of a check the server rate-limited (see
  /// [_scheduleRateLimitRetry]). It belongs to the live session: [init]
  /// and [dispose] cancel it, and so does the server's answer to a
  /// check about that session's target.
  static Timer? _rateLimitRetryTimer;

  /// The configuration the server's latest answer was about — an
  /// offer, or "nothing for you" — when this run of the app read that
  /// answer and saw it through. Null when there is none, or when the
  /// latest one came to nothing: it was dropped with its check, the
  /// patch it offered was not fetched, or a later check reached the
  /// server and was left without its reply.
  ///
  /// It tells a check that came too soon from one that is still owed
  /// an answer. The server answers a device only so often, and a check
  /// it declines is too soon after its latest answer. If that answer
  /// was to the very same question and the app has it, there is
  /// nothing to ask again; otherwise the check is repeated once the
  /// wait is over (see [_scheduleRateLimitRetry]). It outlives sessions
  /// on purpose — a session that starts a moment after the answer asks
  /// the same question, and has it.
  static _UpdateTarget? _settledTarget;

  /// Bumped by every [init] and [dispose]; async init work checks it
  /// after each await so a stale closure can't start timers for a
  /// session that was disposed or re-initialized mid-flight.
  ///
  /// The value [init] bumps it to also names the session it starts: that
  /// is the token [_disposeSession] compares, so an owner can end the
  /// session it started without ending a later one.
  static int _initEpoch = 0;

  /// The session started by the most recent [init], whether or not it
  /// is still running; null until the first one. Kept after [dispose]
  /// because what a check still in flight may do depends on the last
  /// session to start, not only on one that is live (see
  /// [_isSuperseded]).
  static _UpdateSession? _latestSession;

  /// The running session: [_latestSession] until [dispose] or the next
  /// [init] moves [_initEpoch] on. Timers and `onUpdateReady` callbacks
  /// belong to this session and to no other.
  static _UpdateSession? get _liveSession {
    final session = _latestSession;
    return session != null && session.epoch == _initEpoch ? session : null;
  }

  /// [_liveSession] once its update flow is running. Null while the
  /// session is still finding out whether this is a store install whose
  /// updates the app has left to the store, and for good when it is one.
  /// When the device does not say in time, the flow starts all the
  /// same, and its checks wait for the answer (see
  /// [_storeOptOutKeepsUpdatesOff]).
  static _UpdateSession? get _activeSession {
    final session = _liveSession;
    return session != null && session.flowStarted ? session : null;
  }

  /// What [status] reads while the store-install opt-out keeps updates
  /// off: on an install from the store, and — until the device has said
  /// where the app was installed from — on one that may be.
  static const String _statusStoreInstallOff =
      'OTA off (store-installed build)';
  static const String _statusInstallSourceUnknown =
      'OTA off (install source unknown)';

  /// [status] for an install the opt-out keeps updates off for: the
  /// store's, or one the device has not placed yet.
  static String get _keptOffStatus => _fromPlayStore == true
      ? _statusStoreInstallOff
      : _statusInstallSourceUnknown;

  /// Whether the app has said to leave updates to the store on store
  /// installs: an [init] in this run of the app set
  /// `disableOnPlayStoreInstalls`.
  ///
  /// Once said, it stands until the app is restarted. A later [init]
  /// that leaves the option out does not take it back, and neither does
  /// [dispose]: it holds for every check from then on — a session's
  /// own, the overlay's, a retry, one made by hand. An app that has set
  /// the option nowhere in this run has said nothing, and its checks
  /// are not held back.
  static bool _storeOptOutDeclared = false;

  /// Whether a patch has been taken off this install, or looked for,
  /// since the device said that it is a store install (see
  /// [_removePatchKeptOff]).
  static bool _storeOptOutRemovalMade = false;

  /// Whether a caller has gone on, with the option set, without the
  /// device's word on where the app was installed from: a session that
  /// started, a check that was not made, an install that was refused
  /// (set in [_installSourceAnswer]). What that left undone is done when
  /// the answer comes (see [_installSourceKnown]).
  static bool _installSourceOverdue = false;

  /// Whether the opt-out holds this install back right now: it is
  /// declared, and the device has not said that the app was installed
  /// from anywhere but the store. Unlike [_storeOptOutKeepsUpdatesOff]
  /// this never waits — it is for code that must not send or announce
  /// anything in the meantime, not for a check about to go out.
  static bool get _storeOptOutHoldsBack =>
      _storeOptOutDeclared && _fromPlayStore != false;

  /// Whether the opt-out, which is declared (see
  /// [_storeOptOutDeclared]), keeps updates off for this install. Asked
  /// only when it is declared, so that a check made without the option
  /// waits on nothing here.
  ///
  /// It does on an install from the store — and on one the device has
  /// not placed: while the device has not said where the app was
  /// installed from, the install may be the store's, so nothing goes
  /// out and nothing is installed. The caller waits for the answer
  /// first, for a bounded time (see [_installSourceAnswer]): a check
  /// must not go out on a store install, and must not be thrown away on
  /// any other. When no answer comes in that time the caller stops; the
  /// next one asks again.
  ///
  /// On a store install nothing may stay installed. A session that
  /// starts once the option is set removes what it finds — if the
  /// device has answered by then. When it has not, the first caller
  /// here to learn the answer removes what is there, and so does the
  /// answer itself when it comes after a caller has given up on it (see
  /// [_installSourceKnown]). Until then a patch that was installed
  /// before the device was asked is left alone: on an install from
  /// anywhere else it is that app's update, and stays.
  ///
  /// [forCheck] is what a check asks about, for a caller that is one: a
  /// check stopped for want of an answer is made again for the session
  /// it would have served, once the answer is in (see
  /// [_UpdateSession.checkHeld]). [installLanded] is for the caller
  /// whose own install has just gone in: whichever of the two keeps
  /// updates off, that patch is taken out again.
  static Future<bool> _storeOptOutKeepsUpdatesOff({
    _UpdateTarget? forCheck,
    bool installLanded = false,
  }) async {
    final fromPlayStore = await _installSourceAnswer();
    // The session this check is made for, if there is one. It need not
    // have started its update flow yet: it may be waiting for the same
    // answer, and take this check for its own when it does start.
    final session = _liveSession;
    final served =
        session != null && session.target == forCheck ? session : null;
    if (fromPlayStore == false) {
      // This check is being made: nothing is left over for the session.
      served?.checkHeld = false;
      return false;
    }
    if (fromPlayStore == null) {
      served?.checkHeld = true;
      if (installLanded) await _removePatchKeptOff();
      return true;
    }
    if (installLanded || !_storeOptOutRemovalMade) {
      await _removePatchKeptOff();
    }
    return true;
  }

  /// The removal [_removePatchKeptOff] is making, while it makes one.
  static Future<void>? _keptOffRemoval;

  /// Takes the patch off an install the opt-out keeps updates off for —
  /// one installed on an earlier launch, or in this one — and says so
  /// in [status]. With nothing to remove, [status] is not touched.
  ///
  /// The engine leaves a marker for every patch it takes off, and the
  /// next start of the update flow reports what it finds there (see
  /// [_reportPendingNativeRollback]). This removal is the app's own
  /// choice, not a patch that failed: nothing is reported for it, and
  /// no patch is marked as rolled back for it.
  ///
  /// On an install from the store no marker stays at all, whoever left
  /// it: nothing is reported from there, in this run of the app or in a
  /// later one. While the device has not said where the app was
  /// installed from, a marker that was there before this removal is put
  /// back, so that its report is still made if this turns out not to be
  /// a store install.
  static Future<void> _removePatchKeptOff() {
    // On a store install this is the look for a patch that later
    // callers need not repeat (see [_storeOptOutRemovalMade]).
    if (_fromPlayStore == true) _storeOptOutRemovalMade = true;
    late final Future<void> removal;
    removal = _keptOffRemoval = _removeKeptOffPatch().whenComplete(() {
      if (identical(_keptOffRemoval, removal)) _keptOffRemoval = null;
    });
    return removal;
  }

  /// One removal by [_removePatchKeptOff].
  static Future<void> _removeKeptOffPatch() async {
    final patchDir = await _getPatchDir();
    final marker =
        patchDir == null ? null : File('$patchDir/rollback_info.json');
    // The marker of an earlier removal whose report is still to be
    // made. The engine writes over its marker when it takes a patch
    // off, so that one is kept here — tied first to the patch on
    // record, which is the one it is about (see
    // [_quarantineFromBreadcrumb]).
    String? held;
    if (patchDir != null) {
      try {
        _quarantineFromBreadcrumb(patchDir);
        if (marker!.existsSync()) held = marker.readAsStringSync();
        // Nothing is to be marked for the patch this removal takes off,
        // so the record of what was installed goes with it.
        final installed = File('$patchDir/installed_patch_identity.json');
        if (installed.existsSync()) installed.deleteSync();
      } catch (_) {
        // Best-effort: what cannot be read or deleted stays as it is.
      }
    }
    var removed = false;
    try {
      // rollback() removes the patch wherever the platform keeps it —
      // and with it the restart an install was waiting for — and
      // throws when there is nothing to remove: the common, healthy
      // case, swallowed below.
      await rollback();
      removed = true;
      status.value = '$_keptOffStatus — patch removed';
    } catch (_) {
      // Nothing to remove.
    }
    if (marker == null) return;
    try {
      if (_fromPlayStore == true) {
        if (marker.existsSync()) marker.deleteSync();
      } else if (removed && marker.existsSync()) {
        // What the engine left for this removal goes, and what was
        // there before it is back.
        if (held == null) {
          marker.deleteSync();
        } else {
          marker.writeAsStringSync(held);
        }
      }
    } catch (_) {
      // Best-effort, as above.
    }
  }

  /// Leaves the reason a check stopped short as its last [status]: the
  /// store-install opt-out when [keptOffByStoreOptOut], a newer session
  /// otherwise. A status that already tells of the opt-out, for the
  /// same reason, is kept — it may also say that a patch was removed.
  static void _leaveStoppedStatus({required bool keptOffByStoreOptOut}) {
    if (!keptOffByStoreOptOut) {
      status.value = 'Check superseded by a newer init';
      return;
    }
    final off = _keptOffStatus;
    if (!status.value.startsWith(off)) status.value = off;
  }

  /// Maximum consecutive failed boots before auto-rollback.
  static const int _maxBootAttempts = 3;

  /// Seconds to wait before declaring a launch successful.
  static const int _launchGracePeriodSeconds = 10;

  /// Cached patch directory path from the engine.
  static String? _cachedPatchDir;

  /// On-disk filename of the active patch. Differs by platform so
  /// each platform's load path can find its own artifact.
  static String get _patchFilename =>
      _isIOS ? 'patch.bytecode' : 'patch.vmcode';

  /// Expected first 4 bytes of every iOS patch payload after
  /// unwrapping the on-disk header. Opaque format marker.
  static const List<int> _iosPayloadHeader = <int>[0x33, 0x43, 0x42, 0x44];

  /// Unwraps an on-disk iOS patch container and returns its payload, or
  /// `null` when the container is malformed or the payload's format
  /// marker doesn't match.
  ///
  /// Fully bounds-checked and never throws: since the reload path runs
  /// this on every launch against whatever is on disk, a truncated or
  /// garbage file must produce a clean rejection rather than an
  /// exception at startup.
  @visibleForTesting
  static Uint8List? debugExtractIosPayload(Uint8List container) {
    // The payload offset lives in a fixed-width header field; a file
    // too small to contain that field cannot be a patch.
    const offsetField = 12;
    if (container.length < offsetField + 4) return null;
    // sublistView, not buffer.asByteData(): the latter indexes the
    // UNDERLYING buffer from byte 0, so a caller passing a sub-view
    // (non-zero offsetInBytes) would silently read the wrong field.
    final payloadOffset =
        ByteData.sublistView(container).getUint32(offsetField, Endian.little);
    if (payloadOffset < offsetField + 4 || payloadOffset >= container.length) {
      return null;
    }
    final payload = container.sublist(payloadOffset);
    if (payload.length < _iosPayloadHeader.length) return null;
    for (var i = 0; i < _iosPayloadHeader.length; i++) {
      if (payload[i] != _iosPayloadHeader[i]) return null;
    }
    return payload;
  }

  /// The [status] value written when a patch is loaded and running.
  ///
  /// Every writer of that state and every reader that latches the edge —
  /// including [CodePushOverlay]'s own latch — go through this constant, so
  /// the text can never drift apart between them. Compare against it rather
  /// than against a copy of the literal.
  ///
  /// It remains a fleeting TRANSITION, not a level: see [status] for why an
  /// app-facing "a patch loaded" signal should read [moduleResult] instead.
  static const String statusPatchActive = 'Patch active';

  /// The [status] value written when a patch has been installed and a
  /// restart will apply it. Named so the overlay (and apps) can latch
  /// the RESTART-PENDING edge from [status] instead of depending on a
  /// [checkAndInstall] callback — the callback announcement is a
  /// one-token-per-session signal that whichever caller installs first
  /// consumes, while every listener sees this status edge.
  static const String statusRestartToApply = 'Restart to apply';

  /// Status notifier — the current code-push state as a short string, for debug
  /// UIs and logging. Each step OVERWRITES it (e.g. [statusPatchActive] becomes
  /// `'Patch already installed'` at the next check, and again on every resume),
  /// so it is a fleeting TRANSITION, not a level you can poll.
  ///
  /// One ordering guarantee holds across those transitions: when
  /// [checkAndInstall] returns `false`, its reason was that check's final
  /// write, so reading the value right after the `await` is reliable — the
  /// guarantee is about WHICH transition a check ends on, not about the
  /// value staying put afterwards.
  ///
  /// Do NOT use it as an app-facing "a patch loaded" signal. [CodePushOverlay]
  /// latches the [statusPatchActive] edge internally, but on that same
  /// transition it re-keys its child subtree — disposing any latch a widget
  /// under it holds — and the edge never returns. For an app-facing iOS
  /// signal use [moduleResult] (a level, so it survives the re-key).
  static final ValueNotifier<String> status = ValueNotifier('init');

  /// The result from the last loaded module — the app-facing iOS patch signal.
  ///
  /// On iOS, bytecode modules return a JSON string which is auto-parsed into a
  /// `Map<String, dynamic>` (or `List`) before it reaches here. Listen with a
  /// `ValueListenableBuilder<Object?>` to drive OTA UI: unlike [status] (a
  /// fleeting edge) and [isPatched] (always `false` on iOS), this is a LEVEL,
  /// so it survives [CodePushOverlay] re-keying its subtree when a patch loads.
  /// Caveat: it reads `null` in two cases — a patch that loaded with no return
  /// value (a pure code patch), and after a revert to baseline (a deliberate
  /// [rollback], or an automatic revert after a failed patch), which clears it.
  /// So it signals *content*, not merely that some patch is active.
  /// ([CodePushPatchBuilder] is a convenience for string patches addressed by a
  /// `key:` prefix — not the auto-parsed value here.)
  static final ValueNotifier<Object?> moduleResult = ValueNotifier(null);
  static bool _moduleLoaded = false;

  /// True once this run of the app has handed a patch to the runtime
  /// (iOS) — whether that load then worked, failed, or has not ended yet.
  ///
  /// A run of the app gets one load. A patch that arrives after it is
  /// saved and applied at the next launch, never loaded into this run as
  /// well. After a load that worked, the module that is resident already
  /// rules a second one out. After one that failed the rule matters as
  /// much: a runtime that has turned one patch down may turn down
  /// whatever it is handed next until the app restarts, and from here
  /// that cannot be told from a bad patch — a healthy one would be
  /// removed and marked as rolled back. Never cleared: only a restart
  /// starts a new run.
  static bool _loadAttemptedThisRun = false;

  /// Whether this run's one load has been used. A loaded module counts on
  /// its own account: in a real run the two always agree, and a test can
  /// set the one without the other.
  static bool get _loadSpent => _moduleLoaded || _loadAttemptedThisRun;

  /// Completes when the load this run asked the runtime for has been
  /// dealt with: the module is active, or the patch that failed has been
  /// taken care of. Null until the runtime is asked. A session that
  /// starts while the load is still out waits for this before it goes on
  /// (see [_iosReloadInstalledPatch]).
  static Completer<void>? _loadEnded;

  /// Test-only: stands in for the runtime's load call in host unit tests,
  /// where there is no runtime to load a patch. It is handed the payload
  /// the runtime would have been handed, and what it returns or throws is
  /// taken as the runtime's answer.
  ///
  /// Setting it has an effect only where assertions run (debug builds and
  /// tests). In a release build the assignment is ignored and the
  /// runtime's own load call is always used.
  @visibleForTesting
  static Future<Object?> Function(Uint8List payload)?
      get debugLoadModuleOverride => _debugLoadModuleOverride;

  @visibleForTesting
  static set debugLoadModuleOverride(
    Future<Object?> Function(Uint8List payload)? value,
  ) {
    assert(() {
      _debugLoadModuleOverride = value;
      return true;
    }());
  }

  static Future<Object?> Function(Uint8List payload)? _debugLoadModuleOverride;

  /// Identity of the module that is loaded in THIS VM right now (iOS).
  /// Distinct from `patch_info.json`, which describes the patch
  /// persisted on disk — after a pending update is persisted, the two
  /// deliberately differ until the next cold start.
  static String? _loadedPatchId;
  static String? _loadedPatchHash;

  /// True after a rollback nulled [moduleResult] while the module stayed
  /// resident: the app shows baseline content although patched code is
  /// loaded, so a disk re-persist of that patch is NOT restart-neutral.
  static bool _contentRevertedThisSession = false;

  /// Once-per-process latch for the incompatible-reload telemetry —
  /// repeated init() calls re-enter the reload and must not re-POST a
  /// DELIVERED report. Cleared again on transport failure so devices
  /// that boot offline retry on a later re-init.
  static bool _reportedIncompatibleReload = false;

  /// Fires the incompatible-reload stranding report. Latched per
  /// process on DELIVERY: set optimistically (no duplicate in-flight
  /// posts), cleared again if the POST never completed an HTTP round
  /// trip (device offline at boot) so a later re-init retries. One
  /// delivered report per process is exactly sufficient — an engine
  /// ABI cannot change within a running process.
  static Future<void> _reportIncompatibleReload({
    required String serverUrl,
    required String appId,
    required String? patchId,
    required String? storedAbi,
    required String? liveAbi,
  }) async {
    if (_reportedIncompatibleReload) return;
    _reportedIncompatibleReload = true;
    final delivered = await _reportIncompatibleBaseline(
      serverUrl: serverUrl,
      appId: appId,
      patchId: patchId,
      kind: 'incompatible_reload',
      reason: 'Installed patch was built for a different engine '
          'ABI; reload skipped, baseline running',
      expectedFingerprint: storedAbi,
      actualFingerprint: liveAbi,
    );
    if (!delivered) _reportedIncompatibleReload = false;
  }

  /// Test-only wrapper over [_reportIncompatibleReload] — the
  /// production trigger is the private method (reload path); this seam
  /// exists so the payload and latch semantics are assertable on host.
  @visibleForTesting
  static Future<void> debugReportIncompatibleReload({
    required String serverUrl,
    required String appId,
    required String? patchId,
    required String? storedAbi,
    required String? liveAbi,
  }) =>
      _reportIncompatibleReload(
        serverUrl: serverUrl,
        appId: appId,
        patchId: patchId,
        storedAbi: storedAbi,
        liveAbi: liveAbi,
      );

  /// Test-only: clears the incompatible-reload latch.
  @visibleForTesting
  static void debugResetIncompatibleReloadLatch() {
    _reportedIncompatibleReload = false;
  }

  /// Initializes automatic code push update checking with crash protection.
  ///
  /// Call this once in your app's startup. It will:
  /// 1. Run crash protection checks (auto-rollback if needed)
  /// 2. Check for updates immediately
  /// 3. Check periodically at the given [interval]
  /// 4. Report launch success after [_launchGracePeriodSeconds]
  ///
  /// The check when the app returns from the background is made by
  /// [CodePushOverlay]. An app that calls [init] without the overlay
  /// can make it by calling [checkAndInstall] from its own lifecycle
  /// observer.
  ///
  /// When a patch is installed, [onUpdateReady] is called so you can
  /// prompt the user to restart.
  ///
  /// Calling [init] again starts a new session in place of the current
  /// one: the earlier session's periodic check stops and its
  /// [onUpdateReady] is not called again. A check that is already in
  /// flight carries on for the new session when both use the same
  /// server, app, release version and channel, unless
  /// [disableOnPlayStoreInstalls] keeps updates off for the new one;
  /// with a different configuration it is abandoned and the new
  /// session runs its own.
  ///
  /// With [disableOnPlayStoreInstalls], a build installed from the Play
  /// Store is updated through the store only. No update check is made
  /// on it — not by this session, not by [CodePushOverlay] when the app
  /// returns from the background, not by a [checkAndInstall] call of
  /// your own — so no patch is downloaded or installed, [installPatch]
  /// refuses the patch it is given, a patch installed earlier is
  /// removed, and nothing is sent to the update server: a patch that
  /// crash protection removed on an earlier launch is not reported from
  /// such a build either. [status] starts with
  /// `'OTA off (store-installed build)'`.
  ///
  /// Builds installed any other way keep their updates, once the device
  /// has said so. The SDK asks the device where the app was installed
  /// from, and until it answers updates stay off: nothing is checked,
  /// installed or sent, and when a check comes due [status] starts with
  /// `'OTA off (install source unknown)'`. A patch installed earlier is
  /// left in place meanwhile, and keeps running — on a Play Store
  /// install too, until the device has answered. The report of a patch
  /// that crash protection removed is held back, and is sent once the
  /// device says that this is not a Play Store install. The answer
  /// normally comes at once; a build whose device never answers gets no
  /// updates for as long as the option is set.
  ///
  /// Once set, the option holds until the app is restarted: a later
  /// [init] or [CodePushOverlay] that leaves it out does not turn
  /// updates back on, and neither does [dispose].
  static void init({
    String serverUrl = defaultServerUrl,
    required String appId,
    required String releaseVersion,
    Duration interval = const Duration(hours: 4),
    String channel = 'production',
    VoidCallback? onUpdateReady,
    bool disableOnPlayStoreInstalls = false,
  }) {
    _startSession(
      serverUrl: serverUrl,
      appId: appId,
      releaseVersion: releaseVersion,
      interval: interval,
      channel: channel,
      onUpdateReady: onUpdateReady,
      disableOnPlayStoreInstalls: disableOnPlayStoreInstalls,
    );
  }

  /// [init], returning the token that names the session it starts. An
  /// owner that must end only its own session — [CodePushOverlay] does —
  /// hands the token back to [_disposeSession].
  static int _startSession({
    required String serverUrl,
    required String appId,
    required String releaseVersion,
    required Duration interval,
    required String channel,
    required VoidCallback? onUpdateReady,
    required bool disableOnPlayStoreInstalls,
  }) {
    print('[CP-INIT] CodePush.init called');
    // Store the config so `CodePushOverlay` can reuse it without
    // forcing the caller to repeat every field at the widget level.
    lastConfig = CodePushConfig(
      serverUrl: serverUrl,
      appId: appId,
      releaseVersion: releaseVersion,
      checkInterval: interval,
      channel: channel,
      disableOnPlayStoreInstalls: disableOnPlayStoreInstalls,
    );

    // NOTE: Any stale-patch cleanup from prior versions (0.1.4/0.1.5)
    // was unreachable on iOS — it ran inside `init()`, which runs
    // inside `main()`, and on the crash path `main()` never executes.
    // The 0.1.6 fix moved cleanup to native iOS `+load`
    // (FlutterplazaCodePushBootCleanup.m) which runs during dyld image
    // load, before the Flutter engine boots. See CHANGELOG.

    _timer?.cancel();
    // A retry belongs to the session that scheduled it.
    _cancelRateLimitRetry();

    final epoch = ++_initEpoch;
    final session = _UpdateSession(
      epoch: epoch,
      target: _UpdateTarget(
        serverUrl: serverUrl,
        appId: appId,
        releaseVersion: releaseVersion,
        channel: channel,
      ),
      onUpdateReady: onUpdateReady,
    );
    _latestSession = session;
    // Said once, it stands for the rest of the run (see
    // [_storeOptOutDeclared]).
    if (disableOnPlayStoreInstalls) _storeOptOutDeclared = true;
    unawaited(() async {
      // Developer-selected store-only mode: once enabled — by this
      // session or by one before it — a build installed from the Play
      // Store gets no OTA: no server checks, whoever asks for one (see
      // [checkAndInstall]), nothing sent, and any patch on the device
      // is removed so that it runs the store baseline.
      if (_storeOptOutDeclared) {
        final fromPlayStore = await _installSourceAnswer();
        // Stale-session check after EVERY await in this branch: its
        // side effects (a status, a patch deletion) are not this
        // session's to make once it was disposed or superseded while a
        // lookup was in flight.
        if (epoch != _initEpoch) return;
        if (fromPlayStore == true) {
          status.value = _statusStoreInstallOff;
          await _removePatchKeptOff();
          return;
        }
        if (fromPlayStore == null) {
          // The device has not said — no answer in time, or the
          // question failed — so this may be such a build, and updates
          // stay off for it too (see [_storeOptOutKeepsUpdatesOff]).
          // The update flow starts all the same: crash protection and
          // the launch report never leave the device, and a healthy
          // patch on a build from anywhere else must not be struck out
          // for want of them. Every check the flow makes waits for the
          // answer, and so does everything it would send.
          _leaveStoppedStatus(keptOffByStoreOptOut: true);
        }
      }
      // A dispose() or a newer init() during the await above owns the
      // session now — don't start timers for a stale one.
      if (epoch != _initEpoch) return;
      // From here on the session runs its update flow: it has checks
      // of its own, a retry when one is rate-limited, and a listener
      // for an install that lands (see [_activeSession],
      // [_announceRestartPending]).
      session.flowStarted = true;
      _startUpdateFlow(
        serverUrl: serverUrl,
        appId: appId,
        releaseVersion: releaseVersion,
        interval: interval,
        channel: channel,
        epoch: epoch,
        onUpdateReady: onUpdateReady,
      );
    }());
    return epoch;
  }

  /// Starts crash protection, the first update check, and the periodic
  /// check timer. Split out of [init] so the store-install gate can
  /// decide whether the flow starts at all.
  static void _startUpdateFlow({
    required String serverUrl,
    required String appId,
    required String releaseVersion,
    required Duration interval,
    required String channel,
    required int epoch,
    VoidCallback? onUpdateReady,
  }) {
    // Crash protection runs async because it needs the engine's patch
    // dir via platform channel. We chain the first checkAndInstall off
    // it so that, on a boot where a previously-downloaded bad patch is
    // on disk, the three-strike auto-rollback machinery has already
    // run before we download and overwrite that file with a fresh
    // (possibly equally bad) patch. Prior versions fired checkAndInstall
    // unconditionally on init which left no room for the boot counter
    // to trip — see CHANGELOG 0.1.7 for the race condition this fixes.
    _runCrashProtection().then((_) async {
      // A dispose() or a newer init() during crash protection owns the
      // session now. Without this guard the stale continuation runs the
      // whole boot sequence — iOS reload, launch timer, quarantine, and
      // a checkAndInstall carrying the SUPERSEDED serverUrl/appId — and
      // whichever chain resolves first takes the single-flight guard,
      // starving the live session's first check (#30). Same discipline
      // as init's store-install branch: re-check after EVERY await.
      if (epoch != _initEpoch) return;
      // Re-apply a patch that was installed on a previous launch. On
      // iOS the patch is loaded into the running VM rather than mapped
      // at boot by the engine, so without this the patch would only be
      // active in the session it was downloaded and every later launch
      // would silently run the baseline — including offline launches,
      // where no check can re-download it.
      //
      // Ordering is load-bearing: this runs AFTER _runCrashProtection
      // (so a crash-looping patch is rolled back before we load it
      // again) and BEFORE _startLaunchTimer (so a load that crashes or
      // hangs cannot be reported as a successful launch, leaving the
      // boot counter incremented for the next attempt).
      await _iosReloadInstalledPatch(serverUrl: serverUrl, appId: appId);
      if (epoch != _initEpoch) return;

      // Start launch success timer only after crash protection completes,
      // so a rollback doesn't get immediately overwritten by a success
      // report. A superseded/disposed session must never report launch
      // success, so the epoch guard above also protects gate 5 —
      // dispose() has already cancelled any running launch timer.
      _startLaunchTimer();

      // Quarantine any just-rolled-back patch synchronously BEFORE the
      // first check, so a bad patch isn't re-downloaded even once on this
      // boot (the fast, no-network half of the rollback handling). The
      // telemetry POST below is the slow, best-effort half.
      //
      // NOT on iOS: the breadcrumb (`rollback_info.json`) is written only
      // by the engine's updater, which is disabled on iOS — and iOS now
      // writes `installed_patch_identity.json` with "currently
      // active/pending" semantics, so promoting it into the quarantine
      // marker here would quarantine the RUNNING GOOD patch if a
      // breadcrumb ever appeared (restored backup, future engine change).
      if (!_isIOS) {
        final quarantineDir = await _getPatchDir();
        if (epoch != _initEpoch) return;
        if (quarantineDir != null) {
          _quarantineFromBreadcrumb(quarantineDir);
        }

        // Report any rollback that was recorded natively before Dart
        // started (crash-loop protection runs before main(), so without
        // this the server never hears about it). Best-effort,
        // fire-and-forget. Not while the store-install opt-out holds
        // this install back, which the sender sees to itself: then the
        // report waits for the device to say that the app was not
        // installed from the store (see [_installSourceKnown]), and is
        // not made when it says that it was.
        if (_storeOptOutHoldsBack) _liveSession?.reportHeld = true;
        _reportPendingNativeRollback(serverUrl: serverUrl, appId: appId);
      }

      // Immediate check is now *after* crash protection so a bad patch
      // on disk gets a chance to increment the boot counter before we
      // replace it.
      checkAndInstall(
        serverUrl: serverUrl,
        appId: appId,
        releaseVersion: releaseVersion,
        channel: channel,
        onUpdateReady: onUpdateReady,
      );
    });

    _timer = Timer.periodic(interval, (_) {
      checkAndInstall(
        serverUrl: serverUrl,
        appId: appId,
        releaseVersion: releaseVersion,
        channel: channel,
        onUpdateReady: onUpdateReady,
      );
    });
  }

  /// Stops automatic update checking and cancels the launch timer.
  ///
  /// A check that is already in flight is not interrupted by this
  /// call: it runs to completion, including installing a patch it was
  /// already fetching, unless a later [init] stops it (see there). The
  /// `onUpdateReady` of the session that ended is not called for it.
  static void dispose() {
    // The ended session stays on record (see [_latestSession]) without
    // its listener. That is what keeps a check still in flight from
    // announcing to it (see [_announceRestartPending]) — and the
    // listener, often a widget's state, from being kept alive.
    _liveSession?.onUpdateReady = null;
    _initEpoch++;
    _timer?.cancel();
    _timer = null;
    _launchTimer?.cancel();
    _launchTimer = null;
    _cancelRateLimitRetry();
  }

  /// [dispose], for an owner that started its session with
  /// [_startSession]: a no-op unless [token] still names the live
  /// session, so a late teardown cannot end a session that someone else
  /// has started since.
  static void _disposeSession(int token) {
    if (token == _initEpoch) dispose();
  }

  /// Whether a check that entered under [entryEpoch], asking about
  /// [target], must stop because a session has started since.
  ///
  /// Only a session that started AFTER the check can stop it, and only
  /// the most recent one counts. With none, the check carries on — its
  /// own session is still running, or ended with nothing in its place
  /// (a bare [dispose]): the work is still wanted, there is just no
  /// one to tell.
  ///
  /// A later session with the same target does not stop the check
  /// either: it would ask the server the very same question, and the
  /// server answers a device only so often, so an answer already on its
  /// way must not be thrown away.
  ///
  /// The check stops when the later session has a different target:
  /// the answer is to a question nobody is asking any more. Whether
  /// that session has itself ended since makes no difference: it was
  /// the last word on what this app wants.
  ///
  /// Whether updates are allowed for this install at all is a separate
  /// question, put at the same points (see
  /// [_storeOptOutKeepsUpdatesOff]).
  static bool _isSuperseded(int entryEpoch, _UpdateTarget target) {
    final latest = _latestSession;
    if (latest == null || latest.epoch <= entryEpoch) return false;
    return latest.target != target;
  }

  /// Tells whoever is listening that an install awaits its restart.
  ///
  /// A check still in its own session reports to the callback it was
  /// given. A check that outlived its session reports to the session it
  /// carried on for — the latest one, when that has the same [target]
  /// and runs its update flow — and otherwise to nobody: a replaced
  /// session's callback is never called, a session that has ended has
  /// none left ([dispose] took it), and the pending-restart latch keeps
  /// the news for a later check to deliver.
  ///
  /// The announcement token ([_pendingRestartAnnouncedEpoch]) is
  /// stamped only when a callback actually hears it, so an install
  /// nobody heard leaves the token for the next caller that can. With
  /// [oncePerSession] the call re-announces an install made earlier,
  /// which a session hears at most once.
  static void _announceRestartPending({
    required int entryEpoch,
    required _UpdateTarget target,
    required VoidCallback? onUpdateReady,
    bool oncePerSession = false,
  }) {
    final VoidCallback? listener;
    if (entryEpoch == _initEpoch) {
      listener = onUpdateReady;
    } else {
      final latest = _latestSession;
      listener = latest != null && latest.flowStarted && latest.target == target
          ? latest.onUpdateReady
          : null;
    }
    if (listener == null) return;
    if (oncePerSession && _pendingRestartAnnouncedEpoch == _initEpoch) return;
    _pendingRestartAnnouncedEpoch = _initEpoch;
    listener();
  }

  /// The least the client waits before a retry, whatever the server
  /// advertised: an answer advertising no wait at all must not turn
  /// into back-to-back requests.
  static const Duration _minRateLimitRetryDelay = Duration(seconds: 30);

  /// The longest advertised wait a retry is scheduled for. Past it the
  /// periodic check comes around on its own.
  static const Duration _maxRateLimitRetryDelay = Duration(hours: 1);

  /// How many retries may follow one another without the server
  /// answering a check in between. A server that keeps declining is
  /// then left to the session's regular checks, and those arrange no
  /// retry of their own: the count starts again only once a check about
  /// the session's target is answered, or the session changes.
  static const int _maxRateLimitRetries = 3;

  /// Retries made since the server last answered a check about the
  /// live session's target.
  static int _rateLimitRetriesUsed = 0;

  /// The server declined a check about [target] as rate-limited,
  /// advertising [advertised] as the wait. Arranges for the check to be
  /// made again once that wait has passed, and returns the wait to
  /// report — or null when this answer arranged no retry (one arranged
  /// earlier may still be pending; see below).
  ///
  /// Only the live session retries, once its update flow is running,
  /// and only for its own target: a retry is a check the session would
  /// have made, deferred. And only while that target's question is open
  /// (see [_settledTarget]): when the server's latest answer was to it
  /// and the app has that answer, the check that was declined simply
  /// came too soon, and the session's next regular check asks again. At
  /// most one retry is pending, and the most recent answer that
  /// advertises a wait the client can use decides when it is due. One
  /// that advertises none says nothing about when to ask, so a retry
  /// that is pending stays as it is: dropping it would leave the
  /// session waiting for its next regular check on the strength of an
  /// answer that asked for no such thing. (A request refused with a 429
  /// is not the server's word on this device at all: the caller arms a
  /// retry for it only when none is pending.)
  static Duration? _scheduleRateLimitRetry(
    _UpdateTarget target,
    Duration? advertised,
  ) {
    final session = _activeSession;
    if (session == null || session.target != target) return null;
    if (_settledTarget == target) return null;
    if (advertised == null) return null;
    if (_rateLimitRetriesUsed >= _maxRateLimitRetries) return null;
    // Whatever was pending was waiting on an earlier answer; this one
    // replaces it.
    _rateLimitRetryTimer?.cancel();
    _rateLimitRetryTimer = null;
    final wait = advertised < _minRateLimitRetryDelay
        ? _minRateLimitRetryDelay
        : advertised;
    _rateLimitRetryTimer = Timer(wait, () {
      _rateLimitRetryTimer = null;
      // [init] and [dispose] each cancel this timer before the live
      // session changes, so the session that armed it is the one it
      // fires for.
      assert(identical(_liveSession, session));
      _rateLimitRetriesUsed++;
      unawaited(checkAndInstall(
        serverUrl: session.target.serverUrl,
        appId: session.target.appId,
        releaseVersion: session.target.releaseVersion,
        channel: session.target.channel,
        onUpdateReady: session.onUpdateReady,
      ));
    });
    return wait;
  }

  /// What [status] reads for a declined check about [target]: [label],
  /// then when the repeat it arranged is due ([wait]) — or, when it
  /// arranged none but the live session's own repeat for this target is
  /// still pending, that one is.
  static String _declinedStatus(
    String label,
    _UpdateTarget target,
    Duration? wait,
  ) {
    if (wait != null) return '$label — retrying in ${wait.inSeconds}s';
    final pending =
        _rateLimitRetryTimer != null && _activeSession?.target == target;
    return pending ? '$label — retry pending' : label;
  }

  /// The server answered a check about [target] — an offer, or
  /// "nothing for you". That settles the question for [target] (see
  /// [_settledTarget]); and if it is the live session's, whatever a
  /// pending retry was waiting to ask has just been asked: drop it.
  static void _settle(_UpdateTarget target) {
    _settledTarget = target;
    if (_activeSession?.target == target) _cancelRateLimitRetry();
  }

  /// The server's latest answer came to nothing: it was dropped with
  /// its check, the patch it offered was not fetched, or it never
  /// arrived — the check that asked for it reached the server and
  /// failed on the way back. Nothing is settled any more. That holds whichever configuration the answer
  /// was about — it used the device's turn all the same, so what was
  /// settled before is no longer what the server's waits run from.
  static void _reopen() => _settledTarget = null;

  /// Drops the pending retry, if any, and forgets how many were used.
  static void _cancelRateLimitRetry() {
    _rateLimitRetryTimer?.cancel();
    _rateLimitRetryTimer = null;
    _rateLimitRetriesUsed = 0;
  }

  /// Checks the server for updates, downloads and installs if available.
  ///
  /// Returns `true` if a patch was installed (restart needed).
  ///
  /// On iOS a run of the app loads one patch: the first it is handed,
  /// which applies without a restart. A patch that arrives later in the
  /// same run — while the first is running, after it failed to load, or
  /// while it is still loading — is saved instead: this call returns
  /// `true`, [onUpdateReady] is called, and the patch applies at the
  /// next launch.
  ///
  /// This is one check, on top of those [init] and [CodePushOverlay]
  /// make on their own. It does not start the update cycle: an app that
  /// uses neither has no automatic checks and no crash protection, and
  /// on iOS a patch it installed is not applied again at the next
  /// launch.
  ///
  /// [onUpdateReady] can fire even on a `false` return: when an install
  /// made earlier in this app run still awaits its restart, the first
  /// caller (per [init] session) that passes a callback and finds the
  /// patch already installed receives the pending-restart announcement
  /// — that is how a session started after the install still learns an
  /// update awaits. One announcement per session; a caller passing no
  /// callback does not consume it. UIs with several listeners should
  /// observe [status]/[moduleResult] rather than rely on every call's
  /// callback firing.
  ///
  /// A check can outlive the session it started in. If [init] replaces
  /// that session while the check is running, the check carries on for
  /// the new session when the two share server, app, release version
  /// and channel — and an install is then announced to the NEW
  /// session's `onUpdateReady`, never to the [onUpdateReady] passed
  /// here. With a different configuration the check stops at its next
  /// network step and returns `false` with
  /// `'Check superseded by a newer init'`. After a bare [dispose] it
  /// runs to completion and calls no callback.
  ///
  /// No check is made on a Play Store install once the app has set
  /// `disableOnPlayStoreInstalls` — in any [init] or [CodePushOverlay]
  /// of this run of the app, whether or not that session is still
  /// running and whatever a later one was given. The call sends
  /// nothing, returns `false` and leaves [status] starting with
  /// `'OTA off (store-installed build)'`. A check that was already
  /// under way when the option was set stops at its next step, and a
  /// patch it was already installing is removed again. While the device
  /// is still being asked where the app was installed from, the check
  /// waits for the answer rather than go out — two seconds at each
  /// step. With no answer by then it is not made either: the call
  /// sends nothing, returns `false` and leaves [status] starting with
  /// `'OTA off (install source unknown)'`. When the answer comes later
  /// and the app was not installed from the Play Store, a running
  /// [init] session with this configuration makes the check then; a
  /// call of your own is not repeated for you. An app that has set the
  /// option nowhere in this run has its checks not held back.
  ///
  /// When the server answers that this device checked too recently, or
  /// the request is refused with a 429, the result is `false` with a
  /// status starting `'Rate limited'` — which
  /// is not "no update". If that leaves a running [init] session with
  /// this configuration without an answer — its first check after the
  /// app was reopened, say — the check is repeated automatically once
  /// the wait the server asked for has passed, and the status says so
  /// (`'Rate limited — retrying in 600s'`). When the server's latest
  /// answer in this run of the app was already to this configuration,
  /// the check simply came too soon, and nothing is scheduled.
  ///
  /// Status contract: every `false` return leaves its reason as the FINAL
  /// [status] write of that check, so reading [status] immediately after the
  /// `await` reliably explains the result (a later check will overwrite it).
  /// A concurrent call loses the single-flight guard: it stamps
  /// `'A check is already running'` and returns `false` without disturbing
  /// the active check's terminal message — except on the iOS post-download
  /// load path, where the guard is released before the load completes, so
  /// its writes are best-effort ordering rather than a guarantee (a
  /// concurrent full check may overwrite them).
  static Future<bool> checkAndInstall({
    required String serverUrl,
    required String appId,
    required String releaseVersion,
    String channel = 'production',
    VoidCallback? onUpdateReady,
  }) async {
    // Single-flight: the init chain, the periodic timer, and app-resume
    // can overlap. Concurrent checks would double-download, and on iOS a
    // second load of the same payload throws — whose rollback would then
    // revert the copy the first call just loaded successfully. The guard
    // is deliberately global (not per appId/channel): apps use a single
    // config, and a losing caller's `false` means "another check is
    // already running", not "no update".
    //
    // Write [status] before this early return too — checkAndInstall's
    // contract is that every `false` return leaves its reason in [status],
    // and without this write a losing caller would surface the OTHER
    // check's in-flight state as if it were its own result. The in-flight
    // check keeps overwriting [status] as it progresses, so this write is
    // transient and cannot mask a statusPatchActive edge (notifications are
    // synchronous, so that edge has already been delivered).
    final entryEpoch = _initEpoch;
    final target = _UpdateTarget(
      serverUrl: serverUrl,
      appId: appId,
      releaseVersion: releaseVersion,
      channel: channel,
    );
    if (_checkInFlight) {
      status.value = 'A check is already running';
      // A caller from the LIVE session that lost to a check started
      // before that session waits to learn how the check ended (#30).
      //
      // The server answered it, about the SAME configuration: the
      // question this caller wanted to put has been put and answered,
      // and the server answers a device only so often — asking again
      // at once would spend a second check on it. What the answer led
      // to is not this caller's to redo: an install was announced to
      // this session (see [_announceRestartPending]), a wait is sat
      // out and the check repeated (see [_scheduleRateLimitRetry]), and
      // an answer that was dropped with the check is asked for again
      // by the session's own next check, not by a second one now.
      //
      // Anything else — it asked about a different configuration, was
      // stopped before it asked, or got no answer (the request failed,
      // or what came back was not the server's answer): the session
      // still has none, so this call runs again. Without that its
      // first check would wait for the periodic timer (default 4h) or
      // an app resume.
      //
      // Same-epoch overlaps (timer + resume + manual) keep the
      // long-standing quiet-loser semantics — no retry — which several
      // tests pin. The retry re-checks the epoch at fire time; the
      // guard serializes any concurrent re-arms, so this cannot
      // stampede.
      final holderDone = _checkDone;
      if (holderDone != null && _inFlightEpoch != _initEpoch) {
        final holderTarget = _inFlightTarget;
        unawaited(holderDone.future.then((answered) {
          if (entryEpoch != _initEpoch) return;
          if (answered && holderTarget == target) return;
          unawaited(checkAndInstall(
            serverUrl: serverUrl,
            appId: appId,
            releaseVersion: releaseVersion,
            channel: channel,
            onUpdateReady: onUpdateReady,
          ));
        }));
      }
      return false;
    }
    _checkInFlight = true;
    _inFlightEpoch = entryEpoch;
    _inFlightTarget = target;
    final checkDone = _checkDone = Completer<bool>();
    // Whether the server answered this check — with anything but a
    // failure (see [_Reply]). Reported to any caller waiting on the
    // guard, which asks again only if it did not.
    var answered = false;
    // True once this check's request was on its way to the server: the
    // connection was open. A check that could not connect asked nothing.
    var asked = false;
    // True while this check is fetching the patch it was offered.
    var fetching = false;
    try {
      // The store-install opt-out comes before anything else: on an
      // install it keeps updates off for, no check is made at all —
      // nothing is read or written for one, nothing is sent.
      if (_storeOptOutDeclared &&
          await _storeOptOutKeepsUpdatesOff(forCheck: target)) {
        _leaveStoppedStatus(keptOffByStoreOptOut: true);
        return false;
      }
      print('[CP] checkAndInstall start');
      status.value = 'Checking server...';
      // The offer is the trust root — it vends both the patch URL and
      // the hash the download is verified against — so the metadata
      // channel itself must be secure too. Loopback is exempt for
      // development and tests.
      final serverUri = Uri.tryParse(serverUrl);
      final isLoopbackServer = serverUri != null &&
          (serverUri.host == '127.0.0.1' ||
              serverUri.host == 'localhost' ||
              serverUri.host == '::1');
      if (serverUri == null ||
          (serverUri.scheme != 'https' && !isLoopbackServer)) {
        status.value = 'Insecure server URL refused';
        return false;
      }
      // Compute the baseline hash once, up front, so it can be
      // included in the /updates query. The server uses it as a
      // belt-and-suspenders gate: if the patch on file has a
      // recorded baseline hash that disagrees with ours, the server
      // returns 204 instead of a crash-inducing patch. Older servers
      // ignore the parameter and the SDK-side load-time check
      // (further down) still protects us.
      final deviceBaselineHash = await _computeBaselineHash();
      final deviceBaselineId = await _readBaselineId();
      final deviceHash = await _deviceHash();
      final url = '$serverUrl/api/v1/updates'
          '?app_id=${Uri.encodeComponent(appId)}'
          '&version=${Uri.encodeComponent(releaseVersion)}'
          '&platform=$_platform'
          '&channel=${Uri.encodeComponent(channel)}'
          '${deviceBaselineHash != null ? '&baseline_hash=$deviceBaselineHash' : ''}'
          '${deviceBaselineId != null ? '&baseline_id=$deviceBaselineId' : ''}'
          '${deviceHash != null ? '&device_hash=$deviceHash' : ''}';

      // A session may have started while the request was being put
      // together — the baseline hash alone can take seconds on a first
      // launch. A question nobody is asking any more is not sent: the
      // server answers a device only so often, and this request would
      // take the turn of the check that replaces it. Nor is one sent
      // on an install whose updates the app has left to the store.
      final keptOffBeforeAsking = _storeOptOutDeclared &&
          await _storeOptOutKeepsUpdatesOff(forCheck: target);
      if (keptOffBeforeAsking || _isSuperseded(entryEpoch, target)) {
        _leaveStoppedStatus(keptOffByStoreOptOut: keptOffBeforeAsking);
        return false;
      }
      final r = await _httpGet(url, onConnected: () => asked = true);
      final reply = _replyKind(r);
      // Recorded before anything else can end this check: a caller
      // waiting on the guard needs to know whether the server answered,
      // whatever becomes of the answer.
      answered = reply != _Reply.failed;
      // A session may have started during the offer round trip. A check
      // must not go on to download and install for a configuration the
      // app has moved away from (#30) — but one that asks what the new
      // session asks carries on; [_isSuperseded] draws the line. Nor
      // on an install whose updates the app has left to the store. Both
      // are checked before the request (above) and at the two network
      // chokepoints after it, which bound every irreversible side
      // effect in this method.
      final keptOffOnAnswer = _storeOptOutDeclared &&
          await _storeOptOutKeepsUpdatesOff(forCheck: target);
      if (keptOffOnAnswer || _isSuperseded(entryEpoch, target)) {
        // Dropped unread. If it was the answer to the question, the
        // device's turn went with it.
        if (reply == _Reply.answer) _reopen();
        _leaveStoppedStatus(keptOffByStoreOptOut: keptOffOnAnswer);
        return false;
      }
      if (r.rateLimited) {
        // Not "no update": the server declined to answer because this
        // device checked a moment ago. If that leaves the session
        // without an answer, ask again once the wait it advertised has
        // passed, rather than leave the question open until the next
        // periodic check.
        final wait = _scheduleRateLimitRetry(target, r.retryAfter);
        status.value = _declinedStatus('Rate limited', target, wait);
        return false;
      }
      if (r.statusCode == HttpStatus.tooManyRequests) {
        // Not "no update" either: the request was refused for coming
        // too often, by the server or by something in front of it.
        // When no retry is pending and the refusal says how long to
        // wait, that is when to ask again, on the same terms as above.
        // A retry that is already pending stays as it is: it is due
        // when the server said this device may ask again, and a
        // refusal's own wait, often a shorter one, would only bring it
        // forward to be told to wait — and use up one of the few
        // retries.
        final wait = r.retryAfter == null || _rateLimitRetryTimer != null
            ? null
            : _scheduleRateLimitRetry(target, r.retryAfter);
        status.value = _declinedStatus('Rate limited (429)', target, wait);
        return false;
      }
      if (r.statusCode != 200) {
        // "Nothing for you" is an answer. Any other status is not: it
        // settles nothing, and a retry that was waiting keeps waiting.
        if (reply == _Reply.answer) _settle(target);
        status.value = 'No update (${r.statusCode})';
        return false;
      }

      final data = jsonDecode(r.body) as Map<String, dynamic>;
      _settle(target);

      // Fleet-wide OTA kill switch (server-controlled). When the server
      // says OTA is off for this app, stop offering updates AND revert
      // any installed patch, so the fleet returns to the store baseline
      // within one check interval of the switch being flipped.
      if (data['ota_disabled'] == true) {
        try {
          // Unconditional: the rollback knows where each platform keeps
          // the patch (engine on Android/desktop, file removal on iOS
          // where the engine channel is disabled and isPatched would
          // always answer false) and throws harmlessly when the device
          // is already clean. quarantine: false — the server stopped
          // offering, and a later re-enable must be able to resume
          // service with the SAME patch.
          await _rollbackInternal(quarantine: false);
          status.value =
              'OTA disabled by server — patch removed (restart to apply)';
        } catch (_) {
          // Best-effort: a clean device has nothing to revert. The
          // status is written AFTER the awaited rollback attempt (in
          // both branches): a concurrent check() during that await
          // stamps 'A check is already running', and the kill-switch
          // signal must be what stands when we return.
          status.value = 'OTA disabled by server';
        }
        return false;
      }

      if (data['patch_available'] != true) {
        status.value = 'No patch available';
        return false;
      }

      final patchId = data['patch_id']?.toString();
      final serverPatchHash = data['patch_hash']?.toString();
      final patchUrl = data['patch_url'] as String?;
      if (patchUrl == null || patchUrl.isEmpty) {
        status.value = 'No patch URL';
        return false;
      }
      // Executable code must never travel over cleartext. Loopback is
      // exempt for local development and tests.
      final patchUri = Uri.tryParse(patchUrl);
      final isLoopbackPatchHost = patchUri != null &&
          (patchUri.host == '127.0.0.1' ||
              patchUri.host == 'localhost' ||
              patchUri.host == '::1');
      if (patchUri == null ||
          (patchUri.scheme != 'https' && !isLoopbackPatchHost)) {
        status.value = 'Insecure patch URL refused';
        return false;
      }

      // Skip a patch this device already rolled back, so a bad patch at
      // 100% rollout can't crash-loop the device forever (rollback →
      // refetch → re-crash). The marker persists across cold starts and
      // works offline — no server round-trip needed. Cross-platform: on
      // iOS the marker is written by the immediate/three-strike rollback;
      // on Android it's promoted from the engine's rollback breadcrumb
      // (see _reportPendingNativeRollback).
      final quarantineDir = await _getPatchDir();
      if (quarantineDir != null &&
          _isPatchQuarantined(
            patchDir: quarantineDir,
            patchId: patchId,
            patchHash: serverPatchHash,
          )) {
        // Older servers omit patch_id from the offer, so the match may
        // have come from the hash — never render a null id.
        final skippedLabel = patchId ??
            ((serverPatchHash?.length ?? 0) >= 8
                ? serverPatchHash!.substring(0, 8)
                : 'unknown');
        status.value = 'Skipping rolled-back patch $skippedLabel';
        return false;
      }

      // Don't re-offer a patch this device already installed. On Android
      // a patch applies on the next cold boot, so without this the server
      // keeps offering the same patch every launch and the SDK
      // re-downloads it and re-fires "restart to apply" forever. The
      // install-time identity (finding #7's `installed_patch_identity.json`)
      // survives the restart, so a matching offer means "already applied".
      // Written at install on BOTH platforms: on iOS it stops the SDK
      // re-downloading the patch that is already running (or persisted
      // and pending restart) on every check cycle.
      if (quarantineDir != null &&
          _isPatchAlreadyInstalled(
            patchDir: quarantineDir,
            patchId: patchId,
            patchHash: serverPatchHash,
          )) {
        status.value = 'Patch already installed';
        // Re-deliver the update-ready notification when an install made
        // earlier in this process is still pending a restart: a session
        // that started after the install — or whose own check had
        // nothing new to download — would otherwise land here and never
        // hear that an update awaits (#30). ONE announcement per
        // session (the announced-epoch marker): without it this branch
        // is a sticky level and every periodic/resume check re-fires
        // the banner until restart. The return value stays false
        // (nothing newly downloaded). A caller with no callback does
        // not consume the session's one announcement token — the next
        // caller that CAN hear it gets it.
        if (_installPendingRestart) {
          _announceRestartPending(
            entryEpoch: entryEpoch,
            target: target,
            onUpdateReady: onUpdateReady,
            oncePerSession: true,
          );
        }
        return false;
      }

      // ── Baseline compatibility guard ────────────────────────────
      //
      // Before touching any bytes, verify that the running Flutter
      // engine is a code-push-capable Flutter engine and — if the
      // server supplies an `engine_fingerprint` — that the patch was
      // built for the same Flutter SDK version.
      final actualEngineFingerprint = await _probeEngineFingerprint();
      final expectedEngineFingerprint = data['engine_fingerprint'] as String?;
      print(
        '[CP] fingerprint=$actualEngineFingerprint '
        'expected=$expectedEngineFingerprint',
      );

      if (actualEngineFingerprint == null) {
        await _reportIncompatibleBaseline(
          serverUrl: serverUrl,
          appId: appId,
          patchId: patchId,
          reason: 'Engine has no code push support (stock Flutter engine '
              'or missing flutter/codepush method channel).',
          expectedFingerprint: expectedEngineFingerprint,
          actualFingerprint: null,
        );
        // Terminal status is written AFTER the awaited report: a
        // concurrent check() during that POST stamps 'A check is
        // already running', and this actionable message must be what
        // stands when we return. It's an error state, not progress, so
        // writing it last loses nothing.
        status.value = 'Incompatible baseline: engine has no code push support';
        return false;
      }

      // Phase 2 defense-in-depth: only compare when both sides supply
      // a fingerprint. Older servers don't send one; older engines
      // don't expose one. Either null short-circuits to the Phase 1
      // "engine is present" check that already succeeded above.
      if (expectedEngineFingerprint != null &&
          actualEngineFingerprint != 'unknown' &&
          expectedEngineFingerprint != actualEngineFingerprint) {
        await _reportIncompatibleBaseline(
          serverUrl: serverUrl,
          appId: appId,
          patchId: patchId,
          reason: 'Engine ABI mismatch',
          expectedFingerprint: expectedEngineFingerprint,
          actualFingerprint: actualEngineFingerprint,
        );
        // After the await, so a concurrent check()'s guard write can't
        // overwrite this terminal status (see the null-fingerprint
        // branch above).
        status.value = 'Incompatible baseline: engine ABI mismatch '
            '($actualEngineFingerprint vs $expectedEngineFingerprint)';
        return false;
      }

      // Phase 3 (0.1.7+): baseline content hash check.
      //
      // Soft gate: log a mismatch for telemetry but don't block the
      // patch download. sha256(binary) is invalid for TestFlight /
      // App Store builds because Apple's processing modifies the
      // binary after upload. Downgraded from a hard reject to a
      // warning until a distribution-proof identity replaces binary
      // hashing. The engine ABI fingerprint (Phase 2 above) remains
      // the hard safety gate.
      final expectedBaselineHash = data['baseline_hash'] as String?;
      if (expectedBaselineHash != null) {
        final actualBaselineHash = await _computeBaselineHash();
        // Report each distinct mismatch pair once per session —
        // checkAndInstall runs on a periodic timer, and a stable
        // mismatch (e.g. an ABI whose hash the server doesn't have)
        // would otherwise POST identical telemetry on every tick. The
        // pair is recorded once the report completes an HTTP round
        // trip, whatever the status: a persistently failing endpoint
        // must not turn every mismatching device into a per-poll
        // beacon. Only a transport failure (offline, timeout) retries.
        final mismatchKey = '$expectedBaselineHash|$actualBaselineHash';
        if (actualBaselineHash != null &&
            actualBaselineHash != expectedBaselineHash &&
            !_reportedBaselineMismatches.contains(mismatchKey)) {
          final reported = await _reportIncompatibleBaseline(
            serverUrl: serverUrl,
            appId: appId,
            patchId: patchId,
            reason: 'Baseline hash mismatch (soft gate — proceeding '
                'with download; engine ABI check is the hard gate)',
            expectedFingerprint: expectedBaselineHash,
            actualFingerprint: actualBaselineHash,
          );
          if (reported) {
            _reportedBaselineMismatches.add(mismatchKey);
          }
        }
      }

      // Until the patch is here and verified, the offer has come to
      // nothing yet: a check that ends in between leaves the question
      // open (see `finally`).
      fetching = true;
      // Nothing is fetched for an install whose updates the app has
      // left to the store: the option may have been set since the
      // server answered, and the download is a request like any other.
      if (_storeOptOutDeclared &&
          await _storeOptOutKeepsUpdatesOff(forCheck: target)) {
        _leaveStoppedStatus(keptOffByStoreOptOut: true);
        return false;
      }
      status.value = 'Downloading patch...';
      print('[CP] downloading from $patchUrl');
      final dlR = await _httpGetBytes(patchUrl);
      // Second chokepoint, same rule as after the offer: a download for
      // a configuration the app has moved away from is dropped, and so
      // is one for an install that is now left to the store; one the
      // new session would have fetched itself is kept.
      final keptOffOnDownload = _storeOptOutDeclared &&
          await _storeOptOutKeepsUpdatesOff(forCheck: target);
      if (keptOffOnDownload || _isSuperseded(entryEpoch, target)) {
        _leaveStoppedStatus(keptOffByStoreOptOut: keptOffOnDownload);
        return false;
      }
      if (dlR.statusCode != 200) {
        status.value = 'Download failed (${dlR.statusCode})';
        return false;
      }
      final patchBytes = Uint8List.fromList(dlR.bytes);
      if (patchBytes.isEmpty) {
        status.value = 'Empty patch';
        return false;
      }

      // Verify the download against the offer before anything touches
      // it: the server's patch_hash covers the exact stored bytes, so a
      // mismatch means transport corruption or tampering. Legacy servers
      // that omit the hash skip this check (on Android the engine still
      // verifies integrity and signature at load time).
      final downloadedHash = sha256.convert(patchBytes).toString();
      if (serverPatchHash != null && serverPatchHash.isNotEmpty) {
        if (downloadedHash != serverPatchHash) {
          status.value = 'Patch failed verification';
          return false;
        }
      }
      // The hash used for identity records and comparisons. An
      // empty-string server hash must fall back exactly like a missing
      // one: storing '' would let a later ''-hash offer of a DIFFERENT
      // patch "match" by hash and deadlock upgrades.
      final offerHash = (serverPatchHash != null && serverPatchHash.isNotEmpty)
          ? serverPatchHash
          : downloadedHash;
      fetching = false;

      status.value = 'Installing (${patchBytes.length}B)...';
      if (_isIOS) {
        final patchDir = await _getPatchDir();
        if (_loadSpent) {
          // This run of the app has had its one load (see
          // [_loadAttemptedThisRun]): a module is active in this VM, or a
          // patch failed to load, or one is still loading. If the offer
          // is the patch already persisted on disk, there is nothing to
          // do. If it is a DIFFERENT patch, it cannot be loaded into
          // this run as well — but it must not be discarded either: a
          // device that reloads v1 at every cold start would then never
          // take v2 (permanent upgrade deadlock), and one whose patch
          // failed to load would never get its fix. Persist it and ask
          // for a restart, mirroring the Android path.
          final decision = debugDecideLoadedSessionOffer(
            offerMatchesDisk: debugInstalledIdentityMatches(
              patchDir: patchDir,
              patchId: patchId,
              patchHash: offerHash,
            ),
            formatValid: debugExtractIosPayload(patchBytes) != null,
            offerMatchesRunningModule: _identityMatches(
              <String, Object?>{
                'patch_id': _loadedPatchId,
                'patch_hash': _loadedPatchHash,
              },
              patchId,
              offerHash,
            ),
          );
          switch (decision) {
            case IosLoadedSessionDecision.skipAlreadyInstalled:
              // Heal the pre-download skip for installs made by older
              // SDK versions that never wrote the identity file on iOS.
              if (patchDir != null) {
                _recordInstalledIdentity(
                  patchDir: patchDir,
                  patchId: patchId,
                  patchHash: offerHash,
                );
              }
              // With no module loaded, the offer is a patch saved
              // earlier in this run that still awaits its restart.
              status.value =
                  _moduleLoaded ? statusPatchActive : 'Patch already installed';
              return false;
            case IosLoadedSessionDecision.rejectMalformed:
              // This branch never goes through _iosLoadPayload's format
              // guard, and persisting a malformed container would
              // destroy the WORKING patch's bytes and strand the device
              // on baseline at the next cold start.
              if (!_moduleLoaded && (_loadEnded?.isCompleted ?? true)) {
                // No patch is running and none is loading: this run's
                // load failed. The container is turned away as it is
                // when it is the first of a run — marked, so that it is
                // not fetched again at every check, and reported once —
                // except that nothing on disk is touched: what is there
                // is a patch saved for the next launch.
                //
                // While the load is still out nothing is marked here:
                // if that load fails, its own mark would replace this
                // one and the container would be reported a second time
                // at the next check. It is turned away again, for good,
                // once the load has ended.
                if (patchDir != null) {
                  _markRolledBack(patchDir, patchId, offerHash);
                }
                await _reportIosLoadFailure(
                  serverUrl: serverUrl,
                  appId: appId,
                  patchId: patchId,
                  errorMessage: 'Patch format mismatch — rejected before load',
                );
                status.value = 'Patch format is unexpected — not installed. '
                    'Upgrade flutter_compile to the latest version and '
                    'rebuild the patch.';
                return false;
              }
              status.value =
                  'Patch format is unexpected — keeping the current patch. '
                  'Upgrade flutter_compile to the latest version and '
                  'rebuild the patch.';
              return false;
            case IosLoadedSessionDecision.persistSilently:
            case IosLoadedSessionDecision.persistAndRestart:
              await _installPatchFromDart(patchBytes);
              if (patchDir != null) {
                // patch_info deliberately stores the CONTAINER hash
                // (downloadedHash) — reload re-verifies the on-disk
                // bytes against it. offerHash is provably equal
                // whenever the server sent a hash (checked above);
                // identity records use it for offer comparisons.
                _writeIosPatchInfo(
                  patchDir,
                  patchId,
                  downloadedHash,
                  engineAbi: actualEngineFingerprint,
                );
                _recordInstalledIdentity(
                  patchDir: patchDir,
                  patchId: patchId,
                  patchHash: offerHash,
                );
                // The pending patch gets a fresh three-strike budget:
                // any strikes accrued so far belong to the OLD patch,
                // and the next boot runs the new one — charging it for
                // its predecessor's crashes could quarantine a fix
                // before it ever runs once.
                _iosResetBootCounter(patchDir);
              }
              if (!debugPersistOutcomeShowsRestart(
                decision: decision,
                contentRevertedThisSession: _contentRevertedThisSession,
              )) {
                // The server withdrew a pending update and reverted to
                // the module that is running right now: disk converged,
                // a restart would change nothing — no banner, no
                // callback, and nothing pending a restart any more.
                _installPendingRestart = false;
                _pendingRestartAnnouncedEpoch = -1;
                status.value = statusPatchActive;
                return false;
              }
              // persistAndRestart — or persistSilently after a rollback
              // reverted the app-facing content this session: the
              // module is resident but moduleResult was cleared, so a
              // restart DOES change what the user sees. Surface it to
              // the session this check is working for — never through a
              // replaced session's callback; when nobody can hear it,
              // the pending-restart latch lets a later check
              // re-announce instead.
              _installPendingRestart = true;
              _installSeq++;
              status.value = statusRestartToApply;
              _announceRestartPending(
                entryEpoch: entryEpoch,
                target: target,
                onUpdateReady: onUpdateReady,
              );
              return true;
          }
        }
        if (debugExtractIosPayload(patchBytes) == null) {
          // A container that fails the format check is turned away
          // before anything is written. The patch file may hold a
          // healthy installed patch that this run has not loaded yet —
          // a check made by hand can get here before the startup load,
          // and a patch kept for a later compatible engine stays on
          // disk unloaded — and writing over it would leave the device
          // on the baseline at the next cold start. Marked and reported,
          // so that a device with nothing to load does not fetch it
          // again at every check. (A load that then succeeds clears the
          // mark; from there on the container is handled as it is
          // whenever a patch is running.) The run's one load is not
          // used up.
          if (patchDir != null) {
            _markRolledBack(patchDir, patchId, offerHash);
          }
          await _reportIosLoadFailure(
            serverUrl: serverUrl,
            appId: appId,
            patchId: patchId,
            errorMessage: 'Patch format mismatch — rejected before load',
          );
          status.value = 'Patch format is unexpected — not installed. '
              'Upgrade flutter_compile to the latest version and '
              'rebuild the patch.';
          return false;
        }
        await _installPatchFromDart(patchBytes);

        // Persist patch metadata so rollback can record which patch
        // was bad.  Written before module load so it's available even
        // if the load crashes the process.
        if (patchDir != null) {
          _writeIosPatchInfo(
            patchDir,
            patchId,
            downloadedHash,
            engineAbi: actualEngineFingerprint,
          );
          _recordInstalledIdentity(
            patchDir: patchDir,
            patchId: patchId,
            patchHash: offerHash,
          );
        }

        // The write above was awaited, and this run's one load may have
        // been used meanwhile: a session that started in between loaded
        // the patch it found on disk. This patch is then saved for the
        // next launch like any other that arrives after the load. Asked
        // here, with nothing awaited between the question and the load
        // below, so that a run never asks the runtime twice. (The
        // container passed the format check before it was written.)
        if (_loadSpent) {
          if (patchDir != null) _iosResetBootCounter(patchDir);
          _installPendingRestart = true;
          _installSeq++;
          status.value = statusRestartToApply;
          _announceRestartPending(
            entryEpoch: entryEpoch,
            target: target,
            onUpdateReady: onUpdateReady,
          );
          return true;
        }

        return _iosLoadPayload(
          container: patchBytes,
          patchDir: patchDir,
          patchId: patchId,
          serverUrl: serverUrl,
          appId: appId,
          origin: 'install',
        );
      } else {
        // Android/desktop: install via engine, restart required.
        await _installPatchOnEngine(patchBytes);
        // An install cannot be stopped once it is under way. If the
        // app has said in the meantime to leave updates to the store on
        // store installs, and this is one — or the device has not said
        // that it is not — the patch is in place all the same, and the
        // next launch would run it: it is taken out again, and no
        // restart is asked for.
        if (_storeOptOutDeclared &&
            await _storeOptOutKeepsUpdatesOff(
              forCheck: target,
              installLanded: true,
            )) {
          // What the server offered came to nothing after all.
          _reopen();
          _leaveStoppedStatus(keptOffByStoreOptOut: true);
          return false;
        }
        // Record this patch's server identity in a file the engine's
        // rollback does NOT delete. If the patch crash-loops, the engine
        // rolls it back pre-main and deletes patch_info.json before any
        // Dart runs — so without this, the next launch couldn't learn
        // which patch to quarantine. Promoted to the rollback marker by
        // _reportPendingNativeRollback when the breadcrumb appears.
        final patchDir = await _getPatchDir();
        if (patchDir != null) {
          // A rollback the engine has left its marker for, and that
          // nothing has looked at yet, is about the patch on record
          // now — not about this one. It is tied to that patch before
          // this install takes its place on record.
          _quarantineFromBreadcrumb(patchDir);
          _recordInstalledIdentity(
            patchDir: patchDir,
            patchId: patchId,
            patchHash: offerHash,
          );
        }
        // The install is committed regardless of who ran it, so the
        // status is true either way. The notification goes to the
        // session this check is working for (same rule as the iOS
        // tail): never to a replaced session's callback, and when
        // nobody can hear it the pending-restart latch lets a later
        // check re-announce through the already-installed branch.
        _installPendingRestart = true;
        _installSeq++;
        status.value = statusRestartToApply;
        _announceRestartPending(
          entryEpoch: entryEpoch,
          target: target,
          onUpdateReady: onUpdateReady,
        );
        return true;
      }
    } catch (e) {
      status.value = 'Error: $e';
      return false;
    } finally {
      // The patch was not fetched, or the check reached the server and
      // nothing the server said came back — an error in its place, or
      // no reply at all. The server may have answered all the same, and
      // that answer is one the app does not have.
      if (fetching || (asked && !answered)) _reopen();
      _checkInFlight = false;
      _checkDone = null;
      checkDone.complete(answered);
    }
  }

  /// Guards [checkAndInstall] against overlapping invocations.
  static bool _checkInFlight = false;

  /// True once an install committed in this process and still awaits a
  /// restart. The already-installed branch consults it to re-announce
  /// update-ready to a session that has not heard yet — one that
  /// started after the install, or whose callback could not be reached
  /// when the install landed (#30). Cleared by rollback and by the
  /// server-withdrawal convergence branch.
  ///
  /// [_pendingRestartAnnouncedEpoch] records which SESSION already got
  /// its announcement (delivered at install time or re-announced
  /// later; see [_announceRestartPending]), making the notification
  /// edge-triggered per session: the periodic timer and resume checks
  /// of the same session never re-fire it, and a genuinely new session
  /// (a later init, e.g. an overlay remount) gets exactly one.
  static bool _installPendingRestart = false;
  static int _pendingRestartAnnouncedEpoch = -1;

  /// Whether an install made during this app run still awaits its
  /// restart.
  ///
  /// The status channel is BUSY (every check overwrites it), so UI that
  /// needs the pending-restart level must read it here, not by string-
  /// comparing [status] — the overlay's banner is driven off this.
  static bool get isRestartPending => _installPendingRestart;

  /// Monotonic count of installs committed during this app run. Each
  /// commit is a new "episode": a banner dismissal belongs to the
  /// episode it was made in, so a LATER install re-offers while a
  /// re-announce of the same pending install does not.
  static int _installSeq = 0;

  /// The current install episode (see [_installSeq]).
  static int get installSeq => _installSeq;

  /// Test hooks for the pending-restart latch (process-global state).
  @visibleForTesting
  static void debugSetInstallPendingRestart(bool value) {
    _installPendingRestart = value;
    if (!value) _pendingRestartAnnouncedEpoch = -1;
  }

  @visibleForTesting
  static bool get debugInstallPendingRestart => _installPendingRestart;

  /// Simulates an install commit for widget tests: a new episode.
  @visibleForTesting
  static void debugBumpInstallSeq() {
    _installSeq++;
  }

  /// Completes when the in-flight [checkAndInstall] releases the guard,
  /// with whether the server answered that check — with anything but
  /// a failure (see [_Reply]). A live caller that lost to a check from
  /// an earlier session uses it to decide whether to run again (#30
  /// starvation). [_inFlightEpoch] and [_inFlightTarget]
  /// record which session's check holds the guard and what it is
  /// asking; a live-vs-live loss keeps the quiet-loser semantics.
  static Completer<bool>? _checkDone;
  static int _inFlightEpoch = 0;
  static _UpdateTarget? _inFlightTarget;

  /// Maximum accepted patch download size. Visible for tests; real
  /// patches are tens of megabytes, so the default is generous.
  @visibleForTesting
  static int debugMaxPatchDownloadBytes = 256 * 1024 * 1024;

  /// Per-await bound on update-check and download HTTP operations
  /// (connect, response start, body read / inter-chunk gap). Visible
  /// for tests. Prevents a stalled server from wedging the
  /// single-flight guard — one hang must never latch updates off for
  /// the process lifetime.
  @visibleForTesting
  static Duration debugHttpRequestTimeout = const Duration(seconds: 30);

  /// Kills the app process for a cold restart.
  ///
  /// On next launch, the engine will load the installed patch.
  /// This is the only way to apply a patch — warm resumes don't
  /// re-initialize the Dart VM.
  static void restart() => exit(0);

  // ── Baseline compatibility ──────────────────────────────────────

  /// Whether the running Flutter engine supports code push.
  ///
  /// Returns `true` only if the `flutter/codepush` method channel is
  /// registered and responds to a cheap probe within 2 seconds. Apps
  /// can call this to hide "check for updates" UI on devices whose
  /// baseline wasn't built for code push.
  static Future<bool> get hasCodePushEngine async {
    return (await _probeEngineFingerprint()) != null;
  }

  /// Probes the running engine for a code push compatibility
  /// fingerprint. Returns a fingerprint string on success, `"unknown"`
  /// as a fallback for older baselines that respond to the probe but
  /// don't yet expose an ABI identifier, or `null` when no code push
  /// support is present. Bounded with a 2-second timeout.
  static Future<String?> _probeEngineFingerprint() async {
    try {
      final abi = await _channel
          .invokeMethod<String>('CodePush.getEngineAbi')
          .timeout(const Duration(seconds: 2));
      if (abi != null && abi.isNotEmpty) return abi;
    } catch (_) {
      // Fall through to the fallback probe.
    }

    try {
      await _channel
          .invokeMethod<String>('CodePush.getReleaseVersion')
          .timeout(const Duration(seconds: 2));
      return 'unknown';
    } catch (_) {
      return null;
    }
  }

  /// Best-effort telemetry POST to let the server know a device was
  /// stranded on an incompatible baseline. Swallows every error so
  /// telemetry failure can never cascade into an app crash — this is
  /// already the unhappy path. Returns true when the request completed
  /// an HTTP round trip (any status — the report was delivered even if
  /// the server refused it); false when it was not sent — a transport
  /// failure, or an install the store-install opt-out holds back, which
  /// sends nothing — so callers can retry.
  static Future<bool> _reportIncompatibleBaseline({
    required String serverUrl,
    required String appId,
    required String? patchId,
    required String reason,
    required String? expectedFingerprint,
    required String? actualFingerprint,
    String kind = 'incompatible_baseline',
  }) async {
    if (_storeOptOutHoldsBack) return false;
    try {
      final payload = <String, dynamic>{
        'app_id': appId,
        'kind': kind,
        'reason': reason,
        'platform': _platform,
        if (patchId != null) 'patch_id': patchId,
        if (expectedFingerprint != null)
          'expected_engine_fingerprint': expectedFingerprint,
        if (actualFingerprint != null)
          'actual_engine_fingerprint': actualFingerprint,
      };
      final client = HttpClient();
      try {
        final uri = Uri.parse('$serverUrl/api/v1/telemetry/client-error');
        final req =
            await client.postUrl(uri).timeout(const Duration(seconds: 5));
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
        // Send encoded bytes, not a string: HttpClientRequest.write()
        // defaults to Latin-1, which throws on any non-Latin-1 character
        // in the payload (e.g. an em dash in a reason string) and would
        // silently drop the report.
        req.add(utf8.encode(jsonEncode(payload)));
        final res = await req.close().timeout(const Duration(seconds: 5));
        await res.drain<void>();
        return true;
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      // Telemetry is best-effort. Never crash over it.
      return false;
    }
  }

  /// Best-effort: report a rollback that the native side recorded in the
  /// patch directory (automatic crash-loop rollbacks happen before any
  /// Dart code runs, so they can only be reported after the fact). The
  /// marker is cleared once the server has received the report; if the
  /// device is offline, we retry on the next launch.
  ///
  /// Nothing is sent from an install the store-install opt-out holds
  /// back (see [_storeOptOutHoldsBack]). While the device has not said
  /// where the app was installed from, the marker stays where it is:
  /// the report is made when the device says that this is not a store
  /// install — by the session that held it back (see
  /// [_installSourceKnown]), or by a later run of the app. On a store
  /// install the marker is deleted instead (see [_removePatchKeptOff]),
  /// and the report is never made.
  static Future<void> _reportPendingNativeRollback({
    required String serverUrl,
    required String appId,
  }) async {
    try {
      // A removal the store-install opt-out is making leaves the marker
      // as it found it. Until it has, the marker is not this report's
      // to read: the engine may still write over it.
      final removal = _keptOffRemoval;
      if (removal != null) await removal;
      final patchDir = await _getPatchDir();
      if (patchDir == null) return;
      final marker = File('$patchDir/rollback_info.json');
      if (!marker.existsSync()) return;

      // Quarantine the rolled-back patch BEFORE the (best-effort, maybe
      // offline) telemetry POST, so the crash-loop breaks even with no
      // network.
      _quarantineFromBreadcrumb(patchDir);

      Map<String, dynamic> info;
      try {
        info = jsonDecode(marker.readAsStringSync()) as Map<String, dynamic>;
      } catch (_) {
        // Unreadable marker — clear it so it can't wedge future launches.
        try {
          marker.deleteSync();
        } catch (_) {}
        return;
      }

      if (_storeOptOutHoldsBack) return;

      final payload = <String, dynamic>{
        'app_id': appId,
        'kind': 'auto_rollback',
        'reason': info['reason'] ?? 'unknown',
        'platform': _platform,
        if (info['patch_version'] != null)
          'patch_version': info['patch_version'],
        if (info['boot_count'] != null) 'boot_count': info['boot_count'],
        if (info['rolled_back_at'] != null)
          'rolled_back_at': info['rolled_back_at'],
      };
      final client = HttpClient();
      try {
        final uri = Uri.parse('$serverUrl/api/v1/telemetry/client-error');
        final req =
            await client.postUrl(uri).timeout(const Duration(seconds: 5));
        req.headers.set('Content-Type', 'application/json; charset=utf-8');
        // Encoded bytes, not a string: write() defaults to Latin-1 and
        // throws on any non-Latin-1 character in the native-written
        // reason, which would silently strand the marker forever.
        req.add(utf8.encode(jsonEncode(payload)));
        final res = await req.close().timeout(const Duration(seconds: 5));
        if (res.statusCode >= 200 && res.statusCode < 300) {
          try {
            marker.deleteSync();
          } catch (_) {}
        }
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      // Telemetry is best-effort. Never crash over it.
    }
  }

  // ── Rolled-back-patch quarantine ──────────────────────────────────
  //
  // Breaks the "bad patch at 100% rollout crash-loops forever" failure:
  // once a patch has been rolled back on this device, its server
  // identity is recorded in `rolled_back_patch` and [checkAndInstall]
  // refuses to re-download a patch that matches — offline, no server
  // change needed. The marker holds `{patch_id, patch_hash}` and is
  // cleared automatically once the server moves on to a different patch.

  /// Whether a stored `{patch_id, patch_hash}` identity matches the
  /// server's offer (by id OR hash). Shared by the quarantine and
  /// already-installed checks.
  static bool _identityMatches(
    Map<String, dynamic> stored,
    String? patchId,
    String? patchHash,
  ) {
    // Empty strings are treated as absent on BOTH sides: '' == '' must
    // never count as a match, or two unrelated patches whose server
    // omits ids/hashes as '' would alias each other and an upgrade
    // would be skipped as "already installed" forever.
    final sId = _nonEmptyOrNull(stored['patch_id']?.toString());
    final sHash = _nonEmptyOrNull(stored['patch_hash']?.toString());
    final oId = _nonEmptyOrNull(patchId);
    final oHash = _nonEmptyOrNull(patchHash);
    final idMatch = sId != null && sId == oId;
    final hashMatch = sHash != null && oHash != null && sHash == oHash;
    return idMatch || hashMatch;
  }

  static String? _nonEmptyOrNull(String? s) =>
      (s == null || s.isEmpty) ? null : s;

  /// Whether [patchId]/[patchHash] matches the locally quarantined
  /// rolled-back patch. Clears a stale marker when the server has moved
  /// on to a different patch, so the quarantine is never permanent.
  static bool _isPatchQuarantined({
    required String patchDir,
    required String? patchId,
    required String? patchHash,
  }) {
    final rbFile = File('$patchDir/rolled_back_patch');
    if (!rbFile.existsSync()) return false;
    try {
      final rb = jsonDecode(rbFile.readAsStringSync()) as Map<String, dynamic>;
      if (_identityMatches(rb, patchId, patchHash)) return true;
      // Different patch — the previously-bad one is superseded; drop it.
      rbFile.deleteSync();
      return false;
    } catch (_) {
      // Corrupt marker — clear it and don't block this patch.
      try {
        rbFile.deleteSync();
      } catch (_) {}
      return false;
    }
  }

  /// Whether the server-offered [patchId]/[patchHash] is the patch this
  /// device already installed — read from `installed_patch_identity.json`
  /// (written at install on Android and iOS, surviving the restart). Does NOT clear
  /// the file on mismatch: a different offer is a genuinely new patch to
  /// install, which will overwrite the identity anyway.
  ///
  /// Gated on the patch bytes still being present: EVERY rollback path
  /// (crash three-strike, the OTA kill switch, or a public `rollback()`)
  /// removes the patch file, so a surviving-but-stale identity must not
  /// block re-delivery of the same patch after it was reverted.
  static bool _isPatchAlreadyInstalled({
    required String patchDir,
    required String? patchId,
    required String? patchHash,
  }) {
    if (!File('$patchDir/$_patchFilename').existsSync()) return false;
    final f = File('$patchDir/installed_patch_identity.json');
    if (!f.existsSync()) return false;
    try {
      final stored = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      return _identityMatches(stored, patchId, patchHash);
    } catch (_) {
      // Corrupt — don't block a fresh install.
      return false;
    }
  }

  /// Whether the server-offered [patchId]/[patchHash] matches the patch
  /// currently PERSISTED ON DISK, read from `patch_info.json` — which
  /// may be a pending update awaiting restart, not necessarily the
  /// running module (that is `_loadedPatchId`/`_loadedPatchHash`). Used
  /// by the iOS upgrade check while a module is already loaded: a match
  /// means disk already holds the offer; anything missing or unreadable
  /// counts as NOT matching, because the safe consequence is
  /// re-persisting identical bytes — never discarding a genuinely new
  /// patch.
  @visibleForTesting
  static bool debugInstalledIdentityMatches({
    required String? patchDir,
    required String? patchId,
    required String? patchHash,
  }) {
    if (patchDir == null) return false;
    final f = File('$patchDir/patch_info.json');
    if (!f.existsSync()) return false;
    try {
      final stored = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      return _identityMatches(stored, patchId, patchHash);
    } catch (_) {
      return false;
    }
  }

  /// Persists `patch_info.json` for the just-installed iOS patch: the
  /// rollback paths read it to record which patch was bad, the upgrade
  /// check compares offers against it, and the cold-start reload
  /// re-verifies the on-disk bytes ([patchHash] is the container hash)
  /// and the engine compatibility ([engineAbi] is the fingerprint the
  /// patch was installed against). Best-effort.
  static void _writeIosPatchInfo(
    String patchDir,
    String? patchId,
    String patchHash, {
    String? engineAbi,
  }) {
    try {
      File('$patchDir/patch_info.json').writeAsStringSync(
        jsonEncode(<String, Object?>{
          'patch_id': patchId,
          'patch_hash': patchHash,
          'engine_abi': engineAbi,
          'installed_at': DateTime.now().toIso8601String(),
        }),
      );
    } catch (_) {}
  }

  /// Pure decision for whether the on-disk patch may be fed to the
  /// runtime at cold-start reload. Priority: engine-ABI compatibility
  /// first (an incompatible patch must not be loaded regardless of its
  /// integrity), then integrity. Absent, empty, or `'unknown'` metadata
  /// skips the corresponding check, so pre-`engine_abi` installs and
  /// older baselines degrade to loading exactly as before.
  @visibleForTesting
  static IosReloadGateDecision debugDecideReloadGate({
    required String? storedAbi,
    required String? liveAbi,
    required String? storedHash,
    required String? actualHash,
  }) {
    final sAbi = _nonEmptyOrNull(storedAbi);
    final sHash = _nonEmptyOrNull(storedHash);
    if (sAbi != null &&
        sAbi != 'unknown' &&
        liveAbi != null &&
        liveAbi != 'unknown' &&
        sAbi != liveAbi) {
      return IosReloadGateDecision.skipIncompatibleAbi;
    }
    if (sHash != null && actualHash != null && sHash != actualHash) {
      return IosReloadGateDecision.dropCorrupt;
    }
    return IosReloadGateDecision.load;
  }

  /// Pure decision for an offer that arrives while a module is already
  /// loaded (iOS). Extracted so the four-way branch the upgrade-deadlock
  /// fix hinges on is testable off-device. Priority order matters:
  /// an offer already persisted on disk is skipped without looking at
  /// its bytes (nothing would be written anyway), then malformed
  /// containers are rejected before they can overwrite the working
  /// patch, and only then is persist-silent vs persist-restart chosen.
  /// Whether a persist outcome must surface the restart banner (and
  /// fire `onUpdateReady`) rather than converge silently. Silent
  /// convergence is only honest when the offer IS the running module
  /// AND its app-facing content signal was not reverted this session
  /// (a kill-switch bounce clears [moduleResult] while the module stays
  /// resident — there a restart genuinely restores content).
  @visibleForTesting
  static bool debugPersistOutcomeShowsRestart({
    required IosLoadedSessionDecision decision,
    required bool contentRevertedThisSession,
  }) {
    return decision == IosLoadedSessionDecision.persistAndRestart ||
        contentRevertedThisSession;
  }

  /// Test-only window onto the resident-module state, so the
  /// "rollback keeps in-memory state true to the VM" behavior is
  /// assertable off-device.
  @visibleForTesting
  static bool get debugModuleLoadedForTesting => _moduleLoaded;

  @visibleForTesting
  static set debugModuleLoadedForTesting(bool value) {
    _moduleLoaded = value;
    if (!value) {
      _loadedPatchId = null;
      _loadedPatchHash = null;
      _contentRevertedThisSession = false;
    }
  }

  /// Test-only: forgets what this run of the app has loaded, as a restart
  /// of the app does — no module resident, and the run's one load not
  /// used. A real run of the app never forgets its load.
  @visibleForTesting
  static void debugForgetLoadedModule() {
    debugModuleLoadedForTesting = false;
    _loadAttemptedThisRun = false;
    _loadEnded = null;
  }

  @visibleForTesting
  static IosLoadedSessionDecision debugDecideLoadedSessionOffer({
    required bool offerMatchesDisk,
    required bool formatValid,
    required bool offerMatchesRunningModule,
  }) {
    if (offerMatchesDisk) {
      return IosLoadedSessionDecision.skipAlreadyInstalled;
    }
    if (!formatValid) {
      return IosLoadedSessionDecision.rejectMalformed;
    }
    return offerMatchesRunningModule
        ? IosLoadedSessionDecision.persistSilently
        : IosLoadedSessionDecision.persistAndRestart;
  }

  /// A stable, numeric per-install identifier for the `device_hash`
  /// query param. Persisted to the patch dir so it survives restarts;
  /// numeric so the server can both key its 15-minute per-device rate
  /// limit and bucket staged rollout (`device_hash % 100`). Best-effort:
  /// returns null when it can't be read/created, which simply leaves the
  /// param off — the server then skips the limiter, exactly as before.
  static String? _cachedDeviceHash;

  static Future<String?> _deviceHash() async {
    final cached = _cachedDeviceHash;
    if (cached != null) return cached;
    try {
      final patchDir = await _getPatchDir();
      if (patchDir == null) return null;
      final f = File('$patchDir/device_id');
      if (f.existsSync()) {
        final v = f.readAsStringSync().trim();
        if (v.isNotEmpty) return _cachedDeviceHash = v;
      }
      final rng = Random.secure();
      // A positive 63-bit int (two draws), as a decimal string.
      final id = (rng.nextInt(0x80000000) << 32) | rng.nextInt(0x100000000);
      Directory(patchDir).createSync(recursive: true);
      f.writeAsStringSync('$id');
      return _cachedDeviceHash = '$id';
    } catch (_) {
      return null;
    }
  }

  /// Records the just-installed patch's server identity in a file the
  /// engine's rollback does not delete (Android), so a later launch can
  /// quarantine it if the engine rolled it back. Best-effort.
  static void _recordInstalledIdentity({
    required String patchDir,
    required String? patchId,
    required String? patchHash,
  }) {
    try {
      File('$patchDir/installed_patch_identity.json').writeAsStringSync(
        jsonEncode(<String, Object?>{
          'patch_id': patchId,
          'patch_hash': patchHash,
          'installed_at': DateTime.now().toIso8601String(),
        }),
      );
    } catch (_) {
      // Non-fatal: without it the crash-loop still bottoms out at the
      // engine's three-strike rollback, just without the quarantine.
    }
  }

  /// If the engine left a rollback breadcrumb (`rollback_info.json`),
  /// quarantine the rolled-back patch — but only ONCE per breadcrumb. A
  /// breadcrumb that lingers offline (telemetry never acked) must not
  /// re-quarantine a good patch that was installed in the meantime, so
  /// the breadcrumb is flagged `quarantined` after the first promotion.
  /// Synchronous, best-effort, idempotent — safe to call more than once.
  ///
  /// The breadcrumb does not say which patch it is about: that is the
  /// patch on record when the engine wrote it. So this is called before
  /// anything replaces that record or takes it away: when the update
  /// flow starts, before an install is recorded, and before the
  /// store-install opt-out removes a patch — whichever comes first.
  ///
  /// Cross-component assumption: the native engine (`Updater::Rollback`)
  /// **replaces** `rollback_info.json` wholesale on each rollback, so a
  /// new bad patch always arrives as a fresh, unflagged breadcrumb. If a
  /// future engine ever did a read-modify-write that preserved unknown
  /// keys, a stale `quarantined` flag would make this early-return and
  /// the new bad patch would fall back to the engine's three-strike
  /// protection instead of being quarantined.
  static void _quarantineFromBreadcrumb(String patchDir) {
    try {
      final marker = File('$patchDir/rollback_info.json');
      if (!marker.existsSync()) return;
      final info =
          jsonDecode(marker.readAsStringSync()) as Map<String, dynamic>;
      if (info['quarantined'] == true) return;
      // Flag the breadcrumb BEFORE promoting, so this is all-or-nothing:
      // if the flag write throws, we return WITHOUT consuming the identity
      // (a later boot retries cleanly). The alternative order could leave
      // the breadcrumb unflagged AND the identity consumed — and if a good
      // patch were installed before the next boot, the still-live
      // breadcrumb would then quarantine that good patch.
      info['quarantined'] = true;
      marker.writeAsStringSync(jsonEncode(info));
      _promoteRolledBackIdentity(patchDir);
    } catch (_) {
      // Best-effort; the three-strike rollback still protects the device.
    }
  }

  /// Promotes the surviving install-time identity into the
  /// `rolled_back_patch` marker, then consumes the identity file. Called
  /// when the engine's rollback breadcrumb is detected on Android.
  static void _promoteRolledBackIdentity(String patchDir) {
    try {
      final idFile = File('$patchDir/installed_patch_identity.json');
      if (!idFile.existsSync()) return;
      final id = jsonDecode(idFile.readAsStringSync()) as Map<String, dynamic>;
      File('$patchDir/rolled_back_patch').writeAsStringSync(
        jsonEncode(<String, Object?>{
          'patch_id': id['patch_id'],
          'patch_hash': id['patch_hash'],
          'rolled_back_at': DateTime.now().toIso8601String(),
        }),
      );
      idFile.deleteSync();
    } catch (_) {
      // Best-effort quarantine; the three-strike rollback still protects
      // the device even if this fails.
    }
  }

  /// In-memory cache of the running app's baseline hash.
  /// Computed lazily on first use and reused for the rest of the
  /// session, since the AOT snapshot can't change while the app is
  /// running.
  static String? _cachedBaselineHash;

  /// When the last hash computation failed (null result), the failure is
  /// remembered here so one check cycle doesn't pay the platform-channel
  /// timeout twice — [checkAndInstall] computes the hash at both the query
  /// step and the soft-gate step. Retried after [_baselineHashRetryAfter]:
  /// a transient first-boot failure (slow storage, cold cache) must not
  /// disable the baseline gate for the whole session.
  static DateTime? _baselineHashFailedAt;

  /// How long a failed hash computation short-circuits before retrying.
  static const Duration _baselineHashRetryAfter = Duration(minutes: 1);

  /// In-flight hash computation, shared so concurrent callers don't stack
  /// duplicate platform-channel invocations (and duplicate native hashing
  /// threads) while one is already running.
  static Future<String?>? _baselineHashInFlight;

  /// Test-only: forces the Android branch of the baseline-hash path in
  /// host unit tests, where `Platform.isAndroid` is always false.
  @visibleForTesting
  static bool debugForceAndroidPlatform = false;

  /// Test-only: makes this an iOS build as far as the client can tell,
  /// in host unit tests, where `Platform.isIOS` is always false.
  @visibleForTesting
  static bool debugForceIosPlatform = false;

  /// Whether this is an iOS build.
  static bool get _isIOS => debugForceIosPlatform || Platform.isIOS;

  /// Baseline-hash mismatch pairs (`expected|actual`) already reported to
  /// the server this session, so periodic checks don't repeat identical
  /// telemetry every poll cycle.
  static final Set<String> _reportedBaselineMismatches = <String>{};

  /// Test-only: clears what a run of the app remembers from one update
  /// check to the next — the baseline hash and the other cached lookups,
  /// which configuration the server last answered, and whether the app
  /// has left store installs to the store — so each test starts as a
  /// fresh run.
  @visibleForTesting
  static void debugResetBaselineHashCache() {
    _cachedBaselineHash = null;
    _baselineHashFailedAt = null;
    _baselineHashInFlight = null;
    _reportedBaselineMismatches.clear();
    _installSource.value = null;
    _installSourceOverdue = false;
    _installerLookup = null;
    _cachedDeviceHash = null;
    _cachedPatchDir = null;
    _settledTarget = null;
    _storeOptOutDeclared = false;
    _storeOptOutRemovalMade = false;
  }

  /// Test-only wrappers for the rolled-back-patch quarantine helpers.
  @visibleForTesting
  static bool debugIsPatchQuarantined({
    required String patchDir,
    required String? patchId,
    required String? patchHash,
  }) =>
      _isPatchQuarantined(
        patchDir: patchDir,
        patchId: patchId,
        patchHash: patchHash,
      );

  @visibleForTesting
  static void debugRecordInstalledIdentity({
    required String patchDir,
    required String? patchId,
    required String? patchHash,
  }) =>
      _recordInstalledIdentity(
        patchDir: patchDir,
        patchId: patchId,
        patchHash: patchHash,
      );

  @visibleForTesting
  static void debugPromoteRolledBackIdentity(String patchDir) =>
      _promoteRolledBackIdentity(patchDir);

  @visibleForTesting
  static void debugQuarantineFromBreadcrumb(String patchDir) =>
      _quarantineFromBreadcrumb(patchDir);

  @visibleForTesting
  static bool debugIsPatchAlreadyInstalled({
    required String patchDir,
    required String? patchId,
    required String? patchHash,
  }) =>
      _isPatchAlreadyInstalled(
        patchDir: patchDir,
        patchId: patchId,
        patchHash: patchHash,
      );

  @visibleForTesting
  static Future<String?> debugDeviceHash() => _deviceHash();

  /// Cached distribution-proof baseline UUID (see [_readBaselineId]).
  static String? _cachedBaselineId;

  /// Whether this build runs on Android: the one platform with a Play
  /// Store to be installed from.
  static bool get _onAndroid => debugForceAndroidPlatform || Platform.isAndroid;

  /// The device's word on where this build was installed from, once it
  /// is in and for the rest of the app run: `true` for the Play Store,
  /// `false` for anywhere else. A notifier, so that [CodePushOverlay]
  /// hears it arrive.
  static final ValueNotifier<bool?> _installSource = ValueNotifier<bool?>(null);

  /// What is known about where this build was installed from: `true`
  /// for the Play Store, `false` for anywhere else, `null` while the
  /// device has not said. Always `false` off Android, where the device
  /// is not asked.
  static bool? get _fromPlayStore => _onAndroid ? _installSource.value : false;

  /// The lookup of the installer source that the next caller of
  /// [_installSourceAnswer] waits on, while there is one to wait on.
  static Future<bool>? _installerLookup;

  /// How long a caller of [_installSourceAnswer] waits for the platform
  /// side to answer.
  static const Duration _installerLookupLimit = Duration(seconds: 2);

  /// Whether this build is known to have been installed by the Google
  /// Play Store.
  ///
  /// Backs [init]'s `disableOnPlayStoreInstalls`: developers who want
  /// store-only updates for Play-installed builds set that flag, and
  /// the installer decides whether it applies to the running install —
  /// for the session [init] starts and for every update check after it.
  /// Only meaningful on Android; false elsewhere. Also false while the
  /// device has not said — which the option does not take for "not a
  /// store install": it keeps updates off until the device answers (see
  /// [_storeOptOutKeepsUpdatesOff]).
  @visibleForTesting
  static Future<bool> isPlayStoreInstall() async =>
      await _installSourceAnswer() ?? false;

  /// Where the device says this build was installed from: `true` for
  /// the Play Store, `false` for anywhere else, and `null` when it has
  /// not said — no answer within [_installerLookupLimit] of this call,
  /// or the platform side could not be asked (a slow first boot, a
  /// torn-down messenger, a build without the plugin). `false` at once
  /// off Android.
  ///
  /// An answer is remembered for the rest of the app run — also one
  /// that arrives after the caller it was for has stopped waiting; a
  /// failure is not, so the next caller asks again.
  static Future<bool?> _installSourceAnswer() async {
    if (!_onAndroid) return false;
    final known = _installSource.value;
    if (known != null) return known;
    Future<bool>? lookup;
    try {
      lookup = _installerLookup ??= _lookUpInstaller();
      return await lookup.timeout(_installerLookupLimit);
    } catch (_) {
      // No answer in time, or none to be had. Nothing is remembered, so
      // the next caller asks again instead of the whole run being held
      // to this one. A lookup that is still out is left to finish, and
      // what it answers is remembered — it may be in by now, from a
      // lookup an earlier caller gave up on.
      if (identical(_installerLookup, lookup)) _installerLookup = null;
      final answer = _installSource.value;
      // With the option set, this caller goes on as if the app might
      // have come from the store. What that leaves undone is done when
      // the answer comes (see [_installSourceKnown]).
      if (answer == null && _storeOptOutDeclared) _installSourceOverdue = true;
      return answer;
    }
  }

  /// Asks the platform side where the app was installed from, and
  /// remembers what it says however long that takes. Completes with an
  /// error when the platform side cannot be asked.
  static Future<bool> _lookUpInstaller() async {
    final installer =
        await _pluginChannel.invokeMethod<String>('getInstallerSource');
    // Another lookup may have answered while this one was out.
    final known = _installSource.value;
    if (known != null) return known;
    final fromPlayStore = installer == 'com.android.vending';
    _installSource.value = fromPlayStore;
    _installSourceKnown(fromPlayStore);
    return fromPlayStore;
  }

  /// The device has said where the app was installed from. A caller
  /// that was still waiting for the answer acts on it by itself; this
  /// is for what callers that had stopped waiting left undone.
  ///
  /// The Play Store: updates are off for this install. [status] says
  /// so, a patch that is on the device — left alone while the answer
  /// was open — is removed, and a report that was held back is dropped
  /// for good (see [_removePatchKeptOff]).
  ///
  /// Anywhere else: updates are on. The running session sends the
  /// report it held back and makes the check that was stopped.
  static void _installSourceKnown(bool fromPlayStore) {
    final overdue = _installSourceOverdue;
    _installSourceOverdue = false;
    if (fromPlayStore) {
      if (overdue) {
        _leaveStoppedStatus(keptOffByStoreOptOut: true);
        if (!_storeOptOutRemovalMade) unawaited(_removePatchKeptOff());
      }
      return;
    }
    final session = _activeSession;
    if (session == null) return;
    if (session.reportHeld) {
      session.reportHeld = false;
      unawaited(_reportPendingNativeRollback(
        serverUrl: session.target.serverUrl,
        appId: session.target.appId,
      ));
    }
    _takeUpHeldCheck(session);
  }

  /// Makes the check that was stopped for [session] while the device
  /// had not said where the app was installed from: once, after any
  /// check that is running now — and not at all when that one turns out
  /// to be a check about the session's configuration that the opt-out
  /// lets through (see [_UpdateSession.checkHeld]).
  static void _takeUpHeldCheck(_UpdateSession session) {
    if (!identical(_activeSession, session) || !session.checkHeld) return;
    final running = _checkDone;
    if (running != null) {
      unawaited(running.future.then((_) => _takeUpHeldCheck(session)));
      return;
    }
    unawaited(checkAndInstall(
      serverUrl: session.target.serverUrl,
      appId: session.target.appId,
      releaseVersion: session.target.releaseVersion,
      channel: session.target.channel,
      onUpdateReady: session.onUpdateReady,
    ));
  }

  /// Read the distribution-proof baseline UUID from Info.plist
  /// (`FCPBaselineId` key, written by `fcp codepush release`).
  /// Returns null when the key is absent (older CLI or non-iOS).
  static Future<String?> _readBaselineId() async {
    if (_cachedBaselineId != null) return _cachedBaselineId;
    try {
      if (!_isIOS) return null;
      final id = await _pluginChannel
          .invokeMethod<String>('getBaselineId')
          .timeout(const Duration(seconds: 2));
      if (id != null && id.isNotEmpty) {
        _cachedBaselineId = id;
        return id;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Returns the SHA-256 hex of the currently-running baseline's
  /// `App.framework/App` (iOS) or `libapp.so` (Android).
  ///
  /// This is the authoritative identity of the Dart code that's
  /// loaded into the VM — bumping any Dart package (including this
  /// one) changes the AOT class layout and produces a different
  /// hash. We use it as the compatibility key for patches:
  /// if `sha256(running baseline) != sha256(baseline the patch was
  /// built against)`, the patch's class offsets are wrong and
  /// `ui.codePushLoadModule` will abort the VM on the first class
  /// allocation. The check at the top of [checkAndInstall] refuses
  /// to load a patch whose recorded baseline hash disagrees with
  /// this value.
  ///
  /// Cached in memory after first computation. Hashing the few-MB
  /// AOT blob takes ~20–50 ms on a modern device — once per session
  /// is fine. On iOS the blob is read from the app bundle; on Android
  /// it is read from the platform side.
  ///
  /// Failures are memoized briefly (see [_baselineHashFailedAt]) and
  /// concurrent callers share one in-flight computation, so a device that
  /// can't produce a hash pays the platform-channel timeout at most once
  /// per retry window instead of on every call.
  static Future<String?> _computeBaselineHash() {
    if (_cachedBaselineHash != null) {
      return Future.value(_cachedBaselineHash);
    }
    final failedAt = _baselineHashFailedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < _baselineHashRetryAfter) {
      return Future.value(null);
    }
    return _baselineHashInFlight ??=
        _computeBaselineHashUncached().then((hash) {
      if (hash == null) _baselineHashFailedAt = DateTime.now();
      return hash;
    }).whenComplete(() => _baselineHashInFlight = null);
  }

  static Future<String?> _computeBaselineHashUncached() async {
    try {
      if (debugForceAndroidPlatform || Platform.isAndroid) {
        // Android packages the AOT snapshot as lib/<abi>/libapp.so inside
        // the APK; the platform side reads and hashes it. Generous timeout:
        // a first-boot hash of a multi-MB entry on slow storage with a cold
        // page cache can take several seconds.
        final hash = await _pluginChannel
            .invokeMethod<String>('getAppLibHash')
            .timeout(const Duration(seconds: 10));
        if (hash != null && hash.isNotEmpty) {
          _cachedBaselineHash = hash;
          return hash;
        }
        return null;
      }
      if (!_isIOS) return null;

      // On iOS, Platform.resolvedExecutable points at
      // `Runner.app/Runner`. Its sibling at
      // `Runner.app/Frameworks/App.framework/App` is the Dart AOT
      // snapshot — the file whose bytes define the class layout.
      final executablePath = Platform.resolvedExecutable;
      if (executablePath.isEmpty) return null;
      final runnerFile = File(executablePath);
      final bundleDir = runnerFile.parent.path;
      final appFrameworkPath = '$bundleDir/Frameworks/App.framework/App';
      final appFrameworkFile = File(appFrameworkPath);
      if (!appFrameworkFile.existsSync()) return null;

      // Stream + incremental digest keeps peak memory bounded even
      // though the file is only a few MB. sha256.bind(stream) is the
      // idiomatic async streaming form from package:crypto.
      final digest = await sha256.bind(appFrameworkFile.openRead()).first;
      _cachedBaselineHash = digest.toString();
      return _cachedBaselineHash;
    } catch (_) {
      // Hashing must never crash the app. If we can't compute the
      // hash for any reason, return null and let callers fall back
      // to their existing logic.
      return null;
    }
  }

  // ── Low-level engine API ────────────────────────────────────────

  /// Asks the engine whether an update is available; on current engines
  /// it reports none.
  ///
  /// This call does not contact the update server, and the engines
  /// available today answer "no update" whether or not the server has a
  /// patch for this app. To ask the server — and to download and install
  /// what it offers — use [init] or [CodePushOverlay], or call
  /// [checkAndInstall] yourself. There is no check-only replacement.
  ///
  /// Throws [CodePushException] on any failure — including on engines
  /// without code push, where the underlying channel is missing. To test
  /// for that case without throwing, use [hasCodePushEngine] (2s timeout,
  /// returns `false` rather than throwing) — e.g. to hide update UI on a
  /// baseline that wasn't built for code push. For a failure-soft way to
  /// learn when a patch is ready, pass `onUpdateReady:` to [init] or
  /// [checkAndInstall] instead — note that those download and install the
  /// patch before the callback fires, unlike this call, which only asks
  /// the engine.
  @Deprecated(
    'Does not contact the update server; on current engines it reports '
    'no update. Use CodePush.init or CodePushOverlay, or call '
    'CodePush.checkAndInstall, instead.',
  )
  static Future<UpdateInfo> checkForUpdate() async {
    try {
      final Map<String, dynamic>? result = await _channel
          .invokeMapMethod<String, dynamic>('CodePush.checkForUpdate');
      if (result == null) {
        throw CodePushException(
          'Failed to check for update: no response from engine.',
        );
      }
      return UpdateInfo(
        isUpdateAvailable: result['isUpdateAvailable'] == true,
        patchVersion: result['patchVersion']?.toString(),
        downloadSize: result['downloadSize'] is int
            ? result['downloadSize'] as int
            : null,
      );
    } on CodePushException {
      rethrow;
    } catch (e) {
      throw CodePushException('Update check failed: $e');
    }
  }

  /// Installs a patch from raw bytes.
  ///
  /// The [patchBytes] must be a valid `.vmcode` file. The engine verifies
  /// the patch integrity (SHA-256 hash, optional RSA signature) before
  /// installing it.
  ///
  /// The patch takes effect on the next cold restart.
  ///
  /// Once the app has set [init]'s `disableOnPlayStoreInstalls`, this
  /// call installs nothing on a build installed from the Play Store,
  /// nor while the device has not said where the app was installed
  /// from — it waits up to two seconds for the answer. It throws a
  /// [CodePushException] instead. An install that was already under
  /// way when the option was set is taken out again, and the call
  /// throws.
  static Future<void> installPatch(Uint8List patchBytes) async {
    if (_storeOptOutDeclared && await _storeOptOutKeepsUpdatesOff()) {
      throw _installRefused();
    }
    await _installPatchOnEngine(patchBytes);
    // The option may have been set while the install was under way. The
    // patch is in place all the same, and is taken out again.
    if (_storeOptOutDeclared &&
        await _storeOptOutKeepsUpdatesOff(installLanded: true)) {
      throw _installRefused();
    }
  }

  /// [installPatch] without a word about the store-install opt-out: for
  /// [checkAndInstall], which asks about it on either side of the call.
  static Future<void> _installPatchOnEngine(Uint8List patchBytes) async {
    final String base64Data = base64Encode(patchBytes);
    final result = await _channel.invokeMethod<dynamic>(
      'CodePush.installPatch',
      <String>[base64Data],
    );
    if (result != true) {
      throw CodePushException(
        'Failed to install patch${result is String ? ": $result" : ""}',
      );
    }
  }

  /// What [installPatch] throws on an install the store-install opt-out
  /// keeps updates off for, with the reason left in [status] as well.
  static CodePushException _installRefused() {
    _leaveStoppedStatus(keptOffByStoreOptOut: true);
    return CodePushException(
      _fromPlayStore == true
          ? 'Patch not installed: disableOnPlayStoreInstalls leaves this '
              'Play Store install to the store.'
          : 'Patch not installed: disableOnPlayStoreInstalls is set, and '
              'the device has not said where the app was installed from.',
    );
  }

  /// Returns information about the currently installed patch, or null if
  /// no patch is active.
  static Future<PatchInfo?> get currentPatch async {
    final Map<String, dynamic>? result = await _channel
        .invokeMapMethod<String, dynamic>('CodePush.getCurrentPatch');
    if (result == null) return null;
    return PatchInfo(
      version: result['version'] as String,
      installedAt: DateTime.fromMillisecondsSinceEpoch(
        result['installedAt'] as int,
      ),
    );
  }

  /// Returns whether the app is currently running with a code push patch.
  ///
  /// Returns `false` if the code push engine is not available. This reads the
  /// engine channel, which is disabled on **iOS**, so it always returns `false`
  /// on iOS even while a patch is active — use [moduleResult] for an iOS patch
  /// signal.
  static Future<bool> get isPatched async {
    try {
      return await _channel.invokeMethod<bool>('CodePush.isPatched') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Rolls back to the previous version by removing the active patch.
  /// Takes effect on next cold restart. On iOS (where the engine updater
  /// is disabled), removes the patch file directly from Dart.
  ///
  /// A deliberate rollback also QUARANTINES the removed patch (on the
  /// iOS Dart-side path; Android's engine-side rollback does its own
  /// bookkeeping via the rollback breadcrumb): without that, the very
  /// next update check would silently re-deliver the same patch while
  /// the server still offers it, undoing this call minutes later. The
  /// quarantine clears automatically once the server offers a
  /// different patch.
  static Future<void> rollback() => _rollbackInternal(quarantine: true);

  /// [quarantine] is false for the OTA kill switch: there the server
  /// has stopped offering, and a later re-enable must be able to resume
  /// service with the SAME patch — a marker would block that until an
  /// unrelated patch shipped.
  static Future<void> _rollbackInternal({required bool quarantine}) async {
    // Whatever was pending a restart is being removed — the
    // already-installed branch must stop re-announcing it (#30 latch).
    _installPendingRestart = false;
    _pendingRestartAnnouncedEpoch = -1;
    // Try engine-side rollback first (works on Android/desktop).
    try {
      final bool? success = await _channel.invokeMethod<bool>(
        'CodePush.rollback',
      );
      if (success == true) return;
    } catch (_) {}

    // Dart-side rollback for iOS (engine updater is null).
    final patchDir = await _getPatchDir();
    if (patchDir == null) {
      throw CodePushException('No patch directory configured.');
    }
    final patchFile = File('$patchDir/$_patchFilename');
    if (!patchFile.existsSync()) {
      throw CodePushException('No active patch to roll back.');
    }
    if (quarantine) {
      // Record the identity BEFORE deleting patch_info below — the
      // loaded-session running-module match would otherwise re-persist
      // a patch the caller explicitly removed (see [rollback]).
      try {
        final info = _readInstalledPatchInfo(patchDir);
        if (info != null) {
          File('$patchDir/rolled_back_patch').writeAsStringSync(
            jsonEncode(<String, Object?>{
              'patch_id': info['patch_id'],
              'patch_hash': info['patch_hash'],
              'rolled_back_at': DateTime.now().toIso8601String(),
            }),
          );
        }
      } catch (_) {}
    }
    // Delete both the current (patch.bytecode) and legacy (patch.vmcode)
    // filenames — mirroring the auto-rollback paths — so a device
    // upgraded from an old SDK can't keep a stale artifact through a
    // deliberate rollback.
    for (final name in const ['patch.bytecode', 'patch.vmcode']) {
      final f = File('$patchDir/$name');
      if (f.existsSync()) f.deleteSync();
    }
    final infoFile = File('$patchDir/patch_info.json');
    if (infoFile.existsSync()) infoFile.deleteSync();
    // installed_patch_identity.json deliberately SURVIVES this delete:
    // the already-installed skip is gated on the patch FILE existing,
    // so a surviving identity cannot block re-delivery — and on
    // Android it is the quarantine-promotion source. If that
    // file-exists gate ever moves, revisit this reliance.
    _iosResetBootCounter(patchDir);
    // In-memory state: a loaded module CANNOT be unloaded from the
    // running VM — the disk is clean, but the module stays resident
    // until the next cold start (which is exactly what this method's
    // doc has always promised). _moduleLoaded and the loaded identity
    // must keep telling that truth: clearing them here would let a
    // same-session install take the fresh-load path, and a second
    // loadModule into this VM throws — the failure handler would then
    // quarantine the NEW patch, losing a healthy update until the
    // server ships a different one. With the flag intact, a later
    // offer goes through the persist-don't-load branch (and a
    // re-offer of the still-resident patch converges silently via the
    // running-module identity).
    //
    // moduleResult IS cleared: it is the app-facing content signal,
    // and apps keying UI off it should revert immediately — the
    // kill-switch UX — even though the code stays resident.
    if (_moduleLoaded) {
      status.value = 'Patch removed — active until restart';
      // Remember that the app-facing content was reverted while the
      // module stays resident: a later "persist silently" convergence
      // (kill-switch bounce re-offering the resident patch) is NOT
      // restart-neutral in that state — a restart restores the content
      // — so the restart banner must fire. Cleared on successful load.
      _contentRevertedThisSession = true;
    }
    moduleResult.value = null;
  }

  /// Returns the release version string from the engine config.
  static Future<String> get releaseVersion async {
    return await _channel.invokeMethod<String>('CodePush.getReleaseVersion') ??
        '';
  }

  /// Asks the engine to download and apply the latest patch; on current
  /// engines it downloads nothing and throws.
  ///
  /// The engines available today answer that nothing was applied, so
  /// this call throws [CodePushException] (a [MissingPluginException] on
  /// engines without code push). To download and install the patch the
  /// server offers, use [init] or [CodePushOverlay], or call
  /// [checkAndInstall] yourself.
  @Deprecated(
    'On current engines it downloads nothing and throws. '
    'Use CodePush.init or CodePushOverlay, or call '
    'CodePush.checkAndInstall, instead.',
  )
  static Future<void> downloadAndApply() async {
    final result = await _channel.invokeMethod<bool>(
      'CodePush.downloadAndApply',
    );
    if (result != true) {
      throw CodePushException('Failed to download and apply patch.');
    }
  }

  /// Meant to remove old patch files and return how many were removed;
  /// on current engines it never returns a value.
  ///
  /// No engine available today answers this call, so it throws a
  /// [MissingPluginException]. It has no replacement.
  @Deprecated(
    'On current engines it never returns a value. '
    'There is no replacement.',
  )
  static Future<int> cleanupOldPatches() async {
    return await _channel.invokeMethod<int>('CodePush.cleanupOldPatches') ?? 0;
  }

  /// Meant to return the number of installed patches; on current
  /// engines it never returns a value.
  ///
  /// No engine available today answers this getter, so it throws a
  /// [MissingPluginException]. It has no replacement.
  @Deprecated(
    'On current engines it never returns a value. '
    'There is no replacement.',
  )
  static Future<int> get patchCount async {
    return await _channel.invokeMethod<int>('CodePush.getPatchCount') ?? 0;
  }

  /// Calls [checkForUpdate] every [interval], and [onUpdateAvailable]
  /// when it reports an update; on current engines it never does.
  /// Returns a [Timer] that can be cancelled to stop checking.
  ///
  /// [checkForUpdate] does not contact the update server, and the
  /// engines available today report no update, so [onUpdateAvailable] is
  /// not called. For periodic checks use [init] (its `interval`) or
  /// [CodePushOverlay].
  @Deprecated(
    'On current engines its callback is never called: checkForUpdate '
    'reports no update. Use CodePush.init or CodePushOverlay for '
    'periodic checks instead.',
  )
  static Timer checkForUpdatePeriodically({
    required Duration interval,
    required void Function(UpdateInfo update) onUpdateAvailable,
  }) {
    return Timer.periodic(interval, (_) async {
      try {
        final info = await checkForUpdate();
        if (info.isUpdateAvailable) {
          onUpdateAvailable(info);
        }
      } catch (_) {}
    });
  }

  // ── Private helpers ─────────────────────────────────────────────

  /// iOS-only: write patch directly from Dart to bypass engine C++ file I/O
  /// which breaks Apple Clang LTO.
  static Future<void> _installPatchFromDart(Uint8List patchBytes) async {
    // Ask the engine for its configured patch directory path.
    final patchDir = await _channel.invokeMethod<String>(
      'CodePush.getPatchDir',
    );
    if (patchDir == null || patchDir.isEmpty) {
      throw CodePushException('Engine returned no patch directory.');
    }

    final dir = Directory(patchDir);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }

    // Write-to-tmp then rename: a process kill mid-write must never
    // leave a truncated container at the final path — the next boot
    // would roll back and quarantine whatever patch `patch_info.json`
    // currently names, which may be the GOOD running patch. An orphaned
    // `.tmp` is harmless (never loaded) and is reaped opportunistically
    // by the next install or the native stale-bundle cleanup.
    final tmp = File('$patchDir/$_patchFilename.tmp');
    await tmp.writeAsBytes(patchBytes, flush: true);
    tmp.renameSync('$patchDir/$_patchFilename');
  }

  static String get _platform {
    if (_isIOS) return 'ios';
    if (Platform.isAndroid) return 'android';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    if (Platform.isWindows) return 'windows';
    return 'unknown';
  }

  // ── Crash protection ──────────────────────────────────────────────

  /// Runs crash protection on startup.
  ///
  /// On iOS, the engine's C++ Updater is disabled (Apple Clang LTO issue),
  /// so we handle the boot counter entirely in Dart. On other platforms,
  /// the engine handles it natively — we just start the launch timer so
  /// Dart can signal success back via the platform channel.
  /// iOS-only: unwraps a patch container and hands its payload to the
  /// runtime, latching success or rolling back on failure.
  ///
  /// Shared by both routes that can load a patch — the post-download
  /// install and the startup reload — so the two can never drift. This
  /// is the most failure-sensitive code in the SDK: one copy only.
  ///
  /// It is also the only place that asks the runtime to load a patch,
  /// and it records that this run has had its one load
  /// ([_loadAttemptedThisRun]) immediately before asking. Each caller
  /// checks [_loadSpent] with nothing awaited between that check and
  /// this call, and nothing is awaited in here before the runtime is
  /// asked — so a run of the app never asks twice, whatever else is in
  /// flight.
  ///
  /// [origin] is recorded in the on-device debug log so a failure can
  /// be attributed to the install or the reload route.
  static Future<bool> _iosLoadPayload({
    required Uint8List container,
    required String? patchDir,
    required String? patchId,
    required String serverUrl,
    required String appId,
    required String origin,
  }) async {
    // Set when the runtime is asked; completed when this is done with the
    // answer, whatever it is.
    Completer<void>? loadEnded;
    try {
      final payload = debugExtractIosPayload(container);
      if (patchDir != null) {
        _iosAppendDebugLog(
          patchDir,
          'BEFORE_LOAD origin=$origin patchId=$patchId '
          'bytes=${container.length} payload=${payload?.length}',
        );
      }

      // Format guard: reject a payload that doesn't match the expected
      // iOS marker before handing it to the runtime. A mismatched or
      // truncated payload cannot load cleanly, so delete it and surface
      // an upgrade hint instead.
      if (payload == null) {
        if (patchDir != null) {
          _iosAppendDebugLog(
            patchDir,
            'HEADER_MISMATCH origin=$origin patchId=$patchId '
            'bytes=${container.length}',
          );
        }
        await _iosImmediateRollback(
          serverUrl: serverUrl,
          appId: appId,
          patchId: patchId,
          failedHash: sha256.convert(container).toString(),
          errorMessage: 'Patch format mismatch — rejected before load',
        );
        // Written after the awaited rollback (file deletes + telemetry
        // POST) so this upgrade hint is the last write this method
        // makes. The single-flight guard is not held here (the install
        // path returns this future without awaiting it, and cold-boot /
        // reload callers never take the guard), so a concurrent full
        // check can still overwrite it later — best-effort ordering,
        // not a guarantee.
        status.value = 'Patch format is unexpected — rolling back. '
            'Upgrade flutter_compile to the latest version and '
            'rebuild the patch.';
        return false;
      }

      status.value = 'Loading module...';
      if (patchDir != null) {
        _iosAppendDebugLog(
          patchDir,
          'CALL_LOAD origin=$origin patchId=$patchId '
          'payload=${payload.length}',
        );
      }
      // Invoke the runtime hook exposed by the code-push-capable
      // engine. Callers guarantee the hook exists (install MATCHES the
      // server's fingerprint before downloading; reload verifies the
      // stored engine ABI against the live probe before reading).
      //
      // Return-value semantics: the hook throws on real load failures
      // (bad format, verification failure, etc.). Any non-throw return
      // — including `null` — is a successful load. `null` in particular
      // comes back when the payload loaded cleanly but had no entry
      // point to invoke (for example, a delta whose contents are all
      // already present in the baseline). That is a valid no-op, not a
      // failure, and must NOT trigger rollback — rolling back would
      // cause the next check to re-download, re-load, and loop tightly.
      //
      // Whatever comes of it, this run of the app has now had its one
      // load.
      _loadAttemptedThisRun = true;
      loadEnded = _loadEnded = Completer<void>();
      final loadOverride = debugLoadModuleOverride;
      final Object? rawResult;
      if (loadOverride != null) {
        rawResult = await loadOverride(Uint8List.fromList(payload));
      } else {
        rawResult = await ui
            // ignore: undefined_function
            .codePushLoadModule(Uint8List.fromList(payload));
      }

      // A `false` return is the one non-throw value we refuse: no
      // engine build uses it to mean success, so if one ever signals
      // failure this way, latching success here would mark a bad patch
      // active AND clear its quarantine marker below. Throwing routes
      // it through the normal rollback path.
      if (rawResult == false) {
        throw StateError('module load reported failure');
      }

      // Auto-parse JSON strings into Map/List for structured data.
      Object? result = rawResult;
      if (rawResult is String) {
        try {
          final parsed = jsonDecode(rawResult);
          if (parsed is Map || parsed is List) result = parsed;
        } catch (_) {
          // Not JSON — keep as raw string.
        }
      }
      _moduleLoaded = true;
      _loadedPatchId = patchId;
      _loadedPatchHash = sha256.convert(container).toString();
      _contentRevertedThisSession = false;
      moduleResult.value = result;
      status.value = statusPatchActive;
      // Clear any previous rollback marker — this patch works.
      if (patchDir != null) {
        try {
          final rbFile = File('$patchDir/rolled_back_patch');
          if (rbFile.existsSync()) rbFile.deleteSync();
        } catch (_) {}
        _iosAppendDebugLog(
          patchDir,
          'AFTER_LOAD origin=$origin patchId=$patchId result=$result '
          'moduleLoaded=$_moduleLoaded',
        );
      }
      print(
        '[CP] MODULE LOADED OK ($origin) — result=$result '
        'moduleLoaded=$_moduleLoaded',
      );
      return true;
    } catch (e) {
      if (patchDir != null) {
        _iosAppendDebugLog(
          patchDir,
          'LOAD_THROW origin=$origin patchId=$patchId error=$e',
        );
      }
      print('[CP] MODULE LOAD THREW ($origin) — $e');
      // Real load failure. Delete immediately instead of waiting for
      // the three-strike auto-rollback.
      await _iosImmediateRollback(
        serverUrl: serverUrl,
        appId: appId,
        patchId: patchId,
        failedHash: sha256.convert(container).toString(),
        errorMessage: 'Patch load threw $e — deleted immediately',
      );
      // Terminal status goes after the awaited rollback so it is the
      // last write this method makes. The single-flight guard is not
      // held on this path, so a concurrent full check can still
      // overwrite it later — best-effort ordering, not a guarantee.
      status.value = 'Module error: $e — rolling back patch';
      return false;
    } finally {
      loadEnded?.complete();
    }
  }

  /// iOS-only: loads the already-installed patch from disk at startup.
  ///
  /// The engine maps patches at boot on Android/desktop; on iOS the
  /// patch is handed to the runtime from Dart, so it must be re-loaded
  /// on every launch. No network is involved — this is what makes an
  /// installed patch survive a restart and work offline.
  ///
  /// Never throws: any failure either rolls the patch back (a real load
  /// failure) or leaves the baseline running.
  static Future<void> _iosReloadInstalledPatch({
    required String serverUrl,
    required String appId,
  }) async {
    if (!_isIOS) return;
    // A run of the app gets one load, and a session that starts later in
    // the run may find it used: the patch on disk is then one saved
    // since, and it waits for the next launch. If that load has not
    // ended yet, the session waits for it here: its launch timer starts
    // when this returns, and a launch is not a good one while a patch is
    // still loading.
    try {
      if (_loadSpent) {
        await _loadEnded?.future;
        return;
      }
      final patchDir = await _getPatchDir();
      if (patchDir == null) return;
      final patchFile = File('$patchDir/$_patchFilename');
      if (!patchFile.existsSync()) return;

      // The runtime hook only exists on a code-push-capable engine.
      // Without it no load is possible, so release the strike that
      // _runCrashProtection just recorded — three launches on a stock
      // engine must not quarantine a patch that was never attempted.
      final liveAbi = await _probeEngineFingerprint();
      if (liveAbi == null) {
        _iosResetBootCounter(patchDir);
        return;
      }

      final info = _readInstalledPatchInfo(patchDir);
      final patchId = info?['patch_id']?.toString();

      final container = await patchFile.readAsBytes();

      // Re-check BEFORE acting on the gate: a resume-triggered
      // checkAndInstall can install and load a patch while the probe /
      // file read were in flight. Without this, the stale `info` read
      // above could be compared against the freshly-installed container
      // — a false dropCorrupt verdict that would DELETE the good patch
      // (and a second load on the load path would throw and quarantine
      // the wrong patch). The same goes when that load failed, or has
      // not ended yet: the run's one load is used either way, and one
      // that has not ended is waited for, as above.
      if (_loadSpent) {
        await _loadEnded?.future;
        return;
      }

      final gate = debugDecideReloadGate(
        storedAbi: info?['engine_abi']?.toString(),
        liveAbi: liveAbi,
        storedHash: info?['patch_hash']?.toString(),
        actualHash: sha256.convert(container).toString(),
      );
      switch (gate) {
        case IosReloadGateDecision.skipIncompatibleAbi:
          // The engine changed under the patch (a store update whose
          // staleness the native mtime heuristic missed). Feeding it to
          // the new engine risks a VM abort no try/catch can route to
          // rollback. Baseline keeps running; the next check fetches a
          // compatible patch.
          _iosResetBootCounter(patchDir);
          status.value = 'Installed patch was built for a different '
              'engine — waiting for a compatible update';
          // Fleet observability: without this, engine-changed devices
          // sit on baseline invisibly. Fire-and-forget so the boot path
          // never waits on telemetry; delivery/latch semantics live in
          // the helper.
          unawaited(
            _reportIncompatibleReload(
              serverUrl: serverUrl,
              appId: appId,
              patchId: patchId,
              storedAbi: info?['engine_abi']?.toString(),
              liveAbi: liveAbi,
            ),
          );
          return;
        case IosReloadGateDecision.dropCorrupt:
          // Corruption, NOT a bad patch — delete without quarantining
          // (a rolled_back_patch marker would wrongly block
          // re-downloading the same, good patch). The identity file
          // goes too so the on-disk records stay consistent.
          try {
            patchFile.deleteSync();
          } catch (_) {}
          try {
            File('$patchDir/patch_info.json').deleteSync();
          } catch (_) {}
          try {
            File('$patchDir/installed_patch_identity.json').deleteSync();
          } catch (_) {}
          _iosResetBootCounter(patchDir);
          status.value =
              'Installed patch failed integrity check — will re-download';
          return;
        case IosReloadGateDecision.load:
          break;
      }

      await _iosLoadPayload(
        container: container,
        patchDir: patchDir,
        patchId: patchId,
        serverUrl: serverUrl,
        appId: appId,
        origin: 'reload',
      );
    } catch (e) {
      // Reload must never take the app down; the baseline is running.
      status.value = 'Patch reload error: $e';
    }
  }

  /// Reads the installed patch's metadata map from `patch_info.json`
  /// (`patch_id`, `patch_hash`, `engine_abi`, `installed_at`), or null
  /// when absent/unreadable.
  static Map<String, dynamic>? _readInstalledPatchInfo(String patchDir) {
    try {
      final f = File('$patchDir/patch_info.json');
      if (!f.existsSync()) return null;
      final decoded = jsonDecode(f.readAsStringSync());
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  /// The boot counter is a per-LAUNCH concept, but init() can run more
  /// than once per launch (main() + CodePushOverlay is the documented
  /// combination). Without this latch each init's chain incremented the
  /// counter, so two inits + two early exits could trip the three-strike
  /// rollback on a healthy patch. Crash protection therefore runs at
  /// most once per process; later chains await the same future.
  static Future<void>? _crashProtectionOnce;

  static Future<void> _runCrashProtection() =>
      _crashProtectionOnce ??= _runCrashProtectionImpl();

  /// Resets the per-process crash-protection latch. Tests only — a real
  /// process must never run crash protection twice per launch.
  @visibleForTesting
  static void debugResetCrashProtectionLatch() {
    _crashProtectionOnce = null;
  }

  /// How many times crash protection has actually ENTERED its body this
  /// process. The latch's whole guarantee is that this stays at 1 per
  /// launch no matter how many init() chains run; the counter is bumped
  /// before the platform check so host tests can observe it.
  @visibleForTesting
  static int debugCrashProtectionRuns = 0;

  static Future<void> _runCrashProtectionImpl() async {
    debugCrashProtectionRuns++;
    if (!_isIOS) return; // Engine handles non-iOS.
    try {
      final patchDir = await _getPatchDir();
      if (patchDir == null) return;
      final patchFile = File('$patchDir/$_patchFilename');
      if (!patchFile.existsSync()) return; // No patch, nothing to protect.

      if (_iosCheckAndAutoRollback(patchDir)) {
        status.value = 'Auto-rolled back (crash loop detected)';
      } else {
        _iosIncrementBootCounter(patchDir);
      }
    } catch (e) {
      // Crash protection must never itself crash the app.
      status.value = 'Crash protection error: $e';
    }
  }

  /// Starts a timer that reports a successful launch after a grace period.
  static void _startLaunchTimer() {
    _launchTimer?.cancel();
    _launchTimer = Timer(
      Duration(seconds: _launchGracePeriodSeconds),
      _reportLaunchSuccess,
    );
  }

  /// Reports a successful launch to the engine (resets boot counter).
  static Future<void> _reportLaunchSuccess() async {
    try {
      await _channel.invokeMethod<dynamic>('CodePush.reportLaunchSuccess');
    } catch (_) {
      // Engine updater may be null (iOS). Handle in Dart.
    }
    // Also reset in Dart for iOS.
    if (_isIOS) {
      try {
        final patchDir = await _getPatchDir();
        if (patchDir != null) _iosResetBootCounter(patchDir);
      } catch (_) {}
    }
  }

  /// Whether [info] — the contents of `patch_info.json` — names a patch
  /// that is not [patchId]/[patchHash]. Metadata that names no patch at
  /// all does not count: only a patch that is positively a different one
  /// is spared by [_iosImmediateRollback].
  static bool _namesAnotherPatch(
    Map<String, dynamic>? info,
    String? patchId,
    String patchHash,
  ) {
    if (info == null) return false;
    final namesAPatch = _nonEmptyOrNull(info['patch_id']?.toString()) != null ||
        _nonEmptyOrNull(info['patch_hash']?.toString()) != null;
    return namesAPatch && !_identityMatches(info, patchId, patchHash);
  }

  /// iOS-only: deals with a patch at once when [ui.codePushLoadModule]
  /// fails, rather than waiting for the 3-boot auto-rollback threshold.
  ///
  /// [patchId] and [failedHash] name the patch whose load failed: what
  /// was handed to the runtime, not whatever is on disk by now.
  ///
  /// * If the disk holds a different patch by now — one saved for the
  ///   next launch while this one was loading, which has done nothing
  ///   wrong — that patch keeps its file and its record, and the engine
  ///   is not asked for anything. Otherwise the patch file and its
  ///   record are deleted, if they are still there, and the engine is
  ///   asked to roll back.
  /// * The patch that failed is marked as rolled back, so that it is not
  ///   fetched again — with one exception. When the device holds no
  ///   record of a patch (it was taken off while it was loading, or was
  ///   installed without one) and the mark names a different patch, that
  ///   mark stays: the device keeps one mark, and it belongs to the
  ///   patch that was rolled back last.
  /// * The count of failed launches is reset, no module counts as loaded
  ///   any more, and the failure is reported to the server.
  static Future<void> _iosImmediateRollback({
    required String serverUrl,
    required String appId,
    required String? patchId,
    required String failedHash,
    required String errorMessage,
  }) async {
    // True when the disk holds a different patch than the one that failed.
    var anotherPatchSaved = false;
    // 1. Record which patch was rolled back, then delete files.
    try {
      final patchDir = await _getPatchDir();
      if (patchDir != null) {
        // Nothing is awaited from here to the last delete: a patch saved
        // in between would be deleted on the strength of a look at the
        // disk taken before it was there.
        final info = _readInstalledPatchInfo(patchDir);
        anotherPatchSaved = _namesAnotherPatch(info, patchId, failedHash);
        // Mark the patch that failed, by what was handed to the runtime:
        // the mark persists across cold starts and keeps the same bad
        // patch from being fetched again. With no record on disk, a mark
        // that names another patch is left alone — that patch was rolled
        // back while this one was loading, and the device keeps one
        // mark.
        if (info != null ||
            !_namesAnotherPatch(
              _readRolledBackMark(patchDir),
              patchId,
              failedHash,
            )) {
          _markRolledBack(patchDir, patchId, failedHash);
        }
        // A patch saved in the meantime keeps its file and its metadata.
        if (!anotherPatchSaved) {
          // Delete both the new (patch.bytecode) and legacy (patch.vmcode)
          // filenames to be safe across SDK upgrades.
          for (final name in const ['patch.bytecode', 'patch.vmcode']) {
            final f = File('$patchDir/$name');
            if (f.existsSync()) f.deleteSync();
          }
          final infoFile = File('$patchDir/patch_info.json');
          if (infoFile.existsSync()) infoFile.deleteSync();
        }
        // No launch counted so far is held against what the disk holds
        // now: nothing, or a patch saved in this run, which has not run.
        _iosResetBootCounter(patchDir);
      }
    } catch (_) {
      // Never crash the app over cleanup — engine rollback is the safety net.
    }

    // 2. Tell the engine to reset its internal state / boot counter —
    // unless the patch on disk is not the one that failed: the engine
    // is not to be asked to remove that one.
    if (!anotherPatchSaved) {
      try {
        await _channel.invokeMethod<dynamic>('CodePush.rollback');
      } catch (_) {}
    }

    // 3. Reset in-memory module state so the app runs on baseline.
    _moduleLoaded = false;
    _loadedPatchId = null;
    _loadedPatchHash = null;
    // Keep the invariant "latch implies resident revert" local: once the
    // flags say nothing is resident, the latch must not linger either.
    _contentRevertedThisSession = false;
    moduleResult.value = null;

    // 4. Report the failure to the server (fire-and-forget).
    await _reportIosLoadFailure(
      serverUrl: serverUrl,
      appId: appId,
      patchId: patchId,
      errorMessage: errorMessage,
    );
  }

  /// Marks [patchId]/[patchHash] as rolled back on this device, in place
  /// of whatever was marked before: the device keeps one mark.
  static void _markRolledBack(
    String patchDir,
    String? patchId,
    String patchHash,
  ) {
    try {
      File('$patchDir/rolled_back_patch').writeAsStringSync(
        jsonEncode(<String, Object?>{
          'patch_id': patchId,
          'patch_hash': patchHash,
          'rolled_back_at': DateTime.now().toIso8601String(),
        }),
      );
    } catch (_) {}
  }

  /// What the mark of a rolled-back patch says, or null when there is
  /// none or it cannot be read.
  static Map<String, dynamic>? _readRolledBackMark(String patchDir) {
    try {
      final f = File('$patchDir/rolled_back_patch');
      if (!f.existsSync()) return null;
      final decoded = jsonDecode(f.readAsStringSync());
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  /// iOS-only: tells the server that this device could not load
  /// [patchId]. Best effort: a report that cannot be delivered is
  /// dropped.
  static Future<void> _reportIosLoadFailure({
    required String serverUrl,
    required String appId,
    required String? patchId,
    required String errorMessage,
  }) async {
    try {
      await _httpPostJson('$serverUrl/api/v1/telemetry/device-report', {
        'app_id': appId,
        'patch_id': patchId,
        'success': false,
        'platform': 'ios',
        'error_message': errorMessage,
      });
    } catch (_) {
      // Telemetry is best-effort — never block the app.
    }
  }

  // ── iOS-only boot counter (Dart-side, since engine updater is disabled) ──

  /// Gets the patch directory, checking the local filesystem first (fast)
  /// then falling back to the engine platform channel.
  ///
  /// On iOS the engine updater is disabled, so we check the standard
  /// Application Support path first. This avoids waiting for a platform
  /// channel timeout when the custom engine isn't present.
  static Future<String?> _getPatchDir() async {
    if (_cachedPatchDir != null) return _cachedPatchDir;
    // Try the engine's platform channel first (fast when available).
    try {
      final dir = await _channel.invokeMethod<String>('CodePush.getPatchDir');
      if (dir != null && dir.isNotEmpty) {
        _cachedPatchDir = dir;
        return dir;
      }
    } catch (_) {}
    // Fallback for iOS when the custom engine isn't present.
    // Directory.systemTemp on iOS returns <data-container>/tmp/.
    // The data container root is the parent of tmp.
    if (_isIOS) {
      try {
        final dataContainer = Directory.systemTemp.parent.path;
        final local = '$dataContainer/Library/Application Support/code_push';
        if (Directory(local).existsSync()) {
          _cachedPatchDir = local;
          return local;
        }
      } catch (_) {}
    }
    return null;
  }

  static int _iosReadBootCounter(String patchDir) {
    try {
      final file = File('$patchDir/boot_counter');
      if (!file.existsSync()) return 0;
      return int.tryParse(file.readAsStringSync().trim()) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  static void _iosWriteBootCounter(String patchDir, int count) {
    try {
      final dir = Directory(patchDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      File('$patchDir/boot_counter').writeAsStringSync('$count');
    } catch (_) {}
  }

  static void _iosIncrementBootCounter(String patchDir) {
    _iosWriteBootCounter(patchDir, _iosReadBootCounter(patchDir) + 1);
  }

  static void _iosResetBootCounter(String patchDir) {
    _iosWriteBootCounter(patchDir, 0);
  }

  static void _iosAppendDebugLog(String patchDir, String line) {
    try {
      final dir = Directory(patchDir);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final stamp = DateTime.now().toIso8601String();
      File('$patchDir/cp_debug.log').writeAsStringSync(
        '[$stamp] $line\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }

  /// Returns true if a rollback was performed.
  static bool _iosCheckAndAutoRollback(String patchDir) {
    final count = _iosReadBootCounter(patchDir);
    if (count < _maxBootAttempts) return false;

    // Auto-rollback: record which patch was bad, then remove files.
    try {
      // Record the rolled-back patch ID + hash before deleting.
      final infoFile = File('$patchDir/patch_info.json');
      if (infoFile.existsSync()) {
        try {
          final info =
              jsonDecode(infoFile.readAsStringSync()) as Map<String, dynamic>;
          File('$patchDir/rolled_back_patch').writeAsStringSync(
            jsonEncode(<String, Object?>{
              'patch_id': info['patch_id'],
              'patch_hash': info['patch_hash'],
              'rolled_back_at': DateTime.now().toIso8601String(),
            }),
          );
        } catch (_) {}
      }

      // Delete both the new (patch.bytecode) and legacy (patch.vmcode)
      // filenames defensively — a device upgrading from 0.1.10 might
      // still have the legacy file on disk.
      for (final name in const ['patch.bytecode', 'patch.vmcode']) {
        final f = File('$patchDir/$name');
        if (f.existsSync()) f.deleteSync();
      }
      if (infoFile.existsSync()) infoFile.deleteSync();
      _iosResetBootCounter(patchDir);
    } catch (_) {}
    return true;
  }
}

/// Configuration for [CodePushOverlay] and [CodePush.init].
///
/// `serverUrl` defaults to [CodePush.defaultServerUrl] so apps pointed
/// at the FlutterPlaza production service only need to supply `appId`
/// and `releaseVersion`.
@immutable
class CodePushConfig {
  const CodePushConfig({
    this.serverUrl = CodePush.defaultServerUrl,
    required this.appId,
    required this.releaseVersion,
    this.checkInterval = const Duration(hours: 4),
    this.channel = 'production',
    this.disableOnPlayStoreInstalls = false,
  });

  final String serverUrl;
  final String appId;
  final String releaseVersion;
  final Duration checkInterval;
  final String channel;

  /// Keep OTA updates off for builds installed from the Play Store, so
  /// those installs only ever change through store updates: nothing is
  /// checked, downloaded or installed on them, and nothing is sent to
  /// the update server — a patch that crash protection removed on an
  /// earlier launch is not reported from them either. Installs from
  /// anywhere else (another store, an APK installed directly or pushed
  /// by a device-management tool) keep their updates. Off by default.
  ///
  /// What it costs: the SDK has to ask the device where the app was
  /// installed from, and until the device answers, updates are off for
  /// that build too. A patch that is already installed keeps running
  /// meanwhile — on a Play Store install too, until the device has
  /// answered — and the report of a patch that crash protection removed
  /// is held back: it is sent once the device says that this is not a
  /// Play Store install, by the running session when that answer
  /// arrives late. The answer normally comes at once. On a device that
  /// answers late, updates start late. On a device that never answers,
  /// a build that was not installed from the Play Store gets no updates
  /// at all for as long as the option is set.
  ///
  /// It covers every update check — the overlay's own, and any
  /// [CodePush.checkAndInstall] the app makes — and
  /// [CodePush.installPatch], and once set it holds until the app is
  /// restarted, whatever a later configuration says (see
  /// [CodePush.init]). [CodePushOverlay] hands it over when it is
  /// mounted. The deprecated `CodePush.checkForUpdate`,
  /// `CodePush.checkForUpdatePeriodically` and
  /// `CodePush.downloadAndApply` are not held back by it: on current
  /// engines they contact nothing.
  final bool disableOnPlayStoreInstalls;
}

/// A widget that wraps your app and shows an update-ready banner
/// when a code push patch has been downloaded and installed.
///
/// ```dart
/// runApp(
///   CodePushOverlay(
///     config: CodePushConfig(
///       serverUrl: 'https://api.codepush.flutterplaza.com',
///       appId: 'your-app-id',
///       releaseVersion: '1.0.0+1',
///     ),
///     child: MyApp(),
///   ),
/// );
/// ```
///
/// The overlay calls [CodePush.init] itself in its `initState`, so passing
/// `config:` here is all the setup an app needs. Calling `CodePush.init(...)`
/// in `main()` as well is supported: the overlay takes over from that
/// session — including, when both use the same configuration, a check it
/// still has in flight — and the banner appears for the patch that check
/// installs. An `onUpdateReady:` passed in `main()` is called only for an
/// install that completes before the overlay mounts; from then on the
/// banner — the default one, or yours through [bannerBuilder] — is the
/// prompt.
///
/// To run the update cycle without this widget, call [CodePush.init] and
/// prompt for the restart from its `onUpdateReady`.
/// [CodePush.checkAndInstall] adds one check on top of either; on its own
/// it does not start the cycle.
///
/// Unmounting the overlay ends the update cycle it started, and no other:
/// one the app has started for itself since keeps running.
class CodePushOverlay extends StatefulWidget {
  const CodePushOverlay({
    super.key,
    this.config,
    required this.child,
    this.bannerBuilder,
    this.showDebugBar = false,
  });

  /// Code push configuration.
  ///
  /// Optional from 0.1.6 onward. Passing `config:` here is the simplest
  /// setup: the overlay owns the update lifecycle and `main()` needs no
  /// `CodePush.init` call. When [config] is omitted the overlay falls back to
  /// [CodePush.lastConfig] — the config from the most recent [CodePush.init] —
  /// for apps that call `init` in `main()` (the class doc covers how the two
  /// combine).
  ///
  /// Passing a non-null [config] here always wins, for cases where the
  /// overlay needs different settings from whatever `init` was called
  /// with (e.g. a different channel for a debug build).
  final CodePushConfig? config;

  /// The app widget.
  final Widget child;

  /// Optional custom builder for the "update ready" banner.
  ///
  /// When [bannerBuilder] is null, the default banner is shown. When
  /// provided, the builder must return a widget — the type does not
  /// admit a null return.
  ///
  /// To show no banner at all, return `const SizedBox.shrink()`. The
  /// builder call is the "patch ready" signal — it runs once a patch is
  /// installed and awaiting restart. Note this is the Android/desktop
  /// path: on iOS the first patch of an app run is loaded into the running
  /// VM and applied without a restart, so the builder is NOT invoked for
  /// it; on iOS the banner appears only when a patch arrives later in the
  /// same run — with one loaded, or after one failed to load — and waits
  /// for a restart, or when a resident patch is re-offered after a rollback
  /// reverted the app-facing content. For an app-facing iOS patch signal,
  /// listen to [CodePush.moduleResult] with a `ValueListenableBuilder<Object?>`
  /// — it is a LEVEL, so it survives this overlay re-keying its child subtree
  /// when a patch loads; caveat: it is `null` for a patch that loaded with no
  /// return value, and after a revert to baseline (rollback or an automatic
  /// post-failure revert, while the module stays resident), so it signals
  /// content, not merely "a patch is active".
  /// Don't latch on [CodePush.status] from a widget under the overlay:
  /// [CodePush.statusPatchActive] is a fleeting edge, and the re-key disposes
  /// the latch.
  /// And don't use [CodePush.isPatched] — on iOS it always reads `false` (the
  /// engine channel is disabled there).
  ///
  /// The builder runs during `build` and may be called many times (parent
  /// rebuilds, media-query changes such as keyboard show/hide or rotation),
  /// so it must return a widget and must not perform side effects from
  /// inside the builder. Calling the handed `onDismiss` there does
  /// nothing useful — the overlay is already building, so the banner
  /// still renders this frame and lingers until the next rebuild;
  /// `showDialog` and navigation throw. Calling `onDismiss` from a user
  /// action (a button in your returned widget) DOES hide the banner slot
  /// until the next new patch becomes ready. To drive your own UI, return
  /// your own widget and do the work in its `initState` (or defer with
  /// `WidgetsBinding.instance.addPostFrameCallback`), wiring the handed
  /// `onRestart` / `onDismiss` to your own UI's actions (note `onRestart`
  /// hard-restarts the process, so gate it behind a user action).
  ///
  /// When the overlay wraps your `MaterialApp` (as in the examples), the
  /// builder's `BuildContext` has no `Navigator`/`Overlay` ancestor:
  /// showing a dialog or pushing a route needs a `navigatorKey` on your
  /// app's `MaterialApp` (or a context from inside the app), not the
  /// builder's context.
  ///
  /// [CodePushOverlay]'s class doc covers combining the overlay with a
  /// `CodePush.init` call in `main()`.
  final Widget Function(
    BuildContext context,
    VoidCallback onRestart,
    VoidCallback onDismiss,
  )? bannerBuilder;

  /// Whether to show the debug status bar at the top. Defaults to false.
  final bool showDebugBar;

  /// Test-only seam: takes over the update-cycle calls the overlay makes on
  /// its own behalf — the [CodePush.init] in `initState`, the
  /// [CodePush.checkAndInstall] on app resume, and the [CodePush.dispose] on
  /// unmount. When it is set, the overlay never touches the live client.
  ///
  /// The [bannerBuilder] contract — the builder's widget is what renders once
  /// an update is ready, and the handed `onDismiss` removes it — is otherwise
  /// unassertable on a host test runner: `initState` drives the real update
  /// cycle (server check, patch-directory file I/O) and the update-ready
  /// signal is private to that flow. With the seam set, a test captures the
  /// `onUpdateReady` callback it is handed and fires it directly.
  ///
  /// Set it before pumping the overlay and restore it to `null` in
  /// `tearDown`: it is a static, so a leaked override would silently disable
  /// the update cycle for every later test in the same process.
  @visibleForTesting
  static void Function(CodePushConfig config, VoidCallback onUpdateReady)?
      debugUpdateCycleOverride;

  @override
  State<CodePushOverlay> createState() => _CodePushOverlayState();
}

class _CodePushOverlayState extends State<CodePushOverlay>
    with WidgetsBindingObserver {
  bool _updateReady = false;
  bool _patchActive = false;

  /// The install episode ([CodePush.installSeq]) whose banner the user
  /// dismissed, or -1. The status channel is BUSY — every check
  /// overwrites it — so episodes are anchored on the SDK's install
  /// sequence, not on status strings (rounds 8-10): a dismissal stands
  /// for its own episode however the status churns, and a LATER
  /// install (a new episode) re-offers.
  int _dismissedInstallSeq = -1;

  /// The update-cycle override THIS state captured in [initState].
  /// Resume consults the capture, not the static, so an override
  /// installed or cleared mid-lifetime cannot switch this state between
  /// the seam and the real cycle. Null ⇒ this state drives the real
  /// cycle, and [_sessionToken] names the session it started.
  void Function(CodePushConfig config, VoidCallback onUpdateReady)?
      _cycleOverride;

  /// The update session THIS state started in [initState]; null under
  /// the test seam, which starts none. [dispose] ends that session and
  /// no other: when an overlay is replaced within one frame (a key
  /// change), the framework runs the new state's `initState` BEFORE
  /// this state's `dispose`, so by then the live session belongs to the
  /// replacement — as it does when the app has called [CodePush.init]
  /// for itself since.
  int? _sessionToken;

  /// Effective config: an explicit `widget.config` always wins, then
  /// falls back to `CodePush.lastConfig` (set by an earlier
  /// `CodePush.init(...)` call, typically at the top of `main()`).
  CodePushConfig get _config {
    final explicit = widget.config;
    if (explicit != null) return explicit;
    final stored = CodePush.lastConfig;
    if (stored != null) return stored;
    throw StateError(
      'CodePushOverlay: no config provided and CodePush.init has not '
      'been called. Either pass a `config:` argument to CodePushOverlay '
      'or call CodePush.init(appId: ..., releaseVersion: ...) before '
      'runApp(...).',
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    CodePush.status.addListener(_onModuleLoaded);
    CodePush.moduleResult.addListener(_onModuleLoaded);
    CodePush._installSource.addListener(_onModuleLoaded);
    // Level-triggered catch-up: the two listeners only see EDGES, but
    // this overlay can mount AFTER a patch activated or an install
    // committed (deferred route, remount) — the notifier already holds
    // the level and will never fire for it. Evaluate the current
    // values once, exactly as the listener would.
    _onModuleLoaded();
    final cfg = _config;
    final override = CodePushOverlay.debugUpdateCycleOverride;
    _cycleOverride = override;
    if (override != null) {
      override(cfg, _markUpdateReady);
      return;
    }
    _sessionToken = CodePush._startSession(
      serverUrl: cfg.serverUrl,
      appId: cfg.appId,
      releaseVersion: cfg.releaseVersion,
      interval: cfg.checkInterval,
      channel: cfg.channel,
      disableOnPlayStoreInstalls: cfg.disableOnPlayStoreInstalls,
      onUpdateReady: _markUpdateReady,
    );
    // The session may have been the first to say that store installs
    // are left to the store. A banner raised a moment ago, for an
    // install made earlier in this run, is then not this overlay's to
    // show until the device has said that this is not such an install.
    _onModuleLoaded();
  }

  /// The overlay's own update-ready handler, handed to every entry point so
  /// all of them raise the same banner slot.
  void _markUpdateReady() {
    // One banner per install EPISODE, on every delivery path: a
    // dismissal recorded for the current episode suppresses re-shows
    // regardless of how the busy status channel has churned since
    // (round 10: the previous status-keyed guard was dead code — the
    // re-announce site overwrites the status before the callback).
    if (CodePush.isRestartPending &&
        CodePush.installSeq == _dismissedInstallSeq) {
      return;
    }
    if (mounted) setState(() => _updateReady = true);
  }

  /// Lowers the banner slot until the next update becomes ready. Handed to
  /// [CodePushOverlay.bannerBuilder] as `onDismiss`, so a custom banner may
  /// call it long after the frame that built it — `mounted` is not implied.
  void _dismissBanner() {
    // Record which episode was dismissed, so only a LATER install
    // re-offers (see _dismissedInstallSeq).
    if (CodePush.isRestartPending) {
      _dismissedInstallSeq = CodePush.installSeq;
    }
    if (mounted) setState(() => _updateReady = false);
  }

  void _onModuleLoaded() {
    if (!mounted) return;
    if (!_patchActive && CodePush.status.value == CodePush.statusPatchActive) {
      setState(() => _patchActive = true);
    }
    // The pending-restart signal reaches the overlay through the SDK's
    // OWN state, not through status strings (the status channel is
    // overwritten by every check) and not solely through a callback
    // (the announcement token goes to whichever caller installs
    // first). Every notifier event re-evaluates the level, so the
    // banner appears no matter who ran the install and no matter what
    // the status happens to read — and _markUpdateReady's episode rule
    // keeps a dismissal standing until a LATER install.
    //
    // Not while the store-install opt-out holds this install back. On
    // an install from the store whatever was installed is being
    // removed; and until the device has said that this is not one, no
    // restart is asked for. A banner that is up comes down, and goes up
    // again if the device says that the app came from anywhere else.
    if (CodePush._storeOptOutHoldsBack) {
      if (_updateReady) setState(() => _updateReady = false);
    } else if (CodePush.isRestartPending && !_updateReady) {
      _markUpdateReady();
    }
  }

  @override
  void dispose() {
    CodePush.status.removeListener(_onModuleLoaded);
    CodePush.moduleResult.removeListener(_onModuleLoaded);
    CodePush._installSource.removeListener(_onModuleLoaded);
    // End the session this state started — and only that one (see
    // [_sessionToken]). Under the test seam the overlay never started a
    // live cycle, so there is no token and nothing to tear down.
    final token = _sessionToken;
    if (token != null) CodePush._disposeSession(token);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final cfg = _config;
      // Resume follows whichever mode this state started in (see
      // [_cycleOverride]).
      final override = _cycleOverride;
      if (override != null) {
        override(cfg, _markUpdateReady);
        return;
      }
      CodePush.checkAndInstall(
        serverUrl: cfg.serverUrl,
        appId: cfg.appId,
        releaseVersion: cfg.releaseVersion,
        channel: cfg.channel,
        onUpdateReady: _markUpdateReady,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        children: [
          KeyedSubtree(key: ValueKey<bool>(_patchActive), child: widget.child),
          if (widget.showDebugBar && !_patchActive)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: ValueListenableBuilder<String>(
                valueListenable: CodePush.status,
                builder: (_, status, __) => GestureDetector(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: 'CP: $status'));
                  },
                  child: Container(
                    color: const Color(0xFF1A237E),
                    padding: const EdgeInsets.fromLTRB(12, 50, 12, 6),
                    child: Text(
                      'CP: $status',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (_updateReady)
            Positioned(
              left: 16,
              right: 16,
              bottom: MediaQuery.of(context).padding.bottom + 16,
              child: widget.bannerBuilder != null
                  ? widget.bannerBuilder!(
                      context,
                      CodePush.restart,
                      _dismissBanner,
                    )
                  : _DefaultUpdateBanner(
                      onRestart: CodePush.restart,
                      onDismiss: _dismissBanner,
                    ),
            ),
        ],
      ),
    );
  }
}

class _DefaultUpdateBanner extends StatelessWidget {
  const _DefaultUpdateBanner({
    required this.onRestart,
    required this.onDismiss,
  });

  final VoidCallback onRestart;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      borderRadius: BorderRadius.circular(12),
      color: theme.colorScheme.surface,
      elevation: 4,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            const Icon(Icons.system_update, size: 20),
            const SizedBox(width: 12),
            const Expanded(child: Text('Update ready. Restart to apply.')),
            TextButton(onPressed: onDismiss, child: const Text('LATER')),
            const SizedBox(width: 4),
            FilledButton(onPressed: onRestart, child: const Text('RESTART')),
          ],
        ),
      ),
    );
  }
}

/// A widget that rebuilds when a code push module result is available.
///
/// Use this to apply *string* OTA patch payloads to specific parts of your UI.
/// Only string results reach the builder — a `Map`/`List` payload (the common
/// iOS shape) yields the baseline branch (`patchData == null`); to react to
/// those, listen to [CodePush.moduleResult] directly.
///
/// ```dart
/// CodePushPatchBuilder(
///   patchKey: 'settings_banner',
///   builder: (context, patchData, child) {
///     if (patchData == null) return child!;
///     final parts = patchData.split('|');
///     return Text(parts[0]);
///   },
///   child: Text('Default content'),
/// )
/// ```
class CodePushPatchBuilder extends StatelessWidget {
  const CodePushPatchBuilder({
    super.key,
    this.patchKey,
    required this.builder,
    this.child,
  });

  /// Optional key to filter which patch data this builder responds to.
  /// Only *string* module results are ever passed through — a `Map`/`List`
  /// payload (the common iOS shape) yields the baseline branch
  /// (`patchData == null`). If the string starts with `'$patchKey:'`, the text
  /// after the colon is passed to the builder. If null, every non-empty string
  /// result is passed through as-is (an empty string yields the baseline
  /// branch).
  final String? patchKey;

  /// Builder called with the patch data string, or null when there is no
  /// patch, when the module result is not a string (a `Map`/`List` payload —
  /// the common iOS shape), or when it does not match [patchKey].
  final Widget Function(BuildContext context, String? patchData, Widget? child)
      builder;

  /// Optional child widget passed to the builder (typically the default/baseline UI).
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Object?>(
      valueListenable: CodePush.moduleResult,
      builder: (context, result, _) {
        if (result is String && result.isNotEmpty) {
          if (patchKey != null) {
            if (result.startsWith('$patchKey:')) {
              return builder(
                context,
                result.substring(patchKey!.length + 1),
                child,
              );
            }
            return builder(context, null, child);
          }
          return builder(context, result, child);
        }
        return builder(context, null, child);
      },
    );
  }
}

// ── Update sessions ───────────────────────────────────────────────────

/// What an update check asks the server about. Two checks with equal
/// targets ask the same question, so an answer to one is an answer to
/// the other.
@immutable
class _UpdateTarget {
  const _UpdateTarget({
    required this.serverUrl,
    required this.appId,
    required this.releaseVersion,
    required this.channel,
  });

  final String serverUrl;
  final String appId;
  final String releaseVersion;
  final String channel;

  @override
  bool operator ==(Object other) =>
      other is _UpdateTarget &&
      other.serverUrl == serverUrl &&
      other.appId == appId &&
      other.releaseVersion == releaseVersion &&
      other.channel == channel;

  @override
  int get hashCode => Object.hash(serverUrl, appId, releaseVersion, channel);
}

/// One run of the automatic update cycle: what a [CodePush.init] call
/// starts, until the next [CodePush.init] or [CodePush.dispose].
class _UpdateSession {
  _UpdateSession({
    required this.epoch,
    required this.target,
    required this.onUpdateReady,
  });

  /// The value [CodePush.init] bumped the epoch counter to for this
  /// session. It doubles as the session's token.
  final int epoch;

  final _UpdateTarget target;

  /// Who hears that an install awaits its restart, if anyone. Cleared
  /// when the session is disposed.
  VoidCallback? onUpdateReady;

  /// Set once the session's update flow is running. False while the
  /// session is still finding out whether this is a store install whose
  /// updates the app has left to the store, and for good when it is one.
  bool flowStarted = false;

  /// Set when a check about [target] was stopped because the device had
  /// not said where the app was installed from, and cleared by the next
  /// such check that the store-install opt-out lets through. While it
  /// is set the session has a check outstanding, which is made when the
  /// device says that the app was not installed from the store.
  bool checkHeld = false;

  /// Set when the session held back its report of a rollback from an
  /// earlier launch for the same reason. It is sent when the device
  /// says that the app was not installed from the store.
  bool reportHeld = false;
}

// ── HTTP helpers (run in isolates) ────────────────────────────────────

class _HttpResult {
  final int statusCode;
  final String body;
  final List<int> bytes;

  /// An update check the server declined to answer because this device
  /// asked too recently. Not the same as "no update": the question is
  /// still open.
  final bool rateLimited;

  /// How long the client was asked to wait before asking again — by a
  /// rate-limited answer or by a 429 — when that was said in a form the
  /// client accepts.
  final Duration? retryAfter;

  const _HttpResult(
    this.statusCode,
    this.body,
    this.bytes, {
    this.rateLimited = false,
    this.retryAfter,
  });
}

/// The first value of a response header, or null. (`HttpHeaders.value`
/// throws when a header is repeated, and a repeated header must not
/// turn an answer into an error.)
String? _firstHeaderValue(HttpClientResponse response, String name) {
  final values = response.headers[name];
  return values == null || values.isEmpty ? null : values.first;
}

/// Reads a `Retry-After` given as a whole number of seconds. Anything
/// else — a date, a negative or non-numeric value, a wait longer than
/// the client is prepared to schedule — is "no usable delay": the
/// caller then schedules nothing. A retry that is already pending
/// stands in; with none, the session's next regular check does.
///
/// The length bound keeps the arithmetic far from overflow whatever the
/// header holds.
Duration? _parseRetryAfter(String? value, {required Duration max}) {
  if (value == null) return null;
  final text = value.trim();
  if (!RegExp(r'^[0-9]{1,9}$').hasMatch(text)) return null;
  final wait = Duration(seconds: int.parse(text));
  return wait > max ? null : wait;
}

/// What the reply to an update check amounts to.
enum _Reply {
  /// The server answered the question: an offer the client can read,
  /// or "nothing for you".
  answer,

  /// The server heard the check and turned it down: "wait", or a
  /// refusal (429). The same check a moment later would be turned down
  /// the same way, so it is not worth making again at once — but the
  /// question it asked is as open as before, and it is asked again
  /// after the wait the reply names, if it names one.
  declined,

  /// No answer from the server: an error status, a body too large or
  /// not the server's. The check is worth making again.
  failed,
}

_Reply _replyKind(_HttpResult r) {
  if (r.rateLimited || r.statusCode == HttpStatus.tooManyRequests) {
    return _Reply.declined;
  }
  if (r.statusCode == HttpStatus.noContent) return _Reply.answer;
  if (r.statusCode == HttpStatus.ok) {
    try {
      if (jsonDecode(r.body) is Map<String, dynamic>) return _Reply.answer;
    } catch (_) {
      // Not JSON: not the server's.
    }
  }
  return _Reply.failed;
}

/// GETs [url]. [onConnected] is called once the connection is open and
/// the request is about to be sent: from then on the server may see it,
/// whatever becomes of the reply.
Future<_HttpResult> _httpGet(String url, {void Function()? onConnected}) async {
  // connectionTimeout only bounds establishing the connection; a server
  // that accepts and then stalls would otherwise hang this await forever
  // — and with the single-flight guard in checkAndInstall, one such
  // hang would silently disable all future update checks for the
  // process lifetime. Every await is bounded.
  final timeout = CodePush.debugHttpRequestTimeout;
  // Offers and errors are kilobytes of JSON; cap generously so a
  // hostile server can't OOM the app through the metadata channel
  // either (the patch download has its own, larger cap).
  const maxBytes = 1024 * 1024;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
    onConnected?.call();
    final response = await request.close().timeout(timeout);
    if (response.contentLength > maxBytes) {
      return const _HttpResult(-1, '', <int>[]);
    }
    final bytes = <int>[];
    await for (final chunk in response.timeout(
      timeout,
      onTimeout: (sink) =>
          sink.addError(TimeoutException('response stalled', timeout)),
    )) {
      bytes.addAll(chunk);
      if (bytes.length > maxBytes) {
        return const _HttpResult(-1, '', <int>[]);
      }
    }
    // A 204 that carries the rate-limit marker is the server declining
    // to answer, with the wait it asks for alongside. A 429 is a
    // refusal that may name a wait the same way.
    final rateLimited = response.statusCode == HttpStatus.noContent &&
        _firstHeaderValue(response, 'x-codepush-status') == 'rate_limited';
    final refused = response.statusCode == HttpStatus.tooManyRequests;
    return _HttpResult(
      response.statusCode,
      utf8.decode(bytes),
      bytes,
      rateLimited: rateLimited,
      retryAfter: rateLimited || refused
          ? _parseRetryAfter(
              _firstHeaderValue(response, HttpHeaders.retryAfterHeader),
              max: CodePush._maxRateLimitRetryDelay,
            )
          : null,
    );
  } finally {
    client.close(force: true);
  }
}

Future<_HttpResult> _httpGetBytes(String url) async {
  final maxBytes = CodePush.debugMaxPatchDownloadBytes;
  final timeout = CodePush.debugHttpRequestTimeout;
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 30)
    // The bytes we hash must be exactly the bytes on the wire — don't
    // let transparent gunzip make integrity depend on whether a CDN
    // toggled Content-Encoding.
    ..autoUncompress = false;
  try {
    final request = await client.getUrl(Uri.parse(url)).timeout(timeout);
    final response = await request.close().timeout(timeout);
    // Cap the download so a misbehaving server can't drive the app out
    // of memory. Real patches are tens of megabytes.
    if (response.contentLength > maxBytes) {
      return const _HttpResult(-1, '', <int>[]);
    }
    // Stalls are bounded two ways: the stream timeout fires on any
    // inter-chunk gap, and the deadline bounds a trickling server that
    // sends a byte just often enough to reset the gap timer.
    final deadline = DateTime.now().add(const Duration(minutes: 15));
    final bytes = <int>[];
    await for (final chunk in response.timeout(
      timeout,
      onTimeout: (sink) =>
          sink.addError(TimeoutException('patch download stalled', timeout)),
    )) {
      bytes.addAll(chunk);
      if (bytes.length > maxBytes || DateTime.now().isAfter(deadline)) {
        return const _HttpResult(-1, '', <int>[]);
      }
    }
    return _HttpResult(response.statusCode, '', bytes);
  } finally {
    client.close(force: true);
  }
}

Future<_HttpResult> _httpPostJson(String url, Map<String, dynamic> body) async {
  final timeout = CodePush.debugHttpRequestTimeout;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.postUrl(Uri.parse(url)).timeout(timeout);
    request.headers.set('Content-Type', 'application/json');
    final encoded = utf8.encode(jsonEncode(body));
    request.contentLength = encoded.length;
    request.add(encoded);
    final response = await request.close().timeout(timeout);
    final bytes = await response.fold<List<int>>(
        <int>[], (prev, chunk) => prev..addAll(chunk)).timeout(timeout);
    return _HttpResult(response.statusCode, utf8.decode(bytes), bytes);
  } finally {
    client.close(force: true);
  }
}
