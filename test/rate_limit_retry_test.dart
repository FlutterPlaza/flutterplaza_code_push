import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// A check the server declines because the device asked too recently is not
/// "no update". When that leaves the running session without an answer, it
/// asks again once the wait the server advertised has passed.
///
/// These tests pin when that retry happens — and, as much, when it must not:
/// when the session already has its answer, after the session has ended,
/// more than once at a time, sooner than the floor, or without end against a
/// server that keeps declining. The server is answered in-process so the
/// advertised wait runs on the test clock.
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

  // The same app, with updates left to the store on store installs.
  const storeOnlyConfig = CodePushConfig(
    serverUrl: 'http://127.0.0.1:1',
    appId: 'app',
    releaseVersion: '1.0.0+1',
    checkInterval: Duration(days: 7),
    disableOnPlayStoreInstalls: true,
  );

  late Directory patchDir;
  late FakeEngine engine;
  late UpdateServerModel model;
  late InProcessHttp http;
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
    http = InProcessHttp(model);
    HttpOverrides.global = http;
    // Every test is a new run of the app: nothing is remembered from the
    // checks of the one before.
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

  /// The app returns to the foreground with no connection: the overlay's
  /// check fails before anything is sent, and the server never sees it.
  Future<void> resumeOffline(WidgetTester tester) async {
    final connection = http.holdConnection = Completer<void>();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    http.holdConnection = null;
    connection.completeError(const SocketException('no route to host'));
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

  /// A check the app makes by hand, about [channel].
  Future<void> checkByHand(
    WidgetTester tester, {
    String channel = 'production',
  }) async {
    unawaited(CodePush.checkAndInstall(
      serverUrl: config.serverUrl,
      appId: config.appId,
      releaseVersion: config.releaseVersion,
      channel: channel,
    ));
    await settle(tester);
  }

  /// Mounts the overlay with nothing published: its first check is answered
  /// "no patch" and opens the device's ten-minute window. From here on the
  /// session has its answer.
  Future<void> mountWithNothingPublished(WidgetTester tester) async {
    model.patch = null;
    await tester.pumpWidget(host(overlay(config: config)));
    await settle(tester);
    expect(model.outcomes, <String>['no_patch']);
  }

  /// Mounts the overlay in an app that was closed and opened again four
  /// minutes after its last check. The first check of this run falls inside
  /// the device's window, with six minutes of it left: the session has no
  /// answer, and is told to wait.
  Future<void> mountInsideAnEarlierWindow(WidgetTester tester) async {
    model.deviceCheckedEarlier(const Duration(minutes: 4));
    await tester.pumpWidget(host(overlay(config: config)));
    await settle(tester);
    expect(model.outcomes, <String>['rate_limited']);
    expect(CodePush.status.value, 'Rate limited — retrying in 360s');
  }

  /// Makes this a store-capable build whose installer lookup answers with
  /// [installer] — at once, or when the returned completer is completed.
  void answerInstallerLookup(FutureOr<String?> installer) {
    CodePush.debugForceAndroidPlatform = true;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      pluginChannel,
      (MethodCall call) async =>
          call.method == 'getInstallerSource' ? await installer : null,
    );
  }

  String summary() => model.summary(installs: engine.installs);

  const banner = 'Update ready. Restart to apply.';

  group('a rate-limited check is asked again', () {
    testWidgets(
        'once the advertised wait has passed — not a second sooner — and '
        'the patch it then finds is installed and announced', (tester) async {
      await mountInsideAnEarlierWindow(tester);
      expect(engine.installs, 0);

      await advance(tester, const Duration(seconds: 359));
      expect(model.updateRequests, hasLength(1),
          reason: 'one second short of the advertised wait');

      await advance(tester, const Duration(seconds: 1));
      expect(
        summary(),
        'updates=2 outcomes=[rate_limited, offer] downloads=1 installs=1',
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
        'when the device\'s turn went to a check about another '
        'configuration', (tester) async {
      await mountWithNothingPublished(tester);

      // The window passes, and the app checks the beta channel by hand:
      // that check is answered and opens a new window.
      await advance(tester, const Duration(minutes: 11));
      await checkByHand(tester, channel: 'beta');
      expect(model.outcomes, <String>['no_patch', 'no_patch']);

      // The session's own next check falls inside it. The answer that
      // used the turn was not an answer to what the session asks.
      await advance(tester, const Duration(minutes: 1));
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 540s');

      await advance(tester, const Duration(minutes: 9));
      expect(
        model.outcomes,
        <String>['no_patch', 'no_patch', 'rate_limited', 'no_patch'],
      );
      expect(
        model.updateRequests.last.queryParameters['channel'],
        'production',
      );
    });

    testWidgets(
        'without downloading again a patch an earlier run of the app '
        'installed', (tester) async {
      // An earlier run finds, downloads and installs the patch.
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');

      // The app is closed and opened again four minutes later: the patch
      // is on the device and nothing awaits a restart any more, and this
      // run remembers nothing of the earlier one's checks.
      await tester.pumpWidget(host(const SizedBox()));
      await advance(tester, const Duration(minutes: 4));
      CodePush.debugSetInstallPendingRestart(false);
      CodePush.debugResetBaselineHashCache();

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      await advance(tester, const Duration(minutes: 6));
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=1 installs=1',
        reason: 'the retry finds the patch already installed',
      );
      expect(CodePush.status.value, 'Patch already installed');
    });
  });

  group('a session that has its answer is not asked for it again early', () {
    testWidgets(
        'a check that comes too soon after the session\'s own is left to '
        'the next regular check', (tester) async {
      await mountWithNothingPublished(tester);

      // Four minutes in, a patch is published and the app comes back to
      // the foreground: a second check inside the device's window.
      await advance(tester, const Duration(minutes: 4));
      model.patch = utf8.encode('published-later');
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(minutes: 30));
      expect(model.updateRequests, hasLength(2),
          reason: 'the session had its answer four minutes before: '
              'nothing was scheduled');

      // The next regular check finds the patch.
      await resume(tester);
      expect(
        summary(),
        'updates=3 outcomes=[no_patch, rate_limited, offer] '
        'downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'an app that comes back every seven minutes has every other check '
        'answered — the window\'s own pace, not one answer per window',
        (tester) async {
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);

      for (var i = 0; i < 8; i++) {
        await advance(tester, const Duration(minutes: 7));
        await resume(tester);
      }

      expect(model.outcomes, <String>[
        'offer', // the session's first check
        'rate_limited', 'offer', // 7 and 14 minutes in
        'rate_limited', 'offer',
        'rate_limited', 'offer',
        'rate_limited', 'offer', // 49 and 56 minutes in
      ]);
      expect(model.patchRequests, 1);
    });

    testWidgets(
        'a session that takes over after the answer is in asks nothing '
        'more', (tester) async {
      var mainReady = 0;

      // main()'s session finds, downloads and installs the patch before
      // the overlay exists.
      initInMain(onUpdateReady: () => mainReady++);
      await settle(tester);
      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
      expect(mainReady, 1);

      // The overlay mounts later. Its own first check is inside the
      // window; the banner does not wait for it, and the question it asks
      // was answered a moment ago.
      await tester.pumpWidget(host(overlay()));
      await settle(tester);
      expect(find.text(banner), findsOneWidget);
      expect(model.outcomes, <String>['offer', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(minutes: 30));
      expect(summary(),
          'updates=2 outcomes=[offer, rate_limited] downloads=1 installs=1');
      expect(find.text(banner), findsOneWidget);
      expect(mainReady, 1);
    });

    testWidgets(
        'a reply telling the device to wait, dropped with a check about '
        'another configuration, reopens nothing', (tester) async {
      model.patch = null;
      initInMain();
      await settle(tester);
      expect(model.outcomes, <String>['no_patch']);

      // Three minutes later a check by hand about the beta channel is on
      // the wire when the app starts its session over.
      await advance(tester, const Duration(minutes: 3));
      model.holdUpdates = Completer<void>();
      await checkByHand(tester, channel: 'beta');
      initInMain();
      await settle(tester);
      model.holdUpdates!.complete();
      await settle(tester);

      // The beta check is dropped, and the new session's first check runs
      // in its place. It is told to wait — three minutes after the answer
      // the session before it got to the very same question.
      expect(
        model.outcomes,
        <String>['no_patch', 'rate_limited', 'rate_limited'],
      );
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(minutes: 30));
      expect(model.updateRequests, hasLength(3));
      CodePush.dispose();
    });

    testWidgets(
        'nor does one dropped with a check about the session\'s own '
        'configuration, on an install a newer session leaves to the store',
        (tester) async {
      model.patch = null;
      initInMain();
      await settle(tester);
      expect(model.outcomes, <String>['no_patch']);

      // Three minutes later a check by hand is on the wire when the
      // overlay mounts with updates left to the store on store installs
      // — and this is one, as the device says once it has been asked.
      await advance(tester, const Duration(minutes: 3));
      model.holdUpdates = Completer<void>();
      await checkByHand(tester);
      final installer = Completer<String?>();
      answerInstallerLookup(installer.future);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      model.holdUpdates!.complete();
      await settle(tester);
      installer.complete('com.android.vending');
      await settle(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, startsWith('OTA off'));

      // The app starts over without the option, and its first check is
      // told to wait too. What was dropped was no answer, and the one
      // the first session got is three minutes old.
      initInMain();
      await settle(tester);
      expect(
        model.outcomes,
        <String>['no_patch', 'rate_limited', 'rate_limited'],
      );
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(minutes: 30));
      expect(model.updateRequests, hasLength(3));
      CodePush.dispose();
    });

    testWidgets(
        'a check that could not connect in the meantime: the server never '
        'saw it, so the answer the app has is still the latest',
        (tester) async {
      await mountWithNothingPublished(tester);

      await advance(tester, const Duration(minutes: 4));
      await resumeOffline(tester);
      expect(CodePush.status.value, startsWith('Error: SocketException'));
      expect(model.updateRequests, hasLength(1));

      await advance(tester, const Duration(minutes: 1));
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(minutes: 30));
      expect(model.updateRequests, hasLength(2));
    });

    testWidgets('an overlay that is mounted again inside the window',
        (tester) async {
      await mountWithNothingPublished(tester);

      await tester.pumpWidget(host(const SizedBox()));
      await advance(tester, const Duration(minutes: 1));
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(minutes: 30));
      expect(model.updateRequests, hasLength(2));
    });
  });

  group('an answer that was lost leaves the question open', () {
    testWidgets('the download of the patch it offered failed', (tester) async {
      model.downloadStatus = HttpStatus.internalServerError;
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(summary(), 'updates=1 outcomes=[offer] downloads=1 installs=0');
      expect(CodePush.status.value, 'Download failed (500)');

      // The session was offered a patch and does not have it: the next
      // check, inside the window, is worth asking again.
      model.downloadStatus = HttpStatus.ok;
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      await advance(tester, const Duration(minutes: 6));
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=2 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'it was about another configuration and was dropped with its '
        'check: the device\'s turn went with it all the same', (tester) async {
      model.patch = null;
      initInMain();
      await settle(tester);
      expect(model.outcomes, <String>['no_patch']);

      // The window passes. A check by hand about the beta channel is
      // answered — and is still on the wire when the app starts its
      // session over, so the answer is dropped with it.
      await advance(tester, const Duration(minutes: 11));
      model.holdUpdates = Completer<void>();
      await checkByHand(tester, channel: 'beta');
      initInMain();
      await settle(tester);
      model.holdUpdates!.complete();
      await settle(tester);
      expect(model.outcomes, <String>['no_patch', 'no_patch', 'rate_limited']);

      // The new session's first check is declined on account of an answer
      // nobody has. What the session before it was told is eleven minutes
      // old: the wait is worth sitting out.
      expect(CodePush.status.value, 'Rate limited — retrying in 600s');

      await advance(tester, const Duration(minutes: 10));
      expect(
        model.outcomes,
        <String>['no_patch', 'no_patch', 'rate_limited', 'no_patch'],
      );
      expect(
        model.updateRequests.last.queryParameters['channel'],
        'production',
      );
      CodePush.dispose();
    });

    testWidgets('the download of the patch it offered never completed',
        (tester) async {
      model.holdPatch = Completer<void>();
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.patchRequests, 1);

      await advance(tester, CodePush.debugHttpRequestTimeout);
      expect(CodePush.status.value, startsWith('Error: TimeoutException'));
      expect(engine.installs, 0);

      model.holdPatch = null;
      await advance(
        tester,
        const Duration(minutes: 4) - CodePush.debugHttpRequestTimeout,
      );
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      await advance(tester, const Duration(minutes: 6));
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=2 installs=1',
      );
    });

    testWidgets(
        'it never arrived: the check that asked for it timed out, after '
        'the session had an earlier answer', (tester) async {
      await mountWithNothingPublished(tester);

      // The window passes and a patch is published. The next check is
      // answered with the offer — the device's turn is used — and the
      // answer never arrives.
      await advance(tester, const Duration(minutes: 11));
      model.patch = utf8.encode('published-later');
      model.holdUpdates = Completer<void>();
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'offer']);
      model.holdUpdates = null;
      await advance(tester, CodePush.debugHttpRequestTimeout);
      expect(CodePush.status.value, startsWith('Error: TimeoutException'));
      expect(engine.installs, 0);

      // The next check, inside the window, is declined on account of an
      // answer the app never got. What the session was told before is
      // older than that: the wait is worth sitting out.
      await advance(tester, const Duration(minutes: 1));
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'offer', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 510s');

      await advance(tester, const Duration(seconds: 510));
      expect(
        summary(),
        'updates=4 outcomes=[no_patch, offer, rate_limited, offer] '
        'downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'an error came back in its place, after the session had an '
        'earlier answer', (tester) async {
      await mountWithNothingPublished(tester);

      // The window passes and a patch is published. The next check is
      // answered with the offer — the device's turn is used — and what
      // comes back to the app is a gateway's error.
      await advance(tester, const Duration(minutes: 11));
      model.patch = utf8.encode('published-later');
      model.lostAnswerReplies.add(const ModelReply(HttpStatus.badGateway));
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'offer']);
      expect(CodePush.status.value, 'No update (502)');
      expect(model.patchRequests, 0);

      await advance(tester, const Duration(minutes: 1));
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'offer', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 540s');

      await advance(tester, const Duration(seconds: 540));
      expect(
        summary(),
        'updates=4 outcomes=[no_patch, offer, rate_limited, offer] '
        'downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    // A check is dropped when a session that leaves updates to the store
    // takes over on a store install. What it had from the server is
    // dropped with it — on the wire still, or already being downloaded.
    for (final downloading in <bool>[false, true]) {
      testWidgets(
          'it was dropped ${downloading ? 'mid-download' : 'as it arrived'} '
          'on an install a newer session leaves to the store', (tester) async {
        // The session gets its answer: nothing published.
        model.patch = null;
        initInMain();
        await settle(tester);
        expect(model.outcomes, <String>['no_patch']);

        // The window passes and a patch is published. A check by hand is
        // answered with the offer — and uses the device's turn.
        await advance(tester, const Duration(minutes: 11));
        model.patch = utf8.encode('published-later');
        final hold = Completer<void>();
        if (downloading) {
          model.holdPatch = hold;
        } else {
          model.holdUpdates = hold;
        }
        await checkByHand(tester);
        expect(model.outcomes, <String>['no_patch', 'offer']);
        expect(model.patchRequests, downloading ? 1 : 0);

        // The overlay mounts with updates left to the store on store
        // installs — and this is one, as the device says once it has
        // been asked.
        final installer = Completer<String?>();
        answerInstallerLookup(installer.future);
        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);

        hold.complete();
        await settle(tester);
        installer.complete('com.android.vending');
        await settle(tester);
        expect(CodePush.status.value, startsWith('OTA off'));
        expect(engine.installs, 0);

        // The app starts over without the option, and its first check is
        // told to wait. The answer the device's turn went to was
        // dropped, so the wait is worth sitting out.
        initInMain();
        await settle(tester);
        expect(model.outcomes, <String>['no_patch', 'offer', 'rate_limited']);
        expect(CodePush.status.value, 'Rate limited — retrying in 600s');

        await advance(tester, const Duration(minutes: 10));
        expect(
          summary(),
          'updates=4 outcomes=[no_patch, offer, rate_limited, offer] '
          'downloads=${downloading ? 2 : 1} installs=1',
        );
        expect(find.text(banner), findsOneWidget);
        CodePush.dispose();
      });
    }
  });

  group('the retry belongs to the session that is running', () {
    testWidgets('ending the session cancels it', (tester) async {
      await mountInsideAnEarlierWindow(tester);

      // The test ends with the retry still six minutes away. The binding
      // fails any test that leaves a timer pending, so passing shows the
      // retry was cancelled along with the session — not merely left to
      // fire and find nobody there.
      await tester.pumpWidget(host(const SizedBox()));
    });

    testWidgets('nothing is asked once the session is over', (tester) async {
      await mountInsideAnEarlierWindow(tester);

      await tester.pumpWidget(host(const SizedBox()));
      await advance(tester, const Duration(hours: 1));

      expect(model.updateRequests, hasLength(1));
    });

    testWidgets(
        'an answer that lands after the session ended schedules nothing',
        (tester) async {
      model.deviceCheckedEarlier(const Duration(minutes: 4));

      // The session's first check is on the wire when the overlay
      // unmounts.
      model.holdUpdates = Completer<void>();
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.outcomes, <String>['rate_limited']);
      await tester.pumpWidget(host(const SizedBox()));
      model.holdUpdates!.complete();
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(1));
    });

    testWidgets(
        'a session that replaces one with a retry pending gets a retry of '
        'its own', (tester) async {
      model.patch = null;
      model.deviceCheckedEarlier(const Duration(minutes: 4));

      // main()'s session: its first check is told to wait.
      initInMain();
      await settle(tester);
      expect(model.outcomes, <String>['rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      // The overlay mounts and takes over. Its first check is told to
      // wait as well; main()'s retry went with main()'s session.
      await tester.pumpWidget(host(overlay()));
      await settle(tester);
      expect(model.outcomes, <String>['rate_limited', 'rate_limited']);

      await advance(tester, const Duration(minutes: 6));
      expect(
        model.outcomes,
        <String>['rate_limited', 'rate_limited', 'no_patch'],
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
      model.deviceCheckedEarlier(const Duration(minutes: 4));

      initInMain();
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      // The app now turns updates off for store installs — and this is
      // one.
      answerInstallerLookup('com.android.vending');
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
      expect(model.updateRequests, hasLength(1));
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

    // A 429 is the request being refused for coming too often — by the
    // server's own request limit, or by something in front of it.
    const refusedFor120s = ModelReply(
      HttpStatus.tooManyRequests,
      headers: <String, String>{'retry-after': '120'},
    );

    testWidgets(
        'a 429 that names a wait: the session has no answer, so the check '
        'is repeated when the wait is over', (tester) async {
      model.scriptedReplies.add(refusedFor120s);
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.outcomes, <String>['scripted']);
      expect(CodePush.status.value, 'Rate limited (429) — retrying in 120s');

      await advance(tester, const Duration(seconds: 119));
      expect(model.updateRequests, hasLength(1));
      await advance(tester, const Duration(seconds: 1));
      expect(
        summary(),
        'updates=2 outcomes=[scripted, offer] downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'a 429 that names a wait, when the app already has the answer: '
        'nothing is scheduled', (tester) async {
      await mountWithNothingPublished(tester);

      await advance(tester, const Duration(minutes: 1));
      model.scriptedReplies.add(refusedFor120s);
      await resume(tester);
      expect(model.outcomes, <String>['no_patch', 'scripted']);
      expect(CodePush.status.value, 'Rate limited (429)');

      await advance(tester, const Duration(minutes: 30));
      expect(model.updateRequests, hasLength(2));
    });

    testWidgets(
        'a 429 that names a wait leaves a retry that was pending where it '
        'is: refusals neither bring it forward nor use it up', (tester) async {
      await mountInsideAnEarlierWindow(tester);

      // Six minutes of the device's window are left, and the repeat is
      // due when it ends. Three checks on the way there are each
      // refused for thirty seconds.
      const refusedFor30s = ModelReply(
        HttpStatus.tooManyRequests,
        headers: <String, String>{'retry-after': '30'},
      );
      for (var i = 0; i < 3; i++) {
        await advance(tester, const Duration(minutes: 1));
        model.scriptedReplies.add(refusedFor30s);
        await resume(tester);
        expect(CodePush.status.value, 'Rate limited (429) — retry pending');
      }
      expect(
        model.outcomes,
        <String>['rate_limited', 'scripted', 'scripted', 'scripted'],
      );

      // No repeat thirty seconds after any of them: had each refusal
      // moved the repeat, it would have come inside the window, been
      // told to wait, and the third would have been the last.
      await advance(tester, const Duration(minutes: 2, seconds: 59));
      expect(model.updateRequests, hasLength(4));

      // The one that was pending comes when the window ends.
      await advance(tester, const Duration(seconds: 1));
      expect(
        summary(),
        'updates=5 outcomes=[rate_limited, scripted, scripted, scripted, '
        'offer] downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'a 429 that names a longer wait than the pending retry has left '
        'does not put it off either', (tester) async {
      model.patch = null;
      await mountInsideAnEarlierWindow(tester);

      // Five minutes in, one minute of the window is left; a check is
      // refused for two.
      await advance(tester, const Duration(minutes: 5));
      model.scriptedReplies.add(refusedFor120s);
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited (429) — retry pending');

      await advance(tester, const Duration(minutes: 1));
      expect(
        model.outcomes,
        <String>['rate_limited', 'scripted', 'no_patch'],
      );
    });
  });

  group('the retry is about what the session asks', () {
    testWidgets(
        'a rate-limited check about another configuration is not the '
        'session\'s to retry', (tester) async {
      await mountWithNothingPublished(tester);

      await checkByHand(tester, channel: 'beta');
      expect(model.outcomes, <String>['no_patch', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited');

      await advance(tester, const Duration(hours: 2));
      expect(model.updateRequests, hasLength(2));
    });

    testWidgets(
        'a rate-limited check about another configuration says nothing of '
        'the session\'s pending retry, and leaves it alone', (tester) async {
      model.patch = null;
      await mountInsideAnEarlierWindow(tester);

      await advance(tester, const Duration(minutes: 1));
      await checkByHand(tester, channel: 'beta');
      expect(model.outcomes, <String>['rate_limited', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited');

      // The session's retry comes when its own answer said, about its
      // own channel.
      await advance(tester, const Duration(minutes: 5));
      expect(
        model.outcomes,
        <String>['rate_limited', 'rate_limited', 'no_patch'],
      );
      expect(
        model.updateRequests.last.queryParameters['channel'],
        'production',
      );
    });

    testWidgets(
        'an answer about another configuration does not stand in for the '
        'one the session is waiting to ask', (tester) async {
      model.patch = null;
      await mountInsideAnEarlierWindow(tester);

      // This once the server answers a check inside the window, and the
      // check it answers is the one about the beta channel.
      model.limitPerDevice = false;
      await checkByHand(tester, channel: 'beta');
      model.limitPerDevice = true;
      expect(model.outcomes, <String>['rate_limited', 'no_patch']);

      // The session's own question is still open, and is still asked.
      await advance(tester, const Duration(minutes: 6));
      expect(
        model.outcomes,
        <String>['rate_limited', 'no_patch', 'no_patch'],
      );
      expect(
        model.updateRequests.last.queryParameters['channel'],
        'production',
      );
    });

    // Nor does anything that is not the server's answer to the question:
    // the retry that was waiting keeps waiting.
    void retrySurvives(String what, ModelReply reply, Matcher status) {
      testWidgets('nor does $what: the retry still comes', (tester) async {
        model.patch = null;
        await mountInsideAnEarlierWindow(tester);

        await advance(tester, const Duration(minutes: 1));
        model.scriptedReplies.add(reply);
        await resume(tester);
        expect(CodePush.status.value, status);

        await advance(tester, const Duration(minutes: 5));
        expect(
          model.outcomes,
          <String>['rate_limited', 'scripted', 'no_patch'],
        );
      });
    }

    retrySurvives(
      'a check that came back with a 503',
      const ModelReply(HttpStatus.serviceUnavailable),
      equals('No update (503)'),
    );
    retrySurvives(
      'a check refused with a 429 that names no wait',
      const ModelReply(HttpStatus.tooManyRequests),
      equals('Rate limited (429) — retry pending'),
    );
    retrySurvives(
      'a 200 that is not the server\'s',
      ModelReply(HttpStatus.ok, body: utf8.encode('<html>Sign in</html>')),
      startsWith('Error: '),
    );
  });

  group('the most recent answer decides', () {
    testWidgets('when: a longer wait advertised later moves the retry',
        (tester) async {
      model.patch = null;
      model.declineAllAdvertising = '60';
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 60s');

      await advance(tester, const Duration(seconds: 30));
      model.declineAllAdvertising = '120';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 120s');
      expect(model.updateRequests, hasLength(2));

      // The first answer's minute is up thirty seconds from here; the
      // two minutes the second answer asked for are what count.
      await advance(tester, const Duration(seconds: 119));
      expect(model.updateRequests, hasLength(2));

      await advance(tester, const Duration(seconds: 1));
      expect(model.updateRequests, hasLength(3));
    });

    testWidgets(
        'only when it names a wait the client can use: one that names '
        'none leaves the pending retry where it is', (tester) async {
      model.patch = null;
      model.declineAllAdvertising = '60';
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 60s');

      // The same window, a moment later: declined again, and this time
      // the answer says nothing the client can use about the wait.
      model.declineAllAdvertising = '';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retry pending');
      expect(model.updateRequests, hasLength(2));

      // The minute the first answer asked for is still what counts.
      await advance(tester, const Duration(seconds: 59));
      expect(model.updateRequests, hasLength(2));
      await advance(tester, const Duration(seconds: 1));
      expect(model.updateRequests, hasLength(3));

      // That retry was declined without a usable wait as well, and now
      // nothing is pending: the status says so, and nothing comes.
      expect(CodePush.status.value, 'Rate limited');
      await advance(tester, const Duration(hours: 2));
      expect(model.updateRequests, hasLength(3));
    });

    testWidgets('an answered check in the meantime takes the retry\'s place',
        (tester) async {
      model.patch = null;
      // One second of the earlier window is left: the server advertises
      // 1s, and the client waits its thirty-second floor.
      model.deviceCheckedEarlier(const Duration(minutes: 9, seconds: 59));
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 30s');

      // Two seconds later the window is over, and a regular check is
      // answered. What the retry was waiting to ask has been asked.
      await advance(tester, const Duration(seconds: 2));
      await resume(tester);
      expect(model.outcomes, <String>['rate_limited', 'no_patch']);

      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(2));
    });
  });

  group('retries stay bounded', () {
    testWidgets(
        'several rate-limited checks in one window share a single retry, '
        'and the answer it gets ends the matter', (tester) async {
      model.patch = null;
      await mountInsideAnEarlierWindow(tester);
      await advance(tester, const Duration(minutes: 4));
      await resume(tester);
      expect(model.outcomes, <String>['rate_limited', 'rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 120s');

      // Two minutes of the window are left.
      await advance(tester, const Duration(seconds: 119));
      expect(model.updateRequests, hasLength(2));

      await advance(tester, const Duration(seconds: 1));
      expect(
        model.outcomes,
        <String>['rate_limited', 'rate_limited', 'no_patch'],
        reason: 'one retry when the window ends, not one per declined '
            'check',
      );

      await advance(tester, const Duration(hours: 6));
      expect(model.updateRequests, hasLength(3),
          reason: 'the retry was answered; nothing is left to ask');
    });

    testWidgets('never sooner than thirty seconds, whatever is advertised',
        (tester) async {
      model.patch = null;
      // One second before the window ends: the server advertises 1s.
      model.deviceCheckedEarlier(const Duration(minutes: 9, seconds: 59));
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.outcomes, <String>['rate_limited']);
      expect(CodePush.status.value, 'Rate limited — retrying in 30s');

      await advance(tester, const Duration(seconds: 29));
      expect(model.updateRequests, hasLength(1));

      await advance(tester, const Duration(seconds: 1));
      expect(model.outcomes, <String>['rate_limited', 'no_patch']);
    });

    testWidgets(
        'a server that keeps declining is retried three times, then left '
        'alone until it answers a check again', (tester) async {
      model.declineAllAdvertising = '0';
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

      // The server recovers and answers a check: the slate is clean. (The
      // patch it offers fails to download, so the session is still
      // without it and its question open.)
      model.declineAllAdvertising = null;
      model.downloadStatus = HttpStatus.internalServerError;
      await resume(tester);
      expect(model.outcomes.last, 'offer');
      expect(CodePush.status.value, 'Download failed (500)');

      // It goes back to declining, and gets three retries again.
      model.declineAllAdvertising = '0';
      await resume(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 30s');
      await advance(tester, const Duration(hours: 1));
      expect(model.updateRequests, hasLength(10),
          reason: 'six so far, the declined check, and three retries');
      expect(CodePush.status.value, 'Rate limited');
    });

    testWidgets('a wait the client cannot use schedules nothing',
        (tester) async {
      model.patch = null;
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

      // The session never gets an answer in this test, so every declined
      // check is one it would ask again — given a wait it can use.
      model.declineAllAdvertising = unusable.first;
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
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
