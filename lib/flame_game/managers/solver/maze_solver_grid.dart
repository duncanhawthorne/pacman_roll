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

  void _updateGhostVelocities(List<Ghost> ghosts, double dt) {
    if (dt <= 0) return;
    final double bw = maze.dimensions.blockWidth;
    final Set<Ghost> activeSet = ghosts.toSet();
    _ghostLastPos.removeWhere((Ghost g, _) => !activeSet.contains(g));
    _ghostVelBlocks.removeWhere((Ghost g, _) => !activeSet.contains(g));

    for (final Ghost g in ghosts) {
      final Vector2? prev = _ghostLastPos[g];
      if (prev != null) {
        final double vx = (g.position.x - prev.x) / bw / dt;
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

  /// Runs cost-weighted shortest-path search from [start], optionally avoiding
  /// cells with `ghostDist <= minSafeGhostDist`.
  /// Prefers routes that use 90-degree wall-stop corners (cost 1.15) over
  /// mid-corridor side-gap turns (cost 4.0) when an alternate wall-stop route
  /// exists.
  ({List<List<int>> dist, List<List<(int, int)?>> parent}) _runBfs(
    (int, int) start,
    List<List<int>> ghostDist, {
    required int minSafeGhostDist,
  }) {
    final List<List<int>> dist = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, -1),
    );
    final List<List<double>> moveCost = List<List<double>>.generate(
      _rows,
      (_) => List<double>.filled(_cols, double.infinity),
    );
    final List<List<(int, int)?>> parent = List<List<(int, int)?>>.generate(
      _rows,
      (_) => List<(int, int)?>.filled(_cols, null),
    );

    final Queue<(int, int)> q = Queue<(int, int)>();
    dist[start.$1][start.$2] = 0;
    moveCost[start.$1][start.$2] = 0.0;
    q.add(start);

    final (int, int)? forbiddenSpawn =
        (game.level.multipleSpawningGhosts && !game.level.homingGhosts)
        ? _nearestPassable(
            _worldToCell(maze.dimensions.ghostStart).$1,
            _worldToCell(maze.dimensions.ghostStart).$2,
          )
        : null;

    // Never route through an already-cleared cage pocket (rows spR-5..spR-1,
    // cols spC-5..spC-2 on the left or spC+1..spC+4 on the right) as a
    // shortcut to the bottom half. Allow exiting if Pacman is already inside.
    // Also never route downward out of the cage pockets through the two
    // spawner drop-holes ((spR-1, spC-2) and (spR-1, spC+1)) — always exit
    // outward and up through row 5.
    bool blockEmptyLeftCage = false;
    bool blockEmptyRightCage = false;
    bool inLeftCagePocket(int r, int c) =>
        forbiddenSpawn != null &&
        r >= forbiddenSpawn.$1 - 5 &&
        r <= forbiddenSpawn.$1 - 1 &&
        c >= forbiddenSpawn.$2 - 5 &&
        c <= forbiddenSpawn.$2 - 2;
    bool inRightCagePocket(int r, int c) =>
        forbiddenSpawn != null &&
        r >= forbiddenSpawn.$1 - 5 &&
        r <= forbiddenSpawn.$1 - 1 &&
        c >= forbiddenSpawn.$2 + 1 &&
        c <= forbiddenSpawn.$2 + 4;
    bool isCageDropHole(int r, int c) =>
        forbiddenSpawn != null &&
        r == forbiddenSpawn.$1 - 1 &&
        (c == forbiddenSpawn.$2 - 2 || c == forbiddenSpawn.$2 + 1);
    if (forbiddenSpawn != null) {
      bool hasLeftCagePellet = false;
      bool hasRightCagePellet = false;
      for (final Pellet pel in world.pellets.children.whereType<Pellet>()) {
        final (int pr, int pc) = _worldToCell(pel.position);
        if (inLeftCagePocket(pr, pc)) hasLeftCagePellet = true;
        if (inRightCagePocket(pr, pc)) hasRightCagePellet = true;
        if (hasLeftCagePellet && hasRightCagePellet) break;
      }
      blockEmptyLeftCage =
          !hasLeftCagePellet && !inLeftCagePocket(start.$1, start.$2);
      blockEmptyRightCage =
          !hasRightCagePellet && !inRightCagePocket(start.$1, start.$2);
    }

    while (q.isNotEmpty) {
      final (int ci, int cj) = q.removeFirst();
      final (int, int)? p = parent[ci][cj];
      int inDr = 0;
      int inDc = 0;
      if (p != null) {
        inDr = ci - p.$1;
        inDc = cj - p.$2;
        if (inDc.abs() > 1) inDc = -inDc.sign;
      }
      final double curCost = moveCost[ci][cj];
      final int nextDist = dist[ci][cj] + 1;

      for (final (int di, int dj) in MazeSolver._dirs) {
        final int ni = ci + di;
        int nj = cj + dj;
        if (ni < 0 || ni >= _rows) continue;
        if (nj < 0) {
          nj = _cols - 1;
        } else if (nj >= _cols) {
          nj = 0;
        }
        if (!_passable[ni][nj]) continue;
        if (forbiddenSpawn != null &&
            ni == forbiddenSpawn.$1 &&
            nj == forbiddenSpawn.$2) {
          continue;
        }
        if (isCageDropHole(ni, nj) && !isCageDropHole(start.$1, start.$2)) {
          continue;
        }
        if (blockEmptyLeftCage && inLeftCagePocket(ni, nj)) continue;
        if (blockEmptyRightCage && inRightCagePocket(ni, nj)) continue;
        if (ghostDist[ni][nj] <= minSafeGhostDist) continue;

        double stepCost = 1.0;
        if (p != null && (di != inDr || dj != inDc)) {
          // 90-degree turn: check if there is a solid wall directly ahead in
          // the incoming direction (wall-stop corner vs mid-corridor gap).
          final int beyondR = ci + inDr;
          final int beyondC = (cj + inDc + _cols) % _cols;
          final bool isWallStop =
              beyondR < 0 || beyondR >= _rows || !_passable[beyondR][beyondC];
          stepCost = isWallStop ? 1.15 : 4.0;
        }

        final double nextCost = curCost + stepCost;
        if (nextCost + 1e-6 < moveCost[ni][nj]) {
          moveCost[ni][nj] = nextCost;
          dist[ni][nj] = nextDist;
          parent[ni][nj] = (ci, cj);
          q.add((ni, nj));
        }
      }
    }
    return (dist: dist, parent: parent);
  }

  /// Walks back from [target] to [start] and returns the cell up to
  /// [MazeSolver._lookaheadSteps] steps from [start].
  (int, int) _waypointAlongPath(
    (int, int) start,
    (int, int) target,
    List<List<(int, int)?>> parent,
  ) {
    return _waypointAlongPathSteps(
      start,
      target,
      parent,
      MazeSolver._lookaheadSteps,
    );
  }

  /// Walks back from [target] to [start] and returns the cell up to [steps] from [start].
  (int, int) _waypointAlongPathSteps(
    (int, int) start,
    (int, int) target,
    List<List<(int, int)?>> parent,
    int steps,
  ) {
    final List<(int, int)> path = <(int, int)>[];
    (int, int)? cur = target;
    int guard = _rows * _cols;
    while (cur != null && cur != start && guard-- > 0) {
      path.add(cur);
      cur = parent[cur.$1][cur.$2];
    }
    if (path.isEmpty) {
      return target;
    }
    final int idx = max(0, path.length - steps);
    return path[idx];
  }

  /// Analyzes the upcoming BFS path from [start] to [target] and returns:
  /// - `stepsToTurn`: exact steps to the first 90-degree turn (99 if straight).
  /// - `doubleTurnAhead`: true if a second turn follows within 4 steps of the first.
  /// - `nextLegAngle`: gravity angle of the leg after the first turn, if any.
  /// - `wallStopTurn`: true if there is a solid wall directly beyond the turn
  ///   cell in the incoming direction (easy 90-degree wall-stop corner), vs
  ///   false for a mid-corridor gap turn.
  ({
    int stepsToTurn,
    bool doubleTurnAhead,
    double? nextLegAngle,
    bool wallStopTurn,
  })
  _turnProfile(
    (int, int) start,
    (int, int) target,
    List<List<(int, int)?>> parent,
  ) {
    final List<(int, int)> revPath = <(int, int)>[];
    (int, int)? cur = target;
    int guard = _rows * _cols;
    while (cur != null && cur != start && guard-- > 0) {
      revPath.add(cur);
      cur = parent[cur.$1][cur.$2];
    }
    if (revPath.length < 2) {
      return (
        stepsToTurn: 99,
        doubleTurnAhead: false,
        nextLegAngle: null,
        wallStopTurn: false,
      );
    }
    final (int, int) first = revPath.last;
    int curDr = first.$1 - start.$1;
    int curDc = first.$2 - start.$2;
    if (curDc.abs() > 1) curDc = -curDc.sign;

    (int, int) prev = first;
    int step = 1;
    int firstTurnStep = 99;
    double? nextLegAngle;
    bool doubleTurn = false;
    bool wallStopTurn = false;

    for (int i = revPath.length - 2; i >= 0; i--) {
      final (int, int) next = revPath[i];
      final int dr = next.$1 - prev.$1;
      int dc = next.$2 - prev.$2;
      if (dc.abs() > 1) dc = -dc.sign;
      if (dr != curDr || dc != curDc) {
        if (firstTurnStep == 99) {
          firstTurnStep = step;
          nextLegAngle = atan2(-dc.toDouble(), dr.toDouble());
          final int beyondR = prev.$1 + curDr;
          final int beyondC = (prev.$2 + curDc + _cols) % _cols;
          wallStopTurn =
              beyondR < 0 || beyondR >= _rows || !_passable[beyondR][beyondC];
          curDr = dr;
          curDc = dc;
        } else {
          if (step - firstTurnStep <= 4 && step <= 8) {
            doubleTurn = true;
          }
          break;
        }
      }
      prev = next;
      step++;
      if (step >= 12) break;
    }
    return (
      stepsToTurn: firstTurnStep,
      doubleTurnAhead: doubleTurn,
      nextLegAngle: nextLegAngle,
      wallStopTurn: wallStopTurn,
    );
  }
}
