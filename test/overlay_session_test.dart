import 'dart:async';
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
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(engineChannel, null);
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

  /// `CodePush.init` as an app calls it in `main()`, with [config]'s values.
  void initInMain({VoidCallback? onUpdateReady}) => CodePush.init(
        serverUrl: config.serverUrl,
        appId: config.appId,
        releaseVersion: config.releaseVersion,
        interval: config.checkInterval,
        onUpdateReady: onUpdateReady,
      );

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
  });
}
