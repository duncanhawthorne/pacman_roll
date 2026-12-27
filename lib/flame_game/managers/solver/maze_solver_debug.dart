part of '../maze_solver.dart';

/// Terminal telemetry logging and on-board visual debug overlays.
extension _MazeSolverDebug on MazeSolver {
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

  void _renderDebugOverlay(Canvas canvas) {
    final Vector2 down = world.dragRotate.downDirection;
    final double len = down.length;
    if (len < 1e-4) return;

    final double ux = down.x / len;
    final double uy = down.y / len;
    final double bw = maze.dimensions.blockWidth;
    final double halfLen = bw * 2.2;
    final double headLen = bw * 1.1;
    final double headWidth = bw * 0.7;

    final Color color = switch (_mode) {
      _SolverMode.sweep || _SolverMode.superSeek => const Color(0xCC00E5FF),
      _SolverMode.reposition => const Color(0xCCFF9100),
      _SolverMode.stuck => const Color(0xCCFF1744),
    };

    MazeSolver._arrowShaftPaint
      ..color = color
      ..strokeWidth = bw * 0.35;
    MazeSolver._arrowHeadPaint.color = color;

    final Offset start = Offset(-ux * halfLen, -uy * halfLen);
    final Offset tip = Offset(ux * halfLen, uy * halfLen);
    final Offset base = Offset(tip.dx - ux * headLen, tip.dy - uy * headLen);
    final Offset perp = Offset(-uy * headWidth, ux * headWidth);

    canvas.drawLine(start, base, MazeSolver._arrowShaftPaint);
    final Path head = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(base.dx + perp.dx, base.dy + perp.dy)
      ..lineTo(base.dx - perp.dx, base.dy - perp.dy)
      ..close();
    canvas.drawPath(head, MazeSolver._arrowHeadPaint);

    // Desired gravity direction indicator (thinner, semi-transparent).
    final double desUx = -sin(_desiredAngle);
    final double desUy = cos(_desiredAngle);
    final Paint desPaint = Paint()
      ..color = color.withValues(alpha: 0.45)
      ..strokeWidth = bw * 0.16
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    canvas.drawLine(
      Offset.zero,
      Offset(desUx * halfLen * 1.15, desUy * halfLen * 1.15),
      desPaint,
    );

    // 2-Stage MPC planned follow-up gravity direction (magenta) when active.
    if (_mode == _SolverMode.reposition && _lastMpcStage2Angle != null) {
      final double m2Ux = -sin(_lastMpcStage2Angle!);
      final double m2Uy = cos(_lastMpcStage2Angle!);
      final Paint m2Paint = Paint()
        ..color = const Color(0xBBFF00FF)
        ..strokeWidth = bw * 0.16
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      canvas.drawLine(
        Offset.zero,
        Offset(m2Ux * halfLen * 1.05, m2Uy * halfLen * 1.05),
        m2Paint,
      );
    }

    if (_rows == 0 || world.pacmans.pacmanList.isEmpty) return;
    final Vector2 pacPos = world.pacmans.pacmanList.first.position;

    // 0) Clean-as-You-Go quadrant highlight box when <= 12 pellets remain in
    // Pacman's current quadrant.
    if (_lastPacQuadRem > 0 && _lastPacQuadRem <= 12) {
      final int midR = _rows ~/ 2;
      final int midC = _cols ~/ 2;
      final int r0 = (_lastPacQuad >= 2) ? midR : 0;
      final int r1 = (_lastPacQuad >= 2) ? _rows - 1 : midR - 1;
      final int c0 = (_lastPacQuad % 2 == 1) ? midC : 0;
      final int c1 = (_lastPacQuad % 2 == 1) ? _cols - 1 : midC - 1;
      final Vector2 tl = _cellToWorld(r0, c0);
      final Vector2 br = _cellToWorld(r1, c1);
      final Rect qRect = Rect.fromLTRB(
        tl.x - bw * 0.5,
        tl.y - bw * 0.5,
        br.x + bw * 0.5,
        br.y + bw * 0.5,
      );
      canvas.drawRect(
        qRect,
        Paint()
          ..color = const Color(0x4400E676)
          ..strokeWidth = bw * 0.16
          ..style = PaintingStyle.stroke,
      );
    }

    // 1) "Above / Below" horizon line through Pacman (perpendicular to gravity).
    // Ghosts on the gravity-arrow side of this line are "below" Pacman.
    final Paint horizonPaint = Paint()
      ..color = const Color(0x44FFFFFF)
      ..strokeWidth = bw * 0.10
      ..style = PaintingStyle.stroke;
    final double hSpan = bw * 5.5;
    canvas.drawLine(
      Offset(pacPos.x - uy * hSpan, pacPos.y + ux * hSpan),
      Offset(pacPos.x + uy * hSpan, pacPos.y - ux * hSpan),
      horizonPaint,
    );

    // Homing-ghost trail-heat dots (faint amber) showing avoided recent wake.
    if (game.level.homingGhosts && _recentTrail.isNotEmpty) {
      final Paint trailPaint = Paint()
        ..color = const Color(0x44FFAB00)
        ..style = PaintingStyle.fill;
      for (final ((int, int) cell, _) in _recentTrail) {
        final Vector2 pos = _cellToWorld(cell.$1, cell.$2);
        canvas.drawCircle(Offset(pos.x, pos.y), bw * 0.22, trailPaint);
      }
    }

    // Hunger tempo ring (bright amber) when no pellet eaten for >= 2.5s.
    if (_elapsedSec - _lastPelletEatSec >= 2.5) {
      canvas.drawCircle(
        Offset(pacPos.x, pacPos.y),
        bw * 1.32,
        Paint()
          ..color = const Color(0xCCFFAB00)
          ..strokeWidth = bw * 0.16
          ..style = PaintingStyle.stroke,
      );
    }

    // Tactical L-corner anchor (violet square), Flush & Clear (magenta ring),
    // or Emergency Evade (crimson ring) drawn around Pacman when active.
    if (_mode == _SolverMode.reposition) {
      if (_lastLCornerAnchor) {
        canvas.drawRect(
          Rect.fromCenter(
            center: Offset(pacPos.x, pacPos.y),
            width: bw * 1.9,
            height: bw * 1.9,
          ),
          Paint()
            ..color = const Color(0xDDAA00FF)
            ..strokeWidth = bw * 0.22
            ..style = PaintingStyle.stroke,
        );
      } else if (_lastFlushActive) {
        canvas.drawCircle(
          Offset(pacPos.x, pacPos.y),
          bw * 1.15,
          Paint()
            ..color = const Color(0xDDFF4081)
            ..strokeWidth = bw * 0.20
            ..style = PaintingStyle.stroke,
        );
      } else if (_lastEmergencyEvade) {
        canvas.drawCircle(
          Offset(pacPos.x, pacPos.y),
          bw * 1.10,
          Paint()
            ..color = const Color(0xEEFF1744)
            ..strokeWidth = bw * 0.22
            ..style = PaintingStyle.stroke,
        );
      }
    }

    // Solid half-size circle over Pacman showing active high-level strategy:
    // Yellow = hunt pellets, Blue = adjust board for high ground / herding,
    // Red = avoid immediate ghost danger.
    final Color pacDotColor = switch (_mode) {
      _SolverMode.sweep || _SolverMode.superSeek => const Color(0xEEFFD600),
      _SolverMode.reposition =>
        (_lastHighGroundActive || _lastLCornerAnchor || _lastFlushActive)
            ? const Color(0xEE2979FF)
            : const Color(0xEEFF1744),
      _SolverMode.stuck => const Color(0xEEFF1744),
    };
    canvas.drawCircle(
      Offset(pacPos.x, pacPos.y),
      bw * 0.42,
      Paint()
        ..color = pacDotColor
        ..style = PaintingStyle.fill,
    );

    // Incoming spawning-ghost landing spots (filled orange-red danger zones).
    final List<Vector2> spnTargets = _spawningGhostTargets();
    if (spnTargets.isNotEmpty) {
      final Paint spnFill = Paint()
        ..color = const Color(0x38FF3D00)
        ..style = PaintingStyle.fill;
      final Paint spnRing = Paint()
        ..color = const Color(0xEEFF3D00)
        ..strokeWidth = bw * 0.16
        ..style = PaintingStyle.stroke;
      for (final Vector2 spn in spnTargets) {
        final Offset spnOff = Offset(spn.x, spn.y);
        canvas
          ..drawCircle(spnOff, bw * 0.72, spnFill)
          ..drawCircle(spnOff, bw * 0.72, spnRing);
      }
    }

    // Fixed ghost spawn point hazard (non-homing spawner levels): red ring + X.
    if (game.level.multipleSpawningGhosts && !game.level.homingGhosts) {
      final Vector2 sp = maze.dimensions.ghostStart;
      final Offset spOff = Offset(sp.x, sp.y);
      final double r = bw * 0.62;
      final Paint spPaint = Paint()
        ..color = const Color(0xCCFF1744)
        ..strokeWidth = bw * 0.16
        ..style = PaintingStyle.stroke;
      canvas
        ..drawCircle(spOff, r, spPaint)
        ..drawLine(
          Offset(spOff.dx - r * 0.6, spOff.dy - r * 0.6),
          Offset(spOff.dx + r * 0.6, spOff.dy + r * 0.6),
          spPaint,
        )
        ..drawLine(
          Offset(spOff.dx - r * 0.6, spOff.dy + r * 0.6),
          Offset(spOff.dx + r * 0.6, spOff.dy - r * 0.6),
          spPaint,
        );
    }

    // Predicted ghost danger areas (~0.48s ahead under current gravity):
    // draws each nearby ghost's projected path and future landing disc so
    // upcoming danger zones are visible before ghosts arrive.
    final List<Ghost> activeGhosts = _dangerousGhosts();
    if (activeGhosts.isNotEmpty) {
      final double stepGx = -sin(_currentAngle) * MazeSolver._simGravityBlocks;
      final double stepGy = cos(_currentAngle) * MazeSolver._simGravityBlocks;
      final (double pacR0, double pacC0) = _worldToGridFloat(pacPos);
      final Paint projLinePaint = Paint()
        ..color = const Color(0x77FF5252)
        ..strokeWidth = bw * 0.16
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      final Paint projFillPaint = Paint()
        ..color = const Color(0x36FF1744)
        ..style = PaintingStyle.fill;
      final Paint projRingPaint = Paint()
        ..color = const Color(0x99FF5252)
        ..strokeWidth = bw * 0.11
        ..style = PaintingStyle.stroke;
      final Paint corridorThreatPaint = Paint()
        ..color = const Color(0x88FF1744)
        ..strokeWidth = bw * 0.24
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;

      for (final Ghost g in activeGhosts) {
        if (pacPos.distanceTo(g.position) / bw >
            MazeSolver._simGhostRangeBlocks) {
          continue;
        }
        var (double gr, double gc) = _worldToGridFloat(g.position);
        final Vector2? gv = _ghostVelBlocks[g];
        double gvx = gv?.x ?? 0;
        double gvy = gv?.y ?? 0;
        final Offset gStart = Offset(g.position.x, g.position.y);

        // 6-step wall-clamped rollout (~0.48s ahead).
        for (int s = 0; s < 6; s++) {
          gvx = (gvx + stepGx * MazeSolver._simDt).clamp(
            -MazeSolver._simMaxSpeedBlocks,
            MazeSolver._simMaxSpeedBlocks,
          );
          gvy = (gvy + stepGy * MazeSolver._simDt).clamp(
            -MazeSolver._simMaxSpeedBlocks,
            MazeSolver._simMaxSpeedBlocks,
          );
          final double nextGc = gc + gvx * MazeSolver._simDt;
          if (_isGridFloatPassable(gr, nextGc)) {
            gc = nextGc;
          } else {
            gvx = 0;
          }
          final double nextGr = gr + gvy * MazeSolver._simDt;
          if (_isGridFloatPassable(nextGr, gc)) {
            gr = nextGr;
          } else {
            gvy = 0;
          }
        }

        final Vector2 gEndWorld = _cellToWorld(
          gr.round().clamp(0, _rows - 1),
          (gc.round() % _cols + _cols) % _cols,
        );
        final Offset gEnd = Offset(gEndWorld.x, gEndWorld.y);
        if ((gEnd - gStart).distance > bw * 0.4) {
          canvas
            ..drawLine(gStart, gEnd, projLinePaint)
            ..drawCircle(gEnd, bw * 0.62, projFillPaint)
            ..drawCircle(gEnd, bw * 0.62, projRingPaint);
        }

        // Highlight straight-corridor lethal lane if ghost is closing on Pacman.
        final double dr = pacR0 - gr;
        final double dc = pacC0 - gc;
        final double dist = sqrt(dr * dr + dc * dc);
        if (dist < 7.0 &&
            (dr.abs() < 0.85 || dc.abs() < 0.85) &&
            _isGridFloatPassable((pacR0 + gr) * 0.5, (pacC0 + gc) * 0.5)) {
          final double gravToward =
              (pacC0 - gc) * stepGx + (pacR0 - gr) * stepGy;
          if (gravToward > 0) {
            canvas.drawLine(
              gEnd,
              Offset(pacPos.x, pacPos.y),
              corridorThreatPaint,
            );
          }
        }
      }
    }

    // 2) Ordered multi-pellet sweep plans: primary (gold line from Pacman
    // through each planned pellet) and secondary backup (cyan). Circle sizes
    // linearly decrease along the plan so attack direction is immediately clear.
    final Offset pacOff = Offset(pacPos.x, pacPos.y);
    if (_secondaryBlockCells.isNotEmpty) {
      final Paint blk2Fill = Paint()
        ..color = const Color(0x2800E5FF)
        ..style = PaintingStyle.fill;
      final Paint blk2Ring = Paint()
        ..color = const Color(0xBB00E5FF)
        ..strokeWidth = bw * 0.11
        ..style = PaintingStyle.stroke;
      final Paint blk2Line = Paint()
        ..color = const Color(0x8800E5FF)
        ..strokeWidth = bw * 0.18
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      final int n2 = _secondaryBlockCells.length;
      Offset? prevOff;
      for (int i = 0; i < n2; i++) {
        final (int, int) cell = _secondaryBlockCells[i];
        final Vector2 cw = _cellToWorld(cell.$1, cell.$2);
        final Offset cOff = Offset(cw.x, cw.y);
        if (prevOff != null && (cOff - prevOff).distance < bw * 4.5) {
          canvas.drawLine(prevOff, cOff, blk2Line);
        }
        final double frac = n2 > 1 ? i / (n2 - 1) : 0.0;
        final double radius = bw * (0.52 - frac * 0.30);
        canvas
          ..drawCircle(cOff, radius, blk2Fill)
          ..drawCircle(cOff, radius, blk2Ring);
        prevOff = cOff;
      }
    }
    if (_lockedBlockCells.isNotEmpty) {
      final Paint blkFill = Paint()
        ..color = const Color(0x40FFD600)
        ..style = PaintingStyle.fill;
      final Paint blkRing = Paint()
        ..color = const Color(0xEEFFD600)
        ..strokeWidth = bw * 0.15
        ..style = PaintingStyle.stroke;
      final Paint blkLine = Paint()
        ..color = const Color(0xCCFFD600)
        ..strokeWidth = bw * 0.26
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      final Paint leadLine = Paint()
        ..color = const Color(0x88FFD600)
        ..strokeWidth = bw * 0.18
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      final Paint jumpLine = Paint()
        ..color = const Color(0x48FFD600)
        ..strokeWidth = bw * 0.11
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      final int n1 = _lockedBlockCells.length;
      Offset? prevOff;
      for (int i = 0; i < n1; i++) {
        final (int, int) cell = _lockedBlockCells[i];
        final Vector2 cw = _cellToWorld(cell.$1, cell.$2);
        final Offset cOff = Offset(cw.x, cw.y);
        if (i == 0) {
          canvas.drawLine(pacOff, cOff, leadLine);
        } else if (prevOff != null) {
          final double segDist = (cOff - prevOff).distance;
          if (segDist < bw * 4.5) {
            canvas.drawLine(prevOff, cOff, blkLine);
          } else {
            canvas.drawLine(prevOff, cOff, jumpLine);
          }
        }
        final double frac = n1 > 1 ? i / (n1 - 1) : 0.0;
        final double radius = bw * (0.62 - frac * 0.36);
        canvas
          ..drawCircle(cOff, radius, blkFill)
          ..drawCircle(cOff, radius, blkRing);
        prevOff = cOff;
      }
    }

    // 3) Macro target pellet (green ring + crosshair) & immediate waypoint.
    Offset? wpOff;
    if (_lastWaypointCell != null) {
      final Vector2 wpW = _cellToWorld(
        _lastWaypointCell!.$1,
        _lastWaypointCell!.$2,
      );
      wpOff = Offset(wpW.x, wpW.y);
      final Paint wpLinePaint = Paint()
        ..color = color.withValues(alpha: 0.55)
        ..strokeWidth = bw * 0.14
        ..style = PaintingStyle.stroke;
      final Color wpRingColor = _lastStepsToTurn <= 5
          ? (_lastWallStopTurn
                ? const Color(0xEE00E676)
                : const Color(0xEEFFAB00))
          : color.withValues(alpha: 0.85);
      canvas
        ..drawLine(pacOff, wpOff, wpLinePaint)
        ..drawCircle(
          wpOff,
          bw * 0.45,
          Paint()
            ..color = wpRingColor
            ..strokeWidth = bw * 0.16
            ..style = PaintingStyle.stroke,
        );
    }
    if (_lastTargetCell != null) {
      final Vector2 tgtW = _cellToWorld(
        _lastTargetCell!.$1,
        _lastTargetCell!.$2,
      );
      final Offset tgtOff = Offset(tgtW.x, tgtW.y);
      if (wpOff != null && _lastTargetCell != _lastWaypointCell) {
        canvas.drawLine(
          wpOff,
          tgtOff,
          Paint()
            ..color = const Color(0x5500E676)
            ..strokeWidth = bw * 0.12
            ..style = PaintingStyle.stroke,
        );
      }
      final Paint tgtPaint = Paint()
        ..color = const Color(0xEE00E676)
        ..strokeWidth = bw * 0.18
        ..style = PaintingStyle.stroke;
      final double r = bw * 0.72;
      canvas
        ..drawCircle(tgtOff, r, tgtPaint)
        ..drawLine(
          Offset(tgtOff.dx - r * 1.3, tgtOff.dy),
          Offset(tgtOff.dx + r * 1.3, tgtOff.dy),
          tgtPaint,
        )
        ..drawLine(
          Offset(tgtOff.dx, tgtOff.dy - r * 1.3),
          Offset(tgtOff.dx, tgtOff.dy + r * 1.3),
          tgtPaint,
        );
    }

    // 4) Top 3 closest dangerous ghosts highlighted in red/orange.
    final List<Ghost> danger = _dangerousGhosts()
      ..sort(
        (Ghost a, Ghost b) => a.position
            .distanceTo(pacPos)
            .compareTo(b.position.distanceTo(pacPos)),
      );
    final int highlightCount = min(3, danger.length);
    for (int i = 0; i < highlightCount; i++) {
      final Ghost g = danger[i];
      final Offset gOff = Offset(g.position.x, g.position.y);
      final double distBlocks = g.position.distanceTo(pacPos) / bw;
      final bool isAbove =
          (g.position.x - pacPos.x) * ux + (g.position.y - pacPos.y) * uy <= 0;
      final Color gColor = i == 0
          ? const Color(0xEEFF1744)
          : (isAbove ? const Color(0xCCFF5252) : const Color(0x99FFAB40));
      canvas.drawCircle(
        gOff,
        bw * (i == 0 ? 0.85 : 0.68),
        Paint()
          ..color = gColor
          ..strokeWidth = bw * (i == 0 ? 0.20 : 0.14)
          ..style = PaintingStyle.stroke,
      );
      if (distBlocks <= 8.0) {
        canvas.drawLine(
          pacOff,
          gOff,
          Paint()
            ..color = gColor.withValues(alpha: 0.45)
            ..strokeWidth = bw * 0.10
            ..style = PaintingStyle.stroke,
        );
      }
    }

    // 4b) Scared ghosts highlighted in bright blue (hunt targets).
    final List<Ghost> scared = _scaredGhosts();
    if (scared.isNotEmpty) {
      final Paint scaredPaint = Paint()
        ..color = const Color(0xDD2979FF)
        ..strokeWidth = bw * 0.18
        ..style = PaintingStyle.stroke;
      for (final Ghost sg in scared) {
        canvas.drawCircle(
          Offset(sg.position.x, sg.position.y),
          bw * 0.75,
          scaredPaint,
        );
      }
    }

    // 5) Fixed ghost spawn hazard marker on non-homing spawner levels.
    if (game.level.multipleSpawningGhosts && !game.level.homingGhosts) {
      final Vector2 sp = maze.dimensions.ghostStart;
      final double s = bw * 0.55;
      final Paint spPaint = Paint()
        ..color = const Color(0xCCFF1744)
        ..strokeWidth = bw * 0.16
        ..style = PaintingStyle.stroke;
      canvas
        ..drawLine(
          Offset(sp.x - s, sp.y - s),
          Offset(sp.x + s, sp.y + s),
          spPaint,
        )
        ..drawLine(
          Offset(sp.x + s, sp.y - s),
          Offset(sp.x - s, sp.y + s),
          spPaint,
        );
    }
  }
}
