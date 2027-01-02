import 'dart:ffi';
import 'dart:io';

/// Loads the unified cross-platform C++17 shared library (`rtk_core`).
class RtkCoreLoader {
  RtkCoreLoader._();

  static DynamicLibrary? _cached;

  static bool get isLoaded => _cached != null;

  static DynamicLibrary get library => _cached ??= _openLibrary();

  static String get _libFileName {
    if (Platform.isWindows) return 'rtk_core.dll';
    if (Platform.isMacOS) return 'librtk_core.dylib';
    return 'librtk_core.so';
  }

  static DynamicLibrary _openLibrary() {
    final envPath = Platform.environment['RTK_CORE_LIB_PATH'];
    if (envPath != null && envPath.isNotEmpty) {
      if (File(envPath).existsSync()) {
        return DynamicLibrary.open(envPath);
      }
      throw StateError(
        'RTK_CORE_LIB_PATH points to missing library: $envPath',
      );
    }

    // 1. Runtime bundled location (Windows exe dir, Android jniLibs, Linux rpath).
    try {
      return DynamicLibrary.open(_libFileName);
    } catch (_) {
      // Fall through to executable-relative and repo build paths (flutter test).
    }

    // 2. Relative to resolved executable directory.
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final candidates = <String>[
        '$exeDir${Platform.pathSeparator}$_libFileName',
        '$exeDir${Platform.pathSeparator}lib${Platform.pathSeparator}$_libFileName',
      ];
      for (final path in candidates) {
        if (File(path).existsSync()) {
          return DynamicLibrary.open(path);
        }
      }
    } catch (_) {}

    // 3. Relative to current working directory (for `flutter test` / `dart run`).
    final cwd = Directory.current.path;
    final sep = Platform.pathSeparator;
    final repoCandidates = <String>[
      '$cwd${sep}build${sep}native${sep}rtk_core${sep}Release$sep$_libFileName',
      '$cwd${sep}build${sep}native${sep}rtk_core$sep$_libFileName',
      '$cwd${sep}build${sep}native${sep}rtk_core${sep}Debug$sep$_libFileName',
      '$cwd${sep}build${sep}windows${sep}x64${sep}runner${sep}Release$sep$_libFileName',
      '$cwd${sep}build${sep}windows${sep}x64${sep}runner${sep}Debug$sep$_libFileName',
      '$cwd${sep}build${sep}linux${sep}x64${sep}release${sep}bundle${sep}lib$sep$_libFileName',
      '$cwd${sep}build${sep}native${sep}rtk_core-macos$sep$_libFileName',
    ];
    for (final path in repoCandidates) {
      if (File(path).existsSync()) {
        return DynamicLibrary.open(path);
      }
    }

    throw StateError(
      'Unable to load native library "$_libFileName". Build it first with:\n'
      '  cmake -S native/rtk_core -B build/native/rtk_core -A x64 -DRTK_CORE_BUILD_TESTS=ON\n'
      '  cmake --build build/native/rtk_core --config Release\n'
      'Or set RTK_CORE_LIB_PATH to its full path.',
    );
  }
}
