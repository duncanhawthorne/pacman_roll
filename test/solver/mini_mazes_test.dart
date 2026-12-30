// Headless Forge2D mini-maze regression suite.
// For fast repeat runs (skipping native C++ hook recompilation on Windows),
// see `test/solver/README.md`.
import 'package:flame/components.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pacman_roll/flame_game/maze/maze_layout.dart';
import 'package:pacman_roll/level_selection/levels.dart';

import 'headless_world.dart';

GameLevel _customLevel({
  int number = 2,
  int maxAllowedDeaths = 2,
  bool multipleSpawningGhosts = false,
  int ghostSpawnTimerLength = -1,
  bool homingGhosts = false,
  int numStartingGhosts = 1,
}) {
  final GameLevel base = levels.getLevel(number);
  return (
    number: number,
    maxAllowedDeaths: maxAllowedDeaths,
    superPelletsEnabled: false,
    multipleSpawningGhosts: multipleSpawningGhosts,
    ghostSpawnTimerLength: ghostSpawnTimerLength,
    homingGhosts: homingGhosts,
    isTutorial: false,
    levelSpeed: base.levelSpeed,
    ghostScaredTimeFactor: base.ghostScaredTimeFactor,
    spinSpeedFactor: base.spinSpeedFactor,
    numStartingGhosts: numStartingGhosts,
    levelString: 'L$number',
    infLives: false,
  );
}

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
  expect(
    wins,
    greaterThanOrEqualTo(requiredWins),
    reason:
        '$name passed only $wins/$runCount '
        '(required >= $requiredWins/$runCount$failStr)',
  );
}

void main() {
  group('Mini-maze headless solver suite (9/10 gate)', () {
    test('1. Corner & mid-corridor turns (0 ghosts)', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '11111111111111',
        '10000000000001',
        '10000000000001',
        '10011100111001',
        '10011100111001',
        '10000000000001',
        '10000000000001',
        '11110011001111',
        '10000080000001',
        '10000040000001',
        '11111111111111',
      ]);
      _expectAtLeastWins(
        name: '1-turns',
        trials: 10,
        minWins: 10,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(
            number: 1,
            numStartingGhosts: 0,
            maxAllowedDeaths: 1,
          ),
          maxSimSeconds: 25.0,
          seed: seed,
        ),
        extraCheck: (HeadlessSimResult res) => res.deaths == 0,
      );
    });

    test('2. Portal wrap-around conservation', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '11111111111111',
        '10000000000001',
        '10000000000001',
        '11110011001111',
        '00000000000000',
        '00000000000000',
        '11110011001111',
        '10000080000001',
        '10000040000001',
        '11111111111111',
      ]);
      final HeadlessWorld probe = HeadlessWorld(
        layout: layout,
        level: _customLevel(),
      );
      final Vector2 ghostPos = probe.locationOfIJ(
        1,
        2,
        ioffset: 0.5,
        joffset: 0.5,
      );
      probe.dispose();
      _expectAtLeastWins(
        name: '2-portal',
        trials: 10,
        minWins: 9,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(),
          customGhostPositions: <Vector2>[ghostPos],
          maxSimSeconds: 30.0,
          seed: seed,
        ),
      );
    });

    test('3. Straightaway ghost-ahead braking & evasion', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '1111111111111111',
        '1000000000000001',
        '1000000000000001',
        '1001110011110001',
        '1001110011110001',
        '1000000000000001',
        '1000000000000001',
        '1111111111111111',
      ]);
      final HeadlessWorld probe = HeadlessWorld(
        layout: layout,
        level: _customLevel(),
      );
      final Vector2 pacPos = probe.locationOfIJ(
        1,
        2,
        ioffset: 0.5,
        joffset: 0.5,
      );
      final Vector2 ghostPos = probe.locationOfIJ(
        1,
        12,
        ioffset: 0.5,
        joffset: 0.5,
      );
      probe.dispose();
      _expectAtLeastWins(
        name: '3-straightaway',
        trials: 10,
        minWins: 9,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(),
          customPacmanPosition: pacPos,
          customGhostPositions: <Vector2>[ghostPos],
          maxSimSeconds: 30.0,
          seed: seed,
        ),
      );
    });

    test('4. Corridor herding & skimming over vertical shafts', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '1111111111111111',
        '1000000000000001',
        '1000000000000001',
        '1110011111001111',
        '1110011111001111',
        '1000000000000001',
        '1000000000000001',
        '1110011111001111',
        '1000000000000001',
        '1000000000000001',
        '1111111111111111',
      ]);
      final HeadlessWorld probe = HeadlessWorld(
        layout: layout,
        level: _customLevel(),
      );
      final Vector2 pacPos = probe.locationOfIJ(
        1,
        2,
        ioffset: 0.5,
        joffset: 0.5,
      );
      final List<Vector2> gPos = <Vector2>[
        probe.locationOfIJ(8, 4, ioffset: 0.5, joffset: 0.5),
        probe.locationOfIJ(8, 10, ioffset: 0.5, joffset: 0.5),
      ];
      probe.dispose();
      _expectAtLeastWins(
        name: '4-herding',
        trials: 10,
        minWins: 9,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(),
          customPacmanPosition: pacPos,
          customGhostPositions: gPos,
          maxSimSeconds: 35.0,
          seed: seed,
        ),
      );
    });

    test('5. Fixed-spawner cage pocket clear', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '1111111111111111',
        '1000000000000001',
        '1000000000000001',
        '1001110011110001',
        '1000000000000001',
        '1000000700000001',
        '1001112221110001',
        '1001112921110001',
        '1000000000000001',
        '1000000800000001',
        '1111111111111111',
      ]);
      _expectAtLeastWins(
        name: '5-fixed-spawner',
        trials: 10,
        minWins: 9,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(
            number: 6,
            multipleSpawningGhosts: true,
            ghostSpawnTimerLength: 5,
            maxAllowedDeaths: 3,
          ),
          maxSimSeconds: 40.0,
          seed: seed,
        ),
      );
    });

    test('6. Homing spawn anti-dwell continuous loop', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '1111111111111111',
        '1000000000000001',
        '1000000000000001',
        '1001110011110001',
        '1001110011110001',
        '1000000000000001',
        '1000000000000001',
        '1001112921110001',
        '1000000000000001',
        '1000000800000001',
        '1111111111111111',
      ]);
      _expectAtLeastWins(
        name: '6-homing-loop',
        trials: 10,
        minWins: 9,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(
            number: 10,
            multipleSpawningGhosts: true,
            homingGhosts: true,
            ghostSpawnTimerLength: 3,
            maxAllowedDeaths: 3,
          ),
          maxSimSeconds: 40.0,
          seed: seed,
        ),
      );
    });

    test('7. Corner-pinned vertical column funneling (L10)', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '1111111111111111',
        '1000000000000001',
        '1000000000000001',
        '1111111001111111',
        '1111111001111111',
        '1111111001111111',
        '1111111001111111',
        '1111111001111111',
        '1000000000000001',
        '1000000000000001',
        '1111111111111111',
      ]);
      final HeadlessWorld probe = HeadlessWorld(
        layout: layout,
        level: _customLevel(number: 10, homingGhosts: true),
      );
      final Vector2 pacPos = probe.locationOfIJ(
        1,
        13,
        ioffset: 0.5,
        joffset: 0.5,
      );
      final Vector2 ghostPos = probe.locationOfIJ(
        1,
        5,
        ioffset: 0.5,
        joffset: 0.5,
      );
      probe.dispose();
      _expectAtLeastWins(
        name: '7-column-funnel',
        trials: 10,
        minWins: 9,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(number: 10, homingGhosts: true),
          customPacmanPosition: pacPos,
          customGhostPositions: <Vector2>[ghostPos],
          maxSimSeconds: 35.0,
          seed: seed,
        ),
      );
    });

    test('8. Pinch / dead-end escape (2-stage MPC)', () {
      final MazeLayout layout = decodeMiniMaze(const <String>[
        '1111111111111111',
        '1000000000000001',
        '1000000000000001',
        '1001110011110001',
        '1001110011110001',
        '1000000000000001',
        '1000000000000001',
        '1111110011111111',
        '1111110011111111',
        '1111111111111111',
      ]);
      final HeadlessWorld probe = HeadlessWorld(
        layout: layout,
        level: _customLevel(),
      );
      final Vector2 pacPos = probe.locationOfIJ(
        5,
        6,
        ioffset: 0.5,
        joffset: 0.5,
      );
      final List<Vector2> gPos = <Vector2>[
        probe.locationOfIJ(5, 2, ioffset: 0.5, joffset: 0.5),
        probe.locationOfIJ(5, 11, ioffset: 0.5, joffset: 0.5),
      ];
      probe.dispose();
      _expectAtLeastWins(
        name: '8-pinch-escape',
        trials: 10,
        minWins: 9,
        buildWorld: (int seed) => HeadlessWorld(
          layout: layout,
          level: _customLevel(),
          customPacmanPosition: pacPos,
          customGhostPositions: gPos,
          maxSimSeconds: 30.0,
          seed: seed,
        ),
      );
    });
  });
}
