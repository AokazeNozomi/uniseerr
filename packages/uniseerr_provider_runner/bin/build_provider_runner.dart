import 'dart:io';
import 'dart:isolate';

/// Build from the consuming workspace so its lockfile pins the native engine.
Future<void> main(List<String> args) async {
  final source = await Isolate.resolvePackageUri(
    Uri.parse('package:uniseerr_provider_runner/runner.dart'),
  );
  final config = await Isolate.packageConfig;
  final output = args.isEmpty
      ? config!.resolve('provider_runner/').toFilePath()
      : args.single;
  final build = await Process.start('dart', [
    'build',
    'cli',
    '--root-package=uniseerr_provider_runner',
    '--target=${source!.toFilePath()}',
    '--output=$output',
  ], mode: ProcessStartMode.inheritStdio);
  exitCode = await build.exitCode;
}
