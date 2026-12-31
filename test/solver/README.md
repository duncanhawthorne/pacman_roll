# Headless Solver Tests

These tests run the real `MazeSolverCore`, `MazeLayout`, `Levels`, and `flame_forge2d` (`box2d`) physics headlessly without launching Flutter UI.

## Running

```powershell
# Mini-maze regression suite (8 scenarios x 10 seeded runs, 9/10 gate):
flutter test --no-pub -r expanded test/solver/mini_mazes_test.dart

# Full L1-L10 regression suite (HeadlessWorld):
flutter test --no-pub -r expanded --dart-define=SOLVER_LEVEL=6 test/solver/full_levels_test.dart

# Live CustomGame in headless Chrome (100% production CustomGame + CustomWorld + Box2D WASM):
flutter test --no-pub --platform chrome -r expanded --dart-define=SOLVER_LEVEL=6 test/solver/live_game_test.dart
# Optional: --dart-define=SOLVER_RUNS=3 to change number of runs (default: 10)

# The HeadlessWorld suites also run in headless Chrome via `--platform chrome`:
flutter test --no-pub --platform chrome -r expanded test/solver/mini_mazes_test.dart
flutter test --no-pub --platform chrome -r expanded --dart-define=SOLVER_LEVEL=6 test/solver/full_levels_test.dart
```

Pass `--no-pub` on repeated runs to avoid triggering `pub get` and native hook re-evaluation. Running with `--platform chrome` uses Forge2D's WebAssembly build directly in headless Chrome and does not require a Windows C++ compiler.

## Speeding Up Windows Runs (Skipping Native C++ Recompilation)

`forge2d` and `flutter_soloud` compile native C/C++ libraries via Dart build hooks. On Windows, Flutter's hook runner can re-invoke MSVC (`cl.exe`) on test runs, adding 2+ minutes per run. To skip compilation once the DLLs have been built once:

### 1. Prerequisites (first build only)
- Use a **non-symlinked** `PUB_CACHE` path (e.g. set `PUB_CACHE` to a direct drive path) if `flutter_soloud` fails extracting symlinks on Windows, and ensure Windows Developer Mode is enabled.
- Install Visual Studio Build Tools with the **Desktop development with C++** workload (MSVC + Windows 10/11 SDK).
- If using a prerelease Visual Studio Build Tools (e.g. VS 18), patch `<PUB_CACHE>/hosted/pub.dev/native_toolchain_c-<version>/lib/src/native_toolchain/msvc.dart` so `vswhere` includes `-all -prerelease` and does not restrict `-requires` to an older VS release.

### 2. Cache the compiled DLLs
After one successful `flutter test` build, copy the generated DLLs into the persistent shared hook directories:

- `.dart_tool/hooks_runner/shared/forge2d/build/<hash>/box2d.dll`
  -> `.dart_tool/hooks_runner/shared/forge2d/build/cached_box2d.dll`
- `.dart_tool/hooks_runner/shared/flutter_soloud/build/<hash>/flutter_soloud_plugin.dll`
  -> `.dart_tool/hooks_runner/shared/flutter_soloud/build/cached_flutter_soloud_plugin.dll`

### 3. Patch the two build hooks to use the cached DLLs
In `<PUB_CACHE>/hosted/pub.dev/forge2d-<version>/hook/build.dart`, inside `build(args, (input, output) async { ... })` right after reading `os`:

```dart
final cachedDll = [
  input.outputDirectoryShared.resolve('cached_box2d.dll'),
  input.outputDirectoryShared.resolve('../cached_box2d.dll'),
].firstWhere(
  (uri) => File.fromUri(uri).existsSync(),
  orElse: () => input.outputDirectoryShared.resolve('cached_box2d.dll'),
);
if (os == OS.windows && File.fromUri(cachedDll).existsSync()) {
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'src/ffi/box2d.g.dart',
      linkMode: DynamicLoadingBundled(),
      file: cachedDll,
    ),
  );
  return;
}
```

In `<PUB_CACHE>/hosted/pub.dev/flutter_soloud-<version>/hook/build.dart`, inside `build(args, (input, output) async { ... })` right after reading `os`:

```dart
final cachedDll = [
  input.outputDirectoryShared.resolve('cached_$_libName.dll'),
  input.outputDirectoryShared.resolve('../cached_$_libName.dll'),
].firstWhere(
  (uri) => File.fromUri(uri).existsSync(),
  orElse: () => input.outputDirectoryShared.resolve('cached_$_libName.dll'),
);
if (os == OS.windows && File.fromUri(cachedDll).existsSync()) {
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: _assetName,
      linkMode: DynamicLoadingBundled(),
      file: cachedDll,
    ),
  );
  return;
}
```

### 4. Recompile the cached `hook.dill` once
Flutter caches compiled hook kernel binaries (`hook.dill`) and may not pick up edits to pub-cache hooks until cleared. Delete only the hook runner dirs (keeping `shared/`):

```powershell
Remove-Item -Recurse -Force .dart_tool/hooks_runner/forge2d, .dart_tool/hooks_runner/flutter_soloud
```

Subsequent `flutter test --no-pub ...` runs will skip `cl.exe` completely. To force a clean native rebuild later, delete the `cached_*.dll` files (or run `flutter clean`).
