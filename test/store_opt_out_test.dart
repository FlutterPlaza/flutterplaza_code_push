import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// `disableOnPlayStoreInstalls`: on a build installed from the Play Store,
/// with the option on, no update check goes out — whoever asks for one, and
/// for the rest of the app run once the option has been set.
///
/// The harness is the one `overlay_session_test.dart` uses — the real update
/// cycle, the server answered in-process, everything on the test clock — on a
/// build that reads as Android, with the answer to "where was this app
/// installed from?" in each test's hands.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  const engineChannel = MethodChannel('flutter/codepush', JSONMethodCodec());
  const pluginChannel = MethodChannel('flutterplaza_code_push');

  const playStore = 'com.android.vending';
  const anotherStore = 'com.example.store';

  // What `CodePush.status` reads once the option keeps updates off.
  const off = 'OTA off (store-installed build)';
  const offPatchRemoved = 'OTA off (store-installed build) — patch removed';

  const nothingSent = 'updates=0 outcomes=[] downloads=0 installs=0';
  const oneInstall = 'updates=1 outcomes=[offer] downloads=1 installs=1';
  const banner = 'Update ready. Restart to apply.';

  const config = CodePushConfig(
    serverUrl: 'http://127.0.0.1:1',
    appId: 'app',
    releaseVersion: '1.0.0+1',
    checkInterval: Duration(minutes: 30),
  );

  // The same app, with updates left to the store on store installs.
  const storeOnlyConfig = CodePushConfig(
    serverUrl: 'http://127.0.0.1:1',
    appId: 'app',
    releaseVersion: '1.0.0+1',
    checkInterval: Duration(minutes: 30),
    disableOnPlayStoreInstalls: true,
  );

  late Directory patchDir;
  late FakeEngine engine;
  late UpdateServerModel model;
  HttpOverrides? savedOverrides;

  /// Every value `CodePush.status` took, in order.
  late List<String> statuses;

  /// What each check made by hand returned, in the order they ended.
  late List<bool> handResults;

  /// How often the device was asked where the app was installed from, and
  /// for the hash of the app's own code — which a check asks for before it
  /// puts its request together.
  late int installerLookups;
  late int appLibHashLookups;

  void recordStatus() => statuses.add(CodePush.status.value);

  setUp(() {
    patchDir = Directory.systemTemp.createTempSync('cp_store_opt_out');
    engine = FakeEngine(patchDir);
    model = UpdateServerModel(now: () => binding.clock.now());
    savedOverrides = HttpOverrides.current;
    HttpOverrides.global = InProcessHttp(model);
    statuses = <String>[];
    handResults = <bool>[];
    installerLookups = 0;
    appLibHashLookups = 0;
    CodePush.debugResetBaselineHashCache();
    CodePush.debugResetCrashProtectionLatch();
    CodePush.debugSetInstallPendingRestart(false);
    CodePush.lastConfig = null;
    CodePush.status.value = 'init';
    CodePush.status.addListener(recordStatus);
    binding.defaultBinaryMessenger
        .setMockMethodCallHandler(engineChannel, engine.handle);
  });

  tearDown(() {
    CodePush.status.removeListener(recordStatus);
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

  /// Answers what the client asks the platform side. [installer] is called
  /// for every lookup of where the app was installed from, so a test can
  /// hold the answer back, change it, or fail the lookup.
  void answerPlatformSide(FutureOr<String?> Function() installer) {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(pluginChannel,
        (MethodCall call) async {
      switch (call.method) {
        case 'getAppLibHash':
          appLibHashLookups++;
          return null;
        case 'getInstallerSource':
          installerLookups++;
          return await installer();
      }
      return null;
    });
  }

  /// Makes this an Android build, as far as the client can tell.
  void onAndroid({required FutureOr<String?> Function() installer}) {
    CodePush.debugForceAndroidPlatform = true;
    answerPlatformSide(installer);
  }

  Widget host(Widget child) =>
      MediaQuery(data: const MediaQueryData(), child: child);

  Widget overlay({Key? key, required CodePushConfig config}) =>
      CodePushOverlay(key: key, config: config, child: const Text('app'));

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

  /// `CodePush.init` as an app calls it in `main()`.
  void initInMain({bool storeOnly = false, VoidCallback? onUpdateReady}) =>
      CodePush.init(
        serverUrl: config.serverUrl,
        appId: config.appId,
        releaseVersion: config.releaseVersion,
        interval: config.checkInterval,
        disableOnPlayStoreInstalls: storeOnly,
        onUpdateReady: onUpdateReady,
      );

  /// A check the app makes by hand. What it returns lands in [handResults]
  /// once it has ended.
  Future<void> checkByHand(
    WidgetTester tester, {
    String channel = 'production',
    VoidCallback? onUpdateReady,
  }) async {
    unawaited(CodePush.checkAndInstall(
      serverUrl: config.serverUrl,
      appId: config.appId,
      releaseVersion: config.releaseVersion,
      channel: channel,
      onUpdateReady: onUpdateReady,
    ).then(handResults.add));
    await settle(tester);
  }

  String summary() => model.summary(installs: engine.installs);

  File patchFile() => File('${patchDir.path}/patch.vmcode');

  /// The device id the client creates for its first update check.
  File deviceIdFile() => File('${patchDir.path}/device_id');

  group('on a Play Store install, with the option on', () {
    testWidgets(
        'the session checks neither when it starts nor later, and the status '
        'says why', (tester) async {
      onAndroid(installer: () => playStore);

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(CodePush.status.value, off);

      await advance(tester, config.checkInterval * 3);
      expect(summary(), nothingSent);
      expect(find.text(banner), findsNothing);
    });

    testWidgets(
        'the overlay does not check when the app returns from the '
        'background: nothing is sent, and nothing is prepared to be sent',
        (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      statuses.clear();

      await resume(tester);
      await advance(tester, const Duration(minutes: 1));

      expect(summary(), nothingSent);
      expect(statuses, isEmpty,
          reason: 'the status already says updates are off; a check that '
              'is not made has nothing to add');
      expect(CodePush.status.value, off);
      expect(find.text(banner), findsNothing);
      expect(appLibHashLookups, 0);
      expect(deviceIdFile().existsSync(), isFalse,
          reason: 'a check that is not made creates no device id');
    });

    testWidgets('a check by hand is not made: it returns false and says why',
        (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      var ready = 0;

      await checkByHand(tester, onUpdateReady: () => ready++);

      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
      expect(ready, 0);
      expect(find.text(banner), findsNothing);
    });

    testWidgets('nor is one about another channel', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      await checkByHand(tester, channel: 'beta');

      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
    });

    testWidgets(
        'nor one made after the session has ended — and it does no work at '
        'all: nothing is prepared, nothing is written', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      // The overlay unmounts, which ends the session it started.
      await tester.pumpWidget(host(const SizedBox()));
      await settle(tester);
      statuses.clear();
      await checkByHand(tester);

      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
      expect(statuses, isEmpty,
          reason: 'it never got as far as saying that it was checking');
      expect(appLibHashLookups, 0);
      expect(deviceIdFile().existsSync(), isFalse);
    });

    testWidgets(
        'a patch is looked for once, when updates are found to be off — not '
        'again by every check that is not made', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(engine.rollbacks, 1);

      await resume(tester);
      await checkByHand(tester);
      await checkByHand(tester, channel: 'beta');
      expect(handResults, <bool>[false, false]);
      expect(engine.rollbacks, 1);
      expect(summary(), nothingSent);
    });

    testWidgets(
        'installPatch is not covered: it installs the patch it is given — '
        'which goes again the next time a session starts', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('first'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      expect(CodePush.status.value, off);

      await CodePush.installPatch(Uint8List.fromList(<int>[1, 2, 3]));
      await settle(tester);
      expect(patchFile().existsSync(), isTrue);
      expect(CodePush.status.value, off, reason: 'the option says nothing');

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('second'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);
    });

    testWidgets(
        'a patch installed before is removed, and a check that is not made '
        'leaves that in the status', (tester) async {
      onAndroid(installer: () => playStore);
      patchFile().writeAsStringSync('installed-on-an-earlier-launch');

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);

      await resume(tester);
      await checkByHand(tester);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, offPatchRemoved);
    });

    testWidgets(
        'a check by hand whose install was already under way when the '
        'session started: the patch is removed again, and the check returns '
        'false', (tester) async {
      onAndroid(installer: () => playStore);
      engine.holdInstall = Completer<void>();
      var ready = 0;

      // Made before the app started the SDK: nothing held it back.
      await checkByHand(tester, onUpdateReady: () => ready++);
      expect(engine.installsStarted, 1);

      initInMain(storeOnly: true);
      await settle(tester);
      engine.holdInstall!.complete();
      await settle(tester);

      expect(handResults, <bool>[false]);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.isRestartPending, isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      expect(ready, 0);
      CodePush.dispose();
    });

    testWidgets(
        'an install that lands while the session is still removing what was '
        'there: the patch goes, whichever of the two removals gets to it',
        (tester) async {
      onAndroid(installer: () => playStore);
      engine.holdInstall = Completer<void>();
      engine.holdRollback = Completer<void>();

      await checkByHand(tester);
      expect(engine.installsStarted, 1);

      // The session's removal reaches the engine first, and waits there.
      initInMain(storeOnly: true);
      await settle(tester);
      expect(engine.rollbacks, 1);

      // The install lands, and the check's own removal queues up behind.
      engine.holdInstall!.complete();
      await settle(tester);
      expect(patchFile().existsSync(), isTrue);
      expect(engine.rollbacks, 2);

      engine.holdRollback!.complete();
      await settle(tester);
      expect(handResults, <bool>[false]);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.isRestartPending, isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      CodePush.dispose();
    });

    testWidgets(
        'with no banner up, a change of status does not rebuild the overlay',
        (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(CodePush.status.value, off);
      expect(tester.binding.hasScheduledFrame, isFalse);

      CodePush.status.value = offPatchRemoved;
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  });

  group('the option changes nothing', () {
    for (final installer in <String?>[anotherStore, null]) {
      testWidgets(
          'on an install from '
          '${installer == null ? 'no store at all' : 'another store'}: the '
          'first check, the periodic check, the check on resume and a check '
          'by hand all go out', (tester) async {
        // Every check answered, nothing to install: this test counts checks.
        model.limitPerDevice = false;
        model.patch = null;
        onAndroid(installer: () => installer);

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        expect(model.updateRequests, hasLength(1), reason: 'the first check');

        await resume(tester);
        expect(model.updateRequests, hasLength(2), reason: 'on resume');

        await checkByHand(tester);
        expect(model.updateRequests, hasLength(3), reason: 'by hand');
        expect(handResults, <bool>[false], reason: 'nothing was published');

        await advance(tester, config.checkInterval);
        expect(model.updateRequests, hasLength(4), reason: 'periodic');

        expect(installerLookups, 1,
            reason: 'the device says where the app came from once; the '
                'answer is remembered for the rest of the app run');
      });
    }

    testWidgets(
        'on such an install the retry of a rate-limited check goes out too',
        (tester) async {
      onAndroid(installer: () => anotherStore);
      model.deviceCheckedEarlier(const Duration(minutes: 4));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      await advance(tester, const Duration(seconds: 360));
      expect(
        summary(),
        'updates=2 outcomes=[rate_limited, offer] downloads=1 installs=1',
      );
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'on a build that is not Android: it is never a Play Store install, '
        'and the device is not asked', (tester) async {
      model.limitPerDevice = false;
      model.patch = null;
      // The platform side would say "the Play Store" — if it were asked.
      answerPlatformSide(() => playStore);

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await resume(tester);
      await checkByHand(tester);

      expect(model.updateRequests, hasLength(3));
      expect(installerLookups, 0);
    });

    testWidgets(
        'on a Play Store install without the option: updates work as on any '
        'other install, and the device is not asked', (tester) async {
      onAndroid(installer: () => playStore);

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      await resume(tester);
      await checkByHand(tester);
      expect(model.updateRequests, hasLength(3));
      expect(installerLookups, 0);
    });

    testWidgets(
        'on a Play Store install without the option, also once the device '
        'has said where the app was installed from: a patch is installed '
        'and announced, and the banner stays up', (tester) async {
      onAndroid(installer: () => playStore);
      final answers = <bool>[];
      unawaited(CodePush.isPlayStoreInstall().then(answers.add));
      await settle(tester);
      expect(answers, <bool>[true]);

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      // Later checks change the status; the banner is not theirs to lower.
      await resume(tester);
      await checkByHand(tester);
      expect(model.updateRequests, hasLength(3));
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'for an app that has started no session: it has not set the option, '
        'and its check by hand goes out', (tester) async {
      onAndroid(installer: () => playStore);

      await checkByHand(tester);

      expect(summary(), oneInstall);
      expect(handResults, <bool>[true]);
      expect(installerLookups, 0);
    });
  });

  group('while the device is still being asked where the app came from', () {
    testWidgets(
        'a check by hand waits for the answer, and is not made when it is '
        'the Play Store', (tester) async {
      final answer = Completer<String?>();
      onAndroid(installer: () => answer.future);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      await checkByHand(tester);
      expect(handResults, isEmpty, reason: 'still waiting');
      expect(summary(), nothingSent);

      answer.complete(playStore);
      await settle(tester);
      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
      expect(deviceIdFile().existsSync(), isFalse);
    });

    testWidgets(
        'and goes out as soon as it is anything else — in place of the '
        'session\'s own first check, which finds it already asking',
        (tester) async {
      final answer = Completer<String?>();
      onAndroid(installer: () => answer.future);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      await checkByHand(tester);
      expect(summary(), nothingSent);

      answer.complete(anotherStore);
      await settle(tester);
      expect(handResults, <bool>[true]);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets('the overlay\'s check on resume waits in the same way',
        (tester) async {
      final answer = Completer<String?>();
      onAndroid(installer: () => answer.future);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      await resume(tester);
      expect(summary(), nothingSent);

      answer.complete(playStore);
      await settle(tester);
      await advance(tester, const Duration(minutes: 1));
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
    });

    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'an answer already on the wire for the session before is '
          '${store ? 'dropped' : 'used'} when the installer turns out to be '
          '${store ? 'the Play Store' : 'another store'}', (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        model.holdUpdates = Completer<void>();

        // main()'s check is on the wire, and has used this device's turn.
        initInMain();
        await settle(tester);
        expect(model.outcomes, <String>['offer']);

        // The overlay takes over with updates left to the store on store
        // installs. The server's answer arrives before the device's.
        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        model.holdUpdates!.complete();
        await settle(tester);
        expect(model.patchRequests, 0, reason: 'nothing is fetched yet');
        expect(CodePush.status.value, 'Checking server...');

        answer.complete(installer);
        await settle(tester);
        if (store) {
          expect(
              summary(), 'updates=1 outcomes=[offer] downloads=0 installs=0');
          expect(CodePush.status.value, off);
          expect(find.text(banner), findsNothing);
        } else {
          expect(summary(), oneInstall);
          expect(find.text(banner), findsOneWidget);
        }
      });

      testWidgets(
          'a patch being fetched for the session before is '
          '${store ? 'not installed' : 'installed'} when the installer turns '
          'out to be ${store ? 'the Play Store' : 'another store'}',
          (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        model.holdPatch = Completer<void>();

        initInMain();
        await settle(tester);
        expect(model.patchRequests, 1);

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        model.holdPatch!.complete();
        await settle(tester);
        expect(engine.installsStarted, 0, reason: 'not before the answer');

        answer.complete(installer);
        await settle(tester);
        if (store) {
          expect(engine.installsStarted, 0);
          expect(CodePush.status.value, off);
          expect(find.text(banner), findsNothing);
        } else {
          expect(summary(), oneInstall);
          expect(find.text(banner), findsOneWidget);
        }
      });

      testWidgets(
          'a patch whose install was under way for the session before is '
          '${store ? 'removed again' : 'kept and announced'} when the '
          'installer turns out to be '
          '${store ? 'the Play Store' : 'another store'}', (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        engine.holdInstall = Completer<void>();

        // Past its last network step: the install is inside the engine and
        // completes whatever happens next.
        initInMain();
        await settle(tester);
        expect(engine.installsStarted, 1);

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        engine.holdInstall!.complete();
        await settle(tester);
        expect(engine.installs, 1);
        expect(CodePush.isRestartPending, isFalse,
            reason: 'no restart is asked for before the answer');
        expect(find.text(banner), findsNothing);

        answer.complete(installer);
        await settle(tester);
        if (store) {
          expect(patchFile().existsSync(), isFalse);
          expect(CodePush.isRestartPending, isFalse);
          expect(CodePush.status.value, offPatchRemoved);
          expect(find.text(banner), findsNothing);
        } else {
          expect(patchFile().existsSync(), isTrue);
          expect(CodePush.isRestartPending, isTrue);
          expect(find.text(banner), findsOneWidget);
        }
      });

      testWidgets(
          'a check by hand made after the session ended still waits, and is '
          '${store ? 'not made' : 'made'} when the installer turns out to be '
          '${store ? 'the Play Store' : 'another store'}', (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        await tester.pumpWidget(host(const SizedBox()));
        await settle(tester);

        await checkByHand(tester);
        expect(handResults, isEmpty);
        expect(summary(), nothingSent);

        answer.complete(installer);
        await settle(tester);
        if (store) {
          expect(handResults, <bool>[false]);
          expect(summary(), nothingSent);
          expect(CodePush.status.value, off);
        } else {
          expect(handResults, <bool>[true]);
          expect(summary(), oneInstall);
        }
      });
    }

    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'the session that asked has ended by the time the device answers: '
          'an answer on the wire from before it is still '
          '${store ? 'dropped on a Play Store install' : 'used on any other'}',
          (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        model.holdUpdates = Completer<void>();

        initInMain();
        await settle(tester);
        expect(model.outcomes, <String>['offer']);

        // The overlay mounts with the option, and unmounts again before
        // the device has said where the app was installed from.
        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        await tester.pumpWidget(host(const SizedBox()));
        await settle(tester);

        model.holdUpdates!.complete();
        await settle(tester);
        expect(model.patchRequests, 0);

        answer.complete(installer);
        await settle(tester);
        if (store) {
          expect(
              summary(), 'updates=1 outcomes=[offer] downloads=0 installs=0');
          expect(CodePush.status.value, off);
        } else {
          // The work was still wanted; there is just no one to tell.
          expect(summary(), oneInstall);
          expect(CodePush.isRestartPending, isTrue);
        }
      });
    }

    testWidgets(
        'a device that does not answer is given two seconds each time it is '
        'asked — no less and no more; then updates stay on', (tester) async {
      onAndroid(installer: () => Completer<String?>().future);

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      // Asked when the session starts, when its first check starts, and
      // once more before that check's request goes out.
      await advance(tester, const Duration(milliseconds: 5900));
      expect(installerLookups, 3);
      expect(summary(), nothingSent, reason: 'the device may still answer');

      await advance(tester, const Duration(milliseconds: 200));
      expect(model.updateRequests, hasLength(1));

      await advance(tester, const Duration(seconds: 30));
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);
    });

    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'an answer that takes almost two seconds is still in time: the '
          'device is asked once, and the first check is '
          '${store ? 'never made' : 'made as soon as it is in'}',
          (tester) async {
        onAndroid(
          installer: () => Future<String?>.delayed(
            const Duration(milliseconds: 1900),
            () => installer,
          ),
        );

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        await advance(tester, const Duration(milliseconds: 1900));
        expect(installerLookups, 1);
        if (store) {
          expect(summary(), nothingSent);
          expect(CodePush.status.value, off);
        } else {
          expect(summary(), oneInstall);
        }

        await advance(tester, const Duration(seconds: 10));
        expect(installerLookups, 1);
        expect(summary(), store ? nothingSent : oneInstall);
      });
    }
  });

  group('when the device cannot say where the app came from', () {
    testWidgets(
        'updates stay on: a patch is installed and announced, as on any '
        'other install', (tester) async {
      onAndroid(
        installer: () => throw PlatformException(code: 'unavailable'),
      );

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      await resume(tester);
      expect(model.updateRequests, hasLength(2));
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'updates stay on — and the next check asks again, so an answer that '
        'comes later still counts', (tester) async {
      // Nothing to install: this test counts checks.
      model.patch = null;
      var lookupFails = true;
      onAndroid(
        installer: () => lookupFails
            ? throw PlatformException(code: 'unavailable')
            : playStore,
      );

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(model.outcomes, <String>['no_patch'],
          reason: 'not known to be a Play Store install: the check goes out');
      expect(installerLookups, greaterThan(1),
          reason: 'a lookup that failed is not remembered');

      // The device answers from here on: the Play Store.
      lookupFails = false;
      await resume(tester);
      expect(model.updateRequests, hasLength(1), reason: 'on resume');
      expect(CodePush.status.value, off);

      await checkByHand(tester);
      expect(model.updateRequests, hasLength(1), reason: 'by hand');
      expect(handResults, <bool>[false]);

      await advance(tester, config.checkInterval);
      expect(model.updateRequests, hasLength(1), reason: 'periodic');
      expect(CodePush.status.value, off);
    });

    testWidgets(
        'the retry of a rate-limited check is not made once the device has '
        'answered "the Play Store"', (tester) async {
      var lookupFails = true;
      onAndroid(
        installer: () => lookupFails
            ? throw PlatformException(code: 'unavailable')
            : playStore,
      );
      model.deviceCheckedEarlier(const Duration(minutes: 4));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 360s');

      lookupFails = false;
      await advance(tester, const Duration(seconds: 360));
      expect(summary(),
          'updates=1 outcomes=[rate_limited] downloads=0 installs=0');
      expect(CodePush.status.value, off);

      await advance(tester, const Duration(hours: 2));
      expect(model.updateRequests, hasLength(1));
    });

    // Every lookup of this run failed, so a patch went in. The device then
    // answers the next check, whichever that is.
    for (final learner in <String>['on resume', 'by hand', 'periodic']) {
      testWidgets(
          'a patch installed while the device could not say is removed '
          'again by the first check to learn that this is a Play Store '
          'install — here the one $learner — and no restart is asked for '
          'any more', (tester) async {
        var lookupFails = true;
        onAndroid(
          installer: () => lookupFails
              ? throw PlatformException(code: 'unavailable')
              : playStore,
        );

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        expect(summary(), oneInstall);
        expect(CodePush.isRestartPending, isTrue);
        expect(find.text(banner), findsOneWidget);
        expect(engine.rollbacks, 0);

        lookupFails = false;
        switch (learner) {
          case 'on resume':
            await resume(tester);
          case 'by hand':
            await checkByHand(tester);
            expect(handResults, <bool>[false]);
          default:
            await advance(tester, config.checkInterval);
        }
        expect(summary(), oneInstall, reason: 'that check was not made');
        expect(patchFile().existsSync(), isFalse);
        expect(CodePush.isRestartPending, isFalse);
        expect(CodePush.status.value, offPatchRemoved);
        expect(find.text(banner), findsNothing);
        expect(engine.rollbacks, 1);

        // From here on nothing is asked, and nothing is looked for.
        await resume(tester);
        await checkByHand(tester);
        await advance(tester, config.checkInterval * 2);
        expect(summary(), oneInstall);
        expect(engine.rollbacks, 1);
        expect(CodePush.status.value, offPatchRemoved);
        expect(find.text(banner), findsNothing);
      });
    }
  });

  group('when the device answers late', () {
    /// The device takes [time] over every answer.
    FutureOr<String?> Function() after(Duration time, String? installer) =>
        () => Future<String?>.delayed(time, () => installer);

    testWidgets(
        'three seconds for "the Play Store", every time it is asked: too '
        'late for the caller that asked, in time for the next — nothing is '
        'sent, and the device is not asked a third time', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 3), playStore));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      for (var half = 0; half < 40; half++) {
        await advance(tester, const Duration(milliseconds: 500));
        expect(summary(), nothingSent);
        expect(find.text(banner), findsNothing);
      }
      expect(CodePush.status.value, off);
      expect(statuses, isNot(contains('Checking server...')),
          reason: 'the session\'s first check must not have been started');
      expect(appLibHashLookups, 0);
      expect(CodePush.isRestartPending, isFalse);
      expect(patchFile().existsSync(), isFalse);
      expect(installerLookups, 2);

      await resume(tester);
      await checkByHand(tester);
      await advance(tester, config.checkInterval * 2);
      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(installerLookups, 2);
    });

    testWidgets(
        'a patch from an earlier launch is removed when that answer comes '
        'in, though the session that would have removed it has stopped '
        'waiting', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 3), playStore));
      patchFile().writeAsStringSync('installed-on-an-earlier-launch');

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 20));

      expect(summary(), nothingSent);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      expect(engine.rollbacks, 1);
    });

    testWidgets(
        'three seconds for "another store": updates stay on, and the first '
        'check goes out once the answer is in', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 3), anotherStore));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 20));

      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);
      expect(installerLookups, 2);
    });

    testWidgets(
        'an answer that arrives when nobody is waiting for it is remembered: '
        'the next check is not made, the device is not asked again, and the '
        'patch installed in the meantime is removed', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 30), playStore));

      // No answer in time for the session or for any step of its first
      // check: the patch goes in.
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 20));
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);
      final asked = installerLookups;

      // The answers come in, one after the other.
      await advance(tester, const Duration(seconds: 40));

      await resume(tester);
      expect(installerLookups, asked);
      expect(summary(), oneInstall);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.isRestartPending, isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      expect(find.text(banner), findsNothing);
    });

    testWidgets(
        'a lookup that fails after its caller has stopped waiting changes '
        'nothing: updates stay on', (tester) async {
      onAndroid(
        installer: () => Future<String?>.delayed(
          const Duration(seconds: 3),
          () => throw PlatformException(code: 'unavailable'),
        ),
      );

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 20));

      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'a caller that has waited its two seconds takes the answer that '
        'came in meanwhile for the caller before it', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 3), playStore));
      final answers = <bool>[];

      // Asked at 0 s: no answer by 2 s.
      unawaited(CodePush.isPlayStoreInstall().then(answers.add));
      await advance(tester, const Duration(seconds: 2));
      expect(answers, <bool>[false]);

      // Asked again at 2 s. The first answer comes in at 3 s; the answer
      // to this question would come in at 5 s, and its caller stops
      // waiting at 4 s.
      unawaited(CodePush.isPlayStoreInstall().then(answers.add));
      await advance(tester, const Duration(milliseconds: 1900));
      expect(answers, <bool>[false]);
      await advance(tester, const Duration(milliseconds: 200));
      expect(answers, <bool>[false, true]);
      expect(installerLookups, 2);

      // Known from here on: nobody is asked.
      expect(await CodePush.isPlayStoreInstall(), isTrue);
      expect(installerLookups, 2);
      await advance(tester, const Duration(seconds: 2));
    });

    testWidgets(
        'callers that overlap share one question, and each waits its own '
        'two seconds; the first to give up lets the next one ask afresh',
        (tester) async {
      onAndroid(installer: () => Completer<String?>().future);
      final answers = <bool>[];
      void ask() => unawaited(CodePush.isPlayStoreInstall().then(answers.add));

      ask(); // at 0 s
      await advance(tester, const Duration(seconds: 1));
      ask(); // at 1 s: the question is out already
      await settle(tester);
      expect(installerLookups, 1);

      await advance(tester, const Duration(seconds: 1));
      expect(answers, <bool>[false], reason: 'the first gives up at 2 s');

      await advance(tester, const Duration(milliseconds: 500));
      ask(); // at 2.5 s: asks afresh
      await settle(tester);
      expect(installerLookups, 2);

      await advance(tester, const Duration(milliseconds: 500));
      expect(answers, <bool>[false, false],
          reason: 'the second gives up at 3 s');
      ask(); // at 3 s: the question of 2.5 s is still out
      await settle(tester);
      expect(installerLookups, 2,
          reason: 'giving up on the first question must not make the next '
              'caller ask a third time while the second is still out');

      await advance(tester, const Duration(seconds: 2));
      expect(answers, <bool>[false, false, false, false]);
      expect(installerLookups, 2);
    });
  });

  group('once set, the option holds until the app is restarted', () {
    for (final answered in <bool>[true, false]) {
      testWidgets(
          'init with the option, then an overlay whose config leaves it '
          'out, mounted '
          '${answered ? 'once the device has answered' : 'while the device is still being asked'}'
          ': nothing is sent, nothing is installed, and a patch from before '
          'is removed', (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        patchFile().writeAsStringSync('installed-on-an-earlier-launch');

        initInMain(storeOnly: true);
        if (answered) {
          answer.complete(playStore);
          await settle(tester);
        }
        await tester.pumpWidget(host(overlay(config: config)));
        await settle(tester);
        if (!answered) {
          expect(summary(), nothingSent, reason: 'not before the answer');
          expect(patchFile().existsSync(), isTrue);
          answer.complete(playStore);
          await settle(tester);
        }
        expect(patchFile().existsSync(), isFalse);
        expect(CodePush.status.value, startsWith(off));

        await resume(tester);
        await checkByHand(tester);
        await advance(tester, config.checkInterval * 2);
        expect(handResults, <bool>[false]);
        expect(summary(), nothingSent);
        expect(engine.installs, 0);
        expect(find.text(banner), findsNothing);
        expect(installerLookups, 1);
      });
    }

    testWidgets(
        'an overlay with the option, then init without it: the overlay\'s '
        'check on resume is still not made, nor is one by hand',
        (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(CodePush.status.value, off);

      initInMain();
      await settle(tester);
      await resume(tester);
      await checkByHand(tester);
      await advance(tester, config.checkInterval * 2);

      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(engine.installs, 0);
      expect(CodePush.status.value, off);
      expect(find.text(banner), findsNothing);
      CodePush.dispose();
    });

    testWidgets(
        'an overlay with the option, replaced by one without it: updates '
        'stay off', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('store-only'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      expect(CodePush.status.value, off);

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('all-installs'),
        config: config,
      )));
      await settle(tester);
      await resume(tester);
      await checkByHand(tester);
      await advance(tester, config.checkInterval * 2);

      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
      expect(find.text(banner), findsNothing);
    });

    testWidgets(
        'the other way round — an overlay without the option, then one with '
        'it: what was installed is removed, the banner comes down, and '
        'nothing more is asked, also by an overlay without it afterwards',
        (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('all-installs'),
        config: config,
      )));
      await settle(tester);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('store-only'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.isRestartPending, isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      expect(find.text(banner), findsNothing);

      await resume(tester);
      await checkByHand(tester);
      await advance(tester, config.checkInterval * 2);
      expect(summary(), oneInstall, reason: 'nothing since the takeover');
      expect(find.text(banner), findsNothing);

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('all-installs-again'),
        config: config,
      )));
      await settle(tester);
      await resume(tester);
      await advance(tester, config.checkInterval * 2);
      expect(handResults, <bool>[false]);
      expect(summary(), oneInstall, reason: 'and nothing after it either');
      expect(find.text(banner), findsNothing);
    });

    testWidgets(
        'an overlay without the option, then init with it: the overlay\'s '
        'check on resume is not made, nor is one by hand, and the banner '
        'comes down with the patch', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      initInMain(storeOnly: true);
      await settle(tester);
      expect(CodePush.status.value, offPatchRemoved);
      expect(find.text(banner), findsNothing);

      await resume(tester);
      await checkByHand(tester);
      expect(handResults, <bool>[false]);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsNothing);
      CodePush.dispose();
    });

    testWidgets(
        'a session that leaves the option out, started after one that set '
        'it, starts as a session with the option does: a patch that is on '
        'the device by then is removed', (tester) async {
      onAndroid(installer: () => playStore);
      initInMain(storeOnly: true);
      await settle(tester);
      expect(CodePush.status.value, off);

      // The app installs a patch of its own in the meantime.
      await CodePush.installPatch(Uint8List.fromList(<int>[1, 2, 3]));
      await settle(tester);
      expect(patchFile().existsSync(), isTrue);

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);

      await resume(tester);
      await advance(tester, config.checkInterval * 2);
      expect(model.updateRequests, isEmpty);
      expect(CodePush.status.value, offPatchRemoved);
    });

    testWidgets(
        'it holds after dispose: a check by hand is not made, and a session '
        'that starts afterwards without the option checks nothing',
        (tester) async {
      onAndroid(installer: () => playStore);
      initInMain(storeOnly: true);
      await settle(tester);
      CodePush.dispose();

      await checkByHand(tester);
      expect(handResults, <bool>[false]);

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      await resume(tester);
      await advance(tester, config.checkInterval * 2);
      expect(summary(), nothingSent);
      expect(engine.installs, 0);
      expect(CodePush.status.value, off);
      expect(find.text(banner), findsNothing);
    });

    testWidgets(
        'and when the session ended before the device had answered: the '
        'next check asks, is not made, and removes the patch nobody has '
        'removed yet', (tester) async {
      final answer = Completer<String?>();
      onAndroid(installer: () => answer.future);
      patchFile().writeAsStringSync('installed-on-an-earlier-launch');

      initInMain(storeOnly: true);
      await settle(tester);
      CodePush.dispose();
      answer.complete(playStore);
      await settle(tester);
      expect(patchFile().existsSync(), isTrue,
          reason: 'a session that has ended removes nothing');

      await checkByHand(tester);
      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);
    });

    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'a session without the option that starts while the device is '
          'still being asked does not take the option back: the check that '
          'was waiting keeps waiting, and is '
          '${store ? 'not made on a Play Store install' : 'made on any other'}',
          (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        var ready = 0;

        initInMain(storeOnly: true);
        await settle(tester);
        await checkByHand(tester);
        expect(handResults, isEmpty, reason: 'waiting for the device');

        // The app starts over without the option.
        initInMain(onUpdateReady: () => ready++);
        await settle(tester);
        expect(handResults, isEmpty, reason: 'still waiting');
        expect(summary(), nothingSent);

        answer.complete(installer);
        await settle(tester);
        if (store) {
          expect(handResults, <bool>[false]);
          expect(summary(), nothingSent);
          expect(CodePush.status.value, off);
          expect(ready, 0);
        } else {
          expect(handResults, <bool>[true]);
          expect(summary(), oneInstall);
          expect(ready, 1);
        }
        CodePush.dispose();
      });
    }

    testWidgets(
        'a session with the option that starts while the device is still '
        'being asked for the one before: the check keeps waiting, and is '
        'not made on a Play Store install', (tester) async {
      final answer = Completer<String?>();
      onAndroid(installer: () => answer.future);

      initInMain(storeOnly: true);
      await settle(tester);
      await checkByHand(tester);
      initInMain(storeOnly: true);
      await settle(tester);
      expect(handResults, isEmpty);

      answer.complete(playStore);
      await settle(tester);
      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
      CodePush.dispose();
    });

    testWidgets(
        'the banner comes down as soon as updates are known to be off — it '
        'does not wait for the patch to be gone', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(find.text(banner), findsOneWidget);

      engine.holdRollback = Completer<void>();
      initInMain(storeOnly: true);
      await settle(tester);
      expect(patchFile().existsSync(), isTrue,
          reason: 'the removal is still under way');
      expect(find.text(banner), findsNothing);

      engine.holdRollback!.complete();
      await settle(tester);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      expect(find.text(banner), findsNothing);
      CodePush.dispose();
    });

    testWidgets(
        'on an install that is not from the Play Store it changes nothing, '
        'set once or not: a session that starts later without it updates as '
        'usual', (tester) async {
      // Nothing to install: this test counts checks.
      model.limitPerDevice = false;
      model.patch = null;
      onAndroid(installer: () => anotherStore);

      initInMain(storeOnly: true);
      await settle(tester);
      expect(model.updateRequests, hasLength(1));

      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      expect(model.updateRequests, hasLength(2), reason: 'its first check');

      await resume(tester);
      expect(model.updateRequests, hasLength(3), reason: 'on resume');

      await advance(tester, config.checkInterval);
      expect(model.updateRequests, hasLength(4), reason: 'periodic');
      expect(installerLookups, 1);
    });

    testWidgets(
        'an overlay hands the option over when it is mounted: a config '
        'with the option given to an overlay that is already mounted sets '
        'nothing, until the overlay is mounted again', (tester) async {
      // Nothing to install: this test counts checks.
      model.limitPerDevice = false;
      model.patch = null;
      onAndroid(installer: () => playStore);
      const mounted = ValueKey<String>('mounted');

      await tester.pumpWidget(host(overlay(key: mounted, config: config)));
      await settle(tester);
      expect(model.updateRequests, hasLength(1));

      // Same overlay, new config.
      await tester.pumpWidget(
        host(overlay(key: mounted, config: storeOnlyConfig)),
      );
      await settle(tester);
      await resume(tester);
      expect(model.updateRequests, hasLength(2), reason: 'still checking');
      expect(installerLookups, 0);

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('mounted-again'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      await resume(tester);
      expect(model.updateRequests, hasLength(2));
      expect(CodePush.status.value, off);
    });
  });
}
