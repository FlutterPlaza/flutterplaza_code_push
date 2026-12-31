import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// `disableOnPlayStoreInstalls`: on a build installed from the Play Store,
/// with the option on, no update check goes out — whoever asks for one.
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
        'nor one made after the session has ended: the app has not said '
        'otherwise since', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      // The overlay unmounts, which ends the session it started.
      await tester.pumpWidget(host(const SizedBox()));
      await settle(tester);
      await checkByHand(tester);

      expect(handResults, <bool>[false]);
      expect(summary(), nothingSent);
      expect(CodePush.status.value, off);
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
        'a device that does not answer is given two seconds; then updates '
        'stay on', (tester) async {
      onAndroid(installer: () => Completer<String?>().future);

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 1));
      expect(summary(), nothingSent, reason: 'the device may still answer');

      await advance(tester, const Duration(seconds: 30));
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);
    });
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
  });

  group('the most recent session decides', () {
    testWidgets(
        'a session with the option, replaced by one without it: updates are '
        'on again', (tester) async {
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
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      await resume(tester);
      expect(model.updateRequests, hasLength(2));
    });

    testWidgets(
        'a session without the option, replaced by one with it: what was '
        'installed is removed, the banner comes down, and nothing more is '
        'asked', (tester) async {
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
    });

    testWidgets(
        'a session without the option that starts while the device is still '
        'being asked: the check that was waiting goes out for it, whatever '
        'the device then answers', (tester) async {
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
      expect(summary(), nothingSent,
          reason: 'the new session\'s first check finds one running');

      answer.complete(playStore);
      await settle(tester);
      expect(handResults, <bool>[true]);
      expect(summary(), oneInstall);
      expect(ready, 1);
      CodePush.dispose();
    });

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
        'the overlay\'s check on resume follows a session the app started '
        'since without the option: it goes out', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(CodePush.status.value, off);

      initInMain();
      await settle(tester);
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      await resume(tester);
      expect(model.updateRequests, hasLength(2));
      CodePush.dispose();
    });

    testWidgets(
        'a patch installed and removed again leaves the question open: a '
        'session without the option that is then told to wait asks again '
        'when the wait is over', (tester) async {
      onAndroid(installer: () => playStore);
      engine.holdInstall = Completer<void>();

      await checkByHand(tester);
      expect(engine.installsStarted, 1);
      initInMain(storeOnly: true);
      await settle(tester);
      engine.holdInstall!.complete();
      await settle(tester);
      expect(CodePush.status.value, offPatchRemoved);

      // The app starts over without the option, inside the server's wait.
      initInMain();
      await settle(tester);
      expect(CodePush.status.value, 'Rate limited — retrying in 600s');

      await advance(tester, const Duration(minutes: 10));
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=2 installs=2',
      );
      expect(patchFile().existsSync(), isTrue);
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
        'and one the app started since with the option: it is not made, and '
        'the overlay\'s banner comes down with the patch', (tester) async {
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
      expect(summary(), oneInstall);
      expect(find.text(banner), findsNothing);
      CodePush.dispose();
    });
  });
}
