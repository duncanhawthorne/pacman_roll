part of '../maze_solver.dart';

/// Grid cache, coordinate conversions, ghost spatial helpers, and BFS pathing.
extension _MazeSolverGrid on MazeSolver {
  void _ensureGridCache() {
    if (_cachedMazeId == maze.mazeId && _passable.isNotEmpty) {
      return;
    }
    _cachedMazeId = maze.mazeId;
    final MazeLayout layout = maze.layout;
    _rows = layout.length - 1;
    _cols = layout.lengthH - 1;
    _passable = List<List<bool>>.generate(
      _rows,
      (int i) => List<bool>.generate(_cols, (int j) {
        return !layout.wallAt(i, j) &&
            !layout.wallAt(i + 1, j) &&
            !layout.wallAt(i, j + 1) &&
            !layout.wallAt(i + 1, j + 1);
      }),
    );
    _cellDegree = List<List<int>>.generate(
      _rows,
      (int i) => List<int>.generate(_cols, (int j) {
        if (!_passable[i][j]) return 0;
        int deg = 0;
        for (final (int di, int dj) in MazeSolver._dirs) {
          final int ni = i + di;
          int nj = j + dj;
          if (ni < 0 || ni >= _rows) continue;
          if (nj < 0) nj = _cols - 1;
          if (nj >= _cols) nj = 0;
          if (_passable[ni][nj]) deg++;
        }
        return deg;
      }),
    );
  }

  /// Maps a world position to continuous grid coordinates `(r, c)`.
  (double, double) _worldToGridFloat(Vector2 pos) {
    final double bw = maze.dimensions.blockWidth;
    final MazeLayout layout = maze.layout;
    final double c = pos.x / bw + layout.lengthH / 2 - 1.0;
    final double r = pos.y / bw + layout.length / 2 - 1.0;
    return (r, c);
  }

  /// Maps a world position to the center-anchored 2x2 cell `(i, j)`.
  (int, int) _worldToCell(Vector2 pos) {
    final (double r, double c) = _worldToGridFloat(pos);
    return (r.round().clamp(0, _rows - 1), c.round().clamp(0, _cols - 1));
  }

  /// Maps a 2x2 cell `(i, j)` back to its world center position.
  Vector2 _cellToWorld(int i, int j) {
    final Vector2 out = Vector2.zero();
    return maze.dimensions.locationOfIJ(
      i,
      j,
      ioffset: 0.5,
      joffset: 0.5,
      output: out,
    );
  }

  /// Finds the closest passable cell to `(i, j)` if `(i, j)` itself is blocked.
  (int, int) _nearestPassable(int startI, int startJ) {
    if (_passable[startI][startJ]) {
      return (startI, startJ);
    }
    for (int r = 1; r <= 3; r++) {
      for (int di = -r; di <= r; di++) {
        for (int dj = -r; dj <= r; dj++) {
          final int ni = startI + di;
          final int nj = startJ + dj;
          if (ni >= 0 && ni < _rows && nj >= 0 && nj < _cols) {
            if (_passable[ni][nj]) {
              return (ni, nj);
            }
          }
        }
      }
    }
    return (startI, startJ);
  }

  bool _isGridFloatPassable(double r, double c) {
    final int ri = r.round();
    int ci = c.round();
    if (ri < 0 || ri >= _rows) return false;
    if (ci < 0) ci += _cols;
    if (ci >= _cols) ci -= _cols;
    if (ci < 0 || ci >= _cols) return false;
    return _passable[ri][ci];
  }

  List<Ghost> _dangerousGhosts() {
    return world.ghosts.ghostList
        .where(
          (Ghost g) =>
              g.current == CharacterState.normal ||
              g.current == CharacterState.scaredIsh,
        )
        .toList();
  }

  List<Ghost> _scaredGhosts() {
    return world.ghosts.ghostList
        .where((Ghost g) => g.current == CharacterState.scared)
        .toList();
  }

  /// Returns the landing world positions of all currently flying/spawning
  /// ghosts so the solver can treat those spots as active hazards immediately.
  List<Vector2> _spawningGhostTargets() {
    final List<Vector2> targets = <Vector2>[];
    for (final Ghost g in world.ghosts.ghostList) {
      if (g.current == CharacterState.spawning &&
          g.spawnTargetPosition != null) {
        targets.add(g.spawnTargetPosition!);
      }
    }
    return targets;
  }

  /// Returns percentage (0..100) of [ghosts] currently "below" Pacman in the
  /// screen/gravity downward direction `(-sin(angle), cos(angle))`.
  int _computeBelowPct(Vector2 pacPos, List<Ghost> ghosts, double angle) {
    if (ghosts.isEmpty) return 100;
    final double gx = -sin(angle);
    final double gy = cos(angle);
    int belowCount = 0;
    for (final Ghost g in ghosts) {
      final double dx = g.position.x - pacPos.x;
      final double dy = g.position.y - pacPos.y;
      if (dx * gx + dy * gy > 0) {
        belowCount++;
      }
    }
    return (belowCount * 100 / ghosts.length).round();
  }

  /// Returns proximity-weighted fraction (0.0..1.0) of [ghosts] that are
  /// "below" a grid position `(pacR, pacC)` under gravity angle [angle].
  /// Nearby ghosts are weighted much more heavily than distant ghosts.
  double _computeBelowRatioAtGrid(
    double pacR,
    double pacC,
    List<Ghost> ghosts,
    double angle,
  ) {
    if (ghosts.isEmpty) return 1.0;
    final double gx = -sin(angle);
    final double gy = cos(angle);
    double belowWeight = 0;
    double totalWeight = 0;
    for (final Ghost g in ghosts) {
      final (double gr, double gc) = _worldToGridFloat(g.position);
      final double dx = gc - pacC;
      final double dy = gr - pacR;
      final double dist = sqrt(dx * dx + dy * dy);
      final double w = 1.0 / (1.0 + dist * 0.25);
      totalWeight += w;
      if (dx * gx + dy * gy > 0) {
        belowWeight += w;
      }
    }
    return totalWeight > 0 ? belowWeight / totalWeight : 1.0;
  }

  /// Wraps a horizontal grid delta `dc` across the left/right portal tunnel.
  double _wrappedDc(double dc) {
    if (dc.abs() > _cols * 0.5) {
      return dc - dc.sign * _cols;
    }
    return dc;
  }

  /// Wraps a horizontal world delta `(xTo - xFrom) / bw` across the portal.
  double _wrappedDxBlocks(double xFrom, double xTo, double bw) {
    return _wrappedDc((xTo - xFrom) / bw);
  }

  /// Euclidean distance in blocks between [a] and [b], respecting horizontal
  /// portal wrap-around.
  double _wrappedDistBlocks(Vector2 a, Vector2 b, double bw) {
    final double dx = _wrappedDxBlocks(a.x, b.x, bw);
    final double dy = (b.y - a.y) / bw;
    return sqrt(dx * dx + dy * dy);
  }

  void _updateGhostVelocities(List<Ghost> ghosts, double dt) {
    if (dt <= 0) return;
    final double bw = maze.dimensions.blockWidth;
    final Set<Ghost> activeSet = ghosts.toSet();
    _ghostLastPos.removeWhere((Ghost g, _) => !activeSet.contains(g));
    _ghostVelBlocks.removeWhere((Ghost g, _) => !activeSet.contains(g));

    for (final Ghost g in ghosts) {
      final Vector2? prev = _ghostLastPos[g];
      if (prev != null) {
        final double vx = _wrappedDxBlocks(prev.x, g.position.x, bw) / dt;
        final double vy = (g.position.y - prev.y) / bw / dt;
        final Vector2 vel = _ghostVelBlocks.putIfAbsent(g, Vector2.zero);
        vel.setValues(vel.x * 0.6 + vx * 0.4, vel.y * 0.6 + vy * 0.4);
      }
      _ghostLastPos.putIfAbsent(g, Vector2.zero).setFrom(g.position);
    }
  }

  /// Multi-source BFS from all dangerous ghosts, returning corridor step
  /// distance from the nearest dangerous ghost for every cell.
  List<List<int>> _computeGhostDistGrid(List<Ghost> dangerGhosts) {
    const int inf = 999;
    final List<List<int>> gDist = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, inf),
    );
    if (dangerGhosts.isEmpty) {
      return gDist;
    }

    final Queue<(int, int)> q = Queue<(int, int)>();
    for (final Ghost g in dangerGhosts) {
      final (int gi, int gj) = _worldToCell(g.position);
      final (int pi, int pj) = _nearestPassable(gi, gj);
      if (gDist[pi][pj] != 0) {
        gDist[pi][pj] = 0;
        q.add((pi, pj));
      }
    }

    // Treat the landing position of every currently flying/spawning ghost as
    // an active ghost immediately so Pacman steers clear before it lands.
    for (final Vector2 targetPos in _spawningGhostTargets()) {
      final (int gi, int gj) = _worldToCell(targetPos);
      final (int pi, int pj) = _nearestPassable(gi, gj);
      if (gDist[pi][pj] != 0) {
        gDist[pi][pj] = 0;
        q.add((pi, pj));
      }
    }

    // On non-homing spawner levels (e.g. L3-L6), avoid the fixed ghost spawn
    // point: phase down the wider avoidance radius in the last 10 pellets,
    // and at <= 6 pellets only block the exact spawn cell itself (no BFS flood)
    // so Pacman never routes directly through the spawner while still freely
    // sweeping adjacent pellets.
    final int remPellets = world.pellets.children.length;
    if (game.level.multipleSpawningGhosts && !game.level.homingGhosts) {
      final (int si, int sj) = _worldToCell(maze.dimensions.ghostStart);
      final (int pi, int pj) = _nearestPassable(si, sj);
      if (remPellets > 6) {
        final int seedDist = remPellets <= 10 ? 2 : 1;
        if (gDist[pi][pj] > seedDist) {
          gDist[pi][pj] = seedDist;
          q.add((pi, pj));
        }
      } else {
        // Exact 1-cell hazard only (don't enqueue into BFS flood).
        gDist[pi][pj] = 0;
      }
    }

    while (q.isNotEmpty) {
      final (int ci, int cj) = q.removeFirst();
      final int nextDist = gDist[ci][cj] + 1;
      for (final (int di, int dj) in MazeSolver._dirs) {
        final int ni = ci + di;
        int nj = cj + dj;
        if (ni < 0 || ni >= _rows) continue;
        if (nj < 0) {
          nj = _cols - 1;
        } else if (nj >= _cols) {
          nj = 0;
        }
        if (gDist[ni][nj] <= nextDist) continue;
        if (!_passable[ni][nj]) continue;
        gDist[ni][nj] = nextDist;
        q.add((ni, nj));
      }
    }
    return gDist;
  }
}
