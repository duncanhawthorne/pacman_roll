part of '../maze_solver.dart';

/// Scripted opening-route sweep and top-down cage-pocket attack logic.
extension _MazeSolverOpening on MazeSolver {
  /// Ordered `(row, col)` waypoints for the scripted opening sweep of the top
  /// half: start -> right along row 24 -> up col 22 highway to top -> inner
  /// top-right loop -> far-right top corner -> right-middle alcove -> full
  /// row-5 cross-board sweep -> left-middle alcove -> inner top-left loop ->
  /// top-left corner -> left cage pocket -> right cage pocket.
  static const List<(int, int)> _openingRoute = <(int, int)>[
    (23, 22), // 1..8: right along row 23..24 to right highway
    (1, 22), // 9..31: straight up col 22 highway to top row
    (1, 16), // 32..33: left along top-right row to center wall
    (5, 16), // 34: down inner-right corridor to row 5
    (6, 27), // 35: right along row 5..6 to far-right wall
    (9, 27), // 36: down far-right outer edge to right-middle alcove
    (9, 23), // 37: left across right-middle alcove to col 22..23
    (1, 23), // 38: up col 22..23 highway to top row
    (1, 27), // 39: right along row 1 to top-right corner
    (5, 27), // 40: down far-right outer edge to row 5
    (5, 2), // 41..42: full-width sweep left along row 5 to far-left wall
    (9, 2), // 43: down far-left outer edge to row 8..9
    (9, 7), // 44: right into left-middle alcove to col 7
    (1, 7), // 45: up left vertical highway to top row
    (1, 13), // 46: right along top-left row to center wall
    (6, 13), // 47: down inner-left corridor to row 5..6
    (5, 2), // 48: sweep left along row 5 to far-left wall
    (1, 2), // 49: up far-left outer edge to top-left corner
    (1, 13), // 50..51: right along row 1 to inner-left corridor
    (6, 13), // 52: down inner-left corridor to row 6
    (6, 10), // 53: left along row 6 to top of left cage pocket
    (9, 10), // 54: drop down into left cage pocket
    (8, 13), // 55: sweep right across left cage pocket (row 8)
    (8, 10), // 56: sweep back left out of left cage pocket
    (5, 10), // 57: climb up to row 5
    (5, 19), // 58: sweep right across row 5 to top of right cage pocket
    (8, 19), // 59: drop down into right cage pocket
    (8, 16), // 60: sweep left across right cage pocket
    (9, 19), // 61: sweep back right out of right cage pocket
  ];

  /// True zero-backtrack opening route for homing-ghost levels (L7-L10):
  /// sweeps up the right highway -> outer right alcove -> far-right edge ->
  /// full top-right bar -> inner-right shaft -> center row 5 -> inner-left
  /// shaft -> full top-left bar -> far-left edge -> outer left alcove ->
  /// left highway -> one-way cage-bridge U -> row 5 right. Never revisits a
  /// corridor or doubles back over a freshly spawned homing ghost wake.
  static const List<(int, int)> _homingOpeningRoute = <(int, int)>[
    (23, 22),
    (9, 22),
    (9, 27),
    (1, 27),
    (1, 16),
    (5, 16),
    (5, 13),
    (1, 13),
    (1, 2),
    (9, 2),
    (9, 7),
    (5, 7),
    (5, 10),
    (8, 10),
    (8, 13),
    (11, 13),
    (11, 16),
    (8, 16),
    (8, 19),
    (5, 19),
    (5, 25),
  ];

  List<(int, int)> get _activeOpeningRoute =>
      _adapter.homingGhosts ? _homingOpeningRoute : _openingRoute;

  /// Advances `_openingWaypointIdx` past reached waypoints, already-cleared
  /// cage pockets, and already-cleared corridor segments.
  void _advanceOpeningRoute(
    (int, int) pacCell,
    int midC,
    bool Function((int, int)) isNearCage,
  ) {
    final int deaths = _adapter.deaths;
    final List<(int, int)> route = _activeOpeningRoute;
    if (deaths != 0 || _openingWaypointIdx >= route.length) return;

    bool hasLeftCagePellet = false;
    bool hasRightCagePellet = false;
    for (int u = 0; u < _pelUniqueCount; u++) {
      final int pi = _pelUniqueIdx[u];
      final int r = _pelRow[pi];
      final int c = _pelCol[pi];
      if (!isNearCage((r, c))) continue;
      if (c < midC) {
        hasLeftCagePellet = true;
      } else {
        hasRightCagePellet = true;
      }
      if (hasLeftCagePellet && hasRightCagePellet) break;
    }
    bool segmentHasPellets((int, int) a, (int, int) b) {
      final int minR = min(a.$1, b.$1) - 1;
      final int maxR = max(a.$1, b.$1) + 1;
      final int minC = min(a.$2, b.$2) - 1;
      final int maxC = max(a.$2, b.$2) + 1;
      for (int u = 0; u < _pelUniqueCount; u++) {
        final int pi = _pelUniqueIdx[u];
        final int pr = _pelRow[pi];
        final int pc = _pelCol[pi];
        if (pr >= minR && pr <= maxR && pc >= minC && pc <= maxC) {
          return true;
        }
      }
      return false;
    }

    while (_openingWaypointIdx < route.length) {
      final (int, int) wp = route[_openingWaypointIdx];
      final (int, int) prevWp = _openingWaypointIdx > 0
          ? route[_openingWaypointIdx - 1]
          : pacCell;
      final int distToWp =
          (pacCell.$1 - wp.$1).abs() + (pacCell.$2 - wp.$2).abs();
      final bool isBridgeWp =
          _adapter.homingGhosts && wp.$1 == 11 && (wp.$2 == 13 || wp.$2 == 16);
      final bool emptyCageWp =
          (isNearCage(wp) || isBridgeWp) &&
          !isNearCage(pacCell) &&
          ((wp.$2 < midC && !hasLeftCagePellet && !hasRightCagePellet) ||
              (!isBridgeWp && wp.$2 < midC && !hasLeftCagePellet) ||
              (wp.$2 >= midC && !hasRightCagePellet));
      final bool emptySegment =
          !isNearCage(pacCell) && !isBridgeWp && !segmentHasPellets(prevWp, wp);
      if (distToWp <= 1 || emptyCageWp || emptySegment) {
        _openingWaypointIdx++;
      } else {
        break;
      }
    }

    // On homing levels, if an early evasion pushes Pacman far off the active
    // opening segment `[prevWp -> curWp]` (e.g. through the portal), snap
    // forward to the nearest remaining uncollected waypoint or cleanly exit
    // `'open'` into `'top'`. Measuring distance to the segment (not just
    // `curWp`) preserves long full-width sweeps like `(5, 27) -> (5, 2)`.
    if (_adapter.homingGhosts &&
        _elapsedSec > 3.5 &&
        _openingWaypointIdx < route.length) {
      final (int, int) curWp = route[_openingWaypointIdx];
      final (int, int) prevWp = _openingWaypointIdx > 0
          ? route[_openingWaypointIdx - 1]
          : pacCell;
      final int minR = min(prevWp.$1, curWp.$1);
      final int maxR = max(prevWp.$1, curWp.$1);
      final int minC = min(prevWp.$2, curWp.$2);
      final int maxC = max(prevWp.$2, curWp.$2);
      final int distToSeg =
          max<int>(0, minR - pacCell.$1) +
          max<int>(0, pacCell.$1 - maxR) +
          max<int>(0, minC - pacCell.$2) +
          max<int>(0, pacCell.$2 - maxC);
      if (distToSeg > 12) {
        int? bestIdx;
        int bestDist = 1 << 20;
        for (int i = _openingWaypointIdx + 1; i < route.length; i++) {
          final (int, int) wp = route[i];
          final int d = (pacCell.$1 - wp.$1).abs() + (pacCell.$2 - wp.$2).abs();
          if (d <= 14 && d < bestDist && segmentHasPellets(route[i - 1], wp)) {
            bestDist = d;
            bestIdx = i;
          }
        }
        _openingWaypointIdx = bestIdx ?? route.length;
      }
    }
  }

  /// Direct opening-route execution: when in `'open'` phase and the next
  /// scripted waypoint is reachable and not blocked by a ghost, target it
  /// directly instead of letting the generic block planner divert into side
  /// pockets. Micro-level MPC ghost evasion still overrides for live threats.
  ({
    (int, int) target,
    (int, int) waypoint,
    bool isSuper,
    int stepsToTurn,
    bool doubleTurnAhead,
    double? nextLegAngle,
    bool wallStopTurn,
  })?
  _tryOpeningRouteTarget(
    (int, int) pacCell,
    ({Int32List dist, Int32List parent}) bfs,
    Int32List ghostDist,
  ) {
    final List<(int, int)> route = _activeOpeningRoute;
    final (int, int) rawOpenWp = route[_openingWaypointIdx];
    final (int, int) openTarget = _nearestPassable(rawOpenWp.$1, rawOpenWp.$2);
    final int targetIdx = openTarget.$1 * _cols + openTarget.$2;
    final int minWpGhostDist = _adapter.homingGhosts ? 3 : 5;
    ({Int32List dist, Int32List parent}) activeBfs = bfs;
    int distToTarget = activeBfs.dist[targetIdx];
    if (distToTarget <= 0) {
      activeBfs = _runBfs(
        pacCell,
        ghostDist,
        minSafeGhostDist: -1,
        useAltBuffer: true,
      );
      distToTarget = activeBfs.dist[targetIdx];
    }
    if (distToTarget <= 0 ||
        (ghostDist[targetIdx] < minWpGhostDist && distToTarget <= 5)) {
      return null;
    }
    _lastStrategyTag = 'open';
    _lockedBlockCells
      ..clear()
      ..addAll(
        route
            .skip(_openingWaypointIdx)
            .map(((int, int) wp) => _nearestPassable(wp.$1, wp.$2)),
      );
    _secondaryBlockCells.clear();
    _primaryBlockWeight = 20.0;
    _secondaryBlockWeight = 0.0;
    final (int, int) wp = _waypointAlongPath(
      pacCell,
      openTarget,
      activeBfs.parent,
    );
    final ({
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })
    turn = _turnProfile(pacCell, openTarget, activeBfs.parent);
    int stepsToTurn = turn.stepsToTurn;
    double? nextLegAngle = turn.nextLegAngle;
    bool wallStopTurn = turn.wallStopTurn;
    // Preview the turn into the next opening waypoint when approaching the end
    // of a straight opening leg so Pacman brakes in time for mid-corridor gaps.
    if (nextLegAngle == null && _openingWaypointIdx + 1 < route.length) {
      final (int, int) nextRaw = route[_openingWaypointIdx + 1];
      final (int, int) nextTarget = _nearestPassable(nextRaw.$1, nextRaw.$2);
      final int dR = nextTarget.$1 - openTarget.$1;
      final int dC = nextTarget.$2 - openTarget.$2;
      final int aR = (openTarget.$1 - pacCell.$1).sign;
      final int aC = (openTarget.$2 - pacCell.$2).sign;
      final int nextDr = dR.abs() >= dC.abs() ? dR.sign : 0;
      final int nextDc = dC.abs() > dR.abs() ? dC.sign : 0;
      if ((nextDr != 0 || nextDc != 0) && (nextDr != aR || nextDc != aC)) {
        stepsToTurn = distToTarget;
        nextLegAngle = atan2(-nextDc.toDouble(), nextDr.toDouble());
        final int beyondR = openTarget.$1 + aR;
        final int beyondC = (openTarget.$2 + aC + _cols) % _cols;
        wallStopTurn =
            beyondR < 0 || beyondR >= _rows || !_passable[beyondR][beyondC];
      }
    }
    return (
      target: openTarget,
      waypoint: wp,
      isSuper: false,
      stepsToTurn: stepsToTurn,
      doubleTurnAhead: turn.doubleTurnAhead,
      nextLegAngle: nextLegAngle,
      wallStopTurn: wallStopTurn,
    );
  }

  /// Top-down cage-pocket attack: when only cage-adjacent pellets remain in
  /// the top half, never approach row-8 cage pellets from below through the
  /// ghost spawner ring. Always route up to the row-5 entry gate (`(5, 10)` for
  /// left pocket, `(5, 19)` for right pocket), drop in from the top to clear
  /// one entire side, then exit outward and cross row 5 for the other side.
  ({
    (int, int) target,
    (int, int) waypoint,
    bool isSuper,
    int stepsToTurn,
    bool doubleTurnAhead,
    double? nextLegAngle,
    bool wallStopTurn,
  })?
  _tryTopDownCageAttack(
    (int, int) pacCell,
    int midC,
    bool Function((int, int)) isNearCage,
    ({Int32List dist, Int32List parent}) bfs,
  ) {
    final List<(int, int)> leftCage = <(int, int)>[];
    final List<(int, int)> rightCage = <(int, int)>[];
    for (int u = 0; u < _pelUniqueCount; u++) {
      final int pi = _pelUniqueIdx[u];
      final (int, int) c = (_pelRow[pi], _pelCol[pi]);
      if (!isNearCage(c)) continue;
      if (c.$2 < midC) {
        leftCage.add(c);
      } else {
        rightCage.add(c);
      }
    }
    if (leftCage.isEmpty && rightCage.isEmpty) return null;

    final bool targetLeft =
        leftCage.isNotEmpty && (rightCage.isEmpty || pacCell.$2 < midC);
    final bool onTargetSide = (pacCell.$2 < midC) == targetLeft;
    final bool needTopEntry =
        (pacCell.$1 > 7 && !isNearCage(pacCell)) ||
        (isNearCage(pacCell) && !onTargetSide);
    if (!needTopEntry) return null;

    final (int, int) rawGate = targetLeft ? (5, 10) : (5, 19);
    final (int, int) gateTarget = _nearestPassable(rawGate.$1, rawGate.$2);
    if (bfs.dist[gateTarget.$1 * _cols + gateTarget.$2] <= 0) return null;

    _lastStrategyTag = 'cageTop';
    _lockedBlockCells
      ..clear()
      ..add(gateTarget)
      ..addAll(targetLeft ? leftCage : rightCage);
    _secondaryBlockCells.clear();
    _primaryBlockWeight = 20.0;
    _secondaryBlockWeight = 0.0;
    final (int, int) wp = _waypointAlongPath(pacCell, gateTarget, bfs.parent);
    final ({
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })
    turn = _turnProfile(pacCell, gateTarget, bfs.parent);
    return (
      target: gateTarget,
      waypoint: wp,
      isSuper: false,
      stepsToTurn: turn.stepsToTurn,
      doubleTurnAhead: turn.doubleTurnAhead,
      nextLegAngle: turn.nextLegAngle,
      wallStopTurn: turn.wallStopTurn,
    );
  }
}
