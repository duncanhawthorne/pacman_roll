part of '../maze_solver.dart';

/// Macro strategy: continuous-sweep pellet block planning and target selection.
extension _MazeSolverMacro on MazeSolver {
  ({
    (int, int) target,
    (int, int) waypoint,
    bool isSuper,
    int stepsToTurn,
    bool doubleTurnAhead,
    double? nextLegAngle,
    bool wallStopTurn,
  })?
  _chooseMacroTarget(
    Pacman pac,
    (int, int) pacCell,
    List<List<int>> ghostDist,
    int ghostCount,
  ) {
    final List<Pellet> pellets = world.pellets.children
        .whereType<Pellet>()
        .toList();
    if (pellets.isEmpty) return null;

    ({List<List<int>> dist, List<List<(int, int)?>> parent}) bfs = _runBfs(
      pacCell,
      ghostDist,
      minSafeGhostDist: MazeSolver._ghostAvoidSteps,
    );

    final Set<(int, int)> trailSet = game.level.homingGhosts
        ? _recentTrail.map((((int, int), double) e) => e.$1).toSet()
        : <(int, int)>{};
    final int pacGhostDist = ghostDist[pacCell.$1][pacCell.$2];
    final bool earlyGame = ghostCount <= 6;
    final double speed = _pacVelBlocks.length;
    final double vxNorm = speed > 1.0 ? _pacVelBlocks.x / speed : 0;
    final double vyNorm = speed > 1.0 ? _pacVelBlocks.y / speed : 0;

    // Current unit gravity vector (downward in screen/maze frame).
    final double curGx = -sin(_currentAngle);
    final double curGy = cos(_currentAngle);

    // Compute centroid of active dangerous ghosts to bias staying "above" them
    // (opposite gravity direction) so falling ghosts fall away from Pacman.
    final List<Ghost> activeGhosts = _dangerousGhosts();
    double ghostCenterX = 0;
    double ghostCenterY = 0;
    if (activeGhosts.isNotEmpty) {
      for (final Ghost g in activeGhosts) {
        ghostCenterX += g.position.x;
        ghostCenterY += g.position.y;
      }
      ghostCenterX /= activeGhosts.length;
      ghostCenterY /= activeGhosts.length;
    }
    final double bw = maze.dimensions.blockWidth;

    // Update or acquire primary & secondary locked safe pellet blocks:
    // non-backtracking (potentially snaked) routes through the maze of 4..10
    // pellets that are safe and above the ghost pack.
    final Map<(int, int), Pellet> pelletByCell = <(int, int), Pellet>{};
    for (final Pellet p in pellets) {
      final (int, int) rc = _worldToCell(p.position);
      pelletByCell[_nearestPassable(rc.$1, rc.$2)] = p;
    }

    // 3-Phase Macro Strategy:
    // 1) 'open': head immediately to the top half via the right vertical
    //    highway (cols 22..23) and begin clearing the top.
    // 2) 'top': clear top half (deprioritizing the 6-8 pellets right next to
    //    the cage spawn point) while keeping ghosts in the bottom half.
    // 3) 'bot': once top is clean, clear bottom half (keeping ghosts in top).
    // 4) 'end': finish any remaining cage-adjacent pellets.
    final int midR = _rows ~/ 2;
    final int midC = _cols ~/ 2;
    final (int, int) ghostStartCell = _worldToCell(maze.dimensions.ghostStart);
    // Exact 6-8 difficult pellets directly above/beside the cage spawn point
    // (in _p1Encoded: rows 8..9, cols 10..20 around ghostStart at (15, 11)).
    bool isNearCage((int, int) c) =>
        c.$1 >= ghostStartCell.$1 - 4 &&
        c.$1 <= ghostStartCell.$1 + 1 &&
        (c.$2 - ghostStartCell.$2).abs() <= 5;
    int topNonCageRem = 0;
    int bottomRem = 0;
    for (final (int, int) c in pelletByCell.keys) {
      if (c.$1 < midR) {
        if (!isNearCage(c)) topNonCageRem++;
      } else {
        bottomRem++;
      }
    }
    final int deaths = game.session.numberOfDeathsNotifier.value;
    final bool inOpening =
        deaths == 0 &&
        pacCell.$1 >= midR &&
        _initialPellets > 0 &&
        pellets.length > (_initialPellets * 0.75).round();
    final String macroPhase = inOpening
        ? 'open'
        : (topNonCageRem > 0 ? 'top' : (bottomRem > 0 ? 'bot' : 'end'));
    _lastMacroPhase = macroPhase;

    double phaseBonusForCell((int, int) cell) {
      if (macroPhase == 'open') {
        if (isNearCage(cell)) return -22.0;
        final bool onRightHighway =
            cell.$2 >= 21 && cell.$2 <= 24 && cell.$1 <= 24;
        final bool onStartToRight =
            cell.$1 >= 22 && cell.$1 <= 24 && cell.$2 >= 16 && cell.$2 <= 23;
        final bool inTopHalf = cell.$1 < midR;
        if (inTopHalf || onRightHighway) return 26.0;
        if (onStartToRight) return 22.0;
        return -12.0;
      }
      if (macroPhase == 'top') {
        if (isNearCage(cell)) return -22.0;
        return cell.$1 < midR ? 26.0 : -16.0;
      }
      if (macroPhase == 'bot') {
        if (isNearCage(cell)) return -16.0;
        return cell.$1 >= midR ? 18.0 : -10.0;
      }
      return 0.0;
    }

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
    if (shouldReplanBlock && pellets.isNotEmpty) {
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
      final List<(double, List<(int, int)>)> candidates =
          <(double, List<(int, int)>)>[];
      for (final MapEntry<(int, int), Pellet> entry in pelletByCell.entries) {
        final (int, int) seed = entry.key;
        final int seedDist = bfs.dist[seed.$1][seed.$2];
        final bool inTargetHalf =
            (macroPhase == 'top' && seed.$1 < midR && !isNearCage(seed)) ||
            (macroPhase == 'bot' && seed.$1 >= midR && !isNearCage(seed));
        final int maxSeedDist = inTargetHalf ? 28 : 14;
        if (seedDist < 0 || seedDist > maxSeedDist) continue;
        final int seedGd = ghostDist[seed.$1][seed.$2];
        if (seedGd < 5) continue;

        final double seedAbove = activeGhosts.isEmpty
            ? 4.0
            : -(((entry.value.position.x - ghostCenterX) / bw) * curGx +
                  ((entry.value.position.y - ghostCenterY) / bw) * curGy);
        if (seedGd < 10 && seedAbove < 0) continue;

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
                if (!visited.contains(cell2) &&
                    pelletByCell.containsKey(cell2)) {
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
            flowBonus += (fux * vxNorm + fuy * vyNorm) * 6.0;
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
        final double cornerFirstBonus = (earlyGame && isOuterCorner)
            ? 6.0
            : 0.0;
        // Homing-ghost trail-heat penalty: discourage doubling back into our
        // recent breadcrumb trail where homing ghosts are about to spawn.
        double trailHeatPenalty = 0.0;
        if (trailSet.isNotEmpty) {
          if (trailSet.contains(seed)) {
            trailHeatPenalty += 10.0;
          }
          int trailHits = 0;
          for (final (int, int) rc in routePellets) {
            if (trailSet.contains(rc)) trailHits++;
          }
          trailHeatPenalty += trailHits * 1.5;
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
            trailHeatPenalty +
            (overlapsPrev ? 6.0 : 0.0);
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
            final double cost = (dr + dc).toDouble() + (gd < 4 ? 12.0 : 0.0);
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
    final Set<(int, int)> lockedSet = _lockedBlockCells.toSet();
    final Set<(int, int)> secondarySet = _secondaryBlockCells.toSet();

    // Fixed-spawner early-clear: on L3-L6, clear pellets near the ghost spawn
    // point early while ghost count is low so they aren't left for endgame.
    final bool fixedSpawnerEarly =
        game.level.multipleSpawningGhosts &&
        !game.level.homingGhosts &&
        ghostCount <= 8;
    final Vector2 spawnWorld = maze.dimensions.ghostStart;

    // Quadrant / Region Completion ("Clean as You Go"): count remaining
    // pellets per 2x2 quadrant so Pacman finishes stragglers in its current
    // quadrant before leaving for another part of the board.
    int quadOf(int r, int c) => (r >= midR ? 2 : 0) + (c >= midC ? 1 : 0);
    final List<int> quadCounts = List<int>.filled(4, 0);
    for (final (int r, int c) in pelletByCell.keys) {
      quadCounts[quadOf(r, c)]++;
    }
    final int pacQuad = quadOf(pacCell.$1, pacCell.$2);
    _lastPacQuad = pacQuad;
    _lastPacQuadRem = quadCounts[pacQuad];

    // Scared ghosts for super-pellet hunt mode.
    final List<Ghost> scaredGhosts = _scaredGhosts();

    ({
      (int, int) target,
      (int, int) waypoint,
      bool isSuper,
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })?
    pickBest(List<List<int>> dist, List<List<(int, int)?>> parent) {
      (int, int)? bestCell;
      (int, int)? bestWp;
      bool bestIsSuper = false;
      String bestTag = 'free';
      double bestCost = double.infinity;

      // Opportunistic hunt mode: if a scared ghost is nearby, eat it to thin
      // the herd and buy safe sweeping time.
      if (scaredGhosts.isNotEmpty) {
        for (final Ghost sg in scaredGhosts) {
          final (int, int) rc = _worldToCell(sg.position);
          final (int, int) c = _nearestPassable(rc.$1, rc.$2);
          final int d = dist[c.$1][c.$2];
          if (d >= 0 && d <= 10) {
            final double huntCost = d.toDouble() - 18.0;
            if (huntCost < bestCost) {
              bestCost = huntCost;
              bestCell = c;
              bestIsSuper = true;
              bestTag = 'hunt';
            }
          }
        }
      }

      for (final Pellet p in pellets) {
        final (int, int) rc = _worldToCell(p.position);
        final (int, int) c = _nearestPassable(rc.$1, rc.$2);
        final int d = dist[c.$1][c.$2];
        if (d < 0) continue;

        double cost = d.toDouble();
        String tag = 'free';

        // Strongly prioritize following the ordered multi-pellet sweep plan:
        // the next pellet in sequence gets the highest weight so Pacman sweeps
        // the 5-10 pellet plan in order rather than jumping around.
        final int planIdx = _lockedBlockCells.indexOf(c);
        if (planIdx == 0) {
          cost -= _primaryBlockWeight + 4.0;
          tag = 'blk1';
        } else if (planIdx > 0) {
          cost -= (_primaryBlockWeight - planIdx * 0.6).clamp(12.0, 20.0);
          tag = 'blk1';
        } else if (secondarySet.contains(c)) {
          cost -= _secondaryBlockWeight;
          tag = 'blk2';
        }
        // Apply 3-phase strategy (opening -> top half -> bottom half, saving
        // cage-adjacent pellets for last).
        cost -= phaseBonusForCell(c) * 0.7;

        // Clean-as-you-go quadrant bonus: finish the remaining stragglers in
        // Pacman's current quadrant before crossing a ghost-filled board.
        if (quadOf(c.$1, c.$2) == pacQuad && d <= 12) {
          final int qRem = quadCounts[pacQuad];
          cost -= qRem <= 12 ? 6.5 : 2.5;
          if (tag == 'free' && qRem <= 12) tag = 'quad';
        }

        // Forward-flow bias: prefer pellets aligned with current velocity.
        if (speed > 2.0) {
          final double dx = p.position.x - pac.position.x;
          final double dy = p.position.y - pac.position.y;
          final double len = sqrt(dx * dx + dy * dy);
          if (len > 1e-4) {
            final double dot = (dx / len) * vxNorm + (dy / len) * vyNorm;
            cost -= dot * 2.2;
          }
        }

        // Dead-end / pocket escape-margin check: clear pockets early while
        // ghost count is low, but avoid diving into a 1-exit pocket if a ghost
        // is close enough to trap Pacman inside.
        final int deg = _cellDegree[c.$1][c.$2];
        if (deg <= 2) {
          if (earlyGame) {
            cost -= 1.5;
          } else if (ghostDist[c.$1][c.$2] <= d + 4) {
            cost += 8.0;
          }
        }

        // Fixed-spawner early-clear: clear pellets 4..9 blocks from ghostStart
        // early before 20+ ghosts crowd the center.
        if (fixedSpawnerEarly) {
          final double distToSpawn = p.position.distanceTo(spawnWorld) / bw;
          if (distToSpawn >= 3.5 && distToSpawn <= 9.5) {
            cost -= 5.0;
            if (tag == 'free') tag = 'earlySpn';
          }
        }

        // Homing-ghost loop bias: prefer outer-ring perimeter pellets and
        // strongly avoid backtracking into our own recent wake.
        if (game.level.homingGhosts) {
          final double normR = ((c.$1 / max(1, _rows - 1)) - 0.5).abs();
          final double normC = ((c.$2 / max(1, _cols - 1)) - 0.5).abs();
          cost -= (normR + normC) * 2.5;
          if (tag == 'free') tag = 'loop';
        }
        if (trailSet.isNotEmpty && trailSet.contains(c)) {
          cost += 6.0;
        }

        // Opportunistically grab super pellets when ghosts are nearby or dense.
        final bool isSuper = p is SuperPellet;
        if (isSuper && (pacGhostDist <= 10 || ghostCount >= 10) && d <= 14) {
          cost -= 12.0;
          tag = 'super';
        }

        // Stay-above-ghosts bias: strongly prefer pellets "above" the ghost
        // centroid (opposite gravity direction) so Pacman cleans up safe
        // high-ground regions before descending toward the ghost pack.
        if (activeGhosts.isNotEmpty) {
          final double relX = (p.position.x - ghostCenterX) / bw;
          final double relY = (p.position.y - ghostCenterY) / bw;
          // Negative dot with gravity means the pellet is "above" the ghost pack.
          final double aboveScore = -(relX * curGx + relY * curGy);
          cost -= aboveScore.clamp(-8.0, 8.0) * 0.9;
        }

        // Safe local cleanup: when ghosts are far away, actively sweep nearby
        // pellets that keep or increase distance from ghosts before diving down.
        if (pacGhostDist >= 8 &&
            d <= 10 &&
            ghostDist[c.$1][c.$2] >= pacGhostDist) {
          cost -= 3.0;
        }

        // Target hysteresis: stick with the current macro target if still
        // reachable so we don't ping-pong between two distant pellets.
        if (_lastTargetCell != null && c == _lastTargetCell) {
          cost -= lockedSet.isEmpty ? 6.0 : 3.5;
        }

        if (cost < bestCost) {
          bestCost = cost;
          bestCell = c;
          bestIsSuper = isSuper;
          bestTag = tag;
        }
      }

      if (bestCell == null) return null;
      _lastStrategyTag = bestTag;
      bestWp = _waypointAlongPath(pacCell, bestCell, parent);
      final ({
        int stepsToTurn,
        bool doubleTurnAhead,
        double? nextLegAngle,
        bool wallStopTurn,
      })
      turn = _turnProfile(pacCell, bestCell, parent);
      return (
        target: bestCell,
        waypoint: bestWp,
        isSuper: bestIsSuper,
        stepsToTurn: turn.stepsToTurn,
        doubleTurnAhead: turn.doubleTurnAhead,
        nextLegAngle: turn.nextLegAngle,
        wallStopTurn: turn.wallStopTurn,
      );
    }

    ({
      (int, int) target,
      (int, int) waypoint,
      bool isSuper,
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })?
    res = pickBest(bfs.dist, bfs.parent);
    if (res == null) {
      bfs = _runBfs(pacCell, ghostDist, minSafeGhostDist: 1);
      res = pickBest(bfs.dist, bfs.parent);
    }
    if (res == null) {
      bfs = _runBfs(pacCell, ghostDist, minSafeGhostDist: -1);
      res = pickBest(bfs.dist, bfs.parent);
    }
    return res;
  }
}
