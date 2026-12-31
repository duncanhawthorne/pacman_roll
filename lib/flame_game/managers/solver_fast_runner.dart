import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../level_selection/levels.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import 'solver/flame_solver_adapter.dart';

/// Debug-only auto-run configuration for rapid Chrome hot-restart iteration.
///
/// Enable either via `--dart-define` flags on `flutter run -d chrome`:
///   --dart-define=AUTO_FAST_LEVEL=9
///   --dart-define=AUTO_FAST_SEED=1900   (optional; omit for a batch)
///   --dart-define=AUTO_FAST_RUNS=10     (optional; default 10)
///
/// Or by temporarily setting the in-code overrides below before sending `R`
/// (hot restart) so level/seed/runs can be changed without restarting Chrome.
const int? kAutoFastRunLevelOverride = null;
const int? kAutoFastRunSeedOverride = null;
const int? kAutoFastRunRunsOverride = null;

int? get autoFastRunLevel {
  if (!kDebugMode) return null;
  if (kAutoFastRunLevelOverride != null) return kAutoFastRunLevelOverride;
  const String raw = String.fromEnvironment('AUTO_FAST_LEVEL');
  return raw.isEmpty ? null : int.tryParse(raw);
}

int? get autoFastRunSeed {
  if (!kDebugMode) return null;
  if (kAutoFastRunSeedOverride != null) return kAutoFastRunSeedOverride;
  const String raw = String.fromEnvironment('AUTO_FAST_SEED');
  return raw.isEmpty ? null : int.tryParse(raw);
}

int get autoFastRunRuns {
  if (kAutoFastRunRunsOverride != null) {
    return kAutoFastRunRunsOverride!.clamp(1, 50);
  }
  const String raw = String.fromEnvironment('AUTO_FAST_RUNS');
  return (int.tryParse(raw) ?? 10).clamp(1, 50);
}

/// Persistent controller for the debug-only in-browser fast batch runner.
///
/// Owned by [GameScreen] so it survives full [CustomGame] + [CustomWorld]
/// teardown/recreation between seeded runs, keeps executing after the dialog is
/// hidden, can be paused/stopped/reset from the top-left hamburger menu, and
/// automatically pops the results dialog back up when finished.
class SolverFastRunner extends ChangeNotifier {
  SolverFastRunner({
    Future<CustomGame> Function({required int levelNum})? rebuildGame,
  }) : _rebuildGame = rebuildGame;

  final Future<CustomGame> Function({required int levelNum})? _rebuildGame;

  CustomGame? _game;

  CustomGame get game => _game!;

  /// Binds the currently mounted [CustomGame] instance to this controller.
  void attachGame(CustomGame game) {
    _game = game;
  }

  bool _running = false;
  bool _cancelRequested = false;
  bool _showResultsOnFinish = true;
  Future<void>? _activeRun;

  String _status = 'Ready. Leave Seed blank to run 10 seeded runs.';
  final List<String> _results = <String>[];

  /// Persisted form values so reopening the dialog remembers the last inputs.
  String? levelText;
  String seedText = '';
  String runsText = '10';
  String savedBatchRunsText = '10';

  bool get isRunning => _running;
  String get status => _status;
  List<String> get results => List<String>.unmodifiable(_results);

  Future<void> _pumpLifecycle(CustomGame targetGame, {int steps = 10}) async {
    for (int i = 0; i < steps; i++) {
      targetGame.fastRunnerStep(0);
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Starts a fast deterministic run or batch on [levelNum].
  ///
  /// When [forcedSeed] is non-null, strictly runs that single seed regardless
  /// of [runs]. Immediately hides all dialog overlays so the live game is
  /// visible during execution, tears down and recreates a fresh [CustomGame]
  /// before each run for 100% repeat-run determinism, then pops up
  /// [GameScreen.fastRunnerDialogKey] when done.
  Future<void> start({
    required int levelNum,
    int? forcedSeed,
    required int runs,
  }) {
    if (_running) return _activeRun ?? Future<void>.value();

    final List<int> seeds = forcedSeed != null
        ? <int>[forcedSeed]
        : List<int>.generate(runs, (int i) => 1000 + levelNum * 100 + i);

    _running = true;
    _cancelRequested = false;
    _showResultsOnFinish = true;
    _results.clear();
    _status = 'Starting L$levelNum (${seeds.length} run(s))...';
    notifyListeners();

    // Hide the dialog immediately so the fast-forwarded game is unobstructed.
    _game?.dialogs.clean();

    final Future<void> runFuture = _runLoop(
      levelNum: levelNum,
      forcedSeed: forcedSeed,
      seeds: seeds,
    );
    _activeRun = runFuture;
    return runFuture;
  }

  /// Stops an active fast run. When [showResultsDialog] is true, pops up the
  /// Fast Runner dialog with partial results once the loop exits.
  void stop({bool showResultsDialog = true}) {
    if (!_running) return;
    _cancelRequested = true;
    _showResultsOnFinish = showResultsDialog;
    _game?.overlays.remove(GameScreen.startDialogKey);
    notifyListeners();
  }

  /// Stops an active fast run cleanly (without showing the results dialog) and
  /// resets the current level back into a fresh live run.
  Future<void> stopAndReset() async {
    _cancelRequested = true;
    _showResultsOnFinish = false;
    _game?.overlays.remove(GameScreen.startDialogKey);
    final Future<void>? pending = _activeRun;
    if (pending != null) {
      await pending;
    }
    final CustomGame? g = _game;
    if (g == null) return;
    g.dialogs.clean();
    await g.reset();
    g
      ..playState = PlayState.levelChooseScreen
      ..playState = PlayState.gaming;
  }

  Future<void> _runLoop({
    required int levelNum,
    required int? forcedSeed,
    required List<int> seeds,
  }) async {
    const double maxSimSeconds = 180.0;
    const double maxWallSeconds = 120.0;
    const double baseDt = 1.0 / 60.0;

    int wins = 0;
    int completed = 0;
    int totalDeaths = 0;
    int totalRem = 0;
    double totalSimSec = 0;
    final List<int> failedSeeds = <int>[];
    final List<({String header, List<String> logs})> detailedFailures =
        <({String header, List<String> logs})>[];

    try {
      for (int idx = 0; idx < seeds.length; idx++) {
        // If the user opened the top-left hamburger menu between seeds, pause
        // cleanly before tearing down or starting the next seed.
        while (!_cancelRequested &&
            (_game?.overlays.isActive(GameScreen.startDialogKey) ?? false)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (_cancelRequested) break;

        final int seed = seeds[idx];
        _status = 'Running L$levelNum ${idx + 1}/${seeds.length} seed=$seed...';
        notifyListeners();

        // Tear down the previous CustomGame + CustomWorld + Box2D world and
        // bring up a completely fresh instance so every run starts identically
        // to Run 1 (worldResetCount == 1 after the single reset below).
        CustomGame runGame;
        if (_rebuildGame != null) {
          runGame = await _rebuildGame(levelNum: levelNum);
          _game = runGame;
        } else {
          runGame = game..level = levels.getLevel(levelNum);
        }
        if (_cancelRequested) break;

        // Keep Flame's engine running (isLive == true, live canvas renders!)
        // while blocking rAF from calling `update(dt)` so only `fastRunnerStep`
        // advances physics.
        runGame.lifecycle.resumeGame();
        runGame.fastRunnerActive = true;
        await _pumpLifecycle(runGame, steps: 20);
        await _pumpLifecycle(runGame, steps: 10);

        final List<String> logs = <String>[];
        FlameSolverAdapter.logCaptureBuffer = forcedSeed != null ? null : logs;

        bool won = false;
        bool wallTimedOut = false;
        int rem = 0;
        int deaths = 0;
        double simSec = 0;
        double wallSec = 0;

        Future<void> doReset() async {
          final Future<void> resetFuture = runGame.reset(
            deterministicSeed: seed,
          );
          bool resetDone = false;
          unawaited(resetFuture.whenComplete(() => resetDone = true));
          while (!resetDone) {
            runGame.fastRunnerStep(0);
            await Future<void>.delayed(Duration.zero);
          }
          await resetFuture;
          await _pumpLifecycle(runGame, steps: 10);
        }

        try {
          runGame.dialogs.clean();
          runGame.level = levels.getLevel(levelNum);
          await doReset();

          runGame
            ..playState = PlayState.levelChooseScreen
            ..playState = PlayState.gaming;

          final Stopwatch wallClock = Stopwatch()..start();
          double elapsedSim = 0;
          int step = 0;
          int prevGhostChildren = runGame.world.ghosts.children.length;
          while (!_cancelRequested &&
              !runGame.session.isWonOrLost &&
              elapsedSim < maxSimSeconds &&
              wallClock.elapsedMilliseconds < maxWallSeconds * 1000) {
            // Pause stepping cleanly while the user has the hamburger menu open
            // so they can click Stop Run, Reset, or Resume without racing.
            if (runGame.overlays.isActive(GameScreen.startDialogKey)) {
              wallClock.stop();
              while (!_cancelRequested &&
                  runGame.overlays.isActive(GameScreen.startDialogKey)) {
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              if (_cancelRequested) break;
              wallClock.start();
            }
            final double stepDt = kDeterministicTimestepEnabled
                ? baseDt
                : runGame.nextDeterministicDt();
            runGame.fastRunnerStep(stepDt);
            elapsedSim += baseDt;
            step++;
            for (int m = 0; m < 8; m++) {
              await Future<void>.value();
            }
            final int ghostChildren = runGame.world.ghosts.children.length;
            if (ghostChildren != prevGhostChildren || step % 60 == 0) {
              prevGhostChildren = ghostChildren;
              await Future<void>.delayed(Duration.zero);
            }
          }
          wallClock.stop();
          wallSec = wallClock.elapsedMilliseconds / 1000.0;
          wallTimedOut =
              !runGame.session.isWonOrLost &&
              wallClock.elapsedMilliseconds >= maxWallSeconds * 1000;
          won = runGame.world.pellets.winState;
          rem = runGame.world.pellets.pelletsRemainingNotifier.value;
          deaths = runGame.session.numberOfDeathsNotifier.value;
          simSec = runGame.session.stopwatchMilliSeconds / 1000.0;
        } finally {
          FlameSolverAdapter.logCaptureBuffer = null;
        }

        if (_cancelRequested) break;
        completed++;
        if (won) {
          wins++;
        } else {
          failedSeeds.add(seed);
          detailedFailures.add((
            header:
                '--- [FAST L$levelNum FAILED seed=$seed rem=$rem d=$deaths '
                't=${simSec.toStringAsFixed(1)}s wall=${wallSec.toStringAsFixed(1)}s'
                '${wallTimedOut ? ' WALL_TIMEOUT' : ''}] ---',
            logs: logs,
          ));
        }
        totalDeaths += deaths;
        totalRem += rem;
        totalSimSec += simSec;

        final String line =
            '[FAST L$levelNum $completed/${seeds.length} seed=$seed] '
            '${won ? 'WIN' : (wallTimedOut ? 'WALL_TIMEOUT' : 'FAIL')} '
            'wall=${wallSec.toStringAsFixed(1)}s sim=${simSec.toStringAsFixed(1)}s '
            'rem=$rem d=$deaths';
        // ignore: avoid_print
        print(line);
        _results.add(line);
        notifyListeners();
      }

      if (completed > 0) {
        final String summary =
            '[FAST L$levelNum] wins=$wins/$completed '
            'avgDeaths=${(totalDeaths / completed).toStringAsFixed(2)} '
            'avgRem=${(totalRem / completed).toStringAsFixed(1)} '
            'avgTime=${(totalSimSec / completed).toStringAsFixed(1)}s'
            '${failedSeeds.isNotEmpty ? ' failedSeeds=$failedSeeds' : ''}';
        // ignore: avoid_print
        print(summary);
        for (final ({String header, List<String> logs}) f in detailedFailures) {
          // ignore: avoid_print
          print(f.header);
          for (final String l in f.logs) {
            // ignore: avoid_print
            print(l);
          }
        }
        _status = _cancelRequested ? 'Stopped. $summary' : 'Done. $summary';
      } else {
        _status = 'Stopped.';
      }
    } finally {
      FlameSolverAdapter.logCaptureBuffer = null;
      _game?.fastRunnerActive = false;
      _running = false;
      final bool showResults = _showResultsOnFinish;
      _activeRun = null;
      notifyListeners();
      if (showResults) {
        _game?.dialogs.switchTo(GameScreen.fastRunnerDialogKey);
      }
    }
  }
}
