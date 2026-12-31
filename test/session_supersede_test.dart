import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// Regression harness for issues #37 and #39: what happens to a check that
/// is already on the wire when the session around it changes.
///
/// The engine mock here supplies a patch directory, so the client names its
/// device and the server's per-device limit applies: a second check inside
/// the window is not answered. That is the condition under which throwing an
/// offer away loses the patch; the #30 harness does not model the limit.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The test binding stubs HttpClient to a 400-only fake; these tests need
  // the real loopback stack to reach the local server.
  HttpOverrides.global = null;

  const engineChannel = MethodChannel('flutter/codepush', JSONMethodCodec());
  const pluginChannel = MethodChannel('flutterplaza_code_push');

  late Directory patchDir;
  late FakeEngine engine;
  late UpdateServerModel model;
  late LoopbackUpdateServer server;
  late List<String> statuses;

  /// The server's clock. A test that asserts on a wait the server computes
  /// from it stops it first.
  late DateTime Function() serverClock;

  void recordStatus() => statuses.add(CodePush.status.value);

  /// Polls until [condition] holds. Reports a timeout as `false` instead of
  /// throwing, so the expectations that follow say what actually happened.
  Future<bool> waitFor(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return true;
  }

  /// Long enough for anything still scheduled — a second check, a second
  /// download — to have reached the server.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 400));

  /// Starts a session the way `CodePush.init` in `main()` or a mounting
  /// `CodePushOverlay` does.
  void startSession({
    String channel = 'production',
    VoidCallback? onUpdateReady,
    bool storeOnly = false,
  }) =>
      CodePush.init(
        serverUrl: server.url,
        appId: 'app',
        releaseVersion: '1.0.0+1',
        channel: channel,
        onUpdateReady: onUpdateReady,
        disableOnPlayStoreInstalls: storeOnly,
      );

  String summary() => model.summary(installs: engine.installs);

  setUp(() async {
    patchDir = Directory.systemTemp.createTempSync('cp_session');
    engine = FakeEngine(patchDir);
    serverClock = DateTime.now;
    model = UpdateServerModel(now: () => serverClock());
    server = await LoopbackUpdateServer.start(model);
    statuses = <String>[];
    CodePush.debugResetBaselineHashCache();
    CodePush.debugSetInstallPendingRestart(false);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(engineChannel, engine.handle);
    messenger.setMockMethodCallHandler(
        pluginChannel, (MethodCall call) async => null);
    CodePush.status.addListener(recordStatus);
  });

  tearDown(() async {
    CodePush.status.removeListener(recordStatus);
    CodePush.dispose();
    // Release anything a failed test left parked, then wait for the check
    // in flight to finish: the single-flight guard is process-wide, and a
    // check still holding it would swallow the next test's first check.
    for (final hold in <Completer<void>?>[
      model.holdUpdates,
      model.holdPatch,
      engine.holdInstall,
    ]) {
      if (hold != null && !hold.isCompleted) hold.complete();
    }
    await server.close();
    await waitFor(() {
      // An insecure URL is refused before any network use, so this probe
      // costs nothing — unless a check is still running, which it reports.
      unawaited(CodePush.checkAndInstall(
        serverUrl: 'http://probe.invalid',
        appId: 'probe',
        releaseVersion: '0',
      ));
      return CodePush.status.value != 'A check is already running';
    });
    CodePush.dispose();
    CodePush.debugForceAndroidPlatform = false;
    CodePush.debugSetInstallPendingRestart(false);
    CodePush.debugResetBaselineHashCache();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(engineChannel, null);
    messenger.setMockMethodCallHandler(pluginChannel, null);
    patchDir.deleteSync(recursive: true);
  });

  group('a session with the same configuration takes over (issue #37)', () {
    test(
        'init in main(), an await, then the overlay: the offer already on '
        'the wire is used — one check, one download, one install, and the '
        'live session is told', () async {
      model.holdUpdates = Completer<void>();
      var mainReady = 0;
      var overlayReady = 0;

      // main(): CodePush.init(...), then an await before runApp. By the
      // time that await returns, main's check is on the wire and has used
      // this device's one check for the window.
      startSession(onUpdateReady: () => mainReady++);
      expect(await waitFor(() => model.updateRequests.length == 1), isTrue);

      // runApp(CodePushOverlay(...)): the overlay starts its own session
      // with the same configuration.
      startSession(onUpdateReady: () => overlayReady++);
      expect(
        await waitFor(() => statuses.contains('A check is already running')),
        isTrue,
        reason: 'the overlay\'s first check must find main\'s still in '
            'flight, or this is not the race',
      );

      model.holdUpdates!.complete();
      await waitFor(
        () => CodePush.isRestartPending || model.updateRequests.length > 1,
      );
      await settle();

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(CodePush.isRestartPending, isTrue,
          reason: 'the level the overlay draws its banner from');
      expect(overlayReady, 1,
          reason: 'the live session hears that an update awaits');
      expect(mainReady, 0,
          reason: 'a callback from the session that was replaced must '
              'not fire');
    });
  });

  group('an overlay unmounts while its check is downloading (issue #39)', () {
    test(
        'remounted with the same config: the download is kept — one patch '
        'request, one install', () async {
      // With the limit on, a discarded download is never retried in time
      // (that is #37). With it off the cost shows up as this issue reports
      // it: the same patch downloaded twice.
      model.limitPerDevice = false;
      model.holdPatch = Completer<void>();
      var firstReady = 0;
      var remountReady = 0;

      startSession(onUpdateReady: () => firstReady++);
      expect(await waitFor(() => model.patchRequests == 1), isTrue);

      // Unmount, then mount again with the same config.
      CodePush.dispose();
      startSession(onUpdateReady: () => remountReady++);
      expect(
        await waitFor(() => statuses.contains('A check is already running')),
        isTrue,
        reason: 'the remounted overlay\'s first check must find the '
            'download still in flight',
      );

      model.holdPatch!.complete();
      await waitFor(
        () => CodePush.isRestartPending || model.patchRequests > 1,
      );
      await settle();

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(remountReady, 1,
          reason: 'the remounted overlay hears that an update awaits');
      expect(firstReady, 0,
          reason: 'the unmounted overlay\'s callback must not fire');
    });

    test(
        'unmounted for good: the download still completes and installs, '
        'ready for the next start', () async {
      model.holdPatch = Completer<void>();
      var ready = 0;

      startSession(onUpdateReady: () => ready++);
      expect(await waitFor(() => model.patchRequests == 1), isTrue);

      CodePush.dispose();
      model.holdPatch!.complete();
      await waitFor(
        () =>
            engine.installs == 1 ||
            statuses.contains('Check superseded by a newer init'),
      );
      await settle();

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(CodePush.isRestartPending, isTrue);
      expect(ready, 0,
          reason: 'the session that passed this callback has ended; '
              'nobody is listening');
    });
  });

  group('what a takeover still stops', () {
    test(
        'a session with a different configuration: the download in flight '
        'is dropped and the new session asks for itself', () async {
      // Limit off so the new session's own check is answered and the two
      // downloads can be told apart by count.
      model.limitPerDevice = false;
      model.holdPatch = Completer<void>();

      startSession(channel: 'production');
      expect(await waitFor(() => model.patchRequests == 1), isTrue);

      startSession(channel: 'beta');
      expect(
        await waitFor(() => statuses.contains('A check is already running')),
        isTrue,
      );

      model.holdPatch!.complete();
      await waitFor(() => model.patchRequests == 2);
      await settle();

      expect(
        summary(),
        'updates=2 outcomes=[offer, offer] downloads=2 installs=1',
        reason: 'the production download must not be installed for the '
            'beta session; beta runs its own check and install',
      );
      expect(model.updateRequests.last.queryParameters['channel'], 'beta');
      expect(statuses, contains('Check superseded by a newer init'));
    });

    test(
        'a session with a different configuration that has itself ended: '
        'the download in flight is still dropped', () async {
      model.holdPatch = Completer<void>();

      startSession(channel: 'production');
      expect(await waitFor(() => model.patchRequests == 1), isTrue);

      // The app moves to the beta channel, then stops updates altogether.
      startSession(channel: 'beta');
      CodePush.dispose();

      model.holdPatch!.complete();
      await waitFor(
        () =>
            engine.installs > 0 ||
            statuses.contains('Check superseded by a newer init'),
      );
      await settle();

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=0',
          reason: 'the production channel was not the last thing this '
              'app asked for');
    });

    test(
        'a store-only session on a store install: the check in flight is '
        'stopped even though server, app, channel and version all match',
        () async {
      CodePush.debugForceAndroidPlatform = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(pluginChannel, (MethodCall call) async {
        if (call.method == 'getInstallerSource') return 'com.android.vending';
        return null;
      });
      model.holdUpdates = Completer<void>();

      // A check of the app's own, so that this test can tell when it has
      // ended: on the wire before the store-only session starts.
      bool? ended;
      unawaited(CodePush.checkAndInstall(
        serverUrl: server.url,
        appId: 'app',
        releaseVersion: '1.0.0+1',
      ).then((installed) => ended = installed));
      expect(await waitFor(() => model.updateRequests.length == 1), isTrue);

      startSession(storeOnly: true);
      expect(
        await waitFor(() => statuses.any((s) => s.startsWith('OTA off'))),
        isTrue,
        reason: 'the store-only session must have turned updates off',
      );

      model.holdUpdates!.complete();
      expect(await waitFor(() => ended != null), isTrue,
          reason: 'the check must end once the server has answered');

      // The check has ended: what it did is all there is to see.
      expect(ended, isFalse);
      expect(summary(), 'updates=1 outcomes=[offer] downloads=0 installs=0',
          reason: 'updates are off for this install: the check that was '
              'on the wire must not deliver a patch');
      expect(CodePush.status.value, startsWith('OTA off'),
          reason: 'the check that stopped leaves the reason it stopped for');
    });

    test(
        'an install that completes after a different configuration took '
        'over is not announced to the new session until its own check '
        'has confirmed the patch', () async {
      model.limitPerDevice = false;
      engine.holdInstall = Completer<void>();
      var betaReady = 0;

      // The production check is past its last network step: the install
      // is inside the engine and will complete whatever happens next.
      startSession(channel: 'production');
      expect(await waitFor(() => engine.installsStarted == 1), isTrue);

      model.holdUpdates = Completer<void>();
      startSession(channel: 'beta', onUpdateReady: () => betaReady++);
      expect(
        await waitFor(() => statuses.contains('A check is already running')),
        isTrue,
      );

      // The install lands. Beta's own check runs next and is parked at the
      // server, so this is the moment between the two.
      engine.holdInstall!.complete();
      expect(await waitFor(() => model.updateRequests.length == 2), isTrue);
      expect(CodePush.isRestartPending, isTrue);
      expect(betaReady, 0,
          reason: 'an install made for the production channel is not, by '
              'itself, news for the beta session');

      model.holdUpdates!.complete();
      expect(await waitFor(() => betaReady == 1), isTrue,
          reason: 'beta\'s own check finds the offered patch installed '
              'and waiting for a restart, and says so once');
      await settle();
      expect(summary(),
          'updates=2 outcomes=[offer, offer] downloads=1 installs=1');
      expect(betaReady, 1);
    });
  });

  group('the rate-limit answer over a real connection', () {
    test('is recognised, along with the wait it advertises', () async {
      // The server's clock stands still, so the wait it advertises does not
      // depend on how long anything here takes. The device last checked
      // four minutes ago by that clock — in an earlier run of the app —
      // which leaves six minutes of its ten-minute window.
      final frozen = DateTime.utc(2026, 1, 1, 12);
      serverClock = () => frozen;
      model.deviceCheckedEarlier(const Duration(minutes: 4));

      startSession();
      expect(
        await waitFor(() => statuses.any((s) => s.startsWith('Rate limited'))),
        isTrue,
        reason: 'the session\'s first check falls inside the window',
      );

      expect(model.outcomes, <String>['rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s',
          reason: 'not "No update": the session has no answer yet, and '
              'will ask again');
    });
  });
}
