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

    // Straightaway ghost-ahead speed cap: scale lookahead with current speed
    // so Pacman brakes well before reaching a ghost further down a long
    // corridor (at spd=18, stopping + rotation lead needs ~15 cells).
    final double bw = maze.dimensions.blockWidth;
    final double aheadRange = max(8.5, vDotU * 0.85 + 2.0).clamp(8.5, 18.0);
    double minGhostAhead = 99.0;
    for (final Ghost g in world.ghosts.ghostList) {
      if (g.current == CharacterState.scared ||
          g.current == CharacterState.scaredIsh ||
          g.current == CharacterState.dead) {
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
    double cruiseLimit = _lastMacroPhase == 'end'
        ? 6.5
        : (earlySprint ? 18.0 : 9.0);
    final int activeGhostCount = _dangerousGhosts().length;
    if (activeGhostCount >= 10) {
      cruiseLimit = min(cruiseLimit, stepsToTurn <= 3 ? 6.5 : 7.8);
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
        // into the next leg; shift weight more to `nextLegAngle` at 1 step out.
        final double nextBias = stepsToTurn <= 1 ? 0.72 : 0.45;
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
        seekReason = 'approachTurn';
      } else if (nextLegAngle != null && stepsToTurn <= 3) {
        // Pre-rotate partially into the upcoming mid-corridor gap so gravity
        // is already leaning into the side opening when Pacman arrives.
        final double nlx = -sin(nextLegAngle);
        final double nly = cos(nextLegAngle);
        steerX = ux * 0.6 + nlx * 0.4;
        steerY = uy * 0.6 + nly * 0.4;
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

    // General corridor ghost-herding tilt (all directions & orientations):
    // when sweeping along any straight corridor (horizontal or vertical), bias
    // gravity ~25 deg perpendicular to the corridor toward the ghost pack so
    // ghosts continuously drain away while Pacman rolls along the corridor.
    // Supported by a side wall OR skimming over side openings at speed
    // (vDotU >= 5.0) prevents Pacman from falling into perpendicular shafts.
    if (stepsToTurn > 2) {
      final double nx = -uy;
      final double ny = ux;
      double herdSign = 0.0;
      final List<Ghost> activeGhosts = _dangerousGhosts();
      final bool botPhaseFixedSpawner =
          _lastMacroPhase == 'bot' &&
          game.level.multipleSpawningGhosts &&
          !game.level.homingGhosts;
      if (activeGhosts.isNotEmpty) {
        double gxSum = 0;
        double gySum = 0;
        for (final Ghost g in activeGhosts) {
          gxSum += g.position.x - pacPos.x;
          gySum += g.position.y - pacPos.y;
        }
        if (botPhaseFixedSpawner &&
            ux.abs() > 0.8 &&
            gySum <= bw * 2.0 * activeGhosts.length) {
          // In 'bot' phase, keep gravity tilted slightly UP while sweeping
          // horizontal corridors so ghosts stay trapped in the empty top half.
          herdSign = (-1.0 * ny).sign;
        } else {
          final double perpDot = gxSum * nx + gySum * ny;
          if (perpDot.abs() > 1e-2) {
            herdSign = perpDot.sign;
          }
        }
      } else if (ux.abs() > 0.8) {
        final double targetY = _lastMacroPhase == 'bot' ? -1.0 : 1.0;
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
    if (game.level.multipleSpawningGhosts && !game.level.homingGhosts) {
      final (int pr, int pc) = _worldToCell(pacPos);
      final (int spR, int spC) = _worldToCell(maze.dimensions.ghostStart);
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
