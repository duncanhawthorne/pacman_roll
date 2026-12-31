part of '../maze_solver.dart';

/// Cost-weighted BFS pathing, waypoint extraction, and turn-profile analysis.
extension _MazeSolverPathing on MazeSolver {
  /// Runs cost-weighted shortest-path search from [start], optionally avoiding
  /// cells with `ghostDist <= minSafeGhostDist`.
  /// Prefers routes that use 90-degree wall-stop corners (cost 1.15) over
  /// mid-corridor side-gap turns (cost 4.0) when an alternate wall-stop route
  /// exists.
  ({Int32List dist, Int32List parent}) _runBfs(
    (int, int) start,
    Int32List ghostDist, {
    required int minSafeGhostDist,
    bool useAltBuffer = false,
    int cacheSlot = 0,
  }) {
    final int tBfs = MazeSolver.profilingEnabled
        ? _profSw.elapsedMicroseconds
        : 0;
    final int cols = _cols;
    final int rows = _rows;
    final Uint8List passFlat = _passableFlat;
    final int startIdx = start.$1 * cols + start.$2;

    final (int, int)? forbiddenSpawn =
        (_adapter.multipleSpawningGhosts && !_adapter.homingGhosts)
        ? _nearestPassable(
            _worldToCell(_adapter.ghostStart).$1,
            _worldToCell(_adapter.ghostStart).$2,
          )
        : null;
    final int forbR = forbiddenSpawn?.$1 ?? -999;
    final int forbC = forbiddenSpawn?.$2 ?? -999;

    // On homing levels, never step back INTO any cell where a flying ghost is
    // currently about to land (even if `ghostDist` withheld it to avoid
    // blinding forward routing from `start`).
    int flyingBlock0 = -1;
    int flyingBlock1 = -1;
    Set<int>? flyingBlockExtra;
    if (_adapter.homingGhosts && minSafeGhostDist >= 0) {
      if (_frameCacheActive) {
        final int nS = _fgSpawnCount;
        final Float64List sGr = _fgSpawnGr;
        final Float64List sGc = _fgSpawnGc;
        final int maxR = rows - 1;
        final int maxC = cols - 1;
        for (int i = 0; i < nS; i++) {
          int sr = sGr[i].round();
          if (sr < 0) {
            sr = 0;
          } else if (sr > maxR) {
            sr = maxR;
          }
          int sc = sGc[i].round();
          if (sc < 0) {
            sc = 0;
          } else if (sc > maxC) {
            sc = maxC;
          }
          int idx = sr * cols + sc;
          if (passFlat[idx] == 0) {
            final (int nr, int nc) = _nearestPassable(sr, sc);
            idx = nr * cols + nc;
          }
          if (idx == startIdx) continue;
          if (flyingBlock0 < 0) {
            flyingBlock0 = idx;
          } else if (flyingBlock1 < 0 && idx != flyingBlock0) {
            flyingBlock1 = idx;
          } else if (idx != flyingBlock0 && idx != flyingBlock1) {
            (flyingBlockExtra ??= <int>{}).add(idx);
          }
        }
      } else {
        for (final ({Vector2 pos, double landInSec}) spn
            in _spawningGhostsWithEta()) {
          final (int sr, int sc) = _worldToCell(spn.pos);
          final (int nr, int nc) = _nearestPassable(sr, sc);
          final int idx = nr * cols + nc;
          if (idx == startIdx) continue;
          if (flyingBlock0 < 0) {
            flyingBlock0 = idx;
          } else if (flyingBlock1 < 0 && idx != flyingBlock0) {
            flyingBlock1 = idx;
          } else if (idx != flyingBlock0 && idx != flyingBlock1) {
            (flyingBlockExtra ??= <int>{}).add(idx);
          }
        }
      }
    }

    bool blockEmptyLeftCage = false;
    bool blockEmptyRightCage = false;
    bool startIsDropHole = false;
    if (forbiddenSpawn != null) {
      _ensurePelletCache();
      bool hasLeftCagePellet = false;
      bool hasRightCagePellet = false;
      final int minCr = forbR - 5;
      final int maxCr = forbR - 1;
      for (int pi = 0; pi < _pelCount; pi++) {
        final int pr = _pelRow[pi];
        if (pr < minCr || pr > maxCr) continue;
        final int pc = _pelCol[pi];
        if (pc >= forbC - 5 && pc <= forbC - 2) hasLeftCagePellet = true;
        if (pc >= forbC + 1 && pc <= forbC + 4) hasRightCagePellet = true;
        if (hasLeftCagePellet && hasRightCagePellet) break;
      }
      final bool startInLeft =
          start.$1 >= minCr &&
          start.$1 <= maxCr &&
          start.$2 >= forbC - 5 &&
          start.$2 <= forbC - 2;
      final bool startInRight =
          start.$1 >= minCr &&
          start.$1 <= maxCr &&
          start.$2 >= forbC + 1 &&
          start.$2 <= forbC + 4;
      blockEmptyLeftCage = !hasLeftCagePellet && !startInLeft;
      blockEmptyRightCage = !hasRightCagePellet && !startInRight;
      startIsDropHole =
          start.$1 == forbR - 1 &&
          (start.$2 == forbC - 2 || start.$2 == forbC + 1);
    }

    final bool hasForb = forbiddenSpawn != null;
    final int forbSig = hasForb
        ? (1 |
              (blockEmptyLeftCage ? 2 : 0) |
              (blockEmptyRightCage ? 4 : 0) |
              (startIsDropHole ? 8 : 0) |
              ((forbR & 0xFF) << 4) |
              ((forbC & 0xFF) << 12))
        : 0;

    final Int32List dist = useAltBuffer
        ? _bfsDistAlt
        : (cacheSlot == 1 ? _bfsDist2 : _bfsDist);
    final Int32List parent = useAltBuffer
        ? _bfsParentAlt
        : (cacheSlot == 1 ? _bfsParent2 : _bfsParent);

    // Exact-input cache hit check: when start cell, ghostDist generation,
    // safety threshold, and flying/cage blocks are unchanged, reuse the cached
    // dist/parent arrays directly (bit-for-bit identical result).
    final bool canCache = !useAltBuffer && flyingBlockExtra == null;
    if (canCache) {
      if (cacheSlot == 0 &&
          _bfsCache0MazeId == _cachedMazeId &&
          _bfsCache0StartIdx == startIdx &&
          _bfsCache0GhostDistGen == _ghostDistGen &&
          _bfsCache0MinSafe == minSafeGhostDist &&
          _bfsCache0Fly0 == flyingBlock0 &&
          _bfsCache0Fly1 == flyingBlock1 &&
          _bfsCache0ForbSig == forbSig) {
        if (MazeSolver.profilingEnabled) {
          _profBfsUs += _profSw.elapsedMicroseconds - tBfs;
        }
        return (dist: dist, parent: parent);
      }
      if (cacheSlot == 1 &&
          _bfsCache1MazeId == _cachedMazeId &&
          _bfsCache1StartIdx == startIdx &&
          _bfsCache1GhostDistGen == _ghostDistGen &&
          _bfsCache1MinSafe == minSafeGhostDist &&
          _bfsCache1Fly0 == flyingBlock0 &&
          _bfsCache1Fly1 == flyingBlock1 &&
          _bfsCache1ForbSig == forbSig) {
        if (MazeSolver.profilingEnabled) {
          _profBfsUs += _profSw.elapsedMicroseconds - tBfs;
        }
        return (dist: dist, parent: parent);
      }
    }

    dist.fillRange(0, dist.length, -1);
    parent.fillRange(0, parent.length, -1);
    final Float64List moveCost = _bfsMoveCost;
    moveCost.fillRange(0, moveCost.length, double.infinity);
    final Uint8List inQueue = _bfsInQueue;
    inQueue.fillRange(0, inQueue.length, 0);
    final Int32List q = _bfsQueue;
    final int qCap = q.length;
    int qHead = 0;
    int qTail = 0;

    dist[startIdx] = 0;
    moveCost[startIdx] = 0.0;
    inQueue[startIdx] = 1;
    q[qTail++] = startIdx;

    final bool hasFly = flyingBlock0 >= 0;

    while (qHead != qTail) {
      final int curIdx = q[qHead++];
      if (qHead == qCap) qHead = 0;
      inQueue[curIdx] = 0;
      final int ci = curIdx ~/ cols;
      final int cj = curIdx - ci * cols;
      final int pIdx = parent[curIdx];
      int inDr = 0;
      int inDc = 0;
      if (pIdx >= 0) {
        final int pi = pIdx ~/ cols;
        final int pj = pIdx - pi * cols;
        inDr = ci - pi;
        inDc = cj - pj;
        if (inDc > 1) {
          inDc = -1;
        } else if (inDc < -1) {
          inDc = 1;
        }
      }
      final double curCost = moveCost[curIdx];
      final int nextDist = dist[curIdx] + 1;

      for (int dir = 0; dir < 4; dir++) {
        final int di = dir == 0 ? -1 : (dir == 1 ? 1 : 0);
        final int dj = dir == 2 ? -1 : (dir == 3 ? 1 : 0);
        final int ni = ci + di;
        if (ni < 0 || ni >= rows) continue;
        int nj = cj + dj;
        if (nj < 0) {
          nj = cols - 1;
        } else if (nj >= cols) {
          nj = 0;
        }
        final int nextIdx = ni * cols + nj;
        if (passFlat[nextIdx] == 0) continue;
        if (hasForb) {
          if (ni == forbR && nj == forbC) continue;
          if (!startIsDropHole &&
              ni == forbR - 1 &&
              (nj == forbC - 2 || nj == forbC + 1)) {
            continue;
          }
          if (blockEmptyLeftCage &&
              ni >= forbR - 5 &&
              ni <= forbR - 1 &&
              nj >= forbC - 5 &&
              nj <= forbC - 2) {
            continue;
          }
          if (blockEmptyRightCage &&
              ni >= forbR - 5 &&
              ni <= forbR - 1 &&
              nj >= forbC + 1 &&
              nj <= forbC + 4) {
            continue;
          }
        }
        if (hasFly &&
            (nextIdx == flyingBlock0 ||
                nextIdx == flyingBlock1 ||
                (flyingBlockExtra != null &&
                    flyingBlockExtra.contains(nextIdx)))) {
          continue;
        }
        final int gd = ghostDist[nextIdx];
        if (gd <= minSafeGhostDist) continue;

        double stepCost = 1.0;
        if (gd <= 4) {
          stepCost += gd == 0
              ? 25.0
              : (gd == 1 ? 12.0 : (gd == 2 ? 6.0 : (gd == 3 ? 2.5 : 1.0)));
        }
        if (pIdx >= 0 && (di != inDr || dj != inDc)) {
          final int beyondR = ci + inDr;
          int beyondC = cj + inDc;
          if (beyondC < 0) {
            beyondC += cols;
          } else if (beyondC >= cols) {
            beyondC -= cols;
          }
          final bool isWallStop =
              beyondR < 0 ||
              beyondR >= rows ||
              passFlat[beyondR * cols + beyondC] == 0;
          stepCost += isWallStop ? 0.15 : 3.0;
        }

        final double nextCost = curCost + stepCost;
        if (nextCost + 1e-6 < moveCost[nextIdx]) {
          moveCost[nextIdx] = nextCost;
          dist[nextIdx] = nextDist;
          parent[nextIdx] = curIdx;
          if (inQueue[nextIdx] == 0) {
            inQueue[nextIdx] = 1;
            q[qTail++] = nextIdx;
            if (qTail == qCap) qTail = 0;
          }
        }
      }
    }
    if (!useAltBuffer) {
      if (cacheSlot == 0) {
        _bfsCache0MazeId = canCache ? _cachedMazeId : -999;
        _bfsCache0StartIdx = startIdx;
        _bfsCache0GhostDistGen = _ghostDistGen;
        _bfsCache0MinSafe = minSafeGhostDist;
        _bfsCache0Fly0 = flyingBlock0;
        _bfsCache0Fly1 = flyingBlock1;
        _bfsCache0ForbSig = forbSig;
      } else {
        _bfsCache1MazeId = canCache ? _cachedMazeId : -999;
        _bfsCache1StartIdx = startIdx;
        _bfsCache1GhostDistGen = _ghostDistGen;
        _bfsCache1MinSafe = minSafeGhostDist;
        _bfsCache1Fly0 = flyingBlock0;
        _bfsCache1Fly1 = flyingBlock1;
        _bfsCache1ForbSig = forbSig;
      }
    }
    if (MazeSolver.profilingEnabled) {
      _profBfsCalls++;
      _profBfsUs += _profSw.elapsedMicroseconds - tBfs;
    }
    return (dist: dist, parent: parent);
  }

  /// Walks back from [target] to [start] and returns the cell up to
  /// [MazeSolver._lookaheadSteps] steps from [start].
  (int, int) _waypointAlongPath(
    (int, int) start,
    (int, int) target,
    Int32List parent,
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
    Int32List parent,
    int steps,
  ) {
    final int cols = _cols;
    final int startIdx = start.$1 * cols + start.$2;
    int cur = target.$1 * cols + target.$2;
    final Int32List path = _pathBuf;
    int pathLen = 0;
    int guard = _rows * cols;
    while (cur >= 0 && cur != startIdx && guard-- > 0) {
      path[pathLen++] = cur;
      cur = parent[cur];
    }
    if (pathLen == 0) {
      return target;
    }
    final int pickAt = pathLen > steps ? pathLen - steps : 0;
    final int chosenIdx = path[pickAt];
    final int chR = chosenIdx ~/ cols;
    final int chC = chosenIdx - chR * cols;
    // Avoid cutting diagonally across a corner wall when 1 cell off a
    // perpendicular opening.
    if (chR != start.$1 && chC != start.$2) {
      final int firstIdx = path[pathLen - 1];
      final int fR = firstIdx ~/ cols;
      final int fC = firstIdx - fR * cols;
      if (fR == start.$1 && fC != start.$2) {
        final int perpR = start.$1 + (chR > start.$1 ? 1 : -1);
        if (perpR < 0 ||
            perpR >= _rows ||
            _passableFlat[perpR * cols + start.$2] == 0) {
          return (fR, fC);
        }
      } else if (fC == start.$2 && fR != start.$1) {
        final int perpC = (start.$2 + (chC > start.$2 ? 1 : -1) + cols) % cols;
        if (_passableFlat[start.$1 * cols + perpC] == 0) {
          return (fR, fC);
        }
      }
    }
    return (chR, chC);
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
  _turnProfile((int, int) start, (int, int) target, Int32List parent) {
    final int cols = _cols;
    final int startIdx = start.$1 * cols + start.$2;
    int cur = target.$1 * cols + target.$2;
    final Int32List revPath = _pathBuf;
    int revLen = 0;
    int guard = _rows * cols;
    while (cur >= 0 && cur != startIdx && guard-- > 0) {
      revPath[revLen++] = cur;
      cur = parent[cur];
    }
    if (revLen < 2) {
      return (
        stepsToTurn: 99,
        doubleTurnAhead: false,
        nextLegAngle: null,
        wallStopTurn: false,
      );
    }
    final int firstIdx = revPath[revLen - 1];
    int prevR = firstIdx ~/ cols;
    int prevC = firstIdx - prevR * cols;
    int curDr = prevR - start.$1;
    int curDc = prevC - start.$2;
    if (curDc > 1) {
      curDc = -1;
    } else if (curDc < -1) {
      curDc = 1;
    }

    int step = 1;
    int firstTurnStep = 99;
    double? nextLegAngle;
    bool doubleTurn = false;
    bool wallStopTurn = false;

    for (int i = revLen - 2; i >= 0; i--) {
      final int nextIdx = revPath[i];
      final int nextR = nextIdx ~/ cols;
      final int nextC = nextIdx - nextR * cols;
      final int dr = nextR - prevR;
      int dc = nextC - prevC;
      if (dc > 1) {
        dc = -1;
      } else if (dc < -1) {
        dc = 1;
      }
      if (dr != curDr || dc != curDc) {
        if (firstTurnStep == 99) {
          firstTurnStep = step;
          nextLegAngle = atan2(-dc.toDouble(), dr.toDouble());
          final int beyondR = prevR + curDr;
          final int beyondC = (prevC + curDc + cols) % cols;
          wallStopTurn =
              beyondR < 0 ||
              beyondR >= _rows ||
              _passableFlat[beyondR * cols + beyondC] == 0;
          curDr = dr;
          curDc = dc;
        } else {
          if (step - firstTurnStep <= 4 && step <= 8) {
            doubleTurn = true;
          }
          break;
        }
      }
      prevR = nextR;
      prevC = nextC;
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
