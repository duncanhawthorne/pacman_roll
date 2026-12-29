part of '../maze_solver.dart';

/// Micro strategy: shared-gravity short-horizon MPC forward rollout for
/// SWEEP vs REPOSITION vs EVADE control.
extension _MazeSolverMicro on MazeSolver {
  /// Short-horizon shared-gravity forward simulation that decides between
  /// SWEEP (follow [seekAngle]) and REPOSITION (evade / herd ghosts below).
  double _chooseMicroAngle({
    required Pacman pac,
    required (int, int) waypoint,
    required double seekAngle,
    required bool isSuper,
    required int gSteps,
    required double dt,
    required List<Ghost> dangerGhosts,
  }) {
    final double bw = maze.dimensions.blockWidth;
    _lastSeekAngle = seekAngle;

    // Collect closest landed/active ghosts within simulation range.
    // Flying (spawning) ghosts are tracked with isSpawning=true so the rollout
    // keeps them stationary at their landing cell (they ignore maze gravity
    // until they land).
    final List<({double r, double c, double vx, double vy, bool isSpawning})>
    simGhosts =
        <({double r, double c, double vx, double vy, bool isSpawning})>[];
    final List<(Ghost, double)> nearby = <(Ghost, double)>[];
    for (final Ghost g in dangerGhosts) {
      final double dBlocks = _wrappedDistBlocks(pac.position, g.position, bw);
      if (dBlocks <= MazeSolver._simGhostRangeBlocks) {
        nearby.add((g, dBlocks));
      }
    }
    nearby.sort(((Ghost, double) a, (Ghost, double) b) => a.$2.compareTo(b.$2));
    for (final (Ghost g, _) in nearby.take(MazeSolver._simMaxGhosts)) {
      final (double gr, double gc) = _worldToGridFloat(g.position);
      final Vector2? gv = _ghostVelBlocks[g];
      simGhosts.add((
        r: gr,
        c: gc,
        vx: gv?.x ?? 0,
        vy: gv?.y ?? 0,
        isSpawning: false,
      ));
    }
    // Also treat landing positions of currently flying/spawning ghosts as
    // static hazards in the rollout so Pacman immediately vacates the landing
    // cell instead of assuming gravity will slide the flying ghost away.
    for (final Vector2 spnTarget in _spawningGhostTargets()) {
      final double dBlocks = _wrappedDistBlocks(pac.position, spnTarget, bw);
      if (dBlocks <= MazeSolver._simGhostRangeBlocks) {
        final (double sr, double sc) = _worldToGridFloat(spnTarget);
        simGhosts.add((r: sr, c: sc, vx: 0, vy: 0, isSpawning: true));
      }
    }

    // On non-homing spawner levels, always avoid the exact fixed ghost spawn
    // point (even in the final 6 pellets, never roll directly over it).
    final int remPelletsMicro = world.pellets.children.length;
    final (double, double)? spawnPointHazard =
        (game.level.multipleSpawningGhosts && !game.level.homingGhosts)
        ? _worldToGridFloat(maze.dimensions.ghostStart)
        : null;

    // Bulletproof Cage-Pocket State Machine (fixed-spawner levels):
    // Once inside the left pocket (cols 10.4..13.8) or right pocket
    // (cols 15.2..18.6) directly above the ghost spawner and no ghost is
    // immediately blocking (`gSteps >= 3`):
    //  - GRAB: collect all remaining pellets on this side, hugging the row-7
    //    ceiling (+/-102 deg) whenever approaching/over the open pit so
    //    Pacman cannot drop into the spawner.
    //  - EXIT: once the side is clean, flip OVER THE TOP (through 180 deg UP,
    //    never through 0 deg DOWN) to +/-102 deg while over the pit, then drop
    //    to +/-68 deg (outward + slightly down) over solid floor to keep
    //    ghosts pushed down while reaching the outer shaft (col 10 / col 19).
    if (spawnPointHazard != null && gSteps >= 3) {
      final (double pr0, double pc0) = _worldToGridFloat(pac.position);
      final double spR = spawnPointHazard.$1;
      final double spC = spawnPointHazard.$2;
      final bool inPocketRows = pr0 >= spR - 3.6 && pr0 <= spR - 1.4;
      final bool inLeftPocket =
          inPocketRows && pc0 >= spC - 4.6 && pc0 <= spC - 1.2;
      final bool inRightPocket =
          inPocketRows && pc0 >= spC + 0.2 && pc0 <= spC + 3.6;
      if (inLeftPocket || inRightPocket) {
        final int spRi = spR.round();
        final int spCi = spC.round();
        bool hasSidePellet = false;
        for (final Pellet pel in world.pellets.children.whereType<Pellet>()) {
          final (int r, int c) = _worldToCell(pel.position);
          if (r >= spRi - 4 && r <= spRi - 1) {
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
        int arcThroughUp(double from, double to) {
          if (from < 0 && to > 0) return -1;
          if (from > 0 && to < 0) return 1;
          return 0;
        }

        final double targetAngle;
        int rotDir = 0;
        if (hasSidePellet) {
          // Grab inward toward center wall: slightly down over solid floor,
          // hugging row-7 ceiling (+/-102 deg) over the open pit.
          if (inLeftPocket) {
            final bool overPit = pc0 >= spC - 3.3;
            targetAngle = overPit
                ? (-102.0 * pi / 180.0)
                : (-72.0 * pi / 180.0);
          } else {
            final bool overPit = pc0 <= spC + 2.3;
            targetAngle = overPit ? (102.0 * pi / 180.0) : (72.0 * pi / 180.0);
          }
        } else {
          // Exit outward to col 10 / col 19: hug ceiling over the pit and
          // rotate strictly through 180 deg (UP), then tilt slightly down
          // (+/-68 deg) once back over solid floor.
          if (inLeftPocket) {
            final bool nearPit = pc0 >= spC - 3.4;
            targetAngle = nearPit ? (102.0 * pi / 180.0) : (68.0 * pi / 180.0);
            if (nearPit) {
              rotDir = arcThroughUp(_currentAngle, targetAngle);
            }
          } else {
            final bool nearPit = pc0 <= spC + 2.4;
            targetAngle = nearPit
                ? (-102.0 * pi / 180.0)
                : (-68.0 * pi / 180.0);
            if (nearPit) {
              rotDir = arcThroughUp(_currentAngle, targetAngle);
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
    if (simGhosts.isEmpty && spawnPointHazard == null) {
      _lastPredMinSep = 99.9;
      _lastGhostSpread = 0;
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

    final (double pacR0, double pacC0) = _worldToGridFloat(pac.position);
    final double wpR = waypoint.$1.toDouble();
    final double wpC = waypoint.$2.toDouble();

    // 12 uniform 30-degree candidate angles relative to seekAngle.
    const List<double> offsets = <double>[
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

    final List<double> candidateAngles = <double>[
      for (final double off in offsets) smallAngle(seekAngle + off),
    ];
    // When moving fast, include the exact reverse-momentum braking angle
    // so REPOSITION can apply full counter-thrust against straightaway speed.
    if (_lastSpeedBlocksPerSec > 6.0) {
      candidateAngles.add(smallAngle(atan2(_pacVelBlocks.x, -_pacVelBlocks.y)));
    }

    // Initial spread of nearby ghosts (for active herding/clumping reward).
    double initSpread = 0;
    if (simGhosts.length >= 2) {
      double meanR = 0;
      double meanC = 0;
      for (final ({double r, double c, double vx, double vy, bool isSpawning}) g
          in simGhosts) {
        meanR += g.r;
        meanC += g.c;
      }
      meanR /= simGhosts.length;
      meanC /= simGhosts.length;
      for (final ({double r, double c, double vx, double vy, bool isSpawning}) g
          in simGhosts) {
        initSpread += sqrt(
          (g.r - meanR) * (g.r - meanR) + (g.c - meanC) * (g.c - meanC),
        );
      }
      initSpread /= simGhosts.length;
    }
    _lastGhostSpread = initSpread;

    final double simGrav = _simGravityBlocks;

    // 2-point line-of-sight wall check (1/3 and 2/3 along segment).
    bool segmentOpen(double r1, double c1, double r2, double c2) {
      final double dr = r2 - r1;
      final double dc = _wrappedDc(c2 - c1);
      return _isGridFloatPassable(r1 + dr / 3.0, c1 + dc / 3.0) &&
          _isGridFloatPassable(r1 + dr * (2.0 / 3.0), c1 + dc * (2.0 / 3.0));
    }

    // Evaluates a 1-stage (firstAngle == secondAngle) or 2-stage MPC rollout,
    // optionally constraining stage-1 rotation to CW (-1) or CCW (+1).
    ({
      double score,
      double minSep,
      double endMinSep,
      bool minSepFromSpawning,
      double nextSeekBelowRatio,
      double combinedBelowRatio,
      bool tacticalLCorner,
      int endExits,
      int stage1BlockedSteps,
    })
    evalRollout(double firstAngle, double secondAngle, {int rotDir = 0}) {
      final double off = smallAngle(firstAngle - seekAngle);
      double pr = pacR0;
      double pc = pacC0;
      double pvx = _pacVelBlocks.x;
      double pvy = _pacVelBlocks.y;

      final int nG = simGhosts.length;
      final List<double> gr = List<double>.generate(
        nG,
        (int i) => simGhosts[i].r,
      );
      final List<double> gc = List<double>.generate(
        nG,
        (int i) => simGhosts[i].c,
      );
      final List<double> gvx = List<double>.generate(
        nG,
        (int i) => simGhosts[i].vx,
      );
      final List<double> gvy = List<double>.generate(
        nG,
        (int i) => simGhosts[i].vy,
      );

      double minSep = 99.9;
      bool minSepFromSpawning = false;
      int pinnedGhosts = 0;
      int pacBlockedSteps = 0;
      int stage1BlockedSteps = 0;
      int pacLCornerSteps = 0;
      double simAngle = _currentAngle;
      final int halfSteps = MazeSolver._simSteps ~/ 2;

      for (int s = 0; s < MazeSolver._simSteps; s++) {
        final double targetA = s < halfSteps ? firstAngle : secondAngle;
        final double shortDiff = smallAngle(targetA - simAngle);
        double angDiff = shortDiff;
        if (s < halfSteps && rotDir != 0 && shortDiff.abs() > 0.35) {
          if (rotDir > 0 && angDiff < 0) {
            angDiff += 2 * pi;
          } else if (rotDir < 0 && angDiff > 0) {
            angDiff -= 2 * pi;
          }
        }
        final double angStep = angDiff.clamp(
          -MazeSolver._evadeAngularSpeed * MazeSolver._simDt,
          MazeSolver._evadeAngularSpeed * MazeSolver._simDt,
        );
        simAngle = smallAngle(simAngle + angStep);
        final double stepGx = -sin(simAngle) * simGrav;
        final double stepGy = cos(simAngle) * simGrav;

        pvx = (pvx + stepGx * MazeSolver._simDt).clamp(
          -MazeSolver._simMaxSpeedBlocks,
          MazeSolver._simMaxSpeedBlocks,
        );
        pvy = (pvy + stepGy * MazeSolver._simDt).clamp(
          -MazeSolver._simMaxSpeedBlocks,
          MazeSolver._simMaxSpeedBlocks,
        );
        final double prevPr = pr;
        final double prevPc = pc;
        double nextPc = pc + pvx * MazeSolver._simDt;
        if (nextPc < 0) {
          nextPc += _cols;
        } else if (nextPc >= _cols) {
          nextPc -= _cols;
        }
        bool pacBlockedX = false;
        if (_isGridFloatPassable(pr, nextPc)) {
          pc = nextPc;
        } else {
          pvx = 0;
          pacBlockedX = true;
        }
        final double nextPr = pr + pvy * MazeSolver._simDt;
        bool pacBlockedY = false;
        if (_isGridFloatPassable(nextPr, pc)) {
          pr = nextPr;
        } else {
          pvy = 0;
          pacBlockedY = true;
        }
        if (pacBlockedX && pacBlockedY) {
          pacLCornerSteps++;
        }
        if ((pc - prevPc).abs() + (pr - prevPr).abs() < 0.08) {
          pacBlockedSteps++;
          if (s < halfSteps) {
            stage1BlockedSteps++;
          }
        }

        for (int i = 0; i < nG; i++) {
          if (!simGhosts[i].isSpawning) {
            gvx[i] = (gvx[i] + stepGx * MazeSolver._simDt).clamp(
              -MazeSolver._simMaxSpeedBlocks,
              MazeSolver._simMaxSpeedBlocks,
            );
            gvy[i] = (gvy[i] + stepGy * MazeSolver._simDt).clamp(
              -MazeSolver._simMaxSpeedBlocks,
              MazeSolver._simMaxSpeedBlocks,
            );
            double nextGc = gc[i] + gvx[i] * MazeSolver._simDt;
            if (nextGc < 0) {
              nextGc += _cols;
            } else if (nextGc >= _cols) {
              nextGc -= _cols;
            }
            bool blockedX = false;
            if (_isGridFloatPassable(gr[i], nextGc)) {
              gc[i] = nextGc;
            } else {
              gvx[i] = 0;
              blockedX = true;
            }
            final double nextGr = gr[i] + gvy[i] * MazeSolver._simDt;
            bool blockedY = false;
            if (_isGridFloatPassable(nextGr, gc[i])) {
              gr[i] = nextGr;
            } else {
              gvy[i] = 0;
              blockedY = true;
            }
            if (s == MazeSolver._simSteps - 1 && blockedX && blockedY) {
              pinnedGhosts++;
            }
          }

          final double dr = pr - gr[i];
          final double dc = _wrappedDc(pc - gc[i]);
          double sep = sqrt(dr * dr + dc * dc);
          final bool midOpen = sep >= 6.0 || segmentOpen(pr, pc, gr[i], gc[i]);
          if (sep < 5.0 && !midOpen) {
            sep += 4.0;
          } else if (sep < 6.0 && midOpen) {
            // Corridor-graph danger: a ghost in the same straight open
            // corridor with gravity/velocity pulling it toward Pacman is much
            // more lethal than one around a corner.
            final bool sameCorridor = dr.abs() < 0.85 || dc.abs() < 0.85;
            if (sameCorridor) {
              final double gravToward =
                  (pc - gc[i]) * stepGx + (pr - gr[i]) * stepGy;
              final double velClosing =
                  (gvx[i] - pvx) * dc + (gvy[i] - pvy) * dr;
              if (gravToward > 0 || velClosing > 0.5) {
                final double speedExtra = velClosing > 2.0
                    ? velClosing * 0.12
                    : 0.0;
                sep = max(0.2, sep - (0.75 + speedExtra));
              }
            }
          }
          // For flying/spawning ghosts, only measure minSep on the second half
          // of the rollout (when they are actually about to land). Measuring at
          // s=0 makes every escape angle look equally fatal (minSep=0) when
          // Pacman starts on top of the landing cell.
          if (!simGhosts[i].isSpawning || s >= halfSteps) {
            if (sep < minSep) {
              minSep = sep;
              minSepFromSpawning = simGhosts[i].isSpawning;
            }
          }
        }

        if (spawnPointHazard != null) {
          final double dr = pr - spawnPointHazard.$1;
          final double dc = pc - spawnPointHazard.$2;
          final double rawDist = sqrt(dr * dr + dc * dc);
          final bool spawnAbovePac =
              remPelletsMicro > 6 &&
              (spawnPointHazard.$1 - pr) * stepGy +
                      (spawnPointHazard.$2 - pc) * stepGx <=
                  0;
          final double directThresh = remPelletsMicro <= 6 ? 1.3 : 1.8;
          if (rawDist < directThresh || spawnAbovePac) {
            final double buffer = remPelletsMicro <= 6
                ? 0.2
                : (remPelletsMicro <= 10 ? 0.4 : 0.8);
            double sep = rawDist - buffer;
            if (sep < 5.0 &&
                !segmentOpen(
                  pr,
                  pc,
                  spawnPointHazard.$1,
                  spawnPointHazard.$2,
                )) {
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
      final double candBelowRatio = _computeBelowRatioAtGrid(
        pr,
        pc,
        dangerGhosts,
        secondAngle,
      );
      final double nextSeekBelowRatio = _computeBelowRatioAtGrid(
        pr,
        pc,
        dangerGhosts,
        seekAngle,
      );
      final double combinedBelowRatio =
          candBelowRatio * 0.5 + nextSeekBelowRatio * 0.5;
      double aboveGhostsScore = 0;
      for (int i = 0; i < nG; i++) {
        final double dc = _wrappedDc(gc[i] - pc);
        final double dr = gr[i] - pr;
        final double dist = sqrt(dr * dr + dc * dc);
        if (dist > 0.1) {
          final double belowAlign = (dc * unitGx + dr * unitGy) / dist;
          final double weight = 1.0 / (1.0 + dist * 0.25);
          aboveGhostsScore += belowAlign * weight;
        }
      }

      double endMinSep = 99.9;
      for (int i = 0; i < nG; i++) {
        final double dr = gr[i] - pr;
        final double dc = _wrappedDc(gc[i] - pc);
        double sep = sqrt(dr * dr + dc * dc);
        if (sep < 5.0 && !segmentOpen(pr, pc, gr[i], gc[i])) {
          sep += 4.0;
        }
        if (sep < endMinSep) {
          endMinSep = sep;
        }
      }

      double score = 0;
      final double closePenalty = gSteps <= 5 ? 140.0 : 75.0;
      if (minSep < 2.2) {
        score -= 1200.0 * (2.2 - minSep);
        // Strong escape gradient: when already close, maximizing final
        // separation is the #1 priority (prevents stalling at minSep=0).
        if (endMinSep < 99.0) {
          score += min(endMinSep, 6.0) * 180.0;
        }
      } else if (minSep < 4.5) {
        score -= closePenalty * (4.5 - minSep);
      } else {
        score += min(minSep, 8.0) * 6.0;
      }
      if (endMinSep < 99.0) {
        score += min(endMinSep, 8.0) * 35.0;
      }

      for (int i = 0; i < nG; i++) {
        final double dr = gr[i] - pr;
        final double dc = _wrappedDc(gc[i] - pc);
        final double dist = sqrt(dr * dr + dc * dc);
        if (dist > 0.1 &&
            dist < 8.0 &&
            _isGridFloatPassable(pr + dr * 0.5, pc + dc * 0.5)) {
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
          endSpread += sqrt(
            (gr[i] - endMeanR) * (gr[i] - endMeanR) +
                (gc[i] - endMeanC) * (gc[i] - endMeanC),
          );
        }
        endSpread /= nG;
        score += (initSpread - endSpread).clamp(-2.0, 2.0) * 4.0;
      }

      // Emergency Evade vs High-Ground split: when minSep < 2.2, focus 100%
      // on escape distance & open exits instead of belowRatio.
      final double belowWeight = minSep < 2.2
          ? 0.0
          : (minSep < 3.5 ? 0.25 : 1.0);
      score += candBelowRatio * 14.0 * belowWeight;
      score += nextSeekBelowRatio * 14.0 * belowWeight;
      score += aboveGhostsScore * 14.0 * belowWeight;

      // Inverted high ground in 'bot' phase (fixed-spawner levels): once the
      // top half is 100% clean, reward holding gravity UP (unitGy < -0.25) so
      // ghosts stay trapped in the empty top half (rows 0..10).
      if (_lastMacroPhase == 'bot' &&
          !game.level.homingGhosts &&
          nG > 0 &&
          belowWeight > 0 &&
          unitGy < -0.25) {
        int topTrapped = 0;
        for (int i = 0; i < nG; i++) {
          if (gr[i] < 11.0) topTrapped++;
        }
        score += (topTrapped / nG) * 10.0 * belowWeight;
      }

      // Topological dead-end / pocket awareness: when evading or close to
      // ghosts, reward reaching multi-exit junctions (degree >= 3) and
      // penalize rolling into dead-end pockets (degree <= 1).
      final int endR = pr.round().clamp(0, _rows - 1);
      final int endC = (pc.round() % _cols + _cols) % _cols;
      final int endExits = _cellDegree[endR][endC];
      if (minSep < 4.5) {
        if (endExits <= 1) {
          score -= 45.0;
        } else if (endExits >= 3) {
          score += 18.0;
        }
      }

      // Tactical L-corner anchor: if Pacman is safely pinned into an L-corner
      // (walled on both X and Y) while ghosts are falling/sliding further below
      // Pacman, waive the wall-pinning penalty and reward herding the ghosts
      // into position without moving Pacman. Disabled on homing-ghost levels
      // and near the fixed ghost spawner (staying stationary right above the
      // cage guarantees a spawning ghost kills Pacman).
      final bool nearFixedSpawner =
          spawnPointHazard != null &&
          ((pacR0 - spawnPointHazard.$1).abs() +
                  (pacC0 - spawnPointHazard.$2).abs()) <=
              7.0;
      bool tacticalLCorner = false;
      if (!game.level.homingGhosts &&
          !nearFixedSpawner &&
          pacLCornerSteps >= 3 &&
          minSep >= 3.0 &&
          nG > 0) {
        final double seekGx = -sin(seekAngle);
        final double seekGy = cos(seekAngle);
        double ghostDropGain = 0;
        for (int i = 0; i < nG; i++) {
          final double initBelow =
              (simGhosts[i].c - pacC0) * seekGx +
              (simGhosts[i].r - pacR0) * seekGy;
          final double endBelow = (gc[i] - pc) * seekGx + (gr[i] - pr) * seekGy;
          ghostDropGain += (endBelow - initBelow);
        }
        ghostDropGain /= nG;
        if (ghostDropGain > 0.35 ||
            (nextSeekBelowRatio >= 0.7 && candBelowRatio >= 0.7)) {
          tacticalLCorner = true;
          score += ghostDropGain.clamp(0.0, 6.0) * 8.0;
          if (nextSeekBelowRatio >= 0.75) {
            score += 18.0;
          }
        }
      }

      if (!tacticalLCorner) {
        final double blockPenalty = game.level.homingGhosts ? 45.0 : 25.0;
        score -= pacBlockedSteps * blockPenalty;
        if (pacBlockedSteps >= MazeSolver._simSteps - 1) {
          score -= game.level.homingGhosts ? 140.0 : 80.0;
        }
        // Stall-breaker: if Pacman is already nearly stationary, strongly
        // penalize angles that keep it pinned against a wall.
        if (_lastSpeedBlocksPerSec < 1.2 && pacBlockedSteps >= 4) {
          score -= 60.0;
        }
        // Prevent 2-stage MPC procrastination: never pick a stage-1 angle
        // that stalls against a wall hoping stage-2 will escape later.
        if (firstAngle != secondAngle && stage1BlockedSteps >= 3) {
          score -= 400.0;
        }
      }
      score += min(pinnedGhosts, 6) * 3.0;

      double startDc = pacC0 - wpC;
      if (startDc.abs() > _cols * 0.5) startDc -= startDc.sign * _cols;
      double endDc = pc - wpC;
      if (endDc.abs() > _cols * 0.5) endDc -= endDc.sign * _cols;
      final double startWpDist = sqrt(
        (pacR0 - wpR) * (pacR0 - wpR) + startDc * startDc,
      );
      final double endWpDist = sqrt((pr - wpR) * (pr - wpR) + endDc * endDc);
      score += (startWpDist - endWpDist) * 6.0;
      score += cos(off) * 6.0;

      // Crowded-board speed cap & same-corridor collision-course penalty:
      // prevent MPC / evade(hold) from blasting at 15-20 blocks/s down a long
      // corridor straight into a ghost ahead faster than we can brake.
      final double endSpd = sqrt(pvx * pvx + pvy * pvy);
      if (dangerGhosts.length >= 10 && endSpd > 8.5) {
        score -= (endSpd - 8.5) * 18.0;
      }
      if (endSpd > 7.0 && nG > 0) {
        final double vux = pvx / endSpd;
        final double vuy = pvy / endSpd;
        final double stopLookahead = (endSpd * 0.85 + 2.0).clamp(7.0, 16.0);
        for (int i = 0; i < nG; i++) {
          double dc = gc[i] - pc;
          if (dc.abs() > _cols * 0.5) dc -= dc.sign * _cols;
          final double dr = gr[i] - pr;
          final double along = dc * vux + dr * vuy;
          final double perp = (dc * (-vuy) + dr * vux).abs();
          if (along > 0.5 && along <= stopLookahead && perp <= 1.35) {
            final double urgency = ((stopLookahead - along) / stopLookahead)
                .clamp(0.2, 1.0);
            score -= (endSpd - 7.0) * 24.0 * urgency;
          }
        }
      }

      final double commitWeight = gSteps <= 5 ? 4.0 : 10.0;
      score += cos(smallAngle(firstAngle - _desiredAngle)) * commitWeight;
      final double turnCost = smallAngle(firstAngle - _currentAngle).abs();
      score -= turnCost * (gSteps <= 5 ? 1.0 : 2.5);

      return (
        score: score,
        minSep: minSep,
        endMinSep: endMinSep,
        minSepFromSpawning: minSepFromSpawning,
        nextSeekBelowRatio: nextSeekBelowRatio,
        combinedBelowRatio: combinedBelowRatio,
        tacticalLCorner: tacticalLCorner,
        endExits: endExits,
        stage1BlockedSteps: stage1BlockedSteps,
      );
    }

    final double hungerSec = _elapsedSec - _lastPelletEatSec;
    final bool hungry = hungerSec >= 2.5;
    if (_evadeCommitRemaining > 0) {
      _evadeCommitRemaining = max(0.0, _evadeCommitRemaining - dt);
    }

    double bestAngle = seekAngle;
    int bestRotDir = 0;
    double? bestStage2Angle;
    double bestScore = -1e12;
    double bestMinSep = 99.9;
    bool bestTacticalLCorner = false;
    int bestEndExits = 2;
    int bestStage1Blocked = 0;
    final List<(double, double, int)> stage1Scored = <(double, double, int)>[];

    for (int candIdx = 0; candIdx < candidateAngles.length; candIdx++) {
      final double candAngle = candidateAngles[candIdx];
      int candRotDir = 0;
      ({
        double score,
        double minSep,
        double endMinSep,
        bool minSepFromSpawning,
        double nextSeekBelowRatio,
        double combinedBelowRatio,
        bool tacticalLCorner,
        int endExits,
        int stage1BlockedSteps,
      })
      r = evalRollout(candAngle, candAngle);

      // Arc-direction evaluation: for large reversals (> 109 deg), test both
      // CW (-1) and CCW (+1) rotation arcs and keep the safer swing direction
      // so Pacman never sweeps through a ghost corridor or down into a pit.
      if (candIdx > 0 && smallAngle(candAngle - _currentAngle).abs() > 1.9) {
        final ({
          double score,
          double minSep,
          double endMinSep,
          bool minSepFromSpawning,
          double nextSeekBelowRatio,
          double combinedBelowRatio,
          bool tacticalLCorner,
          int endExits,
          int stage1BlockedSteps,
        })
        rCw = evalRollout(candAngle, candAngle, rotDir: -1);
        final ({
          double score,
          double minSep,
          double endMinSep,
          bool minSepFromSpawning,
          double nextSeekBelowRatio,
          double combinedBelowRatio,
          bool tacticalLCorner,
          int endExits,
          int stage1BlockedSteps,
        })
        rCcw = evalRollout(candAngle, candAngle, rotDir: 1);
        if (rCw.score >= rCcw.score && rCw.score > r.score) {
          r = rCw;
          candRotDir = -1;
        } else if (rCcw.score > rCw.score && rCcw.score > r.score) {
          r = rCcw;
          candRotDir = 1;
        }
      }

      // --- Two-Mode Transition Logic (SWEEP vs REPOSITION) ---
      if (candIdx == 0) {
        _lastGhostSteps = gSteps;
        _lastSeekMinSep = r.minSep;
        _lastNextBelowPct = (r.nextSeekBelowRatio * 100).round();
        final int remCount = world.pellets.children.length;
        final bool finalFinish = remCount <= 3;
        final bool endgame = remCount <= 10;
        final bool currentlyRepositioning = _mode == _SolverMode.reposition;
        // If the only close hazard is a flying/spawning ghost that seekAngle
        // is already moving well clear of without passing right through it,
        // don't interrupt the pellet sweep.
        final bool spawningAlreadyCleared =
            r.minSepFromSpawning && r.minSep >= 1.5 && r.endMinSep >= 2.8;
        if (!currentlyRepositioning) {
          _sweepElapsed += dt;
          final double speedMargin = _lastSpeedBlocksPerSec * 0.22;
          final bool dangerClose =
              !spawningAlreadyCleared &&
              (finalFinish
                  ? (gSteps <= 2 || r.minSep < 1.8)
                  : (endgame
                        ? (gSteps <= 4 || r.minSep < (2.4 + speedMargin))
                        : (gSteps <= 4 || r.minSep < (2.6 + speedMargin))));
          final bool ghostsAboveDanger =
              !endgame &&
              !hungry &&
              _sweepElapsed >= MazeSolver._minSweepBeforeAboveTriggerSec &&
              gSteps <= 6 &&
              r.combinedBelowRatio < 0.5 &&
              r.minSep < (4.2 + speedMargin);
          // Explicit Flush & Clear cycle on high-ghost non-homing levels:
          // when ghosts block the target direction, proactively flush them
          // below before sweeping into the region.
          final bool flushNeeded =
              !endgame &&
              !hungry &&
              !game.level.homingGhosts &&
              dangerGhosts.length >= 12 &&
              _sweepElapsed >= 1.5 &&
              gSteps <= 7 &&
              r.nextSeekBelowRatio < 0.35 &&
              r.minSep < 5.0;
          if (!dangerClose && !ghostsAboveDanger && !flushNeeded) {
            _lastPredMinSep = r.minSep;
            _lastMpcStage2Angle = null;
            _lastFlushActive = false;
            _lastHighGroundActive = false;
            _lastLCornerAnchor = false;
            _lastEmergencyEvade = false;
            _lastEscapeExits = r.endExits;
            _lastStage1Blocked = r.stage1BlockedSteps;
            _evadeCommitRemaining = 0;
            _preferredRotDir = 0;
            _lastMicroReason = 'sweep';
            _repositionElapsed = 0;
            _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
            return seekAngle;
          }
          final bool fromStuck = _mode == _SolverMode.stuck;
          _mode = _SolverMode.reposition;
          _lastFlushActive = flushNeeded && !dangerClose;
          _lastHighGroundActive =
              !dangerClose && (ghostsAboveDanger || flushNeeded);
          _lastEmergencyEvade = dangerClose && r.minSep < 2.2;
          _lastMicroReason = dangerClose
              ? (r.minSepFromSpawning ? 'spn' : 'close')
              : (flushNeeded ? 'flush' : 'above');
          if (!fromStuck) {
            _repositionElapsed = 0;
          }
          _sweepElapsed = 0;
        } else {
          _repositionElapsed += dt;
          final bool clearlySafe =
              spawningAlreadyCleared ||
              (endgame
                  ? (r.minSep >= 3.2 && gSteps >= 4)
                  : (r.minSep >= 4.5 && gSteps >= 6));
          final bool safeBelow =
              r.minSep >= 3.8 && gSteps >= 5 && r.combinedBelowRatio >= 0.55;
          // Exit REPOSITION faster when hungry so Pacman doesn't let ghosts
          // flood the board while hovering in empty corridors.
          final double maxRepoSec = hungry ? 0.7 : MazeSolver._maxRepositionSec;
          final bool timedOutSafely =
              _repositionElapsed >= maxRepoSec &&
              (r.minSep >= 2.2 || (r.minSep >= 1.8 && r.endMinSep >= 2.4));
          if (clearlySafe || safeBelow || timedOutSafely) {
            _lastPredMinSep = r.minSep;
            _lastMpcStage2Angle = null;
            _lastFlushActive = false;
            _lastHighGroundActive = false;
            _lastLCornerAnchor = false;
            _lastEmergencyEvade = false;
            _lastEscapeExits = r.endExits;
            _lastStage1Blocked = r.stage1BlockedSteps;
            _evadeCommitRemaining = 0;
            _preferredRotDir = 0;
            _lastMicroReason = timedOutSafely ? 'timeout' : 'exit';
            _repositionElapsed = 0;
            _sweepElapsed = 0;
            _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
            return seekAngle;
          }
          _lastEmergencyEvade = r.minSep < 2.2;
          _lastMicroReason = r.minSepFromSpawning ? 'hold_spn' : 'hold';

          // REPOSITION commitment / hysteresis: if we recently committed to an
          // escape angle and it is still safe and moving (not wall-blocked or
          // stalling with a nearby ghost), hold it instead of oscillating.
          if (_evadeCommitRemaining > 0) {
            final ({
              double score,
              double minSep,
              double endMinSep,
              bool minSepFromSpawning,
              double nextSeekBelowRatio,
              double combinedBelowRatio,
              bool tacticalLCorner,
              int endExits,
              int stage1BlockedSteps,
            })
            cRoll = evalRollout(
              _evadeCommitAngle,
              _evadeCommitAngle,
              rotDir: _preferredRotDir,
            );
            final bool stalledNearGhost =
                _lastSpeedBlocksPerSec < 1.5 && cRoll.minSep < 3.0;
            if (cRoll.minSep >= 2.4 &&
                cRoll.endMinSep >= 3.0 &&
                cRoll.stage1BlockedSteps < 2 &&
                !stalledNearGhost) {
              _lastPredMinSep = cRoll.minSep;
              _lastLCornerAnchor = cRoll.tacticalLCorner;
              _lastEscapeExits = cRoll.endExits;
              _lastStage1Blocked = cRoll.stage1BlockedSteps;
              _lastMicroReason = 'commit';
              return _evadeCommitAngle;
            }
          }
        }
      }

      stage1Scored.add((r.score, candAngle, candRotDir));
      if (r.score > bestScore) {
        bestScore = r.score;
        bestAngle = candAngle;
        bestRotDir = candRotDir;
        bestStage2Angle = null;
        bestMinSep = r.minSep;
        bestTacticalLCorner = r.tacticalLCorner;
        bestEndExits = r.endExits;
        bestStage1Blocked = r.stage1BlockedSteps;
      }
    }

    // Two-stage MPC branching: take the top 3 first-half angles and test
    // perpendicular follow-up turns (+/-90 deg) in the second half to discover
    // 2-step escape maneuvers (e.g. brake then drop into a side shaft).
    stage1Scored.sort(
      ((double, double, int) a, (double, double, int) b) =>
          b.$1.compareTo(a.$1),
    );
    final int branchCount = min(3, stage1Scored.length);
    for (int i = 0; i < branchCount; i++) {
      final double a1 = stage1Scored[i].$2;
      final int dir1 = stage1Scored[i].$3;
      for (final double delta in const <double>[pi / 2, -pi / 2]) {
        final double a2 = smallAngle(a1 + delta);
        final ({
          double score,
          double minSep,
          double endMinSep,
          bool minSepFromSpawning,
          double nextSeekBelowRatio,
          double combinedBelowRatio,
          bool tacticalLCorner,
          int endExits,
          int stage1BlockedSteps,
        })
        r2 = evalRollout(a1, a2, rotDir: dir1);
        if (r2.score > bestScore) {
          bestScore = r2.score;
          bestAngle = a1;
          bestRotDir = dir1;
          bestStage2Angle = a2;
          bestMinSep = r2.minSep;
          bestTacticalLCorner = r2.tacticalLCorner;
          bestEndExits = r2.endExits;
          bestStage1Blocked = r2.stage1BlockedSteps;
        }
      }
    }

    _lastPredMinSep = bestMinSep;
    _lastMpcStage2Angle = bestStage2Angle;
    _lastLCornerAnchor = bestTacticalLCorner;
    _lastEscapeExits = bestEndExits;
    _lastStage1Blocked = bestStage1Blocked;
    _evadeCommitAngle = bestAngle;
    _evadeCommitRemaining = 0.18;
    _preferredRotDir = bestRotDir;
    _mode = _SolverMode.reposition;
    return bestAngle;
  }
}
