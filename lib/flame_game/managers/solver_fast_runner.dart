import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../level_selection/levels.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import 'solver/flame_solver_adapter.dart';

/// First seed in the standard deterministic sequence for a level.
int defaultSolverSeed(int levelNum) => 1000 + levelNum * 100;

int solverSeedForRun(int levelNum, int runIndex) =>
    defaultSolverSeed(levelNum) + runIndex;

/// The ten standard deterministic seeds used for each level.
List<int> standardSolverSeeds(int levelNum) =>
    List<int>.generate(10, (int i) => solverSeedForRun(levelNum, i));

enum _LastSolverRunMode { autoSolve, fastRun }

/// Persistent controller for deterministic autosolve and fast-test runs.
///
/// Owned by [GameScreen] so it survives full [CustomGame] + [CustomWorld]
/// teardown/recreation between seeded runs, can be paused/stopped/reset from
/// the top-left hamburger menu, and shows fast-run summaries in the normal
/// win/loss overlay when finished.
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
  bool _showSummaryOnFinish = true;
  Future<void>? _activeRun;
  int? _lastLevelNum;
  int? _lastForcedSeed;
  int _lastRunCount = 1;
  _LastSolverRunMode? _lastRunMode;
  bool _startingAutoSolve = false;
  int? _currentSeed;

  String _status = 'Ready.';
  final List<String> _results = <String>[];
  String? _resultSummary;

  bool get isRunning => _running;
  bool get hasLastRun => _lastRunMode != null;
  bool get isAutoSolveRun => _lastRunMode == _LastSolverRunMode.autoSolve;
  String get status => _status;
  List<String> get results => List<String>.unmodifiable(_results);
  String? get resultSummary => _resultSummary;

  void clearResultSummary() {
    _resultSummary = null;
    _lastLevelNum = null;
    _lastForcedSeed = null;
    _lastRunCount = 1;
    _lastRunMode = null;
    notifyListeners();
  }

  Future<CustomGame> rebuildGame({required int levelNum}) async {
    final Future<CustomGame> Function({required int levelNum})? rebuild =
        _rebuildGame;
    if (rebuild == null) {
      final CustomGame currentGame = game..level = levels.getLevel(levelNum);
      return currentGame;
    }

    final CustomGame rebuiltGame = await rebuild(levelNum: levelNum);
    _game = rebuiltGame;
    return rebuiltGame;
  }

  Future<void> resetGame({
    required int levelNum,
    int? deterministicSeed,
  }) async {
    final CustomGame game = await rebuildGame(levelNum: levelNum);
    game.dialogs.clean();
    game.playState = PlayState.levelChooseScreen;
    await game.reset(deterministicSeed: deterministicSeed);
    game.playState = PlayState.gaming;
  }

  Future<void> startAutoSolve({
    required int levelNum,
    required int seed,
  }) async {
    if (_running || _startingAutoSolve) return;
    _startingAutoSolve = true;
    clearResultSummary();
    _lastRunMode = _LastSolverRunMode.autoSolve;
    _lastLevelNum = levelNum;
    _lastForcedSeed = seed;
    _lastRunCount = 1;
    try {
      await resetGame(levelNum: levelNum, deterministicSeed: seed);
    } finally {
      _startingAutoSolve = false;
    }
  }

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
  /// before each run for 100% repeat-run determinism, then shows the normal
  /// win/loss overlay with the run summary.
  Future<void> start({
    required int levelNum,
    int? forcedSeed,
    required int runs,
  }) {
    if (_running) return _activeRun ?? Future<void>.value();

    final List<int> seeds = forcedSeed != null
        ? <int>[forcedSeed]
        : runs == 10
        ? standardSolverSeeds(levelNum)
        : List<int>.generate(runs, (int i) => solverSeedForRun(levelNum, i));

    _running = true;
    _cancelRequested = false;
    _showSummaryOnFinish = true;
    _lastLevelNum = levelNum;
    _lastForcedSeed = forcedSeed;
    _lastRunCount = runs;
    _lastRunMode = _LastSolverRunMode.fastRun;
    _currentSeed = seeds.isEmpty ? null : seeds.first;
    _results.clear();
    _resultSummary = null;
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

  /// Cancels an active run and starts the same configured fast run again.
  Future<void> restartLastRun() async {
    final int? levelNum = _lastLevelNum;
    if (levelNum == null) return;
    if (_lastRunMode == _LastSolverRunMode.autoSolve) {
      final int? seed = _lastForcedSeed;
      if (seed != null) {
        await startAutoSolve(levelNum: levelNum, seed: seed);
      }
      return;
    }
    if (_running) {
      _cancelRequested = true;
      _showSummaryOnFinish = false;
      _game?.overlays.remove(GameScreen.startDialogKey);
      final Future<void>? pending = _activeRun;
      if (pending != null) await pending;
    }
    await start(
      levelNum: levelNum,
      forcedSeed: _lastForcedSeed,
      runs: _lastRunCount,
    );
  }

  /// Stops an active fast run. When [showSummary] is true, shows its partial
  /// summary in the normal win/loss overlay once the loop exits.
  void stop({bool showSummary = true}) {
    if (!_running) return;
    _cancelRequested = true;
    _showSummaryOnFinish = showSummary;
    _game?.overlays.remove(GameScreen.startDialogKey);
    notifyListeners();
  }

  /// Stops an active fast run cleanly (without showing a summary) and
  /// resets the current level back into a fresh live run.
  Future<void> stopAndReset() async {
    _cancelRequested = true;
    _showSummaryOnFinish = false;
    _game?.overlays.remove(GameScreen.startDialogKey);
    final Future<void>? pending = _activeRun;
    if (pending != null) {
      await pending;
    }
    final CustomGame? g = _game;
    if (g == null) return;
    final int levelNum = g.level.number;
    final int seed =
        _currentSeed ?? _lastForcedSeed ?? defaultSolverSeed(levelNum);
    clearResultSummary();
    _results.clear();
    await resetGame(
      levelNum: levelNum,
      deterministicSeed: seed,
    );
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
        _currentSeed = seed;
        _status = 'Running L$levelNum ${idx + 1}/${seeds.length} seed=$seed...';
        notifyListeners();

        // Tear down the previous CustomGame + CustomWorld + Box2D world and
        // bring up a completely fresh instance so every run starts identically
        // to Run 1 (worldResetCount == 1 after the single reset below).
        final CustomGame runGame = await rebuildGame(levelNum: levelNum);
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
          if (!FlameSolverAdapter.printAllSolverLogs) {
            for (final String l in f.logs) {
              if (FlameSolverAdapter.shouldPrintSolverLog(l)) {
                // ignore: avoid_print
                print(l);
              }
            }
          }
        }
        _status = _cancelRequested ? 'Stopped. $summary' : 'Done. $summary';
        _resultSummary = '${_results.join('\n')}\n$summary';
      } else {
        _status = 'Stopped.';
      }
    } finally {
      FlameSolverAdapter.logCaptureBuffer = null;
      try {
        if (_cancelRequested &&
            _showSummaryOnFinish &&
            _rebuildGame != null &&
            _lastLevelNum != null) {
          final int seed =
              _currentSeed ?? defaultSolverSeed(_lastLevelNum!);
          final CustomGame resetGame = await rebuildGame(
            levelNum: _lastLevelNum!,
          );
          resetGame.dialogs.clean();
          resetGame.playState = PlayState.levelChooseScreen;
          await resetGame.reset(deterministicSeed: seed);
          resetGame.playState = PlayState.levelChooseScreen;
        }
      } finally {
        _game?.fastRunnerActive = false;
        _running = false;
        final bool showSummary = _showSummaryOnFinish;
        if (!showSummary) _resultSummary = null;
        _activeRun = null;
        notifyListeners();
        if (showSummary) {
          if (completed == 0) {
            _game?.dialogs.switchTo(GameScreen.startDialogKey);
          } else {
            _game?.dialogs.switchTo(
              wins == completed
                  ? GameScreen.wonDialogKey
                  : GameScreen.loseDialogKey,
            );
          }
        }
      }
    }
  }
}
