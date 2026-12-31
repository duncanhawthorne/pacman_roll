import 'dart:math';

import 'package:flame_forge2d/flame_forge2d.dart';
import 'package:pacman_roll/flame_game/managers/maze_solver.dart';
import 'package:pacman_roll/flame_game/managers/solver/solver_world_adapter.dart';
import 'package:pacman_roll/flame_game/maze/maze.dart';
import 'package:pacman_roll/flame_game/maze/maze_dimensions.dart';
import 'package:pacman_roll/flame_game/maze/maze_layout.dart';
import 'package:pacman_roll/flame_game/maze/maze_physics_factory.dart';
import 'package:pacman_roll/flame_game/maze/maze_tiles.dart';
import 'package:pacman_roll/level_selection/levels.dart';

/// Decodes a mini-maze string list into the game's real [MazeLayout].
MazeLayout decodeMiniMaze(List<String> encoded) =>
    MazeLayout.fromEncoded(encoded);

/// Returns the real main game `_p1` [MazeLayout].
MazeLayout mainGameMazeLayout() {
  return MazeLayout(Maze.defaultMazeId, raceMode: false);
}

class _SimGhost {
  _SimGhost({
    required this.id,
    required this.body,
    this.isSpawning = false,
    this.spawnTargetPosition,
    this.spawnRemainingSec = 0,
  });

  final int id;
  final Body body;
  bool isScared = false;
  bool isSpawning;
  Vector2? spawnTargetPosition;
  double spawnRemainingSec;
}

class _SimPellet {
  _SimPellet({required this.position, required this.isSuper});
  final Vector2 position;
  final bool isSuper;
  bool collected = false;
}

/// Real Forge2D headless world directly using the game's [MazeLayout],
/// [MazeDimensions], [GameLevel], and [MazeSolverCore].
class HeadlessWorld implements SolverWorldAdapter {
  HeadlessWorld({
    required this.layout,
    required this.level,
    this.useScriptedOpening = false,
    List<Vector2>? customGhostPositions,
    Vector2? customPacmanPosition,
    this.maxSimSeconds = 180.0,
    this.seed = 42,
  }) : dimensions = MazeDimensions(layout: layout),
       _rng = Random(seed),
       _customGhostPositions = customGhostPositions,
       _physicsWorld = World(gravity: Vector2(0, level.levelSpeed)) {
    _buildWallBodies();
    _pacSpawn = customPacmanPosition?.clone() ?? _safeTilePos(Tile.pacmanStart);
    _pacBody = _createBallBody(_pacSpawn, active: true);
    _resetGhosts();
    _populatePellets();
    _spawnTimer = level.ghostSpawnTimerLength > 0
        ? level.ghostSpawnTimerLength.toDouble()
        : -1.0;
  }

  final MazeLayout layout;
  final MazeDimensions dimensions;
  final GameLevel level;
  @override
  final bool useScriptedOpening;
  final double maxSimSeconds;
  final int seed;
  final Random _rng;
  final List<Vector2>? _customGhostPositions;
  final World _physicsWorld;

  late final Vector2 _pacSpawn;
  late final Body _pacBody;
  final List<_SimGhost> _ghosts = <_SimGhost>[];
  final List<_SimPellet> _pellets = <_SimPellet>[];
  final List<String> logs = <String>[];

  double _angle = 0;
  double elapsedSec = 0;
  int _deaths = 0;
  double _spawnTimer = -1.0;
  double _scaredRemaining = 0.0;
  int _nextGhostId = 100;

  @override
  int get mazeId => layout.hashCode;
  @override
  int get layoutRows => layout.length;
  @override
  int get layoutCols => layout.lengthH;
  @override
  bool wallAt(int i, int j) => layout.wallAt(i, j);
  @override
  double get blockWidth => dimensions.blockWidth;
  double get spriteWidth => dimensions.spriteWidth;
  @override
  late final Vector2 ghostStart = _safeTilePos(Tile.ghostStart);
  late final Vector2 _cageCentre = _safeTilePos(Tile.cage);

  @override
  Vector2 locationOfIJ(
    int i,
    int j, {
    double ioffset = 0,
    double joffset = 0,
    Vector2? output,
  }) {
    return dimensions.locationOfIJ(
      i,
      j,
      ioffset: ioffset,
      joffset: joffset,
      output: output ?? Vector2.zero(),
    );
  }

  Vector2 _safeTilePos(Tile tile) {
    try {
      final (int i, int j) = layout.ijOfMazeTile(tile);
      return locationOfIJ(i, j, ioffset: 0.5);
    } on Object {
      return locationOfIJ(
        layout.length ~/ 2,
        layout.lengthH ~/ 2,
        ioffset: 0.5,
      );
    }
  }

  void _buildWallBodies() {
    final Body ground = _physicsWorld.createBody(
      BodyDef(type: BodyType.static),
    );
    final List<ShapeSpec> specs = MazePhysicsFactory(
      layout: layout,
      dimensions: dimensions,
    ).wallShapeSpecs();
    for (final ShapeSpec spec in specs) {
      ground.createShape(spec.geometry, spec.definition);
    }
  }

  Body _createBallBody(Vector2 pos, {required bool active}) {
    final Body body =
        _physicsWorld.createBody(
          BodyDef(
            type: BodyType.dynamic,
            position: pos,
            fixedRotation: true,
            enableSleep: false,
            isEnabled: active,
          ),
        )..createShape(
          Circle(radius: blockWidth * 0.99),
          ShapeDef(
            material: SurfaceMaterial(friction: 0, restitution: 0),
            density: 1.0,
          ),
        );
    return body;
  }

  void dispose() {
    _physicsWorld.destroy();
  }

  @override
  int get levelNumber => level.number;
  @override
  double get levelSpeed => level.levelSpeed;
  @override
  bool get homingGhosts => level.homingGhosts;
  @override
  bool get multipleSpawningGhosts => level.multipleSpawningGhosts;
  @override
  int get ghostSpawnTimerLength => level.ghostSpawnTimerLength;
  @override
  bool get isLive => !isDone;
  @override
  bool get isWonOrLost => isWon || isLost;
  @override
  bool get winState => isWon;
  @override
  int get deaths => _deaths;
  @override
  double get stopwatchSec => elapsedSec;
  @override
  int get pelletsRemaining => remainingPellets;

  int get remainingPellets =>
      _pellets.where((_SimPellet p) => !p.collected).length;
  bool get isWon => remainingPellets == 0;
  bool get isLost => _deaths >= level.maxAllowedDeaths;
  bool get isDone => isWon || isLost || elapsedSec >= maxSimSeconds;

  @override
  SolverPacman get pacman => (
    position: _pacBody.position,
    velocity: _pacBody.linearVelocity,
    isDead: false,
    isSpawning: false,
  );

  @override
  List<SolverGhost> get ghosts => _ghosts
      .map(
        (_SimGhost g) => (
          id: g.id,
          position: g.body.position,
          velocity: g.body.linearVelocity,
          isDangerous: !g.isSpawning && !g.isScared,
          isScared: g.isScared,
          isSpawning: g.isSpawning,
          spawnTargetPosition: g.spawnTargetPosition,
          spawnRemainingSec: g.spawnRemainingSec,
        ),
      )
      .toList(growable: false);

  @override
  List<SolverPellet> get pellets => _pellets
      .where((_SimPellet p) => !p.collected)
      .map((_SimPellet p) => (position: p.position, isSuper: p.isSuper))
      .toList(growable: false);

  @override
  void applyAngle(double angle) {
    _angle = angle;
    _physicsWorld.gravity = Vector2(
      -sin(_angle) * level.levelSpeed,
      cos(_angle) * level.levelSpeed,
    );
  }

  @override
  void logLine(String message) {
    logs.add(message);
  }

  void _resetGhosts() {
    for (final _SimGhost g in _ghosts) {
      g.body.destroy();
    }
    _ghosts.clear();
    if (_customGhostPositions != null) {
      for (int i = 0; i < _customGhostPositions.length; i++) {
        _ghosts.add(
          _SimGhost(
            id: i,
            body: _createBallBody(_customGhostPositions[i], active: true),
          ),
        );
      }
    } else {
      for (int i = 0; i < level.numStartingGhosts; i++) {
        final Vector2 pos = ghostStart.clone()..x += spriteWidth * (i % 3 - 1);
        _ghosts.add(_SimGhost(id: i, body: _createBallBody(pos, active: true)));
      }
    }
  }

  void _populatePellets() {
    final int rows = layout.length - 1;
    final int cols = layout.lengthH - 1;
    for (int i = 0; i < rows; i++) {
      for (int j = 0; j < cols; j++) {
        if (!layout.pelletAt(i, j)) continue;
        _pellets.add(
          _SimPellet(
            position: locationOfIJ(i, j, ioffset: 0.5, joffset: 0.5),
            isSuper:
                layout.pelletIsSuperPellet(i, j) && level.superPelletsEnabled,
          ),
        );
      }
    }
  }

  double nextJitteredDt() => (1.0 / 60.0) + (_rng.nextDouble() * 0.004 - 0.002);

  void _wrapBody(Body body) {
    final double halfW = dimensions.mazeHalfWidthPhysics;
    final Vector2 p = body.position;
    if (p.x < -halfW) {
      body.setTransform(Vector2(p.x + halfW * 2.0, p.y), Rot.fromAngle(0));
    } else if (p.x > halfW) {
      body.setTransform(Vector2(p.x - halfW * 2.0, p.y), Rot.fromAngle(0));
    }
  }

  void step(double dt) {
    elapsedSec += dt;

    if (_scaredRemaining > 0) {
      _scaredRemaining = max(0.0, _scaredRemaining - dt);
      if (_scaredRemaining <= 0) {
        for (final _SimGhost g in _ghosts) {
          g.isScared = false;
        }
      }
    }

    if (level.multipleSpawningGhosts && level.ghostSpawnTimerLength > 0) {
      _spawnTimer -= dt;
      if (_spawnTimer <= 0) {
        _spawnTimer += level.ghostSpawnTimerLength.toDouble();
        _ghosts.add(
          _SimGhost(
            id: _nextGhostId++,
            body: _createBallBody(_cageCentre, active: false),
            isSpawning: true,
            spawnTargetPosition: level.homingGhosts
                ? _pacBody.position.clone()
                : ghostStart.clone(),
            spawnRemainingSec: 1.0,
          ),
        );
      }
    }

    for (final _SimGhost g in _ghosts) {
      if (g.isSpawning) {
        g.spawnRemainingSec = max(0.0, g.spawnRemainingSec - dt);
        if (g.spawnRemainingSec <= 0) {
          if (g.spawnTargetPosition != null) {
            g.body.setTransform(g.spawnTargetPosition!, Rot.fromAngle(0));
          }
          g.body
            ..linearVelocity = Vector2.zero()
            ..isEnabled = true;
          g
            ..spawnTargetPosition = null
            ..isSpawning = false;
        }
      }
    }

    _physicsWorld.step(dt);
    _wrapBody(_pacBody);
    for (final _SimGhost g in _ghosts) {
      if (!g.isSpawning) _wrapBody(g.body);
    }

    final Vector2 pacPos = _pacBody.position;
    final double miniCollectDistSq = blockWidth * blockWidth;
    final double superCollectDistSq = (blockWidth * 1.4) * (blockWidth * 1.4);
    for (final _SimPellet p in _pellets) {
      if (p.collected) continue;
      final double limitSq = p.isSuper ? superCollectDistSq : miniCollectDistSq;
      if (pacPos.distanceToSquared(p.position) <= limitSq) {
        p.collected = true;
        if (p.isSuper) {
          _scaredRemaining = 6.0;
          for (final _SimGhost g in _ghosts) {
            if (!g.isSpawning) g.isScared = true;
          }
        }
      }
    }

    // Matches Flame CircleHitbox(radius: spriteWidth / 2) on both Pacman and
    // Ghost: collision fires when center distance <= spriteWidth.
    final double hitDistSq = spriteWidth * spriteWidth;
    for (final _SimGhost g in _ghosts) {
      if (g.isSpawning) continue;
      if (pacPos.distanceToSquared(g.body.position) <= hitDistSq) {
        if (g.isScared) {
          g
            ..isScared = false
            ..isSpawning = true
            ..spawnTargetPosition = ghostStart.clone()
            ..spawnRemainingSec = 1.0;
          g.body
            ..linearVelocity = Vector2.zero()
            ..isEnabled = false;
        } else {
          _deaths++;
          applyAngle(0);
          _pacBody
            ..setTransform(_pacSpawn, Rot.fromAngle(0))
            ..linearVelocity = Vector2.zero();
          _resetGhosts();
          _spawnTimer = level.ghostSpawnTimerLength > 0
              ? level.ghostSpawnTimerLength.toDouble()
              : -1.0;
          _scaredRemaining = 0;
          break;
        }
      }
    }
  }
}

/// Optional exact seed override via `--dart-define=SOLVER_SEED=<int>`.
int? get solverSeedOverride {
  const String raw = String.fromEnvironment('SOLVER_SEED');
  if (raw.isEmpty) return null;
  return int.tryParse(raw);
}

typedef HeadlessSimResult = ({
  int seed,
  bool won,
  bool wallTimedOut,
  int deaths,
  int remainingPellets,
  double elapsedSec,
  double wallSec,
  int funnels,
  List<String> logs,
});

HeadlessSimResult runHeadlessSimulation(
  HeadlessWorld world, {
  double maxWallSeconds = 30.0,
}) {
  final MazeSolver solver = MazeSolver.headless(world);
  final Stopwatch wallClock = Stopwatch()..start();
  final int maxWallMs = (maxWallSeconds * 1000).round();
  bool wallTimedOut = false;
  int ticks = 0;
  try {
    while (!world.isDone) {
      final double dt = world.nextJitteredDt();
      solver.update(dt);
      world.step(dt);
      ticks++;
      if ((ticks & 0x3F) == 0 && wallClock.elapsedMilliseconds >= maxWallMs) {
        wallTimedOut = true;
        world.logLine(
          '[SLV WALL_TIMEOUT L${world.level.number} seed=${world.seed} '
          'wall=${(wallClock.elapsedMilliseconds / 1000.0).toStringAsFixed(1)}s '
          'sim=${world.elapsedSec.toStringAsFixed(1)}s '
          'rem=${world.remainingPellets} d=${world.deaths}]',
        );
        break;
      }
    }
    return (
      seed: world.seed,
      won: !wallTimedOut && world.isWon,
      wallTimedOut: wallTimedOut,
      deaths: world.deaths,
      remainingPellets: world.remainingPellets,
      elapsedSec: world.elapsedSec,
      wallSec: wallClock.elapsedMilliseconds / 1000.0,
      funnels: solver.funnelTriggers,
      logs: List<String>.unmodifiable(world.logs),
    );
  } finally {
    world.dispose();
  }
}
