import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// [CodePushOverlay] driving the REAL update cycle (issue #38, and the
/// widget-level halves of #37 and #39).
///
/// `code_push_overlay_test.dart` replaces the cycle with a seam; these tests
/// leave it in place, because what they pin is the session the overlay
/// starts in `initState` and ends in `dispose`. The server is answered
/// in-process so the whole cycle — first check, periodic check, the
/// launch-success grace period — runs on the test clock.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  const engineChannel = MethodChannel('flutter/codepush', JSONMethodCodec());
  const pluginChannel = MethodChannel('flutterplaza_code_push');

  const config = CodePushConfig(
    serverUrl: 'http://127.0.0.1:1',
    appId: 'app',
    releaseVersion: '1.0.0+1',
    checkInterval: Duration(minutes: 30),
  );

  late Directory patchDir;
  late FakeEngine engine;
  late UpdateServerModel model;
  late InProcessHttp http;
  HttpOverrides? savedOverrides;

  setUp(() {
    patchDir = Directory.systemTemp.createTempSync('cp_overlay_session');
    engine = FakeEngine(patchDir);
    model = UpdateServerModel(now: () => binding.clock.now());
    http = InProcessHttp(model);
    savedOverrides = HttpOverrides.current;
    HttpOverrides.global = http;
    CodePush.debugResetBaselineHashCache();
    // Crash protection is latched per process as a future, and a future
    // belongs to the fake-clock zone of the test that created it: left in
    // place, the next test's startup would wait on a zone that is gone.
    CodePush.debugResetCrashProtectionLatch();
    CodePush.debugSetInstallPendingRestart(false);
    CodePush.lastConfig = null;
    CodePush.status.value = 'init';
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(engineChannel, engine.handle);
  });

  tearDown(() {
    CodePush.dispose();
    HttpOverrides.global = savedOverrides;
    CodePush.debugSetInstallPendingRestart(false);
    CodePush.debugResetBaselineHashCache();
    CodePush.lastConfig = null;
    CodePush.status.value = 'init';
    CodePush.debugForceAndroidPlatform = false;
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(engineChannel, null);
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(pluginChannel, null);
    patchDir.deleteSync(recursive: true);
  });

  /// The overlay reads `MediaQuery` for the banner inset and is meant to sit
  /// above the app, so the test provides the ancestor the app would.
  Widget host(Widget child) =>
      MediaQuery(data: const MediaQueryData(), child: child);

  Widget overlay({Key? key, CodePushConfig? config}) => CodePushOverlay(
        key: key,
        config: config,
        child: const Text('app'),
      );

  /// Runs everything that is ready to run without moving the clock: the
  /// update cycle is a chain of short asynchronous hops.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(Duration.zero);
    }
  }

  /// `CodePush.init` as an app calls it in `main()`, with [config]'s values
  /// unless the call says otherwise.
  void initInMain({
    String channel = 'production',
    bool storeOnly = false,
    VoidCallback? onUpdateReady,
  }) =>
      CodePush.init(
        serverUrl: config.serverUrl,
        appId: config.appId,
        releaseVersion: config.releaseVersion,
        interval: config.checkInterval,
        channel: channel,
        disableOnPlayStoreInstalls: storeOnly,
        onUpdateReady: onUpdateReady,
      );

  /// Makes this an Android build, as far as the client can tell, and
  /// answers what it asks the platform side: [appLibHash] for the hash of
  /// the app's own code — which every check waits for before it asks the
  /// server — and [installer] for where the app was installed from.
  void answerPlatform({
    FutureOr<String?> appLibHash,
    FutureOr<String?> installer,
  }) {
    CodePush.debugForceAndroidPlatform = true;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(pluginChannel,
        (MethodCall call) async {
      switch (call.method) {
        case 'getAppLibHash':
          return await appLibHash;
        case 'getInstallerSource':
          return await installer;
      }
      return null;
    });
  }

  String summary() => model.summary(installs: engine.installs);

  /// What a session is owed, as one line: its checks and its launch report.
  String cycle() => 'checks=${model.updateRequests.length} '
      'launchReports=${engine.launchSuccessReports}';

  const banner = 'Update ready. Restart to apply.';

  group('the overlay ends only the session it started (issue #38)', () {
    testWidgets(
        'replaced within one frame (key change): the new overlay gets its '
        'first check, its launch-success report and its periodic check',
        (tester) async {
      // Every check answered, nothing to install: this test counts checks.
      model.limitPerDevice = false;
      model.patch = null;

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('a'),
        config: config,
      )));
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(cycle(), 'checks=1 launchReports=0',
          reason: 'the first overlay ran its first check');

      // Same slot, new key. The framework builds the new overlay — whose
      // initState starts a session — before it disposes the old one, all
      // in this one frame.
      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('b'),
        config: config,
      )));
      await tester.pump(const Duration(seconds: 12));
      await settle(tester);
      expect(cycle(), 'checks=2 launchReports=1',
          reason: 'the new overlay runs its first check, and the launch '
              'is reported healthy once its grace period has passed');

      await tester.pump(config.checkInterval);
      await settle(tester);
      expect(cycle(), 'checks=3 launchReports=1',
          reason: 'the new overlay keeps its periodic check');
    });

    testWidgets(
        'unmounting does not end a session the app started after the '
        'overlay mounted', (tester) async {
      model.limitPerDevice = false;
      model.patch = null;

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);

      // The app takes the update cycle over for itself.
      initInMain();
      await settle(tester);
      final before = model.updateRequests.length;

      await tester.pumpWidget(host(const SizedBox()));
      await tester.pump(config.checkInterval);
      await settle(tester);

      expect(model.updateRequests, hasLength(before + 1),
          reason: 'the app\'s own session keeps its periodic check');
      CodePush.dispose();
    });

    testWidgets('unmounting ends the session the overlay started',
        (tester) async {
      model.limitPerDevice = false;
      model.patch = null;

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(cycle(), 'checks=1 launchReports=0');

      await tester.pumpWidget(host(const SizedBox()));
      await tester.pump(config.checkInterval * 3);
      await settle(tester);

      expect(cycle(), 'checks=1 launchReports=0',
          reason: 'neither the periodic check nor the launch timer '
              'outlives the overlay');
    });

    testWidgets(
        'unmounted and mounted again in a later frame: the second overlay '
        'runs a full session of its own', (tester) async {
      model.limitPerDevice = false;
      model.patch = null;

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      await tester.pumpWidget(host(const SizedBox()));
      await settle(tester);
      await tester.pumpWidget(host(overlay(config: config)));
      await tester.pump(const Duration(seconds: 12));
      await settle(tester);
      expect(cycle(), 'checks=2 launchReports=1');

      await tester.pump(config.checkInterval);
      await settle(tester);
      expect(cycle(), 'checks=3 launchReports=1');
    });
  });

  group('the overlay takes over a check already in flight', () {
    testWidgets(
        'init in main(), an await, then the overlay: the banner shows for '
        'the patch main\'s check was already fetching (issue #37)',
        (tester) async {
      model.holdUpdates = Completer<void>();
      var mainReady = 0;

      // main(): init, then an await before runApp. main's check goes out
      // and uses this device's one check for the window.
      initInMain(onUpdateReady: () => mainReady++);
      await settle(tester);
      expect(model.updateRequests, hasLength(1));

      // runApp(CodePushOverlay(child: ...)): no config of its own, so it
      // reuses main's — the documented combination.
      await tester.pumpWidget(host(overlay()));
      await settle(tester);

      model.holdUpdates!.complete();
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(find.text(banner), findsOneWidget);
      expect(mainReady, 0,
          reason: 'the overlay owns the session now; main\'s callback '
              'must not fire');
    });

    testWidgets(
        'init in main(), then the overlay, with nothing published: the '
        'answer main\'s check gets is not asked for a second time',
        (tester) async {
      model.patch = null;
      model.holdUpdates = Completer<void>();

      initInMain();
      await settle(tester);
      await tester.pumpWidget(host(overlay()));
      await settle(tester);
      model.holdUpdates!.complete();
      await settle(tester);
      await tester.pump(const Duration(minutes: 1));
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[no_patch] downloads=0 installs=0');
      expect(find.text(banner), findsNothing);
    });

    testWidgets(
        'unmounted and remounted mid-download: one download, and the '
        'remounted overlay shows the banner (issue #39)', (tester) async {
      model.holdPatch = Completer<void>();

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.patchRequests, 1, reason: 'the download is in flight');

      await tester.pumpWidget(host(const SizedBox()));
      await settle(tester);
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);

      model.holdPatch!.complete();
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'unmounted mid-download and never remounted: the patch is still '
        'installed, and nothing is left running (issue #39)', (tester) async {
      model.holdPatch = Completer<void>();

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.patchRequests, 1, reason: 'the download is in flight');

      await tester.pumpWidget(host(const SizedBox()));
      model.holdPatch!.complete();
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(CodePush.isRestartPending, isTrue);

      // Nothing periodic survives the unmount. (The test binding also
      // fails a test that ends with a timer still pending.)
      await tester.pump(config.checkInterval * 3);
      await settle(tester);
      expect(model.updateRequests, hasLength(1));
    });

    testWidgets(
        'main\'s check never reaches the server: the overlay\'s own check '
        'runs in its place', (tester) async {
      http.holdConnection = Completer<void>();

      initInMain();
      await settle(tester);
      await tester.pumpWidget(host(overlay()));
      await settle(tester);
      expect(model.updateRequests, isEmpty,
          reason: 'main\'s check is still trying to connect');

      // The connection fails. Nothing was answered, so there is nothing
      // for the overlay's session to take over.
      final connection = http.holdConnection!;
      http.holdConnection = null;
      connection.completeError(const SocketException('connection lost'));
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(find.text(banner), findsOneWidget);
    });

    // What can come back in the server's place when a check fails on its
    // way. None of it is the server's answer, so none of it is an answer
    // for the overlay's session to take over.
    final notAnAnswer = <String, ModelReply Function()>{
      'a 503': () => const ModelReply(HttpStatus.serviceUnavailable),
      'a reply too large to be the server\'s': () =>
          ModelReply(HttpStatus.ok, body: Uint8List(1024 * 1024 + 1)),
      'a 200 that is not the server\'s': () => ModelReply(
            HttpStatus.ok,
            headers: const <String, String>{'content-type': 'text/html'},
            body: utf8.encode('<html>Sign in to this network</html>'),
          ),
      'a 200 whose JSON is not an answer': () =>
          ModelReply(HttpStatus.ok, body: utf8.encode('["ok"]')),
    };
    notAnAnswer.forEach((what, reply) {
      testWidgets(
          'main\'s check gets $what: the overlay\'s own check runs in its '
          'place', (tester) async {
        model.scriptedReplies.add(reply());
        model.holdUpdates = Completer<void>();

        initInMain();
        await settle(tester);
        expect(model.updateRequests, hasLength(1));
        await tester.pumpWidget(host(overlay()));
        await settle(tester);

        model.holdUpdates!.complete();
        await settle(tester);

        expect(
          summary(),
          'updates=2 outcomes=[scripted, offer] downloads=1 installs=1',
        );
        expect(find.text(banner), findsOneWidget);
      });
    });

    testWidgets(
        'main\'s check is refused with a 429: the overlay\'s session does '
        'not put the same check to the server a second time', (tester) async {
      model.scriptedReplies.add(const ModelReply(HttpStatus.tooManyRequests));
      model.holdUpdates = Completer<void>();

      initInMain();
      await settle(tester);
      await tester.pumpWidget(host(overlay()));
      await settle(tester);

      model.holdUpdates!.complete();
      await settle(tester);
      await tester.pump(const Duration(minutes: 1));
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[scripted] downloads=0 installs=0');
      expect(CodePush.status.value, 'Rate limited (429)');
    });

    testWidgets(
        'main\'s check is refused with a 429 that names a wait: the '
        'overlay\'s session does not put the same check to the server at '
        'once, but when the wait is over', (tester) async {
      model.scriptedReplies.add(const ModelReply(
        HttpStatus.tooManyRequests,
        headers: <String, String>{'retry-after': '120'},
      ));
      model.holdUpdates = Completer<void>();

      initInMain();
      await settle(tester);
      await tester.pumpWidget(host(overlay()));
      await settle(tester);

      model.holdUpdates!.complete();
      await settle(tester);
      expect(model.outcomes, <String>['scripted']);
      expect(CodePush.status.value, 'Rate limited (429) — retrying in 120s');

      await tester.pump(const Duration(seconds: 120));
      await settle(tester);
      expect(
        summary(),
        'updates=2 outcomes=[scripted, offer] downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'main\'s check is told to wait: the overlay\'s session does not '
        'put the same check to the server at once, but when the wait is '
        'over', (tester) async {
      // The app was closed and opened again four minutes after its last
      // check.
      model.deviceCheckedEarlier(const Duration(minutes: 4));
      model.holdUpdates = Completer<void>();

      initInMain();
      await settle(tester);
      await tester.pumpWidget(host(overlay()));
      await settle(tester);

      model.holdUpdates!.complete();
      await settle(tester);
      expect(model.outcomes, <String>['rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      await tester.pump(const Duration(minutes: 6));
      await settle(tester);
      expect(
        summary(),
        'updates=2 outcomes=[rate_limited, offer] downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'main\'s check reaches the server and then times out: the '
        'overlay\'s own check runs, is told to wait, and asks again',
        (tester) async {
      model.holdUpdates = Completer<void>();

      // The server takes main's check — the device's turn is used — and
      // its answer never arrives.
      initInMain();
      await settle(tester);
      expect(model.outcomes, <String>['offer']);
      await tester.pumpWidget(host(overlay()));
      await settle(tester);
      model.holdUpdates = null;

      await tester.pump(CodePush.debugHttpRequestTimeout);
      await settle(tester);
      expect(model.outcomes, <String>['offer', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 570s');

      await tester.pump(const Duration(seconds: 570));
      await settle(tester);
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });
  });

  group('a check that is replaced before it has asked the server', () {
    testWidgets(
        'by a session with another configuration: its request is never '
        'sent, and the new session\'s check gets the device\'s turn',
        (tester) async {
      // main()'s check is still working out what to send.
      final appLibHash = Completer<String?>();
      answerPlatform(appLibHash: appLibHash.future);
      initInMain();
      await settle(tester);
      expect(model.updateRequests, isEmpty);
      expect(CodePush.status.value, 'Checking server...');

      // The overlay asks about the beta channel.
      await tester.pumpWidget(host(overlay(
        config: const CodePushConfig(
          serverUrl: 'http://127.0.0.1:1',
          appId: 'app',
          releaseVersion: '1.0.0+1',
          channel: 'beta',
          checkInterval: Duration(minutes: 30),
        ),
      )));
      await settle(tester);

      appLibHash.complete('0' * 64);
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(model.updateRequests.single.queryParameters['channel'], 'beta');
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'by a session that keeps updates off for this install: nothing is '
        'sent at all', (tester) async {
      final appLibHash = Completer<String?>();
      answerPlatform(
        appLibHash: appLibHash.future,
        installer: 'com.android.vending',
      );
      initInMain();
      await settle(tester);
      expect(model.updateRequests, isEmpty);

      initInMain(storeOnly: true);
      await settle(tester);
      expect(CodePush.status.value, startsWith('OTA off'));

      appLibHash.complete('0' * 64);
      await settle(tester);
      await tester.pump(const Duration(minutes: 1));
      await settle(tester);

      expect(model.updateRequests, isEmpty);
      expect(CodePush.status.value, startsWith('OTA off'),
          reason: 'the check that stopped leaves the reason it stopped for');
    });

    for (final installedFrom in <String>['com.android.vending', 'adb']) {
      final store = installedFrom == 'com.android.vending';
      testWidgets(
          'by a session still finding out where the app was installed from: '
          'its request waits for the answer, and is '
          '${store ? 'not sent on a store install' : 'sent on any other'}',
          (tester) async {
        final appLibHash = Completer<String?>();
        final installer = Completer<String?>();
        answerPlatform(
          appLibHash: appLibHash.future,
          installer: installer.future,
        );
        initInMain();
        await settle(tester);

        // Same configuration, with updates left to the store on store
        // installs — and the installer lookup takes its time.
        initInMain(storeOnly: true);
        await settle(tester);

        appLibHash.complete('0' * 64);
        await settle(tester);
        expect(model.updateRequests, isEmpty);
        expect(CodePush.status.value, 'Checking server...');

        installer.complete(installedFrom);
        await settle(tester);
        if (store) {
          expect(model.updateRequests, isEmpty);
          expect(CodePush.status.value, startsWith('OTA off'));
        } else {
          // The check carries on for the new session, whose own first
          // check finds it asking and leaves it to it.
          expect(
            summary(),
            'updates=1 outcomes=[offer] downloads=1 installs=1',
          );
        }
        CodePush.dispose();
      });
    }
  });

  group('a check whose session ends before it has asked the server', () {
    testWidgets(
        'with nothing in its place (the overlay unmounts): it still asks, '
        'and installs what it is offered', (tester) async {
      final appLibHash = Completer<String?>();
      answerPlatform(appLibHash: appLibHash.future);
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.updateRequests, isEmpty);

      await tester.pumpWidget(host(const SizedBox()));
      appLibHash.complete('0' * 64);
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(CodePush.isRestartPending, isTrue);
    });
  });

  group('a check by hand that loses to a check being replaced', () {
    // The app moves from the production channel to the beta channel while
    // production's check is in flight and, in the same breath, checks
    // production by hand. The server answers production's check; that
    // answer is dropped with it. The check by hand asked that very
    // question, so it is not put to the server again — which also leaves
    // the turn to the new session's first check.
    for (final downloading in <bool>[false, true]) {
      testWidgets(
          'it is not asked a second time, and the new session\'s first '
          'check runs (the replaced check was '
          '${downloading ? 'downloading' : 'waiting for its answer'})',
          (tester) async {
        // Every check answered: what this test tells apart is who asks.
        model.limitPerDevice = false;
        final hold = Completer<void>();
        if (downloading) {
          model.holdPatch = hold;
        } else {
          model.holdUpdates = hold;
        }
        var betaReady = 0;

        initInMain();
        await settle(tester);
        expect(model.updateRequests, hasLength(1));

        initInMain(channel: 'beta', onUpdateReady: () => betaReady++);
        unawaited(CodePush.checkAndInstall(
          serverUrl: config.serverUrl,
          appId: config.appId,
          releaseVersion: config.releaseVersion,
        ));
        await settle(tester);

        hold.complete();
        await settle(tester);

        expect(
          model.updateRequests.map((uri) => uri.queryParameters['channel']),
          <String>['production', 'beta'],
        );
        expect(engine.installs, 1);
        expect(betaReady, 1);
        CodePush.dispose();
      });
    }
  });

  group('an install that lands after the session changed', () {
    testWidgets(
        'is removed again, and announced to nobody, when the new session '
        'keeps updates off for this install', (tester) async {
      answerPlatform(installer: 'com.android.vending');
      engine.holdInstall = Completer<void>();
      var storeOnlyReady = 0;

      // The check is past its last network step: the install is inside
      // the engine and completes whatever happens next.
      initInMain();
      await settle(tester);
      expect(engine.installsStarted, 1);

      initInMain(storeOnly: true, onUpdateReady: () => storeOnlyReady++);
      await settle(tester);
      expect(CodePush.status.value, 'OTA off (store-installed build)');
      expect(engine.rollbacks, 1,
          reason: 'the session found nothing to remove');

      engine.holdInstall!.complete();
      await settle(tester);

      expect(engine.installs, 1);
      expect(engine.rollbacks, 2);
      expect(File('${patchDir.path}/patch.vmcode').existsSync(), isFalse,
          reason: 'left in place, the patch would run at the next launch');
      expect(
        File('${patchDir.path}/installed_patch_identity.json').existsSync(),
        isFalse,
        reason: 'nothing stays on record as installed',
      );
      expect(CodePush.isRestartPending, isFalse);
      expect(
        CodePush.status.value,
        'OTA off (store-installed build) — patch removed',
      );
      expect(storeOnlyReady, 0);
      CodePush.dispose();
    });
  });
}
