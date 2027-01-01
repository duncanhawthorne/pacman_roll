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
        final double dx = _MazeSolverMicroGeometry(this)
            ._microWrappedDc((fx[i] - pacWx) / bw);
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
        final double dx = _MazeSolverMicroGeometry(this)
            ._microWrappedDc((g.position.x - pacWx) / bw);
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
        final double dx = _MazeSolverMicroGeometry(this)
            ._microWrappedDc((sX[i] - pacWx) / bw);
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
        final double dx = _MazeSolverMicroGeometry(this)
            ._microWrappedDc((spn.pos.x - pacWx) / bw);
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
        final double dC = _MazeSolverMicroGeometry(this)
            ._microWrappedDcAt(bc - pacC0, br.toDouble(), pacR0);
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
        final double dc = _MazeSolverMicroGeometry(this)._microWrappedDcAt(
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
        final double dc = _MazeSolverMicroGeometry(this)
            ._microWrappedDc(pcP - pacC0);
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
        final double sdc = _MazeSolverMicroGeometry(this)
            ._microWrappedDc(simInitC[i] - pacC0);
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
        final double dc = _MazeSolverMicroGeometry(this)
            ._microWrappedDc(simInitC[i] - pacC0);
        final double dr = simInitR[i] - pacR0;
        final double along = dc * initVux0 + dr * initVuy0;
        if (along > 0.5 && along <= initLookahead) {
          final double perpRaw = dc * (-initVuy0) + dr * initVux0;
          if ((perpRaw < 0 ? -perpRaw : perpRaw) <= 1.35 &&
              _MazeSolverMicroGeometry(this)
                  ._microRayClear(pacR0, pacC0, simInitR[i], simInitC[i])) {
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
      _MazeSolverMicroRollout(this)
          ._evalRollout(candAngle, candAngle, _rollMain);
      _RolloutOut r = _rollMain;

      // Arc-direction evaluation: for large turns (> 80 deg), test both
      // CW (-1) and CCW (+1) rotation arcs and keep the safer swing direction.
      if ((candIdx > 0 || (gSteps <= 6 && (!isHoming || r.minSep < 3.2))) &&
          smallAngle(candAngle - _currentAngle).abs() > 1.4) {
        _MazeSolverMicroRollout(this)
            ._evalRollout(candAngle, candAngle, _rollCw, rotDir: -1);
        _MazeSolverMicroRollout(this)
            ._evalRollout(candAngle, candAngle, _rollCcw, rotDir: 1);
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
            _MazeSolverMicroRollout(this)._evalRollout(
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
        _MazeSolverMicroRollout(this)._evalRollout(a1, a2, r2, rotDir: dir1);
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
