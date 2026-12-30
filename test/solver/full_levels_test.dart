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
        int wins = 0;
        int totalDeaths = 0;
        int totalRem = 0;
        double totalSec = 0;

        for (int i = 0; i < trials; i++) {
          final HeadlessWorld world = HeadlessWorld(
            layout: p1,
            level: levels.getLevel(levelNum),
            useScriptedOpening: true,
            maxSimSeconds: 180.0,
            seed: 1000 + levelNum * 100 + i,
          );
          final HeadlessSimResult res = runHeadlessSimulation(world);
          if (res.won) wins++;
          totalDeaths += res.deaths;
          totalRem += res.remainingPellets;
          totalSec += res.elapsedSec;
        }

        // ignore: avoid_print
        print(
          '[L$levelNum] wins=$wins/$trials '
          'avgDeaths=${(totalDeaths / trials).toStringAsFixed(2)} '
          'avgRem=${(totalRem / trials).toStringAsFixed(1)} '
          'avgTime=${(totalSec / trials).toStringAsFixed(1)}s',
        );

        final int minWins = levelNum <= 6 ? 9 : 5;
        expect(
          wins,
          greaterThanOrEqualTo(minWins),
          reason: 'Level $levelNum won $wins/$trials (expected >= $minWins)',
        );
      });
    }
  });
}
