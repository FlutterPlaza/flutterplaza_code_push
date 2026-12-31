// The calls under test are deprecated. These tests keep them compiling, and
// doing exactly what they did, for as long as they are there.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const engineChannel = 'flutter/codepush';
  const engineCodec = JSONMethodCodec();
  const pluginChannel = MethodChannel('flutterplaza_code_push');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// What the engine was asked, in order, and what the plugin was.
  late List<String> askedOfEngine;
  late List<String> askedOfPlugin;

  /// Stands in for the engine. [answers] maps a method to its answer; a
  /// method that is not in it gets no answer at all.
  void engineAnswering(Map<String, Object?> answers) {
    messenger.setMockMessageHandler(engineChannel, (ByteData? message) async {
      final call = engineCodec.decodeMethodCall(message);
      askedOfEngine.add(call.method);
      if (!answers.containsKey(call.method)) return null;
      return engineCodec.encodeSuccessEnvelope(answers[call.method]);
    });
  }

  /// What these calls get back on an engine with code push: "no update",
  /// a refusal, and for the other two no answer at all.
  void codePushEngine() => engineAnswering(<String, Object?>{
        'CodePush.checkForUpdate': <String, dynamic>{
          'isUpdateAvailable': false,
        },
        'CodePush.downloadAndApply': false,
      });

  /// An engine without code push: nothing answers on the channel.
  void engineWithoutCodePush() => engineAnswering(const <String, Object?>{});

  setUp(() {
    askedOfEngine = <String>[];
    askedOfPlugin = <String>[];
    messenger.setMockMethodCallHandler(pluginChannel, (call) async {
      askedOfPlugin.add(call.method);
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMessageHandler(engineChannel, null);
    messenger.setMockMethodCallHandler(pluginChannel, null);
  });

  final isMissingPlugin = isA<MissingPluginException>();

  group('each deprecated call says what to use instead', () {
    final source = File('lib/src/code_push.dart').readAsStringSync();

    /// The message of the `@Deprecated` that sits directly on
    /// [declaration], its pieces joined; null when there is none.
    String? deprecationOf(String declaration) {
      expect(declaration.allMatches(source), hasLength(1),
          reason: 'expected exactly one "$declaration"');
      final annotated = RegExp(
        r"@Deprecated\(((?:\s*'[^'\n]*',?)+)\s*\)\s*" +
            RegExp.escape(declaration),
      ).firstMatch(source);
      if (annotated == null) return null;
      return RegExp(r"'([^'\n]*)'")
          .allMatches(annotated.group(1)!)
          .map((piece) => piece.group(1)!)
          .join();
    }

    const useInstead = <String, List<String>>{
      'static Future<UpdateInfo> checkForUpdate()': <String>[
        'CodePush.init',
        'CodePushOverlay',
        'CodePush.checkAndInstall',
      ],
      'static Timer checkForUpdatePeriodically(': <String>[
        'CodePush.init',
        'CodePushOverlay',
      ],
      'static Future<void> downloadAndApply()': <String>[
        'CodePush.init',
        'CodePushOverlay',
        'CodePush.checkAndInstall',
      ],
      'static Future<int> get patchCount': <String>['no replacement'],
      'static Future<int> cleanupOldPatches()': <String>['no replacement'],
    };

    // What each message says the call does. A message that named the
    // right replacement for the wrong reason would still mislead.
    // Each is a statement about the engines available today, not about
    // this package's code, and says so: the call passes on whatever the
    // engine answers.
    const saysItDoes = <String, String>{
      'static Future<UpdateInfo> checkForUpdate()':
          'Does not contact the update server; on current engines it '
              'reports no update.',
      'static Timer checkForUpdatePeriodically(':
          'On current engines its callback is never called: '
              'checkForUpdate reports no update.',
      'static Future<void> downloadAndApply()':
          'On current engines it downloads nothing and throws.',
      'static Future<int> get patchCount':
          'On current engines it never returns a value.',
      'static Future<int> cleanupOldPatches()':
          'On current engines it never returns a value.',
    };

    for (final MapEntry(key: declaration, value: named) in useInstead.entries) {
      test(declaration, () {
        final message = deprecationOf(declaration);
        expect(message, isNotNull, reason: 'not marked @Deprecated');
        expect(message, startsWith(saysItDoes[declaration]!));
        for (final name in named) {
          expect(message, contains(name));
        }
      });
    }

    test(
        'lib/src/code_push.dart carries no other @Deprecated( annotation '
        '(raise this count when one is added on purpose)', () {
      expect(
        '@Deprecated('.allMatches(source),
        hasLength(useInstead.length),
        reason: 'lib/src/code_push.dart has a @Deprecated this test does '
            'not know: add its declaration to useInstead and saysItDoes',
      );
    });

    test('the README lists each of them under "Deprecated calls"', () {
      final readme = File('README.md').readAsStringSync();
      final start = readme.indexOf('### Deprecated calls');
      expect(start, isNot(-1));
      final end = readme.indexOf('\n## ', start);
      final section = readme.substring(start, end == -1 ? readme.length : end);
      expect(section, contains('| Call | What it does on current engines |'));
      // Each row in full: the call, what it does today, what to use.
      const orCheck = '`CodePush.init`, `CodePushOverlay`, or '
          '`CodePush.checkAndInstall()`';
      const rows = <String, (String, String)>{
        'CodePush.checkForUpdate()': (
          'Reports no update: it does not contact the update server. '
              'Throws on an engine without code push.',
          orCheck,
        ),
        'CodePush.checkForUpdatePeriodically()': (
          'Never calls its callback: it is built on `checkForUpdate()`.',
          '`CodePush.init` (its `interval`) or `CodePushOverlay`',
        ),
        'CodePush.downloadAndApply()': (
          'Throws: it does not download a patch.',
          orCheck,
        ),
        'CodePush.patchCount': (
          'Never returns a value: it throws.',
          'No replacement',
        ),
        'CodePush.cleanupOldPatches()': (
          'Never returns a value: it throws.',
          'No replacement',
        ),
      };
      for (final MapEntry(key: call, value: (does, instead)) in rows.entries) {
        expect(section, contains('| `$call` | $does | $instead |\n'));
      }
    });
  });

  group('on a code-push engine', () {
    setUp(codePushEngine);

    test(
        'checkForUpdate reports no update, having asked the engine and '
        'nothing else', () async {
      final info = await CodePush.checkForUpdate();

      expect(info.isUpdateAvailable, isFalse);
      expect(info.patchVersion, isNull);
      expect(info.downloadSize, isNull);
      expect(askedOfEngine, <String>['CodePush.checkForUpdate']);
      expect(askedOfPlugin, isEmpty);
    });

    testWidgets(
        'checkForUpdatePeriodically asks at every interval, never calls '
        'back, and stops when its timer is cancelled', (tester) async {
      var callbacks = 0;
      final timer = CodePush.checkForUpdatePeriodically(
        interval: const Duration(minutes: 1),
        onUpdateAvailable: (_) => callbacks++,
      );
      expect(askedOfEngine, isEmpty,
          reason: 'the first check is one '
              'interval away');

      await tester.pump(const Duration(minutes: 3));
      await tester.pump();
      expect(askedOfEngine, List<String>.filled(3, 'CodePush.checkForUpdate'));
      expect(callbacks, 0);

      timer.cancel();
      await tester.pump(const Duration(minutes: 3));
      expect(askedOfEngine, hasLength(3));
      expect(askedOfPlugin, isEmpty);
    });

    test('downloadAndApply throws, having asked the engine and nothing else',
        () async {
      await expectLater(
        CodePush.downloadAndApply(),
        throwsA(isA<CodePushException>().having(
          (e) => e.message,
          'message',
          'Failed to download and apply patch.',
        )),
      );
      expect(askedOfEngine, <String>['CodePush.downloadAndApply']);
      expect(askedOfPlugin, isEmpty);
    });

    test('patchCount throws: the call gets no answer', () async {
      await expectLater(CodePush.patchCount, throwsA(isMissingPlugin));
      expect(askedOfEngine, <String>['CodePush.getPatchCount']);
    });

    test('cleanupOldPatches throws: the call gets no answer', () async {
      await expectLater(CodePush.cleanupOldPatches(), throwsA(isMissingPlugin));
      expect(askedOfEngine, <String>['CodePush.cleanupOldPatches']);
    });
  });

  group('on an engine without code push', () {
    setUp(engineWithoutCodePush);

    test('checkForUpdate throws a CodePushException that says why', () async {
      await expectLater(
        CodePush.checkForUpdate(),
        throwsA(isA<CodePushException>().having(
          (e) => e.message,
          'message',
          allOf(
            startsWith('Update check failed: '),
            contains('MissingPluginException'),
          ),
        )),
      );
      expect(askedOfEngine, <String>['CodePush.checkForUpdate']);
    });

    testWidgets(
        'checkForUpdatePeriodically keeps asking, calls back for nothing '
        'and lets no error out', (tester) async {
      var callbacks = 0;
      final timer = CodePush.checkForUpdatePeriodically(
        interval: const Duration(minutes: 1),
        onUpdateAvailable: (_) => callbacks++,
      );

      await tester.pump(const Duration(minutes: 2));
      await tester.pump();
      expect(askedOfEngine, List<String>.filled(2, 'CodePush.checkForUpdate'));
      expect(callbacks, 0);
      expect(timer.isActive, isTrue);
      timer.cancel();
    });

    test('downloadAndApply, patchCount and cleanupOldPatches throw', () async {
      await expectLater(CodePush.downloadAndApply(), throwsA(isMissingPlugin));
      await expectLater(CodePush.patchCount, throwsA(isMissingPlugin));
      await expectLater(CodePush.cleanupOldPatches(), throwsA(isMissingPlugin));
      expect(askedOfEngine, <String>[
        'CodePush.downloadAndApply',
        'CodePush.getPatchCount',
        'CodePush.cleanupOldPatches',
      ]);
    });
  });
}
