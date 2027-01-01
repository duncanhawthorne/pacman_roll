part of '../maze_solver.dart';

/// Evaluates candidate trajectories for the micro solver.
extension _MazeSolverMicroRollout on MazeSolver {
  /// Evaluates a 1-stage (firstAngle == secondAngle) or 2-stage MPC rollout,
  /// optionally constraining stage-1 rotation to CW (-1) or CCW (+1), writing
  /// results into reusable [out] with zero closure capture or Record allocation.
  void _evalRollout(
    double firstAngle,
    double secondAngle,
    _RolloutOut out, {
    int rotDir = 0,
  }) {
    final int tRoll = MazeSolver.profilingEnabled
        ? _profSw.elapsedMicroseconds
        : 0;
    final _MicroCtx ctx = _microCtx;
    final double pacR0 = ctx.pacR0;
    final double pacC0 = ctx.pacC0;
    final double seekAngle = ctx.seekAngle;
    final double off = smallAngle(firstAngle - seekAngle);
    double pr = pacR0;
    double pc = pacC0;
    double pvx = _pacVelBlocks.x;
    double pvy = _pacVelBlocks.y;

    final int nG = ctx.nG;
    final Float64List simInitR = _simInitR;
    final Float64List simInitC = _simInitC;
    final Float64List simInitVx = _simInitVx;
    final Float64List simInitVy = _simInitVy;
    final Float64List simLandIn = _simLandIn;
    final Uint8List simIsSpawning = _simIsSpawning;
    final Float64List gr = _simGr;
    final Float64List gc = _simGc;
    final Float64List gvx = _simGvx;
    final Float64List gvy = _simGvy;
    for (int i = 0; i < nG; i++) {
      gr[i] = simInitR[i];
      gc[i] = simInitC[i];
      gvx[i] = simInitVx[i];
      gvy[i] = simInitVy[i];
    }

    double minSep = 99.9;
    bool minSepFromSpawning = false;
    bool collided = false;
    int firstCollisionStep = MazeSolver._simSteps;
    int pinnedGhosts = 0;
    int pacBlockedSteps = 0;
    int stage1BlockedSteps = 0;
    int pacLCornerSteps = 0;
    bool wrappedPortal = false;
    double midPr = pacR0;
    double midPc = pacC0;
    double predPacR = pacR0;
    double predPacC = pacC0;
    double predGhostR = nG > 0 ? gr[0] : 0;
    double predGhostC = nG > 0 ? gc[0] : 0;
    double simAngle = _currentAngle;
    const int simSteps = MazeSolver._simSteps;
    const int halfSteps = simSteps ~/ 2;
    const double simDt = MazeSolver._simDt;
    const double maxSpdLim = MazeSolver._simMaxSpeedBlocks;
    const double maxAngStep = MazeSolver._evadeAngularSpeed * simDt;
    final bool isHoming = ctx.isHoming;
    final bool hasPortal = ctx.hasPortal;
    final double simGrav = ctx.simGrav;
    final int rows = _rows;
    final int cols = _cols;
    final double halfCols = cols * 0.5;
    double maxSpd2 = pvx * pvx + pvy * pvy;

    for (int s = 0; s < simSteps; s++) {
      final double targetA = s < halfSteps ? firstAngle : secondAngle;
      final double shortDiff = smallAngle(targetA - simAngle);
      double angDiff = shortDiff;
      if (s < halfSteps &&
          rotDir != 0 &&
          (shortDiff > 0.35 || shortDiff < -0.35)) {
        if (rotDir > 0 && angDiff < 0) {
          angDiff += 2 * pi;
        } else if (rotDir < 0 && angDiff > 0) {
          angDiff -= 2 * pi;
        }
      }
      final double angStep = angDiff < -maxAngStep
          ? -maxAngStep
          : (angDiff > maxAngStep ? maxAngStep : angDiff);
      final double midAngle = smallAngle(simAngle + angStep * 0.5);
      simAngle = smallAngle(simAngle + angStep);
      // Average gravity over the midpoint and end of the rotation step so
      // fast turns cannot skip over +/-180 deg (UP) or 0 deg (DOWN).
      final double stepGx = -0.5 * (sin(midAngle) + sin(simAngle)) * simGrav;
      final double stepGy = 0.5 * (cos(midAngle) + cos(simAngle)) * simGrav;

      final double nvx = pvx + stepGx * simDt;
      pvx = nvx < -maxSpdLim ? -maxSpdLim : (nvx > maxSpdLim ? maxSpdLim : nvx);
      final double nvy = pvy + stepGy * simDt;
      pvy = nvy < -maxSpdLim ? -maxSpdLim : (nvy > maxSpdLim ? maxSpdLim : nvy);
      final double prevPr = pr;
      final double prevPc = pc;
      bool pacBlockedX = false;
      bool pacBlockedY = false;
      final double absPvy = pvy < 0 ? -pvy : pvy;
      final double absPvx = pvx < 0 ? -pvx : pvx;

      if (isHoming && absPvy > absPvx) {
        // Dominant Y axis first so fast vertical motion doesn't drift across
        // a T-junction .5 rounding boundary and falsely zero out pvy.
        final double nextPr = pr + pvy * simDt;
        if (_MazeSolverMicroGeometry(this)._microIsPass(nextPr, pc)) {
          pr = nextPr;
        } else if (absPvy > 2.0) {
          final int nearC = pc.round();
          int altC = pc < nearC ? nearC - 1 : nearC + 1;
          if (altC < 0) altC += cols;
          if (altC >= cols) altC -= cols;
          double dcAlt = pc - altC;
          if (dcAlt > halfCols) dcAlt -= cols;
          if (dcAlt < -halfCols) dcAlt += cols;
          if ((dcAlt < 0 ? -dcAlt : dcAlt) <= 0.62 &&
              _MazeSolverMicroGeometry(this)
                  ._microIsPass(nextPr, altC.toDouble())) {
            pr = nextPr;
            pc = altC.toDouble();
            pvx = 0;
          } else {
            pvy = 0;
            pacBlockedY = true;
          }
        } else {
          pvy = 0;
          pacBlockedY = true;
        }

        double nextPc = pc + pvx * simDt;
        bool stepWrapped = false;
        if (nextPc < 0) {
          nextPc += cols;
          stepWrapped = true;
        } else if (nextPc >= cols) {
          nextPc -= cols;
          stepWrapped = true;
        }
        if (_MazeSolverMicroGeometry(this)._microIsPass(pr, nextPc)) {
          pc = nextPc;
          if (stepWrapped) {
            wrappedPortal = true;
          }
        } else {
          pvx = 0;
          pacBlockedX = true;
        }
      } else {
        double nextPc = pc + pvx * simDt;
        bool stepWrapped = false;
        if (nextPc < 0) {
          nextPc += cols;
          stepWrapped = true;
        } else if (nextPc >= cols) {
          nextPc -= cols;
          stepWrapped = true;
        }
        if (_MazeSolverMicroGeometry(this)._microIsPass(pr, nextPc)) {
          pc = nextPc;
          if (stepWrapped) {
            wrappedPortal = true;
          }
        } else if (isHoming && absPvx > 2.0) {
          final int nearR = pr.round();
          final int altR = pr < nearR ? nearR - 1 : nearR + 1;
          final double drAlt = pr - altR;
          if ((drAlt < 0 ? -drAlt : drAlt) <= 0.62 &&
              _MazeSolverMicroGeometry(this)
                  ._microIsPass(altR.toDouble(), nextPc)) {
            pc = nextPc;
            pr = altR.toDouble();
            pvy = 0;
            if (stepWrapped) {
              wrappedPortal = true;
            }
          } else {
            pvx = 0;
            pacBlockedX = true;
          }
        } else {
          pvx = 0;
          pacBlockedX = true;
        }

        final double nextPr = pr + pvy * simDt;
        if (_MazeSolverMicroGeometry(this)._microIsPass(nextPr, pc)) {
          pr = nextPr;
        } else {
          pvy = 0;
          pacBlockedY = true;
        }
      }
      if (s == halfSteps) {
        midPr = pr;
        midPc = pc;
      }
      if (isHoming) {
        final double sp2 = pvx * pvx + pvy * pvy;
        if (sp2 > maxSpd2) maxSpd2 = sp2;
      }
      if (s == 2) {
        predPacR = pr;
        predPacC = pc;
      }
      if (pacBlockedX && pacBlockedY) {
        pacLCornerSteps++;
      }
      final double movedC = pc - prevPc;
      final double movedR = pr - prevPr;
      if ((movedC < 0 ? -movedC : movedC) + (movedR < 0 ? -movedR : movedR) <
          0.08) {
        pacBlockedSteps++;
        if (s < halfSteps) {
          stage1BlockedSteps++;
        }
      }

      final double stepT = (s + 1) * simDt;
      for (int i = 0; i < nG; i++) {
        final double prevGr = gr[i];
        final double prevGc = gc[i];
        final double landIn = simLandIn[i];
        final bool spawningI = simIsSpawning[i] != 0;
        final bool activeNow = !spawningI || stepT >= landIn;
        if (activeNow) {
          double vxI = gvx[i] + stepGx * simDt;
          if (vxI < -maxSpdLim) {
            vxI = -maxSpdLim;
          } else if (vxI > maxSpdLim) {
            vxI = maxSpdLim;
          }
          double vyI = gvy[i] + stepGy * simDt;
          if (vyI < -maxSpdLim) {
            vyI = -maxSpdLim;
          } else if (vyI > maxSpdLim) {
            vyI = maxSpdLim;
          }
          bool blockedX = false;
          bool blockedY = false;
          double curGr = prevGr;
          double curGc = prevGc;
          final bool yFirst =
              isHoming && (vyI < 0 ? -vyI : vyI) > (vxI < 0 ? -vxI : vxI);
          if (yFirst) {
            final double nextGr = curGr + vyI * simDt;
            if (_MazeSolverMicroGeometry(this)._microIsPass(nextGr, curGc)) {
              curGr = nextGr;
            } else {
              vyI = 0;
              blockedY = true;
            }
            double nextGc = curGc + vxI * simDt;
            if (nextGc < 0) {
              nextGc += cols;
            } else if (nextGc >= cols) {
              nextGc -= cols;
            }
            if (_MazeSolverMicroGeometry(this)._microIsPass(curGr, nextGc)) {
              curGc = nextGc;
            } else {
              vxI = 0;
              blockedX = true;
            }
          } else {
            double nextGc = curGc + vxI * simDt;
            if (nextGc < 0) {
              nextGc += cols;
            } else if (nextGc >= cols) {
              nextGc -= cols;
            }
            if (_MazeSolverMicroGeometry(this)._microIsPass(curGr, nextGc)) {
              curGc = nextGc;
            } else {
              vxI = 0;
              blockedX = true;
            }
            final double nextGr = curGr + vyI * simDt;
            if (_MazeSolverMicroGeometry(this)._microIsPass(nextGr, curGc)) {
              curGr = nextGr;
            } else {
              vyI = 0;
              blockedY = true;
            }
          }
          gr[i] = curGr;
          gc[i] = curGc;
          gvx[i] = vxI;
          gvy[i] = vyI;
          if (s == simSteps - 1 && blockedX && blockedY) {
            pinnedGhosts++;
          }
        }
        if (s == 2 && i == 0) {
          predGhostR = gr[0];
          predGhostC = gc[0];
        }

        final double gri = gr[i];
        final double gci = gc[i];
        final double dr = pr - gri;
        final double dc = _MazeSolverMicroGeometry(this)
            ._microWrappedDcAt(pc - gci, pr, gri);
        final double sep2 = dr * dr + dc * dc;
        // Fast skip: when sep >= 6.0 and already >= minSep, neither collision,
        // wall check, corridor check, mid-step check, nor minSep update can fire.
        if (sep2 >= 36.0 && sep2 >= minSep * minSep) {
          continue;
        }
        double sep = sqrt(sep2);
        // On homing levels also check mid-step closest approach so high-speed
        // opposing bodies can't tunnel past each other across a 0.09s step.
        if (isHoming && activeNow && sep < 4.5) {
          final double midDr = (prevPr + pr) * 0.5 - (prevGr + gri) * 0.5;
          final double midDc = _MazeSolverMicroGeometry(this)._microWrappedDcAt(
            (prevPc + pc) * 0.5 - (prevGc + gci) * 0.5,
            pr,
            gri,
          );
          final double midSep2 = midDr * midDr + midDc * midDc;
          if (midSep2 < sep * sep) {
            sep = sqrt(midSep2);
          }
        }
        if (spawningI && stepT < landIn - 0.14) {
          final double initDr = pacR0 - simInitR[i];
          final double initDc = _MazeSolverMicroGeometry(this)._microWrappedDcAt(
            pacC0 - simInitC[i],
            pacR0,
            simInitR[i],
          );
          final double initSep = sqrt(initDr * initDr + initDc * initDc);
          final bool landingSoon = !isHoming || stepT >= landIn - 0.50;
          final bool movingIntoLanding =
              landingSoon && sep < initSep - 0.25 && sep < 2.2;
          if (!movingIntoLanding) {
            continue;
          }
        }
        final bool midOpen =
            sep >= 6.0 ||
            _MazeSolverMicroGeometry(this)
                ._microSegmentOpen(pr, pc, gri, gci) ||
            (isHoming &&
                (sep < 2.0 ||
                    _MazeSolverMicroGeometry(
                      this,
                    )._microAroundCornerOpen(pr, pc, gri, gci)));
        if (isHoming && activeNow && midOpen && sep < 2.02) {
          if (!collided) {
            collided = true;
            firstCollisionStep = s;
          }
        }
        if (sep < 5.0 && !midOpen) {
          sep += 4.0;
        } else if (sep < 4.0 && midOpen) {
          final double absDr = dr < 0 ? -dr : dr;
          final double absDc = dc < 0 ? -dc : dc;
          final bool sameCorridor = absDr < 0.85 || absDc < 0.85;
          if (sameCorridor) {
            final double gravToward = (pc - gci) * stepGx + (pr - gri) * stepGy;
            final double velClosing = sep > 1e-4
                ? (((gvx[i] - pvx) * dc + (gvy[i] - pvy) * dr) / sep)
                : 0.0;
            final bool pacBlockedAlongCorridor =
                (absDr < 0.85 && pacBlockedX) || (absDc < 0.85 && pacBlockedY);
            if (isHoming) {
              if (velClosing > 1.0 ||
                  (gravToward > 0 && pacBlockedAlongCorridor)) {
                double extra = 0.0;
                if (velClosing > 4.0) {
                  extra = (velClosing - 4.0) * 0.03;
                  if (extra > 0.25) extra = 0.25;
                }
                final double s1 = sep * 0.72;
                final double s2 = sep - (0.20 + extra);
                sep = s1 > s2 ? s1 : s2;
              } else if (gravToward > 0) {
                final double s1 = sep * 0.85;
                final double s2 = sep - 0.10;
                sep = s1 > s2 ? s1 : s2;
              }
            } else {
              if (velClosing > 0.8 ||
                  (gravToward > 0 && pacBlockedAlongCorridor)) {
                double speedExtra = 0.0;
                if (velClosing > 3.0) {
                  speedExtra = (velClosing - 3.0) * 0.08;
                  if (speedExtra > 1.0) speedExtra = 1.0;
                }
                final double s2 = sep - (0.35 + speedExtra);
                sep = s2 > 0.2 ? s2 : 0.2;
              } else if (gravToward > 0) {
                final double s2 = sep - 0.15;
                sep = s2 > 0.2 ? s2 : 0.2;
              }
            }
          }
        }
        if (sep < minSep) {
          minSep = sep;
          minSepFromSpawning = spawningI;
        }
      }

      if (ctx.hasSpawnHazard && s <= 5 && ctx.useScriptedOpening) {
        final double spR = ctx.spawnHazardR;
        final double spC = ctx.spawnHazardC;
        final double dr = pr - spR;
        final double dc = pc - spC;
        final int remPelletsMicro = ctx.remPelletsMicro;
        final bool spawnAbovePac =
            remPelletsMicro > 6 &&
            (spR - pr) * stepGy + (spC - pc) * stepGx <= 0;
        final double directThresh = remPelletsMicro <= 6 ? 1.1 : 1.8;
        final double rawDist2 = dr * dr + dc * dc;
        if (rawDist2 < directThresh * directThresh || spawnAbovePac) {
          final double rawDist = sqrt(rawDist2);
          final double buffer = remPelletsMicro <= 6
              ? 0.2
              : (remPelletsMicro <= 10 ? 0.4 : 0.8);
          double sep = rawDist - buffer;
          if (sep < 5.0 &&
              !_MazeSolverMicroGeometry(
                this,
              )._microSegmentOpen(pr, pc, spR, spC)) {
            sep += 4.0;
          }
          if (sep < minSep) {
            minSep = sep;
          }
        }
      }
    }

    final double unitGx = -sin(secondAngle);
    final double unitGy = cos(secondAngle);
    final double seekGxUnit = ctx.seekGxUnit;
    final double seekGyUnit = ctx.seekGyUnit;
    double candBelowRatio = 1.0;
    double nextSeekBelowRatio = 1.0;
    final int belowCount = ctx.belowCount;
    if (belowCount > 0) {
      double candBelowW = 0.0;
      double seekBelowW = 0.0;
      double totalW = 0.0;
      final Float64List bR = _belowGhostR;
      final Float64List bC = _belowGhostC;
      for (int i = 0; i < belowCount; i++) {
        final double dx = bC[i] - pc;
        final double dy = bR[i] - pr;
        final double dist = sqrt(dx * dx + dy * dy);
        final double w = 1.0 / (1.0 + dist * 0.25);
        totalW += w;
        if (dx * unitGx + dy * unitGy > 0) {
          candBelowW += w;
        }
        if (dx * seekGxUnit + dy * seekGyUnit > 0) {
          seekBelowW += w;
        }
      }
      if (totalW > 0) {
        candBelowRatio = candBelowW / totalW;
        nextSeekBelowRatio = seekBelowW / totalW;
      }
    }
    final double combinedBelowRatio =
        candBelowRatio * 0.5 + nextSeekBelowRatio * 0.5;
    final double splitRow = ctx.splitRow;
    double aboveGhostsScore = 0;
    for (int i = 0; i < nG; i++) {
      final double dc = _MazeSolverMicroGeometry(this)
          ._microWrappedDc(gc[i] - pc);
      final double dr = gr[i] - pr;
      final double dist2 = dr * dr + dc * dc;
      if (dist2 > 0.01) {
        final double dist = sqrt(dist2);
        final double belowAlign = (dc * unitGx + dr * unitGy) / dist;
        double weight = 1.0 / (1.0 + dist * 0.25);
        if (isHoming) {
          final bool sameHalf = (gr[i] < splitRow) == (pr < splitRow);
          weight *= sameHalf ? 1.8 : 0.45;
        }
        aboveGhostsScore += belowAlign * weight;
      }
    }

    double endMinSep = 99.9;
    for (int i = 0; i < nG; i++) {
      final double dr = gr[i] - pr;
      final double dc = _MazeSolverMicroGeometry(this)
          ._microWrappedDc(gc[i] - pc);
      final double sep2 = dr * dr + dc * dc;
      if (sep2 >= 25.0 && sep2 >= endMinSep * endMinSep) {
        continue;
      }
      double sep = sqrt(sep2);
      if (sep < 5.0 &&
          !_MazeSolverMicroGeometry(this)
              ._microSegmentOpen(pr, pc, gr[i], gc[i]) &&
          !(isHoming &&
              (sep < 2.0 ||
                  _MazeSolverMicroGeometry(
                    this,
                  )._microAroundCornerOpen(pr, pc, gr[i], gc[i])))) {
        sep += 4.0;
      }
      if (sep < endMinSep) {
        endMinSep = sep;
      }
    }

    if (isHoming && collided) {
      if (minSep < endMinSep) endMinSep = minSep;
    }

    final int gSteps = ctx.gSteps;
    double score = 0;
    if (isHoming && collided) {
      score -= 1500.0 - firstCollisionStep * 40.0;
    }
    final double closePenalty = gSteps <= 5 ? 140.0 : 75.0;
    if (minSep < 2.2) {
      if (isHoming) {
        score -= closePenalty * 2.3;
        score -= 1200.0 * (2.2 - minSep);
        if (endMinSep < 99.0) {
          final double def = 6.0 - endMinSep;
          if (def > 0.0) score -= def * 180.0;
        }
      } else {
        score -= 1200.0 * (2.2 - minSep);
        if (endMinSep < 99.0) {
          score += (endMinSep < 6.0 ? endMinSep : 6.0) * 180.0;
        }
      }
    } else if (minSep < 4.5) {
      score -= closePenalty * (4.5 - minSep);
    } else {
      score += (minSep < 8.0 ? minSep : 8.0) * 6.0;
    }
    if (endMinSep < 99.0) {
      score += (endMinSep < 8.0 ? endMinSep : 8.0) * 35.0;
    }

    for (int i = 0; i < nG; i++) {
      final double dr = gr[i] - pr;
      final double dc = _MazeSolverMicroGeometry(this)
          ._microWrappedDcAt(gc[i] - pc, gr[i], pr);
      final double dist2 = dr * dr + dc * dc;
      if (dist2 > 0.01 &&
          dist2 < 64.0 &&
          _MazeSolverMicroGeometry(this)
              ._microIsPass(pr + dr * 0.5, pc + dc * 0.5)) {
        final double dist = sqrt(dist2);
        final double relVx = pvx - gvx[i];
        final double relVy = pvy - gvy[i];
        final double closing = (relVx * dc + relVy * dr) / dist;
        if (closing > 0) {
          score -= closing * (8.0 - dist) * 2.5;
        }
      }
    }

    // Active herding / clumping reward: prefer angles that compress nearby
    // ghosts into a tighter pack rather than scattering them across the maze.
    if (nG >= 2 && minSep >= 3.0) {
      double endMeanR = 0;
      double endMeanC = 0;
      for (int i = 0; i < nG; i++) {
        endMeanR += gr[i];
        endMeanC += gc[i];
      }
      endMeanR /= nG;
      endMeanC /= nG;
      double endSpread = 0;
      for (int i = 0; i < nG; i++) {
        final double dr = gr[i] - endMeanR;
        final double dc = gc[i] - endMeanC;
        endSpread += sqrt(dr * dr + dc * dc);
      }
      endSpread /= nG;
      double diffSp = ctx.initSpread - endSpread;
      if (diffSp < -2.0) {
        diffSp = -2.0;
      } else if (diffSp > 2.0) {
        diffSp = 2.0;
      }
      score += diffSp * 4.0;
    }

    final double safScore = score;

    // Emergency Evade vs High-Ground split: when minSep < 2.2, focus 100%
    // on escape distance & open exits instead of belowRatio.
    final double belowWeight = minSep < 2.2 ? 0.0 : (minSep < 3.5 ? 0.25 : 1.0);
    score += candBelowRatio * 14.0 * belowWeight;
    score += nextSeekBelowRatio * 14.0 * belowWeight;
    score += aboveGhostsScore * 14.0 * belowWeight;

    // Inverted high ground in 'bot' phase (all multi-spawner levels L3-L10).
    if (_lastMacroPhase == 'bot' &&
        pacR0 >= 14.0 &&
        ctx.multipleSpawningGhosts &&
        nG > 0 &&
        belowWeight > 0) {
      final bool homingTopClean = isHoming && _lastTopRem == 0;
      if (unitGy < -0.20) {
        int topTrapped = 0;
        for (int i = 0; i < nG; i++) {
          if (gr[i] < 11.0) topTrapped++;
        }
        final double baseUp = isHoming ? (homingTopClean ? 10.0 : 0.0) : 12.0;
        final double scaleUp = isHoming ? 10.0 : 14.0;
        score += (baseUp + (topTrapped / nG) * scaleUp) * belowWeight;
      } else if (unitGy > 0.25 && minSep >= 2.2) {
        if (!isHoming) {
          score -= 22.0 * belowWeight;
        } else if (homingTopClean) {
          score -= 10.0 * belowWeight;
        }
      }
    }

    // Mirror rule for 'open' / 'top' phase on multi-spawner levels.
    if ((_lastMacroPhase == 'open' || _lastMacroPhase == 'top') &&
        ctx.multipleSpawningGhosts &&
        pacR0 <= 10.5 &&
        nG > 0 &&
        belowWeight > 0) {
      if (unitGy > 0.20) {
        score += (isHoming ? 10.0 : 14.0) * belowWeight;
      } else if (unitGy < -0.20 && minSep >= 2.2) {
        score -= (isHoming ? 10.0 : 18.0) * belowWeight;
      }
    }

    // Stay in the bottom half during 'bot' phase on non-homing multi-spawner
    // levels.
    if (_lastMacroPhase == 'bot' &&
        ctx.multipleSpawningGhosts &&
        !isHoming &&
        pacR0 >= 14.0 &&
        pr < 13.0 &&
        minSep >= 1.8) {
      score -= (13.0 - pr) * 16.0;
    }

    // Topological dead-end / pocket awareness.
    int endR = pr.round();
    if (endR < 0) {
      endR = 0;
    } else if (endR >= rows) {
      endR = rows - 1;
    }
    int endC = pc.round() % cols;
    if (endC < 0) endC += cols;
    final int endExits = _cellDegreeFlat[endR * cols + endC];
    if (minSep < 4.5) {
      if (endExits <= 1) {
        score -= 45.0;
      } else if (endExits >= 3) {
        score += 18.0;
      }
    }

    // Column-drain progress reward on homing levels (L7-L10).
    double drainProgressScore = 0;
    if (ctx.homingCanFunnel && nG > 0 && belowWeight > 0) {
      final bool drainDown = ctx.homingDrainDown;
      for (int i = 0; i < nG; i++) {
        if (simIsSpawning[i] != 0) continue;
        final double initR = simInitR[i];
        final bool inSameHalf = drainDown ? initR <= 11.5 : initR >= 17.5;
        if (!inSameHalf) continue;
        final double initC = simInitC[i];
        final double idr = initR - pacR0;
        final double idc = _MazeSolverMicroGeometry(this)
            ._microWrappedDc(initC - pacC0);
        if (idr * idr + idc * idc > 196.0) continue;
        final int initDc = _MazeSolverMicroGeometry(this)
            ._microDrainDcAt(
              initR.round(),
              initC.round(),
              drainDown,
            );
        final int endDc = _MazeSolverMicroGeometry(this)._microDrainDcAt(
          gr[i].round(),
          gc[i].round(),
          drainDown,
        );
        final double awayMove = drainDown ? (gr[i] - initR) : (initR - gr[i]);
        if ((initDc == 0 || endDc == 0) && awayMove > 0.8) {
          final double clAway = awayMove > 8.0 ? 8.0 : awayMove;
          drainProgressScore += clAway * 5.0;
          final bool escapedHalf = drainDown ? gr[i] > 12.0 : gr[i] < 17.0;
          if (escapedHalf) {
            drainProgressScore += 18.0;
          }
        } else {
          final int absInitDc = initDc < 0 ? -initDc : initDc;
          final int absEndDc = endDc < 0 ? -endDc : endDc;
          if (absInitDc <= 5 && absEndDc < absInitDc) {
            drainProgressScore += (absInitDc - absEndDc) * 6.0;
            if (endDc == 0) {
              drainProgressScore += 10.0;
            }
          }
        }
      }
      final double clDrain = drainProgressScore < 0.0
          ? 0.0
          : (drainProgressScore > 60.0 ? 60.0 : drainProgressScore);
      score += clDrain * belowWeight;
    }

    // Tactical L-corner anchor.
    final bool nearFixedSpawner =
        ctx.hasSpawnHazard &&
        ((pacR0 - ctx.spawnHazardR).abs() + (pacC0 - ctx.spawnHazardC).abs()) <=
            7.0;
    final double hungerSecMicro = ctx.hungerSecMicro;
    bool tacticalLCorner = false;
    if (!isHoming &&
        !nearFixedSpawner &&
        hungerSecMicro < 2.5 &&
        pacLCornerSteps >= 3 &&
        minSep >= 3.0 &&
        nG > 0) {
      double ghostDropGain = 0;
      for (int i = 0; i < nG; i++) {
        final double initBelow =
            (simInitC[i] - pacC0) * seekGxUnit +
            (simInitR[i] - pacR0) * seekGyUnit;
        final double endBelow =
            (gc[i] - pc) * seekGxUnit + (gr[i] - pr) * seekGyUnit;
        ghostDropGain += (endBelow - initBelow);
      }
      ghostDropGain /= nG;
      if (ghostDropGain > 0.35 ||
          (nextSeekBelowRatio >= 0.7 && candBelowRatio >= 0.7)) {
        tacticalLCorner = true;
        final double clGain = ghostDropGain < 0.0
            ? 0.0
            : (ghostDropGain > 6.0 ? 6.0 : ghostDropGain);
        score += clGain * 8.0;
        if (nextSeekBelowRatio >= 0.75) {
          score += 18.0;
        }
      }
    } else if (isHoming &&
        ctx.ghostSpawnTimerLength > 3 &&
        ctx.homingCanFunnel &&
        !ctx.spawningNearPac &&
        _funnelCooldownSec <= 0 &&
        _funnelPauseSec < 0.35 &&
        pacLCornerSteps >= 3 &&
        minSep >= 3.2 &&
        drainProgressScore >= 12.0) {
      tacticalLCorner = true;
      score += 18.0;
    }

    double lureGain = 0;
    if (ctx.lureActive && nG > 0) {
      final double lureR = ctx.lureR;
      final double lureC = ctx.lureC;
      final bool lureBottom = lureR >= rows * 0.6;
      final bool lureTop = lureR <= rows * 0.4;
      for (int i = 0; i < nG; i++) {
        if (simIsSpawning[i] != 0) continue;
        final double initR = simInitR[i];
        final double gStartDc = _MazeSolverMicroGeometry(this)
            ._microWrappedDcAt(
              simInitC[i] - lureC,
              initR,
              lureR,
            );
        final double gStartDr = initR - lureR;
        final double gStartDist2 = gStartDr * gStartDr + gStartDc * gStartDc;
        if (gStartDist2 > 144.0) continue;
        final double gStartDist = sqrt(gStartDist2);
        final double gEndDc = _MazeSolverMicroGeometry(this)
            ._microWrappedDcAt(gc[i] - lureC, gr[i], lureR);
        final double gEndDr = gr[i] - lureR;
        final double gEndDist = sqrt(gEndDr * gEndDr + gEndDc * gEndDc);
        lureGain += (gEndDist - gStartDist) * 35.0;
        if (lureBottom && gr[i] < initR) {
          lureGain += (initR - gr[i]) * 25.0;
        } else if (lureTop && gr[i] > initR) {
          lureGain += (gr[i] - initR) * 25.0;
        }
      }
      if (minSep >= 2.8 && lureGain > 15.0) {
        tacticalLCorner = true;
      }
    }

    final double hiScore = score - safScore;
    final double beforeBlkScore = score;

    if (!tacticalLCorner) {
      final double blockPenalty = isHoming ? 45.0 : 25.0;
      score -= pacBlockedSteps * blockPenalty;
      if (pacBlockedSteps >= simSteps - 1) {
        score -= isHoming ? 140.0 : 80.0;
      }
      if (_lastSpeedBlocksPerSec < 1.2 && pacBlockedSteps >= 4) {
        score -= 60.0;
      }
      if (firstAngle != secondAngle && stage1BlockedSteps >= 3) {
        score -= 400.0;
      }
    }
    score += (pinnedGhosts < 6 ? pinnedGhosts : 6) * 3.0;

    // Soft preference against lingering on a non-scripted fixed spawner.
    if (ctx.hasSpawnHazard && !ctx.useScriptedOpening) {
      final double spDr = pr - ctx.spawnHazardR;
      final double spDc = pc - ctx.spawnHazardC;
      if (spDr * spDr + spDc * spDc < 1.44) {
        score -= 35.0;
      }
    }

    final double blkScorePart1 = score - beforeBlkScore;
    final double beforeFlowScore = score;

    final double wpR = ctx.wpR;
    final double wpC = ctx.wpC;
    double startDc = pacC0 - wpC;
    if (startDc > halfCols) {
      startDc -= cols;
    } else if (startDc < -halfCols) {
      startDc += cols;
    }
    double endDc = pc - wpC;
    if (endDc > halfCols) {
      endDc -= cols;
    } else if (endDc < -halfCols) {
      endDc += cols;
    }
    final double startWpDist = sqrt(
      (pacR0 - wpR) * (pacR0 - wpR) + startDc * startDc,
    );
    final double endWpDist = sqrt((pr - wpR) * (pr - wpR) + endDc * endDc);
    if (ctx.lureActive) {
      final double clLure = lureGain < -40.0
          ? -40.0
          : (lureGain > 220.0 ? 220.0 : lureGain);
      score += clLure;
    } else {
      score += (startWpDist - endWpDist) * 6.0;
      score += cos(off) * 6.0;
    }

    // Deadlock-breaker.
    if (!tacticalLCorner &&
        hungerSecMicro >= 5.0 &&
        _lastSpeedBlocksPerSec < 0.8) {
      final double dispR = pr - pacR0;
      final double dispC = _MazeSolverMicroGeometry(this)
          ._microWrappedDcAt(pc - pacC0, pr, pacR0);
      final double netDisp2 = dispR * dispR + dispC * dispC;
      if (netDisp2 < 1.44) {
        score -= (1.2 - sqrt(netDisp2)) * 250.0;
      }
    }

    // Proven wall-friction stall breaker.
    if (!tacticalLCorner &&
        !ctx.lureActive &&
        _stationarySec >= 1.5 &&
        _lastSpeedBlocksPerSec < 0.8) {
      final double sameAngCos = cos(smallAngle(firstAngle - _currentAngle));
      if (sameAngCos > 0.25) {
        double stScale = _stationarySec - 1.0;
        if (stScale < 0.5) {
          stScale = 0.5;
        } else if (stScale > 3.0) {
          stScale = 3.0;
        }
        score -= 220.0 * stScale;
      }
    }

    // Homing anti-dwell, predictive next-spawn escape, flow-preserving
    // pellet-aware evasion, and strategic portal-shedding.
    if (isHoming && !tacticalLCorner) {
      final double dispR = pr - pacR0;
      final double dispC = _MazeSolverMicroGeometry(this)
          ._microWrappedDc(pc - pacC0);
      final double netDisp = sqrt(dispR * dispR + dispC * dispC);
      if (netDisp < 2.2) {
        score -= (2.2 - netDisp) * 35.0;
      } else if (minSep >= 2.3) {
        final double extraDisp = netDisp - 2.2;
        score += (extraDisp < 6.0 ? extraDisp : 6.0) * 4.0;
      }
      if (ctx.hasImminentSpawn) {
        final double idr = pr - ctx.imminentSpawnR;
        final double idc = _MazeSolverMicroGeometry(this)
            ._microWrappedDc(pc - ctx.imminentSpawnC);
        final double iDist2 = idr * idr + idc * idc;
        if (iDist2 < 7.84) {
          score -= (2.8 - sqrt(iDist2)) * 45.0;
        }
      }
      final int nearbyPelletCount = ctx.nearbyPelletCount;
      if (minSep >= 2.3 && nearbyPelletCount > 0) {
        int pelletsSwept = 0;
        final Float64List npR = _nearbyPelletR;
        final Float64List npC = _nearbyPelletC;
        for (int i = 0; i < nearbyPelletCount; i++) {
          final double pR = npR[i];
          final double pC = npC[i];
          final double d1r = midPr - pR;
          final double d1c = _MazeSolverMicroGeometry(this)
              ._microWrappedDc(midPc - pC);
          if (d1r * d1r + d1c * d1c <= 1.69) {
            pelletsSwept++;
            if (pelletsSwept >= 2) break;
            continue;
          }
          final double d2r = pr - pR;
          final double d2c = _MazeSolverMicroGeometry(this)
              ._microWrappedDc(pc - pC);
          if (d2r * d2r + d2c * d2c <= 1.69) {
            pelletsSwept++;
            if (pelletsSwept >= 2) break;
          }
        }
        score += pelletsSwept * 14.0;
      }
      if (hasPortal &&
          wrappedPortal &&
          minSep >= 2.2 &&
          hungerSecMicro < 3.0 &&
          _homingSameHalfGhosts >= 2) {
        score += 45.0;
      }
    }

    final double flowScore = score - beforeFlowScore;
    final double beforeSpdBrakeScore = score;

    // Crowded-board speed cap & same-corridor collision-course penalty.
    final double endSpd = sqrt(pvx * pvx + pvy * pvy);
    final double maxSpd = isHoming ? sqrt(maxSpd2) : endSpd;
    final double checkSpd = endSpd > maxSpd ? endSpd : maxSpd;
    final int dangerGhostCount = ctx.dangerGhostCount;
    final double crowdedSpdCap = isHoming
        ? (dangerGhostCount >= 16 ? 9.5 : 12.5)
        : 8.5;
    final int crowdedGhostMin = isHoming ? 8 : 10;
    if (dangerGhostCount >= crowdedGhostMin && checkSpd > crowdedSpdCap) {
      score -= (checkSpd - crowdedSpdCap) * 18.0;
    }
    final double corridorBrakeSpd = isHoming ? 6.5 : 7.0;
    if (endSpd > corridorBrakeSpd && nG > 0) {
      final double vux = pvx / endSpd;
      final double vuy = pvy / endSpd;
      double stopLookahead = endSpd * 0.85 + 2.0;
      if (stopLookahead < 7.0) {
        stopLookahead = 7.0;
      } else if (stopLookahead > 16.0) {
        stopLookahead = 16.0;
      }
      final double brakeWeight = isHoming ? 32.0 : 24.0;
      for (int i = 0; i < nG; i++) {
        double dc = gc[i] - pc;
        if (dc > halfCols) {
          dc -= cols;
        } else if (dc < -halfCols) {
          dc += cols;
        }
        final double dr = gr[i] - pr;
        final double along = dc * vux + dr * vuy;
        if (along > 0.5 && along <= stopLookahead) {
          final double perpRaw = dc * (-vuy) + dr * vux;
          if ((perpRaw < 0 ? -perpRaw : perpRaw) <= 1.35) {
            if (isHoming &&
                !_MazeSolverMicroGeometry(
                  this,
                )._microRayClear(pr, pc, gr[i], gc[i])) {
              continue;
            }
            double urgency = (stopLookahead - along) / stopLookahead;
            if (urgency < 0.2) {
              urgency = 0.2;
            } else if (urgency > 1.0) {
              urgency = 1.0;
            }
            score -= (endSpd - corridorBrakeSpd) * brakeWeight * urgency;
          }
        }
      }
    }
    if (ctx.initAheadThreat > 0.0) {
      final double gravAlong =
          (-sin(firstAngle)) * ctx.initVux0 + cos(firstAngle) * ctx.initVuy0;
      if (gravAlong > -0.25) {
        score -= ctx.initAheadThreat * (gravAlong + 0.25);
      }
    }
    final double blkScore = blkScorePart1 + (score - beforeSpdBrakeScore);

    final double commitWeight = gSteps <= 5 ? 4.0 : 10.0;
    score += cos(smallAngle(firstAngle - _desiredAngle)) * commitWeight;
    final double turnCost = smallAngle(firstAngle - _currentAngle).abs();
    score -= turnCost * (gSteps <= 5 ? 1.0 : 2.5);

    if (MazeSolver.profilingEnabled) {
      _profRolloutCalls++;
      _profRolloutUs += _profSw.elapsedMicroseconds - tRoll;
    }

    out
      ..score = score
      ..minSep = minSep
      ..endMinSep = endMinSep
      ..minSepFromSpawning = minSepFromSpawning
      ..nextSeekBelowRatio = nextSeekBelowRatio
      ..combinedBelowRatio = combinedBelowRatio
      ..tacticalLCorner = tacticalLCorner
      ..endExits = endExits
      ..stage1BlockedSteps = stage1BlockedSteps
      ..safScore = safScore
      ..hiScore = hiScore
      ..flowScore = flowScore
      ..blkScore = blkScore
      ..predPacR = predPacR
      ..predPacC = predPacC
      ..predGhostR = predGhostR
      ..predGhostC = predGhostC;
  }
}
