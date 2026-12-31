import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// A check the server declines because the device asked too recently is not
/// "no update": the question is still open, and the running session asks it
/// again once the wait the server advertised has passed.
///
/// These tests pin when that retry happens — and, as much, when it must not:
/// after the session has ended, more than once at a time, sooner than the
/// floor, or without end against a server that keeps declining. The server
/// is answered in-process so the advertised wait runs on the test clock.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  const engineChannel = MethodChannel('flutter/codepush', JSONMethodCodec());
  const pluginChannel = MethodChannel('flutterplaza_code_push');

  // A week between periodic checks: within these tests, any check that is
  // neither a session's first nor triggered by the test is a retry.
  const config = CodePushConfig(
    serverUrl: 'http://127.0.0.1:1',
    appId: 'app',
    releaseVersion: '1.0.0+1',
    checkInterval: Duration(days: 7),
  );

  late Directory patchDir;
  late FakeEngine engine;
  late UpdateServerModel model;
  HttpOverrides? savedOverrides;

  setUp(() {
    patchDir = Directory.systemTemp.createTempSync('cp_rate_limit');
    engine = FakeEngine(patchDir);
    // The server answers a device once every ten minutes.
    model = UpdateServerModel(
      now: () => binding.clock.now(),
      window: const Duration(minutes: 10),
    );
    savedOverrides = HttpOverrides.current;
    HttpOverrides.global = InProcessHttp(model);
    CodePush.debugResetBaselineHashCache();
    // Latched per process as a future that belongs to the fake-clock zone
    // of the test that created it; see overlay_session_test.dart.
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

  Widget host(Widget child) =>
      MediaQuery(data: const MediaQueryData(), child: child);

  Widget overlay({CodePushConfig? config}) =>
      CodePushOverlay(config: config, child: const Text('app'));

  /// Runs everything that is ready to run without moving the clock.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump(Duration.zero);
    }
  }

  /// Moves the clock, then lets whatever came due run to its end.
  Future<void> advance(WidgetTester tester, Duration time) async {
    await tester.pump(time);
    await settle(tester);
  }

  /// The app returns to the foreground, which makes the overlay check.
  Future<void> resume(WidgetTester tester) async {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
  }

  /// `CodePush.init` as an app calls it in `main()`, with [config]'s values.
  void initInMain({VoidCallback? onUpdateReady}) => CodePush.init(
        serverUrl: config.serverUrl,
        appId: config.appId,
        releaseVersion: config.releaseVersion,
        interval: config.checkInterval,
        onUpdateReady: onUpdateReady,
      );

  /// A check the app makes by hand about the beta channel — not what the
  /// running session, on the production channel, is asking.
  Future<void> checkBetaByHand(WidgetTester tester) async {
    unawaited(CodePush.checkAndInstall(
      serverUrl: config.serverUrl,
      appId: config.appId,
      releaseVersion: config.releaseVersion,
      channel: 'beta',
    ));
    await settle(tester);
  }

  /// Mounts the overlay with nothing published: its first check is answered
  /// "no patch" and opens the device's ten-minute window.
  Future<void> mountWithNothingPublished(WidgetTester tester) async {
    model.patch = null;
    await tester.pumpWidget(host(overlay(config: config)));
    await settle(tester);
    expect(model.outcomes, <String>['no_patch']);
  }

  String summary() => model.summary(installs: engine.installs);

  const banner = 'Update ready. Restart to apply.';

  group('a rate-limited check is asked again', () {
    testWidgets(
        'once the advertised wait has passed — not a second sooner — and '
        'the patch it then finds is installed and announced', (tester) async {
      await mountWithNothingPublished(tester);

      // Four minutes in, a patch is published and the app comes back to
      // the foreground: a second check inside the device's window, with
      // six minutes of it left.
      await advance(tester, const Duration(minutes: 4));
      model.patch = utf8.encode('published-later');
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');
      expect(engine.installs, 0);

      await advance(tester, const Duration(seconds: 359));
      expect(model.updateRequests, hasLength(2),
          reason: 'one second short of the advertised wait');

      await advance(tester, const Duration(seconds: 1));
      expect(
        summary(),
        'updates=3 outcomes=[no_patch, rate_limited, offer] '
        'downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'for a session whose configuration differs from the one that used '
        'the device\'s check', (tester) async {
      model.holdUpdates = Completer<void>();

      // main() starts a session on the production channel; its check is on
      // the wire, and the device's check for this window is spent.
      initInMain();
      await settle(tester);
      expect(model.updateRequests, hasLength(1));

      // The overlay asks for the beta channel: a different question, so
      // the production answer is of no use to it and it must ask again.
      await tester.pumpWidget(host(overlay(
        config: const CodePushConfig(
          serverUrl: 'http://127.0.0.1:1',
          appId: 'app',
          releaseVersion: '1.0.0+1',
          channel: 'beta',
          checkInterval: Duration(days: 7),
        ),
      )));
      await settle(tester);
      model.holdUpdates!.complete();
      await settle(tester);

      expect(summary(),
          'updates=2 outcomes=[offer, rate_limited] downloads=0 installs=0');
      expect(CodePush.status.value, 'Rate limited — retrying in 600s');

      await advance(tester, const Duration(seconds: 599));
      expect(model.updateRequests, hasLength(2));

      await advance(tester, const Duration(seconds: 1));
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=1 installs=1',
      );
      expect(model.updateRequests.last.queryParameters['channel'], 'beta');
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'without downloading again a patch an earlier session already '
        'installed', (tester) async {
      var mainReady = 0;

      // main()'s session finds, downloads and installs the patch before
      // the overlay exists.
      initInMain(onUpdateReady: () => mainReady++);
      await settle(tester);
      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(mainReady, 1);

      // The overlay mounts later. Its own first check is inside the
      // window, but the banner does not wait for it.
      await tester.pumpWidget(host(overlay()));
      await settle(tester);
      expect(find.text(banner), findsOneWidget);
      expect(model.outcomes, <String>['offer', 'rate_limited']);

      await advance(tester, const Duration(minutes: 10));
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=1 installs=1',
        reason: 'the retry finds the patch already installed',
      );
      expect(find.text(banner), findsOneWidget);
      expect(mainReady, 1);
    });
  });

  group('the retry belongs to the session that is running', () {
    testWidgets('ending the session cancels it', (tester) async {
      await mountWithNothingPublished(tester);
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      // The test ends with the retry still six minutes away. The binding
      // fails any test that leaves a timer pending, so passing shows the
      // retry was cancelled along with the session — not merely left to
      // fire and find nobody there.
      await tester.pumpWidget(host(const SizedBox()));
    });

    testWidgets('nothing is asked once the session is over', (tester) async {
      await mountWithNothingPublished(tester);
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      expect(model.updateRequests, hasLength(2));

      await tester.pumpWidget(host(const SizedBox()));
      await advance(tester, const Duration(hours: 1));

      expect(model.updateRequests, hasLength(2));
    });

    testWidgets(
        'an answer that lands after the session ended schedules nothing',
        (tester) async {
      await mountWithNothingPublished(tester);
      await advance(tester, const Duration(minutes: 4));

      // The second check is on the wire when the overlay unmounts.
      model.holdUpdates = Completer<void>();
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      await tester.pumpWidget(host(const SizedBox()));
      model.holdUpdates!.complete();
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(2));
    });

    testWidgets(
        'a session that replaces one with a retry pending gets a retry of '
        'its own', (tester) async {
      model.patch = null;

      // main()'s session: its first check is answered, and a second one
      // four minutes later is told to wait.
      initInMain();
      await settle(tester);
      await advance(tester, const Duration(minutes: 4));
      unawaited(CodePush.checkAndInstall(
        serverUrl: config.serverUrl,
        appId: config.appId,
        releaseVersion: config.releaseVersion,
      ));
      await settle(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      // The overlay mounts and takes over. Its first check is told to
      // wait as well; main()'s retry went with main()'s session.
      await tester.pumpWidget(host(overlay()));
      await settle(tester);
      expect(
          model.outcomes, <String>['no_patch', 'rate_limited', 'rate_limited']);

      await advance(tester, const Duration(minutes: 6));
      expect(
        model.outcomes,
        <String>['no_patch', 'rate_limited', 'rate_limited', 'no_patch'],
        reason: 'one retry when the window ends: the overlay\'s',
      );
    });
  });

  group('a new session and the retries of the one before it', () {
    testWidgets('it starts with a clean slate', (tester) async {
      model.declineAllAdvertising = '0';
      model.patch = null;

      initInMain();
      await settle(tester);
      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(4),
          reason: 'the first check and three retries');

      initInMain();
      await settle(tester);
      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(8),
          reason: 'the new session\'s first check, and three retries of '
              'its own');

      CodePush.dispose();
    });

    testWidgets(
        'one that keeps updates off inherits no retry: nothing more is '
        'asked', (tester) async {
      model.patch = null;

      initInMain();
      await settle(tester);
      await advance(tester, const Duration(minutes: 4));
      unawaited(CodePush.checkAndInstall(
        serverUrl: config.serverUrl,
        appId: config.appId,
        releaseVersion: config.releaseVersion,
      ));
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      // The app now turns updates off for store installs — and this is
      // one.
      CodePush.debugForceAndroidPlatform = true;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        pluginChannel,
        (MethodCall call) async =>
            call.method == 'getInstallerSource' ? 'com.android.vending' : null,
      );
      CodePush.init(
        serverUrl: config.serverUrl,
        appId: config.appId,
        releaseVersion: config.releaseVersion,
        interval: config.checkInterval,
        disableOnPlayStoreInstalls: true,
      );
      await settle(tester);
      expect(CodePush.status.value, startsWith('OTA off'));

      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(2));
    });
  });

  group('what counts as rate-limited', () {
    testWidgets('an offer is an offer, whatever marker the answer carries',
        (tester) async {
      model.extraOfferHeaders = const <String, String>{
        'x-codepush-status': 'rate_limited',
        'retry-after': '60',
      };

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);

      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(find.text(banner), findsOneWidget);
    });
  });

  group('the retry is about what the session asks', () {
    testWidgets(
        'a rate-limited check about another configuration is not the '
        'session\'s to retry', (tester) async {
      await mountWithNothingPublished(tester);

      await checkBetaByHand(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(hours: 2));
      expect(model.updateRequests, hasLength(2));
    });

    testWidgets(
        'an answer about another configuration does not stand in for the '
        'one the session is waiting to ask', (tester) async {
      await mountWithNothingPublished(tester);
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      // This once the server answers a check inside the window, and the
      // check it answers is the one about the beta channel.
      model.limitPerDevice = false;
      await checkBetaByHand(tester);
      model.limitPerDevice = true;
      expect(model.outcomes, <String>['no_patch', 'rate_limited', 'no_patch']);

      // The session's own question is still open, and is still asked.
      await advance(tester, const Duration(minutes: 6));
      expect(
        model.outcomes,
        <String>['no_patch', 'rate_limited', 'no_patch', 'no_patch'],
      );
      expect(
        model.updateRequests.last.queryParameters['channel'],
        'production',
      );
    });
  });

  group('the most recent answer decides', () {
    testWidgets('when: a longer wait advertised later moves the retry',
        (tester) async {
      await mountWithNothingPublished(tester);

      model.declineAllAdvertising = '60';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 60s');

      await advance(tester, const Duration(seconds: 30));
      model.declineAllAdvertising = '120';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 120s');
      expect(model.updateRequests, hasLength(3));

      // The first answer's minute is up thirty seconds from here; the
      // two minutes the second answer asked for are what count.
      await advance(tester, const Duration(seconds: 119));
      expect(model.updateRequests, hasLength(3));

      await advance(tester, const Duration(seconds: 1));
      expect(model.updateRequests, hasLength(4));
    });

    testWidgets('whether: one with no usable wait leaves no retry pending',
        (tester) async {
      await mountWithNothingPublished(tester);

      model.declineAllAdvertising = '60';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 60s');

      model.declineAllAdvertising = '';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(hours: 2));
      expect(model.updateRequests, hasLength(3),
          reason: 'the status says no retry is coming, and none comes');
    });
  });

  group('retries stay bounded', () {
    testWidgets(
        'several rate-limited checks in one window share a single retry, '
        'and the answer it gets ends the matter', (tester) async {
      await mountWithNothingPublished(tester);
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      expect(
          model.outcomes, <String>['no_patch', 'rate_limited', 'rate_limited']);

      // Two minutes of the window are left.
      await advance(tester, const Duration(seconds: 119));
      expect(model.updateRequests, hasLength(3));

      await advance(tester, const Duration(seconds: 1));
      expect(
        model.outcomes,
        <String>['no_patch', 'rate_limited', 'rate_limited', 'no_patch'],
        reason: 'one retry when the window ends, not one per declined '
            'check',
      );

      await advance(tester, const Duration(hours: 6));
      expect(model.updateRequests, hasLength(4),
          reason: 'the retry was answered; nothing is left to ask');
    });

    testWidgets('never sooner than thirty seconds, whatever is advertised',
        (tester) async {
      await mountWithNothingPublished(tester);

      // One second before the window ends: the server advertises 1s.
      await advance(tester, const Duration(minutes: 9, seconds: 59));
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 30s');

      await advance(tester, const Duration(seconds: 29));
      expect(model.updateRequests, hasLength(2));

      await advance(tester, const Duration(seconds: 1));
      expect(model.outcomes, <String>['no_patch', 'rate_limited', 'no_patch']);
    });

    testWidgets(
        'a server that keeps declining is retried three times, then left '
        'alone until it answers a check again', (tester) async {
      model.declineAllAdvertising = '0';
      model.patch = null;
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.updateRequests, hasLength(1));

      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(4),
          reason: 'the first check and three retries');
      expect(CodePush.status.value, 'Rate limited');

      // A regular check is still made — and still declined — but it does
      // not start another round of retries.
      await resume(tester);
      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(5));

      // The server recovers and answers a check: the slate is clean, and
      // the next declined check is retried again.
      model.declineAllAdvertising = null;
      await resume(tester);
      expect(model.outcomes.last, 'no_patch');
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      expect(model.outcomes.last, 'rate_limited');
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');
      await advance(tester, const Duration(minutes: 6));
      expect(model.updateRequests, hasLength(8));
      expect(model.outcomes.last, 'no_patch');
    });

    testWidgets('a wait the client cannot use schedules nothing',
        (tester) async {
      await mountWithNothingPublished(tester);

      const unusable = <String>[
        '', // none advertised
        'soon',
        '-5',
        '1.5',
        '0x10',
        '3601', // longer than the client waits
        '99999999999999999999',
        'Wed, 21 Oct 2026 07:28:00 GMT',
      ];
      for (final advertised in unusable) {
        final before = model.updateRequests.length;
        model.declineAllAdvertising = advertised;
        await resume(tester);
        expect(CodePush.status.value, 'Rate limited',
            reason: 'advertised: "$advertised"');
        await advance(tester, const Duration(hours: 2));
        expect(model.updateRequests, hasLength(before + 1),
            reason: 'advertised: "$advertised"');
      }

      // The longest wait the client does schedule.
      model.declineAllAdvertising = '3600';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 3600s');
    });
  });
}
