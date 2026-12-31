// Headless Forge2D mini-maze regression suite.
// For fast repeat runs (skipping native C++ hook recompilation on Windows),
// see `test/solver/README.md`.
import 'package:flame_forge2d/flame_forge2d.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pacman_roll/flame_game/maze/maze_layout.dart';
import 'package:pacman_roll/flame_game/maze/mini_test_mazes.dart';
import 'package:pacman_roll/level_selection/levels.dart';

import 'headless_world.dart';

void _expectAtLeastWins({
  required String name,
  required int trials,
  required int minWins,
  required HeadlessWorld Function(int seed) buildWorld,
  bool Function(HeadlessSimResult res)? extraCheck,
}) {
  final int? forcedSeed = solverSeedOverride;
  final List<int> seeds = forcedSeed != null
      ? <int>[forcedSeed]
      : List<int>.generate(trials, (int i) => 100 + i);
  int wins = 0;
  double totalSec = 0;
  int totalDeaths = 0;
  final List<int> failedSeeds = <int>[];
  HeadlessSimResult? firstFailure;
  for (final int seed in seeds) {
    final HeadlessWorld world = buildWorld(seed);
    final HeadlessSimResult res = runHeadlessSimulation(world);
    totalSec += res.elapsedSec;
    totalDeaths += res.deaths;
    final bool ok = res.won && (extraCheck == null || extraCheck(res));
    if (ok) {
      wins++;
    } else {
      failedSeeds.add(res.seed);
      firstFailure ??= res;
    }
  }
  final int runCount = seeds.length;
  final int requiredWins = forcedSeed != null ? 1 : minWins;
  final String avgSec = (totalSec / runCount).toStringAsFixed(1);
  final String seedsStr = forcedSeed != null
      ? 'seed=$forcedSeed'
      : 'seeds=${seeds.first}..${seeds.last}';
  final String failStr = failedSeeds.isEmpty ? '' : ' failedSeeds=$failedSeeds';
  // ignore: avoid_print
  print(
    '[$name] $wins/$runCount passed ($seedsStr, avgTime=${avgSec}s, '
    'deaths=$totalDeaths$failStr)',
  );
  if (wins < requiredWins && firstFailure != null) {
    // ignore: avoid_print
    print(
      '--- [$name FAILED seed=${firstFailure.seed} '
      'rem=${firstFailure.remainingPellets} d=${firstFailure.deaths} '
      't=${firstFailure.elapsedSec.toStringAsFixed(1)}s] ---\n'
      '${firstFailure.logs.join('\n')}\n'
      '--- [END $name seed=${firstFailure.seed}] ---',
    );
  }
  expect(
    wins,
    greaterThanOrEqualTo(requiredWins),
    reason:
        '$name passed only $wins/$runCount '
        '(required >= $requiredWins/$runCount$failStr)',
  );
}

void main() {
  setUpAll(() async {
    await initializeForge2D();
  });

  group('Mini-maze headless solver suite (9/10 gate)', () {
    for (final MiniTestMaze m in miniTestMazes) {
      test(m.testName, () {
        final MazeLayout layout = decodeMiniMaze(m.encoded);
        final GameLevel level = levels.getLevel(m.id);

        Vector2? pacPos;
        List<Vector2>? ghostPos;
        if (m.customPacmanCell != null || m.customGhostCells != null) {
          final HeadlessWorld probe = HeadlessWorld(
            layout: layout,
            level: level,
          );
          if (m.customPacmanCell != null) {
            pacPos = probe.locationOfIJ(
              m.customPacmanCell!.$1,
              m.customPacmanCell!.$2,
              ioffset: 0.5,
              joffset: 0.5,
            );
          }
          if (m.customGhostCells != null) {
            ghostPos = m.customGhostCells!
                .map(
                  ((int, int) rc) => probe.locationOfIJ(
                    rc.$1,
                    rc.$2,
                    ioffset: 0.5,
                    joffset: 0.5,
                  ),
                )
                .toList(growable: false);
          }
          probe.dispose();
        }

        _expectAtLeastWins(
          name: m.logName,
          trials: 10,
          minWins: m.minWins,
          buildWorld: (int seed) => HeadlessWorld(
            layout: layout,
            level: level,
            customPacmanPosition: pacPos,
            customGhostPositions: ghostPos,
            maxSimSeconds: m.maxSimSeconds,
            seed: seed,
          ),
          extraCheck: m.requireZeroDeaths
              ? (HeadlessSimResult res) => res.deaths == 0
              : null,
        );
      });
    }
  });
}
