part of '../maze_solver.dart';

/// Micro strategy: shared-gravity short-horizon MPC forward rollout for
/// SWEEP vs REPOSITION vs EVADE control.
extension _MazeSolverMicro on MazeSolver {
  static const List<double> _candOffsets = <double>[
    0,
    pi / 6,
    -pi / 6,
    pi / 3,
    -pi / 3,
    pi / 2,
    -pi / 2,
    2 * pi / 3,
    -2 * pi / 3,
    5 * pi / 6,
    -5 * pi / 6,
    pi,
  ];

  bool _microIsPass(double r, double c) {
    final int ri = r.round();
    if (ri < 0 || ri >= _rows) return false;
    final int cols = _cols;
    int ci = c.round();
    if (ci < 0) {
      ci += cols;
    } else if (ci >= cols) {
      ci -= cols;
    }
    if (ci < 0 || ci >= cols) return false;
    return _passableFlat[ri * cols + ci] != 0;
  }

  double _microWrappedDc(double dc) {
    if (_hasPortal) {
      final double half = _cols * 0.5;
      if (dc > half) return dc - _cols;
      if (dc < -half) return dc + _cols;
    }
    return dc;
  }

  double _microWrappedDcAt(double dc, double r1, double r2) {
    if (!_hasPortal) return dc;
    final double half = _cols * 0.5;
    if (dc <= half && dc >= -half) return dc;
    final int maxR = _rows - 1;
    int ri1 = r1.round();
    if (ri1 < 0) {
      ri1 = 0;
    } else if (ri1 > maxR) {
      ri1 = maxR;
    }
    if (_portalRowFlat[ri1] == 0) return dc;
    int ri2 = r2.round();
    if (ri2 < 0) {
      ri2 = 0;
    } else if (ri2 > maxR) {
      ri2 = maxR;
    }
    if (_portalRowFlat[ri2] == 0) return dc;
    return dc > 0 ? dc - _cols : dc + _cols;
  }

  // 2-point line-of-sight wall check (1/3 and 2/3 along segment).
  bool _microSegmentOpen(double r1, double c1, double r2, double c2) {
    final double dr = r2 - r1;
    final double dc = _microWrappedDc(c2 - c1);
    return _microIsPass(r1 + dr / 3.0, c1 + dc / 3.0) &&
        _microIsPass(r1 + dr * (2.0 / 3.0), c1 + dc * (2.0 / 3.0));
  }

  // Detects when two bodies are around a single open 90-degree L-corner
  // within physical corner-collision / imminent T-bone range (< 2.55 blocks)
  // so MPC never adds the +4.0 parallel wall bonus to an actual corner hit,
  // without triggering false evades for ghosts 3+ blocks away around a bend.
  bool _microAroundCornerOpen(double r1, double c1, double r2, double c2) {
    final double dr = r2 - r1;
    final double dc = _microWrappedDc(c2 - c1);
    if (dr * dr + dc * dc >= 2.55 * 2.55) {
      return false;
    }
    final int rows = _rows;
    final int cols = _cols;
    final int maxR = rows - 1;
    int r1i = r1.round();
    if (r1i < 0) {
      r1i = 0;
    } else if (r1i > maxR) {
      r1i = maxR;
    }
    int r2i = r2.round();
    if (r2i < 0) {
      r2i = 0;
    } else if (r2i > maxR) {
      r2i = maxR;
    }
    int c1i = c1.round() % cols;
    if (c1i < 0) c1i += cols;
    int c2i = c2.round() % cols;
    if (c2i < 0) c2i += cols;

    final Uint8List passFlat = _passableFlat;
    if (passFlat[r1i * cols + c2i] != 0) {
      final int dci1 = _microWrappedDc((c2i - c1i).toDouble()).round();
      int mc1 = (c1i + (dci1 ~/ 2)) % cols;
      if (mc1 < 0) mc1 += cols;
      if (passFlat[r1i * cols + mc1] != 0) {
        final int mr2 = (r2i + r1i) ~/ 2;
        if (passFlat[mr2 * cols + c2i] != 0) {
          return true;
        }
      }
    }
    if (passFlat[r2i * cols + c1i] != 0) {
      final int mr1 = (r1i + r2i) ~/ 2;
      if (passFlat[mr1 * cols + c1i] != 0) {
        final int dci2 = _microWrappedDc((c1i - c2i).toDouble()).round();
        int mc2 = (c2i + (dci2 ~/ 2)) % cols;
        if (mc2 < 0) mc2 += cols;
        if (passFlat[r2i * cols + mc2] != 0) {
          return true;
        }
      }
    }
    return false;
  }

  // Full straight-ray passability check along a corridor so the speed-brake
  // penalty never fires for ghosts sitting behind solid walls.
  bool _microRayClear(double r0, double c0, double r1, double c1) {
    final double dr = r1 - r0;
    final double dc = _microWrappedDc(c1 - c0);
    final double absDr = dr < 0 ? -dr : dr;
    final double absDc = dc < 0 ? -dc : dc;
    final int ceilMax = (absDr > absDc ? absDr : absDc).ceil();
    final int steps = ceilMax > 2 ? ceilMax : 2;
    final double invSteps = 1.0 / steps;
    for (int k = 1; k < steps; k++) {
      final double t = k * invSteps;
      if (!_microIsPass(r0 + dr * t, c0 + dc * t)) {
        return false;
      }
    }
    return true;
  }

  int _microDrainDcAt(int r, int c, bool down) {
    final int rows = _rows;
    final int cols = _cols;
    if (rows == 0 || cols == 0) return 99;
    int cc = c % cols;
    if (cc < 0) cc += cols;
    int rr = r;
    if (rr < 0) {
      rr = 0;
    } else if (rr >= rows) {
      rr = rows - 1;
    }
    final Uint8List passFlat = _passableFlat;
    final Int32List table = down ? _downDrainDcFlat : _upDrainDcFlat;
    final int idx = rr * cols + cc;
    if (passFlat[idx] != 0) return table[idx];
    if (rr > 0 && passFlat[idx - cols] != 0) return table[idx - cols];
    if (rr + 1 < rows && passFlat[idx + cols] != 0) return table[idx + cols];
    return 99;
  }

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
        if (_microIsPass(nextPr, pc)) {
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
              _microIsPass(nextPr, altC.toDouble())) {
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
        if (_microIsPass(pr, nextPc)) {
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
        if (_microIsPass(pr, nextPc)) {
          pc = nextPc;
          if (stepWrapped) {
            wrappedPortal = true;
          }
        } else if (isHoming && absPvx > 2.0) {
          final int nearR = pr.round();
          final int altR = pr < nearR ? nearR - 1 : nearR + 1;
          final double drAlt = pr - altR;
          if ((drAlt < 0 ? -drAlt : drAlt) <= 0.62 &&
              _microIsPass(altR.toDouble(), nextPc)) {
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
        if (_microIsPass(nextPr, pc)) {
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
            if (_microIsPass(nextGr, curGc)) {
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
            if (_microIsPass(curGr, nextGc)) {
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
            if (_microIsPass(curGr, nextGc)) {
              curGc = nextGc;
            } else {
              vxI = 0;
              blockedX = true;
            }
            final double nextGr = curGr + vyI * simDt;
            if (_microIsPass(nextGr, curGc)) {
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
        final double dc = _microWrappedDcAt(pc - gci, pr, gri);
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
          final double midDc = _microWrappedDcAt(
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
          final double initDc = _microWrappedDcAt(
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
            _microSegmentOpen(pr, pc, gri, gci) ||
            (isHoming &&
                (sep < 2.0 || _microAroundCornerOpen(pr, pc, gri, gci)));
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
          if (sep < 5.0 && !_microSegmentOpen(pr, pc, spR, spC)) {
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
      final double dc = _microWrappedDc(gc[i] - pc);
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
      final double dc = _microWrappedDc(gc[i] - pc);
      final double sep2 = dr * dr + dc * dc;
      if (sep2 >= 25.0 && sep2 >= endMinSep * endMinSep) {
        continue;
      }
      double sep = sqrt(sep2);
      if (sep < 5.0 &&
          !_microSegmentOpen(pr, pc, gr[i], gc[i]) &&
          !(isHoming &&
              (sep < 2.0 || _microAroundCornerOpen(pr, pc, gr[i], gc[i])))) {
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
      final double dc = _microWrappedDcAt(gc[i] - pc, gr[i], pr);
      final double dist2 = dr * dr + dc * dc;
      if (dist2 > 0.01 &&
          dist2 < 64.0 &&
          _microIsPass(pr + dr * 0.5, pc + dc * 0.5)) {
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
        final double idc = _microWrappedDc(initC - pacC0);
        if (idr * idr + idc * idc > 196.0) continue;
        final int initDc = _microDrainDcAt(
          initR.round(),
          initC.round(),
          drainDown,
        );
        final int endDc = _microDrainDcAt(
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
        final double gStartDc = _microWrappedDcAt(
          simInitC[i] - lureC,
          initR,
          lureR,
        );
        final double gStartDr = initR - lureR;
        final double gStartDist2 = gStartDr * gStartDr + gStartDc * gStartDc;
        if (gStartDist2 > 144.0) continue;
        final double gStartDist = sqrt(gStartDist2);
        final double gEndDc = _microWrappedDcAt(gc[i] - lureC, gr[i], lureR);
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
      final double dispC = _microWrappedDcAt(pc - pacC0, pr, pacR0);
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
      final double dispC = _microWrappedDc(pc - pacC0);
      final double netDisp = sqrt(dispR * dispR + dispC * dispC);
      if (netDisp < 2.2) {
        score -= (2.2 - netDisp) * 35.0;
      } else if (minSep >= 2.3) {
        final double extraDisp = netDisp - 2.2;
        score += (extraDisp < 6.0 ? extraDisp : 6.0) * 4.0;
      }
      if (ctx.hasImminentSpawn) {
        final double idr = pr - ctx.imminentSpawnR;
        final double idc = _microWrappedDc(pc - ctx.imminentSpawnC);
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
          final double d1c = _microWrappedDc(midPc - pC);
          if (d1r * d1r + d1c * d1c <= 1.69) {
            pelletsSwept++;
            if (pelletsSwept >= 2) break;
            continue;
          }
          final double d2r = pr - pR;
          final double d2c = _microWrappedDc(pc - pC);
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
            if (isHoming && !_microRayClear(pr, pc, gr[i], gc[i])) {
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

  /// Short-horizon shared-gravity forward simulation that decides between
  /// SWEEP (follow [seekAngle]) and REPOSITION (evade / herd ghosts below).
  double _chooseMicroAngle({
    required SolverPacman pac,
    required (int, int) waypoint,
    required double seekAngle,
    required bool isSuper,
    required int gSteps,
    required double dt,
    required List<SolverGhost> dangerGhosts,
  }) {
    final double bw = _adapter.blockWidth;
    _lastSeekAngle = seekAngle;
    final bool useFlatFrame =
        _frameCacheActive && identical(dangerGhosts, _frameDangerGhosts);
    final int nD = useFlatFrame ? _fgDangerCount : dangerGhosts.length;
    final int nS = useFlatFrame
        ? _fgSpawnCount
        : _spawningGhostsWithEta().length;

    // Collect closest landed/active ghosts within simulation range directly
    // into flat typed arrays (zero Record/List allocations, stable insertion
    // sort preserving exact tie ordering).
    const double simRangeSq =
        MazeSolver._simGhostRangeBlocks * MazeSolver._simGhostRangeBlocks;
    if (_nearbyIdxBuf.length < nD) {
      _nearbyIdxBuf = Int32List(nD);
      _nearbyDistBuf = Float64List(nD);
    }
    final Int32List nearIdx = _nearbyIdxBuf;
    final Float64List nearDist2 = _nearbyDistBuf;
    int nearCount = 0;
    final double pacWx = pac.position.x;
    final double pacWy = pac.position.y;
    if (useFlatFrame) {
      final Float64List fx = _fgDangerX;
      final Float64List fy = _fgDangerY;
      for (int i = 0; i < nD; i++) {
        final double dx = _microWrappedDc((fx[i] - pacWx) / bw);
        final double dy = (fy[i] - pacWy) / bw;
        final double d2 = dx * dx + dy * dy;
        if (d2 <= simRangeSq) {
          nearIdx[nearCount] = i;
          nearDist2[nearCount] = d2;
          nearCount++;
        }
      }
    } else {
      for (int i = 0; i < nD; i++) {
        final SolverGhost g = dangerGhosts[i];
        final double dx = _microWrappedDc((g.position.x - pacWx) / bw);
        final double dy = (g.position.y - pacWy) / bw;
        final double d2 = dx * dx + dy * dy;
        if (d2 <= simRangeSq) {
          nearIdx[nearCount] = i;
          nearDist2[nearCount] = d2;
          nearCount++;
        }
      }
    }
    // Stable insertion sort by distance squared.
    for (int i = 1; i < nearCount; i++) {
      final int keyIdx = nearIdx[i];
      final double keyD = nearDist2[i];
      int j = i - 1;
      while (j >= 0 && nearDist2[j] > keyD) {
        nearIdx[j + 1] = nearIdx[j];
        nearDist2[j + 1] = nearDist2[j];
        j--;
      }
      nearIdx[j + 1] = keyIdx;
      nearDist2[j + 1] = keyD;
    }

    final int takeDanger = nearCount < MazeSolver._simMaxGhosts
        ? nearCount
        : MazeSolver._simMaxGhosts;
    final int maxPossibleG = takeDanger + nS;
    if (_simInitR.length < maxPossibleG) {
      _simInitR = Float64List(maxPossibleG);
      _simInitC = Float64List(maxPossibleG);
      _simInitVx = Float64List(maxPossibleG);
      _simInitVy = Float64List(maxPossibleG);
      _simLandIn = Float64List(maxPossibleG);
      _simIsSpawning = Uint8List(maxPossibleG);
    }
    if (_simGr.length < maxPossibleG) {
      _simGr = Float64List(maxPossibleG);
      _simGc = Float64List(maxPossibleG);
      _simGvx = Float64List(maxPossibleG);
      _simGvy = Float64List(maxPossibleG);
    }
    final Float64List simInitR = _simInitR;
    final Float64List simInitC = _simInitC;
    final Float64List simInitVx = _simInitVx;
    final Float64List simInitVy = _simInitVy;
    final Float64List simLandIn = _simLandIn;
    final Uint8List simIsSpawning = _simIsSpawning;

    int nG = 0;
    if (useFlatFrame) {
      final Float64List fGr = _fgDangerGr;
      final Float64List fGc = _fgDangerGc;
      final Float64List fVx = _fgDangerVx;
      final Float64List fVy = _fgDangerVy;
      for (int k = 0; k < takeDanger; k++) {
        final int idx = nearIdx[k];
        simInitR[nG] = fGr[idx];
        simInitC[nG] = fGc[idx];
        simInitVx[nG] = fVx[idx];
        simInitVy[nG] = fVy[idx];
        simLandIn[nG] = 0.0;
        simIsSpawning[nG] = 0;
        nG++;
      }
      final Float64List sX = _fgSpawnX;
      final Float64List sY = _fgSpawnY;
      final Float64List sGr = _fgSpawnGr;
      final Float64List sGc = _fgSpawnGc;
      final Float64List sLand = _fgSpawnLandIn;
      for (int i = 0; i < nS; i++) {
        final double dx = _microWrappedDc((sX[i] - pacWx) / bw);
        final double dy = (sY[i] - pacWy) / bw;
        if (dx * dx + dy * dy <= simRangeSq) {
          simInitR[nG] = sGr[i];
          simInitC[nG] = sGc[i];
          simInitVx[nG] = 0.0;
          simInitVy[nG] = 0.0;
          simLandIn[nG] = sLand[i];
          simIsSpawning[nG] = 1;
          nG++;
        }
      }
    } else {
      for (int k = 0; k < takeDanger; k++) {
        final SolverGhost g = dangerGhosts[nearIdx[k]];
        final (double gr0, double gc0) = _worldToGridFloat(g.position);
        final Vector2? gv = _ghostVelBlocks[g.id];
        simInitR[nG] = gr0;
        simInitC[nG] = gc0;
        simInitVx[nG] = gv?.x ?? 0.0;
        simInitVy[nG] = gv?.y ?? 0.0;
        simLandIn[nG] = 0.0;
        simIsSpawning[nG] = 0;
        nG++;
      }
      for (final ({Vector2 pos, double landInSec}) spn
          in _spawningGhostsWithEta()) {
        final double dx = _microWrappedDc((spn.pos.x - pacWx) / bw);
        final double dy = (spn.pos.y - pacWy) / bw;
        if (dx * dx + dy * dy <= simRangeSq) {
          final (double sr, double sc) = _worldToGridFloat(spn.pos);
          simInitR[nG] = sr;
          simInitC[nG] = sc;
          simInitVx[nG] = 0.0;
          simInitVy[nG] = 0.0;
          simLandIn[nG] = spn.landInSec;
          simIsSpawning[nG] = 1;
          nG++;
        }
      }
    }

    // On non-homing spawner levels, always avoid the exact fixed ghost spawn
    // point (even in the final 6 pellets, never roll directly over it).
    final int remPelletsMicro = _adapter.pelletsRemaining;
    final bool isHoming = _adapter.homingGhosts;
    final bool multipleSpawning = _adapter.multipleSpawningGhosts;
    final bool useScriptedOpening = _adapter.useScriptedOpening;
    final bool hasSpawnHazard = multipleSpawning && !isHoming;
    double spawnHazardR = 0.0;
    double spawnHazardC = 0.0;
    if (hasSpawnHazard) {
      final (double sr, double sc) = _worldToGridFloat(_adapter.ghostStart);
      spawnHazardR = sr;
      spawnHazardC = sc;
    }

    final double halfColsOff = _adapter.layoutCols * 0.5 - 1.0;
    final double halfRowsOff = _adapter.layoutRows * 0.5 - 1.0;
    final double pacR0 = pacWy / bw + halfRowsOff;
    final double pacC0 = pacWx / bw + halfColsOff;

    // Bulletproof Cage-Pocket State Machine (fixed-spawner levels).
    if (useScriptedOpening && hasSpawnHazard && gSteps >= 3) {
      final double spR = spawnHazardR;
      final double spC = spawnHazardC;
      final bool inPocketRows = pacR0 >= spR - 3.6 && pacR0 <= spR - 1.4;
      final bool inLeftPocket =
          inPocketRows && pacC0 >= spC - 4.25 && pacC0 <= spC - 1.2;
      final bool inRightPocket =
          inPocketRows && pacC0 >= spC + 1.2 && pacC0 <= spC + 4.25;
      if (inLeftPocket || inRightPocket) {
        final int spRi = spR.round();
        final int spCi = spC.round();
        bool ghostInSamePocket = false;
        for (int i = 0; i < nG; i++) {
          if (simIsSpawning[i] != 0) continue;
          final double gr = simInitR[i];
          if (gr >= spR - 4.2 && gr <= spR - 0.4) {
            final double gc = simInitC[i];
            if (inLeftPocket && gc >= spC - 5.2 && gc <= spC - 0.8) {
              ghostInSamePocket = true;
              break;
            }
            if (inRightPocket && gc >= spC + 0.8 && gc <= spC + 5.2) {
              ghostInSamePocket = true;
              break;
            }
          }
        }
        bool hasSidePellet = false;
        if (!ghostInSamePocket) {
          _ensurePelletCache();
          final int pelN = _pelCount;
          final Int32List pelR = _pelRow;
          final Int32List pelC = _pelCol;
          for (int i = 0; i < pelN; i++) {
            final int r = pelR[i];
            if (r >= spRi - 4 && r <= spRi - 1) {
              final int c = pelC[i];
              if (inLeftPocket && c >= spCi - 5 && c <= spCi - 2) {
                hasSidePellet = true;
                break;
              }
              if (inRightPocket && c >= spCi + 1 && c <= spCi + 4) {
                hasSidePellet = true;
                break;
              }
            }
          }
        }

        final double targetAngle;
        int rotDir = 0;
        if (hasSidePellet) {
          if (inLeftPocket) {
            final bool overPit = pacC0 >= spC - 2.7;
            targetAngle = overPit
                ? (-102.0 * pi / 180.0)
                : (-72.0 * pi / 180.0);
          } else {
            final bool overPit = pacC0 <= spC + 2.7;
            targetAngle = overPit ? (102.0 * pi / 180.0) : (72.0 * pi / 180.0);
          }
        } else {
          if (inLeftPocket) {
            final bool nearPit = pacC0 >= spC - 2.8;
            targetAngle = nearPit ? (102.0 * pi / 180.0) : (68.0 * pi / 180.0);
            if (nearPit) {
              if (_currentAngle < 0 && targetAngle > 0) {
                rotDir = -1;
              } else if (_currentAngle > 0 && targetAngle < 0) {
                rotDir = 1;
              }
            }
          } else {
            final bool nearPit = pacC0 <= spC + 2.8;
            targetAngle = nearPit
                ? (-102.0 * pi / 180.0)
                : (-68.0 * pi / 180.0);
            if (nearPit) {
              if (_currentAngle < 0 && targetAngle > 0) {
                rotDir = -1;
              } else if (_currentAngle > 0 && targetAngle < 0) {
                rotDir = 1;
              }
            }
          }
        }

        _mode = _SolverMode.sweep;
        _preferredRotDir = rotDir;
        _lastMicroReason = hasSidePellet ? 'cageGrab' : 'cageExit';
        _lastEmergencyEvade = false;
        _lastHighGroundActive = false;
        _lastFlushActive = false;
        _lastLCornerAnchor = false;
        return targetAngle;
      }
    }

    // Fast path: no nearby landed ghosts -> sweep pellets directly.
    if (nG == 0 && !hasSpawnHazard) {
      _lastPredMinSep = 99.9;
      _lastMpcStage2Angle = null;
      _lastFlushActive = false;
      _lastHighGroundActive = false;
      _lastLCornerAnchor = false;
      _lastEmergencyEvade = false;
      _evadeCommitRemaining = 0;
      _preferredRotDir = 0;
      _lastMicroReason = 'clear';
      _repositionElapsed = 0;
      _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
      return seekAngle;
    }

    final double wpR = waypoint.$1.toDouble();
    final double wpC = waypoint.$2.toDouble();
    final double hungerSecMicro = _elapsedSec - _lastPelletEatSec;
    final bool lureWindow =
        !(isHoming && multipleSpawning) &&
        hungerSecMicro >= 6.0 &&
        remPelletsMicro <= 8 &&
        (hungerSecMicro % 5.0) < 2.4 &&
        nG > 0;
    double lureR = wpR;
    double lureC = wpC;
    if (lureWindow && _lockedBlockCells.isNotEmpty) {
      double bestTipDist = -1;
      for (final (int br, int bc) in _lockedBlockCells) {
        final double dR = br - pacR0;
        final double dC = _microWrappedDcAt(bc - pacC0, br.toDouble(), pacR0);
        final double d = dR * dR + dC * dC;
        if (d > bestTipDist) {
          bestTipDist = d;
          lureR = br.toDouble();
          lureC = bc.toDouble();
        }
      }
    }
    bool ghostNearLureTarget = false;
    if (lureWindow) {
      for (int i = 0; i < nG; i++) {
        if (simIsSpawning[i] != 0) continue;
        final double dr = simInitR[i] - lureR;
        final double dc = _microWrappedDcAt(
          simInitC[i] - lureC,
          simInitR[i],
          lureR,
        );
        if (dr * dr + dc * dc <= 6.5 * 6.5) {
          ghostNearLureTarget = true;
          break;
        }
      }
    }
    final bool lureActive = lureWindow && ghostNearLureTarget;

    // Initial spread of nearby ghosts (for active herding/clumping reward).
    double initSpread = 0;
    if (nG >= 2) {
      double meanR = 0;
      double meanC = 0;
      for (int i = 0; i < nG; i++) {
        meanR += simInitR[i];
        meanC += simInitC[i];
      }
      meanR /= nG;
      meanC /= nG;
      for (int i = 0; i < nG; i++) {
        final double dr = simInitR[i] - meanR;
        final double dc = simInitC[i] - meanC;
        initSpread += sqrt(dr * dr + dc * dc);
      }
      initSpread /= nG;
    }

    final double simGrav = _simGravityBlocks;
    final bool homingDrainDown =
        isHoming && _lastMacroPhase != 'bot' && pacR0 <= 11.0;
    final bool homingDrainUp =
        isHoming && _lastMacroPhase == 'bot' && pacR0 >= 17.5;
    final bool homingCanFunnel = homingDrainDown || homingDrainUp;
    final double splitRow = _rows * 0.5;
    final bool pacInTopHalf = pacR0 < splitRow;

    if (_belowGhostR.length < nD) {
      _belowGhostR = Float64List(nD);
      _belowGhostC = Float64List(nD);
    }
    int belowCount = 0;
    if (useFlatFrame) {
      final Float64List fGr = _fgDangerGr;
      final Float64List fGc = _fgDangerGc;
      if (isHoming) {
        for (int i = 0; i < nD; i++) {
          final double gr0 = fGr[i];
          if ((gr0 < splitRow) == pacInTopHalf) {
            _belowGhostR[belowCount] = gr0;
            _belowGhostC[belowCount] = fGc[i];
            belowCount++;
          }
        }
        if (belowCount == 0) {
          for (int i = 0; i < nD; i++) {
            _belowGhostR[i] = fGr[i];
            _belowGhostC[i] = fGc[i];
          }
          belowCount = nD;
        }
      } else {
        for (int i = 0; i < nD; i++) {
          _belowGhostR[i] = fGr[i];
          _belowGhostC[i] = fGc[i];
        }
        belowCount = nD;
      }
    } else {
      if (isHoming) {
        for (int i = 0; i < nD; i++) {
          final (double gr0, double gc0) = _worldToGridFloat(
            dangerGhosts[i].position,
          );
          if ((gr0 < splitRow) == pacInTopHalf) {
            _belowGhostR[belowCount] = gr0;
            _belowGhostC[belowCount] = gc0;
            belowCount++;
          }
        }
        if (belowCount == 0) {
          for (int i = 0; i < nD; i++) {
            final (double gr0, double gc0) = _worldToGridFloat(
              dangerGhosts[i].position,
            );
            _belowGhostR[i] = gr0;
            _belowGhostC[i] = gc0;
          }
          belowCount = nD;
        }
      } else {
        for (int i = 0; i < nD; i++) {
          final (double gr0, double gc0) = _worldToGridFloat(
            dangerGhosts[i].position,
          );
          _belowGhostR[i] = gr0;
          _belowGhostC[i] = gc0;
        }
        belowCount = nD;
      }
    }

    int nearbyPelletCount = 0;
    if (isHoming) {
      _ensurePelletCache();
      final int pelN = _pelCount;
      if (_nearbyPelletR.length < pelN) {
        _nearbyPelletR = Float64List(pelN);
        _nearbyPelletC = Float64List(pelN);
      }
      final Float64List pelGR = _pelGridR;
      final Float64List pelGC = _pelGridC;
      for (int i = 0; i < pelN; i++) {
        final double prP = pelGR[i];
        final double dr = prP - pacR0;
        if (dr > 10.0 || dr < -10.0) continue;
        final double pcP = pelGC[i];
        final double dc = _microWrappedDc(pcP - pacC0);
        if (dr * dr + dc * dc <= 100.0) {
          _nearbyPelletR[nearbyPelletCount] = prP;
          _nearbyPelletC[nearbyPelletCount] = pcP;
          nearbyPelletCount++;
        }
      }
    }

    final int spawnTimerLen = _adapter.ghostSpawnTimerLength;
    bool hasImminentSpawn = false;
    double imminentSpawnR = 0.0;
    double imminentSpawnC = 0.0;
    if (isHoming &&
        multipleSpawning &&
        spawnTimerLen > 0 &&
        _timeToNextHomingSpawnSec <= 0.60) {
      double tSpawn = _timeToNextHomingSpawnSec;
      if (tSpawn < 0.0) {
        tSpawn = 0.0;
      } else if (tSpawn > 0.60) {
        tSpawn = 0.60;
      }
      double predR = pacR0 + _pacVelBlocks.y * tSpawn;
      final double maxPr = _rows - 1.5;
      if (predR < 0.5) {
        predR = 0.5;
      } else if (predR > maxPr) {
        predR = maxPr;
      }
      double predC = pacC0 + _pacVelBlocks.x * tSpawn;
      if (predC < 0) {
        predC += _cols;
      } else if (predC >= _cols) {
        predC -= _cols;
      }
      hasImminentSpawn = true;
      imminentSpawnR = predR;
      imminentSpawnC = predC;
    }

    bool spawningNearPac = false;
    for (int i = 0; i < nG; i++) {
      if (simIsSpawning[i] != 0 && simLandIn[i] <= 0.80) {
        final double sdr = simInitR[i] - pacR0;
        final double sdc = _microWrappedDc(simInitC[i] - pacC0);
        if (sdr * sdr + sdc * sdc <= 4.2 * 4.2) {
          spawningNearPac = true;
          break;
        }
      }
    }

    // Precompute initial-corridor fast-approach threat once per tick.
    double initAheadThreat = 0.0;
    double initVux0 = 0.0;
    double initVuy0 = 0.0;
    if (isHoming && _lastSpeedBlocksPerSec > 7.0 && nG > 0) {
      initVux0 = _pacVelBlocks.x / _lastSpeedBlocksPerSec;
      initVuy0 = _pacVelBlocks.y / _lastSpeedBlocksPerSec;
      double initLookahead = _lastSpeedBlocksPerSec * 0.90 + 2.5;
      if (initLookahead < 8.0) {
        initLookahead = 8.0;
      } else if (initLookahead > 16.0) {
        initLookahead = 16.0;
      }
      for (int i = 0; i < nG; i++) {
        if (simIsSpawning[i] != 0) continue;
        final double dc = _microWrappedDc(simInitC[i] - pacC0);
        final double dr = simInitR[i] - pacR0;
        final double along = dc * initVux0 + dr * initVuy0;
        if (along > 0.5 && along <= initLookahead) {
          final double perpRaw = dc * (-initVuy0) + dr * initVux0;
          if ((perpRaw < 0 ? -perpRaw : perpRaw) <= 1.35 &&
              _microRayClear(pacR0, pacC0, simInitR[i], simInitC[i])) {
            double urgency = (initLookahead - along) / initLookahead;
            if (urgency < 0.25) {
              urgency = 0.25;
            } else if (urgency > 1.0) {
              urgency = 1.0;
            }
            initAheadThreat += (_lastSpeedBlocksPerSec - 6.5) * 20.0 * urgency;
          }
        }
      }
    }

    // Populate reusable tick context for `_evalRollout`.
    _microCtx
      ..pacR0 = pacR0
      ..pacC0 = pacC0
      ..wpR = wpR
      ..wpC = wpC
      ..seekAngle = seekAngle
      ..seekGxUnit = -sin(seekAngle)
      ..seekGyUnit = cos(seekAngle)
      ..simGrav = simGrav
      ..splitRow = splitRow
      ..nG = nG
      ..belowCount = belowCount
      ..nearbyPelletCount = nearbyPelletCount
      ..gSteps = gSteps
      ..remPelletsMicro = remPelletsMicro
      ..dangerGhostCount = nD
      ..hungerSecMicro = hungerSecMicro
      ..initSpread = initSpread
      ..lureActive = lureActive
      ..lureR = lureR
      ..lureC = lureC
      ..homingDrainDown = homingDrainDown
      ..homingDrainUp = homingDrainUp
      ..homingCanFunnel = homingCanFunnel
      ..hasSpawnHazard = hasSpawnHazard
      ..spawnHazardR = spawnHazardR
      ..spawnHazardC = spawnHazardC
      ..hasImminentSpawn = hasImminentSpawn
      ..imminentSpawnR = imminentSpawnR
      ..imminentSpawnC = imminentSpawnC
      ..spawningNearPac = spawningNearPac
      ..initAheadThreat = initAheadThreat
      ..initVux0 = initVux0
      ..initVuy0 = initVuy0
      ..isHoming = isHoming
      ..hasPortal = _hasPortal
      ..useScriptedOpening = useScriptedOpening
      ..multipleSpawningGhosts = multipleSpawning
      ..ghostSpawnTimerLength = spawnTimerLen;

    final bool collectDebug = !MazeSolver.profilingEnabled;
    final Object? nearestSimGhostId = (collectDebug && nearCount > 0)
        ? dangerGhosts[nearIdx[0]].id
        : null;
    void recordPred(double pR, double pC, double gR, double gC) {
      if (!collectDebug) return;
      _predHistory.addLast((
        targetT: _elapsedSec + MazeSolver._simDt * 3.0,
        predPacR: pR,
        predPacC: pC,
        ghostId: nearestSimGhostId,
        predGhostR: gR,
        predGhostC: gC,
      ));
      while (_predHistory.length > 25) {
        _predHistory.removeFirst();
      }
    }

    String fmtCand(
      String label,
      double ang,
      int rd,
      double sc,
      double s,
      double e,
      double saf,
      double hi,
      double fl,
      double blk,
    ) {
      final int deg = (smallAngle(ang) * 180 / pi).round();
      final String rdStr = rd < 0 ? 'CW' : (rd > 0 ? 'CCW' : '-');
      return '$label:$deg($rdStr)'
          '=${sc.round()}(s${s.toStringAsFixed(1)},e${e.toStringAsFixed(1)}'
          ',sf${saf.round()},hi${hi.round()},fl${fl.round()},bk${blk.round()})';
    }

    final double hungerSec = hungerSecMicro;
    final bool hungry = hungerSec >= 2.5;
    if (_evadeCommitRemaining > 0) {
      final double rem = _evadeCommitRemaining - dt;
      _evadeCommitRemaining = rem > 0.0 ? rem : 0.0;
    }

    // Evaluate seekAngle first (candIdx == 0); only fill the remaining
    // candidate angles into `_candAnglesBuf` if we actually enter full MPC.
    final Float64List candAngles = _candAnglesBuf;
    candAngles[0] = smallAngle(seekAngle);
    int candCount = 1;

    double bestAngle = seekAngle;
    int bestRotDir = 0;
    double? bestStage2Angle;
    double bestScore = -1e12;
    double bestMinSep = 99.9;
    double bestEndMinSep = 99.9;
    double bestSaf = 0;
    double bestHi = 0;
    double bestFl = 0;
    double bestBlk = 0;
    double bestPredPacR = pacR0;
    double bestPredPacC = pacC0;
    double bestPredGhostR = 0;
    double bestPredGhostC = 0;
    bool bestTacticalLCorner = false;
    int bestEndExits = 2;
    String seekSummary = '';
    final List<(double, double, int)> stage1Scored = <(double, double, int)>[];

    for (int candIdx = 0; candIdx < candCount; candIdx++) {
      final double candAngle = candAngles[candIdx];
      int candRotDir = 0;
      _evalRollout(candAngle, candAngle, _rollMain);
      _RolloutOut r = _rollMain;

      // Arc-direction evaluation: for large turns (> 80 deg), test both
      // CW (-1) and CCW (+1) rotation arcs and keep the safer swing direction.
      if ((candIdx > 0 || (gSteps <= 6 && (!isHoming || r.minSep < 3.2))) &&
          smallAngle(candAngle - _currentAngle).abs() > 1.4) {
        _evalRollout(candAngle, candAngle, _rollCw, rotDir: -1);
        _evalRollout(candAngle, candAngle, _rollCcw, rotDir: 1);
        if (_rollCw.score >= _rollCcw.score && _rollCw.score > r.score) {
          r = _rollCw;
          candRotDir = -1;
        } else if (_rollCcw.score > _rollCw.score && _rollCcw.score > r.score) {
          r = _rollCcw;
          candRotDir = 1;
        }
      }

      // --- Two-Mode Transition Logic (SWEEP vs REPOSITION) ---
      if (candIdx == 0) {
        _lastGhostSteps = gSteps;
        _lastSeekMinSep = r.minSep;
        _lastNextBelowPct = (r.nextSeekBelowRatio * 100).round();
        if (collectDebug) {
          seekSummary = fmtCand(
            'S',
            seekAngle,
            candRotDir,
            r.score,
            r.minSep,
            r.endMinSep,
            r.safScore,
            r.hiScore,
            r.flowScore,
            r.blkScore,
          );
        }
        final int remCount = remPelletsMicro;
        final bool endgame = remCount <= 10;
        final bool currentlyRepositioning = _mode == _SolverMode.reposition;
        final bool spawningAlreadyCleared =
            r.minSepFromSpawning &&
            (isHoming
                ? (gSteps >= 4 &&
                      r.minSep >= 1.5 &&
                      r.endMinSep >= 3.2 &&
                      r.endMinSep > r.minSep + 0.5)
                : (r.minSep >= 1.5 && r.endMinSep >= 2.8));
        _lastSpawnCleared = spawningAlreadyCleared;
        if (!currentlyRepositioning) {
          _sweepElapsed += dt;
          final double speedMargin = _lastSpeedBlocksPerSec * 0.22;
          final double spOver5 = _lastSpeedBlocksPerSec - 5.0;
          final double closeThresh = gSteps >= 7
              ? (1.5 + (spOver5 > 0.0 ? spOver5 : 0.0) * 0.20)
              : (2.6 + speedMargin);
          final bool dangerClose =
              !spawningAlreadyCleared &&
              (gSteps <= 4 || r.minSep < closeThresh);
          final bool ghostsAboveDanger =
              !endgame &&
              !hungry &&
              !isHoming &&
              _sweepElapsed >= MazeSolver._minSweepBeforeAboveTriggerSec &&
              (gSteps <= 4 || (gSteps <= 5 && nD >= 3)) &&
              r.combinedBelowRatio < 0.5 &&
              r.minSep < (3.4 + speedMargin);
          final bool flushNeeded =
              _lastMacroPhase != 'open' &&
              !endgame &&
              !hungry &&
              !isHoming &&
              nD >= 12 &&
              _sweepElapsed >= 1.5 &&
              gSteps <= 7 &&
              r.nextSeekBelowRatio < 0.35 &&
              r.minSep < 5.0;
          if (!dangerClose &&
              !ghostsAboveDanger &&
              !flushNeeded &&
              !lureActive) {
            _lastPredMinSep = r.minSep;
            _lastMpcStage2Angle = null;
            _lastMpcDebug = '';
            _lastFlushActive = false;
            _lastHighGroundActive = false;
            _lastLCornerAnchor = false;
            _lastEmergencyEvade = false;
            _lastEscapeExits = r.endExits;
            _evadeCommitRemaining = 0;
            _preferredRotDir = candRotDir;
            _lastMicroReason = 'sweep';
            _repositionElapsed = 0;
            _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
            recordPred(r.predPacR, r.predPacC, r.predGhostR, r.predGhostC);
            if (MazeSolver.profilingEnabled) _profSweepTicks++;
            return seekAngle;
          }
          final bool fromStuck = _mode == _SolverMode.stuck;
          _mode = _SolverMode.reposition;
          _lastFlushActive = (flushNeeded || lureActive) && !dangerClose;
          _lastHighGroundActive =
              !dangerClose && (ghostsAboveDanger || flushNeeded);
          _lastEmergencyEvade = dangerClose && r.minSep < 2.2;
          _lastMicroReason = dangerClose
              ? (r.minSepFromSpawning ? 'spn' : 'close')
              : (lureActive ? 'lure' : (flushNeeded ? 'flush' : 'above'));
          if (!fromStuck) {
            _repositionElapsed = 0;
          }
          _sweepElapsed = 0;
        } else {
          _repositionElapsed += dt;
          final bool clearlySafe =
              spawningAlreadyCleared ||
              (isHoming &&
                  remCount <= 2 &&
                  r.minSep >= 2.3 &&
                  r.endMinSep >= 3.0) ||
              (endgame
                  ? (r.minSep >= 3.4 && gSteps >= 5)
                  : (_lastMacroPhase == 'open'
                        ? (r.minSep >= 3.2 && gSteps >= 5)
                        : (r.minSep >= 3.8 && gSteps >= 5)));
          final bool safeBelow =
              r.minSep >= 3.8 && gSteps >= 5 && r.combinedBelowRatio >= 0.55;
          final double maxRepoSec = isHoming
              ? (hungry ? 0.35 : 0.50)
              : (hungry ? 0.7 : MazeSolver._maxRepositionSec);
          final bool timedOutSafely =
              _repositionElapsed >= maxRepoSec &&
              (isHoming
                  ? (r.minSep >= 2.6 && gSteps >= 4)
                  : (r.minSep >= 2.2 ||
                        (r.minSep >= 1.8 && r.endMinSep >= 2.4)));
          if (!lureActive && (clearlySafe || safeBelow || timedOutSafely)) {
            _lastPredMinSep = r.minSep;
            _lastMpcStage2Angle = null;
            _lastMpcDebug = '';
            _lastFlushActive = false;
            _lastHighGroundActive = false;
            _lastLCornerAnchor = false;
            _lastEmergencyEvade = false;
            _lastEscapeExits = r.endExits;
            _evadeCommitRemaining = 0;
            _preferredRotDir = candRotDir;
            _lastMicroReason = timedOutSafely ? 'timeout' : 'exit';
            _repositionElapsed = 0;
            _sweepElapsed = 0;
            _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
            recordPred(r.predPacR, r.predPacC, r.predGhostR, r.predGhostC);
            if (MazeSolver.profilingEnabled) _profSweepTicks++;
            return seekAngle;
          }
          _lastEmergencyEvade = r.minSep < 2.2;
          _lastMicroReason = lureActive
              ? 'lure'
              : (r.minSepFromSpawning ? 'hold_spn' : 'hold');

          if (_evadeCommitRemaining > 0 && !lureActive) {
            final _RolloutOut cRoll = identical(r, _rollMain)
                ? _rollCw
                : _rollMain;
            _evalRollout(
              _evadeCommitAngle,
              _evadeCommitAngle,
              cRoll,
              rotDir: _preferredRotDir,
            );
            final bool breakingStall = _stationarySec >= 1.5;
            final bool stillRotatingToCommit =
                cos(smallAngle(_evadeCommitAngle - _currentAngle)) < 0.866;
            final bool stalledNearGhost =
                !breakingStall &&
                (isHoming
                    ? ((_lastSpeedBlocksPerSec < 1.2 && cRoll.minSep < 5.5) ||
                          (_lastSpeedBlocksPerSec < 1.5 &&
                              cRoll.stage1BlockedSteps >= 1))
                    : (_lastSpeedBlocksPerSec < 1.5 && cRoll.minSep < 3.0));
            final bool commitStillValid = breakingStall
                ? (stillRotatingToCommit && cRoll.minSep >= 1.5)
                : (cRoll.minSep >= 2.4 &&
                      cRoll.endMinSep >= 3.0 &&
                      cRoll.stage1BlockedSteps < 2 &&
                      !stalledNearGhost);
            if (commitStillValid) {
              _lastPredMinSep = cRoll.minSep;
              _lastLCornerAnchor = cRoll.tacticalLCorner;
              _lastEscapeExits = cRoll.endExits;
              _lastMicroReason = 'commit';
              if (collectDebug) {
                _lastMpcDebug =
                    '${fmtCand('C', _evadeCommitAngle, _preferredRotDir, cRoll.score, cRoll.minSep, cRoll.endMinSep, cRoll.safScore, cRoll.hiScore, cRoll.flowScore, cRoll.blkScore)}|$seekSummary';
              }
              recordPred(
                cRoll.predPacR,
                cRoll.predPacC,
                cRoll.predGhostR,
                cRoll.predGhostC,
              );
              if (MazeSolver.profilingEnabled) _profCommitTicks++;
              return _evadeCommitAngle;
            }
          }
        }

        // Entering full MPC: populate the remaining 11-12 candidate angles.
        for (int k = 1; k < _candOffsets.length; k++) {
          candAngles[candCount++] = smallAngle(seekAngle + _candOffsets[k]);
        }
        if (_lastSpeedBlocksPerSec > 6.0) {
          candAngles[candCount++] = smallAngle(
            atan2(_pacVelBlocks.x, -_pacVelBlocks.y),
          );
        }
      }

      stage1Scored.add((r.score, candAngle, candRotDir));
      if (r.score > bestScore) {
        bestScore = r.score;
        bestAngle = candAngle;
        bestRotDir = candRotDir;
        bestStage2Angle = null;
        bestMinSep = r.minSep;
        bestEndMinSep = r.endMinSep;
        bestSaf = r.safScore;
        bestHi = r.hiScore;
        bestFl = r.flowScore;
        bestBlk = r.blkScore;
        bestPredPacR = r.predPacR;
        bestPredPacC = r.predPacC;
        bestPredGhostR = r.predGhostR;
        bestPredGhostC = r.predGhostC;
        bestTacticalLCorner = r.tacticalLCorner;
        bestEndExits = r.endExits;
      }
    }

    // Two-stage MPC branching: take the top 3 first-half angles and test
    // perpendicular follow-up turns (+/-90 deg) in the second half.
    stage1Scored.sort(
      ((double, double, int) a, (double, double, int) b) =>
          b.$1.compareTo(a.$1),
    );
    final int branchCount = stage1Scored.length < 3 ? stage1Scored.length : 3;
    for (int i = 0; i < branchCount; i++) {
      final double a1 = stage1Scored[i].$2;
      final int dir1 = stage1Scored[i].$3;
      for (final double delta in const <double>[pi / 2, -pi / 2]) {
        final double a2 = smallAngle(a1 + delta);
        final _RolloutOut r2 = _rollMain;
        _evalRollout(a1, a2, r2, rotDir: dir1);
        if (r2.score > bestScore) {
          bestScore = r2.score;
          bestAngle = a1;
          bestRotDir = dir1;
          bestStage2Angle = a2;
          bestMinSep = r2.minSep;
          bestEndMinSep = r2.endMinSep;
          bestSaf = r2.safScore;
          bestHi = r2.hiScore;
          bestFl = r2.flowScore;
          bestBlk = r2.blkScore;
          bestPredPacR = r2.predPacR;
          bestPredPacC = r2.predPacC;
          bestPredGhostR = r2.predGhostR;
          bestPredGhostC = r2.predGhostC;
          bestTacticalLCorner = r2.tacticalLCorner;
          bestEndExits = r2.endExits;
        }
      }
    }

    if (isHoming && bestTacticalLCorner) {
      _funnelPauseSec += dt;
      _lastFunnelPos.setFrom(pac.position);
      if (_funnelPauseSec >= 0.35) {
        _funnelCooldownSec = 1.6;
      }
    }

    _lastPredMinSep = bestMinSep;
    _lastMpcStage2Angle = bestStage2Angle;
    if (collectDebug) {
      _lastMpcDebug =
          '${fmtCand('W', bestAngle, bestRotDir, bestScore, bestMinSep, bestEndMinSep, bestSaf, bestHi, bestFl, bestBlk)}|$seekSummary';
    }
    _lastLCornerAnchor = bestTacticalLCorner;
    _lastEscapeExits = bestEndExits;
    _evadeCommitAngle = bestAngle;
    _evadeCommitRemaining =
        (!lureActive && _stationarySec >= 1.5 && _lastSpeedBlocksPerSec < 0.8)
        ? 0.65
        : 0.18;
    _preferredRotDir = bestRotDir;
    _mode = _SolverMode.reposition;
    recordPred(bestPredPacR, bestPredPacC, bestPredGhostR, bestPredGhostC);
    if (MazeSolver.profilingEnabled) _profFullMpcTicks++;
    return bestAngle;
  }
}
