part of '../maze_solver.dart';

/// Velocity-compensated seek angle: lateral braking, wall-stop vs mid-corridor
/// turn handling, ghost-ahead speed capping, corridor herding tilt, and
/// cage-pocket rapid exit angles.
extension _MazeSolverSeek on MazeSolver {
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
    double dt = 1 / 60,
  }) {
    final Vector2 targetWorld = _cellToWorld(cell.$1, cell.$2);
    double dx = targetWorld.x - pacPos.x;
    final double dy = targetWorld.y - pacPos.y;
    // Handle horizontal wrap-around portal: if the waypoint wrapped across
    // the left/right tunnel, steer into the portal rather than across the maze.
    final double boardWidth = _cols * _adapter.blockWidth;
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

    // Straightaway ghost-ahead speed cap: scale lookahead with current speed
    // so Pacman brakes well before reaching a ghost further down a long
    // corridor (at spd=18, stopping + rotation lead needs ~15 cells).
    final double bw = _adapter.blockWidth;
    final double aheadRange = max(10.5, vDotU * 0.95 + 3.0).clamp(10.5, 18.0);
    double minGhostAhead = 99.0;
    for (final SolverGhost g in _adapter.ghosts) {
      if (!g.isDangerous) {
        continue;
      }
      final double gdx = _wrappedDxBlocks(pacPos.x, g.position.x, bw);
      final double gdy = (g.position.y - pacPos.y) / bw;
      final double along = gdx * ux + gdy * uy;
      final double perp = (gdx * (-uy) + gdy * ux).abs();
      if (along > 0.5 &&
          along <= aheadRange &&
          perp <= 1.35 &&
          along < minGhostAhead) {
        minGhostAhead = along;
      }
    }
    // Also brake for flying/spawning ghosts whose landing target is ahead in
    // this corridor and landing soon (<= 0.75s).
    for (final ({Vector2 pos, double landInSec}) spn
        in _spawningGhostsWithEta()) {
      if (spn.landInSec > 0.75) continue;
      final double gdx = _wrappedDxBlocks(pacPos.x, spn.pos.x, bw);
      final double gdy = (spn.pos.y - pacPos.y) / bw;
      final double along = gdx * ux + gdy * uy;
      final double perp = (gdx * (-uy) + gdy * ux).abs();
      if (along > 0.5 &&
          along <= aheadRange &&
          perp <= 1.35 &&
          along < minGhostAhead) {
        minGhostAhead = along;
      }
    }
    double cruiseLimit = _lastMacroPhase == 'end'
        ? 8.5
        : (earlySprint ? 18.0 : (_adapter.homingGhosts ? 10.5 : 9.5));
    final int activeGhostCount = _dangerousGhosts().length;
    if (activeGhostCount >= 10) {
      final double crowdedStraight = _lastMacroPhase == 'open'
          ? 13.0
          : (_adapter.homingGhosts ? 9.0 : 8.8);
      cruiseLimit = min(cruiseLimit, stepsToTurn <= 3 ? 6.5 : crowdedStraight);
    }
    if (nextLegAngle != null && !wallStopTurn && stepsToTurn <= 8) {
      cruiseLimit = min(cruiseLimit, (stepsToTurn * 1.15).clamp(4.0, 9.0));
    }
    if (minGhostAhead < aheadRange) {
      cruiseLimit = min(
        cruiseLimit,
        ((minGhostAhead - 2.0) * 0.65).clamp(2.5, 6.5),
      );
    }
    _lastCruiseLimit = cruiseLimit;
    _lastGhostAhead = minGhostAhead;
    String seekReason = 'direct';

    // Helper: brake along `-u` while only leaning sideways into a solid wall
    // that continues 2 cells ahead so we never steer into an open shaft.
    (double, double) safeCruiseBrake(double excess) {
      final (int pr, int pc) = _worldToCell(pacPos);
      final double nx = -uy;
      final double ny = ux;
      final int uR = uy.round();
      final int uC = ux.round();
      bool solidWallAhead(int side) {
        for (int s = 0; s <= 2; s++) {
          final int r = pr + uR * s + ny.round() * side;
          final int c = (pc + uC * s + nx.round() * side + _cols) % _cols;
          if (r >= 0 && r < _rows && _passable[r][c]) {
            return false;
          }
        }
        return true;
      }

      final double sideSign = solidWallAhead(1)
          ? 1.0
          : (solidWallAhead(-1) ? -1.0 : 0.0);
      return (
        ux * (1.0 - excess * 2.0) + nx * sideSign * excess * 0.6,
        uy * (1.0 - excess * 2.0) + ny * sideSign * excess * 0.6,
      );
    }

    if (nextLegAngle != null && wallStopTurn) {
      final double nlx = -sin(nextLegAngle);
      final double nly = cos(nextLegAngle);
      if (stepsToTurn <= 2 || (vDotU > 8.0 && stepsToTurn <= 3)) {
        // Blend forward press into the 90-degree wall with perpendicular pull
        // into the next leg; keep bias gentle when moving slowly so side-wall
        // friction never pins Pacman 1 cell before the corner.
        final double fastBias = stepsToTurn <= 1 ? 0.65 : 0.42;
        final double nextBias = vDotU < 2.0
            ? 0.22
            : (vDotU < 4.0 ? 0.42 : fastBias);
        steerX = ux * (1.0 - nextBias) + nlx * nextBias;
        steerY = uy * (1.0 - nextBias) + nly * nextBias;
        seekReason = 'wallStop';
      } else if (vDotU > cruiseLimit) {
        final double excess = ((vDotU - cruiseLimit) * 0.3).clamp(0.0, 1.0);
        final (double bx, double by) = safeCruiseBrake(excess);
        steerX = bx;
        steerY = by;
        seekReason = 'cruiseBrake';
      }
    } else {
      // Mid-corridor gap (`wallStopTurn == false`): account for both stopping
      // distance and maze-rotation lead time (~0.45s at _seekAngularSpeed) so
      // Pacman doesn't blow past the side opening at high speed.
      final double leadDist = vDotU > 0
          ? vDotU * 0.45 + (vDotU * vDotU) / 22.0
          : 0.0;
      final double turnSpeedThresh = stepsToTurn <= 1
          ? 1.2
          : (stepsToTurn == 2 ? 2.2 : (earlySprint ? 2.8 : 2.5));
      final bool approachTurn =
          nextLegAngle != null &&
          ((vDotU > turnSpeedThresh &&
                  stepsToTurn <= max(4.5, leadDist + 2.0)) ||
              (doubleTurnAhead && vDotU > 2.5 && stepsToTurn <= 5));
      if (approachTurn) {
        final double nlx = -sin(nextLegAngle);
        final double nly = cos(nextLegAngle);
        final double speedThresh = doubleTurnAhead ? 2.5 : turnSpeedThresh;
        final double counter = ((vDotU - speedThresh) * 0.35).clamp(0.0, 1.4);
        steerX = nlx - ux * counter;
        steerY = nly - uy * counter;
        seekReason = 'approachTurn';
      } else if (nextLegAngle != null && stepsToTurn <= 3) {
        // Pre-rotate progressively into the upcoming mid-corridor gap so
        // gravity pulls strongly into the opening instead of overshooting it.
        // Keep bias gentle when nearly stationary so side-wall friction never
        // stalls Pacman before reaching the gap.
        final double nlx = -sin(nextLegAngle);
        final double nly = cos(nextLegAngle);
        final double baseTurnWeight = stepsToTurn <= 1
            ? 0.80
            : (stepsToTurn == 2 ? 0.55 : 0.40);
        final double turnWeight = vDotU < 0.8 ? 0.35 : baseTurnWeight;
        final double fwdWeight = 1.0 - turnWeight;
        steerX = ux * fwdWeight + nlx * turnWeight;
        steerY = uy * fwdWeight + nly * turnWeight;
        seekReason = 'preTurn';
      } else if (vDotU > cruiseLimit) {
        // Cruise speed governor: brake opposite `u` and only lean sideways into
        // a solid wall so we never get sucked into open perpendicular shafts.
        final double excess = ((vDotU - cruiseLimit) * 0.3).clamp(0.0, 1.0);
        final (double bx, double by) = safeCruiseBrake(excess);
        steerX = bx;
        steerY = by;
        seekReason = 'cruiseBrake';
      }
    }

    // Homing-ghost column-funneling (Level 7-10): keep Pacman moving along a
    // continuous arc, while using wall-backed corridors and brief corner/wall
    // pauses (<= 0.40s) to nudge nearby same-half ghosts onto the left/right
    // vertical drain highways (col 7 / col 22) and drop them away from Pacman.
    bool homingFunnelHandled = false;
    if (_adapter.homingGhosts) {
      _funnelCooldownSec = max(0.0, _funnelCooldownSec - dt);
      if (!_lastFunnelPos.isZero() &&
          pacPos.distanceTo(_lastFunnelPos) >= 3.5 * bw) {
        _funnelPauseSec = 0;
      }

      final (int pr, int pc) = _worldToCell(pacPos);
      final bool drainDown = _lastMacroPhase != 'bot' && pr <= 10;
      final bool drainUp = _lastMacroPhase == 'bot' && pr >= 18;
      if (drainDown || drainUp) {
        final List<SolverGhost> activeGhosts = _dangerousGhosts();
        int? bestFunnelDc;
        double bestFunnelMetric = double.infinity;
        for (final SolverGhost g in activeGhosts) {
          final (int gr, int gc) = _worldToCell(g.position);
          final bool sameHalf = drainDown ? gr <= 11 : gr >= 18;
          if (!sameHalf) continue;
          final double sep = _wrappedDistBlocks(pacPos, g.position, bw);
          if (sep < 2.8 || sep > 14.0) continue;
          final int gdc = _drainDcAt(gr, gc, down: drainDown);
          if (gdc.abs() > 5) continue;
          final double metric = sep + gdc.abs() * 1.4;
          if (metric < bestFunnelMetric) {
            bestFunnelMetric = metric;
            bestFunnelDc = gdc;
          }
        }

        bool spawnNearPac = false;
        for (final ({Vector2 pos, double landInSec}) spn
            in _spawningGhostsWithEta()) {
          if (spn.landInSec <= 0.80 &&
              _wrappedDistBlocks(pacPos, spn.pos, bw) <= 4.2) {
            spawnNearPac = true;
            break;
          }
        }

        final int awayDy = drainDown ? 1 : -1;
        final int awayR = pr + awayDy;
        final bool wallAway =
            awayR < 0 || awayR >= _rows || !_passable[awayR][pc];
        final bool wallLeft = !_passable[pr][(pc - 1 + _cols) % _cols];
        final bool wallRight = !_passable[pr][(pc + 1) % _cols];
        final bool pacOnDrainCol = _drainDcAt(pr, pc, down: drainDown) == 0;
        bool usedCornerPause = false;

        if (!pacOnDrainCol &&
            wallAway &&
            bestFunnelDc != null &&
            !spawnNearPac) {
          if (bestFunnelDc != 0) {
            final int nudgeDx = bestFunnelDc.sign;
            final bool wallInNudgeX = nudgeDx < 0 ? wallLeft : wallRight;
            if (ux.abs() > 0.7 && nudgeDx * ux > 0.3 && stepsToTurn > 2) {
              // Free continuous funneling: Pacman is already rolling in the
              // exact nudge direction against a floor/ceiling wall, so tilt
              // firmly to slide the ghost onto the drain column and drop it.
              steerX = nudgeDx * 0.80;
              steerY = awayDy * 0.60;
              seekReason = 'funnelMove';
              homingFunnelHandled = true;
            } else if (wallInNudgeX &&
                _funnelCooldownSec <= 0 &&
                _funnelPauseSec < 0.40 &&
                ((wallStopTurn && stepsToTurn <= 2) ||
                    _lastSpeedBlocksPerSec < 4.5 ||
                    _funnelPauseSec > 0)) {
              // Brief corner-anchored nudge: walls block BOTH nudgeDx and
              // awayDy so Pacman stays anchored while sliding the ghost onto
              // the drain column mouth and tipping it away.
              usedCornerPause = true;
              _funnelPauseSec += dt;
              _lastFunnelPos.setFrom(pacPos);
              if (_funnelPauseSec >= 0.40) {
                _funnelCooldownSec = 1.6;
              }
              steerX = nudgeDx * 0.82;
              steerY = awayDy * 0.57;
              seekReason = 'funnelCorner';
              homingFunnelHandled = true;
            }
          } else {
            // Ghost is already on top of a vertical drain column in our half!
            if ((wallLeft || wallRight) &&
                _funnelCooldownSec <= 0 &&
                _funnelPauseSec < 0.40 &&
                ((wallStopTurn && stepsToTurn <= 2) ||
                    _lastSpeedBlocksPerSec < 4.5 ||
                    _funnelPauseSec > 0)) {
              // Brief corner-anchored drop: press gently into corner wall and
              // pull straight away to flush the ghost down/up the chute.
              final double sideSign = wallRight ? 1.0 : -1.0;
              usedCornerPause = true;
              _funnelPauseSec += dt;
              _lastFunnelPos.setFrom(pacPos);
              if (_funnelPauseSec >= 0.40) {
                _funnelCooldownSec = 1.6;
              }
              steerX = sideSign * 0.32;
              steerY = awayDy * 0.95;
              seekReason = 'funnelDrop';
              homingFunnelHandled = true;
            } else if (ux.abs() > 0.8 && stepsToTurn > 2) {
              // Keep rolling along the horizontal corridor while pulling the
              // column-aligned ghost rapidly down/up the drain highway.
              steerX = ux * 0.74;
              steerY = awayDy * 0.67;
              seekReason = 'funnelSweep';
              homingFunnelHandled = true;
            }
          }
        } else if (!pacOnDrainCol &&
            uy.abs() > 0.8 &&
            stepsToTurn > 2 &&
            bestFunnelDc != null &&
            bestFunnelDc != 0) {
          // Riding a vertical leg beside a solid wall: press gently into that
          // side wall to slide nearby ghosts horizontally onto a drain column.
          final int nudgeDx = bestFunnelDc.sign;
          final bool wallInNudgeX = nudgeDx < 0 ? wallLeft : wallRight;
          if (wallInNudgeX) {
            steerX += nudgeDx * 0.48;
            seekReason = '$seekReason+vFunnel';
            homingFunnelHandled = true;
          }
        }

        if (!usedCornerPause && _funnelPauseSec > 0) {
          if (_funnelPauseSec >= 0.15) {
            _funnelCooldownSec = max(_funnelCooldownSec, 1.2);
          }
          _funnelPauseSec = 0;
        }
      }
    }

    // General corridor ghost-herding tilt (all directions & orientations):
    // when sweeping along any straight corridor (horizontal or vertical), bias
    // gravity ~25 deg perpendicular to the corridor toward the ghost pack so
    // ghosts continuously drain away while Pacman rolls along the corridor.
    // Supported by a side wall OR skimming over side openings at speed
    // (vDotU >= 5.0) prevents Pacman from falling into perpendicular shafts.
    if (!homingFunnelHandled && stepsToTurn > 2) {
      final double nx = -uy;
      final double ny = ux;
      double herdSign = 0.0;
      final List<SolverGhost> activeGhosts = _dangerousGhosts();
      final bool multiSpawner = _adapter.multipleSpawningGhosts;
      final int pacRowNow = _worldToCell(pacPos).$1;
      final bool homingTopDrain =
          _adapter.homingGhosts && _lastMacroPhase != 'bot' && pacRowNow <= 10;
      final bool homingBotDrain =
          _adapter.homingGhosts && _lastMacroPhase == 'bot' && pacRowNow >= 10;
      if ((homingTopDrain || homingBotDrain) && ux.abs() > 0.8) {
        // Half-aware drain tilt on homing levels, gated on Pacman actually
        // being in that half so the opening dash along row 23 doesn't pull
        // starting ghosts down across the col-22 highway.
        final double targetY = homingBotDrain ? -1.0 : 1.0;
        herdSign = (targetY * ny).sign;
      } else if (activeGhosts.isNotEmpty) {
        double gxSum = 0;
        double gySum = 0;
        for (final SolverGhost g in activeGhosts) {
          gxSum += g.position.x - pacPos.x;
          gySum += g.position.y - pacPos.y;
        }
        final bool botInverted = _lastMacroPhase == 'bot' && pacRowNow >= 14;
        if (multiSpawner &&
            botInverted &&
            ux.abs() > 0.8 &&
            gySum <= bw * 2.0 * activeGhosts.length) {
          // In 'bot' phase once Pacman has descended into the bottom half, keep
          // gravity tilted slightly UP while sweeping horizontal corridors so
          // ghosts stay trapped in the empty top half.
          herdSign = (-1.0 * ny).sign;
        } else {
          final double perpDot = gxSum * nx + gySum * ny;
          if (perpDot.abs() > 1e-2) {
            herdSign = perpDot.sign;
          }
        }
      } else if (ux.abs() > 0.8) {
        final bool botInverted = _lastMacroPhase == 'bot' && pacRowNow >= 14;
        final double targetY = botInverted ? -1.0 : 1.0;
        herdSign = (targetY * ny).sign;
      }

      if (herdSign != 0.0) {
        final double herdX = nx * herdSign;
        final double herdY = ny * herdSign;
        final (int pr, int pc) = _worldToCell(pacPos);
        final int wallR = pr + herdY.round();
        final int wallC = (pc + herdX.round() + _cols) % _cols;
        final bool supportedByWall =
            wallR < 0 || wallR >= _rows || !_passable[wallR][wallC];
        if (supportedByWall) {
          steerX += herdX * 0.48;
          steerY += herdY * 0.48;
          seekReason = '$seekReason+herd';
        } else if (vDotU >= 5.0) {
          steerX += herdX * 0.38;
          steerY += herdY * 0.38;
          seekReason = '$seekReason+herd';
        }
      }
    }

    // Cage-pocket rapid maneuver: while in the horizontal inner pocket
    // (cols 11..13 on left, cols 16..18 on right) directly above the fixed
    // ghost spawner, keep gravity biased slightly DOWN (~+/-68 deg) both
    // entering and exiting so ghosts stay pulled down below the cage while
    // Pacman rolls rapidly across the pocket.
    // Once at the outer vertical shaft (col 10 or col 19), stop overriding so
    // normal MPC handles climbing up to row 5 safely around ghosts.
    if (_adapter.useScriptedOpening &&
        _adapter.multipleSpawningGhosts &&
        !_adapter.homingGhosts) {
      final (int pr, int pc) = _worldToCell(pacPos);
      final (int spR, int spC) = _worldToCell(_adapter.ghostStart);
      if (pr >= spR - 3 && pr <= spR - 1) {
        final bool inLeftInner = pc >= spC - 4 && pc <= spC - 2;
        final bool inRightInner = pc >= spC + 1 && pc <= spC + 3;
        final bool nearLeftHole = pc >= spC - 3 && pc <= spC - 2;
        final bool nearRightHole = pc >= spC + 1 && pc <= spC + 2;
        if (inLeftInner && steerX.abs() > 0.2) {
          final bool reverseOverHole = nearLeftHole && steerX < 0;
          steerX = steerX < 0 ? (reverseOverHole ? -0.99 : -0.93) : 0.93;
          steerY = reverseOverHole ? -0.14 : 0.37;
          seekReason = 'cagePocket';
        } else if (inRightInner && steerX.abs() > 0.2) {
          final bool reverseOverHole = nearRightHole && steerX > 0;
          steerX = steerX > 0 ? (reverseOverHole ? 0.99 : 0.93) : -0.93;
          steerY = reverseOverHole ? -0.14 : 0.37;
          seekReason = 'cagePocket';
        }
      }
    }

    _lastSeekReason = seekReason;
    return atan2(-steerX, steerY);
  }
}
