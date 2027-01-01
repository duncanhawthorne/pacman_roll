# Automated Solver Tests (Headless Chrome & In-Browser Fast Runner)

All automated solver testing runs the exact production `CustomGame` + `CustomWorld` + Box2D WASM physics, synchronized 1:1 across three modes:

1. **Live Chrome** (`flutter run -d chrome`) with `kDeterministicTimestepEnabled = true`
2. **In-Browser Fast Runner** (enable **Fast Test** in the level chooser and press **Play** in Chrome)
3. **Headless Chrome Terminal Suite** (`test/solver/live_game_test.dart`)

## Running in Headless Chrome

```powershell
# Run a single level (10 seeded runs, 8/10 win gate):
fvm flutter test --no-pub --platform chrome -r expanded --dart-define=SOLVER_LEVEL=6 test/solver/live_game_test.dart

# Reproduce one exact seed with full telemetry printed directly:
fvm flutter test --no-pub --platform chrome -r expanded --dart-define=SOLVER_LEVEL=9 --dart-define=SOLVER_SEED=1900 test/solver/live_game_test.dart

# Override number of runs (default: 10):
fvm flutter test --no-pub --platform chrome -r expanded --dart-define=SOLVER_LEVEL=6 --dart-define=SOLVER_RUNS=3 test/solver/live_game_test.dart

# Run all levels L1-L10:
fvm flutter test --no-pub --platform chrome -r expanded test/solver/live_game_test.dart
```

Pass `--no-pub` on repeated runs to avoid triggering `pub get`. Running with `--platform chrome` uses Forge2D's WebAssembly build directly in headless Chrome and does not require a native C++ compiler.
