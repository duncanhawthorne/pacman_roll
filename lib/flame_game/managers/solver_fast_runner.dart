import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../level_selection/levels.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import 'solver/flame_solver_adapter.dart';

/// Persistent controller for the debug-only in-browser fast batch runner.
///
/// Lives on [CustomGame] so the fast-run loop keeps executing after the
/// configuration dialog is hidden, can be paused/stopped/reset from the
/// top-left hamburger menu (`LevelChooseDialog`), and automatically pops the
/// results dialog back up when finished.
class SolverFastRunner extends ChangeNotifier {
  SolverFastRunner(this.game);

  final CustomGame game;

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

  Future<void> _pumpLifecycle({int steps = 10}) async {
    for (int i = 0; i < steps; i++) {
      game.fastRunnerStep(0);
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Starts a fast deterministic run or batch on [levelNum].
  ///
  /// When [forcedSeed] is non-null, strictly runs that single seed regardless
  /// of [runs]. Immediately hides all dialog overlays so the live game is
  /// visible during execution, then pops up [GameScreen.fastRunnerDialogKey]
  /// when done (unless cancelled via [stopAndReset] or `showResultsDialog: false`).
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
    game.dialogs.clean();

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
    game.overlays.remove(GameScreen.startDialogKey);
    notifyListeners();
  }

  /// Stops an active fast run cleanly (without showing the results dialog) and
  /// resets the current level back into a fresh live run.
  Future<void> stopAndReset() async {
    _cancelRequested = true;
    _showResultsOnFinish = false;
    game.overlays.remove(GameScreen.startDialogKey);
    final Future<void>? pending = _activeRun;
    if (pending != null) {
      await pending;
    }
    game.dialogs.clean();
    await game.reset();
    game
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

    // Keep Flame's engine running (isLive == true, live canvas renders!) while
    // blocking rAF from calling `update(dt)` so only `fastRunnerStep` advances
    // physics.
    game.lifecycle.resumeGame();
    game.fastRunnerActive = true;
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
        // cleanly before clearing overlays for the next seed.
        while (!_cancelRequested &&
            game.overlays.isActive(GameScreen.startDialogKey)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (_cancelRequested) break;

        final int seed = seeds[idx];
        _status = 'Running L$levelNum ${idx + 1}/${seeds.length} seed=$seed...';
        notifyListeners();
        await _pumpLifecycle(steps: 10);

        final List<String> logs = <String>[];
        FlameSolverAdapter.logCaptureBuffer = forcedSeed != null ? null : logs;

        bool won = false;
        bool wallTimedOut = false;
        int rem = 0;
        int deaths = 0;
        double simSec = 0;
        double wallSec = 0;

        Future<void> doReset() async {
          final Future<void> resetFuture = game.reset(deterministicSeed: seed);
          bool resetDone = false;
          unawaited(resetFuture.whenComplete(() => resetDone = true));
          while (!resetDone) {
            game.fastRunnerStep(0);
            await Future<void>.delayed(Duration.zero);
          }
          await resetFuture;
          await _pumpLifecycle(steps: 10);
        }

        try {
          game.dialogs.clean();
          // Both regular live Chrome (Play button after startup) and
          // live_game_test.dart (seed 0) start on an odd worldResetCount so
          // Box2D v3's LIFO body-slot allocator assigns the exact same slot
          // order to the starting characters. Skip the redundant reset when
          // already freshly reset on the target level, and align parity on
          // idx == 0 when switching levels or re-running.
          final bool alreadyCleanOnTargetLevel =
              idx == 0 &&
              game.level.number == levelNum &&
              !game.lifecycle.stopwatchStarted &&
              !game.session.isWonOrLost &&
              game.worldResetCount.isOdd;
          if (alreadyCleanOnTargetLevel) {
            game.armDeterministicRun(seed: seed);
          } else {
            game.level = levels.getLevel(levelNum);
            await doReset();
            if (idx == 0 && game.worldResetCount.isEven) {
              await doReset();
            }
          }

          game
            ..playState = PlayState.levelChooseScreen
            ..playState = PlayState.gaming;

          final Stopwatch wallClock = Stopwatch()..start();
          double elapsedSim = 0;
          int step = 0;
          int prevGhostChildren = game.world.ghosts.children.length;
          while (!_cancelRequested &&
              !game.session.isWonOrLost &&
              elapsedSim < maxSimSeconds &&
              wallClock.elapsedMilliseconds < maxWallSeconds * 1000) {
            // Pause stepping cleanly while the user has the hamburger menu open
            // so they can click Stop Run, Reset, or Resume without racing.
            if (game.overlays.isActive(GameScreen.startDialogKey)) {
              wallClock.stop();
              while (!_cancelRequested &&
                  game.overlays.isActive(GameScreen.startDialogKey)) {
                await Future<void>.delayed(const Duration(milliseconds: 50));
              }
              if (_cancelRequested) break;
              wallClock.start();
            }
            final double stepDt = kDeterministicTimestepEnabled
                ? baseDt
                : game.nextDeterministicDt();
            game.fastRunnerStep(stepDt);
            elapsedSim += baseDt;
            step++;
            for (int m = 0; m < 8; m++) {
              await Future<void>.value();
            }
            final int ghostChildren = game.world.ghosts.children.length;
            if (ghostChildren != prevGhostChildren || step % 60 == 0) {
              prevGhostChildren = ghostChildren;
              await Future<void>.delayed(Duration.zero);
            }
          }
          wallClock.stop();
          wallSec = wallClock.elapsedMilliseconds / 1000.0;
          wallTimedOut =
              !game.session.isWonOrLost &&
              wallClock.elapsedMilliseconds >= maxWallSeconds * 1000;
          won = game.world.pellets.winState;
          rem = game.world.pellets.pelletsRemainingNotifier.value;
          deaths = game.session.numberOfDeathsNotifier.value;
          simSec = game.session.stopwatchMilliSeconds / 1000.0;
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
      game.fastRunnerActive = false;
      _running = false;
      final bool showResults = _showResultsOnFinish;
      _activeRun = null;
      notifyListeners();
      if (showResults) {
        game.dialogs.switchTo(GameScreen.fastRunnerDialogKey);
      }
    }
  }
}
