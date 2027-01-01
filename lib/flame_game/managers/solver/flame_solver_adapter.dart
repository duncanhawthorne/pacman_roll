import 'package:flame/components.dart';
import 'package:flutter/foundation.dart';

import '../../components/ghost.dart';
import '../../components/pacman.dart';
import '../../components/pellet.dart';
import '../../components/sprite_character.dart';
import '../../components/super_pellet.dart';
import '../../custom_game.dart';
import '../../custom_world.dart';
import '../../maze/maze.dart';
import '../../maze/mini_test_mazes.dart';
import '../maze_solver.dart';
import 'solver_world_adapter.dart';

/// Adapts the live Flame [CustomGame] / [CustomWorld] to the shared pure-Dart
/// [SolverWorldAdapter] interface used by [MazeSolverCore].
class FlameSolverAdapter implements SolverWorldAdapter {
  FlameSolverAdapter({required this.game, required this.world});

  final CustomGame game;
  final CustomWorld world;

  @override
  int get mazeId => maze.mazeId;

  @override
  int get layoutRows => maze.layout.length;

  @override
  int get layoutCols => maze.layout.lengthH;

  @override
  bool wallAt(int i, int j) => maze.layout.wallAt(i, j);

  @override
  double get blockWidth => maze.dimensions.blockWidth;

  @override
  Vector2 get ghostStart => maze.dimensions.ghostStart;

  @override
  Vector2 locationOfIJ(
    int i,
    int j, {
    double ioffset = 0,
    double joffset = 0,
    Vector2? output,
  }) {
    return maze.dimensions.locationOfIJ(
      i,
      j,
      ioffset: ioffset,
      joffset: joffset,
      output: output ?? Vector2.zero(),
    );
  }

  @override
  int get levelNumber => game.level.number;

  @override
  double get levelSpeed => game.level.levelSpeed;

  @override
  bool get homingGhosts => game.level.homingGhosts;

  @override
  bool get multipleSpawningGhosts => game.level.multipleSpawningGhosts;

  @override
  int get ghostSpawnTimerLength => game.level.ghostSpawnTimerLength;

  @override
  bool get useScriptedOpening => !isMiniTestMazeId(maze.mazeId);

  @override
  bool get isLive => game.isLive && game.playState == PlayState.gaming;

  @override
  bool get isWonOrLost => game.session.isWonOrLost;

  @override
  bool get winState => world.pellets.winState;

  @override
  int get deaths => game.session.numberOfDeathsNotifier.value;

  @override
  double get stopwatchSec => game.session.stopwatchMilliSeconds / 1000.0;

  @override
  int get pelletsRemaining => world.pellets.pelletsRemainingNotifier.value;

  @override
  SolverPacman? get pacman {
    if (world.pacmans.pacmanList.isEmpty) return null;
    final Pacman pac = world.pacmans.pacmanList.first;
    return (
      position: pac.position,
      velocity: pac.velocity,
      isDead: pac.current == CharacterState.dead,
      isSpawning: pac.current == CharacterState.spawning,
    );
  }

  @override
  List<SolverGhost> get ghosts {
    return world.ghosts.ghostList
        .map(
          (Ghost g) => (
            id: g,
            position: g.position,
            velocity: g.velocity,
            isDangerous:
                g.current == CharacterState.normal ||
                g.current == CharacterState.scaredIsh,
            isScared: g.current == CharacterState.scared,
            isSpawning: g.current == CharacterState.spawning,
            spawnTargetPosition: g.spawnTargetPosition,
            spawnRemainingSec: g.spawnRemainingSec,
          ),
        )
        .toList(growable: false);
  }

  @override
  List<SolverPellet> get pellets {
    return world.pellets.children
        .whereType<Pellet>()
        .map((Pellet p) => (position: p.position, isSuper: p is SuperPellet))
        .toList(growable: false);
  }

  @override
  void applyAngle(double angle) {
    world.dragRotate.setMazeAngle(angle);
  }

  /// Optional sink for capturing solver telemetry in tests instead of printing
  /// every tick to the console.
  static List<String>? logCaptureBuffer;

  /// Set true to print every captured solver log instead of the compact
  /// periodic/death-recorder output.
  static bool printAllSolverLogs = false;

  static bool shouldPrintSolverLog(String message) {
    if (printAllSolverLogs) return true;
    return message.startsWith('[SLV TICK') ||
        message.startsWith('[SLV EVT=') ||
        message.startsWith('[SLV SUMMARY') ||
        message.startsWith('--- [BLACKBOX') ||
        message.startsWith('[BB t=') ||
        message.startsWith('[IMPACT t=');
  }

  static void printSolverLog(String message) {
    debugPrint(message);
    // ignore: avoid_print
    print(message);
  }

  @override
  void logLine(String message) {
    if (MazeSolver.profilingEnabled &&
        !message.startsWith('[SLV PROF') &&
        !printAllSolverLogs) {
      return;
    }
    final List<String>? sink = logCaptureBuffer;
    if (sink != null) {
      sink.add(message);
    }
    if (printAllSolverLogs ||
        (sink == null && shouldPrintSolverLog(message))) {
      printSolverLog(message);
    }
  }
}
