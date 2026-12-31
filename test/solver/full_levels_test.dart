// Headless Forge2D full-level (L1-L10) regression suite.
// Single level:  fvm flutter test --no-pub -r expanded --dart-define=SOLVER_LEVEL=6 test/solver/full_levels_test.dart
// Single seed:   add --dart-define=SOLVER_SEED=1600
// For fast repeat runs (skipping native C++ hook recompilation on Windows),
// see `test/solver/README.md`.
@Tags(<String>['full-levels'])
library;

import 'package:flame_forge2d/flame_forge2d.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pacman_roll/flame_game/maze/maze_layout.dart';
import 'package:pacman_roll/level_selection/levels.dart';

import 'headless_world.dart';

/// Optional single-level override via `--dart-define=SOLVER_LEVEL=<1..10>`.
int? get _solverLevelOverride {
  const String raw = String.fromEnvironment('SOLVER_LEVEL');
  if (raw.isEmpty) return null;
  return int.tryParse(raw);
}

void main() {
  setUpAll(() async {
    await initializeForge2D();
  });
  final MazeLayout p1 = mainGameMazeLayout();
  final int? forcedLevel = _solverLevelOverride;
  final List<int> levelsToRun = forcedLevel != null
      ? <int>[forcedLevel]
      : List<int>.generate(10, (int i) => i + 1);

  group('Full-level L1-L10 headless regression suite', () {
    for (final int levelNum in levelsToRun) {
      test('Level $levelNum (10 seeded runs)', () {
        const int trials = 10;
        final int? forcedSeed = solverSeedOverride;
        final List<int> seeds = forcedSeed != null
            ? <int>[forcedSeed]
            : List<int>.generate(trials, (int i) => 1000 + levelNum * 100 + i);
        final int runCount = seeds.length;
        final int minWins = forcedSeed != null ? 1 : 8;
        final int maxFailures = runCount - minWins;
        int wins = 0;
        int completed = 0;
        int totalDeaths = 0;
        int totalRem = 0;
        double totalSec = 0;
        final List<int> failedSeeds = <int>[];
        HeadlessSimResult? firstFailure;

        for (final int seed in seeds) {
          final HeadlessWorld world = HeadlessWorld(
            layout: p1,
            level: levels.getLevel(levelNum),
            useScriptedOpening: true,
            maxSimSeconds: 180.0,
            seed: seed,
          );
          final HeadlessSimResult res = runHeadlessSimulation(
            world,
            maxWallSeconds: 120.0,
          );
          completed++;
          if (res.won) {
            wins++;
          } else {
            failedSeeds.add(res.seed);
            firstFailure ??= res;
          }
          totalDeaths += res.deaths;
          totalRem += res.remainingPellets;
          totalSec += res.elapsedSec;
          final String status = res.won
              ? 'WIN'
              : (res.wallTimedOut ? 'WALL_TIMEOUT' : 'FAIL');
          // ignore: avoid_print
          print(
            '  [L$levelNum $completed/$runCount seed=${res.seed}] $status '
            'wall=${res.wallSec.toStringAsFixed(1)}s '
            'sim=${res.elapsedSec.toStringAsFixed(1)}s '
            'rem=${res.remainingPellets} d=${res.deaths}',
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
          '[L$levelNum] wins=$wins/$completed ($seedsStr) '
          'avgDeaths=${(totalDeaths / completed).toStringAsFixed(2)} '
          'avgRem=${(totalRem / completed).toStringAsFixed(1)} '
          'avgTime=${(totalSec / completed).toStringAsFixed(1)}s$failStr',
        );

        if (wins < minWins && firstFailure != null) {
          // ignore: avoid_print
          print(
            '--- [L$levelNum FAILED seed=${firstFailure.seed} '
            'rem=${firstFailure.remainingPellets} d=${firstFailure.deaths} '
            't=${firstFailure.elapsedSec.toStringAsFixed(1)}s '
            'wall=${firstFailure.wallSec.toStringAsFixed(1)}s] ---\n'
            '${firstFailure.logs.join('\n')}\n'
            '--- [END L$levelNum seed=${firstFailure.seed}] ---',
          );
        }
        expect(
          wins,
          greaterThanOrEqualTo(minWins),
          reason:
              'Level $levelNum won $wins/$runCount '
              '(expected >= $minWins$failStr)',
        );
      }, timeout: const Timeout(Duration(minutes: 25)));
    }
  });
}
