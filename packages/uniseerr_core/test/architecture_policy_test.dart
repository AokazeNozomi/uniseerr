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
}
