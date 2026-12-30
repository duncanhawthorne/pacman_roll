// Headless Forge2D full-level (L1-L10) regression suite.
// For fast repeat runs (skipping native C++ hook recompilation on Windows),
// see `test/solver/README.md`.
@Tags(<String>['full-levels'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:pacman_roll/flame_game/maze/maze_layout.dart';
import 'package:pacman_roll/level_selection/levels.dart';

import 'headless_world.dart';

void main() {
  final MazeLayout p1 = mainGameMazeLayout();

  group('Full-level L1-L10 headless regression suite', () {
    for (int levelNum = 1; levelNum <= 10; levelNum++) {
      test('Level $levelNum (10 seeded runs)', () {
        const int trials = 10;
        final int? forcedSeed = solverSeedOverride;
        final List<int> seeds = forcedSeed != null
            ? <int>[forcedSeed]
            : List<int>.generate(trials, (int i) => 1000 + levelNum * 100 + i);
        int wins = 0;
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
          final HeadlessSimResult res = runHeadlessSimulation(world);
          if (res.won) {
            wins++;
          } else {
            failedSeeds.add(res.seed);
            firstFailure ??= res;
          }
          totalDeaths += res.deaths;
          totalRem += res.remainingPellets;
          totalSec += res.elapsedSec;
        }

        final int runCount = seeds.length;
        final String seedsStr = forcedSeed != null
            ? 'seed=$forcedSeed'
            : 'seeds=${seeds.first}..${seeds.last}';
        final String failStr = failedSeeds.isEmpty
            ? ''
            : ' failedSeeds=$failedSeeds';
        // ignore: avoid_print
        print(
          '[L$levelNum] wins=$wins/$runCount ($seedsStr) '
          'avgDeaths=${(totalDeaths / runCount).toStringAsFixed(2)} '
          'avgRem=${(totalRem / runCount).toStringAsFixed(1)} '
          'avgTime=${(totalSec / runCount).toStringAsFixed(1)}s$failStr',
        );

        final int minWins = forcedSeed != null ? 1 : (levelNum <= 6 ? 9 : 5);
        if (wins < minWins && firstFailure != null) {
          // ignore: avoid_print
          print(
            '--- [L$levelNum FAILED seed=${firstFailure.seed} '
            'rem=${firstFailure.remainingPellets} d=${firstFailure.deaths} '
            't=${firstFailure.elapsedSec.toStringAsFixed(1)}s] ---\n'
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
      });
    }
  });
}
