import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// `disableOnPlayStoreInstalls`: on a build installed from the Play Store,
/// with the option on, no update check goes out — whoever asks for one, and
/// for the rest of the app run once the option has been set — nothing is
/// installed, also not by `CodePush.installPatch`, and nothing is sent to the
/// update server at all. The same holds for as long as the device has not
/// said where the app was installed from.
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

  // …and while the device has not said where the app was installed from.
  const unknown = 'OTA off (install source unknown)';
  const unknownPatchRemoved =
      'OTA off (install source unknown) — patch removed';

  // What `CodePush.installPatch` throws in the two cases.
  const refusedOnPlayStore =
      'CodePushException: Patch not installed: disableOnPlayStoreInstalls '
      'leaves this Play Store install to the store.';
  const refusedWhileUnknown =
      'CodePushException: Patch not installed: disableOnPlayStoreInstalls is '
      'set, and the device has not said where the app was installed from.';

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

  /// What each `CodePush.installPatch` made by hand came to, in the order
  /// they ended: `installed`, or what it threw.
  late List<String> installResults;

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
    installResults = <String>[];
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

  /// A device that takes [time] over every answer.
  FutureOr<String?> Function() after(Duration time, String? installer) =>
      () => Future<String?>.delayed(time, () => installer);

  /// A patch the app hands over itself. What became of it lands in
  /// [installResults] once the call has ended.
  Future<void> installByHand(WidgetTester tester) async {
    unawaited(CodePush.installPatch(Uint8List.fromList(<int>[1, 2, 3])).then(
      (_) => installResults.add('installed'),
      onError: (Object error) => installResults.add('$error'),
    ));
    await settle(tester);
  }

  /// The record the engine leaves when it takes a patch off the device,
  /// which the client reports to the server the next time it starts.
  File rollbackRecord() => File('${patchDir.path}/rollback_info.json');

  /// A patch was taken off on an earlier launch, and nobody has reported
  /// it yet.
  void leaveRollbackRecord() => rollbackRecord().writeAsStringSync(
        '{"reason":"boot_loop","patch_version":"1.0.0+1","boot_count":3,'
        '"rolled_back_at":1767139200}',
      );

  /// The reports of such a removal the server has received.
  List<ModelPost> rollbackReports() => model.posts
      .where((post) =>
          post.path.endsWith('/api/v1/telemetry/client-error') &&
          post.body['kind'] == 'auto_rollback')
      .toList();

  /// The patch the client has marked as rolled back, which it does not take
  /// again for as long as the server offers it.
  File rolledBackMark() => File('${patchDir.path}/rolled_back_patch');

  /// The patch the client has on record as the one it installed.
  File installedRecord() =>
      File('${patchDir.path}/installed_patch_identity.json');

  /// A patch from an earlier launch is on record as installed.
  void leaveInstalledRecord() => installedRecord()
      .writeAsStringSync('{"patch_id":"patch-0","patch_hash":"h0"}');

  /// An engine that leaves its record whenever it takes a patch off, also
  /// when it was the client that asked. What it writes there is its own
  /// business: the client passes a record on as it finds it.
  void engineRecordsEveryRemoval() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(engineChannel,
        (MethodCall call) async {
      if (call.method != 'CodePush.rollback') return engine.handle(call);
      final installed = patchFile().existsSync();
      final answer = await engine.handle(call);
      if (installed) {
        rollbackRecord().writeAsStringSync(
          '{"reason":"removed","patch_version":"1.0.0+2",'
          '"rolled_back_at":1767139999}',
        );
      }
      return answer;
    });
  }

  /// The app is closed and started again: what a run of the app remembers
  /// is gone, and what is on the device stays.
  Future<void> startAgain(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    CodePush.dispose();
    await settle(tester);
    CodePush.debugResetBaselineHashCache();
    CodePush.debugResetCrashProtectionLatch();
    CodePush.debugSetInstallPendingRestart(false);
    CodePush.lastConfig = null;
    CodePush.status.value = 'init';
  }

  /// Parks the engine's answer to [method] until the returned completer
  /// completes. With [thenFails] the engine then fails that call, and the
  /// calls named in [alsoFailing] fail at once; every other call is
  /// answered as before.
  Completer<void> holdEngineCall(
    String method, {
    bool thenFails = false,
    Set<String> alsoFailing = const <String>{},
  }) {
    final hold = Completer<void>();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(engineChannel,
        (MethodCall call) async {
      if (call.method == method) {
        await hold.future;
        if (thenFails) throw PlatformException(code: 'unavailable');
      }
      if (alsoFailing.contains(call.method)) {
        throw PlatformException(code: 'unavailable');
      }
      return engine.handle(call);
    });
    return hold;
  }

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
        'installPatch installs nothing: it throws, and the engine is never '
        'handed the patch', (tester) async {
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(CodePush.status.value, off);

      await installByHand(tester);

      expect(installResults, <String>[refusedOnPlayStore]);
      expect(engine.installsStarted, 0);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.isRestartPending, isFalse);
      expect(CodePush.status.value, off);
    });

    testWidgets(
        'nothing is sent about a patch that was taken off the device '
        'either: not when a session starts, not when the next one does, '
        'and not by a check that is not made. The record of it does not '
        'stay on the device', (tester) async {
      onAndroid(installer: () => playStore);
      leaveRollbackRecord();

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('first'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      await advance(tester, const Duration(minutes: 1));
      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('second'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      await resume(tester);
      await checkByHand(tester);
      await advance(tester, config.checkInterval);

      expect(model.posts, isEmpty);
      expect(summary(), nothingSent);
      expect(rollbackRecord().existsSync(), isFalse,
          reason: 'nothing is left for a later run of the app to report');
    });

    testWidgets(
        'a later version of the app that has dropped the option does not '
        'report it either, and a patch that version installs — here by a '
        'check made before the session starts — is not marked as the one '
        'that was taken off', (tester) async {
      model.limitPerDevice = false;
      onAndroid(installer: () => playStore);
      leaveRollbackRecord();

      // This version of the app sets the option. Two launches.
      for (var launch = 0; launch < 2; launch++) {
        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        await advance(tester, config.checkInterval);
        await startAgain(tester);
      }
      expect(summary(), nothingSent);
      expect(model.posts, isEmpty);

      // The next version has dropped it. The app checks by hand, and
      // then starts the SDK.
      await checkByHand(tester);
      expect(handResults, <bool>[true]);
      initInMain();
      await settle(tester);
      await advance(tester, config.checkInterval);

      expect(model.posts, isEmpty);
      expect(rolledBackMark().existsSync(), isFalse);
      expect(installedRecord().readAsStringSync(), contains('"patch-1"'));
      expect(patchFile().existsSync(), isTrue);
      expect(CodePush.status.value, 'Patch already installed');
      CodePush.dispose();
    });

    testWidgets(
        'a patch the option takes off is not reported either: not by this '
        'version of the app, and not by a later one that has dropped the '
        'option', (tester) async {
      engineRecordsEveryRemoval();
      onAndroid(installer: () => playStore);
      patchFile().writeAsStringSync('installed-on-an-earlier-launch');
      leaveInstalledRecord();

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      expect(rollbackRecord().existsSync(), isFalse);
      await advance(tester, config.checkInterval);
      await startAgain(tester);

      model.patch = null;
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);
      await advance(tester, const Duration(minutes: 1));

      expect(model.updateRequests, hasLength(1));
      expect(model.posts, isEmpty);
      expect(rolledBackMark().existsSync(), isFalse);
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

    testWidgets(
        'on an install from another store, a patch that was taken off on '
        'an earlier launch is reported as it is without the option',
        (tester) async {
      model.patch = null;
      onAndroid(installer: () => anotherStore);
      leaveRollbackRecord();

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      expect(rollbackReports(), hasLength(1));
      expect(rollbackRecord().existsSync(), isFalse,
          reason: 'reported, so not reported again');
    });

    testWidgets(
        'without the option: the report of a patch that was taken off on an '
        'earlier launch marks that patch, and not one that a check made '
        'before the session started has installed since', (tester) async {
      model.limitPerDevice = false;
      leaveRollbackRecord();
      leaveInstalledRecord();

      await checkByHand(tester);
      expect(handResults, <bool>[true]);
      expect(rolledBackMark().readAsStringSync(), contains('"patch-0"'));
      expect(installedRecord().readAsStringSync(), contains('"patch-1"'));

      initInMain();
      await settle(tester);
      expect(
        rollbackReports().map((post) => post.body['patch_version']),
        <String>['1.0.0+1'],
      );
      expect(rollbackRecord().existsSync(), isFalse);
      expect(installedRecord().readAsStringSync(), contains('"patch-1"'));

      await advance(tester, config.checkInterval);
      expect(rollbackReports(), hasLength(1));
      expect(CodePush.status.value, 'Patch already installed');
      expect(patchFile().existsSync(), isTrue);
      CodePush.dispose();
    });

    testWidgets(
        'installPatch installs the patch it is given on an install from '
        'another store', (tester) async {
      model.patch = null;
      onAndroid(installer: () => anotherStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      await installByHand(tester);

      expect(installResults, <String>['installed']);
      expect(patchFile().existsSync(), isTrue);
      expect(installerLookups, 1);
    });

    testWidgets(
        'and on a Play Store install without the option, where the device '
        'is not asked', (tester) async {
      model.patch = null;
      onAndroid(installer: () => playStore);
      await tester.pumpWidget(host(overlay(config: config)));
      await settle(tester);

      await installByHand(tester);

      expect(installResults, <String>['installed']);
      expect(patchFile().existsSync(), isTrue);
      expect(installerLookups, 0);
    });

    testWidgets(
        'and on a build that is not Android, with the option: the device '
        'is not asked there either', (tester) async {
      model.patch = null;
      // The platform side would say "the Play Store" — if it were asked.
      answerPlatformSide(() => playStore);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);

      await installByHand(tester);

      expect(installResults, <String>['installed']);
      expect(patchFile().existsSync(), isTrue);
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
        'asked — no less and no more; then the check is not made, and '
        'nothing is put together for one', (tester) async {
      onAndroid(installer: () => Completer<String?>().future);

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      // Asked when the session starts…
      await advance(tester, const Duration(milliseconds: 1900));
      expect(installerLookups, 1);
      expect(statuses, isEmpty, reason: 'the device may still answer');

      // …and again when its first check starts.
      await advance(tester, const Duration(milliseconds: 200));
      expect(statuses, <String>[unknown]);
      expect(installerLookups, 2);

      await advance(tester, const Duration(milliseconds: 1800));
      expect(installerLookups, 2);
      await advance(tester, const Duration(seconds: 30));
      expect(installerLookups, 2, reason: 'the check stopped where it was');
      expect(summary(), nothingSent);
      expect(model.posts, isEmpty);
      expect(statuses, <String>[unknown]);
      expect(appLibHashLookups, 0);
      expect(deviceIdFile().existsSync(), isFalse,
          reason: 'a check that is not made creates no device id');
      expect(find.text(banner), findsNothing);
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
    // Two ways of not saying: the question fails, or there is nobody on the
    // platform side to put it to.
    for (final nobodyToAsk in <bool>[false, true]) {
      testWidgets(
          'updates stay off — here because '
          '${nobodyToAsk ? 'there is nobody to ask' : 'the question fails'}'
          ': no check goes out, whoever asks for one, nothing is installed, '
          'and the status says why', (tester) async {
        onAndroid(
          installer: () => throw (nobodyToAsk
              ? MissingPluginException()
              : PlatformException(code: 'unavailable')),
        );

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        expect(CodePush.status.value, unknown);

        await resume(tester);
        await checkByHand(tester);
        await checkByHand(tester, channel: 'beta');
        await advance(tester, config.checkInterval * 2);

        expect(handResults, <bool>[false, false]);
        expect(summary(), nothingSent);
        expect(model.posts, isEmpty);
        expect(CodePush.status.value, unknown);
        expect(find.text(banner), findsNothing);
        expect(appLibHashLookups, 0);
        expect(deviceIdFile().existsSync(), isFalse,
            reason: 'a check that is not made creates no device id');
        expect(installerLookups, greaterThan(4),
            reason: 'a lookup that failed is not remembered: every check '
                'asks again');
      });
    }

    testWidgets(
        'a patch from an earlier launch is left where it is, and the launch '
        'still counts as a good one', (tester) async {
      onAndroid(
        installer: () => throw PlatformException(code: 'unavailable'),
      );
      patchFile().writeAsStringSync('installed-on-an-earlier-launch');

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 11));

      expect(summary(), nothingSent);
      expect(patchFile().existsSync(), isTrue,
          reason: 'on a build from anywhere else this patch is its update');
      expect(engine.rollbacks, 0);
      expect(engine.launchSuccessReports, 1);
      expect(CodePush.status.value, unknown);
    });

    testWidgets(
        'a patch that was taken off on an earlier launch is not reported '
        'while the device cannot say', (tester) async {
      onAndroid(
        installer: () => throw PlatformException(code: 'unavailable'),
      );
      leaveRollbackRecord();

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await resume(tester);
      await advance(tester, config.checkInterval);

      expect(model.posts, isEmpty);
      expect(summary(), nothingSent);
      expect(rollbackRecord().existsSync(), isTrue);
    });

    // Every lookup of this run has failed so far. The device then answers
    // the next check, whichever that is.
    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      for (final learner in <String>['on resume', 'by hand', 'periodic']) {
        testWidgets(
            'once the device can say "'
            '${store ? 'the Play Store' : 'another store'}", the first '
            'check to ask — here the one $learner — is '
            '${store ? 'not made, and a patch from an earlier launch goes' : 'made, once, and the patch is installed and announced'}',
            (tester) async {
          var lookupFails = true;
          onAndroid(
            installer: () => lookupFails
                ? throw PlatformException(code: 'unavailable')
                : installer,
          );
          if (store) {
            patchFile().writeAsStringSync('installed-on-an-earlier-launch');
          }

          await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
          await settle(tester);
          expect(summary(), nothingSent);
          expect(CodePush.status.value, unknown);
          expect(engine.rollbacks, 0);

          lookupFails = false;
          switch (learner) {
            case 'on resume':
              await resume(tester);
            case 'by hand':
              await checkByHand(tester);
              expect(handResults, <bool>[!store]);
            default:
              await advance(tester, config.checkInterval);
          }
          if (store) {
            expect(summary(), nothingSent);
            expect(patchFile().existsSync(), isFalse);
            expect(CodePush.status.value, offPatchRemoved);
            expect(engine.rollbacks, 1);
          } else {
            expect(summary(), oneInstall,
                reason: 'the check the session could not make is this one');
            expect(CodePush.isRestartPending, isTrue);
            expect(find.text(banner), findsOneWidget);
          }

          // From here on the device is not asked, and on a Play Store
          // install nothing is asked of the server or looked for.
          final asked = installerLookups;
          await resume(tester);
          await advance(tester, config.checkInterval * 2);
          expect(installerLookups, asked);
          if (store) {
            expect(summary(), nothingSent);
            expect(engine.rollbacks, 1);
            expect(CodePush.status.value, offPatchRemoved);
            expect(find.text(banner), findsNothing);
          } else {
            expect(engine.installs, 1);
            expect(find.text(banner), findsOneWidget);
          }
        });
      }
    }
  });

  group('when the device answers late', () {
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
        'three seconds for "another store": the first check goes out once '
        'the answer is in', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 3), anotherStore));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 20));

      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);
      expect(installerLookups, 2);
    });

    testWidgets(
        'an answer that arrives when nobody is waiting for it is acted on '
        'then and there. "The Play Store": the status says so, a patch '
        'from an earlier launch goes, and the device is not asked again',
        (tester) async {
      onAndroid(installer: after(const Duration(seconds: 30), playStore));
      patchFile().writeAsStringSync('installed-on-an-earlier-launch');

      // No answer in time for the session, nor for its first check.
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 29));
      expect(summary(), nothingSent);
      expect(CodePush.status.value, unknown);
      expect(patchFile().existsSync(), isTrue,
          reason: 'on a build from anywhere else this patch is its update');
      expect(engine.rollbacks, 0);
      final asked = installerLookups;

      // The first answer comes in.
      await advance(tester, const Duration(seconds: 2));
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, offPatchRemoved);
      expect(engine.rollbacks, 1);

      await resume(tester);
      await checkByHand(tester);
      await advance(tester, config.checkInterval);
      expect(handResults, <bool>[false]);
      expect(installerLookups, asked);
      expect(summary(), nothingSent);
      expect(model.posts, isEmpty);
      expect(engine.rollbacks, 1);
      expect(find.text(banner), findsNothing);
    });

    testWidgets(
        '"another store": the check the session could not make goes out — '
        'once — and the patch is installed and announced', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 30), anotherStore));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 29));
      expect(summary(), nothingSent);
      expect(CodePush.status.value, unknown);
      expect(find.text(banner), findsNothing);

      await advance(tester, const Duration(seconds: 2));
      expect(summary(), oneInstall);
      expect(find.text(banner), findsOneWidget);

      // The answers to the later questions change nothing.
      await advance(tester, const Duration(minutes: 1));
      expect(summary(), oneInstall);
      expect(installerLookups, 2);
    });

    testWidgets(
        'a check about the same configuration that is waiting for the '
        'device when that answer comes in is the one that is made: the '
        'session does not check a second time', (tester) async {
      // Every check answered, nothing to install: this test counts checks.
      model.limitPerDevice = false;
      model.patch = null;
      onAndroid(installer: after(const Duration(seconds: 30), anotherStore));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 29));

      // Asks afresh at 29 s, and waits for that answer until 31 s. The
      // answer to the session's question comes in at 30 s.
      await checkByHand(tester);
      await advance(tester, const Duration(milliseconds: 1500));
      expect(model.updateRequests, isEmpty);

      await advance(tester, const Duration(seconds: 1));
      expect(model.updateRequests, hasLength(1));
      expect(handResults, <bool>[false], reason: 'nothing was published');

      await advance(tester, const Duration(minutes: 1));
      expect(model.updateRequests, hasLength(1));
    });

    testWidgets(
        'a check about another channel does not stand in for it: the '
        'session makes its own when that one has ended', (tester) async {
      model.limitPerDevice = false;
      model.patch = null;
      onAndroid(installer: after(const Duration(seconds: 30), anotherStore));

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 29));

      await checkByHand(tester, channel: 'beta');
      await advance(tester, const Duration(milliseconds: 2500));

      expect(
        model.updateRequests.map((uri) => uri.queryParameters['channel']),
        <String>['beta', 'production'],
      );
      await advance(tester, const Duration(minutes: 1));
      expect(model.updateRequests, hasLength(2));
    });

    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'a patch that was taken off on an earlier launch is '
          '${store ? 'never reported when that answer is "the Play Store"' : 'reported once that answer is "another store" — once, and not before'}',
          (tester) async {
        model.patch = null;
        onAndroid(installer: after(const Duration(seconds: 30), installer));
        leaveRollbackRecord();

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        await advance(tester, const Duration(seconds: 29));
        expect(model.posts, isEmpty);
        expect(rollbackRecord().existsSync(), isTrue);

        await advance(tester, const Duration(seconds: 2));
        await advance(tester, const Duration(minutes: 1));
        if (store) {
          expect(model.posts, isEmpty);
          expect(rollbackRecord().existsSync(), isFalse,
              reason: 'nothing is left for a later run of the app to report');
        } else {
          expect(rollbackReports(), hasLength(1));
          expect(rollbackRecord().existsSync(), isFalse);
        }
      });
    }

    testWidgets(
        'the report that is made when the answer is "another store" is '
        'about the patch that was taken off, and no other: a patch '
        'installed since — here by a check made before the option was set '
        '— is not marked for it', (tester) async {
      model.limitPerDevice = false;
      onAndroid(installer: after(const Duration(seconds: 30), anotherStore));
      leaveRollbackRecord();
      leaveInstalledRecord();

      // Made before the app started the SDK: nothing held it back.
      await checkByHand(tester);
      expect(handResults, <bool>[true]);

      initInMain(storeOnly: true);
      await settle(tester);
      await advance(tester, const Duration(seconds: 29));
      expect(model.posts, isEmpty);
      expect(rolledBackMark().readAsStringSync(), contains('"patch-0"'));
      expect(installedRecord().readAsStringSync(), contains('"patch-1"'));

      await advance(tester, const Duration(seconds: 2));
      await advance(tester, const Duration(minutes: 1));
      expect(
        rollbackReports().map(
            (post) => '${post.body['reason']} ${post.body['patch_version']} '
                '${post.body['boot_count']}'),
        <String>['boot_loop 1.0.0+1 3'],
      );
      expect(rollbackRecord().existsSync(), isFalse);
      expect(installedRecord().readAsStringSync(), contains('"patch-1"'));
      expect(rolledBackMark().existsSync(), isFalse,
          reason: 'the server offers another patch than the one marked');
      expect(patchFile().existsSync(), isTrue);
      expect(CodePush.status.value, 'Patch already installed');
      CodePush.dispose();
    });

    testWidgets(
        'a lookup that fails after its caller has stopped waiting changes '
        'nothing: updates stay off', (tester) async {
      onAndroid(
        installer: () => Future<String?>.delayed(
          const Duration(seconds: 3),
          () => throw PlatformException(code: 'unavailable'),
        ),
      );

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      await advance(tester, const Duration(seconds: 20));

      expect(summary(), nothingSent);
      expect(CodePush.status.value, unknown);
      expect(find.text(banner), findsNothing);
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

      // A patch turns up on the device in the meantime.
      patchFile().writeAsStringSync('restored-with-the-app-data');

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

  group('installPatch, once the option is set', () {
    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'waits for the device to say where the app was installed from, '
          'and installs '
          '${store ? 'nothing when it is the Play Store' : 'the patch when it is anywhere else'}',
          (tester) async {
        final answer = Completer<String?>();
        onAndroid(installer: () => answer.future);
        initInMain(storeOnly: true);
        await settle(tester);

        await installByHand(tester);
        expect(installResults, isEmpty, reason: 'still waiting');
        expect(engine.installsStarted, 0);

        answer.complete(installer);
        await settle(tester);
        if (store) {
          expect(installResults, <String>[refusedOnPlayStore]);
          expect(engine.installsStarted, 0);
          expect(patchFile().existsSync(), isFalse);
        } else {
          expect(installResults, <String>['installed']);
          expect(patchFile().existsSync(), isTrue);
        }
        CodePush.dispose();
      });
    }

    testWidgets(
        'on a device that does not answer it waits two seconds, installs '
        'nothing and says why', (tester) async {
      model.patch = null;
      onAndroid(installer: () => Completer<String?>().future);
      initInMain(storeOnly: true);
      await settle(tester);

      await installByHand(tester);
      await advance(tester, const Duration(milliseconds: 1900));
      expect(installResults, isEmpty);

      await advance(tester, const Duration(milliseconds: 200));
      expect(installResults, <String>[refusedWhileUnknown]);
      expect(engine.installsStarted, 0);
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, unknown);

      CodePush.dispose();
      await advance(tester, const Duration(seconds: 2));
    });

    for (final device in <String>['the Play Store', 'another store', 'none']) {
      testWidgets(
          'an install that was under way when the option was set is '
          '${device == 'another store' ? 'kept on an install from another store' : 'taken out again, and the call throws, '}'
          '${device == 'the Play Store' ? 'on a Play Store install' : ''}'
          '${device == 'none' ? 'when the device does not say where the app came from' : ''}',
          (tester) async {
        model.patch = null;
        engine.holdInstall = Completer<void>();
        onAndroid(
          installer: switch (device) {
            'the Play Store' => () => playStore,
            'another store' => () => anotherStore,
            _ => () => Completer<String?>().future,
          },
        );

        // Handed over before the app started the SDK: nothing held it back.
        await installByHand(tester);
        expect(engine.installsStarted, 1);

        initInMain(storeOnly: true);
        await settle(tester);
        engine.holdInstall!.complete();
        await settle(tester);
        switch (device) {
          case 'the Play Store':
            expect(installResults, <String>[refusedOnPlayStore]);
            expect(patchFile().existsSync(), isFalse);
            expect(CodePush.status.value, offPatchRemoved);
          case 'another store':
            expect(installResults, <String>['installed']);
            expect(patchFile().existsSync(), isTrue);
          default:
            expect(installResults, isEmpty, reason: 'the device may answer');
            expect(patchFile().existsSync(), isTrue);
            await advance(tester, const Duration(milliseconds: 2100));
            expect(installResults, <String>[refusedWhileUnknown]);
            expect(patchFile().existsSync(), isFalse);
            expect(CodePush.status.value, unknownPatchRemoved);
        }

        CodePush.dispose();
        await advance(tester, const Duration(seconds: 2));
      });
    }
  });

  group('a check that was under way when the option was set', () {
    for (final device in <String>['the Play Store', 'another store', 'none']) {
      testWidgets(
          'the patch it was offered is '
          '${device == 'another store' ? 'fetched and installed on an install from another store' : 'not fetched '}'
          '${device == 'the Play Store' ? 'on a Play Store install' : ''}'
          '${device == 'none' ? 'when the device does not say where the app came from' : ''}',
          (tester) async {
        final probe = holdEngineCall('CodePush.getEngineAbi');
        onAndroid(
          installer: switch (device) {
            'the Play Store' => () => playStore,
            'another store' => () => anotherStore,
            _ => () => Completer<String?>().future,
          },
        );

        // The server has answered main()'s check with an offer, and the
        // client is looking at it.
        initInMain();
        await settle(tester);
        expect(model.outcomes, <String>['offer']);
        expect(model.patchRequests, 0);

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        probe.complete();
        await settle(tester);
        switch (device) {
          case 'the Play Store':
            expect(model.patchRequests, 0);
            expect(CodePush.status.value, off);
          case 'another store':
            expect(summary(), oneInstall);
            expect(find.text(banner), findsOneWidget);
          default:
            expect(model.patchRequests, 0, reason: 'the device may answer');
            await advance(tester, const Duration(seconds: 30));
            expect(model.patchRequests, 0);
            expect(engine.installsStarted, 0);
            expect(CodePush.status.value, unknown);
            expect(find.text(banner), findsNothing);
        }
      });
    }

    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'an engine that cannot take the patch is '
          '${store ? 'not reported on a Play Store install' : 'reported, as it is without the option, on an install from another store'}',
          (tester) async {
        final probe = holdEngineCall(
          'CodePush.getEngineAbi',
          thenFails: true,
          alsoFailing: const <String>{'CodePush.getReleaseVersion'},
        );
        onAndroid(installer: () => installer);

        initInMain();
        await settle(tester);
        expect(model.outcomes, <String>['offer']);

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        probe.complete();
        await settle(tester);

        expect(model.patchRequests, 0);
        expect(
          model.posts.map((post) => post.body['kind']),
          store ? isEmpty : <String>['incompatible_baseline'],
        );
      });
    }

    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'a patch it was installing, on a device that has not said where '
          'the app came from, is taken out again and no restart is asked '
          'for. When the device then says "'
          '${store ? 'the Play Store", that is where it ends' : 'another store", the session checks again, and the patch is installed and announced'}',
          (tester) async {
        onAndroid(installer: after(const Duration(seconds: 30), installer));
        engine.holdInstall = Completer<void>();
        var ready = 0;

        // Past its last network step: the install is inside the engine.
        initInMain(onUpdateReady: () => ready++);
        await settle(tester);
        expect(engine.installsStarted, 1);

        await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
        await settle(tester);
        engine.holdInstall!.complete();
        await settle(tester);
        expect(engine.installs, 1);
        expect(CodePush.isRestartPending, isFalse,
            reason: 'no restart is asked for before the answer');

        // The device is given its two seconds, and says nothing.
        await advance(tester, const Duration(milliseconds: 2100));
        expect(patchFile().existsSync(), isFalse);
        expect(CodePush.isRestartPending, isFalse);
        expect(CodePush.status.value, unknownPatchRemoved);
        expect(find.text(banner), findsNothing);
        expect(ready, 0);

        // The answer comes in at 30 s.
        await advance(tester, const Duration(seconds: 28));
        if (store) {
          expect(CodePush.status.value, off);
          await advance(tester, config.checkInterval);
          expect(
              summary(), 'updates=1 outcomes=[offer] downloads=1 installs=1');
          expect(patchFile().existsSync(), isFalse);
          expect(find.text(banner), findsNothing);
        } else {
          // The server answered this device half a minute ago, so it says
          // when to come back — and the session does.
          expect(CodePush.status.value, 'Rate limited — retrying in 570s');
          await advance(tester, const Duration(seconds: 570));
          expect(
            summary(),
            'updates=3 outcomes=[offer, rate_limited, offer] '
            'downloads=2 installs=2',
          );
          expect(patchFile().existsSync(), isTrue);
          expect(CodePush.isRestartPending, isTrue);
          expect(find.text(banner), findsOneWidget);
        }
        expect(ready, 0, reason: 'the session it was for has been replaced');
      });
    }

    testWidgets(
        'taking that patch out again is reported to nobody, and nothing is '
        'marked for it: when the device says "another store" the patch is '
        'installed again', (tester) async {
      engineRecordsEveryRemoval();
      onAndroid(installer: after(const Duration(seconds: 30), anotherStore));
      patchFile().writeAsStringSync('installed-on-an-earlier-launch');
      leaveInstalledRecord();
      engine.holdInstall = Completer<void>();

      initInMain();
      await settle(tester);
      expect(engine.installsStarted, 1);

      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      engine.holdInstall!.complete();
      await settle(tester);
      await advance(tester, const Duration(milliseconds: 2100));
      expect(patchFile().existsSync(), isFalse);
      expect(CodePush.status.value, unknownPatchRemoved);
      expect(rollbackRecord().existsSync(), isFalse,
          reason: 'this removal is the option\'s own');
      expect(installedRecord().existsSync(), isFalse,
          reason: 'the patch on record went with it');

      // The answer comes in at 30 s; the server says when to come back.
      await advance(tester, const Duration(seconds: 28));
      await advance(tester, const Duration(seconds: 570));
      expect(
        summary(),
        'updates=3 outcomes=[offer, rate_limited, offer] '
        'downloads=2 installs=2',
      );
      expect(model.posts, isEmpty);
      expect(rolledBackMark().existsSync(), isFalse);
      expect(patchFile().existsSync(), isTrue);
      expect(installedRecord().readAsStringSync(), contains('"patch-1"'));
      expect(find.text(banner), findsOneWidget);
    });

    testWidgets(
        'a patch that was taken off on an earlier launch is still reported '
        'after that — once, when the device has said "another store" and '
        'the engine is done taking the other patch out', (tester) async {
      model.limitPerDevice = false;
      engineRecordsEveryRemoval();
      onAndroid(installer: after(const Duration(seconds: 5), anotherStore));
      leaveRollbackRecord();
      engine.holdInstall = Completer<void>();

      // Made before the app started the SDK: nothing held it back.
      await checkByHand(tester);
      expect(engine.installsStarted, 1);
      // Nothing more is on offer after this patch.
      model.patch = null;

      initInMain(storeOnly: true);
      await settle(tester);
      engine.holdRollback = Completer<void>();
      engine.holdInstall!.complete();
      await settle(tester);
      await advance(tester, const Duration(milliseconds: 2100));
      final removalsInTheEngine = engine.rollbacks;

      // The device answers while the removal is inside the engine.
      await advance(tester, const Duration(seconds: 3));
      final sentMeanwhile = model.posts.length;

      engine.holdRollback!.complete();
      await settle(tester);
      await advance(tester, const Duration(minutes: 1));
      expect(removalsInTheEngine, 1);
      expect(sentMeanwhile, 0,
          reason: 'the engine may still write over the record');
      expect(handResults, <bool>[false]);
      expect(patchFile().existsSync(), isFalse);
      expect(
        rollbackReports().map((post) => post.body['reason']),
        <String>['boot_loop'],
      );
      expect(rollbackRecord().existsSync(), isFalse);

      // …and not again on the next launch.
      await startAgain(tester);
      onAndroid(installer: () => anotherStore);
      initInMain(storeOnly: true);
      await settle(tester);
      await advance(tester, const Duration(minutes: 1));
      expect(rollbackReports(), hasLength(1));
      CodePush.dispose();
    });

    testWidgets(
        'and when the device then says "the Play Store", the record of the '
        'patch that was taken off on an earlier launch goes with the rest: '
        'nothing is reported', (tester) async {
      engineRecordsEveryRemoval();
      onAndroid(installer: after(const Duration(seconds: 30), playStore));
      leaveRollbackRecord();
      engine.holdInstall = Completer<void>();

      // Made before the app started the SDK: nothing held it back.
      await checkByHand(tester);
      expect(engine.installsStarted, 1);

      initInMain(storeOnly: true);
      await settle(tester);
      engine.holdInstall!.complete();
      await settle(tester);
      await advance(tester, const Duration(milliseconds: 2100));
      expect(patchFile().existsSync(), isFalse);
      expect(rollbackRecord().readAsStringSync(), contains('"boot_loop"'),
          reason: 'kept while the device has not said');

      // The answer comes in at 30 s.
      await advance(tester, const Duration(seconds: 28));
      await advance(tester, const Duration(minutes: 1));
      expect(CodePush.status.value, off);
      expect(rollbackRecord().existsSync(), isFalse);
      expect(model.posts, isEmpty);
      CodePush.dispose();
    });

    testWidgets(
        'the patch that was taken off on an earlier launch is marked as '
        'rolled back all the same, and its record is kept for the report — '
        'here with the session that set the option already ended',
        (tester) async {
      engineRecordsEveryRemoval();
      onAndroid(installer: () => Completer<String?>().future);
      leaveRollbackRecord();
      leaveInstalledRecord();
      engine.holdInstall = Completer<void>();

      // Made before the app started the SDK: nothing held it back.
      await checkByHand(tester);
      expect(engine.installsStarted, 1);

      initInMain(storeOnly: true);
      CodePush.dispose();
      engine.holdInstall!.complete();
      await settle(tester);
      await advance(tester, const Duration(milliseconds: 2100));

      expect(handResults, <bool>[false]);
      expect(patchFile().existsSync(), isFalse);
      expect(rolledBackMark().readAsStringSync(), contains('"patch-0"'));
      expect(rollbackRecord().readAsStringSync(), contains('"boot_loop"'));
      expect(model.posts, isEmpty);
    });

    testWidgets(
        'the server\'s answer is about the patch that already awaits its '
        'restart, on a device that does not say where the app came from: '
        'no restart is asked for again, and the status says why',
        (tester) async {
      // Every check answered: the limit is not what this test is about.
      model.limitPerDevice = false;
      onAndroid(installer: () => Completer<String?>().future);
      var ready = 0;

      // main()'s check installs the patch.
      initInMain(onUpdateReady: () => ready++);
      await settle(tester);
      expect(summary(), oneInstall);
      expect(CodePush.isRestartPending, isTrue);
      expect(ready, 1);

      // A check by hand is with the server when the option is set.
      model.holdUpdates = Completer<void>();
      await checkByHand(tester, onUpdateReady: () => ready++);
      await tester.pumpWidget(host(overlay(config: storeOnlyConfig)));
      await settle(tester);
      model.holdUpdates!.complete();
      await settle(tester);
      // The device is given its two seconds, and says nothing.
      await advance(tester, const Duration(seconds: 5));

      expect(handResults, <bool>[false]);
      expect(model.outcomes, <String>['offer', 'offer']);
      expect(model.patchRequests, 1);
      expect(ready, 1);
      expect(find.text(banner), findsNothing);
      expect(CodePush.status.value, unknown);
      expect(patchFile().existsSync(), isTrue,
          reason: 'on a build from anywhere else this patch is its update');
    });
  });

  group('a patch installed before the option was set', () {
    for (final installer in <String>[playStore, anotherStore]) {
      final store = installer == playStore;

      testWidgets(
          'on a device that has not said where the app came from: the '
          'banner comes down as soon as the option is set, and '
          '${store ? 'the patch goes when the device says "the Play Store"' : 'goes up again when the device says "another store"'}',
          (tester) async {
        // Every check answered: the limit is not what this test is about.
        model.limitPerDevice = false;
        onAndroid(installer: after(const Duration(seconds: 30), installer));

        await tester.pumpWidget(host(overlay(
          key: const ValueKey<String>('all-installs'),
          config: config,
        )));
        await settle(tester);
        expect(summary(), oneInstall);
        expect(find.text(banner), findsOneWidget);
        expect(installerLookups, 0);

        await tester.pumpWidget(host(overlay(
          key: const ValueKey<String>('store-only'),
          config: storeOnlyConfig,
        )));
        expect(find.text(banner), findsNothing);

        await settle(tester);
        await advance(tester, const Duration(seconds: 29));
        expect(find.text(banner), findsNothing);
        expect(patchFile().existsSync(), isTrue,
            reason: 'on a build from anywhere else this patch is its update');
        expect(CodePush.isRestartPending, isTrue);
        expect(summary(), oneInstall, reason: 'nothing since the option');

        await advance(tester, const Duration(seconds: 2));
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

        // The answers to the questions asked since change nothing.
        await advance(tester, const Duration(minutes: 1));
        expect(patchFile().existsSync(), !store);
        expect(find.text(banner), store ? findsNothing : findsOneWidget);
      });
    }

    testWidgets(
        'the banner goes up again on the device\'s word alone: also when '
        'the app has stopped the update cycle in the meantime, and no '
        'check is there to raise it', (tester) async {
      onAndroid(installer: after(const Duration(seconds: 30), anotherStore));

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('all-installs'),
        config: config,
      )));
      await settle(tester);
      expect(find.text(banner), findsOneWidget);

      await tester.pumpWidget(host(overlay(
        key: const ValueKey<String>('store-only'),
        config: storeOnlyConfig,
      )));
      await settle(tester);
      CodePush.dispose();
      await advance(tester, const Duration(seconds: 29));
      expect(find.text(banner), findsNothing);
      statuses.clear();

      await advance(tester, const Duration(seconds: 2));
      expect(find.text(banner), findsOneWidget);
      expect(statuses, isEmpty, reason: 'no check was made');
      expect(summary(), oneInstall);
    });
  });
}
