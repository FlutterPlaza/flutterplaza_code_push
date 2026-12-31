import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterplaza_code_push/flutterplaza_code_push.dart';

// The iOS plugin ships a privacy manifest. These tests keep it present,
// well-formed, delivered by the podspec, and in step with the code:
//
// * the required-reason API categories it declares are the ones the native
//   sources use, each with the reason pinned below;
// * the data types it declares are pinned below, next to the two lists they
//   are derived from: the query parameters an update check may send and the
//   fields a diagnostic report may carry.
//
// The pinned lists are the point. A change to what the SDK sends, or to what
// the manifest declares, fails a test here, and that is the prompt to decide
// whether the manifest and the "iOS privacy manifest" section of the README
// still describe the SDK. App developers copy that disclosure into their own
// App Store privacy details.
//
// The scans of the sources read text, not syntax. They are guards, not proofs.

const _manifestPath = 'ios/Resources/PrivacyInfo.xcprivacy';
const _podspecPath = 'ios/flutterplaza_code_push.podspec';
const _bundleName = 'flutterplaza_code_push_privacy';

/// Directories that can hold native Apple sources for this plugin.
const _nativeSourceDirs = ['ios', 'macos', 'darwin'];
const _nativeSourceExtensions = [
  '.m',
  '.mm',
  '.h',
  '.swift',
  '.c',
  '.cc',
  '.cpp',
];

/// Apple's required-reason API categories and the symbols that put a source
/// file in each. Deliberately a little wider than Apple's own list (the
/// Objective-C spellings of the Swift keys, for example): a false alarm costs
/// one look at the code, a miss costs an App Store warning.
///
/// The `getattrlist` family can also read disk space. It is listed under file
/// timestamps only, so a use of it always fails the test and gets looked at.
final _requiredReasonApis = <String, RegExp>{
  'NSPrivacyAccessedAPICategoryFileTimestamp': RegExp(
    r'\b(fileModificationDate|fileCreationDate|NSFileModificationDate|'
    r'NSFileCreationDate|NSURLContentModificationDateKey|'
    r'NSURLCreationDateKey|contentModificationDateKey|creationDateKey|'
    r'contentModificationDate|modificationDate|creationDate|getattrlist|'
    r'getattrlistbulk|fgetattrlist|getattrlistat|stat|fstat|lstat|fstatat)\b',
  ),
  'NSPrivacyAccessedAPICategorySystemBootTime': RegExp(
    r'\b(systemUptime|mach_absolute_time)\b',
  ),
  'NSPrivacyAccessedAPICategoryDiskSpace': RegExp(
    r'\b(NSURLVolume(Available|Total)Capacity\w*|'
    r'volume(Available|Total)Capacity\w*|NSFileSystemFreeSize|'
    r'NSFileSystemSize|systemFreeSize|systemSize|statfs|statvfs|fstatfs|'
    r'fstatvfs|attributesOfFileSystemForPath|attributesOfFileSystem)\b',
  ),
  'NSPrivacyAccessedAPICategoryActiveKeyboards': RegExp(
    r'\bactiveInputModes\b',
  ),
  'NSPrivacyAccessedAPICategoryUserDefaults': RegExp(
    r'\b(NSUserDefaults|UserDefaults)\b',
  ),
};

/// The reasons the manifest declares, per category.
///
/// `C617.1`: the timestamps read are those of files inside the app's own
/// containers — two in the app bundle, one in its Documents directory.
const _declaredApiReasons = <String, List<String>>{
  'NSPrivacyAccessedAPICategoryFileTimestamp': ['C617.1'],
};

/// The data the manifest says the SDK collects: type → purposes. Every entry
/// is declared as not linked to the user and not used for tracking.
const _declaredDataTypes = <String, List<String>>{
  // The random per-install identifier an update check sends (`device_hash`).
  'NSPrivacyCollectedDataTypeDeviceID': [
    'NSPrivacyCollectedDataTypePurposeAppFunctionality',
    'NSPrivacyCollectedDataTypePurposeAnalytics',
  ],
  // The diagnostic reports about patches.
  'NSPrivacyCollectedDataTypeOtherDiagnosticData': [
    'NSPrivacyCollectedDataTypePurposeAppFunctionality',
  ],
};

/// Every query parameter an update check may send.
const _updateCheckParameters = {
  'app_id',
  'version',
  'platform',
  'channel',
  'baseline_hash',
  'baseline_id',
  'device_hash',
};

/// The parameters an update check sends on every platform.
const _updateCheckCoreParameters = {
  'app_id',
  'version',
  'platform',
  'channel',
  'device_hash',
};

/// Every field a diagnostic report may carry, over all kinds of report. The
/// per-install identifier is not among them.
const _reportFields = {
  'app_id',
  'platform',
  'kind',
  'reason',
  'patch_id',
  'expected_engine_fingerprint',
  'actual_engine_fingerprint',
  'patch_version',
  'boot_count',
  'rolled_back_at',
  'success',
  'error_message',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  group('iOS privacy manifest', () {
    late Map<String, Object?> manifest;

    setUpAll(() {
      final file = File(_manifestPath);
      expect(
        file.existsSync(),
        isTrue,
        reason: '$_manifestPath is missing',
      );
      final root = _PlistParser(file.readAsStringSync()).parseDocument();
      expect(root, isA<Map<String, Object?>>());
      manifest = root! as Map<String, Object?>;
    });

    test('is a well-formed property list with the four top-level keys', () {
      expect(manifest.keys.toSet(), {
        'NSPrivacyTracking',
        'NSPrivacyTrackingDomains',
        'NSPrivacyCollectedDataTypes',
        'NSPrivacyAccessedAPITypes',
      });
      expect(manifest['NSPrivacyTracking'], isA<bool>());
      expect(manifest['NSPrivacyTrackingDomains'], isA<List<Object?>>());
      expect(manifest['NSPrivacyCollectedDataTypes'], isA<List<Object?>>());
      expect(manifest['NSPrivacyAccessedAPITypes'], isA<List<Object?>>());

      // Apple's own linter, where it exists.
      if (Platform.isMacOS) {
        final lint = Process.runSync('plutil', ['-lint', _manifestPath]);
        expect(lint.exitCode, 0, reason: '${lint.stdout}${lint.stderr}');
      }
    });

    test('declares no tracking', () {
      expect(manifest['NSPrivacyTracking'], isFalse);
      expect(manifest['NSPrivacyTrackingDomains'], isEmpty);
      for (final entry in _dataTypeEntries(manifest)) {
        expect(
          entry['NSPrivacyCollectedDataTypeTracking'],
          isFalse,
          reason: '${entry['NSPrivacyCollectedDataType']}',
        );
      }
    });

    test('is delivered by the podspec as a resource bundle', () {
      final podspec = File(_podspecPath).readAsStringSync();
      final bundled = _bundledManifestPath(podspec);
      expect(
        bundled,
        isNotNull,
        reason: 'the podspec has no active resource_bundles entry for '
            '$_bundleName',
      );
      // The podspec's paths are relative to its own directory.
      expect('${File(_podspecPath).parent.path}/$bundled', _manifestPath);

      // The manifest must not also be swept up as a source file.
      final sources = RegExp(
        '''s\\.source_files\\s*=\\s*$_quote([^'"]+)$_quote''',
      ).firstMatch(_stripRubyComments(podspec));
      expect(sources, isNotNull);
      final sourceRoot = sources!.group(1)!.split('/').first;
      expect(bundled!.startsWith('$sourceRoot/'), isFalse);
    });

    test(
        'declares the required-reason categories the native sources use, '
        'with the pinned reasons', () {
      final used = <String, List<String>>{};
      for (final file in _nativeSources()) {
        final code = _stripComments(file.readAsStringSync());
        _requiredReasonApis.forEach((category, pattern) {
          if (pattern.hasMatch(code)) {
            used.putIfAbsent(category, () => []).add(file.path);
          }
        });
      }

      final declared = <String, List<String>>{};
      for (final raw in manifest['NSPrivacyAccessedAPITypes']! as List) {
        final entry = raw! as Map<String, Object?>;
        expect(entry.keys.toSet(), {
          'NSPrivacyAccessedAPIType',
          'NSPrivacyAccessedAPITypeReasons',
        });
        final category = entry['NSPrivacyAccessedAPIType']! as String;
        expect(
          declared.containsKey(category),
          isFalse,
          reason: '$category is declared twice',
        );
        declared[category] =
            (entry['NSPrivacyAccessedAPITypeReasons']! as List).cast<String>();
      }

      expect(
        declared.keys.toSet(),
        used.keys.toSet(),
        reason: 'used by: $used',
      );
      expect(declared, _declaredApiReasons);
    });

    test('declares the pinned data types, none of them linked', () {
      final declared = <String, List<String>>{};
      for (final entry in _dataTypeEntries(manifest)) {
        expect(entry.keys.toSet(), {
          'NSPrivacyCollectedDataType',
          'NSPrivacyCollectedDataTypeLinked',
          'NSPrivacyCollectedDataTypeTracking',
          'NSPrivacyCollectedDataTypePurposes',
        });
        final type = entry['NSPrivacyCollectedDataType']! as String;
        expect(
          declared.containsKey(type),
          isFalse,
          reason: '$type is declared twice',
        );
        expect(entry['NSPrivacyCollectedDataTypeLinked'], isFalse);
        declared[type] = (entry['NSPrivacyCollectedDataTypePurposes']! as List)
            .cast<String>();
      }
      expect(declared, _declaredDataTypes);

      // Each entry answers one of the pinned lists of what the SDK sends. If
      // the identifier or the reports go away, so should the entry.
      expect(
        declared.containsKey('NSPrivacyCollectedDataTypeDeviceID'),
        _updateCheckParameters.contains('device_hash'),
      );
      expect(
        declared.containsKey('NSPrivacyCollectedDataTypeOtherDiagnosticData'),
        _reportFields.isNotEmpty,
      );
      // "Not linked" leans on the reports not naming the installation.
      expect(_reportFields, isNot(contains('device_hash')));
    });
  });

  group('what the SDK sends', () {
    const engineChannel = MethodChannel('flutter/codepush', JSONMethodCodec());

    test('an update check sends only the pinned query parameters', () async {
      final patchDir = Directory.systemTemp.createTempSync('privacy_manifest');
      final requests = <Uri>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      CodePush.debugResetBaselineHashCache();
      messenger.setMockMethodCallHandler(engineChannel, (call) async {
        if (call.method == 'CodePush.getPatchDir') return patchDir.path;
        if (call.method == 'CodePush.getEngineAbi') return 'abi';
        return null;
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) {
        requests.add(request.uri);
        request.response.statusCode = HttpStatus.noContent;
        request.response.close();
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(engineChannel, null);
        CodePush.debugResetBaselineHashCache();
        await server.close(force: true);
        patchDir.deleteSync(recursive: true);
      });

      await CodePush.checkAndInstall(
        serverUrl: 'http://127.0.0.1:${server.port}',
        appId: 'app',
        releaseVersion: '1.0.0+1',
      );

      final checks =
          requests.where((uri) => uri.path == '/api/v1/updates').toList();
      expect(checks, isNotEmpty, reason: 'no update check reached the server');
      final sent = {for (final uri in requests) ...uri.queryParameters.keys};
      expect(
        sent.difference(_updateCheckParameters),
        isEmpty,
        reason: 'a request carries a query parameter the privacy manifest '
            'was not written for',
      );
      expect(
        checks.first.queryParameters.keys,
        containsAll(_updateCheckCoreParameters),
      );
    });

    test('the library spells no query parameter outside the pinned list', () {
      // Catches a parameter that only some platforms send, which the request
      // above cannot see from a test host.
      final code = _librarySource();
      final spelled = <String>{
        for (final match
            in RegExp(r'[?&]([A-Za-z_]\w*)=(?!=)').allMatches(code))
          match.group(1)!,
        for (final match in _queryParametersMap.allMatches(code))
          ...?_stringKeysOfMapLiteral(code, match.end - 1),
      };
      expect(
        spelled.difference(_updateCheckParameters),
        isEmpty,
        reason: 'the library builds a query parameter the privacy manifest '
            'was not written for',
      );
    });

    test('diagnostic reports carry exactly the pinned fields', () {
      // Every report names the app, so the reports are the map literals with
      // an `app_id` key — other than a map of query parameters, which is the
      // update check.
      final code = _librarySource();
      final queryMaps = {
        for (final match in _queryParametersMap.allMatches(code)) match.end - 1,
      };
      final fields = <String>{};
      var reports = 0;
      for (final match
          in RegExp('${_quote}app_id$_quote\\s*:').allMatches(code)) {
        final open = _enclosingBrace(code, match.start);
        if (queryMaps.contains(open)) continue;
        final keys = _stringKeysOfMapLiteral(code, open);
        expect(keys, isNotNull, reason: 'unreadable report payload');
        fields.addAll(keys!);
        reports++;
      }
      expect(reports, greaterThan(0), reason: 'found no report payload');
      expect(
        fields,
        _reportFields,
        reason: 'the fields the reports carry changed: check them against '
            'the privacy manifest',
      );
    });
  });

  group('required-reason API scanner', () {
    Set<String> categories(String source) {
      final code = _stripComments(source);
      return {
        for (final entry in _requiredReasonApis.entries)
          if (entry.value.hasMatch(code)) entry.key,
      };
    }

    test('sees a use in code', () {
      expect(
        categories(
          'NSDate *d = [[fm attributesOfItemAtPath:p error:nil] '
          'fileModificationDate];',
        ),
        {'NSPrivacyAccessedAPICategoryFileTimestamp'},
      );
      expect(categories('struct stat st; stat(path, &st);'), {
        'NSPrivacyAccessedAPICategoryFileTimestamp',
      });
      expect(categories('let t = ProcessInfo.processInfo.systemUptime'), {
        'NSPrivacyAccessedAPICategorySystemBootTime',
      });
      expect(
        categories('[fm attributesOfFileSystemForPath:p error:nil]'),
        {'NSPrivacyAccessedAPICategoryDiskSpace'},
      );
      expect(categories('UITextInputMode.activeInputModes'), {
        'NSPrivacyAccessedAPICategoryActiveKeyboards',
      });
      expect(categories('[NSUserDefaults standardUserDefaults]'), {
        'NSPrivacyAccessedAPICategoryUserDefaults',
      });
    });

    test('ignores comments, but not string literals', () {
      expect(
        categories('// compares the mtime, via stat(), of two files\n'),
        isEmpty,
      );
      expect(categories('/* NSUserDefaults is not\n used here */'), isEmpty);
      expect(
        categories('NSString *u = @"https://example.com"; // stat'),
        isEmpty,
      );
      expect(categories('NSSelectorFromString(@"systemUptime")'), {
        'NSPrivacyAccessedAPICategorySystemBootTime',
      });
    });

    test('a comment marker inside a literal does not hide the code after it',
        () {
      expect(
        categories('NSString *u = @"https://example.com"; stat(p, &st);'),
        {'NSPrivacyAccessedAPICategoryFileTimestamp'},
      );
      // A quote as a character literal must not open a string.
      expect(
        categories(
          "char q = '\"'; NSString *u = @\"https://example.com\"; "
          'stat(p, &st);',
        ),
        {'NSPrivacyAccessedAPICategoryFileTimestamp'},
      );
      expect(
        categories('let s = """\nhttps://example.com\n"""; stat(p, &st)'),
        {'NSPrivacyAccessedAPICategoryFileTimestamp'},
      );
    });

    test('does not match look-alike identifiers', () {
      expect(
        categories('int status = 0; [self restate]; statistics();'),
        isEmpty,
      );
      expect(categories('self.lastUpdatedDate = date;'), isEmpty);
    });
  });

  group('podspec reader', () {
    const stanza = "  s.resource_bundles = {\n"
        "    'flutterplaza_code_push_privacy' => "
        "['Resources/PrivacyInfo.xcprivacy']\n"
        "  }\n";
    const oneLine = "s.resource_bundles = {'flutterplaza_code_push_privacy' "
        "=> ['Resources/PrivacyInfo.xcprivacy']}";

    test('finds an active entry', () {
      expect(_bundledManifestPath(stanza), 'Resources/PrivacyInfo.xcprivacy');
      expect(_bundledManifestPath(oneLine), 'Resources/PrivacyInfo.xcprivacy');
      expect(
        _bundledManifestPath('  $oneLine # privacy manifest\n'),
        'Resources/PrivacyInfo.xcprivacy',
      );
      // A `#` inside a quoted string is not a comment.
      expect(
        _bundledManifestPath("s.summary = 'Updates #1'\n$stanza"),
        'Resources/PrivacyInfo.xcprivacy',
      );
      expect(
        _bundledManifestPath(oneLine.replaceAll("'", '"')),
        'Resources/PrivacyInfo.xcprivacy',
      );
    });

    test('ignores a commented-out entry', () {
      // The stanza, commented out line by line.
      expect(
        _bundledManifestPath(
          stanza.split('\n').map((line) => '# $line').join('\n'),
        ),
        isNull,
      );
      // The disabled line of the stock plugin template.
      expect(_bundledManifestPath('  # $oneLine\n'), isNull);
      expect(_bundledManifestPath("s.summary = 'x' # $oneLine\n"), isNull);
    });

    test('ignores other bundles', () {
      expect(
        _bundledManifestPath(
          "s.resource_bundles = {'other' => ['Resources/Other.txt']}",
        ),
        isNull,
      );
      expect(_bundledManifestPath("s.source_files = 'Classes/**/*'"), isNull);
    });
  });

  group('map-literal reader', () {
    test('reads the keys that start an entry, not the values', () {
      const code = "{'a': x, if (y != null) 'b': y, 'c': z ? 'no' : 'nope', "
          "'d': m['e'] ?? 'f', if (q) 'g': 1 else 'h': 2, 'i': {'j': 1}, "
          '"k": [1, 2]} trailing';
      expect(
        _stringKeysOfMapLiteral(code, 0),
        {'a', 'b', 'c', 'd', 'g', 'h', 'i', 'k'},
      );
      expect(_enclosingBrace(code, code.indexOf("'j'")), code.indexOf("{'j'"));
      expect(_enclosingBrace(code, code.indexOf("'d'")), 0);
    });

    test('gives up on a literal that does not close', () {
      expect(_stringKeysOfMapLiteral("{'a': 1, 'b': (2", 0), isNull);
      expect(_stringKeysOfMapLiteral("'a': 1}", -1), isNull);
      expect(_enclosingBrace("'a': 1}", 0), -1);
    });
  });

  group('property-list parser', () {
    Object? parse(String body) => _PlistParser(
          '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">'
          '$body</plist>',
        ).parseDocument();

    test('reads the shapes a privacy manifest uses', () {
      expect(
        parse(
          '<dict><key>a</key><false/><key>b</key><array/>'
          '<key>c</key><array><string>x &amp; y</string></array></dict>',
        ),
        {
          'a': false,
          'b': <Object?>[],
          'c': ['x & y'],
        },
      );
    });

    test('rejects a malformed document', () {
      expect(() => parse('<dict><key>a</key></dict>'), throwsFormatException);
      expect(() => parse('<dict><key>a</key><false/>'), throwsFormatException);
      expect(
        () => parse('<dict><key>a</key><true/><key>a</key><true/></dict>'),
        throwsFormatException,
      );
      expect(() => parse('<array><oops/></array>'), throwsFormatException);
      expect(
        () => _PlistParser('<dict/>').parseDocument(),
        throwsFormatException,
      );
    });
  });
}

/// The start of a `queryParameters: {` argument, up to and including the
/// brace.
final _queryParametersMap = RegExp(
  r'queryParameters\s*:\s*(?:<[^>{]*>\s*)?\{',
);

/// A quote character, single or double, as a regular expression.
const _quote = '''['"]''';

List<Map<String, Object?>> _dataTypeEntries(Map<String, Object?> manifest) => [
      for (final raw in manifest['NSPrivacyCollectedDataTypes']! as List)
        raw! as Map<String, Object?>,
    ];

List<File> _nativeSources() => [
      for (final dir in _nativeSourceDirs)
        if (Directory(dir).existsSync())
          for (final entity in Directory(dir).listSync(recursive: true))
            if (entity is File &&
                _nativeSourceExtensions.any(entity.path.endsWith))
              entity,
    ];

/// The library's Dart sources as one string, without comments.
String _librarySource() => [
      for (final entity in Directory('lib').listSync(recursive: true))
        if (entity is File && entity.path.endsWith('.dart'))
          _stripComments(entity.readAsStringSync()),
    ].join('\n');

/// [source] without its `//` and `/* */` comments. String and character
/// literals are kept, so a symbol that is only mentioned in prose does not
/// count as a use and one inside a literal does.
///
/// The lexing is approximate: quotes nested inside a string interpolation, for
/// one, are not followed. A scan built on this is a guard, not a proof.
String _stripComments(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    final c = source[i];
    if (c == '"' || c == "'") {
      final end = _endOfStringLiteral(source, i);
      out.write(source.substring(i, end));
      i = end;
    } else if (source.startsWith('//', i)) {
      final newline = source.indexOf('\n', i);
      i = newline < 0 ? source.length : newline;
    } else if (source.startsWith('/*', i)) {
      final end = source.indexOf('*/', i + 2);
      i = end < 0 ? source.length : end + 2;
      out.write(' ');
    } else {
      out.write(c);
      i++;
    }
  }
  return out.toString();
}

/// The index just past the string or character literal that opens at [start].
/// A triple-quoted literal may span lines; any other ends at its closing quote
/// or at the end of the line, whichever comes first.
int _endOfStringLiteral(String source, int start) {
  final quote = source[start];
  final triple = quote * 3;
  if (source.startsWith(triple, start)) {
    final end = source.indexOf(triple, start + 3);
    return end < 0 ? source.length : end + 3;
  }
  var i = start + 1;
  while (i < source.length && source[i] != quote && source[i] != '\n') {
    if (source[i] == r'\') i++;
    i++;
  }
  return i < source.length ? i + 1 : source.length;
}

/// The index of the `{` that encloses position [from] in [code], or -1.
int _enclosingBrace(String code, int from) {
  var depth = 0;
  for (var i = from - 1; i >= 0; i--) {
    if (code[i] == '}') {
      depth++;
    } else if (code[i] == '{') {
      if (depth == 0) return i;
      depth--;
    }
  }
  return -1;
}

/// The string-literal keys of the map literal whose `{` is at [open], or null
/// when there is no brace there or it never closes.
///
/// A key is a quoted word followed by `:` at the start of an entry: after the
/// `{`, a `,`, the `)` of a collection-`if`, or an `else`. That leaves out a
/// quoted word followed by `:` inside a conditional expression.
Set<String>? _stringKeysOfMapLiteral(String code, int open) {
  if (open < 0 || open >= code.length || code[open] != '{') return null;
  const entryStarts = {'{', ',', ')', 'else'};
  final keys = <String>{};
  var depth = 0;
  var previous = '';
  var i = open;
  while (i < code.length) {
    final c = code[i];
    if (c == '"' || c == "'") {
      final end = _endOfStringLiteral(code, i);
      if (depth == 1) {
        final word = RegExp(r'''^['"](\w+)['"]$''')
            .firstMatch(code.substring(i, end))
            ?.group(1);
        if (word != null &&
            entryStarts.contains(previous) &&
            RegExp(r'\s*:').matchAsPrefix(code, end) != null) {
          keys.add(word);
        }
        previous = 'literal';
      }
      i = end;
    } else if (c == '{' || c == '[' || c == '(') {
      depth++;
      if (depth == 1) previous = '{';
      i++;
    } else if (c == '}' || c == ']' || c == ')') {
      depth--;
      if (depth == 0) return keys;
      if (depth == 1) previous = c;
      i++;
    } else if (depth == 1 &&
        RegExp(r'else\b').matchAsPrefix(code, i) != null &&
        (i == 0 || !RegExp(r'\w').hasMatch(code[i - 1]))) {
      previous = 'else';
      i += 4;
    } else {
      if (depth == 1 && c.trim().isNotEmpty) previous = c;
      i++;
    }
  }
  return null;
}

/// [podspec] without its Ruby comments: whole-line comments, and whatever
/// follows a `#` that is not inside a quoted string.
String _stripRubyComments(String podspec) => podspec.split('\n').map((line) {
      String? quote;
      for (var i = 0; i < line.length; i++) {
        final c = line[i];
        if (quote != null) {
          if (c == r'\') {
            i++;
          } else if (c == quote) {
            quote = null;
          }
        } else if (c == '"' || c == "'") {
          quote = c;
        } else if (c == '#') {
          return line.substring(0, i);
        }
      }
      return line;
    }).join('\n');

/// The path the podspec delivers in the privacy bundle, or null when no
/// active — uncommented — `resource_bundles` entry names that bundle.
String? _bundledManifestPath(String podspec) {
  final active = _stripRubyComments(podspec);
  final entry = RegExp(
    '$_quote${RegExp.escape(_bundleName)}$_quote'
    '\\s*=>\\s*\\[?\\s*$_quote([^\'"]+)$_quote',
  );
  for (final bundles
      in RegExp(r's\.resource_bundles?\s*=\s*\{([^}]*)\}').allMatches(active)) {
    final match = entry.firstMatch(bundles.group(1)!);
    if (match != null) return match.group(1);
  }
  return null;
}

/// A parser for the subset of XML property lists a privacy manifest uses:
/// `dict`, `array`, `string`, `true` and `false`. Anything else is a
/// [FormatException], which is what "malformed" means to these tests.
class _PlistParser {
  _PlistParser(String source)
      : _lexemes = RegExp(r'<[^>]+>|[^<]+')
            .allMatches(
              source
                  .replaceAll(RegExp(r'<\?xml[^>]*\?>'), '')
                  .replaceAll(RegExp(r'<!DOCTYPE[^>]*>'), '')
                  .replaceAll(RegExp(r'<!--[\s\S]*?-->'), ''),
            )
            .map((m) => m.group(0)!)
            .where((t) => t.trim().isNotEmpty)
            .toList();

  final List<String> _lexemes;
  int _i = 0;

  Object? parseDocument() {
    if (!RegExp(r'^<plist(\s[^>]*)?>$').hasMatch(_next())) {
      throw const FormatException('expected <plist>');
    }
    final value = _value();
    _expect('</plist>');
    if (_i != _lexemes.length) {
      throw const FormatException('content after </plist>');
    }
    return value;
  }

  String _peek() {
    if (_i >= _lexemes.length) {
      throw const FormatException('unexpected end of document');
    }
    return _lexemes[_i];
  }

  String _next() {
    final lexeme = _peek();
    _i++;
    return lexeme;
  }

  void _expect(String lexeme) {
    final actual = _next();
    if (actual != lexeme) {
      throw FormatException('expected $lexeme, found $actual');
    }
  }

  /// The text of `<tag>text</tag>`; the opening tag is already consumed.
  String _text(String tag) {
    var text = '';
    if (_peek() != '</$tag>') {
      text = _next();
      if (text.startsWith('<')) {
        throw FormatException('expected text in <$tag>, found $text');
      }
    }
    _expect('</$tag>');
    return text
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&amp;', '&');
  }

  Object? _value() {
    final lexeme = _next();
    switch (lexeme) {
      case '<true/>':
        return true;
      case '<false/>':
        return false;
      case '<array/>':
        return <Object?>[];
      case '<dict/>':
        return <String, Object?>{};
      case '<string/>':
        return '';
      case '<string>':
        return _text('string');
      case '<array>':
        final list = <Object?>[];
        while (_peek() != '</array>') {
          list.add(_value());
        }
        _next();
        return list;
      case '<dict>':
        final map = <String, Object?>{};
        while (_peek() != '</dict>') {
          _expect('<key>');
          final key = _text('key');
          if (map.containsKey(key)) {
            throw FormatException('duplicate key $key');
          }
          if (_peek() == '</dict>') {
            throw FormatException('key $key has no value');
          }
          map[key] = _value();
        }
        _next();
        return map;
    }
    throw FormatException('unexpected $lexeme');
  }
}
