import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// The iOS plugin ships a privacy manifest. These tests keep it present,
// well-formed, delivered by the podspec, and in step with the code:
//
// * every required-reason API category the native sources use is declared,
//   and nothing else is;
// * the data the Dart side sends is declared.
//
// Changing what the manifest declares is a change to a disclosure that app
// developers copy into their own App Store privacy details. Update the "iOS
// privacy manifest" section of the README in the same change.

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

/// The data the manifest says the SDK collects: type → purposes. Every entry
/// is declared as not linked to the user and not used for tracking.
const _declaredDataTypes = <String, List<String>>{
  // The random per-install identifier sent with an update check.
  'NSPrivacyCollectedDataTypeDeviceID': [
    'NSPrivacyCollectedDataTypePurposeAppFunctionality',
    'NSPrivacyCollectedDataTypePurposeAnalytics',
  ],
  // The diagnostic reports about patches.
  'NSPrivacyCollectedDataTypeOtherDiagnosticData': [
    'NSPrivacyCollectedDataTypePurposeAppFunctionality',
  ],
};

void main() {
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
      final bundles = RegExp(
        r's\.resource_bundles\s*=\s*\{([^}]*)\}',
      ).firstMatch(podspec);
      expect(bundles, isNotNull, reason: 'podspec has no resource_bundles');
      final entry = RegExp(
        "'${RegExp.escape(_bundleName)}'\\s*=>\\s*\\[\\s*'([^']+)'\\s*\\]",
      ).firstMatch(bundles!.group(1)!);
      expect(
        entry,
        isNotNull,
        reason: 'resource_bundles has no $_bundleName entry',
      );
      // The podspec's paths are relative to its own directory.
      final podspecDir = File(_podspecPath).parent.path;
      expect('$podspecDir/${entry!.group(1)}', _manifestPath);

      // The manifest must not also be swept up as a source file.
      final sources = RegExp(
        r"s\.source_files\s*=\s*'([^']+)'",
      ).firstMatch(podspec);
      expect(sources, isNotNull);
      final sourceRoot = sources!.group(1)!.split('/').first;
      expect(entry.group(1)!.startsWith('$sourceRoot/'), isFalse);
    });

    test(
        'declares exactly the required-reason categories the native '
        'sources use', () {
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
        final reasons =
            (entry['NSPrivacyAccessedAPITypeReasons']! as List).cast<String>();
        expect(
          declared.containsKey(category),
          isFalse,
          reason: '$category is declared twice',
        );
        declared[category] = reasons;
      }

      expect(
        declared.keys.toSet(),
        used.keys.toSet(),
        reason: 'used by: $used',
      );
      declared.forEach((category, reasons) {
        expect(reasons, isNotEmpty, reason: '$category has no reason');
        expect(reasons.toSet().length, reasons.length, reason: category);
        for (final reason in reasons) {
          expect(
            reason,
            matches(RegExp(r'^[0-9A-F]{4}\.[0-9]$')),
            reason: '$category has a malformed reason code',
          );
        }
      });
    });

    test('declares the data the SDK sends', () {
      final entries = _dataTypeEntries(manifest);
      final declared = <String, List<String>>{};
      for (final entry in entries) {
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

      // Each entry is there because of something the library sends. If the
      // request goes away, so should the entry — and the other way round.
      final library = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .map((f) => f.readAsStringSync())
          .join('\n');
      expect(
        library.contains('device_hash='),
        declared.containsKey('NSPrivacyCollectedDataTypeDeviceID'),
        reason: 'the per-install identifier and its declaration go together',
      );
      expect(
        library.contains('/api/v1/telemetry/'),
        declared.containsKey('NSPrivacyCollectedDataTypeOtherDiagnosticData'),
        reason: 'the diagnostic reports and their declaration go together',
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
      // A comment marker inside a string does not hide the code after it.
      expect(
        categories('NSString *u = @"https://example.com"; stat(p, &st);'),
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

/// Removes `//` and `/* */` comments and keeps string literals, so a symbol
/// that is only mentioned in prose does not count as a use. When in doubt it
/// keeps text: the scanner may over-report, never under-report.
String _stripComments(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    final c = source[i];
    final next = i + 1 < source.length ? source[i + 1] : '';
    if (c == '"') {
      final start = i;
      i++;
      while (i < source.length && source[i] != '"' && source[i] != '\n') {
        if (source[i] == r'\') i++;
        i++;
      }
      i = i < source.length ? i + 1 : source.length;
      out.write(source.substring(start, i));
    } else if (c == '/' && next == '/') {
      while (i < source.length && source[i] != '\n') {
        i++;
      }
    } else if (c == '/' && next == '*') {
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
