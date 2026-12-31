part of '../maze_solver.dart';

/// Multi-pellet sweep block planning, scoring, and disconnected-line chaining.
extension _MazeSolverBlocks on MazeSolver {
  /// Updates `_lockedBlockCells` (primary) and `_secondaryBlockCells`
  /// (secondary) with non-backtracking sweep routes of safe pellets.
  void _updatePlannedBlocks({
    required SolverPacman pac,
    required (int, int) pacCell,
    required List<SolverPellet> pellets,
    required Map<(int, int), SolverPellet> pelletByCell,
    required ({List<List<int>> dist, List<List<(int, int)?>> parent}) bfs,
    required List<List<int>> ghostDist,
    required List<SolverGhost> activeGhosts,
    required double ghostCenterX,
    required double ghostCenterY,
    required double curGx,
    required double curGy,
    required double bw,
    required int pacGhostDist,
    required bool earlyGame,
    required double speed,
    required double vxNorm,
    required double vyNorm,
    required Set<(int, int)> trailSet,
    required String macroPhase,
    required int topHalfMaxRow,
    required bool Function((int, int)) isNearCage,
    required bool Function((int, int)) cageCellSafeNow,
    required double Function((int, int)) phaseBonusForCell,
  }) {
    _lockedBlockCells.removeWhere(
      ((int, int) cell) =>
          !pelletByCell.containsKey(cell) ||
          bfs.dist[cell.$1][cell.$2] < 0 ||
          ghostDist[cell.$1][cell.$2] < 4,
    );
    _secondaryBlockCells.removeWhere(
      ((int, int) cell) =>
          !pelletByCell.containsKey(cell) ||
          bfs.dist[cell.$1][cell.$2] < 0 ||
          ghostDist[cell.$1][cell.$2] < 4,
    );
    final bool pelletCollected = pellets.length != _lastPelletCountForBlock;
    final bool shouldReplanBlock =
        pelletCollected ||
        (_lockedBlockCells.isEmpty && _secondaryBlockCells.isEmpty) ||
        (_elapsedSec - _lastBlockPlanSec) >= MazeSolver._blockReplanSec;
    if (!shouldReplanBlock || pellets.isEmpty) return;

    _lastBlockPlanSec = _elapsedSec;
    _lastPelletCountForBlock = pellets.length;
    // Scale planned sweep block size with remaining pellets:
    // early game (many dots): 5..15 pellets; mid: 4..10; late: 3..6.
    final int maxPlanLen = pellets.length >= 120
        ? 15
        : (pellets.length >= 50 ? 10 : 6);
    final int maxPlanSteps = pellets.length >= 120
        ? 22
        : (pellets.length >= 50 ? 16 : 12);
    final int minPlanLen = pellets.length >= 120
        ? 5
        : (pellets.length >= 50 ? 4 : min(3, pellets.length));
    final Set<(int, int)> prevPrimarySet = _lockedBlockCells.toSet();
    final List<(double, double)> ghostGridPos = <(double, double)>[
      for (final SolverGhost g in activeGhosts) _worldToGridFloat(g.position),
    ];
    final List<(double, List<(int, int)>)> candidates =
        <(double, List<(int, int)>)>[];

    for (final MapEntry<(int, int), SolverPellet> entry
        in pelletByCell.entries) {
      final (int, int) seed = entry.key;
      final int seedDist = bfs.dist[seed.$1][seed.$2];
      final int midR = _rows ~/ 2;
      final bool inTargetHalf =
          (macroPhase == 'top' &&
              seed.$1 <= topHalfMaxRow &&
              (!isNearCage(seed) || cageCellSafeNow(seed))) ||
          (macroPhase == 'bot' &&
              seed.$1 >
                  ((_adapter.homingGhosts && _homingAirlockActive)
                      ? midR - 1
                      : topHalfMaxRow) &&
              !isNearCage(seed));
      if (_adapter.homingGhosts && _homingAirlockActive && !inTargetHalf) {
        continue;
      }
      final int maxSeedDist = inTargetHalf
          ? ((_adapter.homingGhosts && _homingAirlockActive) ? 60 : 28)
          : 14;
      if (seedDist < 0 || seedDist > maxSeedDist) continue;
      final int seedGd = ghostDist[seed.$1][seed.$2];
      if (seedGd < 5) continue;

      final double seedAbove = activeGhosts.isEmpty
          ? 4.0
          : -(((entry.value.position.x - ghostCenterX) / bw) * curGx +
                ((entry.value.position.y - ghostCenterY) / bw) * curGy);
      if (seedGd < 10 &&
          seedAbove < 0 &&
          !(_adapter.homingGhosts && _homingAirlockActive)) {
        continue;
      }

      // Greedily trace a single non-backtracking route from `seed`.
      final Set<(int, int)> visited = <(int, int)>{seed};
      final List<(int, int)> routePellets = <(int, int)>[seed];
      (int, int) cur = seed;
      (int, int) prevDir = (0, 0);
      int stepsTaken = 0;
      int lastPelletStep = 0;
      int emptyStreak = 0;
      int routeTurns = 0;
      double sumAbove = seedAbove.clamp(-6.0, 6.0);

      while (routePellets.length < maxPlanLen && stepsTaken < maxPlanSteps) {
        (int, int)? bestNext;
        (int, int) bestDir = (0, 0);
        double bestNextScore = -1e9;
        double bestNextAbove = 0;

        for (final (int dr, int dc) in MazeSolver._dirs) {
          final int nr = cur.$1 + dr;
          if (nr < 0 || nr >= _rows) continue;
          final int nc = (cur.$2 + dc + _cols) % _cols;
          if (!_passable[nr][nc]) continue;
          final (int, int) next = (nr, nc);
          if (visited.contains(next)) continue;
          final int ngd = ghostDist[nr][nc];
          if (ngd < 5) continue;

          final Vector2 nPos = _cellToWorld(nr, nc);
          final double nAbove = activeGhosts.isEmpty
              ? 4.0
              : -(((nPos.x - ghostCenterX) / bw) * curGx +
                    ((nPos.y - ghostCenterY) / bw) * curGy);
          if (ngd < 10 && nAbove < -1.0) continue;

          final bool hasPellet = pelletByCell.containsKey(next);
          double nScore = hasPellet ? 12.0 : 0.0;
          if (prevDir != (0, 0)) {
            if (prevDir == (dr, dc)) {
              // In early game, strongly prefer long straightaways to whiz
              // down at high speed and chomp pellets quickly.
              nScore += earlyGame ? 9.0 : 3.5;
            } else {
              // Prefer 90-degree wall-stop corners (solid wall directly ahead
              // stops forward momentum cleanly) over mid-corridor side gaps.
              final int beyondR = cur.$1 + prevDir.$1;
              final int beyondC = (cur.$2 + prevDir.$2 + _cols) % _cols;
              final bool isWallStop =
                  beyondR < 0 ||
                  beyondR >= _rows ||
                  !_passable[beyondR][beyondC];
              nScore += isWallStop ? 2.5 : -2.0;
            }
          }
          // 1-step lookahead: reward stepping onto an empty cell if it leads
          // directly into an unvisited pellet.
          if (!hasPellet) {
            bool leadsToPellet = false;
            for (final (int dr2, int dc2) in MazeSolver._dirs) {
              final int r2 = nr + dr2;
              if (r2 < 0 || r2 >= _rows) continue;
              final int c2 = (nc + dc2 + _cols) % _cols;
              final (int, int) cell2 = (r2, c2);
              if (!visited.contains(cell2) && pelletByCell.containsKey(cell2)) {
                leadsToPellet = true;
                break;
              }
            }
            if (leadsToPellet) {
              nScore += 4.0;
            }
          }
          nScore += nAbove.clamp(-4.0, 4.0) * 0.4;

          if (nScore > bestNextScore) {
            bestNextScore = nScore;
            bestNext = next;
            bestDir = (dr, dc);
            bestNextAbove = nAbove;
          }
        }

        if (bestNext == null) break;
        if (prevDir != (0, 0) && bestDir != prevDir) {
          routeTurns++;
        }
        visited.add(bestNext);
        cur = bestNext;
        prevDir = bestDir;
        stepsTaken++;

        if (pelletByCell.containsKey(bestNext)) {
          routePellets.add(bestNext);
          sumAbove += bestNextAbove.clamp(-6.0, 6.0);
          lastPelletStep = stepsTaken;
          emptyStreak = 0;
        } else {
          emptyStreak++;
          if (emptyStreak >= 2) break;
        }
      }

      if (routePellets.length < minPlanLen) continue;
      final int take = routePellets.length;
      final int routeLen = max(1, lastPelletStep);
      final double density = take / routeLen;
      final double avgAbove = sumAbove / take;
      // Strongly favor nearby, dense, single-sweep routes when relatively safe.
      final double distWeight = pacGhostDist >= 6 ? 1.5 : 0.9;
      final double nearbyBonus = (pacGhostDist >= 6 && seedDist <= 7)
          ? 8.0
          : 0.0;
      // Continuity bonus if this route overlaps the previous primary block.
      final bool overlapsPrev =
          prevPrimarySet.isNotEmpty &&
          routePellets.any(prevPrimarySet.contains);
      // Forward-heading & gravity-flow bonus: strongly prefer blocks ahead
      // in Pacman's current velocity and/or downward gravity direction so
      // Pacman flows smoothly into them instead of doubling back.
      double flowBonus = 0.0;
      double fdx = entry.value.position.x - pac.position.x;
      final double fdy = entry.value.position.y - pac.position.y;
      final double boardW = _cols * bw;
      if (fdx.abs() > boardW * 0.5) {
        fdx -= fdx.sign * boardW;
      }
      final double fLen = sqrt(fdx * fdx + fdy * fdy);
      if (fLen > 1e-4) {
        final double fux = fdx / fLen;
        final double fuy = fdy / fLen;
        if (speed > 1.5) {
          final double align = fux * vxNorm + fuy * vyNorm;
          flowBonus += align * (_adapter.homingGhosts ? 12.0 : 6.0);
          if (_adapter.homingGhosts && align < -0.35) {
            flowBonus += align * 10.0;
          }
        }
        flowBonus += (fux * curGx + fuy * curGy) * 4.5;
      }
      // Gravity-compatible route bonus: check whether tilting gravity in
      // this block's dominant sweep direction keeps nearby ghosts below.
      double sweepGravityBonus = 0.0;
      if (activeGhosts.isNotEmpty && routePellets.length >= 2) {
        final Vector2 pFirst = _cellToWorld(
          routePellets.first.$1,
          routePellets.first.$2,
        );
        final Vector2 pLast = _cellToWorld(
          routePellets.last.$1,
          routePellets.last.$2,
        );
        double sdx = pLast.x - pFirst.x;
        final double sdy = pLast.y - pFirst.y;
        if (sdx.abs() > boardW * 0.5) {
          sdx -= sdx.sign * boardW;
        }
        if (sdx * sdx + sdy * sdy > 1e-4) {
          final double sweepAngle = atan2(-sdx, sdy);
          final double sweepBelow = _computeBelowRatioAtGrid(
            seed.$1.toDouble(),
            seed.$2.toDouble(),
            activeGhosts,
            sweepAngle,
          );
          sweepGravityBonus = (sweepBelow - 0.5) * 10.0;
        }
      }
      // Early-game straightaway & corner-first bonus: clear hard outer
      // corners and long straightaways while ghosts are few, leaving open
      // multi-exit center corridors for the crowded late game.
      final double earlyStraightBonus = earlyGame
          ? (take - routeTurns * 2.5).clamp(0.0, 15.0) * 1.4
          : 0.0;
      final bool isOuterCorner =
          seed.$1 <= 5 ||
          seed.$1 >= _rows - 6 ||
          seed.$2 <= 5 ||
          seed.$2 >= _cols - 6;
      final double cornerFirstBonus = (earlyGame && isOuterCorner) ? 6.0 : 0.0;
      // Homing-ghost trail-heat & spawn-clock pocket penalty: strongly
      // discourage doubling back into our recent breadcrumb wake or diving
      // into a tight pocket right before a homing spawn tick.
      double trailHeatPenalty = 0.0;
      if (trailSet.isNotEmpty) {
        if (trailSet.contains(seed)) {
          trailHeatPenalty += 20.0;
        }
        int trailHits = 0;
        for (final (int, int) rc in routePellets) {
          if (trailSet.contains(rc)) trailHits++;
        }
        trailHeatPenalty += trailHits * 4.0;
      }
      if (_adapter.homingGhosts &&
          _adapter.ghostSpawnTimerLength >= 2 &&
          _timeToNextHomingSpawnSec <= 0.85 &&
          seedDist >= 2 &&
          (_cellDegree[seed.$1][seed.$2] <= 2 || isNearCage(seed))) {
        trailHeatPenalty += 18.0;
      }
      // Corridor ghost-train congestion penalty: penalize sweeping into a
      // corridor packed with multiple ghosts rolling along or near the block.
      double trainPenalty = 0.0;
      if (ghostGridPos.isNotEmpty) {
        int corridorGhosts = 0;
        for (final (double gr, double gc) in ghostGridPos) {
          for (final (int, int) rc in routePellets) {
            final double dr = gr - rc.$1;
            if (dr.abs() > 4.5) continue;
            final double dc = _wrappedDc(gc - rc.$2);
            if (dr * dr + dc * dc <= 20.25) {
              corridorGhosts++;
              break;
            }
          }
        }
        trainPenalty =
            corridorGhosts * 4.5 + (corridorGhosts >= 3 ? 15.0 : 0.0);
      }
      final double blockScore =
          take * 3.0 +
          density * 4.0 -
          seedDist * distWeight -
          routeLen * 0.25 +
          avgAbove * 0.8 +
          nearbyBonus +
          flowBonus +
          sweepGravityBonus +
          earlyStraightBonus +
          cornerFirstBonus +
          phaseBonusForCell(seed) -
          trailHeatPenalty -
          trainPenalty +
          (overlapsPrev
              ? ((_adapter.homingGhosts && _homingAirlockActive)
                    ? 26.0
                    : (seedDist <= 8 ? 14.0 : 6.0))
              : 0.0);
      candidates.add((blockScore, routePellets));
    }

    candidates.sort(
      ((double, List<(int, int)>) a, (double, List<(int, int)>) b) =>
          b.$1.compareTo(a.$1),
    );
    _lockedBlockCells.clear();
    _secondaryBlockCells.clear();
    if (candidates.isNotEmpty) {
      final double primaryScore = candidates.first.$1;
      _lockedBlockCells.addAll(candidates.first.$2);
      _primaryBlockWeight = 20.0;
      final Set<(int, int)> primarySet = _lockedBlockCells.toSet();
      // Pick the best non-overlapping secondary sweep block so Pacman can
      // gravitate toward either block without reversing and alternating.
      for (int i = 1; i < candidates.length; i++) {
        final List<(int, int)> candCells = candidates[i].$2;
        if (candCells.any(primarySet.contains)) continue;
        _secondaryBlockCells.addAll(candCells);
        final double gap = (primaryScore - candidates[i].$1).clamp(0.0, 20.0);
        _secondaryBlockWeight = (18.0 - gap * 0.3).clamp(12.0, 18.0);
        break;
      }
    }

    // Always maintain an ordered plan of up to 10 pellets: if the initial
    // contiguous line has fewer than min(10, pellets.length) pellets (or no
    // contiguous line met minPlanLen), chain disconnected follow-up lines
    // starting from the nearest remaining pellet to the end of the plan.
    final int targetPlanLen = min(10, pellets.length);
    if (_lockedBlockCells.length < targetPlanLen) {
      final Set<(int, int)> planned = _lockedBlockCells.toSet();
      while (_lockedBlockCells.length < targetPlanLen) {
        final (int, int) anchor = _lockedBlockCells.isNotEmpty
            ? _lockedBlockCells.last
            : pacCell;
        (int, int)? nextSeed;
        double bestSeedCost = double.infinity;
        for (final (int, int) cell in pelletByCell.keys) {
          if (planned.contains(cell)) continue;
          final int dr = (cell.$1 - anchor.$1).abs();
          int dc = (cell.$2 - anchor.$2).abs();
          if (dc > _cols ~/ 2) dc = _cols - dc;
          final int gd = ghostDist[cell.$1][cell.$2];
          double cost = (dr + dc).toDouble() + (gd < 4 ? 12.0 : 0.0);
          if (_adapter.homingGhosts) {
            cost -= phaseBonusForCell(cell) * 0.7;
          }
          if (cost < bestSeedCost) {
            bestSeedCost = cost;
            nextSeed = cell;
          }
        }
        if (nextSeed == null) break;

        // Greedily extend a contiguous sub-line from `nextSeed`.
        (int, int) cur = nextSeed;
        (int, int) prevDir = (0, 0);
        _lockedBlockCells.add(cur);
        planned.add(cur);
        final Set<(int, int)> subVisited = <(int, int)>{cur};
        int emptyStreak = 0;
        int subSteps = 0;
        while (_lockedBlockCells.length < targetPlanLen && subSteps < 14) {
          (int, int)? bestNext;
          (int, int) bestDir = (0, 0);
          double bestScore = -1e9;
          for (final (int dr, int dc) in MazeSolver._dirs) {
            final int nr = cur.$1 + dr;
            if (nr < 0 || nr >= _rows) continue;
            final int nc = (cur.$2 + dc + _cols) % _cols;
            if (!_passable[nr][nc]) continue;
            final (int, int) next = (nr, nc);
            if (subVisited.contains(next)) continue;
            final bool hasNewPellet =
                pelletByCell.containsKey(next) && !planned.contains(next);
            double s = hasNewPellet ? 12.0 : 0.0;
            if (prevDir != (0, 0) && prevDir == (dr, dc)) {
              s += 3.5;
            }
            if (ghostDist[nr][nc] < 4) {
              s -= 6.0;
            }
            if (s > bestScore) {
              bestScore = s;
              bestNext = next;
              bestDir = (dr, dc);
            }
          }
          if (bestNext == null) break;
          subVisited.add(bestNext);
          cur = bestNext;
          prevDir = bestDir;
          subSteps++;
          if (pelletByCell.containsKey(bestNext) &&
              !planned.contains(bestNext)) {
            _lockedBlockCells.add(bestNext);
            planned.add(bestNext);
            emptyStreak = 0;
          } else {
            emptyStreak++;
            if (emptyStreak >= 2) break;
          }
        }
      }
      _primaryBlockWeight = 20.0;
      // Remove any overlap from secondary block if chained pellets entered it.
      _secondaryBlockCells.removeWhere(planned.contains);
    }
  }
}
