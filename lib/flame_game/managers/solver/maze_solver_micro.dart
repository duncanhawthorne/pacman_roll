part of '../maze_solver.dart';

/// Micro strategy: shared-gravity short-horizon MPC forward rollout for
/// SWEEP vs REPOSITION vs EVADE control.
extension _MazeSolverMicro on MazeSolver {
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

    // Collect closest landed/active ghosts within simulation range.
    // Flying (spawning) ghosts carry exact `landInSec` ETA: they stay
    // non-lethal and stationary until `t >= landInSec`, then activate and fall
    // under shared gravity inside the rollout.
    final List<
      ({
        double r,
        double c,
        double vx,
        double vy,
        bool isSpawning,
        double landInSec,
      })
    >
    simGhosts =
        <
          ({
            double r,
            double c,
            double vx,
            double vy,
            bool isSpawning,
            double landInSec,
          })
        >[];
    final List<(SolverGhost, double)> nearby = <(SolverGhost, double)>[];
    for (final SolverGhost g in dangerGhosts) {
      final double dBlocks = _wrappedDistBlocks(pac.position, g.position, bw);
      if (dBlocks <= MazeSolver._simGhostRangeBlocks) {
        nearby.add((g, dBlocks));
      }
    }
    nearby.sort(
      ((SolverGhost, double) a, (SolverGhost, double) b) =>
          a.$2.compareTo(b.$2),
    );
    for (final (SolverGhost g, _) in nearby.take(MazeSolver._simMaxGhosts)) {
      final (double gr, double gc) = _worldToGridFloat(g.position);
      final Vector2? gv = _ghostVelBlocks[g.id];
      simGhosts.add((
        r: gr,
        c: gc,
        vx: gv?.x ?? 0,
        vy: gv?.y ?? 0,
        isSpawning: false,
        landInSec: 0.0,
      ));
    }
    // Treat landing positions of currently flying/spawning ghosts as timed
    // hazards that materialize at `landInSec` and then obey maze gravity.
    for (final ({Vector2 pos, double landInSec}) spn
        in _spawningGhostsWithEta()) {
      final double dBlocks = _wrappedDistBlocks(pac.position, spn.pos, bw);
      if (dBlocks <= MazeSolver._simGhostRangeBlocks) {
        final (double sr, double sc) = _worldToGridFloat(spn.pos);
        simGhosts.add((
          r: sr,
          c: sc,
          vx: 0,
          vy: 0,
          isSpawning: true,
          landInSec: spn.landInSec,
        ));
      }
    }

    // On non-homing spawner levels, always avoid the exact fixed ghost spawn
    // point (even in the final 6 pellets, never roll directly over it).
    final int remPelletsMicro = _adapter.pelletsRemaining;
    final (double, double)? spawnPointHazard =
        (_adapter.multipleSpawningGhosts && !_adapter.homingGhosts)
        ? _worldToGridFloat(_adapter.ghostStart)
        : null;

    // Bulletproof Cage-Pocket State Machine (fixed-spawner levels):
    // `spawnPointHazard` is at `(11.0, 14.5)` on `_p1Encoded`, so left pocket
    // spans `cols 10..13` (`spC - 4.5 .. spC - 1.5`) and right pocket spans
    // `cols 16..19` (`spC + 1.5 .. spC + 4.5`). Release cleanly before the
    // outer walls (`spC - 4.25` / `spC + 4.25`) so Pacman never pins at col 10
    // or col 19 waiting to climb out.
    if (_adapter.useScriptedOpening &&
        spawnPointHazard != null &&
        gSteps >= 3) {
      final (double pr0, double pc0) = _worldToGridFloat(pac.position);
      final double spR = spawnPointHazard.$1;
      final double spC = spawnPointHazard.$2;
      final bool inPocketRows = pr0 >= spR - 3.6 && pr0 <= spR - 1.4;
      final bool inLeftPocket =
          inPocketRows && pc0 >= spC - 4.25 && pc0 <= spC - 1.2;
      final bool inRightPocket =
          inPocketRows && pc0 >= spC + 1.2 && pc0 <= spC + 4.25;
      if (inLeftPocket || inRightPocket) {
        final int spRi = spR.round();
        final int spCi = spC.round();
        // Check if any active ghost is currently inside this same cage pocket
        // (including the drop-hole at row spR-1): if so, abort `cageGrab` and
        // immediately `cageExit` outward instead of rolling straight into it.
        bool ghostInSamePocket = false;
        for (final ({
              double r,
              double c,
              double vx,
              double vy,
              bool isSpawning,
              double landInSec,
            })
            g
            in simGhosts) {
          if (g.isSpawning) continue;
          if (g.r >= spR - 4.2 && g.r <= spR - 0.4) {
            if (inLeftPocket && g.c >= spC - 5.2 && g.c <= spC - 0.8) {
              ghostInSamePocket = true;
              break;
            }
            if (inRightPocket && g.c >= spC + 0.8 && g.c <= spC + 5.2) {
              ghostInSamePocket = true;
              break;
            }
          }
        }
        bool hasSidePellet = false;
        if (!ghostInSamePocket) {
          for (final SolverPellet pel in _currentPellets()) {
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
            final bool overPit = pc0 >= spC - 2.7;
            targetAngle = overPit
                ? (-102.0 * pi / 180.0)
                : (-72.0 * pi / 180.0);
          } else {
            final bool overPit = pc0 <= spC + 2.7;
            targetAngle = overPit ? (102.0 * pi / 180.0) : (72.0 * pi / 180.0);
          }
        } else {
          // Exit outward to col 10 / col 19: hug ceiling over the pit and
          // rotate strictly through 180 deg (UP), then tilt slightly down
          // (+/-68 deg) once back over solid floor.
          if (inLeftPocket) {
            final bool nearPit = pc0 >= spC - 2.8;
            targetAngle = nearPit ? (102.0 * pi / 180.0) : (68.0 * pi / 180.0);
            if (nearPit) {
              rotDir = arcThroughUp(_currentAngle, targetAngle);
            }
          } else {
            final bool nearPit = pc0 <= spC + 2.8;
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
    final double hungerSecMicro = _elapsedSec - _lastPelletEatSec;
    final bool lureWindow =
        !(_adapter.homingGhosts && _adapter.multipleSpawningGhosts) &&
        hungerSecMicro >= 6.0 &&
        remPelletsMicro <= 8 &&
        (hungerSecMicro % 5.0) < 2.4 &&
        simGhosts.isNotEmpty;
    double lureR = wpR;
    double lureC = wpC;
    if (lureWindow && _lockedBlockCells.isNotEmpty) {
      double bestTipDist = -1;
      for (final (int br, int bc) in _lockedBlockCells) {
        final double dR = br - pacR0;
        final double dC = _wrappedDcAt(bc - pacC0, br.toDouble(), pacR0);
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
      for (final ({
            double r,
            double c,
            double vx,
            double vy,
            bool isSpawning,
            double landInSec,
          })
          g
          in simGhosts) {
        if (g.isSpawning) continue;
        final double dr = g.r - lureR;
        final double dc = _wrappedDcAt(g.c - lureC, g.r, lureR);
        if (dr * dr + dc * dc <= 6.5 * 6.5) {
          ghostNearLureTarget = true;
          break;
        }
      }
    }
    final bool lureActive = lureWindow && ghostNearLureTarget;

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
      for (final ({
            double r,
            double c,
            double vx,
            double vy,
            bool isSpawning,
            double landInSec,
          })
          g
          in simGhosts) {
        meanR += g.r;
        meanC += g.c;
      }
      meanR /= simGhosts.length;
      meanC /= simGhosts.length;
      for (final ({
            double r,
            double c,
            double vx,
            double vy,
            bool isSpawning,
            double landInSec,
          })
          g
          in simGhosts) {
        initSpread += sqrt(
          (g.r - meanR) * (g.r - meanR) + (g.c - meanC) * (g.c - meanC),
        );
      }
      initSpread /= simGhosts.length;
    }

    final double simGrav = _simGravityBlocks;
    final bool homingDrainDown =
        _adapter.homingGhosts && _lastMacroPhase != 'bot' && pacR0 <= 11.0;
    final bool homingDrainUp =
        _adapter.homingGhosts && _lastMacroPhase == 'bot' && pacR0 >= 17.5;
    final bool homingCanFunnel = homingDrainDown || homingDrainUp;
    // Homing-level precomputed context for MPC:
    // 1) Same-half active ghosts (so trapped other-half pack doesn't mask local threats).
    // 2) Nearby pellets (so safe REPOSITION picks forward, pellet-eating escapes).
    // 3) Imminent next homing spawn position (so MPC never dwells/loops onto it).
    final double splitRow = _rows * 0.5;
    final bool pacInTopHalf = pacR0 < splitRow;
    final List<SolverGhost> belowGhostsSrc;
    if (_adapter.homingGhosts) {
      final List<SolverGhost> sameHalf = <SolverGhost>[];
      for (final SolverGhost g in dangerGhosts) {
        if ((_worldToGridFloat(g.position).$1 < splitRow) == pacInTopHalf) {
          sameHalf.add(g);
        }
      }
      belowGhostsSrc = sameHalf.isNotEmpty ? sameHalf : dangerGhosts;
    } else {
      belowGhostsSrc = dangerGhosts;
    }
    final int belowCount = belowGhostsSrc.length;
    if (_belowGhostR.length < belowCount) {
      _belowGhostR = Float64List(belowCount);
      _belowGhostC = Float64List(belowCount);
    }
    for (int i = 0; i < belowCount; i++) {
      final (double gr, double gc) = _worldToGridFloat(
        belowGhostsSrc[i].position,
      );
      _belowGhostR[i] = gr;
      _belowGhostC[i] = gc;
    }
    final double seekGxUnit = -sin(seekAngle);
    final double seekGyUnit = cos(seekAngle);

    int nearbyPelletCount = 0;
    if (_adapter.homingGhosts) {
      final List<SolverPellet> allPellets = _currentPellets();
      if (_nearbyPelletR.length < allPellets.length) {
        _nearbyPelletR = Float64List(allPellets.length);
        _nearbyPelletC = Float64List(allPellets.length);
      }
      for (final SolverPellet p in allPellets) {
        final (double prP, double pcP) = _worldToGridFloat(p.position);
        final double dr = prP - pacR0;
        if (dr.abs() > 10.0) continue;
        final double dc = _wrappedDc(pcP - pacC0);
        if (dr * dr + dc * dc <= 100.0) {
          _nearbyPelletR[nearbyPelletCount] = prP;
          _nearbyPelletC[nearbyPelletCount] = pcP;
          nearbyPelletCount++;
        }
      }
    }
    (double, double)? imminentSpawnPos;
    if (_adapter.homingGhosts &&
        _adapter.multipleSpawningGhosts &&
        _adapter.ghostSpawnTimerLength > 0 &&
        _timeToNextHomingSpawnSec <= 0.60) {
      final double tSpawn = _timeToNextHomingSpawnSec.clamp(0.0, 0.60);
      final double predR = (pacR0 + _pacVelBlocks.y * tSpawn).clamp(
        0.5,
        _rows - 1.5,
      );
      double predC = pacC0 + _pacVelBlocks.x * tSpawn;
      if (predC < 0) {
        predC += _cols;
      } else if (predC >= _cols) {
        predC -= _cols;
      }
      imminentSpawnPos = (predR, predC);
    }
    bool spawningNearPac = false;
    for (final ({
          double r,
          double c,
          double vx,
          double vy,
          bool isSpawning,
          double landInSec,
        })
        sg
        in simGhosts) {
      if (sg.isSpawning && sg.landInSec <= 0.80) {
        final double sdr = sg.r - pacR0;
        final double sdc = _wrappedDc(sg.c - pacC0);
        if (sqrt(sdr * sdr + sdc * sdc) <= 4.2) {
          spawningNearPac = true;
          break;
        }
      }
    }

    // 2-point line-of-sight wall check (1/3 and 2/3 along segment).
    bool segmentOpen(double r1, double c1, double r2, double c2) {
      final double dr = r2 - r1;
      final double dc = _wrappedDc(c2 - c1);
      return _isGridFloatPassable(r1 + dr / 3.0, c1 + dc / 3.0) &&
          _isGridFloatPassable(r1 + dr * (2.0 / 3.0), c1 + dc * (2.0 / 3.0));
    }

    // Detects when two bodies are around a single open 90-degree L-corner
    // within physical corner-collision / imminent T-bone range (< 2.45 blocks)
    // so MPC never adds the +4.0 parallel wall bonus to an actual corner hit,
    // without triggering false evades for ghosts 3+ blocks away around a bend.
    bool aroundCornerOpen(double r1, double c1, double r2, double c2) {
      final double dr = (r2 - r1).abs();
      final double dc = _wrappedDc(c2 - c1).abs();
      if (dr * dr + dc * dc >= 2.55 * 2.55) {
        return false;
      }
      final int r1i = r1.round().clamp(0, _rows - 1);
      final int r2i = r2.round().clamp(0, _rows - 1);
      final int c1i = ((c1.round() % _cols) + _cols) % _cols;
      final int c2i = ((c2.round() % _cols) + _cols) % _cols;
      bool legOpen(int ra, int ca, int rb, int cb) {
        if (!_passable[rb][cb]) return false;
        final int mr = (ra + rb) ~/ 2;
        final int dci = _wrappedDc((cb - ca).toDouble()).round();
        final int mc = (((ca + (dci ~/ 2)) % _cols) + _cols) % _cols;
        return _passable[mr][mc];
      }

      return (_passable[r1i][c2i] &&
              legOpen(r1i, c1i, r1i, c2i) &&
              legOpen(r2i, c2i, r1i, c2i)) ||
          (_passable[r2i][c1i] &&
              legOpen(r1i, c1i, r2i, c1i) &&
              legOpen(r2i, c2i, r2i, c1i));
    }

    // Full straight-ray passability check along a corridor so the speed-brake
    // penalty never fires for ghosts sitting behind solid walls.
    bool rayClear(double r0, double c0, double r1, double c1) {
      final double dr = r1 - r0;
      final double dc = _wrappedDc(c1 - c0);
      final int steps = max(2, max(dr.abs(), dc.abs()).ceil());
      for (int k = 1; k < steps; k++) {
        final double t = k / steps;
        if (!_isGridFloatPassable(r0 + dr * t, c0 + dc * t)) {
          return false;
        }
      }
      return true;
    }

    // Precompute initial-corridor fast-approach threat once per tick (outside
    // evalRollout) so candidate scoring doesn't repeat rayClear 300x/tick.
    double initAheadThreat = 0.0;
    double initVux0 = 0.0;
    double initVuy0 = 0.0;
    if (_adapter.homingGhosts &&
        _lastSpeedBlocksPerSec > 7.0 &&
        simGhosts.isNotEmpty) {
      initVux0 = _pacVelBlocks.x / _lastSpeedBlocksPerSec;
      initVuy0 = _pacVelBlocks.y / _lastSpeedBlocksPerSec;
      final double initLookahead = (_lastSpeedBlocksPerSec * 0.90 + 2.5).clamp(
        8.0,
        16.0,
      );
      for (int i = 0; i < simGhosts.length; i++) {
        if (simGhosts[i].isSpawning) continue;
        final double dc = _wrappedDc(simGhosts[i].c - pacC0);
        final double dr = simGhosts[i].r - pacR0;
        final double along = dc * initVux0 + dr * initVuy0;
        final double perp = (dc * (-initVuy0) + dr * initVux0).abs();
        if (along > 0.5 &&
            along <= initLookahead &&
            perp <= 1.35 &&
            rayClear(pacR0, pacC0, simGhosts[i].r, simGhosts[i].c)) {
          final double urgency = ((initLookahead - along) / initLookahead)
              .clamp(0.25, 1.0);
          initAheadThreat += (_lastSpeedBlocksPerSec - 6.5) * 20.0 * urgency;
        }
      }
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
      double safScore,
      double hiScore,
      double flowScore,
      double blkScore,
      double predPacR,
      double predPacC,
      double predGhostR,
      double predGhostC,
    })
    evalRollout(double firstAngle, double secondAngle, {int rotDir = 0}) {
      final double off = smallAngle(firstAngle - seekAngle);
      double pr = pacR0;
      double pc = pacC0;
      double pvx = _pacVelBlocks.x;
      double pvy = _pacVelBlocks.y;

      final int nG = simGhosts.length;
      if (_simGr.length < nG) {
        _simGr = Float64List(nG);
        _simGc = Float64List(nG);
        _simGvx = Float64List(nG);
        _simGvy = Float64List(nG);
      }
      final Float64List gr = _simGr;
      final Float64List gc = _simGc;
      final Float64List gvx = _simGvx;
      final Float64List gvy = _simGvy;
      for (int i = 0; i < nG; i++) {
        final ({
          double r,
          double c,
          double vx,
          double vy,
          bool isSpawning,
          double landInSec,
        })
        sg = simGhosts[i];
        gr[i] = sg.r;
        gc[i] = sg.c;
        gvx[i] = sg.vx;
        gvy[i] = sg.vy;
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
      final int halfSteps = MazeSolver._simSteps ~/ 2;
      final bool isHoming = _adapter.homingGhosts;
      final double simDt = MazeSolver._simDt;
      final int cols = _cols;
      final double halfCols = cols * 0.5;
      double maxSpd2 = pvx * pvx + pvy * pvy;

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
          -MazeSolver._evadeAngularSpeed * simDt,
          MazeSolver._evadeAngularSpeed * simDt,
        );
        final double midAngle = smallAngle(simAngle + angStep * 0.5);
        simAngle = smallAngle(simAngle + angStep);
        // Average gravity over the midpoint and end of the rotation step so
        // fast turns cannot skip over +/-180 deg (UP) or 0 deg (DOWN).
        final double stepGx = -0.5 * (sin(midAngle) + sin(simAngle)) * simGrav;
        final double stepGy = 0.5 * (cos(midAngle) + cos(simAngle)) * simGrav;

        pvx = (pvx + stepGx * simDt).clamp(
          -MazeSolver._simMaxSpeedBlocks,
          MazeSolver._simMaxSpeedBlocks,
        );
        pvy = (pvy + stepGy * simDt).clamp(
          -MazeSolver._simMaxSpeedBlocks,
          MazeSolver._simMaxSpeedBlocks,
        );
        final double prevPr = pr;
        final double prevPc = pc;
        bool pacBlockedX = false;
        bool pacBlockedY = false;

        if (isHoming && pvy.abs() > pvx.abs()) {
          // Dominant Y axis first so fast vertical motion doesn't drift across
          // a T-junction .5 rounding boundary and falsely zero out pvy.
          final double nextPr = pr + pvy * simDt;
          if (_isGridFloatPassable(nextPr, pc)) {
            pr = nextPr;
          } else if (pvy.abs() > 2.0) {
            final int nearC = pc.round();
            int altC = pc < nearC ? nearC - 1 : nearC + 1;
            if (altC < 0) altC += cols;
            if (altC >= cols) altC -= cols;
            double dcAlt = pc - altC;
            if (dcAlt > halfCols) dcAlt -= cols;
            if (dcAlt < -halfCols) dcAlt += cols;
            if (dcAlt.abs() <= 0.62 &&
                _isGridFloatPassable(nextPr, altC.toDouble())) {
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
          if (_isGridFloatPassable(pr, nextPc)) {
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
          if (_isGridFloatPassable(pr, nextPc)) {
            pc = nextPc;
            if (stepWrapped) {
              wrappedPortal = true;
            }
          } else if (isHoming && pvx.abs() > 2.0) {
            final int nearR = pr.round();
            final int altR = pr < nearR ? nearR - 1 : nearR + 1;
            if ((pr - altR).abs() <= 0.62 &&
                _isGridFloatPassable(altR.toDouble(), nextPc)) {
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
          if (_isGridFloatPassable(nextPr, pc)) {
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
        if ((pc - prevPc).abs() + (pr - prevPr).abs() < 0.08) {
          pacBlockedSteps++;
          if (s < halfSteps) {
            stage1BlockedSteps++;
          }
        }

        final double stepT = (s + 1) * simDt;
        for (int i = 0; i < nG; i++) {
          final double prevGr = gr[i];
          final double prevGc = gc[i];
          final double landIn = simGhosts[i].landInSec;
          final bool activeNow = !simGhosts[i].isSpawning || stepT >= landIn;
          if (activeNow) {
            gvx[i] = (gvx[i] + stepGx * simDt).clamp(
              -MazeSolver._simMaxSpeedBlocks,
              MazeSolver._simMaxSpeedBlocks,
            );
            gvy[i] = (gvy[i] + stepGy * simDt).clamp(
              -MazeSolver._simMaxSpeedBlocks,
              MazeSolver._simMaxSpeedBlocks,
            );
            bool blockedX = false;
            bool blockedY = false;
            final bool yFirst = isHoming && gvy[i].abs() > gvx[i].abs();
            for (int axisPass = 0; axisPass < 2; axisPass++) {
              final bool doY = yFirst ? (axisPass == 0) : (axisPass == 1);
              if (doY) {
                final double nextGr = gr[i] + gvy[i] * simDt;
                if (_isGridFloatPassable(nextGr, gc[i])) {
                  gr[i] = nextGr;
                } else {
                  gvy[i] = 0;
                  blockedY = true;
                }
              } else {
                double nextGc = gc[i] + gvx[i] * simDt;
                if (nextGc < 0) {
                  nextGc += cols;
                } else if (nextGc >= cols) {
                  nextGc -= cols;
                }
                if (_isGridFloatPassable(gr[i], nextGc)) {
                  gc[i] = nextGc;
                } else {
                  gvx[i] = 0;
                  blockedX = true;
                }
              }
            }
            if (s == MazeSolver._simSteps - 1 && blockedX && blockedY) {
              pinnedGhosts++;
            }
          }
          if (s == 2 && i == 0) {
            predGhostR = gr[0];
            predGhostC = gc[0];
          }

          // For flying/spawning ghosts, skip collision checks well before
          // landing ONLY when Pacman is moving away from the landing cell.
          // If Pacman turns back toward the landing spot, treat it as lethal
          // immediately so MPC never reverses into a ghost about to land.
          final double dr = pr - gr[i];
          final double dc = _wrappedDcAt(pc - gc[i], pr, gr[i]);
          double sep = sqrt(dr * dr + dc * dc);
          // On homing levels also check mid-step closest approach so high-speed
          // opposing bodies can't tunnel past each other across a 0.09s step.
          if (_adapter.homingGhosts && activeNow && sep < 4.5) {
            final double midDr = (prevPr + pr) * 0.5 - (prevGr + gr[i]) * 0.5;
            final double midDc = _wrappedDcAt(
              (prevPc + pc) * 0.5 - (prevGc + gc[i]) * 0.5,
              pr,
              gr[i],
            );
            final double midSep = sqrt(midDr * midDr + midDc * midDc);
            if (midSep < sep) {
              sep = midSep;
            }
          }
          if (simGhosts[i].isSpawning && stepT < landIn - 0.14) {
            final double initDr = pacR0 - simGhosts[i].r;
            final double initDc = _wrappedDcAt(
              pacC0 - simGhosts[i].c,
              pacR0,
              simGhosts[i].r,
            );
            final double initSep = sqrt(initDr * initDr + initDc * initDc);
            final bool landingSoon =
                !_adapter.homingGhosts || stepT >= landIn - 0.50;
            final bool movingIntoLanding =
                landingSoon && sep < initSep - 0.25 && sep < 2.2;
            if (!movingIntoLanding) {
              continue;
            }
          }
          final bool midOpen =
              sep >= 6.0 ||
              segmentOpen(pr, pc, gr[i], gc[i]) ||
              (_adapter.homingGhosts &&
                  (sep < 2.0 || aroundCornerOpen(pr, pc, gr[i], gc[i])));
          if (_adapter.homingGhosts && activeNow && midOpen && sep < 2.02) {
            if (!collided) {
              collided = true;
              firstCollisionStep = s;
            }
          }
          if (sep < 5.0 && !midOpen) {
            sep += 4.0;
          } else if (sep < 4.0 && midOpen) {
            // Corridor-graph danger: a ghost in the same straight open
            // corridor with gravity/velocity pulling it toward Pacman is much
            // more lethal than one around a corner. Keep the margin modest
            // since the 0.9s rollout already integrates both velocities.
            final bool sameCorridor = dr.abs() < 0.85 || dc.abs() < 0.85;
            if (sameCorridor) {
              final double gravToward =
                  (pc - gc[i]) * stepGx + (pr - gr[i]) * stepGy;
              // True closing speed (blocks/s): since dc = pc - gc[i] points
              // from ghost to Pacman, closing speed is ((gvx - pvx) * dc +
              // (gvy - pvy) * dr) / sep (positive when approaching).
              final double velClosing = sep > 1e-4
                  ? (((gvx[i] - pvx) * dc + (gvy[i] - pvy) * dr) / sep)
                  : 0.0;
              final bool pacBlockedAlongCorridor =
                  (dr.abs() < 0.85 && pacBlockedX) ||
                  (dc.abs() < 0.85 && pacBlockedY);
              if (_adapter.homingGhosts) {
                // Keep subtraction bounded so we never flatten a survivable
                // near-miss (1.9) down to the same 0.2 floor as a collision.
                if (velClosing > 1.0 ||
                    (gravToward > 0 && pacBlockedAlongCorridor)) {
                  final double extra = velClosing > 4.0
                      ? ((velClosing - 4.0) * 0.03).clamp(0.0, 0.25)
                      : 0.0;
                  sep = max(sep * 0.72, sep - (0.20 + extra));
                } else if (gravToward > 0) {
                  sep = max(sep * 0.85, sep - 0.10);
                }
              } else {
                if (velClosing > 0.8 ||
                    (gravToward > 0 && pacBlockedAlongCorridor)) {
                  final double speedExtra = velClosing > 3.0
                      ? ((velClosing - 3.0) * 0.08).clamp(0.0, 1.0)
                      : 0.0;
                  sep = max(0.2, sep - (0.35 + speedExtra));
                } else if (gravToward > 0) {
                  sep = max(0.2, sep - 0.15);
                }
              }
            }
          }
          if (sep < minSep) {
            minSep = sep;
            minSepFromSpawning = simGhosts[i].isSpawning;
          }
        }

        if (spawnPointHazard != null && s <= 5 && _adapter.useScriptedOpening) {
          final double dr = pr - spawnPointHazard.$1;
          final double dc = pc - spawnPointHazard.$2;
          final double rawDist = sqrt(dr * dr + dc * dc);
          final bool spawnAbovePac =
              remPelletsMicro > 6 &&
              (spawnPointHazard.$1 - pr) * stepGy +
                      (spawnPointHazard.$2 - pc) * stepGx <=
                  0;
          final double directThresh = remPelletsMicro <= 6 ? 1.1 : 1.8;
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
      double candBelowRatio = 1.0;
      double nextSeekBelowRatio = 1.0;
      if (belowCount > 0) {
        double candBelowW = 0.0;
        double seekBelowW = 0.0;
        double totalW = 0.0;
        for (int i = 0; i < belowCount; i++) {
          final double dx = _belowGhostC[i] - pc;
          final double dy = _belowGhostR[i] - pr;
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
      double aboveGhostsScore = 0;
      for (int i = 0; i < nG; i++) {
        final double dc = _wrappedDc(gc[i] - pc);
        final double dr = gr[i] - pr;
        final double dist = sqrt(dr * dr + dc * dc);
        if (dist > 0.1) {
          final double belowAlign = (dc * unitGx + dr * unitGy) / dist;
          double weight = 1.0 / (1.0 + dist * 0.25);
          if (_adapter.homingGhosts) {
            final bool sameHalf = (gr[i] < splitRow) == (pr < splitRow);
            weight *= sameHalf ? 1.8 : 0.45;
          }
          aboveGhostsScore += belowAlign * weight;
        }
      }

      double endMinSep = 99.9;
      for (int i = 0; i < nG; i++) {
        final double dr = gr[i] - pr;
        final double dc = _wrappedDc(gc[i] - pc);
        double sep = sqrt(dr * dr + dc * dc);
        if (sep < 5.0 &&
            !segmentOpen(pr, pc, gr[i], gc[i]) &&
            !(_adapter.homingGhosts &&
                (sep < 2.0 || aroundCornerOpen(pr, pc, gr[i], gc[i])))) {
          sep += 4.0;
        }
        if (sep < endMinSep) {
          endMinSep = sep;
        }
      }

      if (_adapter.homingGhosts && collided) {
        // Never reward post-collision pass-through separation in a ghost-
        // permeable rollout; always prefer avoiding collision (or delaying it).
        endMinSep = min(endMinSep, minSep);
      }

      double score = 0;
      if (_adapter.homingGhosts && collided) {
        score -= 1500.0 - firstCollisionStep * 40.0;
      }
      final double closePenalty = gSteps <= 5 ? 140.0 : 75.0;
      if (minSep < 2.2) {
        if (_adapter.homingGhosts) {
          // Monotonic safety cliff: strictly worse than minSep == 2.2
          // (`-closePenalty * 2.3`), using a negative escape deficit instead
          // of a positive bonus so MPC never prefers grazing at minSep=2.0
          // over a safe minSep=5.0 trajectory.
          score -= closePenalty * 2.3;
          score -= 1200.0 * (2.2 - minSep);
          if (endMinSep < 99.0) {
            score -= max(0.0, 6.0 - endMinSep) * 180.0;
          }
        } else {
          score -= 1200.0 * (2.2 - minSep);
          // Strong escape gradient: when already close, maximizing final
          // separation is the #1 priority (prevents stalling at minSep=0).
          if (endMinSep < 99.0) {
            score += min(endMinSep, 6.0) * 180.0;
          }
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
        final double dc = _wrappedDcAt(gc[i] - pc, gr[i], pr);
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

      final double safScore = score;

      // Emergency Evade vs High-Ground split: when minSep < 2.2, focus 100%
      // on escape distance & open exits instead of belowRatio.
      final double belowWeight = minSep < 2.2
          ? 0.0
          : (minSep < 3.5 ? 0.25 : 1.0);
      score += candBelowRatio * 14.0 * belowWeight;
      score += nextSeekBelowRatio * 14.0 * belowWeight;
      score += aboveGhostsScore * 14.0 * belowWeight;

      // Inverted high ground in 'bot' phase (all multi-spawner levels L3-L10):
      // once the top half is 100% clean AND Pacman has descended into the
      // bottom half (`pacR0 >= 14.0`), strongly reward holding gravity UP
      // (unitGy < -0.20) and penalize tilting DOWN (unitGy > 0.25) on
      // non-homing levels so ghosts stay permanently packed in the empty top
      // half (rows 0..10) instead of dumping back down onto Pacman.
      if (_lastMacroPhase == 'bot' &&
          pacR0 >= 14.0 &&
          _adapter.multipleSpawningGhosts &&
          nG > 0 &&
          belowWeight > 0) {
        final bool homingTopClean = _adapter.homingGhosts && _lastTopRem == 0;
        if (unitGy < -0.20) {
          int topTrapped = 0;
          for (int i = 0; i < nG; i++) {
            if (gr[i] < 11.0) topTrapped++;
          }
          final double baseUp = _adapter.homingGhosts
              ? (homingTopClean ? 10.0 : 0.0)
              : 12.0;
          final double scaleUp = _adapter.homingGhosts ? 10.0 : 14.0;
          score += (baseUp + (topTrapped / nG) * scaleUp) * belowWeight;
        } else if (unitGy > 0.25 && minSep >= 2.2) {
          if (!_adapter.homingGhosts) {
            score -= 22.0 * belowWeight;
          } else if (homingTopClean) {
            score -= 10.0 * belowWeight;
          }
        }
      }

      // Mirror rule for 'open' / 'top' phase on multi-spawner levels:
      // while Pacman is sweeping the top half, keep gravity tilted DOWN so
      // ghosts stay below instead of getting sucked up col 7 / col 22 onto
      // row 5. Keep the bias softer on homing levels so Pacman can still climb
      // cleanly to row 1 when safe.
      if ((_lastMacroPhase == 'open' || _lastMacroPhase == 'top') &&
          _adapter.multipleSpawningGhosts &&
          pacR0 <= 10.5 &&
          nG > 0 &&
          belowWeight > 0) {
        if (unitGy > 0.20) {
          score += (_adapter.homingGhosts ? 10.0 : 14.0) * belowWeight;
        } else if (unitGy < -0.20 && minSep >= 2.2) {
          score -= (_adapter.homingGhosts ? 10.0 : 18.0) * belowWeight;
        }
      }

      // Stay in the bottom half during 'bot' phase on non-homing multi-spawner
      // levels: avoid evading all the way back up into the empty, ghost-filled
      // top half (`pr < 13.0`) unless in an immediate collision emergency.
      if (_lastMacroPhase == 'bot' &&
          _adapter.multipleSpawningGhosts &&
          !_adapter.homingGhosts &&
          pacR0 >= 14.0 &&
          pr < 13.0 &&
          minSep >= 1.8) {
        score -= (13.0 - pr) * 16.0;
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

      // Column-drain progress reward on homing levels (L7-L10): reward
      // rollouts (including 2-stage MPC nudge->drop combos) that slide nearby
      // same-half ghosts onto a vertical drain highway (col 7 / col 22) and
      // drop them away from Pacman's half.
      double drainProgressScore = 0;
      if (homingCanFunnel && nG > 0 && belowWeight > 0) {
        for (int i = 0; i < nG; i++) {
          if (simGhosts[i].isSpawning) continue;
          final bool inSameHalf = homingDrainDown
              ? simGhosts[i].r <= 11.5
              : simGhosts[i].r >= 17.5;
          if (!inSameHalf) continue;
          final double idr = simGhosts[i].r - pacR0;
          final double idc = _wrappedDc(simGhosts[i].c - pacC0);
          if (sqrt(idr * idr + idc * idc) > 14.0) continue;
          final int initDc = _drainDcAt(
            simGhosts[i].r.round(),
            simGhosts[i].c.round(),
            down: homingDrainDown,
          );
          final int endDc = _drainDcAt(
            gr[i].round(),
            gc[i].round(),
            down: homingDrainDown,
          );
          final double awayMove = homingDrainDown
              ? (gr[i] - simGhosts[i].r)
              : (simGhosts[i].r - gr[i]);
          if ((initDc == 0 || endDc == 0) && awayMove > 0.8) {
            drainProgressScore += awayMove.clamp(0.0, 8.0) * 5.0;
            final bool escapedHalf = homingDrainDown
                ? gr[i] > 12.0
                : gr[i] < 17.0;
            if (escapedHalf) {
              drainProgressScore += 18.0;
            }
          } else if (initDc.abs() <= 5 && endDc.abs() < initDc.abs()) {
            drainProgressScore += (initDc.abs() - endDc.abs()) * 6.0;
            if (endDc == 0) {
              drainProgressScore += 10.0;
            }
          }
        }
        score += drainProgressScore.clamp(0.0, 60.0) * belowWeight;
      }

      // Tactical L-corner anchor: if Pacman is safely pinned into an L-corner
      // (walled on both X and Y) while ghosts are falling/sliding further below
      // Pacman, waive the wall-pinning penalty and reward herding the ghosts
      // into position without moving Pacman. On homing levels allow only a
      // brief (<= 0.35s) corner funnel when it actually aligns/drops a ghost
      // into a drain column and no spawn is landing nearby.
      final bool nearFixedSpawner =
          spawnPointHazard != null &&
          ((pacR0 - spawnPointHazard.$1).abs() +
                  (pacC0 - spawnPointHazard.$2).abs()) <=
              7.0;
      bool tacticalLCorner = false;
      if (!_adapter.homingGhosts &&
          !nearFixedSpawner &&
          hungerSecMicro < 2.5 &&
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
      } else if (_adapter.homingGhosts &&
          _adapter.ghostSpawnTimerLength > 3 &&
          homingCanFunnel &&
          !spawningNearPac &&
          _funnelCooldownSec <= 0 &&
          _funnelPauseSec < 0.35 &&
          pacLCornerSteps >= 3 &&
          minSep >= 3.2 &&
          drainProgressScore >= 12.0) {
        tacticalLCorner = true;
        score += 18.0;
      }

      double lureGain = 0;
      if (lureActive && nG > 0) {
        final bool lureBottom = lureR >= _rows * 0.6;
        final bool lureTop = lureR <= _rows * 0.4;
        for (int i = 0; i < nG; i++) {
          if (simGhosts[i].isSpawning) continue;
          final double gStartDc = _wrappedDcAt(
            simGhosts[i].c - lureC,
            simGhosts[i].r,
            lureR,
          );
          final double gStartDist = sqrt(
            (simGhosts[i].r - lureR) * (simGhosts[i].r - lureR) +
                gStartDc * gStartDc,
          );
          if (gStartDist > 12.0) continue;
          final double gEndDc = _wrappedDcAt(gc[i] - lureC, gr[i], lureR);
          final double gEndDist = sqrt(
            (gr[i] - lureR) * (gr[i] - lureR) + gEndDc * gEndDc,
          );
          lureGain += (gEndDist - gStartDist) * 35.0;
          if (lureBottom && gr[i] < simGhosts[i].r) {
            lureGain += (simGhosts[i].r - gr[i]) * 25.0;
          } else if (lureTop && gr[i] > simGhosts[i].r) {
            lureGain += (gr[i] - simGhosts[i].r) * 25.0;
          }
        }
        if (minSep >= 2.8 && lureGain > 15.0) {
          tacticalLCorner = true;
        }
      }

      final double hiScore = score - safScore;
      final double beforeBlkScore = score;

      if (!tacticalLCorner) {
        final double blockPenalty = _adapter.homingGhosts ? 45.0 : 25.0;
        score -= pacBlockedSteps * blockPenalty;
        if (pacBlockedSteps >= MazeSolver._simSteps - 1) {
          score -= _adapter.homingGhosts ? 140.0 : 80.0;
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

      // Soft preference against lingering on a non-scripted fixed spawner.
      if (spawnPointHazard != null && !_adapter.useScriptedOpening) {
        final double spDr = pr - spawnPointHazard.$1;
        final double spDc = pc - spawnPointHazard.$2;
        if (spDr * spDr + spDc * spDc < 1.44) {
          score -= 35.0;
        }
      }

      final double blkScorePart1 = score - beforeBlkScore;
      final double beforeFlowScore = score;

      double startDc = pacC0 - wpC;
      if (startDc.abs() > _cols * 0.5) startDc -= startDc.sign * _cols;
      double endDc = pc - wpC;
      if (endDc.abs() > _cols * 0.5) endDc -= endDc.sign * _cols;
      final double startWpDist = sqrt(
        (pacR0 - wpR) * (pacR0 - wpR) + startDc * startDc,
      );
      final double endWpDist = sqrt((pr - wpR) * (pr - wpR) + endDc * endDc);
      if (lureActive) {
        score += lureGain.clamp(-40.0, 220.0);
      } else {
        score += (startWpDist - endWpDist) * 6.0;
        score += cos(off) * 6.0;
      }

      // Deadlock-breaker: if Pacman has been hungry (>= 5s) and nearly
      // stationary (not intentionally pinning to lure a ghost), strongly
      // penalize angles that keep Pacman motionless.
      if (!tacticalLCorner &&
          hungerSecMicro >= 5.0 &&
          _lastSpeedBlocksPerSec < 0.8) {
        final double dispR = pr - pacR0;
        final double dispC = _wrappedDcAt(pc - pacC0, pr, pacR0);
        final double netDisp = sqrt(dispR * dispR + dispC * dispC);
        if (netDisp < 1.2) {
          score -= (1.2 - netDisp) * 250.0;
        }
      }

      // Proven wall-friction stall breaker: if real Forge2D physics has kept
      // Pacman stationary for >= 1.5s (even with a nearby ghost where blind
      // STUCK recovery is suppressed), penalize holding anywhere in the same
      // stalled half-plane (+/-75 deg of `_currentAngle`) since the
      // frictionless rollout may falsely predict sliding motion.
      if (!tacticalLCorner &&
          !lureActive &&
          _stationarySec >= 1.5 &&
          _lastSpeedBlocksPerSec < 0.8) {
        final double sameAngCos = cos(smallAngle(firstAngle - _currentAngle));
        if (sameAngCos > 0.25) {
          score -= 220.0 * (_stationarySec - 1.0).clamp(0.5, 3.0);
        }
      }

      // Homing anti-dwell, predictive next-spawn escape, flow-preserving
      // pellet-aware evasion, and strategic portal-shedding.
      if (_adapter.homingGhosts && !tacticalLCorner) {
        final double dispR = pr - pacR0;
        final double dispC = _wrappedDc(pc - pacC0);
        final double netDisp = sqrt(dispR * dispR + dispC * dispC);
        if (netDisp < 2.2) {
          score -= (2.2 - netDisp) * 35.0;
        } else if (minSep >= 2.3) {
          // Flow-preserving escape: prefer high forward displacement over
          // retreating/stalling when safely evading.
          score += min(netDisp - 2.2, 6.0) * 4.0;
        }
        // Predictive next-spawn avoidance: when a homing ghost is about to
        // lock onto Pacman's position (<= 0.6s), penalize ending near that
        // predicted drop spot so Pacman rockets clear before it lands.
        if (imminentSpawnPos != null) {
          final double idr = pr - imminentSpawnPos.$1;
          final double idc = _wrappedDc(pc - imminentSpawnPos.$2);
          final double iDist = sqrt(idr * idr + idc * idc);
          if (iDist < 2.8) {
            score -= (2.8 - iDist) * 45.0;
          }
        }
        // Pellet-aware forward escape: when safely evading, prefer escape
        // trajectories that sweep uncollected pellets instead of running into
        // empty corners.
        if (minSep >= 2.3 && nearbyPelletCount > 0) {
          int pelletsSwept = 0;
          for (int i = 0; i < nearbyPelletCount; i++) {
            final double pR = _nearbyPelletR[i];
            final double pC = _nearbyPelletC[i];
            final double d1r = midPr - pR;
            final double d1c = _wrappedDc(midPc - pC);
            final double d2r = pr - pR;
            final double d2c = _wrappedDc(pc - pC);
            if (d1r * d1r + d1c * d1c <= 1.69 ||
                d2r * d2r + d2c * d2c <= 1.69) {
              pelletsSwept++;
              if (pelletsSwept >= 2) break;
            }
          }
          score += pelletsSwept * 14.0;
        }
        // Strategic portal-shedding: wrapping through the Row 14 portal
        // teleports Pacman across the board while slamming non-portal ghosts
        // into the outer wall into a tight clump.
        if (_hasPortal &&
            wrappedPortal &&
            minSep >= 2.2 &&
            hungerSecMicro < 3.0 &&
            _homingSameHalfGhosts >= 2) {
          score += 45.0;
        }
      }

      final double flowScore = score - beforeFlowScore;
      final double beforeSpdBrakeScore = score;

      // Crowded-board speed cap & same-corridor collision-course penalty:
      // prevent MPC / evade(hold) from blasting at 15-20 blocks/s down a long
      // corridor straight into a ghost ahead faster than we can brake.
      // On homing levels allow brisker open-corridor flow (13.5) to outrun
      // trailing spawns while still strictly braking for ghosts ahead.
      final double endSpd = sqrt(pvx * pvx + pvy * pvy);
      final double checkSpd = isHoming ? max(endSpd, sqrt(maxSpd2)) : endSpd;
      final double crowdedSpdCap = isHoming
          ? (dangerGhosts.length >= 16 ? 9.5 : 12.5)
          : 8.5;
      final int crowdedGhostMin = isHoming ? 8 : 10;
      if (dangerGhosts.length >= crowdedGhostMin && checkSpd > crowdedSpdCap) {
        score -= (checkSpd - crowdedSpdCap) * 18.0;
      }
      final double corridorBrakeSpd = isHoming ? 6.5 : 7.0;
      if (endSpd > corridorBrakeSpd && nG > 0) {
        final double vux = pvx / endSpd;
        final double vuy = pvy / endSpd;
        final double stopLookahead = (endSpd * 0.85 + 2.0).clamp(7.0, 16.0);
        final double brakeWeight = isHoming ? 32.0 : 24.0;
        for (int i = 0; i < nG; i++) {
          double dc = gc[i] - pc;
          if (dc.abs() > cols * 0.5) dc -= dc.sign * cols;
          final double dr = gr[i] - pr;
          final double along = dc * vux + dr * vuy;
          final double perp = (dc * (-vuy) + dr * vux).abs();
          if (along > 0.5 && along <= stopLookahead && perp <= 1.35) {
            if (isHoming && !rayClear(pr, pc, gr[i], gc[i])) {
              continue;
            }
            final double urgency = ((stopLookahead - along) / stopLookahead)
                .clamp(0.2, 1.0);
            score -= (endSpd - corridorBrakeSpd) * brakeWeight * urgency;
          }
        }
      }
      // Initial-corridor fast-approach guard on homing levels (precomputed
      // once per tick above): penalize stage-1 gravity that fails to brake
      // (neutral or accelerating) when flying fast toward an open-corridor
      // ghost ahead.
      if (initAheadThreat > 0.0) {
        final double gravAlong =
            (-sin(firstAngle)) * initVux0 + cos(firstAngle) * initVuy0;
        if (gravAlong > -0.25) {
          score -= initAheadThreat * (gravAlong + 0.25);
        }
      }
      final double blkScore = blkScorePart1 + (score - beforeSpdBrakeScore);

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
        safScore: safScore,
        hiScore: hiScore,
        flowScore: flowScore,
        blkScore: blkScore,
        predPacR: predPacR,
        predPacC: predPacC,
        predGhostR: predGhostR,
        predGhostC: predGhostC,
      );
    }

    final Object? nearestSimGhostId = nearby.isNotEmpty
        ? nearby.first.$1.id
        : null;
    void recordPred(double pR, double pC, double gR, double gC) {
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

    String fmtRotDir(int rd) => rd < 0 ? 'CW' : (rd > 0 ? 'CCW' : '-');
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
      return '$label:$deg(${fmtRotDir(rd)})'
          '=${sc.round()}(s${s.toStringAsFixed(1)},e${e.toStringAsFixed(1)}'
          ',sf${saf.round()},hi${hi.round()},fl${fl.round()},bk${blk.round()})';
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
        double safScore,
        double hiScore,
        double flowScore,
        double blkScore,
        double predPacR,
        double predPacC,
        double predGhostR,
        double predGhostC,
      })
      r = evalRollout(candAngle, candAngle);

      // Arc-direction evaluation: for large turns (> 80 deg), test both
      // CW (-1) and CCW (+1) rotation arcs and keep the safer swing direction
      // so Pacman never sweeps through a ghost corridor or down into a pit.
      if ((candIdx > 0 ||
              (gSteps <= 6 && (!_adapter.homingGhosts || r.minSep < 3.2))) &&
          smallAngle(candAngle - _currentAngle).abs() > 1.4) {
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
          double safScore,
          double hiScore,
          double flowScore,
          double blkScore,
          double predPacR,
          double predPacC,
          double predGhostR,
          double predGhostC,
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
          double safScore,
          double hiScore,
          double flowScore,
          double blkScore,
          double predPacR,
          double predPacC,
          double predGhostR,
          double predGhostC,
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
        final int remCount = _adapter.pelletsRemaining;
        final bool endgame = remCount <= 10;
        final bool currentlyRepositioning = _mode == _SolverMode.reposition;
        // If the only close hazard is a flying/spawning ghost that seekAngle
        // is already moving well clear of without passing right through it,
        // don't interrupt the pellet sweep. On homing levels require `seekAngle`
        // to actively widen separation (`endMinSep >= 3.2 && endMinSep > minSep + 0.5`)
        // so Pacman never brakes on top of its own spawn, while still evading if
        // turning back toward a landing ghost.
        final bool spawningAlreadyCleared =
            r.minSepFromSpawning &&
            (_adapter.homingGhosts
                ? (gSteps >= 4 &&
                      r.minSep >= 1.5 &&
                      r.endMinSep >= 3.2 &&
                      r.endMinSep > r.minSep + 0.5)
                : (r.minSep >= 1.5 && r.endMinSep >= 2.8));
        _lastSpawnCleared = spawningAlreadyCleared;
        if (!currentlyRepositioning) {
          _sweepElapsed += dt;
          final double speedMargin = _lastSpeedBlocksPerSec * 0.22;
          final double closeThresh = gSteps >= 7
              ? (1.5 + max(0.0, _lastSpeedBlocksPerSec - 5.0) * 0.20)
              : (2.6 + speedMargin);
          final bool dangerClose =
              !spawningAlreadyCleared &&
              (gSteps <= 4 || r.minSep < closeThresh);
          final bool ghostsAboveDanger =
              !endgame &&
              !hungry &&
              !_adapter.homingGhosts &&
              _sweepElapsed >= MazeSolver._minSweepBeforeAboveTriggerSec &&
              (gSteps <= 4 || (gSteps <= 5 && dangerGhosts.length >= 3)) &&
              r.combinedBelowRatio < 0.5 &&
              r.minSep < (3.4 + speedMargin);
          // Explicit Flush & Clear cycle on high-ghost non-homing levels:
          // when ghosts block the target direction, proactively flush them
          // below before sweeping into the region.
          final bool flushNeeded =
              _lastMacroPhase != 'open' &&
              !endgame &&
              !hungry &&
              !_adapter.homingGhosts &&
              dangerGhosts.length >= 12 &&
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
              (_adapter.homingGhosts &&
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
          // Exit REPOSITION swiftly on homing levels (and when hungry) so
          // Pacman never lingers while homing ghosts spawn on its tail.
          final double maxRepoSec = _adapter.homingGhosts
              ? (hungry ? 0.35 : 0.50)
              : (hungry ? 0.7 : MazeSolver._maxRepositionSec);
          final bool timedOutSafely =
              _repositionElapsed >= maxRepoSec &&
              (_adapter.homingGhosts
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
            return seekAngle;
          }
          _lastEmergencyEvade = r.minSep < 2.2;
          _lastMicroReason = lureActive
              ? 'lure'
              : (r.minSepFromSpawning ? 'hold_spn' : 'hold');

          // REPOSITION commitment / hysteresis: if we recently committed to an
          // escape angle and it is still safe and moving (not wall-blocked or
          // stalling with a nearby ghost), hold it instead of oscillating.
          if (_evadeCommitRemaining > 0 && !lureActive) {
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
              double safScore,
              double hiScore,
              double flowScore,
              double blkScore,
              double predPacR,
              double predPacC,
              double predGhostR,
              double predGhostC,
            })
            cRoll = evalRollout(
              _evadeCommitAngle,
              _evadeCommitAngle,
              rotDir: _preferredRotDir,
            );
            final bool breakingStall = _stationarySec >= 1.5;
            final bool stillRotatingToCommit =
                cos(smallAngle(_evadeCommitAngle - _currentAngle)) < 0.866;
            final bool stalledNearGhost =
                !breakingStall &&
                (_adapter.homingGhosts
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
              _lastMpcDebug =
                  '${fmtCand('C', _evadeCommitAngle, _preferredRotDir, cRoll.score, cRoll.minSep, cRoll.endMinSep, cRoll.safScore, cRoll.hiScore, cRoll.flowScore, cRoll.blkScore)}|$seekSummary';
              recordPred(
                cRoll.predPacR,
                cRoll.predPacC,
                cRoll.predGhostR,
                cRoll.predGhostC,
              );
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
          double safScore,
          double hiScore,
          double flowScore,
          double blkScore,
          double predPacR,
          double predPacC,
          double predGhostR,
          double predGhostC,
        })
        r2 = evalRollout(a1, a2, rotDir: dir1);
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

    if (_adapter.homingGhosts && bestTacticalLCorner) {
      _funnelPauseSec += dt;
      _lastFunnelPos.setFrom(pac.position);
      if (_funnelPauseSec >= 0.35) {
        _funnelCooldownSec = 1.6;
      }
    }

    _lastPredMinSep = bestMinSep;
    _lastMpcStage2Angle = bestStage2Angle;
    _lastMpcDebug =
        '${fmtCand('W', bestAngle, bestRotDir, bestScore, bestMinSep, bestEndMinSep, bestSaf, bestHi, bestFl, bestBlk)}|$seekSummary';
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
    return bestAngle;
  }
}
