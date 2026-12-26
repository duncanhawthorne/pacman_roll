part of '../maze_solver.dart';

/// Micro strategy: velocity-compensated seek angle and shared-gravity
/// short-horizon forward rollout for SWEEP vs REPOSITION control.
extension _MazeSolverMicro on MazeSolver {
  /// Computes the velocity-compensated gravity angle toward [cell].
  /// Uses physics-based stopping distance (`v² / 2a`) against [stepsToTurn]:
  /// - For a **wall-stop corner** ([wallStopTurn] == true), Pacman uses the
  ///   90-degree wall ahead to kill forward momentum and pre-tilts into
  ///   [nextLegAngle] so it immediately accelerates down the perpendicular leg.
  /// - For a **mid-corridor gap** ([wallStopTurn] == false), Pacman brakes
  ///   early and tilts into [nextLegAngle] to avoid overshooting the opening.
  double _computeSeekAngle(
    Vector2 pacPos,
    (int, int) cell, {
    int stepsToTurn = 99,
    bool doubleTurnAhead = false,
    double? nextLegAngle,
    bool wallStopTurn = false,
    bool earlySprint = false,
  }) {
    final Vector2 targetWorld = _cellToWorld(cell.$1, cell.$2);
    double dx = targetWorld.x - pacPos.x;
    final double dy = targetWorld.y - pacPos.y;
    // Handle horizontal wrap-around portal: if the waypoint wrapped across
    // the left/right tunnel, steer into the portal rather than across the maze.
    final double boardWidth = _cols * maze.dimensions.blockWidth;
    if (dx.abs() > boardWidth * 0.5) {
      dx -= dx.sign * boardWidth;
    }
    final double dist = sqrt(dx * dx + dy * dy);
    if (dist <= 1e-4) return _currentAngle;

    final double ux = dx / dist;
    final double uy = dy / dist;
    final double vDotU = _pacVelBlocks.x * ux + _pacVelBlocks.y * uy;
    final double perpVx = _pacVelBlocks.x - vDotU * ux;
    final double perpVy = _pacVelBlocks.y - vDotU * uy;

    // Damp lateral velocity so Pacman aligns with perpendicular side-openings,
    // but clamp lateral brake magnitude to <= 0.85 so gravity ALWAYS retains a
    // strong component into the opening instead of slinging Pacman back and
    // forth past the turn.
    double brakeX = perpVx * MazeSolver._perpBrakeGain;
    double brakeY = perpVy * MazeSolver._perpBrakeGain;
    final double brakeMag = sqrt(brakeX * brakeX + brakeY * brakeY);
    if (brakeMag > 0.85) {
      final double scale = 0.85 / brakeMag;
      brakeX *= scale;
      brakeY *= scale;
    }

    double steerX = ux - brakeX;
    double steerY = uy - brakeY;

    // Physics-based turn handling:
    // 1. Wall-stop corner (`wallStopTurn == true`): a 90-degree wall directly
    //    ahead stops forward momentum for free. Press into the wall while
    //    pre-biasing toward `nextLegAngle` as we reach the corner so we
    //    immediately pivot down the perpendicular leg without slow braking.
    // 2. Mid-corridor gap (`wallStopTurn == false`): no wall to stop us, so
    //    brake early using `nextLegAngle` + counter-thrust opposite `u`.
    final double cruiseLimit = earlySprint ? 18.0 : 9.0;
    if (nextLegAngle != null && wallStopTurn) {
      final double nlx = -sin(nextLegAngle);
      final double nly = cos(nextLegAngle);
      if (stepsToTurn <= 2 || (vDotU > 8.0 && stepsToTurn <= 3)) {
        // Blend forward press into the 90-degree wall with perpendicular pull
        // into the next leg; shift weight more to `nextLegAngle` at 1 step out.
        final double nextBias = stepsToTurn <= 1 ? 0.72 : 0.45;
        steerX = ux * (1.0 - nextBias) + nlx * nextBias;
        steerY = uy * (1.0 - nextBias) + nly * nextBias;
      } else if (vDotU > cruiseLimit) {
        final double excess = ((vDotU - cruiseLimit) * 0.3).clamp(0.0, 1.0);
        steerX = ux * (1.0 - excess * 2.0) - uy * excess;
        steerY = uy * (1.0 - excess * 2.0) + ux * excess;
      }
    } else {
      // Mid-corridor gap (`wallStopTurn == false`): account for both stopping
      // distance and maze-rotation lead time (~0.45s at _seekAngularSpeed) so
      // Pacman doesn't blow past the side opening at high speed.
      final double leadDist = vDotU > 0
          ? vDotU * 0.45 + (vDotU * vDotU) / 22.0
          : 0.0;
      final double turnSpeedThresh = earlySprint ? 4.0 : 3.2;
      final bool approachTurn =
          nextLegAngle != null &&
          ((vDotU > turnSpeedThresh &&
                  stepsToTurn <= max(4.5, leadDist + 2.0)) ||
              (doubleTurnAhead && vDotU > 3.0 && stepsToTurn <= 5));
      if (approachTurn) {
        final double nlx = -sin(nextLegAngle);
        final double nly = cos(nextLegAngle);
        final double speedThresh = doubleTurnAhead ? 3.0 : turnSpeedThresh;
        final double counter = ((vDotU - speedThresh) * 0.28).clamp(0.0, 1.3);
        steerX = nlx - ux * counter;
        steerY = nly - uy * counter;
      } else if (nextLegAngle != null && stepsToTurn <= 3) {
        // Pre-rotate partially into the upcoming mid-corridor gap so gravity
        // is already leaning into the side opening when Pacman arrives.
        final double nlx = -sin(nextLegAngle);
        final double nly = cos(nextLegAngle);
        steerX = ux * 0.6 + nlx * 0.4;
        steerY = uy * 0.6 + nly * 0.4;
      } else if (vDotU > cruiseLimit) {
        // Cruise speed governor: in a 1D corridor, scaling along `u` doesn't
        // brake because atan2 normalizes the vector. Blend perpendicular +
        // counter-thrust to cap straightaway speed on crowded boards.
        final double excess = ((vDotU - cruiseLimit) * 0.3).clamp(0.0, 1.0);
        steerX = ux * (1.0 - excess * 2.0) - uy * excess;
        steerY = uy * (1.0 - excess * 2.0) + ux * excess;
      }
    }

    return atan2(-steerX, steerY);
  }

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

    // Collect closest landed/active ghosts within simulation range.
    // Flying (spawning) ghosts are ignored until they land on the maze.
    final List<({double r, double c, double vx, double vy})> simGhosts =
        <({double r, double c, double vx, double vy})>[];
    final List<(Ghost, double)> nearby = <(Ghost, double)>[];
    for (final Ghost g in dangerGhosts) {
      final double dBlocks = pac.position.distanceTo(g.position) / bw;
      if (dBlocks <= MazeSolver._simGhostRangeBlocks) {
        nearby.add((g, dBlocks));
      }
    }
    nearby.sort(((Ghost, double) a, (Ghost, double) b) => a.$2.compareTo(b.$2));
    for (final (Ghost g, _) in nearby.take(MazeSolver._simMaxGhosts)) {
      final (double gr, double gc) = _worldToGridFloat(g.position);
      final Vector2? gv = _ghostVelBlocks[g];
      simGhosts.add((r: gr, c: gc, vx: gv?.x ?? 0, vy: gv?.y ?? 0));
    }

    // On non-homing spawner levels, always avoid the exact fixed ghost spawn
    // point (even in the final 6 pellets, never roll directly over it).
    final int remPelletsMicro = world.pellets.children.length;
    final (double, double)? spawnPointHazard =
        (game.level.multipleSpawningGhosts && !game.level.homingGhosts)
        ? _worldToGridFloat(maze.dimensions.ghostStart)
        : null;

    // Fast path: no nearby landed ghosts -> sweep pellets directly.
    if (simGhosts.isEmpty && spawnPointHazard == null) {
      _lastPredMinSep = 99.9;
      _lastGhostSpread = 0;
      _lastMpcStage2Angle = null;
      _lastFlushActive = false;
      _lastLCornerAnchor = false;
      _repositionElapsed = 0;
      _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
      return seekAngle;
    }

    final (double pacR0, double pacC0) = _worldToGridFloat(pac.position);
    final double wpR = waypoint.$1.toDouble();
    final double wpC = waypoint.$2.toDouble();

    // Candidate angles relative to seekAngle.
    const List<double> offsets = <double>[
      0,
      pi / 6,
      -pi / 6,
      pi / 3,
      -pi / 3,
      pi / 2,
      -pi / 2,
      3 * pi / 4,
      -3 * pi / 4,
      pi,
    ];

    final List<double> candidateAngles = <double>[
      for (final double off in offsets) smallAngle(seekAngle + off),
    ];
    // When moving fast, include the exact reverse-momentum braking angle
    // so REPOSITION can apply full counter-thrust against straightaway speed.
    if (_lastSpeedBlocksPerSec > 8.0) {
      candidateAngles.add(smallAngle(atan2(_pacVelBlocks.x, -_pacVelBlocks.y)));
    }

    // Initial spread of nearby ghosts (for active herding/clumping reward).
    double initSpread = 0;
    if (simGhosts.length >= 2) {
      double meanR = 0;
      double meanC = 0;
      for (final ({double r, double c, double vx, double vy}) g in simGhosts) {
        meanR += g.r;
        meanC += g.c;
      }
      meanR /= simGhosts.length;
      meanC /= simGhosts.length;
      for (final ({double r, double c, double vx, double vy}) g in simGhosts) {
        initSpread += sqrt(
          (g.r - meanR) * (g.r - meanR) + (g.c - meanC) * (g.c - meanC),
        );
      }
      initSpread /= simGhosts.length;
    }
    _lastGhostSpread = initSpread;

    // Evaluates a 1-stage (firstAngle == secondAngle) or 2-stage MPC rollout.
    ({
      double score,
      double minSep,
      double nextSeekBelowRatio,
      double combinedBelowRatio,
      bool tacticalLCorner,
    })
    evalRollout(double firstAngle, double secondAngle) {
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
      int pinnedGhosts = 0;
      int pacBlockedSteps = 0;
      int pacLCornerSteps = 0;
      double simAngle = _currentAngle;
      final int halfSteps = MazeSolver._simSteps ~/ 2;

      for (int s = 0; s < MazeSolver._simSteps; s++) {
        final double targetA = s < halfSteps ? firstAngle : secondAngle;
        final double angDiff = smallAngle(targetA - simAngle);
        final double angStep = angDiff.clamp(
          -MazeSolver._evadeAngularSpeed * MazeSolver._simDt,
          MazeSolver._evadeAngularSpeed * MazeSolver._simDt,
        );
        simAngle = smallAngle(simAngle + angStep);
        final double stepGx = -sin(simAngle) * MazeSolver._simGravityBlocks;
        final double stepGy = cos(simAngle) * MazeSolver._simGravityBlocks;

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
        }

        for (int i = 0; i < nG; i++) {
          gvx[i] = (gvx[i] + stepGx * MazeSolver._simDt).clamp(
            -MazeSolver._simMaxSpeedBlocks,
            MazeSolver._simMaxSpeedBlocks,
          );
          gvy[i] = (gvy[i] + stepGy * MazeSolver._simDt).clamp(
            -MazeSolver._simMaxSpeedBlocks,
            MazeSolver._simMaxSpeedBlocks,
          );
          final double nextGc = gc[i] + gvx[i] * MazeSolver._simDt;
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

          final double dr = pr - gr[i];
          final double dc = pc - gc[i];
          double sep = sqrt(dr * dr + dc * dc);
          final bool midOpen =
              sep >= 6.0 ||
              _isGridFloatPassable((pr + gr[i]) * 0.5, (pc + gc[i]) * 0.5);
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
                sep = max(0.2, sep - 0.75);
              }
            }
          }
          if (sep < minSep) {
            minSep = sep;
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
                !_isGridFloatPassable(
                  (pr + spawnPointHazard.$1) * 0.5,
                  (pc + spawnPointHazard.$2) * 0.5,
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
        final double dc = gc[i] - pc;
        final double dr = gr[i] - pr;
        final double dist = sqrt(dr * dr + dc * dc);
        if (dist > 0.1) {
          final double belowAlign = (dc * unitGx + dr * unitGy) / dist;
          final double weight = 1.0 / (1.0 + dist * 0.25);
          aboveGhostsScore += belowAlign * weight;
        }
      }

      double score = 0;
      final double closePenalty = gSteps <= 5 ? 140.0 : 75.0;
      if (minSep < 2.2) {
        score -= 1200.0 * (2.2 - minSep);
      } else if (minSep < 4.5) {
        score -= closePenalty * (4.5 - minSep);
      } else {
        score += min(minSep, 8.0) * 6.0;
      }

      for (int i = 0; i < nG; i++) {
        final double dr = gr[i] - pr;
        final double dc = gc[i] - pc;
        final double dist = sqrt(dr * dr + dc * dc);
        if (dist > 0.1 &&
            dist < 8.0 &&
            _isGridFloatPassable((pr + gr[i]) * 0.5, (pc + gc[i]) * 0.5)) {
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

      final double belowWeight = minSep < 3.5 ? 0.25 : 1.0;
      score += candBelowRatio * 14.0 * belowWeight;
      score += nextSeekBelowRatio * 14.0 * belowWeight;
      score += aboveGhostsScore * 14.0 * belowWeight;

      // Tactical L-corner anchor: if Pacman is safely pinned into an L-corner
      // (walled on both X and Y) while ghosts are falling/sliding further below
      // Pacman, waive the wall-pinning penalty and reward herding the ghosts
      // into position without moving Pacman.
      bool tacticalLCorner = false;
      if (pacLCornerSteps >= 3 && minSep >= 3.0 && nG > 0) {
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
        score -= pacBlockedSteps * 25.0;
        if (pacBlockedSteps >= MazeSolver._simSteps - 1) {
          score -= 80.0;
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

      // Crowded-board speed cap: avoid launching at 20+ blocks/s down a blind
      // corridor when 10+ ghosts are on the board (faster than we can rotate
      // to brake).
      if (dangerGhosts.length >= 10) {
        final double endSpd = sqrt(pvx * pvx + pvy * pvy);
        if (endSpd > 12.0) {
          score -= (endSpd - 12.0) * 4.0;
        }
      }

      final double commitWeight = gSteps <= 5 ? 4.0 : 10.0;
      score += cos(smallAngle(firstAngle - _desiredAngle)) * commitWeight;
      final double turnCost = smallAngle(firstAngle - _currentAngle).abs();
      score -= turnCost * (gSteps <= 5 ? 1.0 : 2.5);

      return (
        score: score,
        minSep: minSep,
        nextSeekBelowRatio: nextSeekBelowRatio,
        combinedBelowRatio: combinedBelowRatio,
        tacticalLCorner: tacticalLCorner,
      );
    }

    double bestAngle = seekAngle;
    double? bestStage2Angle;
    double bestScore = -1e12;
    double bestMinSep = 99.9;
    bool bestTacticalLCorner = false;
    final List<(double, double)> stage1Scored = <(double, double)>[];

    for (int candIdx = 0; candIdx < candidateAngles.length; candIdx++) {
      final double candAngle = candidateAngles[candIdx];
      final ({
        double score,
        double minSep,
        double nextSeekBelowRatio,
        double combinedBelowRatio,
        bool tacticalLCorner,
      })
      r = evalRollout(candAngle, candAngle);

      // --- Two-Mode Transition Logic (SWEEP vs REPOSITION) ---
      if (candIdx == 0) {
        _lastNextBelowPct = (r.nextSeekBelowRatio * 100).round();
        final int remCount = world.pellets.children.length;
        final bool finalFinish = remCount <= 3;
        final bool endgame = remCount <= 10;
        final bool currentlyRepositioning = _mode == _SolverMode.reposition;
        if (!currentlyRepositioning) {
          _sweepElapsed += dt;
          final double speedMargin = _lastSpeedBlocksPerSec * 0.22;
          final bool dangerClose = finalFinish
              ? (gSteps <= 2 || r.minSep < 1.8)
              : (endgame
                    ? (gSteps <= 4 || r.minSep < (2.4 + speedMargin))
                    : (gSteps <= 4 || r.minSep < (2.6 + speedMargin)));
          final bool ghostsAboveDanger =
              !endgame &&
              _sweepElapsed >= MazeSolver._minSweepBeforeAboveTriggerSec &&
              gSteps <= 6 &&
              r.combinedBelowRatio < 0.5 &&
              r.minSep < (4.2 + speedMargin);
          // Explicit Flush & Clear cycle on high-ghost non-homing levels:
          // when ghosts block the target direction, proactively flush them
          // below before sweeping into the region.
          final bool flushNeeded =
              !endgame &&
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
            _lastLCornerAnchor = false;
            _repositionElapsed = 0;
            _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
            return seekAngle;
          }
          final bool fromStuck = _mode == _SolverMode.stuck;
          _mode = _SolverMode.reposition;
          _lastFlushActive = flushNeeded && !dangerClose;
          if (!fromStuck) {
            _repositionElapsed = 0;
          }
          _sweepElapsed = 0;
        } else {
          _repositionElapsed += dt;
          final bool clearlySafe = endgame
              ? (r.minSep >= 3.2 && gSteps >= 4)
              : (r.minSep >= 4.5 && gSteps >= 6);
          final bool safeBelow =
              r.minSep >= 3.8 && gSteps >= 5 && r.combinedBelowRatio >= 0.55;
          // Exit REPOSITION before _stuckTimeSec (1.6s) can fire a blind
          // stuck-recovery fling into a ghost.
          final bool timedOutSafely =
              _repositionElapsed >= MazeSolver._maxRepositionSec &&
              r.minSep >= 2.2;
          if (clearlySafe || safeBelow || timedOutSafely) {
            _lastPredMinSep = r.minSep;
            _lastMpcStage2Angle = null;
            _lastFlushActive = false;
            _lastLCornerAnchor = false;
            _repositionElapsed = 0;
            _sweepElapsed = 0;
            _mode = isSuper ? _SolverMode.superSeek : _SolverMode.sweep;
            return seekAngle;
          }
        }
      }

      stage1Scored.add((r.score, candAngle));
      if (r.score > bestScore) {
        bestScore = r.score;
        bestAngle = candAngle;
        bestStage2Angle = null;
        bestMinSep = r.minSep;
        bestTacticalLCorner = r.tacticalLCorner;
      }
    }

    // Two-stage MPC branching: take the top 3 first-half angles and test
    // perpendicular follow-up turns (+/-90 deg) in the second half to discover
    // 2-step escape maneuvers (e.g. brake then drop into a side shaft).
    stage1Scored.sort(
      ((double, double) a, (double, double) b) => b.$1.compareTo(a.$1),
    );
    final int branchCount = min(3, stage1Scored.length);
    for (int i = 0; i < branchCount; i++) {
      final double a1 = stage1Scored[i].$2;
      for (final double delta in const <double>[pi / 2, -pi / 2]) {
        final double a2 = smallAngle(a1 + delta);
        final ({
          double score,
          double minSep,
          double nextSeekBelowRatio,
          double combinedBelowRatio,
          bool tacticalLCorner,
        })
        r2 = evalRollout(a1, a2);
        if (r2.score > bestScore) {
          bestScore = r2.score;
          bestAngle = a1;
          bestStage2Angle = a2;
          bestMinSep = r2.minSep;
          bestTacticalLCorner = r2.tacticalLCorner;
        }
      }
    }

    _lastPredMinSep = bestMinSep;
    _lastMpcStage2Angle = bestStage2Angle;
    _lastLCornerAnchor = bestTacticalLCorner;
    _mode = _SolverMode.reposition;
    return bestAngle;
  }
}
