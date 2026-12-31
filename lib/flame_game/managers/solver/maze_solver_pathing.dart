part of '../maze_solver.dart';

/// Cost-weighted BFS pathing, waypoint extraction, and turn-profile analysis.
extension _MazeSolverPathing on MazeSolver {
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
        (_adapter.multipleSpawningGhosts && !_adapter.homingGhosts)
        ? _nearestPassable(
            _worldToCell(_adapter.ghostStart).$1,
            _worldToCell(_adapter.ghostStart).$2,
          )
        : null;

    // On homing levels, never step back INTO any cell where a flying ghost is
    // currently about to land (even if `ghostDist` withheld it to avoid
    // blinding forward routing from `start`).
    final Set<(int, int)> flyingLandingCells = <(int, int)>{};
    if (_adapter.homingGhosts && minSafeGhostDist >= 0) {
      for (final ({Vector2 pos, double landInSec}) spn
          in _spawningGhostsWithEta()) {
        final (int sr, int sc) = _worldToCell(spn.pos);
        final (int, int) cell = _nearestPassable(sr, sc);
        if (cell != start) {
          flyingLandingCells.add(cell);
        }
      }
    }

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
      for (final SolverPellet pel in _adapter.pellets) {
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
        if (flyingLandingCells.contains((ni, nj))) continue;
        if (ghostDist[ni][nj] <= minSafeGhostDist) continue;

        double stepCost = 1.0;
        final int gd = ghostDist[ni][nj];
        if (gd <= 4) {
          // Softly route around ghost-congested corridors (especially during
          // fallback BFS when `minSafeGhostDist < 0`) instead of diving into
          // a traffic jam and yo-yoing.
          stepCost += switch (gd) {
            0 => 25.0,
            1 => 12.0,
            2 => 6.0,
            3 => 2.5,
            _ => 1.0,
          };
        }
        if (p != null && (di != inDr || dj != inDc)) {
          // 90-degree turn: check if there is a solid wall directly ahead in
          // the incoming direction (wall-stop corner vs mid-corridor gap).
          final int beyondR = ci + inDr;
          final int beyondC = (cj + inDc + _cols) % _cols;
          final bool isWallStop =
              beyondR < 0 || beyondR >= _rows || !_passable[beyondR][beyondC];
          stepCost += isWallStop ? 0.15 : 3.0;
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
    final (int, int) chosen = path[idx];
    // Avoid cutting diagonally across a corner wall when 1 cell off a
    // perpendicular opening: if the immediate step from `start` is axis-aligned
    // and the perpendicular cell toward `chosen` is a wall, aim at the corner
    // cell first so Pacman slides cleanly into the opening instead of scraping.
    if (chosen.$1 != start.$1 && chosen.$2 != start.$2) {
      final (int, int) first = path.last;
      if (first.$1 == start.$1 && first.$2 != start.$2) {
        final int perpR = start.$1 + (chosen.$1 - start.$1).sign;
        if (perpR < 0 || perpR >= _rows || !_passable[perpR][start.$2]) {
          return first;
        }
      } else if (first.$2 == start.$2 && first.$1 != start.$1) {
        final int perpC =
            (start.$2 + (chosen.$2 - start.$2).sign + _cols) % _cols;
        if (!_passable[start.$1][perpC]) {
          return first;
        }
      }
    }
    return chosen;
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
