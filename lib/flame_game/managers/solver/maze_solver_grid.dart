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
    _ghostDistFlat = Int32List(cellCount);
    _gDistPrevMazeId = -999;
    _gDistPrevSeedCount = -1;
    _bfsDist = Int32List(cellCount);
    _bfsParent = Int32List(cellCount);
    _bfsDist2 = Int32List(cellCount);
    _bfsParent2 = Int32List(cellCount);
    _bfsDistAlt = Int32List(cellCount);
    _bfsParentAlt = Int32List(cellCount);
    _bfsMoveCost = Float64List(cellCount);
    _bfsQueue = Int32List(cellCount + 1);
    _bfsInQueue = Uint8List(cellCount);
    _pathBuf = Int32List(cellCount + 1);
    _bfsCache0MazeId = -999;
    _bfsCache1MazeId = -999;
    _pelIndexAtCell = Int32List(cellCount);
    _lockedRankAtCell = Int32List(cellCount);
    _cellStampBuf = Int32List(cellCount);
    _cellStampGen = 0;
    _trailStampBuf = Int32List(cellCount);
    _trailStampGen = 0;
    _blkVisitStamp = Int32List(cellCount);
    _blkVisitGen = 0;
    _blkPrevStamp = Int32List(cellCount);
    _blkPrevGen = 0;
    _cachedPelletCount = -1;
    _cachedPelletMazeId = -999;
    _portalRow = List<bool>.generate(
      _rows,
      (int i) => _passable[i][0] && _passable[i][_cols - 1],
    );
    _portalRowFlat = Uint8List(_rows);
    for (int i = 0; i < _rows; i++) {
      _portalRowFlat[i] = _portalRow[i] ? 1 : 0;
    }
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
    _cellDegreeFlat = Int32List(cellCount);
    for (int i = 0; i < _rows; i++) {
      final int rowOff = i * _cols;
      for (int j = 0; j < _cols; j++) {
        _cellDegreeFlat[rowOff + j] = _cellDegree[i][j];
      }
    }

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
    _downDrainDcFlat = Int32List(cellCount);
    _upDrainDcFlat = Int32List(cellCount);
    for (int i = 0; i < _rows; i++) {
      final int rowOff = i * _cols;
      for (int j = 0; j < _cols; j++) {
        _downDrainDcFlat[rowOff + j] = _downDrainDc[i][j];
        _upDrainDcFlat[rowOff + j] = _upDrainDc[i][j];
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

  /// Refreshes the flat typed-array pellet cache only when a pellet was eaten
  /// or the maze changed (pellets never move, so ~244 refreshes/level instead
  /// of 60x/second).
  void _ensurePelletCache() {
    final int rem = _adapter.pelletsRemaining;
    final int mId = _adapter.mazeId;
    if (_cachedPelletCount == rem && _cachedPelletMazeId == mId) {
      return;
    }
    final int t0 = MazeSolver.profilingEnabled
        ? _profSw.elapsedMicroseconds
        : 0;
    final List<SolverPellet> list = _adapter.pellets;
    final int n = list.length;
    if (_pelRow.length < n) {
      _pelRow = Int32List(n);
      _pelCol = Int32List(n);
      _pelCellIdx = Int32List(n);
      _pelUniqueIdx = Int32List(n);
      _pelWorldX = Float64List(n);
      _pelWorldY = Float64List(n);
      _pelGridR = Float64List(n);
      _pelGridC = Float64List(n);
      _pelIsSuper = Uint8List(n);
    }
    _pelIndexAtCell.fillRange(0, _pelIndexAtCell.length, -1);
    final double bw = _adapter.blockWidth;
    final double halfColsOff = _adapter.layoutCols * 0.5 - 1.0;
    final double halfRowsOff = _adapter.layoutRows * 0.5 - 1.0;
    final int cols = _cols;
    int uniqueCount = 0;
    for (int i = 0; i < n; i++) {
      final SolverPellet p = list[i];
      final double wx = p.position.x;
      final double wy = p.position.y;
      final double gc = wx / bw + halfColsOff;
      final double gr = wy / bw + halfRowsOff;
      final int r0 = gr.round().clamp(0, _rows - 1);
      final int c0 = gc.round().clamp(0, cols - 1);
      int pr = r0;
      int pc = c0;
      if (_passableFlat[r0 * cols + c0] == 0) {
        final (int nr, int nc) = _nearestPassable(r0, c0);
        pr = nr;
        pc = nc;
      }
      final int cIdx = pr * cols + pc;
      _pelRow[i] = pr;
      _pelCol[i] = pc;
      _pelCellIdx[i] = cIdx;
      _pelWorldX[i] = wx;
      _pelWorldY[i] = wy;
      _pelGridR[i] = gr;
      _pelGridC[i] = gc;
      _pelIsSuper[i] = p.isSuper ? 1 : 0;
      final int prev = _pelIndexAtCell[cIdx];
      _pelIndexAtCell[cIdx] = i;
      if (prev < 0) {
        _pelUniqueIdx[uniqueCount++] = i;
      } else {
        // Keep last-write-wins matching Map<(int, int), SolverPellet>.
        for (int u = uniqueCount - 1; u >= 0; u--) {
          if (_pelUniqueIdx[u] == prev) {
            _pelUniqueIdx[u] = i;
            break;
          }
        }
      }
    }
    _pelCount = n;
    _pelUniqueCount = uniqueCount;
    _cachedPelletCount = rem;
    _cachedPelletMazeId = mId;
    if (MazeSolver.profilingEnabled) {
      _profPelletsSnapUs += _profSw.elapsedMicroseconds - t0;
    }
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
    if (_frameCacheActive && identical(ghosts, _frameDangerGhosts)) {
      final double px = pacPos.x;
      final double py = pacPos.y;
      final Float64List fx = _fgDangerX;
      final Float64List fy = _fgDangerY;
      final int n = _fgDangerCount;
      for (int i = 0; i < n; i++) {
        if ((fx[i] - px) * gx + (fy[i] - py) * gy > 0) {
          belowCount++;
        }
      }
      return (belowCount * 100 / n).round();
    }
    for (final SolverGhost g in ghosts) {
      final double dx = g.position.x - pacPos.x;
      final double dy = g.position.y - pacPos.y;
      if (dx * gx + dy * gy > 0) {
        belowCount++;
      }
    }
    return (belowCount * 100 / ghosts.length).round();
  }

  /// Wraps a horizontal grid delta `dc` across the left/right portal tunnel
  /// when the current maze actually has a horizontal portal.
  double _wrappedDc(double dc) {
    if (_hasPortal && dc.abs() > _cols * 0.5) {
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
    final Set<Object> activeSet = _activeGhostIdsBuf..clear();
    for (int i = 0; i < ghosts.length; i++) {
      activeSet.add(ghosts[i].id);
    }
    _ghostVelBlocks.removeWhere((Object id, _) => !activeSet.contains(id));
    for (int i = 0; i < ghosts.length; i++) {
      final SolverGhost g = ghosts[i];
      _ghostVelBlocks
          .putIfAbsent(g.id, Vector2.zero)
          .setValues(g.velocity.x / bw, g.velocity.y / bw);
    }
    return activeSet;
  }

  /// Multi-source BFS from all dangerous ghosts, returning corridor step
  /// distance from the nearest dangerous ghost for every cell.
  ///
  /// Uses exact seed-cell signature caching: when the set of ghost/spawner
  /// seed cells is unchanged since the previous tick, reuses `_ghostDistFlat`
  /// directly (exact bit-for-bit match, zero BFS work).
  Int32List _computeGhostDistGrid(
    List<SolverGhost> dangerGhosts, {
    Vector2? pacPos,
  }) {
    const int inf = 999;
    final Int32List gDist = _ghostDistFlat;
    final int rows = _rows;
    final int cols = _cols;
    final Uint8List passFlat = _passableFlat;
    final bool useFlatFrame =
        _frameCacheActive && identical(dangerGhosts, _frameDangerGhosts);
    final int nDanger = useFlatFrame ? _fgDangerCount : dangerGhosts.length;
    final int nSpawn = useFlatFrame
        ? _fgSpawnCount
        : _spawningGhostsWithEta().length;

    final int maxSeeds = nDanger + nSpawn + 1;
    if (_gDistCurSeeds.length < maxSeeds) {
      _gDistCurSeeds = Int32List(maxSeeds);
      _gDistPrevSeeds = Int32List(maxSeeds);
    }
    final Int32List curSeeds = _gDistCurSeeds;
    final int seedStamp = ++_cellStampGen;
    int seedCount = 0;

    if (useFlatFrame) {
      final Int32List cR = _fgDangerCellR;
      final Int32List cC = _fgDangerCellC;
      for (int i = 0; i < nDanger; i++) {
        final int gi = cR[i];
        final int gj = cC[i];
        int pIdx = gi * cols + gj;
        if (passFlat[pIdx] == 0) {
          final (int pi, int pj) = _nearestPassable(gi, gj);
          pIdx = pi * cols + pj;
        }
        if (_cellStampBuf[pIdx] != seedStamp) {
          _cellStampBuf[pIdx] = seedStamp;
          curSeeds[seedCount++] = pIdx;
        }
      }
      if (nSpawn > 0) {
        final double bw = _adapter.blockWidth;
        final bool isHoming = _adapter.homingGhosts;
        final double pacX = pacPos?.x ?? 0.0;
        final double pacY = pacPos?.y ?? 0.0;
        final Float64List sX = _fgSpawnX;
        final Float64List sY = _fgSpawnY;
        final Float64List sGr = _fgSpawnGr;
        final Float64List sGc = _fgSpawnGc;
        final Float64List sLand = _fgSpawnLandIn;
        final int maxR = rows - 1;
        final int maxC = cols - 1;
        for (int i = 0; i < nSpawn; i++) {
          if (isHoming && pacPos != null && sLand[i] > 0.45) {
            final double dx = _wrappedDxBlocks(pacX, sX[i], bw);
            final double dy = (sY[i] - pacY) / bw;
            if (dx * dx + dy * dy <= 9.0) {
              continue;
            }
          }
          int gi = sGr[i].round();
          if (gi < 0) {
            gi = 0;
          } else if (gi > maxR) {
            gi = maxR;
          }
          int gj = sGc[i].round();
          if (gj < 0) {
            gj = 0;
          } else if (gj > maxC) {
            gj = maxC;
          }
          int pIdx = gi * cols + gj;
          if (passFlat[pIdx] == 0) {
            final (int pi, int pj) = _nearestPassable(gi, gj);
            pIdx = pi * cols + pj;
          }
          if (_cellStampBuf[pIdx] != seedStamp) {
            _cellStampBuf[pIdx] = seedStamp;
            curSeeds[seedCount++] = pIdx;
          }
        }
      }
    } else {
      for (final SolverGhost g in dangerGhosts) {
        final (int gi, int gj) = _worldToCell(g.position);
        int pIdx = gi * cols + gj;
        if (passFlat[pIdx] == 0) {
          final (int pi, int pj) = _nearestPassable(gi, gj);
          pIdx = pi * cols + pj;
        }
        if (_cellStampBuf[pIdx] != seedStamp) {
          _cellStampBuf[pIdx] = seedStamp;
          curSeeds[seedCount++] = pIdx;
        }
      }
      final double bw = _adapter.blockWidth;
      for (final ({Vector2 pos, double landInSec}) spn
          in _spawningGhostsWithEta()) {
        if (_adapter.homingGhosts &&
            pacPos != null &&
            spn.landInSec > 0.45 &&
            _wrappedDistBlocks(pacPos, spn.pos, bw) <= 3.0) {
          continue;
        }
        final (int gi, int gj) = _worldToCell(spn.pos);
        int pIdx = gi * cols + gj;
        if (passFlat[pIdx] == 0) {
          final (int pi, int pj) = _nearestPassable(gi, gj);
          pIdx = pi * cols + pj;
        }
        if (_cellStampBuf[pIdx] != seedStamp) {
          _cellStampBuf[pIdx] = seedStamp;
          curSeeds[seedCount++] = pIdx;
        }
      }
    }

    int fixedSeed = -1;
    int fixedVal = -1;
    if (_adapter.multipleSpawningGhosts && !_adapter.homingGhosts) {
      final (int si, int sj) = _worldToCell(_adapter.ghostStart);
      final (int pi, int pj) = _nearestPassable(si, sj);
      fixedSeed = pi * cols + pj;
      final int remPellets = _adapter.pelletsRemaining;
      fixedVal = remPellets > 6 ? (remPellets <= 10 ? 2 : 1) : 0;
    }

    // Exact cache hit check: if every 0-seed cell and fixed-spawner seed
    // matches the previous tick, `_ghostDistFlat` is already exact.
    if (_gDistPrevMazeId == _cachedMazeId &&
        _gDistPrevSeedCount == seedCount &&
        _gDistPrevFixedSeed == fixedSeed &&
        _gDistPrevFixedVal == fixedVal) {
      bool same = true;
      final Int32List prevSeeds = _gDistPrevSeeds;
      for (int i = 0; i < seedCount; i++) {
        if (curSeeds[i] != prevSeeds[i]) {
          same = false;
          break;
        }
      }
      if (same) {
        return gDist;
      }
    }

    _gDistPrevMazeId = _cachedMazeId;
    _gDistPrevSeedCount = seedCount;
    _gDistPrevFixedSeed = fixedSeed;
    _gDistPrevFixedVal = fixedVal;
    final Int32List prevSeeds = _gDistPrevSeeds;
    for (int i = 0; i < seedCount; i++) {
      prevSeeds[i] = curSeeds[i];
    }
    _ghostDistGen++;

    gDist.fillRange(0, gDist.length, inf);
    if (seedCount == 0 && fixedSeed < 0) {
      return gDist;
    }

    final Int32List q = _bfsQueue;
    final int qCap = q.length;
    int qHead = 0;
    int qTail = 0;
    for (int i = 0; i < seedCount; i++) {
      final int pIdx = curSeeds[i];
      gDist[pIdx] = 0;
      q[qTail++] = pIdx;
      if (qTail == qCap) qTail = 0;
    }

    if (fixedSeed >= 0) {
      if (fixedVal > 0) {
        if (gDist[fixedSeed] > fixedVal) {
          gDist[fixedSeed] = fixedVal;
          q[qTail++] = fixedSeed;
          if (qTail == qCap) qTail = 0;
        }
      } else {
        // Exact 1-cell hazard only (don't enqueue into BFS flood).
        gDist[fixedSeed] = 0;
      }
    }

    while (qHead != qTail) {
      final int idx = q[qHead++];
      if (qHead == qCap) qHead = 0;
      final int ci = idx ~/ cols;
      final int cj = idx - ci * cols;
      final int nextDist = gDist[idx] + 1;

      if (ci > 0) {
        final int nIdx = idx - cols;
        if (gDist[nIdx] > nextDist && passFlat[nIdx] != 0) {
          gDist[nIdx] = nextDist;
          q[qTail++] = nIdx;
          if (qTail == qCap) qTail = 0;
        }
      }
      if (ci + 1 < rows) {
        final int nIdx = idx + cols;
        if (gDist[nIdx] > nextDist && passFlat[nIdx] != 0) {
          gDist[nIdx] = nextDist;
          q[qTail++] = nIdx;
          if (qTail == qCap) qTail = 0;
        }
      }
      final int leftIdx = cj > 0 ? idx - 1 : idx + cols - 1;
      if (gDist[leftIdx] > nextDist && passFlat[leftIdx] != 0) {
        gDist[leftIdx] = nextDist;
        q[qTail++] = leftIdx;
        if (qTail == qCap) qTail = 0;
      }
      final int rightIdx = cj + 1 < cols ? idx + 1 : idx - cols + 1;
      if (gDist[rightIdx] > nextDist && passFlat[rightIdx] != 0) {
        gDist[rightIdx] = nextDist;
        q[qTail++] = rightIdx;
        if (qTail == qCap) qTail = 0;
      }
    }
    return gDist;
  }
}
