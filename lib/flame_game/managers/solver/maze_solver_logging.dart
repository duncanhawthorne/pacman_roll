part of '../maze_solver.dart';

/// Terminal telemetry logging for solver ticks, deaths, wins, and losses.
extension _MazeSolverLogging on MazeSolver {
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
  }) {
    if (kFastSimEnabled && tag == 'TICK') return;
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
    debugPrint(
      '[SLV $tag L${game.level.number} t=${t.toStringAsFixed(1)}s] '
      'rem=$rem/$_initialPellets d=$d '
      'p=($pc,$pr) wp=$wpStr tgt=$tgtStr ph=$_lastMacroPhase strat=$_lastStrategyTag '
      'q=Q$_lastPacQuad($_lastPacQuadRem) trn=$trnStr '
      'blk(w=${_primaryBlockWeight.round()})=$blkStr '
      'blk2(w=${_secondaryBlockWeight.round()})=$blk2Str '
      'spd=${_lastSpeedBlocksPerSec.toStringAsFixed(1)} '
      'sep=${_lastPredMinSep.toStringAsFixed(1)} '
      'spr=${_lastGhostSpread.toStringAsFixed(1)} '
      'below=$_lastBelowPct% bNext=$_lastNextBelowPct% '
      'hng=${hngSec.toStringAsFixed(1)}s ex=$_lastEscapeExits blkSt=$_lastStage1Blocked '
      'a=$curDeg->$desDeg(seek=$seekDeg)$mpc2Str m=$modeStr($_lastMicroReason) '
      'spn=$spnStr gn=$ghostCount gs=$ghostsStr',
    );
  }
}
