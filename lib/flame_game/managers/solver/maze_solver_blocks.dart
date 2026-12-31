part of '../maze_solver.dart';

/// Multi-pellet sweep block planning, scoring, and disconnected-line chaining.
extension _MazeSolverBlocks on MazeSolver {
  /// Updates `_lockedBlockCells` (primary) and `_secondaryBlockCells`
  /// (secondary) with non-backtracking sweep routes of safe pellets.
  void _updatePlannedBlocks({
    required SolverPacman pac,
    required (int, int) pacCell,
    required ({Int32List dist, Int32List parent}) bfs,
    required Int32List ghostDist,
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
    required int trailStamp,
    required bool hasTrail,
    required String macroPhase,
    required int topHalfMaxRow,
    required bool Function((int, int)) isNearCage,
    required bool Function((int, int)) cageCellSafeNow,
    required double Function((int, int)) phaseBonusForCell,
  }) {
    final int rows = _rows;
    final int cols = _cols;
    final Int32List bfsDist = bfs.dist;
    final Int32List pelAt = _pelIndexAtCell;
    _lockedBlockCells.removeWhere(((int, int) cell) {
      final int idx = cell.$1 * cols + cell.$2;
      return pelAt[idx] < 0 || bfsDist[idx] < 0 || ghostDist[idx] < 4;
    });
    _secondaryBlockCells.removeWhere(((int, int) cell) {
      final int idx = cell.$1 * cols + cell.$2;
      return pelAt[idx] < 0 || bfsDist[idx] < 0 || ghostDist[idx] < 4;
    });
    final int pelCount = _pelCount;
    final bool pelletCollected = pelCount != _lastPelletCountForBlock;
    final bool shouldReplanBlock =
        pelletCollected ||
        (_lockedBlockCells.isEmpty && _secondaryBlockCells.isEmpty) ||
        (_elapsedSec - _lastBlockPlanSec) >= MazeSolver._blockReplanSec;
    if (!shouldReplanBlock || pelCount == 0) return;

    final int tBlk = MazeSolver.profilingEnabled
        ? _profSw.elapsedMicroseconds
        : 0;
    _lastBlockPlanSec = _elapsedSec;
    _lastPelletCountForBlock = pelCount;
    final int maxPlanLen = pelCount >= 120 ? 15 : (pelCount >= 50 ? 10 : 6);
    final int maxPlanSteps = pelCount >= 120 ? 22 : (pelCount >= 50 ? 16 : 12);
    final int minPlanLen = pelCount >= 120
        ? 5
        : (pelCount >= 50 ? 4 : min(3, pelCount));

    final int prevStamp = ++_blkPrevGen;
    final bool hasPrevPrimary = _lockedBlockCells.isNotEmpty;
    if (hasPrevPrimary) {
      for (final (int, int) c in _lockedBlockCells) {
        _blkPrevStamp[c.$1 * cols + c.$2] = prevStamp;
      }
    }

    final bool useFlatGhosts =
        _frameCacheActive && identical(activeGhosts, _frameDangerGhosts);
    final int nActG = useFlatGhosts ? _fgDangerCount : activeGhosts.length;
    final double invBw = 1.0 / bw;
    final double halfColsOff = _adapter.layoutCols * 0.5 - 1.0;
    final double halfRowsOff = _adapter.layoutRows * 0.5 - 1.0;
    final Float64List gGridR;
    final Float64List gGridC;
    if (useFlatGhosts) {
      gGridR = _fgDangerGr;
      gGridC = _fgDangerGc;
    } else {
      gGridR = Float64List(nActG);
      gGridC = Float64List(nActG);
      for (int i = 0; i < nActG; i++) {
        final Vector2 gp = activeGhosts[i].position;
        gGridC[i] = gp.x * invBw + halfColsOff;
        gGridR[i] = gp.y * invBw + halfRowsOff;
      }
    }

    final bool isHoming = _adapter.homingGhosts;
    final bool airlockActive = isHoming && _homingAirlockActive;
    final bool spawnGate =
        isHoming &&
        _adapter.ghostSpawnTimerLength >= 2 &&
        _timeToNextHomingSpawnSec <= 0.85;
    final int midR = rows ~/ 2;
    final double boardW = cols * bw;
    final double pacWx = pac.position.x;
    final double pacWy = pac.position.y;
    final Uint8List passFlat = _passableFlat;
    final List<(double, List<(int, int)>)> candidates =
        <(double, List<(int, int)>)>[];

    for (int u = 0; u < _pelUniqueCount; u++) {
      final int pi = _pelUniqueIdx[u];
      final int seedR = _pelRow[pi];
      final int seedC = _pelCol[pi];
      final int seedIdx = _pelCellIdx[pi];
      final (int, int) seed = (seedR, seedC);
      final int seedDist = bfsDist[seedIdx];
      final bool inTargetHalf =
          (macroPhase == 'top' &&
              seedR <= topHalfMaxRow &&
              (!isNearCage(seed) || cageCellSafeNow(seed))) ||
          (macroPhase == 'bot' &&
              seedR > (airlockActive ? midR - 1 : topHalfMaxRow) &&
              !isNearCage(seed));
      if (airlockActive && !inTargetHalf) {
        continue;
      }
      final int maxSeedDist = inTargetHalf ? (airlockActive ? 60 : 28) : 14;
      if (seedDist < 0 || seedDist > maxSeedDist) continue;
      final int seedGd = ghostDist[seedIdx];
      if (seedGd < 5) continue;

      final double seedWx = _pelWorldX[pi];
      final double seedWy = _pelWorldY[pi];
      final double seedAbove = nActG == 0
          ? 4.0
          : -(((seedWx - ghostCenterX) * invBw) * curGx +
                ((seedWy - ghostCenterY) * invBw) * curGy);
      if (seedGd < 10 && seedAbove < 0 && !airlockActive) {
        continue;
      }

      // Greedily trace a single non-backtracking route from `seed` using flat
      // visit stamps (zero Set<(int, int)> allocations).
      final int visitStamp = ++_blkVisitGen;
      _blkVisitStamp[seedIdx] = visitStamp;
      final List<(int, int)> routePellets = <(int, int)>[seed];
      int curR = seedR;
      int curC = seedC;
      int prevDr = 0;
      int prevDc = 0;
      int stepsTaken = 0;
      int lastPelletStep = 0;
      int emptyStreak = 0;
      int routeTurns = 0;
      double sumAbove = seedAbove.clamp(-6.0, 6.0);

      while (routePellets.length < maxPlanLen && stepsTaken < maxPlanSteps) {
        int bestNr = -1;
        int bestNc = -1;
        int bestDr = 0;
        int bestDc = 0;
        double bestNextScore = -1e9;
        double bestNextAbove = 0;

        for (int dir = 0; dir < 4; dir++) {
          final int dr = dir == 0 ? -1 : (dir == 1 ? 1 : 0);
          final int dc = dir == 2 ? -1 : (dir == 3 ? 1 : 0);
          final int nr = curR + dr;
          if (nr < 0 || nr >= rows) continue;
          int nc = curC + dc;
          if (nc < 0) {
            nc = cols - 1;
          } else if (nc >= cols) {
            nc = 0;
          }
          final int nIdx = nr * cols + nc;
          if (passFlat[nIdx] == 0) continue;
          if (_blkVisitStamp[nIdx] == visitStamp) continue;
          final int ngd = ghostDist[nIdx];
          if (ngd < 5) continue;

          final double nWx = (nc - halfColsOff) * bw;
          final double nWy = (nr - halfRowsOff) * bw;
          final double nAbove = nActG == 0
              ? 4.0
              : -(((nWx - ghostCenterX) * invBw) * curGx +
                    ((nWy - ghostCenterY) * invBw) * curGy);
          if (ngd < 10 && nAbove < -1.0) continue;

          final bool hasPellet = pelAt[nIdx] >= 0;
          double nScore = hasPellet ? 12.0 : 0.0;
          if (prevDr != 0 || prevDc != 0) {
            if (prevDr == dr && prevDc == dc) {
              nScore += earlyGame ? 9.0 : 3.5;
            } else {
              final int beyondR = curR + prevDr;
              int beyondC = curC + prevDc;
              if (beyondC < 0) {
                beyondC += cols;
              } else if (beyondC >= cols) {
                beyondC -= cols;
              }
              final bool isWallStop =
                  beyondR < 0 ||
                  beyondR >= rows ||
                  passFlat[beyondR * cols + beyondC] == 0;
              nScore += isWallStop ? 2.5 : -2.0;
            }
          }
          if (!hasPellet) {
            bool leadsToPellet = false;
            for (int d2 = 0; d2 < 4; d2++) {
              final int r2 = nr + (d2 == 0 ? -1 : (d2 == 1 ? 1 : 0));
              if (r2 < 0 || r2 >= rows) continue;
              int c2 = nc + (d2 == 2 ? -1 : (d2 == 3 ? 1 : 0));
              if (c2 < 0) {
                c2 = cols - 1;
              } else if (c2 >= cols) {
                c2 = 0;
              }
              final int idx2 = r2 * cols + c2;
              if (_blkVisitStamp[idx2] != visitStamp && pelAt[idx2] >= 0) {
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
            bestNr = nr;
            bestNc = nc;
            bestDr = dr;
            bestDc = dc;
            bestNextAbove = nAbove;
          }
        }

        if (bestNr < 0) break;
        if ((prevDr != 0 || prevDc != 0) &&
            (bestDr != prevDr || bestDc != prevDc)) {
          routeTurns++;
        }
        final int bestIdx = bestNr * cols + bestNc;
        _blkVisitStamp[bestIdx] = visitStamp;
        curR = bestNr;
        curC = bestNc;
        prevDr = bestDr;
        prevDc = bestDc;
        stepsTaken++;

        if (pelAt[bestIdx] >= 0) {
          routePellets.add((bestNr, bestNc));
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
      final double distWeight = pacGhostDist >= 6 ? 1.5 : 0.9;
      final double nearbyBonus = (pacGhostDist >= 6 && seedDist <= 7)
          ? 8.0
          : 0.0;
      bool overlapsPrev = false;
      if (hasPrevPrimary) {
        for (int k = 0; k < take; k++) {
          final (int, int) rc = routePellets[k];
          if (_blkPrevStamp[rc.$1 * cols + rc.$2] == prevStamp) {
            overlapsPrev = true;
            break;
          }
        }
      }
      double flowBonus = 0.0;
      double fdx = seedWx - pacWx;
      final double fdy = seedWy - pacWy;
      if (fdx.abs() > boardW * 0.5) {
        fdx -= fdx.sign * boardW;
      }
      final double fLen2 = fdx * fdx + fdy * fdy;
      if (fLen2 > 1e-8) {
        final double invLen = 1.0 / sqrt(fLen2);
        final double fux = fdx * invLen;
        final double fuy = fdy * invLen;
        if (speed > 1.5) {
          final double align = fux * vxNorm + fuy * vyNorm;
          flowBonus += align * (isHoming ? 12.0 : 6.0);
          if (isHoming && align < -0.35) {
            flowBonus += align * 10.0;
          }
        }
        flowBonus += (fux * curGx + fuy * curGy) * 4.5;
      }
      double sweepGravityBonus = 0.0;
      if (nActG > 0 && take >= 2) {
        final (int, int) pFirst = routePellets.first;
        final (int, int) pLast = routePellets.last;
        double sdx = (pLast.$2 - pFirst.$2).toDouble();
        final double sdy = (pLast.$1 - pFirst.$1).toDouble();
        if (sdx.abs() > cols * 0.5) {
          sdx -= sdx.sign * cols;
        }
        if (sdx * sdx + sdy * sdy > 1e-4) {
          final double sweepAngle = atan2(-sdx, sdy);
          final double sGx = -sin(sweepAngle);
          final double sGy = cos(sweepAngle);
          double bW = 0.0;
          double tW = 0.0;
          for (int i = 0; i < nActG; i++) {
            final double dx = gGridC[i] - seedC;
            final double dy = gGridR[i] - seedR;
            final double w = 1.0 / (1.0 + sqrt(dx * dx + dy * dy) * 0.25);
            tW += w;
            if (dx * sGx + dy * sGy > 0) bW += w;
          }
          final double sweepBelow = tW > 0 ? bW / tW : 1.0;
          sweepGravityBonus = (sweepBelow - 0.5) * 10.0;
        }
      }
      final double earlyStraightBonus = earlyGame
          ? (take - routeTurns * 2.5).clamp(0.0, 15.0) * 1.4
          : 0.0;
      final bool isOuterCorner =
          seedR <= 5 || seedR >= rows - 6 || seedC <= 5 || seedC >= cols - 6;
      final double cornerFirstBonus = (earlyGame && isOuterCorner) ? 6.0 : 0.0;
      double trailHeatPenalty = 0.0;
      if (hasTrail) {
        if (_trailStampBuf[seedIdx] == trailStamp) {
          trailHeatPenalty += 20.0;
        }
        int trailHits = 0;
        for (int k = 0; k < take; k++) {
          final (int, int) rc = routePellets[k];
          if (_trailStampBuf[rc.$1 * cols + rc.$2] == trailStamp) {
            trailHits++;
          }
        }
        trailHeatPenalty += trailHits * 4.0;
      }
      if (spawnGate &&
          seedDist >= 2 &&
          (_cellDegree[seedR][seedC] <= 2 || isNearCage(seed))) {
        trailHeatPenalty += 18.0;
      }
      double trainPenalty = 0.0;
      if (nActG > 0) {
        int corridorGhosts = 0;
        for (int i = 0; i < nActG; i++) {
          final double gr = gGridR[i];
          final double gc = gGridC[i];
          for (int k = 0; k < take; k++) {
            final (int, int) rc = routePellets[k];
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
              ? (airlockActive ? 26.0 : (seedDist <= 8 ? 14.0 : 6.0))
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
      final int pStamp = ++_blkPrevGen;
      for (final (int, int) c in _lockedBlockCells) {
        _blkPrevStamp[c.$1 * cols + c.$2] = pStamp;
      }
      for (int i = 1; i < candidates.length; i++) {
        final List<(int, int)> candCells = candidates[i].$2;
        bool overlaps = false;
        for (int k = 0; k < candCells.length; k++) {
          final (int, int) c = candCells[k];
          if (_blkPrevStamp[c.$1 * cols + c.$2] == pStamp) {
            overlaps = true;
            break;
          }
        }
        if (overlaps) continue;
        _secondaryBlockCells.addAll(candCells);
        final double gap = (primaryScore - candidates[i].$1).clamp(0.0, 20.0);
        _secondaryBlockWeight = (18.0 - gap * 0.3).clamp(12.0, 18.0);
        break;
      }
    }

    final int targetPlanLen = min(10, pelCount);
    if (_lockedBlockCells.length < targetPlanLen) {
      final int planStamp = ++_blkPrevGen;
      for (final (int, int) c in _lockedBlockCells) {
        _blkPrevStamp[c.$1 * cols + c.$2] = planStamp;
      }
      while (_lockedBlockCells.length < targetPlanLen) {
        final (int, int) anchor = _lockedBlockCells.isNotEmpty
            ? _lockedBlockCells.last
            : pacCell;
        int nextSeedR = -1;
        int nextSeedC = -1;
        double bestSeedCost = double.infinity;
        for (int u = 0; u < _pelUniqueCount; u++) {
          final int pi = _pelUniqueIdx[u];
          final int cIdx = _pelCellIdx[pi];
          if (_blkPrevStamp[cIdx] == planStamp) continue;
          final int r = _pelRow[pi];
          final int c = _pelCol[pi];
          final int dr = (r - anchor.$1).abs();
          int dc = (c - anchor.$2).abs();
          if (dc > cols ~/ 2) dc = cols - dc;
          final int gd = ghostDist[cIdx];
          double cost = (dr + dc).toDouble() + (gd < 4 ? 12.0 : 0.0);
          if (isHoming) {
            cost -= phaseBonusForCell((r, c)) * 0.7;
          }
          if (cost < bestSeedCost) {
            bestSeedCost = cost;
            nextSeedR = r;
            nextSeedC = c;
          }
        }
        if (nextSeedR < 0) break;

        int curR = nextSeedR;
        int curC = nextSeedC;
        int prevDr = 0;
        int prevDc = 0;
        final int seedIdx = curR * cols + curC;
        _lockedBlockCells.add((curR, curC));
        _blkPrevStamp[seedIdx] = planStamp;
        final int subStamp = ++_blkVisitGen;
        _blkVisitStamp[seedIdx] = subStamp;
        int emptyStreak = 0;
        int subSteps = 0;
        while (_lockedBlockCells.length < targetPlanLen && subSteps < 14) {
          int bestNr = -1;
          int bestNc = -1;
          int bestDr = 0;
          int bestDc = 0;
          double bestScore = -1e9;
          for (int dir = 0; dir < 4; dir++) {
            final int dr = dir == 0 ? -1 : (dir == 1 ? 1 : 0);
            final int dc = dir == 2 ? -1 : (dir == 3 ? 1 : 0);
            final int nr = curR + dr;
            if (nr < 0 || nr >= rows) continue;
            int nc = curC + dc;
            if (nc < 0) {
              nc = cols - 1;
            } else if (nc >= cols) {
              nc = 0;
            }
            final int nIdx = nr * cols + nc;
            if (passFlat[nIdx] == 0) continue;
            if (_blkVisitStamp[nIdx] == subStamp) continue;
            final bool hasNewPellet =
                pelAt[nIdx] >= 0 && _blkPrevStamp[nIdx] != planStamp;
            double s = hasNewPellet ? 12.0 : 0.0;
            if ((prevDr != 0 || prevDc != 0) && prevDr == dr && prevDc == dc) {
              s += 3.5;
            }
            if (ghostDist[nIdx] < 4) {
              s -= 6.0;
            }
            if (s > bestScore) {
              bestScore = s;
              bestNr = nr;
              bestNc = nc;
              bestDr = dr;
              bestDc = dc;
            }
          }
          if (bestNr < 0) break;
          final int bestIdx = bestNr * cols + bestNc;
          _blkVisitStamp[bestIdx] = subStamp;
          curR = bestNr;
          curC = bestNc;
          prevDr = bestDr;
          prevDc = bestDc;
          subSteps++;
          if (pelAt[bestIdx] >= 0 && _blkPrevStamp[bestIdx] != planStamp) {
            _lockedBlockCells.add((bestNr, bestNc));
            _blkPrevStamp[bestIdx] = planStamp;
            emptyStreak = 0;
          } else {
            emptyStreak++;
            if (emptyStreak >= 2) break;
          }
        }
      }
      _primaryBlockWeight = 20.0;
      _secondaryBlockCells.removeWhere(
        ((int, int) c) => _blkPrevStamp[c.$1 * cols + c.$2] == planStamp,
      );
    }
    if (MazeSolver.profilingEnabled) {
      _profBlocksReplans++;
      _profBlocksUs += _profSw.elapsedMicroseconds - tBlk;
    }
  }
}
