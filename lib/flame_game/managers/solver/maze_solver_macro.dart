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
    SolverPacman pac,
    (int, int) pacCell,
    List<List<int>> ghostDist,
    int ghostCount,
  ) {
    final List<SolverPellet> pellets = _currentPellets();
    if (pellets.isEmpty) return null;

    ({List<List<int>> dist, List<List<(int, int)?>> parent}) bfs = _runBfs(
      pacCell,
      ghostDist,
      minSafeGhostDist: MazeSolver._ghostAvoidSteps,
    );

    final Set<(int, int)> trailSet = _adapter.homingGhosts
        ? _recentTrail
              .map((((int, int), double) e) => e.$1)
              .where(((int, int) c) => c != pacCell)
              .toSet()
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
    // On homing levels, weight same-half threats heavily so a large compacted
    // pack parked in the other half doesn't mask fresh local threats.
    final List<SolverGhost> activeGhosts = _dangerousGhosts();
    double ghostCenterX = 0;
    double ghostCenterY = 0;
    if (activeGhosts.isNotEmpty) {
      double wSum = 0;
      final int splitR = _rows ~/ 2;
      final bool pacTop = pacCell.$1 < splitR;
      for (final SolverGhost g in activeGhosts) {
        double w = 1.0;
        if (_adapter.homingGhosts) {
          final bool gTop = _worldToCell(g.position).$1 < splitR;
          w = gTop == pacTop ? 3.5 : 0.6;
        }
        ghostCenterX += g.position.x * w;
        ghostCenterY += g.position.y * w;
        wSum += w;
      }
      ghostCenterX /= wSum;
      ghostCenterY /= wSum;
    }
    final double bw = _adapter.blockWidth;

    // Update or acquire primary & secondary locked safe pellet blocks:
    // non-backtracking (potentially snaked) routes through the maze of 4..10
    // pellets that are safe and above the ghost pack.
    final Map<(int, int), SolverPellet> pelletByCell =
        <(int, int), SolverPellet>{};
    for (final SolverPellet p in pellets) {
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
    final (int, int) ghostStartCell = _worldToCell(_adapter.ghostStart);
    // Top half is strictly the rows above the ghost-cage / portal band
    // (rows 1..9 on _p1Encoded), so lower highway cells (rows 10..14) never
    // trap Life 2 in 'top' phase once the true top half is 100% clean.
    final int topHalfMaxRow = midR <= 6
        ? max(1, midR - 1)
        : (ghostStartCell.$1 - 2).clamp(6, midR - 1);
    // Exact 6-8 difficult pellets directly above/beside the cage spawn point
    // (in _p1Encoded: rows 8..9, cols 10..20 around ghostStart at (15, 11)).
    bool isNearCage((int, int) c) =>
        c.$1 >= ghostStartCell.$1 - 4 &&
        c.$1 <= ghostStartCell.$1 + 1 &&
        (c.$2 - ghostStartCell.$2).abs() <= 5;
    int topRem = 0;
    int topNonCageRem = 0;
    int botRem = 0;
    for (final (int, int) c in pelletByCell.keys) {
      if (c.$1 <= topHalfMaxRow) {
        topRem++;
        if (!isNearCage(c)) topNonCageRem++;
      } else {
        botRem++;
      }
    }

    if (_adapter.useScriptedOpening) {
      _advanceOpeningRoute(pacCell, pelletByCell, midC, isNearCage);
      final double maxOpenSec = _adapter.homingGhosts ? 14.0 : 35.0;
      if (topRem == 0 ||
          _elapsedSec > maxOpenSec ||
          (_adapter.homingGhosts && ghostCount >= 9) ||
          (pacCell.$1 > topHalfMaxRow + 2 && _elapsedSec > 12.0)) {
        _openingWaypointIdx = _activeOpeningRoute.length;
      }
    }
    final int deaths = _adapter.deaths;
    final List<(int, int)> openRoute = _activeOpeningRoute;
    final bool inOpening =
        _adapter.useScriptedOpening &&
        deaths == 0 &&
        _openingWaypointIdx < openRoute.length;

    // Multi-Pass "Hit-and-Run + Half-Flush" for homing levels (L7-L10):
    // clear Top cleanly first (via the zero-backtrack opening route while
    // ghost count is tiny and starting ghosts sink into Bottom), then sweep
    // Bottom. After the opening, if the active half gets genuinely congested
    // (>= 6 ghosts), evacuate immediately to the other half so gravity
    // compacts the old half's ghosts into a single pack.
    _lastTopRem = topRem;
    _lastBotRem = botRem;
    if (_adapter.homingGhosts) {
      int topGhosts = 0;
      int botGhosts = 0;
      for (final SolverGhost g in activeGhosts) {
        final int gr = _worldToCell(g.position).$1;
        if (gr < midR) {
          topGhosts++;
        } else {
          botGhosts++;
        }
      }
      _lastTopGhosts = topGhosts;
      _lastBotGhosts = botGhosts;
      final String prevHalf = _homingActiveHalf;
      String switchReason = '';
      if (topRem == 0 && botRem > 0) {
        if (_homingActiveHalf != 'bot') {
          _homingActiveHalf = 'bot';
          _homingHalfSwitchSec = _elapsedSec;
          _homingReachedActiveHalf = pacCell.$1 >= midR + 2;
          if (_homingReachedActiveHalf) {
            _homingHalfArrivedSec = _elapsedSec;
          }
          switchReason = 'topClean';
        }
      } else if (botRem == 0 && topRem > 0) {
        if (_homingActiveHalf != 'top') {
          _homingActiveHalf = 'top';
          _homingHalfSwitchSec = _elapsedSec;
          _homingReachedActiveHalf = pacCell.$1 <= topHalfMaxRow + 2;
          if (_homingReachedActiveHalf) {
            _homingHalfArrivedSec = _elapsedSec;
          }
          switchReason = 'botClean';
        }
      } else if (!inOpening && topRem > 0 && botRem > 0) {
        final bool activeIsTop = _homingActiveHalf == 'top';
        final int activeG = activeIsTop ? topGhosts : botGhosts;
        final int otherG = activeIsTop ? botGhosts : topGhosts;
        final int activeRem = activeIsTop ? topRem : botRem;
        final double sinceSwitch = _elapsedSec - _homingHalfSwitchSec;
        final double hungerSec = _elapsedSec - _lastPelletEatSec;
        final bool inTargetHalfNow = activeIsTop
            ? pacCell.$1 <= topHalfMaxRow + 2
            : pacCell.$1 >= midR + 2;
        if (inTargetHalfNow && !_homingReachedActiveHalf) {
          _homingReachedActiveHalf = true;
          _homingHalfArrivedSec = _elapsedSec;
        }
        final double sinceArrived = _elapsedSec - _homingHalfArrivedSec;
        final bool settledInHalf = inTargetHalfNow && sinceArrived >= 4.0;
        final bool congestedSwitch =
            sinceSwitch >= 6.0 &&
            ((settledInHalf &&
                    activeRem > 6 &&
                    activeG >= 7 &&
                    activeG >= otherG + 3) ||
                (settledInHalf &&
                    activeRem > 6 &&
                    hungerSec >= 1.5 &&
                    activeG >= 5 &&
                    activeG >= otherG + 2) ||
                (settledInHalf &&
                    hungerSec >= 3.0 &&
                    activeG >= 4 &&
                    activeG >= otherG + 2) ||
                (hungerSec >= 4.0 && activeG >= 6 && activeG >= otherG + 3));
        final bool pushedIntoOtherHalf =
            _homingReachedActiveHalf &&
            sinceSwitch >= 4.0 &&
            ((activeIsTop &&
                    pacCell.$1 >= midR + 1 &&
                    botGhosts <= topGhosts) ||
                (!activeIsTop &&
                    pacCell.$1 <= topHalfMaxRow + 2 &&
                    topGhosts <= botGhosts));
        if (congestedSwitch || pushedIntoOtherHalf) {
          _homingActiveHalf = activeIsTop ? 'bot' : 'top';
          _homingHalfSwitchSec = _elapsedSec;
          _homingReachedActiveHalf = pushedIntoOtherHalf;
          if (pushedIntoOtherHalf) {
            _homingHalfArrivedSec = _elapsedSec;
          }
          switchReason = congestedSwitch ? 'congested' : 'pushed';
        }
      }
      if (_homingActiveHalf != prevHalf) {
        _homingHalfSwitchCount++;
        _lockedBlockCells.clear();
        _secondaryBlockCells.clear();
        _lastBlockPlanSec = -10.0;
        _adapter.logLine(
          '[SLV EVT=HALF L${_adapter.levelNumber} t=${_adapter.stopwatchSec.toStringAsFixed(1)}s] '
          '$prevHalf->$_homingActiveHalf($switchReason) '
          'top=${topGhosts}g/${topRem}p bot=${botGhosts}g/${botRem}p '
          'p=(${pacCell.$2},${pacCell.$1})',
        );
      }
    }
    String macroPhase = inOpening
        ? 'open'
        : (_adapter.homingGhosts
              ? _homingActiveHalf
              : (topRem > 0 ? 'top' : 'bot'));
    _lastMacroPhase = macroPhase;
    _homingAirlockActive =
        _adapter.homingGhosts &&
        !inOpening &&
        ((_homingActiveHalf == 'top' && pacCell.$1 >= midR - 2) ||
            (_homingActiveHalf == 'bot' && pacCell.$1 <= topHalfMaxRow + 2));

    if (macroPhase == 'open') {
      final ({
        (int, int) target,
        (int, int) waypoint,
        bool isSuper,
        int stepsToTurn,
        bool doubleTurnAhead,
        double? nextLegAngle,
        bool wallStopTurn,
      })?
      openRes = _tryOpeningRouteTarget(pacCell, bfs, ghostDist);
      if (openRes != null) return openRes;
      // Opening waypoint was blocked by ghosts: fall through into `'top'` or
      // `'bot'` so top-down cage attack and bottom-half inverted high ground
      // remain active.
      macroPhase = _adapter.homingGhosts
          ? _homingActiveHalf
          : (topRem > 0 ? 'top' : 'bot');
      _lastMacroPhase = macroPhase;
    }

    if (_adapter.useScriptedOpening &&
        !_adapter.homingGhosts &&
        macroPhase == 'top' &&
        topNonCageRem == 0) {
      final ({
        (int, int) target,
        (int, int) waypoint,
        bool isSuper,
        int stepsToTurn,
        bool doubleTurnAhead,
        double? nextLegAngle,
        bool wallStopTurn,
      })?
      cageRes = _tryTopDownCageAttack(
        pacCell,
        pelletByCell,
        midC,
        isNearCage,
        bfs,
      );
      if (cageRes != null) return cageRes;
    }

    // Proactive all-or-nothing cage-pocket logic: at ANY stage of the game,
    // if Pacman is above the cage and a side's pocket is safe, strongly prefer
    // dropping in from above to clear all 5 dots in one sweep (relying on the
    // +/-68 deg rapid outward exit to get out cleanly).
    bool leftCageSafe = true;
    bool rightCageSafe = true;
    for (final (int, int) c in pelletByCell.keys) {
      if (!isNearCage(c)) continue;
      final bool cellSafe = ghostCount <= 12 || ghostDist[c.$1][c.$2] >= 6;
      if (!cellSafe) {
        if (c.$2 < midC) {
          leftCageSafe = false;
        } else {
          rightCageSafe = false;
        }
      }
    }
    bool cageCellSafeNow((int, int) cell) =>
        cell.$2 < midC ? leftCageSafe : rightCageSafe;
    final bool inCagePocketNow =
        isNearCage(pacCell) && ghostDist[pacCell.$1][pacCell.$2] >= 4;
    final bool aboveCageNow =
        pacCell.$1 <= 7 && (pacCell.$2 - ghostStartCell.$2).abs() <= 7;

    double phaseBonusForCell((int, int) cell) {
      // Once inside a cage pocket and not immediately threatened, commit to
      // clearing all remaining dots on that side in one sweep.
      if (!(_adapter.homingGhosts &&
              _homingAirlockActive &&
              _homingSameHalfGhosts >= 5) &&
          inCagePocketNow &&
          isNearCage(cell) &&
          (cell.$2 < midC) == (pacCell.$2 < midC)) {
        return 48.0;
      }
      // If currently above the cage and a side's pocket is safe, proactively
      // clear it at any stage of the game rather than saving it for the end.
      if (macroPhase != 'open' &&
          !(_adapter.homingGhosts &&
              (_homingAirlockActive ||
                  macroPhase == 'bot' ||
                  _homingSameHalfGhosts >= 4)) &&
          aboveCageNow &&
          isNearCage(cell) &&
          cageCellSafeNow(cell)) {
        return 44.0;
      }
      if (macroPhase == 'open') {
        final (int, int) curWp = openRoute[_openingWaypointIdx];
        final (int, int) prevWp = _openingWaypointIdx > 0
            ? openRoute[_openingWaypointIdx - 1]
            : pacCell;
        // Distance from cell to the active opening segment [prevWp -> curWp].
        final int minR = min(prevWp.$1, curWp.$1) - 1;
        final int maxR = max(prevWp.$1, curWp.$1) + 1;
        final int minC = min(prevWp.$2, curWp.$2) - 1;
        final int maxC = max(prevWp.$2, curWp.$2) + 1;
        final bool onActiveSeg =
            cell.$1 >= minR &&
            cell.$1 <= maxR &&
            cell.$2 >= minC &&
            cell.$2 <= maxC;
        final int distToCurWp =
            (cell.$1 - curWp.$1).abs() + (cell.$2 - curWp.$2).abs();
        if (onActiveSeg) {
          return 62.0 - distToCurWp * 0.6;
        }
        // Also reward the next segment strongly so block chains flow smoothly
        // around corners into the next leg of the opening route.
        if (_openingWaypointIdx + 1 < openRoute.length) {
          final (int, int) nextWp = openRoute[_openingWaypointIdx + 1];
          final int nMinR = min(curWp.$1, nextWp.$1) - 1;
          final int nMaxR = max(curWp.$1, nextWp.$1) + 1;
          final int nMinC = min(curWp.$2, nextWp.$2) - 1;
          final int nMaxC = max(curWp.$2, nextWp.$2) + 1;
          if (cell.$1 >= nMinR &&
              cell.$1 <= nMaxR &&
              cell.$2 >= nMinC &&
              cell.$2 <= nMaxC) {
            return 40.0;
          }
        }
        if (isNearCage(cell)) {
          return -24.0;
        }
        return cell.$1 <= topHalfMaxRow ? -8.0 : -28.0;
      }
      if (macroPhase == 'top') {
        if (isNearCage(cell)) {
          if (_adapter.homingGhosts) {
            // Avoid diving into tight cage pockets when the top half already
            // has >= 4 ghosts; flip halves to flush top clean first.
            return _homingSameHalfGhosts >= 4 ? -30.0 : 28.0;
          }
          return cageCellSafeNow(cell) ? 28.0 : -24.0;
        }
        // When intentionally switching to top half on a homing level, commit
        // decisively to crossing via airlock instead of ping-ponging back for
        // local bottom-half alcoves — except grab safe pellets right next to
        // Pacman (<= 5 cells) so we don't leave stragglers right behind us.
        if (_adapter.homingGhosts && _homingAirlockActive) {
          if (cell.$1 <= topHalfMaxRow) return 70.0;
          if (_homingSameHalfGhosts <= 4) {
            final int md =
                (cell.$1 - pacCell.$1).abs() + (cell.$2 - pacCell.$2).abs();
            if (md <= 4 && ghostDist[cell.$1][cell.$2] >= 5) return 25.0;
          }
          return -90.0;
        }
        // When Pacman is already in the bottom half (e.g. pushed down by
        // evasion), don't starve trying to climb back through a wall of ghosts
        // for a few top stragglers — eat local bottom-half pellets instead.
        if (pacCell.$1 > topHalfMaxRow + 4) {
          final double hunger = _elapsedSec - _lastPelletEatSec;
          if (hunger >= 4.0) {
            return cell.$1 <= topHalfMaxRow ? 0.0 : 8.0;
          }
          return cell.$1 <= topHalfMaxRow ? 14.0 : -4.0;
        }
        return cell.$1 <= topHalfMaxRow ? 32.0 : -45.0;
      }
      if (macroPhase == 'bot') {
        if (_adapter.homingGhosts && _homingAirlockActive) {
          if (cell.$1 > topHalfMaxRow) return 70.0;
          if (_homingSameHalfGhosts <= 4) {
            final int md =
                (cell.$1 - pacCell.$1).abs() + (cell.$2 - pacCell.$2).abs();
            if (md <= 4 && ghostDist[cell.$1][cell.$2] >= 5) return 25.0;
          }
          return -90.0;
        }
        if (isNearCage(cell)) {
          return (_adapter.homingGhosts || cageCellSafeNow(cell)) ? 8.0 : -24.0;
        }
        if (_adapter.multipleSpawningGhosts) {
          if (!_adapter.homingGhosts) {
            // Top-down sweep within the bottom half on fixed-spawner levels
            // (L3-L6): as ghost count grows past 60+, ghosts packed in the
            // empty top half overflow into row 20 first. Clear rows 15..21
            // while ghost count is still low, saving row 29 (farthest from
            // the top pack under UP gravity) for last.
            if (cell.$1 <= midR + 6) {
              return 28.0;
            }
            if (cell.$1 <= _rows - 6) {
              return 20.0;
            }
            return 12.0;
          }
          // Bottom-up sweep on homing levels (L7-L10): clear row 29 and
          // bottom corners first while ghost count is low. Only strongly
          // deprioritize top pellets when Pacman is already in the bottom half
          // (so if Pacman is already at a top corner with pellets right next
          // to it, finish them instead of reversing into its wake).
          if (cell.$1 <= topHalfMaxRow) {
            return pacCell.$1 <= topHalfMaxRow ? 10.0 : -34.0;
          }
          if (cell.$1 >= _rows - 4) {
            return ghostCount <= 14 ? 32.0 : 24.0;
          }
          if (cell.$1 >= _rows - 8) {
            return 22.0;
          }
          if (cell.$1 >= midR) {
            return 16.0;
          }
          return 10.0;
        }
        return cell.$1 > topHalfMaxRow ? 18.0 : -10.0;
      }
      return 0.0;
    }

    _updatePlannedBlocks(
      pac: pac,
      pacCell: pacCell,
      pellets: pellets,
      pelletByCell: pelletByCell,
      bfs: bfs,
      ghostDist: ghostDist,
      activeGhosts: activeGhosts,
      ghostCenterX: ghostCenterX,
      ghostCenterY: ghostCenterY,
      curGx: curGx,
      curGy: curGy,
      bw: bw,
      pacGhostDist: pacGhostDist,
      earlyGame: earlyGame,
      speed: speed,
      vxNorm: vxNorm,
      vyNorm: vyNorm,
      trailSet: trailSet,
      macroPhase: macroPhase,
      topHalfMaxRow: topHalfMaxRow,
      isNearCage: isNearCage,
      cageCellSafeNow: cageCellSafeNow,
      phaseBonusForCell: phaseBonusForCell,
    );
    final Set<(int, int)> lockedSet = _lockedBlockCells.toSet();
    final Set<(int, int)> secondarySet = _secondaryBlockCells.toSet();

    // Fixed-spawner early-clear: on L3-L6, clear pellets near the ghost spawn
    // point early while ghost count is low so they aren't left for endgame.
    final bool fixedSpawnerEarly =
        _adapter.multipleSpawningGhosts &&
        !_adapter.homingGhosts &&
        ghostCount <= 8;
    final Vector2 spawnWorld = _adapter.ghostStart;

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
    final List<SolverGhost> scaredGhosts = _scaredGhosts();

    ({
      (int, int) target,
      (int, int) waypoint,
      bool isSuper,
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })?
    pickBest(
      List<List<int>> dist,
      List<List<(int, int)?>> parent, {
      bool airlockDestOnly = false,
    }) {
      (int, int)? bestCell;
      (int, int)? bestWp;
      bool bestIsSuper = false;
      String bestTag = 'free';
      double bestCost = double.infinity;

      // Opportunistic hunt mode: if a scared ghost is nearby, eat it to thin
      // the herd and buy safe sweeping time.
      if (scaredGhosts.isNotEmpty) {
        for (final SolverGhost sg in scaredGhosts) {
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

      for (final SolverPellet p in pellets) {
        final (int, int) rc = _worldToCell(p.position);
        final (int, int) c = _nearestPassable(rc.$1, rc.$2);
        if (airlockDestOnly) {
          final bool inDestHalf = macroPhase == 'top'
              ? c.$1 <= topHalfMaxRow
              : c.$1 > topHalfMaxRow;
          if (!inDestHalf) continue;
        }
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
        // On homing levels ("Snake Mode"), strongly penalize >110 deg hairpin
        // reversals that drive back into our trailing wake.
        if (speed > 2.0) {
          final double dx = p.position.x - pac.position.x;
          final double dy = p.position.y - pac.position.y;
          final double len = sqrt(dx * dx + dy * dy);
          if (len > 1e-4) {
            final double dot = (dx / len) * vxNorm + (dy / len) * vyNorm;
            cost -= dot * (_adapter.homingGhosts ? 6.0 : 2.2);
            if (_adapter.homingGhosts && dot < -0.35 && d <= 14) {
              cost += (-dot) * 9.0;
            }
          }
        }

        // Dead-end / pocket escape-margin check: clear pockets early while
        // ghost count is low, but avoid diving into a 1-exit pocket if a ghost
        // is close enough to trap Pacman inside.
        // On homing levels, also apply Spawn-Clock Pocket Gating: do not enter
        // a tight pocket right before a spawn tick (<= 0.85s) where the newly
        // spawned ghost would seal the exit; dive in right after a spawn tick.
        final int deg = _cellDegree[c.$1][c.$2];
        if (deg <= 2) {
          if (earlyGame) {
            cost -= 1.5;
          } else if (ghostDist[c.$1][c.$2] <= d + 4) {
            cost += 8.0;
          }
        }
        if (_adapter.homingGhosts &&
            _adapter.ghostSpawnTimerLength >= 2 &&
            _timeToNextHomingSpawnSec <= 0.85 &&
            (deg <= 2 || isNearCage(c)) &&
            d >= 2 &&
            d <= 12) {
          cost += 16.0;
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
        if (_adapter.homingGhosts) {
          final double normR = ((c.$1 / max(1, _rows - 1)) - 0.5).abs();
          final double normC = ((c.$2 / max(1, _cols - 1)) - 0.5).abs();
          cost -= (normR + normC) * 3.0;
          if (tag == 'free') tag = 'loop';
        }
        if (trailSet.isNotEmpty && trailSet.contains(c)) {
          cost += _adapter.homingGhosts ? 18.0 : 6.0;
        }

        // Opportunistically grab super pellets when ghosts are nearby or dense.
        final bool isSuper = p.isSuper;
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
          cost -= lockedSet.isEmpty ? 8.0 : 6.0;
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

    final bool forceAirlockDest =
        _adapter.homingGhosts &&
        _homingAirlockActive &&
        _homingSameHalfGhosts >= 5;
    ({
      (int, int) target,
      (int, int) waypoint,
      bool isSuper,
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })?
    res = pickBest(bfs.dist, bfs.parent, airlockDestOnly: forceAirlockDest);
    if (res == null) {
      bfs = _runBfs(pacCell, ghostDist, minSafeGhostDist: 1);
      res = pickBest(bfs.dist, bfs.parent, airlockDestOnly: forceAirlockDest);
    }
    if (res == null) {
      bfs = _runBfs(pacCell, ghostDist, minSafeGhostDist: -1);
      res = pickBest(bfs.dist, bfs.parent);
    }
    return res;
  }
}
