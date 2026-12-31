import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

import 'support/update_server_model.dart';

/// iOS: a run of the app hands the runtime one patch. A patch that arrives
/// later in the same run — after one that is running, after one that failed
/// to load, or while one is still loading — is saved and applied at the next
/// launch.
///
/// These run the real update cycle on a build that reads as iOS: the server
/// is answered in-process, the patch directory is a real one, and a stand-in
/// takes the place of the runtime's load call, so each test decides what the
/// runtime does with the patches it is handed — and sees every patch it was
/// handed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  const engineChannel = MethodChannel('flutter/codepush', JSONMethodCodec());
  const pluginChannel = MethodChannel('flutterplaza_code_push');

  const serverUrl = 'http://127.0.0.1:1';
  const restartToApply = 'Restart to apply';
  const alreadyInstalled = 'Patch already installed';

  late Directory patchDir;
  late FakeEngine engine;
  late UpdateServerModel model;
  late _Runtime runtime;
  HttpOverrides? savedOverrides;

  /// Every value `CodePush.status` took, in order.
  late List<String> statuses;

  /// How often a check made by hand, and how often a session, was told that
  /// an update awaits its restart.
  late int toldByHand;
  late int toldSession;

  /// Set to park the engine's answer to "which engine is this?" — once.
  Completer<void>? holdEngineProbe;

  /// Set to park the write of a patch that has been downloaded.
  Completer<void>? holdPatchWrite;

  void recordStatus() => statuses.add(CodePush.status.value);

  /// Forgets what a run of the app keeps in memory, as a restart does. The
  /// patch directory is the device's storage: it stays as it is.
  void forgetTheRun() {
    CodePush.dispose();
    CodePush.debugForgetLoadedModule();
    CodePush.debugSetInstallPendingRestart(false);
    CodePush.debugResetCrashProtectionLatch();
    CodePush.debugResetIncompatibleReloadLatch();
    CodePush.debugResetBaselineHashCache();
    CodePush.moduleResult.value = null;
    CodePush.lastConfig = null;
    CodePush.status.value = 'init';
  }

  setUp(() {
    patchDir = Directory.systemTemp.createTempSync('cp_ios_one_load');
    engine = FakeEngine(patchDir);
    // The per-device check limit is not what these are about: every check
    // is answered.
    model = UpdateServerModel()..limitPerDevice = false;
    runtime = _Runtime();
    savedOverrides = HttpOverrides.current;
    HttpOverrides.global = InProcessHttp(model);
    statuses = <String>[];
    toldByHand = 0;
    toldSession = 0;
    holdEngineProbe = null;
    holdPatchWrite = null;
    forgetTheRun();
    CodePush.debugForceIosPlatform = true;
    CodePush.debugLoadModuleOverride = runtime.load;
    CodePush.status.addListener(recordStatus);
    messenger.setMockMethodCallHandler(engineChannel, (MethodCall call) async {
      if (call.method == 'CodePush.getEngineAbi') {
        final hold = holdEngineProbe;
        holdEngineProbe = null;
        await hold?.future;
      }
      // The directory is asked for once per check and remembered; the one
      // further time it is asked for is by the write of a downloaded patch.
      if (call.method == 'CodePush.getPatchDir' && model.patchRequests > 0) {
        await holdPatchWrite?.future;
      }
      return engine.handle(call);
    });
    messenger.setMockMethodCallHandler(
      pluginChannel,
      (MethodCall call) async =>
          call.method == 'getBaselineId' ? 'baseline-1' : null,
    );
  });

  tearDown(() {
    CodePush.status.removeListener(recordStatus);
    forgetTheRun();
    CodePush.debugForceIosPlatform = false;
    CodePush.debugLoadModuleOverride = null;
    HttpOverrides.global = savedOverrides;
    messenger.setMockMethodCallHandler(engineChannel, null);
    messenger.setMockMethodCallHandler(pluginChannel, null);
    patchDir.deleteSync(recursive: true);
  });

  /// The server publishes the patch [tag] in place of whatever it offered.
  void publish(String tag, {Uint8List? bytes}) {
    model.patchId = 'patch-$tag';
    model.patch = bytes ?? _patch(tag);
  }

  /// The server offers the patch [tag] once, without giving it an id.
  void offerWithoutAnId(String tag) {
    model.patch = _patch(tag);
    model.scriptedReplies.add(ModelReply(
      HttpStatus.ok,
      headers: const <String, String>{'content-type': 'application/json'},
      body: utf8.encode(jsonEncode(<String, Object?>{
        'patch_available': true,
        'patch_hash': _hashOf(tag),
        'patch_url': '${model.baseUrl}/patch',
      })),
    ));
  }

  /// A check the app makes by hand — which is also what the check on a
  /// timer and the check when the app returns from the background are.
  Future<bool> check() => CodePush.checkAndInstall(
        serverUrl: serverUrl,
        appId: 'app',
        releaseVersion: '1.0.0+1',
        onUpdateReady: () => toldByHand++,
      );

  /// The app starts a session, as `CodePush.init` in `main()` does.
  void startSession() => CodePush.init(
        serverUrl: serverUrl,
        appId: 'app',
        releaseVersion: '1.0.0+1',
        onUpdateReady: () => toldSession++,
      );

  /// The app is closed and opened again.
  void restartTheApp() {
    forgetTheRun();
    runtime.restarted();
    statuses.clear();
    toldByHand = 0;
    toldSession = 0;
  }

  /// Waits for something a session does on its own, which nothing hands
  /// back a future for.
  Future<void> until(bool Function() reached, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!reached()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Never got to: $what. Status went through $statuses; the '
            'runtime was handed ${runtime.handed}.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// Waits for a session's own first check to end with [status].
  Future<void> sessionCheckEndsWith(String status) => until(
        () => statuses.isNotEmpty && statuses.last == status,
        'a session check that ends with "$status"',
      );

  File stored(String name) => File('${patchDir.path}/$name');

  /// What a JSON file in the patch directory says, or null when it is not
  /// there.
  Map<String, dynamic>? record(String name) => stored(name).existsSync()
      ? jsonDecode(stored(name).readAsStringSync()) as Map<String, dynamic>
      : null;

  /// Which patch is on disk, by tag, or null when none is.
  String? onDisk() {
    final file = stored('patch.bytecode');
    return file.existsSync() ? _tagOf(file.readAsBytesSync()) : null;
  }

  /// Which patch the device has marked as rolled back, if any.
  String? markedAsRolledBack() =>
      record('rolled_back_patch')?['patch_id'] as String?;

  /// The patches a failed load was reported for, in order.
  List<Object?> failuresReported() => <Object?>[
        for (final post in model.posts)
          if (post.path.endsWith('/telemetry/device-report'))
            post.body['patch_id'],
      ];

  String launchesCounted() => stored('boot_counter').readAsStringSync();

  /// Puts the patch [tag] on the device as an earlier run of the app left
  /// it: installed, with its records.
  void installedByAnEarlierRun(String tag) {
    final bytes = _patch(tag);
    final hash = sha256.convert(bytes).toString();
    stored('patch.bytecode').writeAsBytesSync(bytes);
    stored('patch_info.json').writeAsStringSync(jsonEncode(<String, Object?>{
      'patch_id': 'patch-$tag',
      'patch_hash': hash,
      'engine_abi': 'abi',
      'installed_at': '2026-01-01T00:00:00.000',
    }));
    CodePush.debugRecordInstalledIdentity(
      patchDir: patchDir.path,
      patchId: 'patch-$tag',
      patchHash: hash,
    );
  }

  /// The patch `a` is published, downloaded by a check made by hand, and
  /// fails to load.
  Future<void> patchAFailsToLoad() async {
    publish('a');
    runtime.turnsDown.add('a');
    expect(await check(), isFalse);
    expect(runtime.handed, <String>['a']);
  }

  /// What must hold of a patch [tag] that was saved for the next launch
  /// after `a` failed to load: it is on disk with its records, the runtime
  /// was never handed it, nothing marks it as bad, and the one failure
  /// reported is the earlier patch's.
  void expectSavedForTheNextLaunch(String tag) {
    expect(runtime.handed, <String>['a'],
        reason: 'the runtime is handed one patch in a run of the app');
    expect(onDisk(), tag);
    expect(record('patch_info.json')?['patch_id'], 'patch-$tag');
    expect(record('patch_info.json')?['patch_hash'], _hashOf(tag));
    expect(record('installed_patch_identity.json')?['patch_id'], 'patch-$tag');
    expect(markedAsRolledBack(), isNot('patch-$tag'));
    expect(failuresReported(), <Object?>['patch-a']);
    expect(CodePush.isRestartPending, isTrue);
    expect(launchesCounted(), '0');
  }

  group('on a device where every patch loads', () {
    test(
        'the installed patch is loaded at launch; a newer one the server '
        'offers in the same run is saved and announced, and is the one '
        'loaded at the next launch', () async {
      installedByAnEarlierRun('a');
      runtime.answer = 'from the patch';
      publish('b');

      startSession();
      await sessionCheckEndsWith(restartToApply);

      expect(statuses, <String>[
        'Loading module...',
        CodePush.statusPatchActive,
        'Checking server...',
        'Downloading patch...',
        'Installing (21B)...',
        restartToApply,
      ]);
      expect(runtime.handed, <String>['a']);
      expect(CodePush.moduleResult.value, 'from the patch');
      expect(onDisk(), 'b');
      expect(record('patch_info.json')?['patch_id'], 'patch-b');
      expect(CodePush.isRestartPending, isTrue);
      expect(toldSession, 1);
      expect(launchesCounted(), '0');
      expect(record('rolled_back_patch'), isNull);
      expect(model.posts, isEmpty);
      expect(engine.rollbacks, 0);

      restartTheApp();
      startSession();
      await sessionCheckEndsWith(alreadyInstalled);

      expect(statuses, <String>[
        'Loading module...',
        CodePush.statusPatchActive,
        'Checking server...',
        alreadyInstalled,
      ]);
      expect(runtime.handed, <String>['a', 'b']);
      expect(CodePush.moduleResult.value, 'from the patch');
      expect(onDisk(), 'b');
      expect(CodePush.isRestartPending, isFalse);
      expect(toldSession, 0);
      expect(model.patchRequests, 1);
      expect(launchesCounted(), '1');
      expect(record('rolled_back_patch'), isNull);
      expect(model.posts, isEmpty);
    });

    test(
        'a second session in the same launch — `CodePushOverlay` mounting '
        'after `CodePush.init` in `main()`, say — does not load the patch '
        'again, and the launch is counted once', () async {
      installedByAnEarlierRun('a');
      runtime.answer = 'from the patch';
      publish('a');

      startSession();
      await sessionCheckEndsWith(alreadyInstalled);
      statuses.clear();
      startSession();
      await sessionCheckEndsWith(alreadyInstalled);

      expect(statuses, <String>['Checking server...', alreadyInstalled]);
      expect(runtime.handed, <String>['a']);
      expect(CodePush.moduleResult.value, 'from the patch');
      expect(launchesCounted(), '1');
      expect(onDisk(), 'a');
      expect(model.patchRequests, 0);
      expect(model.posts, isEmpty);
      expect(CodePush.isRestartPending, isFalse);
      expect(toldSession, 0);
    });

    testWidgets(
        'a session that starts while the patch is still loading waits for '
        'that load: the runtime is not asked a second time, and the launch '
        'is not called a good one before the load has ended', (tester) async {
      installedByAnEarlierRun('a');
      runtime.answer = 'from the patch';
      publish('a');
      final hold = runtime.holdNext = Completer<void>();

      // The update cycle reads and writes real files, which the test
      // clock does not drive: let each finish, then let the cycle take
      // its next step — until [reached], or for a moment.
      Future<void> letTheCycleRun({bool Function()? reached}) async {
        for (var i = 0; i < (reached == null ? 20 : 400); i++) {
          if (reached != null && reached()) return;
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
      }

      startSession();
      await letTheCycleRun(reached: () => runtime.handed.isNotEmpty);
      expect(runtime.handed, <String>['a']);
      expect(launchesCounted(), '1');

      // A launch counts as a good one ten seconds after a session has
      // got past the load.
      startSession();
      await letTheCycleRun();
      await tester.pump(const Duration(seconds: 11));
      await letTheCycleRun();

      expect(runtime.handed, <String>['a']);
      expect(engine.launchSuccessReports, 0,
          reason: 'the patch has not finished loading');
      expect(launchesCounted(), '1');
      expect(model.updateRequests, isEmpty,
          reason: 'the session checks once the load has ended');

      hold.complete();
      await letTheCycleRun(
        reached: () => statuses.isNotEmpty && statuses.last == alreadyInstalled,
      );
      expect(runtime.handed, <String>['a']);
      expect(CodePush.moduleResult.value, 'from the patch');
      expect(engine.launchSuccessReports, 0);

      await tester.pump(const Duration(seconds: 11));
      await letTheCycleRun();
      expect(engine.launchSuccessReports, 1);
      expect(launchesCounted(), '0');

      // Ends the session, and its timers with it.
      CodePush.dispose();
    });
  });

  group('a patch that fails to load', () {
    test('is removed, marked as rolled back and reported once', () async {
      await patchAFailsToLoad();

      expect(onDisk(), isNull);
      expect(record('patch_info.json'), isNull);
      expect(markedAsRolledBack(), 'patch-a');
      expect(record('rolled_back_patch')?['patch_hash'], _hashOf('a'));
      expect(failuresReported(), <Object?>['patch-a']);
      expect(model.posts.single.body['success'], isFalse);
      expect(engine.rollbacks, 1);
      expect(CodePush.status.value, startsWith('Module error'));
      expect(CodePush.moduleResult.value, isNull);
      expect(CodePush.isRestartPending, isFalse);
      expect(launchesCounted(), '0');
    });

    test('is not fetched again while the server still offers it', () async {
      await patchAFailsToLoad();

      expect(await check(), isFalse);

      expect(CodePush.status.value, 'Skipping rolled-back patch patch-a');
      expect(model.patchRequests, 1);
      expect(runtime.handed, <String>['a']);
      expect(failuresReported(), <Object?>['patch-a']);
    });

    test('is removed and marked by its content when the server gave it no id',
        () async {
      offerWithoutAnId('a');
      runtime.turnsDown.add('a');

      expect(await check(), isFalse);

      expect(runtime.handed, <String>['a']);
      expect(onDisk(), isNull);
      expect(record('patch_info.json'), isNull);
      expect(record('rolled_back_patch')?['patch_hash'], _hashOf('a'));
      expect(failuresReported(), <Object?>[null]);
    });

    test('counts as failed when the runtime answers false', () async {
      publish('a');
      runtime.answersFalse.add('a');
      expect(await check(), isFalse);
      expect(markedAsRolledBack(), 'patch-a');

      publish('b');
      expect(await check(), isTrue);

      expectSavedForTheNextLaunch('b');
    });

    test(
        'a patch the device holds no record of is marked by its content, '
        'and is not taken again', () async {
      // As a version of the app that kept no record left it: the file.
      stored('patch.bytecode').writeAsBytesSync(_patch('a'));
      runtime.turnsDown.add('a');
      publish('a');

      startSession();
      await sessionCheckEndsWith('Skipping rolled-back patch patch-a');

      expect(runtime.handed, <String>['a']);
      expect(onDisk(), isNull);
      expect(record('rolled_back_patch')?['patch_hash'], _hashOf('a'));
      expect(model.patchRequests, 0);
      expect(failuresReported(), <Object?>[null]);
      expect(CodePush.isRestartPending, isFalse);
    });
  });

  group('after a patch failed to load, in the same run of the app', () {
    for (final refusesTheRest in <bool>[true, false]) {
      final kind = refusesTheRest
          ? 'a runtime that turns down everything after a refusal'
          : 'a runtime that would have taken it';
      test('the next patch is saved for the next launch ($kind)', () async {
        runtime.turnsDownTheRestAfterARefusal = refusesTheRest;
        await patchAFailsToLoad();

        publish('b');
        final saved = await check();

        expect(saved, isTrue);
        expectSavedForTheNextLaunch('b');
        expect(CodePush.status.value, restartToApply);
        expect(toldByHand, 1);
        expect(model.patchRequests, 2);
        expect(CodePush.moduleResult.value, isNull);
      });
    }

    test('a later check leaves the saved patch alone, and says so once',
        () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);

      expect(await check(), isFalse);
      expect(await check(), isFalse);

      expect(CodePush.status.value, alreadyInstalled);
      expectSavedForTheNextLaunch('b');
      expect(model.patchRequests, 2);
      expect(toldByHand, 1);
    });

    test(
        'a saved patch whose identity record is lost is recognised when it '
        'is fetched again, and is not saved a second time', () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);
      final episode = CodePush.installSeq;
      stored('installed_patch_identity.json').deleteSync();

      expect(await check(), isFalse);

      expect(CodePush.status.value, alreadyInstalled);
      expect(model.patchRequests, 3);
      expect(CodePush.installSeq, episode);
      expect(toldByHand, 1);
      expectSavedForTheNextLaunch('b');
    });

    test('a third patch takes the place of the saved one', () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);
      final episode = CodePush.installSeq;

      publish('c');
      expect(await check(), isTrue);

      expectSavedForTheNextLaunch('c');
      expect(CodePush.status.value, restartToApply);
      expect(CodePush.installSeq, episode + 1);
      expect(toldByHand, 2);

      restartTheApp();
      startSession();
      await sessionCheckEndsWith(alreadyInstalled);
      expect(runtime.handed, <String>['a', 'c']);
    });

    test(
        'a session that starts later does not load the saved patch, and is '
        'told once that it awaits a restart', () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);

      startSession();
      await sessionCheckEndsWith(alreadyInstalled);

      expect(runtime.handed, <String>['a']);
      expect(onDisk(), 'b');
      expect(markedAsRolledBack(), isNot('patch-b'));
      expect(failuresReported(), <Object?>['patch-a']);
      expect(CodePush.isRestartPending, isTrue);
      expect(toldSession, 1);

      // The session's later checks do not tell it again.
      expect(await check(), isFalse);
      expect(toldSession, 1);
    });

    test('rollback() takes the saved patch off the device, and it stays off',
        () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);

      await CodePush.rollback();

      expect(onDisk(), isNull);
      expect(CodePush.isRestartPending, isFalse);
      expect(markedAsRolledBack(), 'patch-b');
      expect(await check(), isFalse);
      expect(CodePush.status.value, 'Skipping rolled-back patch patch-b');
      expect(runtime.handed, <String>['a']);
      expect(failuresReported(), <Object?>['patch-a']);

      publish('c');
      expect(await check(), isTrue);
      expectSavedForTheNextLaunch('c');
    });

    test('the server switching updates off takes the saved patch off',
        () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);

      model.scriptedReplies.add(ModelReply(
        HttpStatus.ok,
        headers: const <String, String>{'content-type': 'application/json'},
        body: utf8.encode(jsonEncode(<String, Object?>{
          'patch_available': false,
          'ota_disabled': true,
        })),
      ));
      expect(await check(), isFalse);

      expect(onDisk(), isNull);
      expect(CodePush.isRestartPending, isFalse);
      expect(markedAsRolledBack(), isNot('patch-b'));

      // Switched back on, the same patch is saved again.
      expect(await check(), isTrue);
      expectSavedForTheNextLaunch('b');
    });

    test(
        'a session that has set disableOnPlayStoreInstalls saves it all the '
        'same: the option is about Play Store installs', () async {
      installedByAnEarlierRun('a');
      runtime.turnsDown.add('a');
      publish('b');

      CodePush.init(
        serverUrl: serverUrl,
        appId: 'app',
        releaseVersion: '1.0.0+1',
        disableOnPlayStoreInstalls: true,
        onUpdateReady: () => toldSession++,
      );
      await sessionCheckEndsWith(restartToApply);

      expectSavedForTheNextLaunch('b');
      expect(toldSession, 1);
    });

    test('a patch the server stops offering stays saved', () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);

      model.patch = null;
      expect(await check(), isFalse);

      expect(CodePush.status.value, 'No update (204)');
      expectSavedForTheNextLaunch('b');
    });

    test(
        'a container that is no patch is turned away once: it is marked '
        'and reported, and not fetched again', () async {
      await patchAFailsToLoad();
      publish('x', bytes: _malformed('x'));

      expect(await check(), isFalse);

      expect(CodePush.status.value,
          startsWith('Patch format is unexpected — not installed'));
      expect(markedAsRolledBack(), 'patch-x');
      expect(failuresReported(), <Object?>['patch-a', 'patch-x']);
      expect(model.patchRequests, 2);
      expect(onDisk(), isNull);

      expect(await check(), isFalse);
      expect(await check(), isFalse);

      expect(CodePush.status.value, 'Skipping rolled-back patch patch-x');
      expect(model.patchRequests, 2);
      expect(failuresReported(), <Object?>['patch-a', 'patch-x']);
      expect(runtime.handed, <String>['a']);
      expect(engine.rollbacks, 1,
          reason: 'the engine was asked to roll back the patch that '
              'failed to load, and nothing since');
    });

    test(
        'a container that is no patch leaves a patch saved for the next '
        'launch where it is', () async {
      await patchAFailsToLoad();
      publish('b');
      expect(await check(), isTrue);
      publish('x', bytes: _malformed('x'));

      expect(await check(), isFalse);

      expect(markedAsRolledBack(), 'patch-x');
      expect(failuresReported(), <Object?>['patch-a', 'patch-x']);
      expect(runtime.handed, <String>['a']);
      expect(onDisk(), 'b');
      expect(record('patch_info.json')?['patch_id'], 'patch-b');
      expect(record('patch_info.json')?['patch_hash'], _hashOf('b'));
      expect(record('installed_patch_identity.json')?['patch_id'], 'patch-b');
      expect(CodePush.status.value,
          startsWith('Patch format is unexpected — not installed.'));
      expect(CodePush.isRestartPending, isTrue);
      expect(launchesCounted(), '0');
    });
  });

  group('at the next launch', () {
    test(
        'the saved patch is loaded, on a count of failed launches that '
        'starts at zero', () async {
      // The patch `a` has been on the device for two launches that did not
      // last, and fails to load in this one.
      installedByAnEarlierRun('a');
      stored('boot_counter').writeAsStringSync('2');
      runtime.turnsDown.add('a');
      publish('b');

      startSession();
      await sessionCheckEndsWith(restartToApply);

      expectSavedForTheNextLaunch('b');
      expect(toldSession, 1);

      restartTheApp();
      startSession();
      await sessionCheckEndsWith(alreadyInstalled);

      expect(runtime.handed, <String>['a', 'b']);
      expect(statuses, contains(CodePush.statusPatchActive));
      expect(onDisk(), 'b');
      expect(record('rolled_back_patch'), isNull);
      expect(failuresReported(), <Object?>['patch-a']);
      // One launch under way, counted from zero: not the third strike.
      expect(launchesCounted(), '1');
      expect(CodePush.isRestartPending, isFalse);
      expect(toldSession, 0);
    });
  });

  group('while a patch is still loading', () {
    /// The check that fetched the patch now loading, and what holds the
    /// runtime's answer to it back.
    late Future<bool> loading;
    late Completer<void> hold;

    /// The patch `a` is downloaded by a check made by hand and handed to
    /// the runtime, which has not answered yet.
    Future<void> patchAIsLoading() async {
      publish('a');
      hold = runtime.holdNext = Completer<void>();
      loading = check();
      await until(() => runtime.handed.isNotEmpty, 'the runtime being asked');
    }

    test(
        'the next patch is saved; when the load then fails, only the patch '
        'that failed is removed and marked', () async {
      await patchAIsLoading();

      publish('b');
      expect(await check(), isTrue);
      expect(runtime.handed, <String>['a']);
      expect(onDisk(), 'b');

      runtime.turnsDown.add('a');
      hold.complete();
      expect(await loading, isFalse);

      expectSavedForTheNextLaunch('b');
      expect(markedAsRolledBack(), 'patch-a');
      expect(record('rolled_back_patch')?['patch_hash'], _hashOf('a'));
      expect(engine.rollbacks, 0,
          reason: 'the engine is not asked to remove a patch that is not '
              'the one that failed');

      restartTheApp();
      startSession();
      await sessionCheckEndsWith(alreadyInstalled);
      expect(runtime.handed, <String>['a', 'b']);
      expect(statuses, contains(CodePush.statusPatchActive));
    });

    test(
        'a container that is no patch is not marked while the load is '
        'still out; when the load then fails, each of the two is reported '
        'once', () async {
      await patchAIsLoading();

      publish('x', bytes: _malformed('x'));
      expect(await check(), isFalse);
      expect(markedAsRolledBack(), isNull);
      expect(failuresReported(), isEmpty);

      runtime.turnsDown.add('a');
      hold.complete();
      expect(await loading, isFalse);
      expect(markedAsRolledBack(), 'patch-a');
      expect(failuresReported(), <Object?>['patch-a']);

      // The load has ended: the container is now turned away for good.
      expect(await check(), isFalse);
      expect(markedAsRolledBack(), 'patch-x');
      expect(failuresReported(), <Object?>['patch-a', 'patch-x']);
      final fetched = model.patchRequests;

      expect(await check(), isFalse);
      expect(model.patchRequests, fetched,
          reason: 'a container that was turned away is not fetched again');
      expect(failuresReported(), <Object?>['patch-a', 'patch-x']);
      expect(runtime.handed, <String>['a']);
    });

    test(
        'the next patch is saved; when the load then succeeds, the first '
        'patch runs and the second awaits its restart', () async {
      await patchAIsLoading();

      publish('b');
      expect(await check(), isTrue);

      runtime.answer = 'from a';
      hold.complete();
      expect(await loading, isTrue);

      expect(runtime.handed, <String>['a']);
      expect(CodePush.moduleResult.value, 'from a');
      expect(onDisk(), 'b');
      expect(record('rolled_back_patch'), isNull);
      expect(model.posts, isEmpty);
      expect(CodePush.isRestartPending, isTrue);
      expect(toldByHand, 1);
    });

    test(
        'a patch that arrives while the installed one is loading at launch '
        'is saved on a clean count of launches', () async {
      installedByAnEarlierRun('a');
      stored('boot_counter').writeAsStringSync('1');
      hold = runtime.holdNext = Completer<void>();
      startSession();
      await until(() => runtime.handed.isNotEmpty, 'the runtime being asked');
      expect(launchesCounted(), '2');

      publish('b');
      expect(await check(), isTrue);

      expect(launchesCounted(), '0');
      expect(onDisk(), 'b');
      expect(CodePush.isRestartPending, isTrue);

      runtime.answer = 'from a';
      hold.complete();
      await sessionCheckEndsWith(alreadyInstalled);
      expect(runtime.handed, <String>['a']);
      expect(CodePush.moduleResult.value, 'from a');
      expect(onDisk(), 'b');
      expect(model.posts, isEmpty);
    });

    test(
        'a launch counted in the meantime is not held against the saved '
        'patch', () async {
      await patchAIsLoading();
      publish('b');
      expect(await check(), isTrue);

      // The first session of this run starts only now, and counts the
      // launch against the patch it finds on disk. It then waits for the
      // load that is still out.
      startSession();
      await until(() => launchesCounted() == '1', 'the launch being counted');

      runtime.turnsDown.add('a');
      hold.complete();
      expect(await loading, isFalse);

      expectSavedForTheNextLaunch('b');
      await sessionCheckEndsWith(alreadyInstalled);
      expectSavedForTheNextLaunch('b');
    });

    test('patches the server gives no id are told apart by their content',
        () async {
      offerWithoutAnId('a');
      hold = runtime.holdNext = Completer<void>();
      loading = check();
      await until(() => runtime.handed.isNotEmpty, 'the runtime being asked');

      offerWithoutAnId('b');
      expect(await check(), isTrue);

      runtime.turnsDown.add('a');
      hold.complete();
      expect(await loading, isFalse);

      expect(runtime.handed, <String>['a']);
      expect(onDisk(), 'b');
      expect(record('patch_info.json')?['patch_hash'], _hashOf('b'));
      expect(record('rolled_back_patch')?['patch_id'], isNull);
      expect(record('rolled_back_patch')?['patch_hash'], _hashOf('a'));
      expect(failuresReported(), <Object?>[null]);
      expect(engine.rollbacks, 0);
    });

    test(
        'the patch that fails is removed all the same when the record on '
        'disk names no patch', () async {
      await patchAIsLoading();
      stored('patch_info.json').writeAsStringSync('{}');

      runtime.turnsDown.add('a');
      hold.complete();
      expect(await loading, isFalse);

      expect(onDisk(), isNull);
      expect(record('patch_info.json'), isNull);
      expect(failuresReported(), <Object?>['patch-a']);
      expect(engine.rollbacks, 1);
    });

    test(
        'a session that is starting does not hand the runtime the patch a '
        'second time', () async {
      // The session finds `a` on disk and asks which engine this is; that
      // answer is held back. Meanwhile a check made by hand fetches `b`,
      // writes it over `a` and hands it to the runtime, which has not
      // answered when the session gets its own answer and reads the disk.
      installedByAnEarlierRun('a');
      publish('b');
      final probe = holdEngineProbe = Completer<void>();
      startSession();
      await until(() => holdEngineProbe == null, 'the session asking');

      hold = runtime.holdNext = Completer<void>();
      loading = check();
      await until(() => runtime.handed.isNotEmpty, 'the runtime being asked');

      probe.complete();
      // Long enough for the session to take its look at the disk. It
      // finds the run's load in use and waits for it: it asks the runtime
      // for nothing, and its own check has not started.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(runtime.handed, <String>['b']);
      expect(statuses, isNot(contains(alreadyInstalled)));

      hold.complete();
      expect(await loading, isTrue);
      await until(
        () => statuses.contains(alreadyInstalled),
        'the session check that follows the load',
      );
      expect(runtime.handed, <String>['b']);
      expect(onDisk(), 'b');
      expect(model.posts, isEmpty);
    });

    test(
        'a patch that was taken off the device while it was loading is '
        'marked all the same when the load fails, and is not taken again',
        () async {
      // The server switches updates off while the installed patch is
      // loading at launch: the patch goes, and its record with it.
      installedByAnEarlierRun('a');
      publish('a');
      hold = runtime.holdNext = Completer<void>();
      startSession();
      await until(() => runtime.handed.isNotEmpty, 'the runtime being asked');
      model.scriptedReplies.add(ModelReply(
        HttpStatus.ok,
        headers: const <String, String>{'content-type': 'application/json'},
        body: utf8.encode(jsonEncode(<String, Object?>{
          'patch_available': false,
          'ota_disabled': true,
        })),
      ));
      expect(await check(), isFalse);
      expect(onDisk(), isNull);
      expect(record('patch_info.json'), isNull);
      expect(record('rolled_back_patch'), isNull);

      // The server offers the patch again; the load fails.
      runtime.turnsDown.add('a');
      hold.complete();
      await sessionCheckEndsWith('Skipping rolled-back patch patch-a');

      expect(markedAsRolledBack(), 'patch-a');
      expect(record('rolled_back_patch')?['patch_hash'], _hashOf('a'));
      expect(model.patchRequests, 0);
      expect(failuresReported(), <Object?>['patch-a']);
      expect(onDisk(), isNull);
      expect(CodePush.isRestartPending, isFalse);
    });

    test('the mark stays with a patch the app rolled back in the meantime',
        () async {
      await patchAIsLoading();
      publish('b');
      expect(await check(), isTrue);
      await CodePush.rollback();
      expect(onDisk(), isNull);
      expect(markedAsRolledBack(), 'patch-b');

      runtime.turnsDown.add('a');
      hold.complete();
      expect(await loading, isFalse);

      // The device keeps one mark. The server offers `b`, and the app
      // asked for `b` to go.
      expect(markedAsRolledBack(), 'patch-b');
      expect(failuresReported(), <Object?>['patch-a']);

      expect(await check(), isFalse);
      expect(CodePush.status.value, 'Skipping rolled-back patch patch-b');
      expect(onDisk(), isNull);
      expect(runtime.handed, <String>['a']);
    });
  });

  group('a patch being written to disk', () {
    test(
        'when a session that starts meanwhile loads the one already there, '
        'is saved for the next launch rather than loaded as well', () async {
      installedByAnEarlierRun('a');
      publish('b');
      final write = holdPatchWrite = Completer<void>();
      final fetching = check();
      await until(() => model.patchRequests == 1, 'the download');
      final episode = CodePush.installSeq;

      startSession();
      await until(
        () => statuses.contains(CodePush.statusPatchActive),
        'the session loading the patch on disk',
      );
      expect(runtime.handed, <String>['a']);
      // The session has counted this launch against the patch it loaded.
      expect(launchesCounted(), '1');

      write.complete();
      expect(await fetching, isTrue);

      expect(CodePush.installSeq, episode + 1);
      expect(runtime.handed, <String>['a']);
      expect(onDisk(), 'b');
      expect(launchesCounted(), '0',
          reason: 'the saved patch starts its first launch on a clean count');
      expect(record('patch_info.json')?['patch_id'], 'patch-b');
      expect(record('rolled_back_patch'), isNull);
      expect(model.posts, isEmpty);
      expect(CodePush.isRestartPending, isTrue);
      expect(CodePush.status.value, restartToApply);
      // The news goes to the session that is running, not to the caller
      // of a check that began before it.
      expect(toldSession, 1);
      expect(toldByHand, 0);
    });

    test(
        'when the session that starts meanwhile fails to load the one '
        'already there, is saved for the next launch all the same', () async {
      installedByAnEarlierRun('a');
      runtime.turnsDown.add('a');
      publish('b');
      final write = holdPatchWrite = Completer<void>();
      final fetching = check();
      await until(() => model.patchRequests == 1, 'the download');

      startSession();
      await until(
        () => statuses.any((status) => status.startsWith('Module error')),
        'the session failing to load the patch on disk',
      );
      expect(markedAsRolledBack(), 'patch-a');
      expect(onDisk(), isNull);

      write.complete();
      expect(await fetching, isTrue);

      expectSavedForTheNextLaunch('b');
      expect(markedAsRolledBack(), 'patch-a');
      expect(CodePush.status.value, restartToApply);
      expect(toldSession, 1);
      expect(toldByHand, 0);
    });
  });

  group('what the app is shown', () {
    testWidgets(
        'CodePushOverlay shows its banner for a patch saved after the '
        'installed one failed to load', (tester) async {
      installedByAnEarlierRun('a');
      runtime.turnsDown.add('a');
      publish('b');

      await tester.pumpWidget(const MediaQuery(
        data: MediaQueryData(),
        child: CodePushOverlay(
          config: CodePushConfig(
            serverUrl: serverUrl,
            appId: 'app',
            releaseVersion: '1.0.0+1',
          ),
          child: Text('app'),
        ),
      ));
      // The update cycle reads and writes real files, which the test
      // clock does not drive: let each finish, then let the cycle take
      // its next step.
      for (var i = 0; i < 400; i++) {
        if (statuses.isNotEmpty && statuses.last == restartToApply) break;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pump();

      expect(runtime.handed, <String>['a']);
      expect(onDisk(), 'b');
      expect(find.text('Update ready. Restart to apply.'), findsOneWidget);

      // Unmounting ends the overlay's session, and its timers with it.
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('what does not use up the one load', () {
    test('a patch turned away before the runtime is asked', () async {
      publish('x', bytes: _malformed('x'));
      expect(await check(), isFalse);
      expect(runtime.handed, isEmpty);
      expect(markedAsRolledBack(), 'patch-x');
      expect(failuresReported(), <Object?>['patch-x']);

      publish('b');
      expect(await check(), isTrue);

      expect(runtime.handed, <String>['b']);
      expect(CodePush.status.value, CodePush.statusPatchActive);
      expect(CodePush.isRestartPending, isFalse);
      expect(toldByHand, 0);
    });

    test(
        'a container that fails the format check is turned away before '
        'anything is written: an installed patch that was not loaded yet '
        'stays where it is, and is the one a session then loads', () async {
      installedByAnEarlierRun('a');
      publish('x', bytes: _malformed('x'));

      // A check made by hand gets in before any session has loaded the
      // installed patch.
      expect(await check(), isFalse);

      expect(runtime.handed, isEmpty);
      expect(onDisk(), 'a');
      expect(record('patch_info.json')?['patch_id'], 'patch-a');
      expect(record('patch_info.json')?['patch_hash'], _hashOf('a'));
      expect(record('installed_patch_identity.json')?['patch_id'], 'patch-a');
      expect(markedAsRolledBack(), 'patch-x');
      expect(failuresReported(), <Object?>['patch-x']);
      expect(CodePush.status.value,
          startsWith('Patch format is unexpected — not installed.'));
      expect(CodePush.isRestartPending, isFalse);
      expect(engine.installs, 0);
      expect(engine.rollbacks, 0);

      startSession();
      await until(
        () => statuses.contains(CodePush.statusPatchActive),
        'the session loading the patch on disk',
      );
      expect(runtime.handed, <String>['a']);
      expect(toldSession, 0);
      expect(toldByHand, 0);
      expect(failuresReported(), <Object?>['patch-x']);
    });

    test('a download that fails, or one that does not match its hash',
        () async {
      publish('a');
      model.downloadStatus = HttpStatus.internalServerError;
      expect(await check(), isFalse);
      expect(CodePush.status.value, 'Download failed (500)');

      model.downloadStatus = HttpStatus.ok;
      model.scriptedReplies.add(ModelReply(
        HttpStatus.ok,
        headers: const <String, String>{'content-type': 'application/json'},
        body: utf8.encode(jsonEncode(<String, Object?>{
          'patch_available': true,
          'patch_id': 'patch-a',
          'patch_hash': 'f' * 64,
          'patch_url': '${model.baseUrl}/patch',
        })),
      ));
      expect(await check(), isFalse);
      expect(CodePush.status.value, 'Patch failed verification');
      expect(runtime.handed, isEmpty);

      expect(await check(), isTrue);

      expect(runtime.handed, <String>['a']);
      expect(CodePush.status.value, CodePush.statusPatchActive);
      expect(CodePush.isRestartPending, isFalse);
    });
  });

  group('what is as it was', () {
    test('a patch that arrives while one is running is saved for a restart',
        () async {
      publish('a');
      runtime.answer = 'from a';
      expect(await check(), isTrue);
      expect(CodePush.status.value, CodePush.statusPatchActive);
      expect(CodePush.moduleResult.value, 'from a');

      publish('b');
      expect(await check(), isTrue);

      expect(runtime.handed, <String>['a']);
      expect(onDisk(), 'b');
      expect(CodePush.status.value, restartToApply);
      expect(CodePush.isRestartPending, isTrue);
      expect(toldByHand, 1);
      expect(model.posts, isEmpty);
    });

    test('a module that is resident counts as the load of the run by itself',
        () async {
      // As a test sets it: a module in place, and no load made in the run.
      CodePush.debugModuleLoadedForTesting = true;
      publish('b');

      expect(await check(), isTrue);

      expect(runtime.handed, isEmpty);
      expect(onDisk(), 'b');
      expect(CodePush.status.value, restartToApply);
      expect(CodePush.isRestartPending, isTrue);
    });

    test(
        'a container that is no patch, offered while a patch is running, '
        'is turned away, and nothing is marked or reported', () async {
      publish('a');
      expect(await check(), isTrue);
      publish('x', bytes: _malformed('x'));

      expect(await check(), isFalse);

      expect(
        CodePush.status.value,
        startsWith('Patch format is unexpected — keeping the current patch'),
      );
      expect(onDisk(), 'a');
      expect(record('rolled_back_patch'), isNull);
      expect(model.posts, isEmpty);
      expect(runtime.handed, <String>['a']);
    });

    test(
        'off iOS a patch is installed through the engine, and the runtime '
        'is handed nothing', () async {
      CodePush.debugForceIosPlatform = false;
      publish('a');

      expect(await check(), isTrue);

      expect(engine.installs, 1);
      expect(runtime.handed, isEmpty);
      expect(stored('patch.bytecode').existsSync(), isFalse);
      expect(CodePush.status.value, restartToApply);
      expect(CodePush.isRestartPending, isTrue);
      expect(toldByHand, 1);
    });
  });
}

/// The first four bytes of every iOS patch payload.
const List<int> _marker = <int>[0x33, 0x43, 0x42, 0x44];

/// A patch container the client accepts: a 16-byte header with the payload
/// offset at bytes 12-15, then the payload — the marker and [tag], which
/// tells one patch from another.
Uint8List _patch(String tag) {
  final payload = <int>[..._marker, ...utf8.encode(tag)];
  final bytes = Uint8List(16 + payload.length);
  ByteData.sublistView(bytes).setUint32(12, 16, Endian.little);
  bytes.setAll(16, payload);
  return bytes;
}

/// Bytes that are no patch container.
Uint8List _malformed(String tag) =>
    Uint8List.fromList(utf8.encode('this is not a patch at all: $tag'));

String _tagOf(Uint8List container) =>
    utf8.decode(container.sublist(16 + _marker.length));

String _hashOf(String tag) => sha256.convert(_patch(tag)).toString();

/// A stand-in for the runtime's load call.
///
/// It loads whatever it is handed unless told otherwise. Like a runtime
/// that has turned a patch down, it can turn down everything it is handed
/// afterwards until the app restarts.
class _Runtime {
  /// The patches it was handed, by tag, in order.
  final List<String> handed = <String>[];

  /// The patches it turns down, and those it answers `false` for.
  final Set<String> turnsDown = <String>{};
  final Set<String> answersFalse = <String>{};

  /// Whether one refusal means a refusal for everything that follows in
  /// the same run of the app.
  bool turnsDownTheRestAfterARefusal = true;
  bool _turnedOneDown = false;

  /// Set to hold back its answer to the next patch it is handed.
  Completer<void>? holdNext;

  /// What a load that works returns.
  Object? answer;

  Future<Object?> load(Uint8List payload) async {
    final tag = utf8.decode(payload.sublist(_marker.length));
    handed.add(tag);
    // One answer is held back, not every answer from then on.
    final hold = holdNext;
    holdNext = null;
    if (hold != null) await hold.future;
    if (_turnedOneDown && turnsDownTheRestAfterARefusal) {
      throw StateError('nothing more is loaded until the app restarts');
    }
    if (turnsDown.contains(tag)) {
      _turnedOneDown = true;
      throw StateError('patch $tag was turned down');
    }
    if (answersFalse.contains(tag)) {
      _turnedOneDown = true;
      return false;
    }
    return answer;
  }

  /// The app was closed and opened again.
  void restarted() {
    _turnedOneDown = false;
    holdNext = null;
  }
}
