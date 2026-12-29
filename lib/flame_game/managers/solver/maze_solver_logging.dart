part of '../maze_solver.dart';

/// Terminal telemetry logging, per-ghost risk tracking, and death categorisation.
extension _MazeSolverLogging on MazeSolver {
  static const int _highRiskThresholdPct = 60;
  static const double _riskHistoryWindowSec = 3.0;

  /// Computes a 0..100% threat risk factor for each dangerous ghost based on
  /// distance and closing velocity, records rolling risk history, and caches
  /// the top 3 highest-risk ghosts in `_lastTopThreats`.
  void _updateGhostThreats(Vector2 pacPos, List<Ghost> dangerGhosts) {
    final double bw = maze.dimensions.blockWidth;
    final Set<Ghost> activeSet = dangerGhosts.toSet();
    _ghostRiskHistory.removeWhere((Ghost g, _) => !activeSet.contains(g));

    final List<_GhostThreat> ranked = <_GhostThreat>[];

    for (final Ghost g in dangerGhosts) {
      final double dx = _wrappedDxBlocks(pacPos.x, g.position.x, bw);
      final double dy = (g.position.y - pacPos.y) / bw;
      final double distBlocks = sqrt(dx * dx + dy * dy);
      double closing = 0.0;
      if (distBlocks > 1e-4) {
        final Vector2? gv = _ghostVelBlocks[g];
        final double relVx = (gv?.x ?? 0.0) - _pacVelBlocks.x;
        final double relVy = (gv?.y ?? 0.0) - _pacVelBlocks.y;
        // Positive when ghost and Pacman are closing distance toward each other.
        closing = -((relVx * dx + relVy * dy) / distBlocks);
      }

      final double prox = ((8.5 - distBlocks) / 7.5).clamp(0.0, 1.0);
      final double closeBoost = (closing / 12.0).clamp(0.0, 0.35);
      final int riskPct = ((prox * 0.8 + closeBoost) * 100.0).round().clamp(
        0,
        100,
      );

      final Queue<(double, int)> hist = _ghostRiskHistory.putIfAbsent(
        g,
        Queue<(double, int)>.new,
      )..addLast((_elapsedSec, riskPct));
      while (hist.isNotEmpty &&
          _elapsedSec - hist.first.$1 > _riskHistoryWindowSec) {
        hist.removeFirst();
      }

      // Risk ~1.0s ago (earliest sample within [t-1.2s, t-0.8s], or oldest).
      int prev1sRisk = hist.first.$2;
      for (final (double ts, int r) in hist) {
        if (_elapsedSec - ts <= 1.0) {
          prev1sRisk = r;
          break;
        }
      }

      // Continuous duration this ghost has been at >= _highRiskThresholdPct.
      double highRiskSec = 0.0;
      if (riskPct >= _highRiskThresholdPct) {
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

      final (int gr, int gc) = _worldToCell(g.position);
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

  /// Categorises a death at the exact collision frame as `ACCIDENT`,
  /// `CORNERED`, or `TRAPPED` by comparing the killer ghost's risk history
  /// against Pacman's available escape flexibility.
  String _buildDeathAnalysis(Vector2 pacPos, List<Ghost> dangerGhosts) {
    if (dangerGhosts.isEmpty) return '';
    Ghost? killer;
    double bestDist = double.infinity;
    final double bw = maze.dimensions.blockWidth;
    for (final Ghost g in dangerGhosts) {
      final double d = _wrappedDistBlocks(pacPos, g.position, bw);
      if (d < bestDist) {
        bestDist = d;
        killer = g;
      }
    }
    if (killer == null) return '';

    final (int kr, int kc) = _worldToCell(killer.position);
    int killerRisk = 100;
    int prev1sRisk = 0;
    double highRiskSec = 0.0;
    final Queue<(double, int)>? hist = _ghostRiskHistory[killer];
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

    final String cat;
    if (_lastEscapeExits <= 1 ||
        _lastStage1Blocked >= 2 ||
        (highRiskSec >= 1.0 && highRiskCount >= 2)) {
      cat = 'TRAPPED';
    } else if (_lastEscapeExits >= 2 &&
        _lastStage1Blocked == 0 &&
        highRiskSec < 0.8) {
      cat = 'ACCIDENT';
    } else {
      cat = 'CORNERED';
    }

    return 'deathCat=$cat(killer=($kc,$kr) risk=$killerRisk% '
        'prev1s=$prev1sRisk% hi=${highRiskSec.toStringAsFixed(1)}s '
        'hiN=$highRiskCount ex=$_lastEscapeExits blkSt=$_lastStage1Blocked)';
  }

  String _formatAllGhosts(
    List<Ghost> dangerGhosts,
    List<List<int>> pacBfsDist,
  ) {
    if (dangerGhosts.isEmpty) {
      return '-';
    }
    final List<({int x, int y, int d})> entries = <({int x, int y, int d})>[];
    for (final Ghost g in dangerGhosts) {
      final (int gr, int gc) = _worldToCell(g.position);
      final (int pr, int pc) = _nearestPassable(gr, gc);
      final int d = pacBfsDist[pr][pc];
      entries.add((x: gc, y: gr, d: d >= 0 ? d : 999));
    }
    entries.sort(
      (({int x, int y, int d}) a, ({int x, int y, int d}) b) =>
          a.d.compareTo(b.d),
    );
    final Iterable<String> all = entries.map(
      (({int x, int y, int d}) e) => '(${e.x},${e.y}):${e.d}',
    );
    return '[${all.join(',')}]';
  }

  void _log(
    String tag, {
    required Vector2 pacPos,
    required int ghostCount,
    required String ghostsStr,
    String deathAnalysis = '',
  }) {
    final double t = game.session.stopwatchMilliSeconds / 1000.0;
    final int rem = world.pellets.pelletsRemainingNotifier.value;
    final int d = game.session.numberOfDeathsNotifier.value;
    final (int pr, int pc) = _worldToCell(pacPos);
    final String wpStr = _lastWaypointCell == null
        ? '-'
        : '(${_lastWaypointCell!.$2},${_lastWaypointCell!.$1})';
    final String tgtStr = _lastTargetCell == null
        ? '-'
        : '*(${_lastTargetCell!.$2},${_lastTargetCell!.$1})';
    final String blkStr = _lockedBlockCells.isEmpty
        ? '-'
        : '**[${_lockedBlockCells.map(((int, int) c) => '(${c.$2},${c.$1})').join(',')}]';
    final String blk2Str = _secondaryBlockCells.isEmpty
        ? '-'
        : '**[${_secondaryBlockCells.map(((int, int) c) => '(${c.$2},${c.$1})').join(',')}]';
    final int curDeg = (smallAngle(_currentAngle) * 180 / pi).round();
    final int desDeg = (smallAngle(_desiredAngle) * 180 / pi).round();
    final int seekDeg = (smallAngle(_lastSeekAngle) * 180 / pi).round();
    final List<Vector2> spnTargets = _spawningGhostTargets();
    final String spnStr = spnTargets.isEmpty
        ? '-'
        : '[${spnTargets.map((Vector2 p) {
            final (int sr, int sc) = _worldToCell(p);
            return '($sc,$sr)';
          }).join(',')}]';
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
    final String seekInfo =
        'seek=$seekDeg($_lastSeekReason,lim=${_lastCruiseLimit.toStringAsFixed(1)}$gaPart)';
    final String sepExtra = _mode == _SolverMode.reposition
        ? '(s=${_lastSeekMinSep.toStringAsFixed(1)},gSt=$_lastGhostSteps'
              '${_evadeCommitRemaining > 0 ? ',cmt=${_evadeCommitRemaining.toStringAsFixed(2)}s' : ''})'
        : '(gSt=$_lastGhostSteps)';
    final int scaredCount = world.ghosts.ghostList
        .where(
          (Ghost g) =>
              g.current == CharacterState.scared ||
              g.current == CharacterState.scaredIsh,
        )
        .length;
    final String scaredPart = scaredCount > 0 ? ' sc=$scaredCount' : '';
    debugPrint(
      '[SLV $tag L${game.level.number} t=${t.toStringAsFixed(1)}s] '
      'rem=$rem/$_initialPellets d=$d '
      'p=($pc,$pr) wp=$wpStr tgt=$tgtStr ph=$_lastMacroPhase strat=$_lastStrategyTag '
      'q=Q$_lastPacQuad($_lastPacQuadRem) trn=$trnStr '
      'blk(w=${_primaryBlockWeight.round()})=$blkStr '
      'blk2(w=${_secondaryBlockWeight.round()})=$blk2Str '
      'spd=${_lastSpeedBlocksPerSec.toStringAsFixed(1)}'
      '(${_pacVelBlocks.x.toStringAsFixed(1)},${_pacVelBlocks.y.toStringAsFixed(1)}) '
      'sep=${_lastPredMinSep.toStringAsFixed(1)}$sepExtra '
      'spr=${_lastGhostSpread.toStringAsFixed(1)} '
      'below=$_lastBelowPct% bNext=$_lastNextBelowPct% '
      'hng=${hngSec.toStringAsFixed(1)}s ex=$_lastEscapeExits blkSt=$_lastStage1Blocked '
      'a=$curDeg->$desDeg($seekInfo)$mpc2Str m=$modeStr($_lastMicroReason)$scaredPart '
      'threats=$threatsStr$deathPart '
      'spn=$spnStr gn=$ghostCount gs=$ghostsStr',
    );
  }
}
