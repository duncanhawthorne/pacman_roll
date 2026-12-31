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
    Int32List ghostDist,
    int ghostCount,
  ) {
    _ensurePelletCache();
    if (_pelCount == 0) return null;

    final int cols = _cols;
    ({Int32List dist, Int32List parent}) bfs = _runBfs(
      pacCell,
      ghostDist,
      minSafeGhostDist: MazeSolver._ghostAvoidSteps,
    );

    final int trailStamp = ++_trailStampGen;
    bool hasTrail = false;
    if (_adapter.homingGhosts) {
      for (final ((int, int) cell, _) in _recentTrail) {
        if (cell != pacCell) {
          _trailStampBuf[cell.$1 * cols + cell.$2] = trailStamp;
          hasTrail = true;
        }
      }
    }
    final int pacGhostDist = ghostDist[pacCell.$1 * cols + pacCell.$2];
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
    final bool useFlatGhosts =
        _frameCacheActive && identical(activeGhosts, _frameDangerGhosts);
    double ghostCenterX = 0;
    double ghostCenterY = 0;
    if (useFlatGhosts) {
      final int nD = _fgDangerCount;
      if (nD > 0) {
        double wSum = 0;
        final int splitR = _rows ~/ 2;
        final bool pacTop = pacCell.$1 < splitR;
        final bool isHom = _adapter.homingGhosts;
        final Float64List fx = _fgDangerX;
        final Float64List fy = _fgDangerY;
        final Int32List cR = _fgDangerCellR;
        for (int i = 0; i < nD; i++) {
          final double w = isHom
              ? ((cR[i] < splitR) == pacTop ? 3.5 : 0.6)
              : 1.0;
          ghostCenterX += fx[i] * w;
          ghostCenterY += fy[i] * w;
          wSum += w;
        }
        ghostCenterX /= wSum;
        ghostCenterY /= wSum;
      }
    } else if (activeGhosts.isNotEmpty) {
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

    // 3-Phase Macro Strategy:
    // 1) 'open': head immediately to the top half via the right vertical
    //    highway (cols 22..23) and begin clearing the top.
    // 2) 'top': clear top half (deprioritizing the 6-8 pellets right next to
    //    the cage spawn point) while keeping ghosts in the bottom half.
    // 3) 'bot': once top is clean, clear bottom half (keeping ghosts in top).
    // 4) 'end': finish any remaining cage-adjacent pellets.
    final int midR = _rows ~/ 2;
    final int midC = cols ~/ 2;
    final (int, int) ghostStartCell = _worldToCell(_adapter.ghostStart);
    final int topHalfMaxRow = midR <= 6
        ? max(1, midR - 1)
        : (ghostStartCell.$1 - 2).clamp(6, midR - 1);
    final int cageMinR = ghostStartCell.$1 - 4;
    final int cageMaxR = ghostStartCell.$1 + 1;
    final int cageC = ghostStartCell.$2;
    bool isNearCageRC(int r, int c) =>
        r >= cageMinR && r <= cageMaxR && (c - cageC).abs() <= 5;
    bool isNearCage((int, int) c) => isNearCageRC(c.$1, c.$2);
    int topRem = 0;
    int topNonCageRem = 0;
    int botRem = 0;
    for (int u = 0; u < _pelUniqueCount; u++) {
      final int pi = _pelUniqueIdx[u];
      final int r = _pelRow[pi];
      final int c = _pelCol[pi];
      if (r <= topHalfMaxRow) {
        topRem++;
        if (!isNearCageRC(r, c)) topNonCageRem++;
      } else {
        botRem++;
      }
    }

    if (_adapter.useScriptedOpening) {
      _advanceOpeningRoute(pacCell, midC, isNearCage);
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
      if (useFlatGhosts) {
        final Int32List cR = _fgDangerCellR;
        final int nD = _fgDangerCount;
        for (int i = 0; i < nD; i++) {
          if (cR[i] < midR) {
            topGhosts++;
          } else {
            botGhosts++;
          }
        }
      } else {
        for (final SolverGhost g in activeGhosts) {
          final int gr = _worldToCell(g.position).$1;
          if (gr < midR) {
            topGhosts++;
          } else {
            botGhosts++;
          }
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
      cageRes = _tryTopDownCageAttack(pacCell, midC, isNearCage, bfs);
      if (cageRes != null) return cageRes;
    }

    // Proactive all-or-nothing cage-pocket logic: at ANY stage of the game,
    // if Pacman is above the cage and a side's pocket is safe, strongly prefer
    // dropping in from above to clear all 5 dots in one sweep (relying on the
    // +/-68 deg rapid outward exit to get out cleanly).
    bool leftCageSafe = true;
    bool rightCageSafe = true;
    for (int u = 0; u < _pelUniqueCount; u++) {
      final int pi = _pelUniqueIdx[u];
      final int r = _pelRow[pi];
      final int c = _pelCol[pi];
      if (!isNearCageRC(r, c)) continue;
      final bool cellSafe = ghostCount <= 12 || ghostDist[_pelCellIdx[pi]] >= 6;
      if (!cellSafe) {
        if (c < midC) {
          leftCageSafe = false;
        } else {
          rightCageSafe = false;
        }
      }
    }
    bool cageCellSafeRC(int c) => c < midC ? leftCageSafe : rightCageSafe;
    bool cageCellSafeNow((int, int) cell) => cageCellSafeRC(cell.$2);
    final bool inCagePocketNow =
        isNearCageRC(pacCell.$1, pacCell.$2) && pacGhostDist >= 4;
    final bool aboveCageNow =
        pacCell.$1 <= 7 && (pacCell.$2 - ghostStartCell.$2).abs() <= 7;

    double phaseBonusRC(int r, int c) {
      // Once inside a cage pocket and not immediately threatened, commit to
      // clearing all remaining dots on that side in one sweep.
      if (!(_adapter.homingGhosts &&
              _homingAirlockActive &&
              _homingSameHalfGhosts >= 5) &&
          inCagePocketNow &&
          isNearCageRC(r, c) &&
          (c < midC) == (pacCell.$2 < midC)) {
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
          isNearCageRC(r, c) &&
          cageCellSafeRC(c)) {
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
            r >= minR && r <= maxR && c >= minC && c <= maxC;
        final int distToCurWp = (r - curWp.$1).abs() + (c - curWp.$2).abs();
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
          if (r >= nMinR && r <= nMaxR && c >= nMinC && c <= nMaxC) {
            return 40.0;
          }
        }
        if (isNearCageRC(r, c)) {
          return -24.0;
        }
        return r <= topHalfMaxRow ? -8.0 : -28.0;
      }
      if (macroPhase == 'top') {
        if (isNearCageRC(r, c)) {
          if (_adapter.homingGhosts) {
            return _homingSameHalfGhosts >= 4 ? -30.0 : 28.0;
          }
          return cageCellSafeRC(c) ? 28.0 : -24.0;
        }
        if (_adapter.homingGhosts && _homingAirlockActive) {
          if (r <= topHalfMaxRow) return 70.0;
          if (_homingSameHalfGhosts <= 4) {
            final int md = (r - pacCell.$1).abs() + (c - pacCell.$2).abs();
            if (md <= 4 && ghostDist[r * cols + c] >= 5) {
              return 25.0;
            }
          }
          return -90.0;
        }
        if (pacCell.$1 > topHalfMaxRow + 4) {
          final double hunger = _elapsedSec - _lastPelletEatSec;
          if (hunger >= 4.0) {
            return r <= topHalfMaxRow ? 0.0 : 8.0;
          }
          return r <= topHalfMaxRow ? 14.0 : -4.0;
        }
        return r <= topHalfMaxRow ? 32.0 : -45.0;
      }
      if (macroPhase == 'bot') {
        if (_adapter.homingGhosts && _homingAirlockActive) {
          if (r > topHalfMaxRow) return 70.0;
          if (_homingSameHalfGhosts <= 4) {
            final int md = (r - pacCell.$1).abs() + (c - pacCell.$2).abs();
            if (md <= 4 && ghostDist[r * cols + c] >= 5) {
              return 25.0;
            }
          }
          return -90.0;
        }
        if (isNearCageRC(r, c)) {
          return (_adapter.homingGhosts || cageCellSafeRC(c)) ? 8.0 : -24.0;
        }
        if (_adapter.multipleSpawningGhosts) {
          if (!_adapter.homingGhosts) {
            if (r <= midR + 6) {
              return 28.0;
            }
            if (r <= _rows - 6) {
              return 20.0;
            }
            return 12.0;
          }
          if (r <= topHalfMaxRow) {
            return pacCell.$1 <= topHalfMaxRow ? 10.0 : -34.0;
          }
          if (r >= _rows - 4) {
            return ghostCount <= 14 ? 32.0 : 24.0;
          }
          if (r >= _rows - 8) {
            return 22.0;
          }
          if (r >= midR) {
            return 16.0;
          }
          return 10.0;
        }
        return r > topHalfMaxRow ? 18.0 : -10.0;
      }
      return 0.0;
    }

    double phaseBonusForCell((int, int) cell) => phaseBonusRC(cell.$1, cell.$2);

    _updatePlannedBlocks(
      pac: pac,
      pacCell: pacCell,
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
      trailStamp: trailStamp,
      hasTrail: hasTrail,
      macroPhase: macroPhase,
      topHalfMaxRow: topHalfMaxRow,
      isNearCage: isNearCage,
      cageCellSafeNow: cageCellSafeNow,
      phaseBonusForCell: phaseBonusForCell,
    );

    // O(1) flat cell lookup tables for locked/secondary blocks (avoids
    // O(N) List.indexOf and Record Set hashing inside pickBest).
    final bool hasLocked = _lockedBlockCells.isNotEmpty;
    if (hasLocked) {
      _lockedRankAtCell.fillRange(0, _lockedRankAtCell.length, -1);
      for (int i = _lockedBlockCells.length - 1; i >= 0; i--) {
        final (int, int) c = _lockedBlockCells[i];
        _lockedRankAtCell[c.$1 * cols + c.$2] = i;
      }
    }
    final int secStamp = ++_cellStampGen;
    final bool hasSecondary = _secondaryBlockCells.isNotEmpty;
    if (hasSecondary) {
      for (final (int, int) c in _secondaryBlockCells) {
        _cellStampBuf[c.$1 * cols + c.$2] = secStamp;
      }
    }

    // Fixed-spawner early-clear: on L3-L6, clear pellets near the ghost spawn
    // point early while ghost count is low so they aren't left for endgame.
    final bool fixedSpawnerEarly =
        _adapter.multipleSpawningGhosts &&
        !_adapter.homingGhosts &&
        ghostCount <= 8;
    final Vector2 spawnWorld = _adapter.ghostStart;
    final double spawnWx = spawnWorld.x;
    final double spawnWy = spawnWorld.y;

    // Quadrant / Region Completion ("Clean as You Go"): count remaining
    // pellets per 2x2 quadrant so Pacman finishes stragglers in its current
    // quadrant before leaving for another part of the board.
    int quadOf(int r, int c) => (r >= midR ? 2 : 0) + (c >= midC ? 1 : 0);
    int q0 = 0;
    int q1 = 0;
    int q2 = 0;
    int q3 = 0;
    for (int u = 0; u < _pelUniqueCount; u++) {
      final int pi = _pelUniqueIdx[u];
      final int q = quadOf(_pelRow[pi], _pelCol[pi]);
      if (q == 0) {
        q0++;
      } else if (q == 1) {
        q1++;
      } else if (q == 2) {
        q2++;
      } else {
        q3++;
      }
    }
    final int pacQuad = quadOf(pacCell.$1, pacCell.$2);
    final int pacQuadRem = pacQuad == 0
        ? q0
        : (pacQuad == 1 ? q1 : (pacQuad == 2 ? q2 : q3));
    _lastPacQuad = pacQuad;
    _lastPacQuadRem = pacQuadRem;

    // Scared ghosts for super-pellet hunt mode.
    final List<SolverGhost> scaredGhosts = _scaredGhosts();
    final double pacWx = pac.position.x;
    final double pacWy = pac.position.y;
    final bool isHoming = _adapter.homingGhosts;
    final bool pocketSpawnGate =
        isHoming &&
        _adapter.ghostSpawnTimerLength >= 2 &&
        _timeToNextHomingSpawnSec <= 0.85;
    final double invRowsM1 = 1.0 / max(1, _rows - 1);
    final double invColsM1 = 1.0 / max(1, cols - 1);
    final bool hasActiveGhosts = activeGhosts.isNotEmpty;
    final double invBw = 1.0 / bw;
    final int lastTargetIdx = _lastTargetCell != null
        ? _lastTargetCell!.$1 * cols + _lastTargetCell!.$2
        : -1;

    ({
      (int, int) target,
      (int, int) waypoint,
      bool isSuper,
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })?
    pickBest(Int32List dist, Int32List parent, {bool airlockDestOnly = false}) {
      int bestIdx = -1;
      bool bestIsSuper = false;
      String bestTag = 'free';
      double bestCost = double.infinity;

      // Opportunistic hunt mode: if a scared ghost is nearby, eat it to thin
      // the herd and buy safe sweeping time.
      if (scaredGhosts.isNotEmpty) {
        for (final SolverGhost sg in scaredGhosts) {
          final (int, int) rc = _worldToCell(sg.position);
          final (int, int) c = _nearestPassable(rc.$1, rc.$2);
          final int cIdx = c.$1 * cols + c.$2;
          final int d = dist[cIdx];
          if (d >= 0 && d <= 10) {
            final double huntCost = d.toDouble() - 18.0;
            if (huntCost < bestCost) {
              bestCost = huntCost;
              bestIdx = cIdx;
              bestIsSuper = true;
              bestTag = 'hunt';
            }
          }
        }
      }

      final int nPel = _pelCount;
      final Int32List degFlat = _cellDegreeFlat;
      final Int32List pelR = _pelRow;
      final Int32List pelC = _pelCol;
      final Int32List pelIdx = _pelCellIdx;
      final Float64List pelWx = _pelWorldX;
      final Float64List pelWy = _pelWorldY;
      final Uint8List pelSup = _pelIsSuper;
      for (int pi = 0; pi < nPel; pi++) {
        final int r = pelR[pi];
        final int c = pelC[pi];
        if (airlockDestOnly) {
          final bool inDestHalf = macroPhase == 'top'
              ? r <= topHalfMaxRow
              : r > topHalfMaxRow;
          if (!inDestHalf) continue;
        }
        final int cIdx = pelIdx[pi];
        final int d = dist[cIdx];
        if (d < 0) continue;

        double cost = d.toDouble();
        String tag = 'free';

        // Strongly prioritize following the ordered multi-pellet sweep plan.
        final int planIdx = hasLocked ? _lockedRankAtCell[cIdx] : -1;
        if (planIdx == 0) {
          cost -= _primaryBlockWeight + 4.0;
          tag = 'blk1';
        } else if (planIdx > 0) {
          double w = _primaryBlockWeight - planIdx * 0.6;
          if (w < 12.0) {
            w = 12.0;
          } else if (w > 20.0) {
            w = 20.0;
          }
          cost -= w;
          tag = 'blk1';
        } else if (hasSecondary && _cellStampBuf[cIdx] == secStamp) {
          cost -= _secondaryBlockWeight;
          tag = 'blk2';
        }
        // Apply 3-phase strategy (opening -> top half -> bottom half).
        cost -= phaseBonusRC(r, c) * 0.7;

        // Clean-as-you-go quadrant bonus.
        if (quadOf(r, c) == pacQuad && d <= 12) {
          cost -= pacQuadRem <= 12 ? 6.5 : 2.5;
          if (tag == 'free' && pacQuadRem <= 12) tag = 'quad';
        }

        final double pWx = pelWx[pi];
        final double pWy = pelWy[pi];

        // Forward-flow bias.
        if (speed > 2.0) {
          final double dx = pWx - pacWx;
          final double dy = pWy - pacWy;
          final double len2 = dx * dx + dy * dy;
          if (len2 > 1e-8) {
            final double invLen = 1.0 / sqrt(len2);
            final double dot = (dx * vxNorm + dy * vyNorm) * invLen;
            cost -= dot * (isHoming ? 6.0 : 2.2);
            if (isHoming && dot < -0.35 && d <= 14) {
              cost += (-dot) * 9.0;
            }
          }
        }

        // Dead-end / pocket escape-margin check & Spawn-Clock Pocket Gating.
        final int deg = degFlat[cIdx];
        final int gdCell = ghostDist[cIdx];
        if (deg <= 2) {
          if (earlyGame) {
            cost -= 1.5;
          } else if (gdCell <= d + 4) {
            cost += 8.0;
          }
        }
        if (pocketSpawnGate &&
            (deg <= 2 || isNearCageRC(r, c)) &&
            d >= 2 &&
            d <= 12) {
          cost += 16.0;
        }

        // Fixed-spawner early-clear.
        if (fixedSpawnerEarly) {
          final double sdx = pWx - spawnWx;
          final double sdy = pWy - spawnWy;
          final double distToSpawn = sqrt(sdx * sdx + sdy * sdy) * invBw;
          if (distToSpawn >= 3.5 && distToSpawn <= 9.5) {
            cost -= 5.0;
            if (tag == 'free') tag = 'earlySpn';
          }
        }

        // Homing-ghost loop bias & trail avoidance.
        if (isHoming) {
          final double normR = (r * invRowsM1 - 0.5).abs();
          final double normC = (c * invColsM1 - 0.5).abs();
          cost -= (normR + normC) * 3.0;
          if (tag == 'free') tag = 'loop';
        }
        if (hasTrail && _trailStampBuf[cIdx] == trailStamp) {
          cost += isHoming ? 18.0 : 6.0;
        }

        // Opportunistically grab super pellets when ghosts are nearby or dense.
        final bool isSuper = pelSup[pi] != 0;
        if (isSuper && (pacGhostDist <= 10 || ghostCount >= 10) && d <= 14) {
          cost -= 12.0;
          tag = 'super';
        }

        // Stay-above-ghosts bias.
        if (hasActiveGhosts) {
          final double relX = (pWx - ghostCenterX) * invBw;
          final double relY = (pWy - ghostCenterY) * invBw;
          double aboveScore = -(relX * curGx + relY * curGy);
          if (aboveScore < -8.0) {
            aboveScore = -8.0;
          } else if (aboveScore > 8.0) {
            aboveScore = 8.0;
          }
          cost -= aboveScore * 0.9;
        }

        // Safe local cleanup.
        if (pacGhostDist >= 8 && d <= 10 && gdCell >= pacGhostDist) {
          cost -= 3.0;
        }

        // Target hysteresis.
        if (lastTargetIdx >= 0 && cIdx == lastTargetIdx) {
          cost -= hasLocked ? 6.0 : 8.0;
        }

        if (cost < bestCost) {
          bestCost = cost;
          bestIdx = cIdx;
          bestIsSuper = isSuper;
          bestTag = tag;
        }
      }

      if (bestIdx < 0) return null;
      _lastStrategyTag = bestTag;
      final int br = bestIdx ~/ cols;
      final int bc = bestIdx - br * cols;
      final (int, int) bestCell = (br, bc);
      final (int, int) bestWp = _waypointAlongPath(pacCell, bestCell, parent);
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
      bfs = _runBfs(pacCell, ghostDist, minSafeGhostDist: 1, cacheSlot: 1);
      res = pickBest(bfs.dist, bfs.parent, airlockDestOnly: forceAirlockDest);
    }
    if (res == null) {
      bfs = _runBfs(pacCell, ghostDist, minSafeGhostDist: -1, cacheSlot: 1);
      res = pickBest(bfs.dist, bfs.parent);
    }
    return res;
  }
}
