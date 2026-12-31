import 'package:flame/components.dart';

/// Lightweight pure-Dart view of Pacman for [MazeSolverCore].
typedef SolverPacman = ({
  Vector2 position,
  Vector2 velocity,
  bool isDead,
  bool isSpawning,
});

/// Lightweight pure-Dart view of a Ghost for [MazeSolverCore].
typedef SolverGhost = ({
  Object id,
  Vector2 position,
  Vector2 velocity,
  bool isDangerous,
  bool isScared,
  bool isSpawning,
  Vector2? spawnTargetPosition,
  double spawnRemainingSec,
});

/// Lightweight pure-Dart view of a Pellet for [MazeSolverCore].
typedef SolverPellet = ({Vector2 position, bool isSuper});

/// Thin adapter decoupling [MazeSolverCore] from Flame/Flutter so the exact
/// same solver code runs in both the live game and headless tests.
abstract interface class SolverWorldAdapter {
  int get mazeId;
  int get layoutRows;
  int get layoutCols;
  bool wallAt(int i, int j);

  double get blockWidth;
  Vector2 get ghostStart;
  Vector2 locationOfIJ(
    int i,
    int j, {
    double ioffset = 0,
    double joffset = 0,
    Vector2? output,
  });

  int get levelNumber;
  double get levelSpeed;
  bool get homingGhosts;
  bool get multipleSpawningGhosts;
  int get ghostSpawnTimerLength;
  bool get useScriptedOpening;

  bool get isLive;
  bool get isWonOrLost;
  bool get winState;
  int get deaths;
  double get stopwatchSec;
  int get pelletsRemaining;

  SolverPacman? get pacman;
  List<SolverGhost> get ghosts;
  List<SolverPellet> get pellets;

  void applyAngle(double angle);
  void logLine(String message);
}
