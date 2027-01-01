// Live-game headless Chrome test suite.
// Runs the EXACT production CustomGame + CustomWorld + Pacman + Ghosts +
// Pellets + MazeSolver + DeathReset + DragRotation code inside headless Chrome.
//
// Run Level 6 in headless Chrome:
//   fvm flutter test --no-pub --platform chrome -r expanded --dart-define=SOLVER_LEVEL=6 test/solver/live_game_test.dart
//
// Optional overrides:
//   --dart-define=SOLVER_LEVEL=6    (single level 1..10, default: all 1..10)
//   --dart-define=SOLVER_RUNS=3     (runs per level, default: 10)
//   --dart-define=SOLVER_SEED=1600  (reproduce one exact seeded run)
@Tags(<String>['live-chrome'])
library;

import 'dart:async';
import 'dart:ui' as ui;

import 'package:flame_forge2d/flame_forge2d.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pacman_roll/app_lifecycle/app_lifecycle.dart';
import 'package:pacman_roll/audio/audio_controller.dart';
import 'package:pacman_roll/flame_game/custom_game.dart';
import 'package:pacman_roll/flame_game/game_screen.dart';
import 'package:pacman_roll/flame_game/managers/maze_solver.dart';
import 'package:pacman_roll/flame_game/managers/solver_fast_runner.dart';
import 'package:pacman_roll/flame_game/managers/solver/flame_solver_adapter.dart';
import 'package:pacman_roll/flame_game/maze/maze.dart';
import 'package:pacman_roll/level_selection/levels.dart';
import 'package:pacman_roll/player_progress/player_progress.dart';
import 'package:shared_preferences/shared_preferences.dart';

int? get _solverLevelOverride {
  const String raw = String.fromEnvironment('SOLVER_LEVEL');
  if (raw.isEmpty) return null;
  return int.tryParse(raw);
}

int get _solverRuns {
  const String raw = String.fromEnvironment('SOLVER_RUNS');
  if (raw.isEmpty) return 10;
  return int.tryParse(raw) ?? 10;
}

int? get _solverSeedOverride {
  const String raw = String.fromEnvironment('SOLVER_SEED');
  if (raw.isEmpty) return null;
  return int.tryParse(raw);
}

Future<void> _pumpGameLifecycle(CustomGame game, {int steps = 20}) async {
  for (int i = 0; i < steps; i++) {
    game.update(0);
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _seedStubImages(CustomGame game) async {
  for (final String name in const <String>[
    'eyes.png',
    'ghost1.png',
    'ghost2.png',
    'ghost3.png',
    'ghostscared1.png',
    'ghostscared2.png',
  ]) {
    for (final String key in <String>[name, 'assets/images/$name']) {
      if (!game.images.containsKey(key)) {
        final ui.PictureRecorder recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawRect(const Rect.fromLTWH(0, 0, 1, 1), Paint());
        final ui.Picture picture = recorder.endRecording();
        final ui.Image stub = await picture.toImage(1, 1);
        game.images.add(key, stub);
      }
    }
  }
}

Future<CustomGame> _createFreshTestGame({
  required int levelNum,
  required PlayerProgress playerProgress,
  required AudioController audioController,
  required AppLifecycleStateNotifier lifecycleNotifier,
}) async {
  final CustomGame g = CustomGame(
    level: levels.getLevel(levelNum),
    mazeId: Maze.defaultMazeId,
    playerProgress: playerProgress,
    audioController: audioController,
    appLifecycleStateNotifier: lifecycleNotifier,
  );
  for (final String key in const <String>[
    GameScreen.loseDialogKey,
    GameScreen.wonDialogKey,
    GameScreen.startDialogKey,
    GameScreen.tutorialDialogKey,
    GameScreen.resetDialogKey,
    GameScreen.beginDialogKey,
    GameScreen.topOverlayKey,
    GameScreen.debugDialogKey,
  ]) {
    g.overlays.addEntry(key, (_, _) => const SizedBox.shrink());
  }
  await _seedStubImages(g);
  g.onGameResize(Vector2(600, 600));
  // ignore: invalid_use_of_internal_member
  await g.load();
  // ignore: invalid_use_of_internal_member
  g.mount();
  // Pump lifecycle events until the world and all wrappers mount.
  for (int i = 0; i < 200 && !g.world.isMounted; i++) {
    g.update(0);
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(g.world.isMounted, isTrue, reason: 'CustomWorld failed to mount');
  await _pumpGameLifecycle(g, steps: 20);
  return g;
}

Future<void> _disposeTestGame(CustomGame g) async {
  g.prepareForTestRebuild();
  g.world.ghosts.ghostSiren.cancelSirenVolumeUpdaterTimer();
  g.removeAll(g.children.toList());
  for (int i = 0; i < 4; i++) {
    g.processLifecycleEvents();
  }
  await g.onRemove();
  CustomGame.disposeInstanceForTest();
}

void main() {
  AudioController? audioController;
  PlayerProgress? playerProgress;
  AppLifecycleStateNotifier? lifecycleNotifier;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    MazeSolver.enabled = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await initializeForge2D();
    audioController = AudioController()..forceMute = true;
    playerProgress = PlayerProgress();
    lifecycleNotifier = AppLifecycleStateNotifier(AppLifecycleState.resumed);
  });

  final int? forcedLevel = _solverLevelOverride;
  final List<int> levelsToRun = forcedLevel != null
      ? <int>[forcedLevel]
      : List<int>.generate(10, (int i) => i + 1);

  group('Live CustomGame headless Chrome suite', () {
    for (final int levelNum in levelsToRun) {
      test('Level $levelNum ($_solverRuns live runs)', () async {
        final int? forcedSeed = _solverSeedOverride;
        final List<int> seeds = forcedSeed != null
            ? <int>[forcedSeed]
            : List<int>.generate(
                _solverRuns,
                (int i) => solverSeedForRun(levelNum, i),
              );
        final int runCount = seeds.length;
        final int minWins = forcedSeed != null ? 1 : (runCount * 0.8).ceil();
        final int maxFailures = runCount - minWins;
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
        final List<String> allFailureSummaries = <String>[];

        for (final int seed in seeds) {
          // Tear down and spin up a completely fresh CustomGame + CustomWorld
          // + Box2D world per seed so every seed matches Run 1 identically.
          final CustomGame game = await _createFreshTestGame(
            levelNum: levelNum,
            playerProgress: playerProgress!,
            audioController: audioController!,
            lifecycleNotifier: lifecycleNotifier!,
          );
          await _pumpGameLifecycle(game, steps: 10);
          final List<String> logs = <String>[];
          // When debugging a single forced seed, stream all solver logs
          // directly to the console instead of buffering only for failures.
          FlameSolverAdapter.logCaptureBuffer = forcedSeed != null
              ? null
              : logs;

          bool won = false;
          bool wallTimedOut = false;
          int rem = 0;
          int deaths = 0;
          double simSec = 0;
          double wallSec = 0;

          try {
            game.dialogs.clean();
            game.level = levels.getLevel(levelNum);
            // Reset arms the exact same global `random` + dt jitter RNGs via
            // CustomGame.armDeterministicRun(seed: seed) as main Chrome mode.
            final Future<void> resetFuture = game.reset(
              deterministicSeed: seed,
            );
            bool resetDone = false;
            unawaited(resetFuture.whenComplete(() => resetDone = true));
            while (!resetDone) {
              game.update(0);
              await Future<void>.delayed(Duration.zero);
            }
            await resetFuture;
            await _pumpGameLifecycle(game, steps: 10);

            // Transition through levelChooseScreen -> gaming so _startGame()
            // runs identically to pressing Play in the live UI.
            game
              ..playState = PlayState.levelChooseScreen
              ..playState = PlayState.gaming;

            final Stopwatch wallClock = Stopwatch()..start();
            int gameUpdateUs = 0;
            int yieldUs = 0;
            double elapsedSim = 0;
            int step = 0;
            int prevGhostChildren = game.world.ghosts.children.length;
            while (!game.session.isWonOrLost &&
                elapsedSim < maxSimSeconds &&
                wallClock.elapsedMilliseconds < maxWallSeconds * 1000) {
              // When kDeterministicTimestepEnabled is true, CustomGame.update
              // pulls nextDeterministicDt() internally; otherwise pull it here.
              final double stepDt = kDeterministicTimestepEnabled
                  ? baseDt
                  : game.nextDeterministicDt();
              final int tUpd = MazeSolver.profilingEnabled
                  ? wallClock.elapsedMicroseconds
                  : 0;
              game.update(stepDt);
              if (MazeSolver.profilingEnabled) {
                gameUpdateUs += wallClock.elapsedMicroseconds - tUpd;
              }
              elapsedSim += baseDt;
              step++;
              // Flush microtasks every frame, and also yield one event-loop
              // turn whenever a new ghost is spawned so its async onLoad()
              // completes before the next frame just like main Chrome's rAF.
              final int tYld = MazeSolver.profilingEnabled
                  ? wallClock.elapsedMicroseconds
                  : 0;
              for (int m = 0; m < 8; m++) {
                await Future<void>.value();
              }
              final int ghostChildren = game.world.ghosts.children.length;
              if (ghostChildren != prevGhostChildren || step % 60 == 0) {
                prevGhostChildren = ghostChildren;
                await Future<void>.delayed(Duration.zero);
              }
              if (MazeSolver.profilingEnabled) {
                yieldUs += wallClock.elapsedMicroseconds - tYld;
              }
            }
            wallClock.stop();
            if (MazeSolver.profilingEnabled) {
              // ignore: avoid_print
              print(
                game.world.mazeSolver.formatProfileReport(
                  gameUpdateUs: gameUpdateUs,
                  yieldUs: yieldUs,
                  wallUs: wallClock.elapsedMicroseconds,
                  totalFrames: step,
                ),
              );
            }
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
            await _disposeTestGame(game);
          }

          completed++;
          if (won) {
            wins++;
          } else {
            failedSeeds.add(seed);
            final String header =
                'LIVE L$levelNum FAILED seed=$seed rem=$rem d=$deaths '
                't=${simSec.toStringAsFixed(1)}s '
                'wall=${wallSec.toStringAsFixed(1)}s';
            // Collect compact death + summary lines for EVERY failed seed.
            final List<String> keyLines = logs
                .where(
                  (String l) =>
                      l.contains('EVT=DEATH') ||
                      l.contains('EVT=LOSE') ||
                      l.contains('SLV SUMMARY'),
                )
                .toList();
            allFailureSummaries.add(
              '  [$header]\n${keyLines.map((String l) => '    $l').join('\n')}',
            );
            if (detailedFailures.length < 2) {
              detailedFailures.add((header: header, logs: logs));
            }
          }
          totalDeaths += deaths;
          totalRem += rem;
          totalSimSec += simSec;

          final String status = won
              ? 'WIN'
              : (wallTimedOut ? 'WALL_TIMEOUT' : 'FAIL');
          // ignore: avoid_print
          print(
            '  [LIVE L$levelNum $completed/$runCount seed=$seed] $status '
            'wall=${wallSec.toStringAsFixed(1)}s '
            'sim=${simSec.toStringAsFixed(1)}s rem=$rem d=$deaths',
          );

          if (failedSeeds.length > maxFailures) {
            break;
          }
        }

        final String seedsStr = forcedSeed != null
            ? 'seed=$forcedSeed'
            : 'seeds=${seeds.first}..${seeds.last}';
        final String failStr = failedSeeds.isEmpty
            ? ''
            : ' failedSeeds=$failedSeeds';
        // ignore: avoid_print
        print(
          '[LIVE L$levelNum] wins=$wins/$completed ($seedsStr) '
          'avgDeaths=${(totalDeaths / completed).toStringAsFixed(2)} '
          'avgRem=${(totalRem / completed).toStringAsFixed(1)} '
          'avgTime=${(totalSimSec / completed).toStringAsFixed(1)}s$failStr',
        );

        if (wins < minWins && allFailureSummaries.isNotEmpty) {
          // ignore: avoid_print
          print(
            '=== [ALL FAILED SEEDS OVERVIEW L$levelNum] ===\n'
            '${allFailureSummaries.join('\n')}\n'
            '=== [END OVERVIEW] ===',
          );
          for (final ({String header, List<String> logs}) f
              in detailedFailures) {
            // ignore: avoid_print
            print(
              '--- [${f.header}] ---\n'
              '${f.logs.join('\n')}\n'
              '--- [END ${f.header}] ---',
            );
          }
        }

        expect(
          wins,
          greaterThanOrEqualTo(minWins),
          reason:
              'Live Chrome Level $levelNum won $wins/$runCount '
              '(expected >= $minWins$failStr)',
        );
      }, timeout: const Timeout(Duration(minutes: 25)));
    }
  });
}
