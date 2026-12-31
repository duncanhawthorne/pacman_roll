part of '../maze_solver.dart';

/// Terminal telemetry logging, per-ghost risk tracking, 2.5s flight-recorder
/// ring buffer, MPC prediction-error measurement, and actionable death analysis.
extension _MazeSolverLogging on MazeSolver {
  static const int _highRiskThresholdPct = 60;
  static const double _riskHistoryWindowSec = 3.0;

  /// Updates MPC rollout vs Forge2D actual position error (`_lastPredPacErr`
  /// and `_lastPredGhostErr`) from predictions made ~0.27s earlier.
  void _updatePredictionError(Vector2 pacPos, List<SolverGhost> dangerGhosts) {
    while (_predHistory.isNotEmpty &&
        _predHistory.first.targetT <= _elapsedSec) {
      final ({
        double targetT,
        double predPacR,
        double predPacC,
        Object? ghostId,
        double predGhostR,
        double predGhostC,
      })
      entry = _predHistory.removeFirst();
      if (_elapsedSec - entry.targetT <= 0.12) {
        final (double curR, double curC) = _worldToGridFloat(pacPos);
        final double dr = curR - entry.predPacR;
        final double dc = _wrappedDc(curC - entry.predPacC);
        _lastPredPacErr = sqrt(dr * dr + dc * dc);
        if (entry.ghostId != null) {
          for (final SolverGhost g in dangerGhosts) {
            if (g.id == entry.ghostId) {
              final (double gr, double gc) = _worldToGridFloat(g.position);
              final double gdr = gr - entry.predGhostR;
              final double gdc = _wrappedDc(gc - entry.predGhostC);
              _lastPredGhostErr = sqrt(gdr * gdr + gdc * gdc);
              break;
            }
          }
        }
      }
    }
  }

  /// Computes a 0..100% threat risk factor for each dangerous ghost based on
  /// distance and closing velocity, records rolling risk history, and caches
  /// the top 3 highest-risk ghosts in `_lastTopThreats`.
  void _updateGhostThreats(Vector2 pacPos, List<SolverGhost> dangerGhosts) {
    final double bw = _adapter.blockWidth;
    final Set<Object> activeSet = _activeGhostIdsBuf;
    _ghostRiskHistory.removeWhere((Object id, _) => !activeSet.contains(id));
    _ghostHighRiskStartSec.removeWhere(
      (Object id, _) => !activeSet.contains(id),
    );

    final List<_GhostThreat> ranked = <_GhostThreat>[];
    final bool useFlat =
        _frameCacheActive && identical(dangerGhosts, _frameDangerGhosts);
    final int nD = useFlat ? _fgDangerCount : dangerGhosts.length;
    final double pacX = pacPos.x;
    final double pacY = pacPos.y;

    for (int i = 0; i < nD; i++) {
      final SolverGhost g = dangerGhosts[i];
      final double gx = useFlat ? _fgDangerX[i] : g.position.x;
      final double gy = useFlat ? _fgDangerY[i] : g.position.y;
      final double dx = _wrappedDxBlocks(pacX, gx, bw);
      final double dy = (gy - pacY) / bw;
      final double distBlocks = sqrt(dx * dx + dy * dy);
      double closing = 0.0;
      if (distBlocks > 1e-4) {
        final double gvx = useFlat
            ? _fgDangerVx[i]
            : (_ghostVelBlocks[g.id]?.x ?? 0.0);
        final double gvy = useFlat
            ? _fgDangerVy[i]
            : (_ghostVelBlocks[g.id]?.y ?? 0.0);
        final double relVx = gvx - _pacVelBlocks.x;
        final double relVy = gvy - _pacVelBlocks.y;
        closing = -((relVx * dx + relVy * dy) / distBlocks);
      }

      double prox = (8.5 - distBlocks) / 7.5;
      if (prox < 0.0) {
        prox = 0.0;
      } else if (prox > 1.0) {
        prox = 1.0;
      }
      double closeBoost = closing / 12.0;
      if (closeBoost < 0.0) {
        closeBoost = 0.0;
      } else if (closeBoost > 0.35) {
        closeBoost = 0.35;
      }
      int riskPct = ((prox * 0.8 + closeBoost) * 100.0).round();
      if (riskPct < 0) {
        riskPct = 0;
      } else if (riskPct > 100) {
        riskPct = 100;
      }

      final Queue<(double, int)> hist = _ghostRiskHistory.putIfAbsent(
        g.id,
        Queue<(double, int)>.new,
      )..addLast((_elapsedSec, riskPct));
      while (hist.isNotEmpty &&
          _elapsedSec - hist.first.$1 > _riskHistoryWindowSec) {
        hist.removeFirst();
      }

      // Risk ~1.0s ago (at 10Hz sampling, at most ~30 entries in 3s).
      int prev1sRisk = hist.first.$2;
      for (final (double ts, int r) in hist) {
        if (_elapsedSec - ts <= 1.0) {
          prev1sRisk = r;
          break;
        }
      }

      // O(1) continuous high-risk duration tracking.
      double highRiskSec = 0.0;
      if (riskPct >= _highRiskThresholdPct) {
        final double startTs = _ghostHighRiskStartSec.putIfAbsent(
          g.id,
          () => _elapsedSec,
        );
        highRiskSec = _elapsedSec - startTs;
        if (highRiskSec < 0.0) {
          highRiskSec = 0.0;
        } else if (highRiskSec > 99.0) {
          highRiskSec = 99.0;
        }
      } else {
        _ghostHighRiskStartSec.remove(g.id);
      }

      final int gr = useFlat ? _fgDangerCellR[i] : _worldToCell(g.position).$1;
      final int gc = useFlat ? _fgDangerCellC[i] : _worldToCell(g.position).$2;
      ranked.add((
        ghost: g,
        x: gc,
        y: gr,
        riskPct: riskPct,
        prev1sRiskPct: prev1sRisk,
        highRiskSec: highRiskSec,
      ));
    }

    ranked.sort(
      (_GhostThreat a, _GhostThreat b) => b.riskPct.compareTo(a.riskPct),
    );
    _lastTopThreats = ranked.take(3).toList();
  }

  /// Classifies a death at the exact collision frame with actionable homing
  /// cause tags (`SELF_SPAWN`, `TBONE`, `SAME_CORR`, `STALL_TRAP`, `PINCER`)
  /// plus killer velocity, half counts, and MPC prediction error.
  String _buildDeathAnalysis(Vector2 pacPos, List<SolverGhost> dangerGhosts) {
    if (dangerGhosts.isEmpty) return '';
    SolverGhost? killer;
    double bestDist = double.infinity;
    final double bw = _adapter.blockWidth;
    for (final SolverGhost g in dangerGhosts) {
      final double d = _wrappedDistBlocks(pacPos, g.position, bw);
      if (d < bestDist) {
        bestDist = d;
        killer = g;
      }
    }
    if (killer == null) return '';

    final (int pr, int pc) = _worldToCell(pacPos);
    final (int kr, int kc) = _worldToCell(killer.position);
    final Vector2 kv = _ghostVelBlocks[killer.id] ?? Vector2.zero();
    final double kSpd = kv.length;
    final double? landT = _ghostLandTimeSec[killer.id];
    final double ageSinceLand = landT != null ? (_elapsedSec - landT) : 99.0;

    int killerRisk = 100;
    int prev1sRisk = 0;
    double highRiskSec = 0.0;
    final Queue<(double, int)>? hist = _ghostRiskHistory[killer.id];
    if (hist != null && hist.isNotEmpty) {
      killerRisk = hist.last.$2;
      prev1sRisk = hist.first.$2;
      for (final (double ts, int r) in hist) {
        if (_elapsedSec - ts <= 1.0) {
          prev1sRisk = r;
          break;
        }
      }
      if (killerRisk >= _highRiskThresholdPct) {
        double firstHighTs = _elapsedSec;
        final List<(double, int)> samples = hist.toList();
        for (int i = samples.length - 1; i >= 0; i--) {
          if (samples[i].$2 >= _highRiskThresholdPct) {
            firstHighTs = samples[i].$1;
          } else {
            break;
          }
        }
        highRiskSec = (_elapsedSec - firstHighTs).clamp(0.0, 99.0);
      }
    }

    int highRiskCount = 0;
    for (final Queue<(double, int)> q in _ghostRiskHistory.values) {
      if (q.isNotEmpty && q.last.$2 >= _highRiskThresholdPct) {
        highRiskCount++;
      }
    }

    // Actionable root-cause classification.
    final bool sameAxis =
        ((kv.x.abs() > kv.y.abs()) ==
            (_pacVelBlocks.x.abs() > _pacVelBlocks.y.abs())) &&
        kSpd > 1.5 &&
        _lastSpeedBlocksPerSec > 1.5;
    final bool perpImpact =
        kSpd > 2.0 &&
        _lastSpeedBlocksPerSec > 2.0 &&
        !sameAxis &&
        (kv.x * _pacVelBlocks.x + kv.y * _pacVelBlocks.y).abs() /
                (kSpd * _lastSpeedBlocksPerSec) <
            0.45;
    final double closingSpd = bestDist > 1e-4
        ? -(((kv.x - _pacVelBlocks.x) *
                      _wrappedDxBlocks(pacPos.x, killer.position.x, bw) +
                  (kv.y - _pacVelBlocks.y) *
                      ((killer.position.y - pacPos.y) / bw)) /
              bestDist)
        : 0.0;

    final String cause;
    if (_adapter.homingGhosts && ageSinceLand <= 2.5) {
      cause = 'SELF_SPAWN(${ageSinceLand.toStringAsFixed(1)}s)';
    } else if (_lowSpeedSec >= 0.45) {
      cause = 'STALL_TRAP(${_lowSpeedSec.toStringAsFixed(1)}s)';
    } else if (perpImpact) {
      cause = 'TBONE';
    } else if (highRiskCount >= 2 && highRiskSec >= 0.8) {
      cause = 'PINCER';
    } else if (sameAxis || closingSpd >= 4.0) {
      cause = 'SAME_CORR(cls=${closingSpd.toStringAsFixed(1)})';
    } else {
      cause = 'ACCIDENT';
    }
    _deathCauses.add(cause.split('(').first);

    return 'death=$cause '
        'hitP=($pc,$pr)v(${_pacVelBlocks.x.toStringAsFixed(1)},${_pacVelBlocks.y.toStringAsFixed(1)}) '
        'k=($kc,$kr)v(${kv.x.toStringAsFixed(1)},${kv.y.toStringAsFixed(1)}) '
        'risk=$killerRisk%(prev1s=$prev1sRisk%,hi=${highRiskSec.toStringAsFixed(1)}s,hiN=$highRiskCount) '
        'half=T(${_lastTopGhosts}g,${_lastTopRem}p)/B(${_lastBotGhosts}g,${_lastBotRem}p) '
        'err=(p${_lastPredPacErr.toStringAsFixed(1)},g${_lastPredGhostErr.toStringAsFixed(1)})';
  }

  /// Formats the top 4 nearest dangerous ghosts with velocity vectors.
  String _formatAllGhosts(
    List<SolverGhost> dangerGhosts,
    Int32List pacBfsDist,
  ) {
    if (dangerGhosts.isEmpty) {
      return '-';
    }
    final int cols = _cols;
    final List<({int x, int y, int d, double vx, double vy})> entries =
        <({int x, int y, int d, double vx, double vy})>[];
    for (final SolverGhost g in dangerGhosts) {
      final (int gr, int gc) = _worldToCell(g.position);
      final (int pr, int pc) = _nearestPassable(gr, gc);
      final int d = pacBfsDist[pr * cols + pc];
      final Vector2? gv = _ghostVelBlocks[g.id];
      entries.add((
        x: gc,
        y: gr,
        d: d >= 0 ? d : 999,
        vx: gv?.x ?? 0.0,
        vy: gv?.y ?? 0.0,
      ));
    }
    entries.sort(
      (
        ({int x, int y, int d, double vx, double vy}) a,
        ({int x, int y, int d, double vx, double vy}) b,
      ) => a.d.compareTo(b.d),
    );
    final Iterable<String> top = entries
        .take(4)
        .map(
          (({int x, int y, int d, double vx, double vy}) e) =>
              '(${e.x},${e.y})v(${e.vx.round()},${e.vy.round()}):${e.d}',
        );
    final String more = entries.length > 4 ? '+${entries.length - 4}' : '';
    return '[${top.join(',')}$more]';
  }

  String _formatSpawningWithEta() {
    final List<({Vector2 pos, double landInSec})> spns =
        _spawningGhostsWithEta();
    if (spns.isEmpty) return '-';
    return '[${spns.map((({Vector2 pos, double landInSec}) s) {
      final (int sr, int sc) = _worldToCell(s.pos);
      return '($sc,$sr)@${s.landInSec.toStringAsFixed(1)}s';
    }).join(',')}]';
  }

  String _formatCompactBlock(List<(int, int)> cells) {
    if (cells.isEmpty) return '-';
    final (int, int) first = cells.first;
    final (int, int) last = cells.last;
    if (cells.length == 1) return '(${first.$2},${first.$1})[1]';
    return '(${first.$2},${first.$1})->(${last.$2},${last.$1})[${cells.length}]';
  }

  String _rotDirLabel() =>
      _preferredRotDir < 0 ? 'CW' : (_preferredRotDir > 0 ? 'CCW' : '-');

  /// Compact 1-line snapshot stored in the 0.1s flight-recorder ring buffer.
  String _formatBlackBoxLine({
    required Vector2 pacPos,
    required List<SolverGhost> dangerGhosts,
    String tag = 'BB',
  }) {
    final double t = _adapter.stopwatchSec;
    final (double prF, double pcF) = _worldToGridFloat(pacPos);
    final int curDeg = (smallAngle(_currentAngle) * 180 / pi).round();
    final int desDeg = (smallAngle(_desiredAngle) * 180 / pi).round();
    final int seekDeg = (smallAngle(_lastSeekAngle) * 180 / pi).round();
    final String modeStr = _mode == _SolverMode.reposition
        ? (_lastEmergencyEvade ? 'evade' : 'repo')
        : _mode.name;
    final double bw = _adapter.blockWidth;
    final List<({double d, int x, int y, int vx, int vy})> near =
        <({double d, int x, int y, int vx, int vy})>[];
    for (final SolverGhost g in dangerGhosts) {
      final double d = _wrappedDistBlocks(pacPos, g.position, bw);
      final (int gr, int gc) = _worldToCell(g.position);
      final Vector2? gv = _ghostVelBlocks[g.id];
      near.add((
        d: d,
        x: gc,
        y: gr,
        vx: (gv?.x ?? 0.0).round(),
        vy: (gv?.y ?? 0.0).round(),
      ));
    }
    near.sort(
      (
        ({double d, int x, int y, int vx, int vy}) a,
        ({double d, int x, int y, int vx, int vy}) b,
      ) => a.d.compareTo(b.d),
    );
    final String nearStr = near.isEmpty
        ? '-'
        : '[${near.take(3).map((({double d, int x, int y, int vx, int vy}) g) => '(${g.x},${g.y})v(${g.vx},${g.vy})@${g.d.toStringAsFixed(1)}').join(',')}]';
    final String spnStr = _formatSpawningWithEta();
    final String crossPart = _lastCrossAhead < 12.0
        ? ',xa=${_lastCrossAhead.toStringAsFixed(1)}'
        : '';
    final String clrPart = _lastSpawnCleared ? ',sClr' : '';
    final String mpcPart = _lastMpcDebug.isEmpty ? '' : ' mpc=[$_lastMpcDebug]';
    final String wpStr = _lastWaypointCell == null
        ? '-'
        : '(${_lastWaypointCell!.$2},${_lastWaypointCell!.$1})';
    final String tgtStr = _lastTargetCell == null
        ? '-'
        : '(${_lastTargetCell!.$2},${_lastTargetCell!.$1})';
    return '[$tag t=${t.toStringAsFixed(2)}s] '
        'p=(${pcF.toStringAsFixed(1)},${prF.toStringAsFixed(1)}) '
        'v=(${_pacVelBlocks.x.toStringAsFixed(1)},${_pacVelBlocks.y.toStringAsFixed(1)}) '
        'wp=$wpStr tgt=$tgtStr ph=$_lastMacroPhase '
        'a=$curDeg->$desDeg(${_rotDirLabel()}) '
        'sk=$seekDeg($_lastSeekReason,lim=${_lastCruiseLimit.toStringAsFixed(1)}$crossPart$clrPart) '
        'm=$modeStr($_lastMicroReason) sep=${_lastPredMinSep.toStringAsFixed(1)}(gSt=$_lastGhostSteps) '
        'err=(p${_lastPredPacErr.toStringAsFixed(1)},g${_lastPredGhostErr.toStringAsFixed(1)}) '
        'spn=$spnStr g=$nearStr$mpcPart';
  }

  void _dumpPendingBlackBox({required int deathNum}) {
    if (_pendingDeathBlackBox.isEmpty) return;
    _adapter.logLine(
      '--- [BLACKBOX L${_adapter.levelNumber} death=$deathNum (last ${_pendingDeathBlackBox.length} frames @ 0.1s)] ---',
    );
    for (final String line in _pendingDeathBlackBox) {
      _adapter.logLine(line);
    }
    _pendingDeathBlackBox = <String>[];
  }

  void _logRunSummary({required bool won}) {
    final double t = max(0.1, _adapter.stopwatchSec);
    final int eaten = max(0, _initialPellets - _adapter.pelletsRemaining);
    final double pps = eaten / t;
    final int evadePct = _elapsedSec > 0.1
        ? ((_totalEvadeSec / _elapsedSec) * 100.0).round()
        : 0;
    final Map<String, int> causeCounts = <String, int>{};
    for (final String c in _deathCauses) {
      causeCounts[c] = (causeCounts[c] ?? 0) + 1;
    }
    final String causesStr = causeCounts.isEmpty
        ? '-'
        : causeCounts.entries
              .map((MapEntry<String, int> e) => '${e.key}:${e.value}')
              .join(',');
    _adapter.logLine(
      '[SLV SUMMARY L${_adapter.levelNumber}] '
      'res=${won ? 'WIN' : 'LOSE'} rem=${_adapter.pelletsRemaining}/$_initialPellets '
      'd=${_adapter.deaths} t=${t.toStringAsFixed(1)}s '
      'pps=${pps.toStringAsFixed(2)} evade=$evadePct% '
      'stall=${_totalStallSec.toStringAsFixed(1)}s sw=$_homingHalfSwitchCount '
      'deaths=[$causesStr]',
    );
  }

  void _log(
    String tag, {
    required Vector2 pacPos,
    required int ghostCount,
    required String ghostsStr,
    String deathAnalysis = '',
  }) {
    final double t = _adapter.stopwatchSec;
    final int rem = _adapter.pelletsRemaining;
    final int d = _adapter.deaths;
    final (int pr, int pc) = _worldToCell(pacPos);
    final String wpStr = _lastWaypointCell == null
        ? '-'
        : '(${_lastWaypointCell!.$2},${_lastWaypointCell!.$1})';
    final String tgtStr = _lastTargetCell == null
        ? '-'
        : '*(${_lastTargetCell!.$2},${_lastTargetCell!.$1})';
    final String blkStr = _formatCompactBlock(_lockedBlockCells);
    final String blk2Str = _formatCompactBlock(_secondaryBlockCells);
    final int curDeg = (smallAngle(_currentAngle) * 180 / pi).round();
    final int desDeg = (smallAngle(_desiredAngle) * 180 / pi).round();
    final int seekDeg = (smallAngle(_lastSeekAngle) * 180 / pi).round();
    final String spnStr = _formatSpawningWithEta();
    final String threatsStr = _lastTopThreats.isEmpty
        ? '-'
        : '[${_lastTopThreats.map((_GhostThreat e) => '(${e.x},${e.y}):${e.riskPct}%(${e.highRiskSec.toStringAsFixed(1)}s)').join(',')}]';
    final String trnStr = _lastStepsToTurn >= 99
        ? '-'
        : '$_lastStepsToTurn${_lastWallStopTurn ? 'W' : 'G'}';
    final String mpc2Str = _lastMpcStage2Angle == null
        ? ''
        : ' mpc2=${(smallAngle(_lastMpcStage2Angle!) * 180 / pi).round()}';
    final String modeStr = _mode == _SolverMode.reposition
        ? (_lastLCornerAnchor
              ? 'lcorner'
              : (_lastFlushActive
                    ? 'flush'
                    : (_lastEmergencyEvade ? 'evade' : 'reposition')))
        : _mode.name;
    final double hngSec = _elapsedSec - _lastPelletEatSec;
    final String deathPart = deathAnalysis.isEmpty ? '' : ' $deathAnalysis';
    final String gaPart = _lastGhostAhead < 90.0
        ? ',ga=${_lastGhostAhead.toStringAsFixed(1)}'
        : '';
    final String xaPart = _lastCrossAhead < 12.0
        ? ',xa=${_lastCrossAhead.toStringAsFixed(1)}'
        : '';
    final String seekInfo =
        'seek=$seekDeg($_lastSeekReason,lim=${_lastCruiseLimit.toStringAsFixed(1)}$gaPart$xaPart)';
    final String sepExtra = _mode == _SolverMode.reposition
        ? '(s=${_lastSeekMinSep.toStringAsFixed(1)},gSt=$_lastGhostSteps'
              '${_evadeCommitRemaining > 0 ? ',cmt=${_evadeCommitRemaining.toStringAsFixed(2)}s' : ''})'
        : '(gSt=$_lastGhostSteps)';
    final int scaredCount = _scaredGhosts().length;
    final String scaredPart = scaredCount > 0 ? ' sc=$scaredCount' : '';
    final String homingPart = _adapter.homingGhosts
        ? ' sh=$_homingSameHalfGhosts/${_homingSameHalfGhosts + _homingOtherHalfGhosts}'
              '${_homingAirlockActive ? '(air)' : ''}'
              ' half=T(${_lastTopGhosts}g,${_lastTopRem}p)/B(${_lastBotGhosts}g,${_lastBotRem}p)'
              ' nxt=${_timeToNextHomingSpawnSec < 50 ? '${_timeToNextHomingSpawnSec.toStringAsFixed(1)}s' : '-'}'
        : '';
    final String mpcPart =
        (_mode == _SolverMode.reposition && _lastMpcDebug.isNotEmpty)
        ? ' mpc=[$_lastMpcDebug]'
        : '';
    _adapter.logLine(
      '[SLV $tag L${_adapter.levelNumber} t=${t.toStringAsFixed(1)}s] '
      'rem=$rem/$_initialPellets d=$d '
      'p=($pc,$pr) wp=$wpStr tgt=$tgtStr ph=$_lastMacroPhase strat=$_lastStrategyTag '
      'q=Q$_lastPacQuad($_lastPacQuadRem) trn=$trnStr '
      'blk=$blkStr blk2=$blk2Str '
      'spd=${_lastSpeedBlocksPerSec.toStringAsFixed(1)}'
      '(${_pacVelBlocks.x.toStringAsFixed(1)},${_pacVelBlocks.y.toStringAsFixed(1)}) '
      'sep=${_lastPredMinSep.toStringAsFixed(1)}$sepExtra '
      'below=$_lastBelowPct% bNext=$_lastNextBelowPct% '
      'hng=${hngSec.toStringAsFixed(1)}s ex=$_lastEscapeExits '
      'err=(p${_lastPredPacErr.toStringAsFixed(1)},g${_lastPredGhostErr.toStringAsFixed(1)}) '
      'a=$curDeg->$desDeg(${_rotDirLabel()})($seekInfo)$mpc2Str '
      'm=$modeStr($_lastMicroReason)$scaredPart$homingPart$mpcPart '
      'threats=$threatsStr$deathPart '
      'spn=$spnStr gn=$ghostCount gs=$ghostsStr',
    );
  }
}
