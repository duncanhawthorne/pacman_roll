part of '../maze_solver.dart';

/// Grid cache, coordinate conversions, ghost spatial helpers, and BFS pathing.
extension _MazeSolverGrid on MazeSolver {
  void _ensureGridCache() {
    if (_cachedMazeId == _adapter.mazeId && _passable.isNotEmpty) {
      return;
    }
    _cachedMazeId = _adapter.mazeId;
    _rows = _adapter.layoutRows - 1;
    _cols = _adapter.layoutCols - 1;
    _passable = List<List<bool>>.generate(
      _rows,
      (int i) => List<bool>.generate(_cols, (int j) {
        return !_adapter.wallAt(i, j) &&
            !_adapter.wallAt(i + 1, j) &&
            !_adapter.wallAt(i, j + 1) &&
            !_adapter.wallAt(i + 1, j + 1);
      }),
    );
    final int cellCount = _rows * _cols;
    _passableFlat = Uint8List(cellCount);
    for (int i = 0; i < _rows; i++) {
      final int rowOff = i * _cols;
      for (int j = 0; j < _cols; j++) {
        _passableFlat[rowOff + j] = _passable[i][j] ? 1 : 0;
      }
    }
    _bfsMoveCost = Float64List(cellCount);
    _bfsQueue = Int32List(cellCount + 1);
    _bfsInQueue = Uint8List(cellCount);
    _portalRow = List<bool>.generate(
      _rows,
      (int i) => _passable[i][0] && _passable[i][_cols - 1],
    );
    _hasPortal = _portalRow.any((bool p) => p);
    _cellDegree = List<List<int>>.generate(
      _rows,
      (int i) => List<int>.generate(_cols, (int j) {
        if (!_passable[i][j]) return 0;
        int deg = 0;
        for (final (int di, int dj) in MazeSolver._dirs) {
          final int ni = i + di;
          int nj = j + dj;
          if (ni < 0 || ni >= _rows) continue;
          if (nj < 0) nj = _cols - 1;
          if (nj >= _cols) nj = 0;
          if (_passable[ni][nj]) deg++;
        }
        return deg;
      }),
    );

    // Precompute vertical drop depth and nearest cross-half drain column
    // offset (e.g. col 7 and col 22 highways on _p1) along unbroken horizontal
    // strips so the solver can funnel nearby ghosts onto vertical chutes.
    _downDrop = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, 0),
    );
    _upDrop = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, 0),
    );
    for (int j = 0; j < _cols; j++) {
      for (int i = _rows - 1; i >= 0; i--) {
        if (!_passable[i][j]) continue;
        _downDrop[i][j] = (i + 1 < _rows && _passable[i + 1][j])
            ? _downDrop[i + 1][j] + 1
            : 0;
      }
      for (int i = 0; i < _rows; i++) {
        if (!_passable[i][j]) continue;
        _upDrop[i][j] = (i - 1 >= 0 && _passable[i - 1][j])
            ? _upDrop[i - 1][j] + 1
            : 0;
      }
    }
    final int downTargetRow = (_rows * 0.58).round();
    final int upTargetRow = (_rows * 0.35).round();
    const int maxDrainScan = 6;
    _downDrainDc = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, 99),
    );
    _upDrainDc = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, 99),
    );
    for (int i = 0; i < _rows; i++) {
      for (int j = 0; j < _cols; j++) {
        if (!_passable[i][j]) continue;
        if (i + _downDrop[i][j] >= downTargetRow) {
          _downDrainDc[i][j] = 0;
        } else {
          int bestDc = 99;
          bool leftOpen = true;
          bool rightOpen = true;
          for (int d = 1; d <= maxDrainScan; d++) {
            if (leftOpen) {
              final int lj = j - d;
              if (lj < 0 || !_passable[i][lj]) {
                leftOpen = false;
              } else if (i + _downDrop[i][lj] >= downTargetRow) {
                bestDc = -d;
                break;
              }
            }
            if (rightOpen) {
              final int rj = j + d;
              if (rj >= _cols || !_passable[i][rj]) {
                rightOpen = false;
              } else if (i + _downDrop[i][rj] >= downTargetRow) {
                bestDc = d;
                break;
              }
            }
          }
          _downDrainDc[i][j] = bestDc;
        }

        if (i - _upDrop[i][j] <= upTargetRow) {
          _upDrainDc[i][j] = 0;
        } else {
          int bestDc = 99;
          bool leftOpen = true;
          bool rightOpen = true;
          for (int d = 1; d <= maxDrainScan; d++) {
            if (leftOpen) {
              final int lj = j - d;
              if (lj < 0 || !_passable[i][lj]) {
                leftOpen = false;
              } else if (i - _upDrop[i][lj] <= upTargetRow) {
                bestDc = -d;
                break;
              }
            }
            if (rightOpen) {
              final int rj = j + d;
              if (rj >= _cols || !_passable[i][rj]) {
                rightOpen = false;
              } else if (i - _upDrop[i][rj] <= upTargetRow) {
                bestDc = d;
                break;
              }
            }
          }
          _upDrainDc[i][j] = bestDc;
        }
      }
    }
  }

  /// Signed horizontal delta (`-6..+6`, `0` if on column, `99` if none) to the
  /// nearest cross-half vertical drain column from `(r, c)`. Checks adjacent
  /// vertical neighbors when `(r, c)` is a wall-edge rounding artifact.
  int _drainDcAt(int r, int c, {required bool down}) {
    if (_rows == 0 || _cols == 0) return 99;
    final int cc = ((c % _cols) + _cols) % _cols;
    final int rr = r.clamp(0, _rows - 1);
    final List<List<int>> table = down ? _downDrainDc : _upDrainDc;
    if (_passable[rr][cc]) return table[rr][cc];
    if (rr > 0 && _passable[rr - 1][cc]) return table[rr - 1][cc];
    if (rr + 1 < _rows && _passable[rr + 1][cc]) return table[rr + 1][cc];
    return 99;
  }

  /// Maps a world position to continuous grid coordinates `(r, c)`.
  (double, double) _worldToGridFloat(Vector2 pos) {
    final double bw = _adapter.blockWidth;
    final double c = pos.x / bw + _adapter.layoutCols / 2 - 1.0;
    final double r = pos.y / bw + _adapter.layoutRows / 2 - 1.0;
    return (r, c);
  }

  /// Maps a world position to the center-anchored 2x2 cell `(i, j)`.
  (int, int) _worldToCell(Vector2 pos) {
    final (double r, double c) = _worldToGridFloat(pos);
    return (r.round().clamp(0, _rows - 1), c.round().clamp(0, _cols - 1));
  }

  /// Maps a 2x2 cell `(i, j)` back to its world center position.
  Vector2 _cellToWorld(int i, int j) {
    final Vector2 out = Vector2.zero();
    return _adapter.locationOfIJ(i, j, ioffset: 0.5, joffset: 0.5, output: out);
  }

  /// Finds the closest passable cell to `(i, j)` if `(i, j)` itself is blocked.
  (int, int) _nearestPassable(int startI, int startJ) {
    if (_passable[startI][startJ]) {
      return (startI, startJ);
    }
    for (int r = 1; r <= 3; r++) {
      for (int di = -r; di <= r; di++) {
        for (int dj = -r; dj <= r; dj++) {
          final int ni = startI + di;
          final int nj = startJ + dj;
          if (ni >= 0 && ni < _rows && nj >= 0 && nj < _cols) {
            if (_passable[ni][nj]) {
              return (ni, nj);
            }
          }
        }
      }
    }
    return (startI, startJ);
  }

  bool _isGridFloatPassable(double r, double c) {
    final int ri = r.round();
    if (ri < 0 || ri >= _rows) return false;
    int ci = c.round();
    if (ci < 0) {
      ci += _cols;
    } else if (ci >= _cols) {
      ci -= _cols;
    }
    if (ci < 0 || ci >= _cols) return false;
    return _passableFlat[ri * _cols + ci] != 0;
  }

  List<SolverPellet> _currentPellets() {
    if (!_frameCacheActive) return _adapter.pellets;
    return _framePellets ??= _adapter.pellets;
  }

  List<SolverGhost> _dangerousGhosts() {
    if (_frameCacheActive) return _frameDangerGhosts;
    return _adapter.ghosts.where((SolverGhost g) => g.isDangerous).toList();
  }

  List<SolverGhost> _scaredGhosts() {
    if (_frameCacheActive) return _frameScaredGhosts;
    return _adapter.ghosts.where((SolverGhost g) => g.isScared).toList();
  }

  /// Returns the landing world positions of all currently flying/spawning
  /// ghosts so the solver can treat those spots as active hazards immediately.
  List<Vector2> _spawningGhostTargets() {
    if (_frameCacheActive) {
      return <Vector2>[
        for (final ({Vector2 pos, double landInSec}) e in _frameSpawningEtas)
          e.pos,
      ];
    }
    final List<Vector2> targets = <Vector2>[];
    for (final SolverGhost g in _adapter.ghosts) {
      if (g.isSpawning && g.spawnTargetPosition != null) {
        targets.add(g.spawnTargetPosition!);
      }
    }
    return targets;
  }

  /// Returns landing world positions and remaining flight seconds for all
  /// currently flying/spawning ghosts.
  List<({Vector2 pos, double landInSec})> _spawningGhostsWithEta() {
    if (_frameCacheActive) return _frameSpawningEtas;
    final List<({Vector2 pos, double landInSec})> out =
        <({Vector2 pos, double landInSec})>[];
    for (final SolverGhost g in _adapter.ghosts) {
      if (g.isSpawning && g.spawnTargetPosition != null) {
        out.add((pos: g.spawnTargetPosition!, landInSec: g.spawnRemainingSec));
      }
    }
    return out;
  }

  /// Returns percentage (0..100) of [ghosts] currently "below" Pacman in the
  /// screen/gravity downward direction `(-sin(angle), cos(angle))`.
  int _computeBelowPct(Vector2 pacPos, List<SolverGhost> ghosts, double angle) {
    if (ghosts.isEmpty) return 100;
    final double gx = -sin(angle);
    final double gy = cos(angle);
    int belowCount = 0;
    for (final SolverGhost g in ghosts) {
      final double dx = g.position.x - pacPos.x;
      final double dy = g.position.y - pacPos.y;
      if (dx * gx + dy * gy > 0) {
        belowCount++;
      }
    }
    return (belowCount * 100 / ghosts.length).round();
  }

  /// Returns proximity-weighted fraction (0.0..1.0) of [ghosts] that are
  /// "below" a grid position `(pacR, pacC)` under gravity angle [angle].
  /// Nearby ghosts are weighted much more heavily than distant ghosts.
  double _computeBelowRatioAtGrid(
    double pacR,
    double pacC,
    List<SolverGhost> ghosts,
    double angle,
  ) {
    if (ghosts.isEmpty) return 1.0;
    final double gx = -sin(angle);
    final double gy = cos(angle);
    double belowWeight = 0;
    double totalWeight = 0;
    for (final SolverGhost g in ghosts) {
      final (double gr, double gc) = _worldToGridFloat(g.position);
      final double dx = gc - pacC;
      final double dy = gr - pacR;
      final double dist = sqrt(dx * dx + dy * dy);
      final double w = 1.0 / (1.0 + dist * 0.25);
      totalWeight += w;
      if (dx * gx + dy * gy > 0) {
        belowWeight += w;
      }
    }
    return totalWeight > 0 ? belowWeight / totalWeight : 1.0;
  }

  /// Returns true if grid row [r] (or an immediately adjacent row) is a
  /// horizontal portal tunnel.
  bool _isPortalRow(double r) {
    if (!_hasPortal || _portalRow.isEmpty) return false;
    final int ri = r.round().clamp(0, _rows - 1);
    return _portalRow[ri];
  }

  /// Wraps a horizontal grid delta `dc` across the left/right portal tunnel
  /// when the current maze actually has a horizontal portal.
  double _wrappedDc(double dc) {
    if (_hasPortal && dc.abs() > _cols * 0.5) {
      return dc - dc.sign * _cols;
    }
    return dc;
  }

  /// Wraps a horizontal grid delta `dc` only when both [r1] and [r2] lie on a
  /// portal row, so entities on walled rows never see phantom wrap-around
  /// proximity across solid outer walls.
  double _wrappedDcAt(double dc, double r1, double r2) {
    if (_isPortalRow(r1) && _isPortalRow(r2) && dc.abs() > _cols * 0.5) {
      return dc - dc.sign * _cols;
    }
    return dc;
  }

  /// Wraps a horizontal world delta `(xTo - xFrom) / bw` across the portal.
  double _wrappedDxBlocks(double xFrom, double xTo, double bw) {
    return _wrappedDc((xTo - xFrom) / bw);
  }

  /// Euclidean distance in blocks between [a] and [b], respecting horizontal
  /// portal wrap-around.
  double _wrappedDistBlocks(Vector2 a, Vector2 b, double bw) {
    final double dx = _wrappedDxBlocks(a.x, b.x, bw);
    final double dy = (b.y - a.y) / bw;
    return sqrt(dx * dx + dy * dy);
  }

  Set<Object> _updateGhostVelocities(List<SolverGhost> ghosts, double dt) {
    final double bw = _adapter.blockWidth;
    final Set<Object> activeSet = <Object>{
      for (final SolverGhost g in ghosts) g.id,
    };
    _ghostVelBlocks.removeWhere((Object id, _) => !activeSet.contains(id));
    for (final SolverGhost g in ghosts) {
      _ghostVelBlocks
          .putIfAbsent(g.id, Vector2.zero)
          .setValues(g.velocity.x / bw, g.velocity.y / bw);
    }
    return activeSet;
  }

  /// Multi-source BFS from all dangerous ghosts, returning corridor step
  /// distance from the nearest dangerous ghost for every cell.
  ///
  /// On homing-ghost levels, a freshly spawned flying ghost (`landInSec > 0.45`)
  /// targeting a cell right beneath Pacman (`<= 3.0` blocks away) is NOT seeded
  /// into `ghostDist` yet so BFS stays unblinded to route Pacman forward away
  /// from it (while MPC uses its exact `landInSec` and `_recentTrail` blocks
  /// immediate backtracking). Once Pacman moves > 3 blocks away OR the ghost
  /// is within 0.45s of landing, its target cell is seeded at `gDist = 0`.
  List<List<int>> _computeGhostDistGrid(
    List<SolverGhost> dangerGhosts, {
    Vector2? pacPos,
  }) {
    const int inf = 999;
    final List<List<int>> gDist = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, inf),
    );
    final List<({Vector2 pos, double landInSec})> spawningEtas =
        _spawningGhostsWithEta();
    if (dangerGhosts.isEmpty && spawningEtas.isEmpty) {
      return gDist;
    }

    final Int32List q = _bfsQueue;
    final int qCap = q.length;
    int qHead = 0;
    int qTail = 0;
    final int cols = _cols;

    for (final SolverGhost g in dangerGhosts) {
      final (int gi, int gj) = _worldToCell(g.position);
      final (int pi, int pj) = _nearestPassable(gi, gj);
      if (gDist[pi][pj] != 0) {
        gDist[pi][pj] = 0;
        q[qTail++] = pi * cols + pj;
        if (qTail == qCap) qTail = 0;
      }
    }

    // Treat the landing position of currently flying/spawning ghosts as active
    // hazards, except brand-new homing spawns right under Pacman's feet while
    // Pacman is still rolling out of them.
    final double bw = _adapter.blockWidth;
    for (final ({Vector2 pos, double landInSec}) spn in spawningEtas) {
      if (_adapter.homingGhosts &&
          pacPos != null &&
          spn.landInSec > 0.45 &&
          _wrappedDistBlocks(pacPos, spn.pos, bw) <= 3.0) {
        continue;
      }
      final (int gi, int gj) = _worldToCell(spn.pos);
      final (int pi, int pj) = _nearestPassable(gi, gj);
      if (gDist[pi][pj] != 0) {
        gDist[pi][pj] = 0;
        q[qTail++] = pi * cols + pj;
        if (qTail == qCap) qTail = 0;
      }
    }

    // On non-homing spawner levels (e.g. L3-L6), avoid the fixed ghost spawn
    // point: phase down the wider avoidance radius in the last 10 pellets,
    // and at <= 6 pellets only block the exact spawn cell itself (no BFS flood)
    // so Pacman never routes directly through the spawner while still freely
    // sweeping adjacent pellets.
    final int remPellets = _adapter.pelletsRemaining;
    if (_adapter.multipleSpawningGhosts && !_adapter.homingGhosts) {
      final (int si, int sj) = _worldToCell(_adapter.ghostStart);
      final (int pi, int pj) = _nearestPassable(si, sj);
      if (remPellets > 6) {
        final int seedDist = remPellets <= 10 ? 2 : 1;
        if (gDist[pi][pj] > seedDist) {
          gDist[pi][pj] = seedDist;
          q[qTail++] = pi * cols + pj;
          if (qTail == qCap) qTail = 0;
        }
      } else {
        // Exact 1-cell hazard only (don't enqueue into BFS flood).
        gDist[pi][pj] = 0;
      }
    }

    while (qHead != qTail) {
      final int idx = q[qHead++];
      if (qHead == qCap) qHead = 0;
      final int ci = idx ~/ cols;
      final int cj = idx - ci * cols;
      final int nextDist = gDist[ci][cj] + 1;
      for (final (int di, int dj) in MazeSolver._dirs) {
        final int ni = ci + di;
        int nj = cj + dj;
        if (ni < 0 || ni >= _rows) continue;
        if (nj < 0) {
          nj = cols - 1;
        } else if (nj >= cols) {
          nj = 0;
        }
        if (gDist[ni][nj] <= nextDist) continue;
        if (_passableFlat[ni * cols + nj] == 0) continue;
        gDist[ni][nj] = nextDist;
        q[qTail++] = ni * cols + nj;
        if (qTail == qCap) qTail = 0;
      }
    }
    return gDist;
  }
}
