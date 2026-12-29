import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

final RegExp _dartDirectivePattern = RegExp(
  r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''',
  multiLine: true,
);
final RegExp _systemTempPattern = RegExp(r'\bDirectory\.systemTemp\b');
final RegExp _wallClockSleepPattern = RegExp(
  r'\b(?:Future(?:<[^>]+>)?\.delayed|sleep|setTimeout)\s*\(',
);
final RegExp _purpleTokenPattern = RegExp(
  r'\b(?:indigo|violet|purple|fuchsia)\b|#6366f1|#8b5cf6',
  caseSensitive: false,
);
final RegExp _hydrationWordPattern = RegExp(r'hydrat', caseSensitive: false);
final RegExp _jsxTextHydrationPattern = RegExp(
  r'>([^<{]*hydrat[^<{]*)<',
  caseSensitive: false,
);
const Set<String> _allowedHydrationWireStrings = <String>{
  'hydrate',
  'hydrated',
  '/actions/hydrate',
  '/api/v1/library/\${encodeURIComponent(workId)}/actions/hydrate',
};

Iterable<String> _extractQuotedLiterals(String source) sync* {
  var index = 0;
  while (index < source.length) {
    final code = source.codeUnitAt(index);
    if (code == 0x2F && index + 1 < source.length) {
      final next = source.codeUnitAt(index + 1);
      if (next == 0x2F) {
        final newline = source.indexOf('\n', index + 2);
        index = newline == -1 ? source.length : newline + 1;
        continue;
      }
      if (next == 0x2A) {
        final close = source.indexOf('*/', index + 2);
        index = close == -1 ? source.length : close + 2;
        continue;
      }
    }
    if (code == 0x27 || code == 0x22 || code == 0x60) {
      final quote = code;
      final start = index + 1;
      index = start;
      while (index < source.length) {
        final current = source.codeUnitAt(index);
        if (current == 0x5C) {
          index += 2;
          continue;
        }
        if (current == quote) {
          yield source.substring(start, index);
          index++;
          break;
        }
        index++;
      }
      continue;
    }
    index++;
  }
}

const List<String> _uniseerrLayerOrder = <String>[
  'domain',
  'config',
  'storage',
  'clients',
  'services',
  'routes',
];

Directory _findRepoRoot() {
  var current = Directory.current.absolute;
  while (true) {
    final pubspec = File(path.join(current.path, 'pubspec.yaml'));
    final appsDir = Directory(path.join(current.path, 'apps'));
    if (pubspec.existsSync() && appsDir.existsSync()) {
      return current;
    }
    final parent = current.parent;
    if (parent.path == current.path) {
      throw StateError(
        'Could not locate UniSeerr monorepo root from ${Directory.current.path}.',
      );
    }
    current = parent;
  }
}

List<String> _extractDirectives(String source) {
  return <String>[
    for (final match in _dartDirectivePattern.allMatches(source))
      match.group(1)!,
  ];
}

Iterable<File> _listFiles(
  Directory root, {
  required bool Function(String relativePosixPath) include,
}) sync* {
  if (!root.existsSync()) {
    return;
  }
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    if (entity is! File) {
      continue;
    }
    final normalized = path.posix.joinAll(path.split(entity.path));
    if (normalized.contains('/node_modules/') ||
        normalized.contains('/.dart_tool/') ||
        normalized.contains('/dist/') ||
        normalized.contains('/build/')) {
      continue;
    }
    if (include(normalized)) {
      yield entity;
    }
  }
}

String _relativeTo(Directory root, File file) =>
    path.posix.joinAll(path.split(path.relative(file.path, from: root.path)));

String _stripLineComments(String source, {bool skipAllowSleep = false}) {
  final buffer = StringBuffer();
  for (final line in source.split('\n')) {
    final trimmed = line.trimLeft();
    if (trimmed.startsWith('//')) {
      continue;
    }
    if (skipAllowSleep && line.contains('// policy:allow-sleep')) {
      continue;
    }
    buffer.writeln(line);
  }
  return buffer.toString();
}

void main() {
  final repoRoot = _findRepoRoot();

  test(
    'uniseerr_core public entrypoint never exports arr_server or arr_runner',
    () {
      final barrel = File(
        path.join(
          repoRoot.path,
          'packages/uniseerr_core/lib/uniseerr_core.dart',
        ),
      );
      final directives = _extractDirectives(barrel.readAsStringSync());
      final forbidden = directives.where(
        (uri) => uri.contains('arr_server') || uri.contains('arr_runner'),
      );
      expect(forbidden, isEmpty);
    },
  );

  test('arr_runner never imports or exports arr_server', () {
    final runnerFiles = <File>[
      File(
        path.join(repoRoot.path, 'packages/uniseerr_core/lib/arr_runner.dart'),
      ),
      ..._listFiles(
        Directory(
          path.join(repoRoot.path, 'packages/uniseerr_core/lib/src/arr_runner'),
        ),
        include: (filePath) => filePath.endsWith('.dart'),
      ),
    ];
    final violations = <String>[];
    for (final file in runnerFiles) {
      for (final uri in _extractDirectives(file.readAsStringSync())) {
        if (uri.contains('arr_server')) {
          violations.add('${_relativeTo(repoRoot, file)} -> $uri');
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('arr_server never imports or exports arr_runner', () {
    final serverFiles = <File>[
      File(
        path.join(repoRoot.path, 'packages/uniseerr_core/lib/arr_server.dart'),
      ),
      ..._listFiles(
        Directory(
          path.join(repoRoot.path, 'packages/uniseerr_core/lib/src/arr_server'),
        ),
        include: (filePath) => filePath.endsWith('.dart'),
      ),
    ];
    final violations = <String>[];
    for (final file in serverFiles) {
      for (final uri in _extractDirectives(file.readAsStringSync())) {
        if (uri == 'arr_runner.dart' ||
            uri.endsWith('/arr_runner.dart') ||
            uri.startsWith('arr_runner/') ||
            uri.contains('/arr_runner/')) {
          violations.add('${_relativeTo(repoRoot, file)} -> $uri');
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('server and portal packages keep forbidden dependencies isolated', () {
    final rules = <({String dir, List<String> forbiddenSubstrings})>[
      (
        dir: 'apps/uniseerr/lib',
        forbiddenSubstrings: const <String>[
          'arr_server',
          'arr_runner',
          'unisource',
          'js_source_runtime',
          'package:archive/',
          'prowlarr',
          'sabnzbd',
          'qbittorrent',
        ],
      ),
      (
        dir: 'apps/inkarr/server/lib',
        forbiddenSubstrings: const <String>[
          'unisource',
          'js_source_runtime',
          'arr_runner',
        ],
      ),
      (
        dir: 'apps/phonarr/server/lib',
        forbiddenSubstrings: const <String>[
          'unisource',
          'js_source_runtime',
          'arr_runner',
          'uniseerr_providers',
        ],
      ),
    ];

    final violations = <String>[];
    for (final rule in rules) {
      final dir = Directory(path.join(repoRoot.path, rule.dir));
      for (final file in _listFiles(
        dir,
        include: (filePath) => filePath.endsWith('.dart'),
      )) {
        for (final uri in _extractDirectives(file.readAsStringSync())) {
          for (final forbidden in rule.forbiddenSubstrings) {
            if (uri.contains(forbidden)) {
              violations.add('${_relativeTo(repoRoot, file)} -> $uri');
            }
          }
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('uniseerr_core and phonarr server pubspecs never declare quickjs or uniseerr_providers', () {
    const forbiddenDeps = <String>['quickjs', 'uniseerr_providers'];
    const pubspecs = <String>[
      'packages/uniseerr_core/pubspec.yaml',
      'apps/phonarr/server/pubspec.yaml',
    ];
    final violations = <String>[];
    for (final relativePath in pubspecs) {
      final file = File(path.join(repoRoot.path, relativePath));
      final parsed = loadYaml(file.readAsStringSync());
      if (parsed is! YamlMap) {
        violations.add('$relativePath -> invalid YAML map');
        continue;
      }
      for (final section in const <String>[
        'dependencies',
        'dev_dependencies',
      ]) {
        final entries = parsed[section];
        if (entries is! YamlMap) {
          continue;
        }
        for (final dep in forbiddenDeps) {
          if (entries.containsKey(dep)) {
            violations.add('$relativePath ($section) -> $dep');
          }
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('apps/uniseerr enforces strict one-way layering', () {
    final srcDir = Directory(path.join(repoRoot.path, 'apps/uniseerr/lib/src'));
    final violations = <String>[];
    for (final file in _listFiles(
      srcDir,
      include: (filePath) => filePath.endsWith('.dart'),
    )) {
      final relative = path.posix.joinAll(
        path.split(path.relative(file.path, from: srcDir.path)),
      );
      final firstSegment = relative.split('/').first;
      final sourceLayer = _uniseerrLayerOrder.indexOf(firstSegment);
      if (sourceLayer == -1) {
        continue;
      }
      for (final uri in _extractDirectives(file.readAsStringSync())) {
        final String resolved;
        if (uri.startsWith('package:uniseerr/')) {
          final packageRelative = uri.substring('package:uniseerr/'.length);
          if (packageRelative == 'app.dart' ||
              packageRelative == 'src/app.dart') {
            resolved = 'app.dart';
          } else if (packageRelative.startsWith('src/')) {
            resolved = path.posix.normalize(
              packageRelative.substring('src/'.length),
            );
          } else {
            continue;
          }
        } else if (uri.startsWith('package:') || uri.startsWith('dart:')) {
          continue;
        } else {
          resolved = path.posix.normalize(
            path.posix.join(path.posix.dirname(relative), uri),
          );
        }
        final targetSegment = resolved.split('/').first;
        final targetLayer = _uniseerrLayerOrder.indexOf(targetSegment);
        if (targetLayer > sourceLayer || resolved == 'app.dart') {
          violations.add('lib/src/$relative -> $uri (resolved: $resolved)');
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('route modules never import storage directly', () {
    final routeDirs = const <String>[
      'apps/uniseerr/lib/src/routes',
      'apps/inkarr/server/lib/src/routes',
      'apps/phonarr/server/lib/src/routes',
    ];
    final violations = <String>[];
    for (final routeDir in routeDirs) {
      final dir = Directory(path.join(repoRoot.path, routeDir));
      for (final file in _listFiles(
        dir,
        include: (filePath) => filePath.endsWith('.dart'),
      )) {
        for (final uri in _extractDirectives(file.readAsStringSync())) {
          if (uri.contains('/storage/') || uri.startsWith('storage/')) {
            violations.add('${_relativeTo(repoRoot, file)} -> $uri');
          }
        }
      }
    }
    expect(violations, isEmpty);
  });

  test(
    'Dart test suites never leak temp directories via Directory.systemTemp',
    () {
      final violations = <String>[];
      for (final rootName in const <String>['packages', 'apps', 'tests']) {
        final root = Directory(path.join(repoRoot.path, rootName));
        for (final file in _listFiles(
          root,
          include: (filePath) =>
              filePath.contains('/test/') && filePath.endsWith('.dart'),
        )) {
          final relative = _relativeTo(repoRoot, file);
          if (relative ==
              'packages/uniseerr_core/test/architecture_policy_test.dart') {
            continue;
          }
          final content = _stripLineComments(file.readAsStringSync());
          if (_systemTempPattern.hasMatch(content)) {
            violations.add(relative);
          }
        }
      }
      expect(violations, isEmpty);
    },
  );

  test('Dart and frontend test suites avoid wall-clock sleeps', () {
    final violations = <String>[];
    for (final rootName in const <String>['packages', 'apps', 'tests']) {
      final root = Directory(path.join(repoRoot.path, rootName));
      for (final file in _listFiles(
        root,
        include: (filePath) =>
            (filePath.contains('/test/') && filePath.endsWith('.dart')) ||
            filePath.endsWith('.test.ts') ||
            filePath.endsWith('.test.tsx'),
      )) {
        final relative = _relativeTo(repoRoot, file);
        if (relative ==
            'packages/uniseerr_core/test/architecture_policy_test.dart') {
          continue;
        }
        final content = _stripLineComments(
          file.readAsStringSync(),
          skipAllowSleep: true,
        );
        if (_wallClockSleepPattern.hasMatch(content)) {
          violations.add(relative);
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('frontend sources never use purple palette tokens', () {
    const roots = <String>[
      'packages/arr-ui/src',
      'apps/inkarr/frontend/src',
      'apps/phonarr/frontend/src',
      'apps/uniseerr/frontend/src',
    ];
    final violations = <String>[];
    for (final relativeRoot in roots) {
      final dir = Directory(path.join(repoRoot.path, relativeRoot));
      for (final file in _listFiles(
        dir,
        include: (filePath) =>
            filePath.endsWith('.ts') ||
            filePath.endsWith('.tsx') ||
            filePath.endsWith('.css') ||
            filePath.endsWith('.html'),
      )) {
        final content = file.readAsStringSync();
        if (_purpleTokenPattern.hasMatch(content)) {
          violations.add(_relativeTo(repoRoot, file));
        }
      }
    }
    for (final relativeIndex in const <String>[
      'apps/uniseerr/frontend/index.html',
      'apps/inkarr/frontend/index.html',
      'apps/phonarr/frontend/index.html',
    ]) {
      final indexHtml = File(path.join(repoRoot.path, relativeIndex));
      if (indexHtml.existsSync() &&
          _purpleTokenPattern.hasMatch(indexHtml.readAsStringSync())) {
        violations.add(relativeIndex);
      }
    }
    expect(violations, isEmpty);
  });

  test('frontend user-facing strings never contain hydration jargon', () {
    const roots = <String>[
      'packages/arr-ui/src',
      'apps/inkarr/frontend/src',
      'apps/phonarr/frontend/src',
      'apps/uniseerr/frontend/src',
    ];
    final violations = <String>[];
    for (final relativeRoot in roots) {
      final dir = Directory(path.join(repoRoot.path, relativeRoot));
      for (final file in _listFiles(
        dir,
        include: (filePath) =>
            (filePath.endsWith('.ts') || filePath.endsWith('.tsx')) &&
            !filePath.endsWith('.test.ts') &&
            !filePath.endsWith('.test.tsx'),
      )) {
        final rawSource = file.readAsStringSync();
        for (final literal in _extractQuotedLiterals(rawSource)) {
          if (!_hydrationWordPattern.hasMatch(literal) ||
              _allowedHydrationWireStrings.contains(literal)) {
            continue;
          }
          violations.add(
            '${_relativeTo(repoRoot, file)} -> "${literal.trim()}"',
          );
        }
        if (file.path.endsWith('.tsx')) {
          final withoutComments = _stripLineComments(rawSource);
          for (final match in _jsxTextHydrationPattern.allMatches(
            withoutComments,
          )) {
            final jsxText = match.group(1)?.trim() ?? '';
            if (jsxText.isEmpty ||
                jsxText.contains('=') ||
                jsxText.contains('=>') ||
                jsxText.contains('?') ||
                jsxText.contains(';')) {
              continue;
            }
            violations.add('${_relativeTo(repoRoot, file)} -> "$jsxText"');
          }
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('apps/uniseerr/frontend imports only @uniseerr/arr-ui primitives and styles', () {
    final frontendSrc = Directory(
      path.join(repoRoot.path, 'apps/uniseerr/frontend/src'),
    );
    final packageRefPattern = RegExp(
      r'''(?:from|import|@import)\s+['"](@uniseerr/arr-ui[^'"]*)['"]|import\s*\(\s*['"](@uniseerr/arr-ui[^'"]*)['"]\s*\)''',
    );
    const allowedSpecifiers = <String>{
      '@uniseerr/arr-ui/primitives',
      '@uniseerr/arr-ui/styles.css',
    };
    final violations = <String>[];
    for (final file in _listFiles(
      frontendSrc,
      include: (filePath) =>
          filePath.endsWith('.ts') ||
          filePath.endsWith('.tsx') ||
          filePath.endsWith('.css'),
    )) {
      final content = file.readAsStringSync();
      for (final match in packageRefPattern.allMatches(content)) {
        final specifier = match.group(1) ?? match.group(2)!;
        if (!allowedSpecifiers.contains(specifier)) {
          violations.add('${_relativeTo(repoRoot, file)} -> $specifier');
        }
      }
      if (content.contains('@uniseerr/arr-ui') &&
          !packageRefPattern.hasMatch(content)) {
        violations.add(
          '${_relativeTo(repoRoot, file)} -> unrecognized @uniseerr/arr-ui reference',
        );
      }
    }
    expect(violations, isEmpty);

    final primitivesDir = Directory(
      path.join(repoRoot.path, 'packages/arr-ui/src/primitives'),
    );
    final jsImportPattern = RegExp(r'''(?:from|import)\s+['"](\.[^'"]*)['"]''');
    final primitiveViolations = <String>[];
    for (final file in _listFiles(
      primitivesDir,
      include: (filePath) =>
          filePath.endsWith('.ts') || filePath.endsWith('.tsx'),
    )) {
      final content = file.readAsStringSync();
      for (final match in jsImportPattern.allMatches(content)) {
        final specifier = match.group(1)!;
        if (specifier.startsWith('../')) {
          primitiveViolations.add(
            '${_relativeTo(repoRoot, file)} -> $specifier',
          );
        }
      }
    }
    expect(primitiveViolations, isEmpty);
  });

  test(
    'FulfillmentClient stays restricted to status and request operations',
    () {
      final file = File(
        path.join(
          repoRoot.path,
          'packages/uniseerr_core/lib/src/fulfillment/fulfillment_client.dart',
        ),
      );
      final stripped = _stripComments(file.readAsStringSync());
      const forbiddenTokens = <String>[
        '/catalog',
        '/releases',
        '/library',
        'browseCatalog',
        'searchCatalog',
        'getCatalogItem',
        'fetchCoverBytes',
        'searchReleases',
        'listLibrary',
        'getLibraryItem',
        'runLibraryAction',
      ];
      final violations = <String>[
        for (final token in forbiddenTokens)
          if (stripped.contains(token)) token,
      ];
      expect(violations, isEmpty);
    },
  );

  test('apps/uniseerr/lib excludes removed fulfillment proxy, arr_server, and watch_rule references', () {
    const forbiddenTokens = <String>[
      '/api/v1/catalog/browse',
      '/api/v1/releases/search',
      'fulfillmentCoverRef',
      'searchReleases',
      'arr_server',
      'watch_rule',
    ];
    const allowedPerToken = <String, Set<String>>{
      // UniSeerr's own extension-backed Discover browse route (not an *arr proxy).
      '/api/v1/catalog/browse': <String>{
        'apps/uniseerr/lib/src/routes/discover_routes.dart',
      },
      // Historical SQLite migration DDL must stay intact for existing DBs.
      'watch_rule': <String>{
        'apps/uniseerr/lib/src/storage/uniseerr_database.dart',
      },
    };
    final libDir = Directory(path.join(repoRoot.path, 'apps/uniseerr/lib'));
    final violations = <String>[];
    for (final file in _listFiles(
      libDir,
      include: (filePath) => filePath.endsWith('.dart'),
    )) {
      final relative = _relativeTo(repoRoot, file);
      final stripped = _stripComments(file.readAsStringSync());
      for (final token in forbiddenTokens) {
        if (!stripped.contains(token)) {
          continue;
        }
        final allowed = allowedPerToken[token];
        if (allowed != null && allowed.contains(relative)) {
          continue;
        }
        violations.add('$relative -> $token');
      }
    }
    expect(violations, isEmpty);
  });

  test('Inkarr, Phonarr, and system docs allow X-Api-Key only on Fulfillment status and request routes', () {
    const scanDirs = <String>[
      'apps/inkarr/server/lib',
      'apps/phonarr/server/lib',
      'packages/uniseerr_core/lib/src/arr_server',
    ];
    const registryFile =
        'packages/uniseerr_core/lib/src/arr_server/http/route_registry.dart';
    const expectedAllowlisted = <String, Set<(String, String)>>{
      'packages/uniseerr_core/lib/src/arr_server/extensions/system_docs_routes.dart':
          <(String, String)>{('GET', '/api/v1/system/status')},
      'packages/uniseerr_core/lib/src/arr_server/extensions/fulfillment_routes.dart':
          <(String, String)>{
            ('POST', '/api/v1/requests'),
            ('GET', '/api/v1/requests'),
            ('GET', '/api/v1/requests/status'),
            ('DELETE', '/api/v1/requests/<id>'),
            ('POST', '/api/v1/requests/<id>/cancel'),
          },
    };
    final allowApiKeyWordPattern = RegExp(r'\ballowApiKey\b');
    final allowApiKeyNamedPattern = RegExp(r'\ballowApiKey\s*:');
    final violations = <String>[];

    for (final scanDir in scanDirs) {
      final dir = Directory(path.join(repoRoot.path, scanDir));
      for (final file in _listFiles(
        dir,
        include: (filePath) => filePath.endsWith('.dart'),
      )) {
        final relative = _relativeTo(repoRoot, file);
        final stripped = _stripComments(file.readAsStringSync());
        if (relative == registryFile) {
          continue;
        }
        final expected = expectedAllowlisted[relative];
        if (expected == null) {
          if (allowApiKeyWordPattern.hasMatch(stripped)) {
            violations.add(
              '$relative: unexpected allowApiKey reference outside allowlisted route files',
            );
          }
          continue;
        }
        final calls = _parseProtectedRouteCalls(stripped);
        final actualAllowed = <(String, String)>{};
        var parsedNamedArgs = 0;
        for (final call in calls) {
          if (call.allowApiKeyLiteral == null) {
            continue;
          }
          parsedNamedArgs += 1;
          if (call.allowApiKeyLiteral != 'true' &&
              call.allowApiKeyLiteral != 'false') {
            violations.add(
              '$relative: ${call.method} ${call.routePath} must pass boolean literal for allowApiKey (got "${call.allowApiKeyLiteral}")',
            );
            continue;
          }
          if (call.allowApiKeyLiteral == 'true') {
            actualAllowed.add((call.method, call.routePath));
          }
        }
        final totalNamedOccurrences = allowApiKeyNamedPattern
            .allMatches(stripped)
            .length;
        if (totalNamedOccurrences != parsedNamedArgs) {
          violations.add(
            '$relative: found $totalNamedOccurrences allowApiKey: occurrences but parsed $parsedNamedArgs on addProtected[12]? calls',
          );
        }
        final missing = expected.difference(actualAllowed);
        final unexpected = actualAllowed.difference(expected);
        if (missing.isNotEmpty || unexpected.isNotEmpty) {
          violations.add(
            '$relative: allowApiKey: true mismatch (missing: $missing, unexpected: $unexpected)',
          );
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('_stripComments preserves raw and triple-quoted Dart strings without desynchronizing', () {
    const sample = r'''
final raw = r'not a comment /* keep';
final rawDouble = r"slash \\"; /* drop me */
final rawTriple = r"""
// keep line
/* keep block
""";
final triple = """
\"keep\" /* keep */
""";
final kept = 'after'; // drop trailing
''';
    final stripped = _stripComments(sample);
    expect(stripped, contains("r'not a comment /* keep'"));
    expect(stripped, contains(r'r"slash \\"'));
    expect(stripped, isNot(contains('drop me')));
    expect(stripped, contains('// keep line'));
    expect(stripped, contains('/* keep block'));
    expect(stripped, contains('/* keep */'));
    expect(stripped, contains("final kept = 'after';"));
    expect(stripped, isNot(contains('drop trailing')));
  });
}

bool _isIdentifierChar(int code) {
  return (code >= 0x61 && code <= 0x7A) ||
      (code >= 0x41 && code <= 0x5A) ||
      (code >= 0x30 && code <= 0x39) ||
      code == 0x5F ||
      code == 0x24;
}

int _scanDartStringEnd(String source, int start) {
  var index = start;
  var isRaw = false;
  if (source.codeUnitAt(index) == 0x72 &&
      index + 1 < source.length &&
      (source.codeUnitAt(index + 1) == 0x27 ||
          source.codeUnitAt(index + 1) == 0x22) &&
      (index == 0 || !_isIdentifierChar(source.codeUnitAt(index - 1)))) {
    isRaw = true;
    index++;
  }
  final quote = source.codeUnitAt(index);
  if (quote != 0x27 && quote != 0x22) {
    return -1;
  }
  final isTriple =
      index + 2 < source.length &&
      source.codeUnitAt(index + 1) == quote &&
      source.codeUnitAt(index + 2) == quote;
  if (isTriple) {
    final delim = String.fromCharCodes(<int>[quote, quote, quote]);
    index += 3;
    while (index < source.length) {
      if (!isRaw &&
          source.codeUnitAt(index) == 0x5C &&
          index + 1 < source.length) {
        index += 2;
        continue;
      }
      if (source.startsWith(delim, index)) {
        return index + 3;
      }
      index++;
    }
    return source.length;
  }
  index++;
  while (index < source.length) {
    final current = source.codeUnitAt(index);
    if (!isRaw && current == 0x5C && index + 1 < source.length) {
      index += 2;
      continue;
    }
    if (current == quote) {
      return index + 1;
    }
    index++;
  }
  return source.length;
}

String _stripComments(String source) {
  final buffer = StringBuffer();
  var index = 0;
  while (index < source.length) {
    final code = source.codeUnitAt(index);
    if (code == 0x2F && index + 1 < source.length) {
      final next = source.codeUnitAt(index + 1);
      if (next == 0x2F) {
        final newline = source.indexOf('\n', index + 2);
        if (newline == -1) {
          break;
        }
        buffer.write('\n');
        index = newline + 1;
        continue;
      }
      if (next == 0x2A) {
        final close = source.indexOf('*/', index + 2);
        if (close == -1) {
          break;
        }
        index = close + 2;
        continue;
      }
    }
    final stringEnd = _scanDartStringEnd(source, index);
    if (stringEnd != -1) {
      buffer.write(source.substring(index, stringEnd));
      index = stringEnd;
      continue;
    }
    buffer.writeCharCode(code);
    index++;
  }
  return buffer.toString();
}

final RegExp _addProtectedCallPattern = RegExp(r'\baddProtected[12]?\s*\(');
final RegExp _stringLiteralPattern = RegExp(
  r'''^(?:r?'''
  r"'''"
  r'''|r?"""|r?'|r")''',
);
final RegExp _allowApiKeyArgPattern = RegExp(r'^allowApiKey\s*:\s*([\s\S]*)$');

List<({String method, String routePath, String? allowApiKeyLiteral})>
_parseProtectedRouteCalls(String strippedSource) {
  final results =
      <({String method, String routePath, String? allowApiKeyLiteral})>[];
  for (final match in _addProtectedCallPattern.allMatches(strippedSource)) {
    final openParen = match.end - 1;
    final closeParen = _findMatchingParen(strippedSource, openParen);
    if (closeParen == -1) {
      throw StateError(
        'Unbalanced parenthesis in addProtected call at offset $openParen',
      );
    }
    final argsSource = strippedSource.substring(openParen + 1, closeParen);
    final args = _splitTopLevelArgs(argsSource);
    if (args.length < 2) {
      continue;
    }
    final method = _unquoteSimpleDartString(args[0].trim());
    final routePath = _unquoteSimpleDartString(args[1].trim());
    if (method == null || routePath == null) {
      continue;
    }
    String? allowApiKeyLiteral;
    for (var i = 2; i < args.length; i++) {
      final argMatch = _allowApiKeyArgPattern.firstMatch(args[i].trim());
      if (argMatch != null) {
        allowApiKeyLiteral = argMatch.group(1)!.trim();
      }
    }
    results.add((
      method: method.toUpperCase(),
      routePath: routePath,
      allowApiKeyLiteral: allowApiKeyLiteral,
    ));
  }
  return results;
}

int _findMatchingParen(String source, int openParenIndex) {
  var depth = 0;
  var index = openParenIndex;
  while (index < source.length) {
    final stringEnd = _scanDartStringEnd(source, index);
    if (stringEnd != -1) {
      index = stringEnd;
      continue;
    }
    final code = source.codeUnitAt(index);
    if (code == 0x28) {
      depth++;
    } else if (code == 0x29) {
      depth--;
      if (depth == 0) {
        return index;
      }
    }
    index++;
  }
  return -1;
}

List<String> _splitTopLevelArgs(String argsSource) {
  final args = <String>[];
  var parenDepth = 0;
  var bracketDepth = 0;
  var braceDepth = 0;
  var start = 0;
  var index = 0;
  while (index < argsSource.length) {
    final stringEnd = _scanDartStringEnd(argsSource, index);
    if (stringEnd != -1) {
      index = stringEnd;
      continue;
    }
    final code = argsSource.codeUnitAt(index);
    switch (code) {
      case 0x28:
        parenDepth++;
      case 0x29:
        parenDepth--;
      case 0x5B:
        bracketDepth++;
      case 0x5D:
        bracketDepth--;
      case 0x7B:
        braceDepth++;
      case 0x7D:
        braceDepth--;
      case 0x2C:
        if (parenDepth == 0 && bracketDepth == 0 && braceDepth == 0) {
          args.add(argsSource.substring(start, index));
          start = index + 1;
        }
    }
    index++;
  }
  if (start < argsSource.length) {
    args.add(argsSource.substring(start));
  }
  return args;
}

String? _unquoteSimpleDartString(String token) {
  final prefix = _stringLiteralPattern.firstMatch(token)?.group(0);
  if (prefix == null) {
    return null;
  }
  final isRaw = prefix.startsWith('r');
  final quote = isRaw ? prefix.substring(1) : prefix;
  if (!token.endsWith(quote) || token.length < prefix.length + quote.length) {
    return null;
  }
  return token.substring(prefix.length, token.length - quote.length);
}
