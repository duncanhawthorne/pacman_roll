import 'dart:collection';
import 'dart:math';

import 'package:flame/components.dart';

import 'solver_world_adapter.dart';

enum SolverMode { sweep, reposition, superSeek, stuck }

double smallAngle(double a) {
  double r = a % (2 * pi);
  if (r > pi) r -= 2 * pi;
  if (r < -pi) r += 2 * pi;
  return r;
}

typedef _RolloutResult = ({
  double score,
  double minSep,
  double endMinSep,
  bool minSepFromSpawning,
});

/// Shared pure-Dart two-layer (Macro + Micro) automated solver used by BOTH
/// the live Flutter/Flame game (`MazeSolver`) and the headless `dart test`
/// regression suite.
class MazeSolverCore {
  MazeSolverCore(this.world);

  final SolverWorldAdapter world;

  static const double _seekAngularSpeed = 9.0;
  static const double _evadeAngularSpeed = 14.0;
  static const int _ghostAvoidSteps = 4;
  static const double _perpBrakeGain = 0.28;
  static const int _lookaheadSteps = 3;
  static const int _simSteps = 10;
  static const double _simDt = 0.09;
  static const double _simMaxSpeedBlocks = 26.0;
  static const double _simGhostRangeBlocks = 14.0;
  static const int _simMaxGhosts = 14;
  static const double _maxRepositionSec = 1.1;
  static const List<(int, int)> _dirs = <(int, int)>[
    (-1, 0),
    (1, 0),
    (0, -1),
    (0, 1),
  ];

  static const List<(int, int)> _openingRoute = <(int, int)>[
    (23, 22),
    (1, 22),
    (1, 16),
    (5, 16),
    (6, 27),
    (9, 27),
    (9, 23),
    (1, 23),
    (1, 27),
    (5, 27),
    (5, 2),
    (9, 2),
    (9, 7),
    (1, 7),
    (1, 13),
    (6, 13),
    (5, 2),
    (1, 2),
    (1, 13),
    (6, 13),
    (6, 10),
    (9, 10),
    (8, 13),
    (8, 10),
    (5, 10),
    (5, 19),
    (8, 19),
    (8, 16),
    (9, 19),
  ];

  static const List<(int, int)> _homingOpeningRoute = <(int, int)>[
    (23, 22),
    (1, 22),
    (1, 16),
    (5, 16),
    (6, 27),
    (9, 27),
    (9, 23),
    (1, 23),
    (1, 27),
    (5, 27),
    (5, 2),
    (9, 2),
    (9, 7),
    (1, 7),
    (1, 13),
    (6, 13),
    (5, 2),
    (1, 2),
    (1, 13),
    (6, 13),
    (6, 10),
    (8, 10),
    (8, 13),
    (11, 13),
    (11, 16),
    (8, 16),
    (8, 19),
    (5, 19),
  ];

  int _cachedMazeId = -999;
  int _rows = 0;
  int _cols = 0;
  List<List<bool>> _passable = <List<bool>>[];
  List<List<int>> _cellDegree = <List<int>>[];
  List<List<int>> _downDrop = <List<int>>[];
  List<List<int>> _upDrop = <List<int>>[];
  List<List<int>> _downDrainDc = <List<int>>[];
  List<List<int>> _upDrainDc = <List<int>>[];

  double _currentAngle = 0;
  double _desiredAngle = 0;
  int _preferredRotDir = 0;
  SolverMode _mode = SolverMode.sweep;
  double _repositionElapsed = 0;
  (int, int)? _lastTargetCell;
  (int, int)? _lastWaypointCell;
  double? _lastMpcStage2Angle;
  String _lastMacroPhase = 'open';
  int _openingWaypointIdx = 0;
  String _lastSeekReason = 'direct';
  String _lastMicroReason = 'clear';
  double _evadeCommitRemaining = 0;
  double _lastPelletEatSec = 0;
  int _lastPelletCountForHunger = -1;
  double _elapsedSec = 0;
  int _lastDeaths = 0;

  final Vector2 _pacVelBlocks = Vector2.zero();
  double _lastSpeedBlocksPerSec = 0;
  final Queue<((int, int), double)> _recentTrail =
      Queue<((int, int), double)>();

  final Vector2 _lastProgressPos = Vector2.zero();
  double _stuckElapsed = 0;
  double _recoveryRemaining = 0;
  double _recoveryAngle = 0;
  double _funnelPauseSec = 0;
  double _funnelCooldownSec = 0;
  final Vector2 _lastFunnelPos = Vector2.zero();

  int funnelTriggers = 0;

  int get rows => _rows;
  int get cols => _cols;
  double get currentAngle => _currentAngle;
  double get desiredAngle => _desiredAngle;
  SolverMode get mode => _mode;
  double? get lastMpcStage2Angle => _lastMpcStage2Angle;
  (int, int)? get lastTargetCell => _lastTargetCell;
  (int, int)? get lastWaypointCell => _lastWaypointCell;
  String get lastMacroPhase => _lastMacroPhase;
  String get lastSeekReason => _lastSeekReason;
  String get lastMicroReason => _lastMicroReason;
  Iterable<((int, int), double)> get recentTrail => _recentTrail;

  double get _simGravityBlocks => world.levelSpeed / world.blockWidth;

  List<(int, int)> get _activeOpeningRoute =>
      world.homingGhosts ? _homingOpeningRoute : _openingRoute;

  void reset() {
    _currentAngle = 0;
    _desiredAngle = 0;
    _preferredRotDir = 0;
    _mode = SolverMode.sweep;
    _repositionElapsed = 0;
    _lastTargetCell = null;
    _lastWaypointCell = null;
    _lastMpcStage2Angle = null;
    _lastMacroPhase = 'open';
    _openingWaypointIdx = 0;
    _lastSeekReason = 'direct';
    _lastMicroReason = 'clear';
    _evadeCommitRemaining = 0;
    _lastPelletEatSec = 0;
    _lastPelletCountForHunger = -1;
    _elapsedSec = 0;
    _lastDeaths = 0;
    _pacVelBlocks.setZero();
    _lastSpeedBlocksPerSec = 0;
    _recentTrail.clear();
    _lastProgressPos.setZero();
    _stuckElapsed = 0;
    _recoveryRemaining = 0;
    _recoveryAngle = 0;
    _funnelPauseSec = 0;
    _funnelCooldownSec = 0;
    _lastFunnelPos.setZero();
    funnelTriggers = 0;
  }

  void _ensureGridCache() {
    if (_cachedMazeId == world.mazeId && _passable.isNotEmpty) return;
    _cachedMazeId = world.mazeId;
    _rows = world.layoutRows - 1;
    _cols = world.layoutCols - 1;
    _passable = List<List<bool>>.generate(
      _rows,
      (int i) => List<bool>.generate(_cols, (int j) {
        return !world.wallAt(i, j) &&
            !world.wallAt(i + 1, j) &&
            !world.wallAt(i, j + 1) &&
            !world.wallAt(i + 1, j + 1);
      }),
    );
    _cellDegree = List<List<int>>.generate(
      _rows,
      (int i) => List<int>.generate(_cols, (int j) {
        if (!_passable[i][j]) return 0;
        int deg = 0;
        for (final (int di, int dj) in _dirs) {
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

  (double, double) _worldToGridFloat(Vector2 pos) {
    final double bw = world.blockWidth;
    final double c = pos.x / bw + world.layoutCols / 2.0 - 1.0;
    final double r = pos.y / bw + world.layoutRows / 2.0 - 1.0;
    return (r, c);
  }

  (int, int) _worldToCell(Vector2 pos) {
    final (double r, double c) = _worldToGridFloat(pos);
    return (r.round().clamp(0, _rows - 1), c.round().clamp(0, _cols - 1));
  }

  Vector2 cellToWorld(int i, int j) {
    return world.locationOfIJ(i, j, ioffset: 0.5, joffset: 0.5);
  }

  (int, int) _nearestPassable(int startI, int startJ) {
    final int si = startI.clamp(0, _rows - 1);
    final int sj = startJ.clamp(0, _cols - 1);
    if (_passable[si][sj]) return (si, sj);
    for (int r = 1; r <= 3; r++) {
      for (int di = -r; di <= r; di++) {
        for (int dj = -r; dj <= r; dj++) {
          final int ni = si + di;
          final int nj = sj + dj;
          if (ni >= 0 && ni < _rows && nj >= 0 && nj < _cols) {
            if (_passable[ni][nj]) return (ni, nj);
          }
        }
      }
    }
    return (si, sj);
  }

  bool _isGridFloatPassable(double r, double c) {
    final int ri = r.round();
    int ci = c.round();
    if (ri < 0 || ri >= _rows) return false;
    if (ci < 0) ci += _cols;
    if (ci >= _cols) ci -= _cols;
    if (ci < 0 || ci >= _cols) return false;
    return _passable[ri][ci];
  }

  double _wrappedDc(double dc) {
    if (dc.abs() > _cols * 0.5) return dc - dc.sign * _cols;
    return dc;
  }

  double _wrappedDxBlocks(double fromX, double toX, double bw) {
    double dx = (toX - fromX) / bw;
    if (dx.abs() > _cols * 0.5) dx -= dx.sign * _cols;
    return dx;
  }

  double _wrappedDistBlocks(Vector2 a, Vector2 b, double bw) {
    final double dx = _wrappedDxBlocks(a.x, b.x, bw);
    final double dy = (b.y - a.y) / bw;
    return sqrt(dx * dx + dy * dy);
  }

  List<SolverGhost> _dangerousGhosts() {
    return world.ghosts.where((SolverGhost g) => g.isDangerous).toList();
  }

  List<({Vector2 pos, double landInSec})> _spawningGhostsWithEta() {
    final List<({Vector2 pos, double landInSec})> out =
        <({Vector2 pos, double landInSec})>[];
    for (final SolverGhost g in world.ghosts) {
      if (g.isSpawning && g.spawnTargetPosition != null) {
        out.add((pos: g.spawnTargetPosition!, landInSec: g.spawnRemainingSec));
      }
    }
    return out;
  }

  List<List<int>> _computeGhostDistGrid(
    List<SolverGhost> ghosts, {
    Vector2? pacPos,
  }) {
    final List<List<int>> dist = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, 999),
    );
    final Queue<(int, int)> q = Queue<(int, int)>();
    final double bw = world.blockWidth;

    for (final SolverGhost g in ghosts) {
      final (int gi, int gj) = _worldToCell(g.position);
      final (int si, int sj) = _nearestPassable(gi, gj);
      if (dist[si][sj] > 0) {
        dist[si][sj] = 0;
        q.add((si, sj));
      }
    }
    for (final ({Vector2 pos, double landInSec}) spn
        in _spawningGhostsWithEta()) {
      if (world.homingGhosts &&
          spn.landInSec > 0.45 &&
          pacPos != null &&
          _wrappedDistBlocks(pacPos, spn.pos, bw) <= 3.0) {
        continue;
      }
      final (int gi, int gj) = _worldToCell(spn.pos);
      final (int si, int sj) = _nearestPassable(gi, gj);
      if (dist[si][sj] > 0) {
        dist[si][sj] = 0;
        q.add((si, sj));
      }
    }
    if (world.multipleSpawningGhosts && !world.homingGhosts) {
      final (int gi, int gj) = _worldToCell(world.ghostStart);
      final (int si, int sj) = _nearestPassable(gi, gj);
      if (dist[si][sj] > 0) {
        dist[si][sj] = 0;
        q.add((si, sj));
      }
    }

    while (q.isNotEmpty) {
      final (int i, int j) = q.removeFirst();
      final int nd = dist[i][j] + 1;
      for (final (int di, int dj) in _dirs) {
        final int ni = i + di;
        int nj = j + dj;
        if (ni < 0 || ni >= _rows) continue;
        if (nj < 0) nj = _cols - 1;
        if (nj >= _cols) nj = 0;
        if (!_passable[ni][nj] || dist[ni][nj] <= nd) continue;
        dist[ni][nj] = nd;
        q.add((ni, nj));
      }
    }
    return dist;
  }

  ({List<List<int>> dist, List<List<(int, int)?>> parent}) _runBfs(
    (int, int) start,
    List<List<int>> ghostDist, {
    required int minSafeGhostDist,
  }) {
    final List<List<int>> dist = List<List<int>>.generate(
      _rows,
      (_) => List<int>.filled(_cols, -1),
    );
    final List<List<(int, int)?>> parent = List<List<(int, int)?>>.generate(
      _rows,
      (_) => List<(int, int)?>.filled(_cols, null),
    );
    final Set<(int, int)> flyingLandingCells = <(int, int)>{};
    if (world.homingGhosts && minSafeGhostDist >= 0) {
      for (final ({Vector2 pos, double landInSec}) spn
          in _spawningGhostsWithEta()) {
        final (int sr, int sc) = _worldToCell(spn.pos);
        final (int pr, int pc) = _nearestPassable(sr, sc);
        if ((pr, pc) != start) {
          flyingLandingCells.add((pr, pc));
        }
      }
    }

    final Queue<(int, int)> q = Queue<(int, int)>();
    dist[start.$1][start.$2] = 0;
    q.add(start);
    while (q.isNotEmpty) {
      final (int i, int j) = q.removeFirst();
      final int nd = dist[i][j] + 1;
      for (final (int di, int dj) in _dirs) {
        final int ni = i + di;
        int nj = j + dj;
        if (ni < 0 || ni >= _rows) continue;
        if (nj < 0) nj = _cols - 1;
        if (nj >= _cols) nj = 0;
        if (!_passable[ni][nj] || dist[ni][nj] >= 0) continue;
        if (flyingLandingCells.contains((ni, nj))) continue;
        if (minSafeGhostDist >= 0 && ghostDist[ni][nj] < minSafeGhostDist) {
          continue;
        }
        dist[ni][nj] = nd;
        parent[ni][nj] = (i, j);
        q.add((ni, nj));
      }
    }
    return (dist: dist, parent: parent);
  }

  (int, int) _waypointAlongPath(
    (int, int) start,
    (int, int) target,
    List<List<(int, int)?>> parent,
  ) {
    final List<(int, int)> path = <(int, int)>[];
    (int, int)? cur = target;
    int guard = _rows * _cols;
    while (cur != null && cur != start && guard-- > 0) {
      path.add(cur);
      cur = parent[cur.$1][cur.$2];
    }
    if (path.isEmpty) return target;
    final List<(int, int)> forward = path.reversed.toList();
    final (int, int) first = forward.first;
    final int dR = first.$1 - start.$1;
    int dC = first.$2 - start.$2;
    if (dC.abs() > 1) dC = -dC.sign;
    (int, int) wp = first;
    final int maxSteps = min(_lookaheadSteps, forward.length);
    for (int k = 1; k < maxSteps; k++) {
      final (int, int) prev = forward[k - 1];
      final (int, int) next = forward[k];
      final int sR = next.$1 - prev.$1;
      int sC = next.$2 - prev.$2;
      if (sC.abs() > 1) sC = -sC.sign;
      if (sR == dR && sC == dC) {
        wp = next;
      } else {
        break;
      }
    }
    return wp;
  }

  ({
    int stepsToTurn,
    bool doubleTurnAhead,
    double? nextLegAngle,
    bool wallStopTurn,
  })
  _turnProfile(
    (int, int) start,
    (int, int) target,
    List<List<(int, int)?>> parent,
  ) {
    final List<(int, int)> path = <(int, int)>[];
    (int, int)? cur = target;
    int guard = _rows * _cols;
    while (cur != null && cur != start && guard-- > 0) {
      path.add(cur);
      cur = parent[cur.$1][cur.$2];
    }
    if (path.isEmpty) {
      return (
        stepsToTurn: 99,
        doubleTurnAhead: false,
        nextLegAngle: null,
        wallStopTurn: false,
      );
    }
    final List<(int, int)> forward = path.reversed.toList();
    final (int, int) first = forward.first;
    final int dR = first.$1 - start.$1;
    int dC = first.$2 - start.$2;
    if (dC.abs() > 1) dC = -dC.sign;
    int straight = 1;
    for (int k = 1; k < forward.length; k++) {
      final (int, int) prev = forward[k - 1];
      final (int, int) next = forward[k];
      final int sR = next.$1 - prev.$1;
      int sC = next.$2 - prev.$2;
      if (sC.abs() > 1) sC = -sC.sign;
      if (sR == dR && sC == dC) {
        straight++;
      } else {
        final double nextAngle = atan2(-sC.toDouble(), sR.toDouble());
        final int beyondR = prev.$1 + dR;
        final int beyondC = (prev.$2 + dC + _cols) % _cols;
        final bool wallStop =
            beyondR < 0 || beyondR >= _rows || !_passable[beyondR][beyondC];
        return (
          stepsToTurn: straight,
          doubleTurnAhead: false,
          nextLegAngle: nextAngle,
          wallStopTurn: wallStop,
        );
      }
    }
    return (
      stepsToTurn: 99,
      doubleTurnAhead: false,
      nextLegAngle: null,
      wallStopTurn: false,
    );
  }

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
      final double dr = gr - pacR;
      final double dc = _wrappedDc(gc - pacC);
      final double dist = sqrt(dr * dr + dc * dc);
      final double w = 1.0 / (1.0 + dist * 0.35);
      totalWeight += w;
      if (dc * gx + dr * gy > 0) belowWeight += w;
    }
    return totalWeight > 0 ? belowWeight / totalWeight : 1.0;
  }

  void update(double dt) {
    if (!world.isLive || world.isWonOrLost) return;
    final SolverPacman? pac = world.pacman;
    if (pac == null) return;

    _ensureGridCache();
    _elapsedSec += dt;
    final double bw = world.blockWidth;

    if (pac.isDead || pac.isSpawning) {
      _pacVelBlocks.setZero();
      _lastSpeedBlocksPerSec = 0;
      _currentAngle = 0;
      _preferredRotDir = 0;
      return;
    }

    _pacVelBlocks.setValues(pac.velocity.x / bw, pac.velocity.y / bw);
    _lastSpeedBlocksPerSec = _pacVelBlocks.length;

    if (world.deaths > _lastDeaths) {
      _lastDeaths = world.deaths;
      _currentAngle = 0;
      _desiredAngle = 0;
      _preferredRotDir = 0;
      _pacVelBlocks.setZero();
      _recentTrail.clear();
      _stuckElapsed = 0;
      _recoveryRemaining = 0;
      _funnelPauseSec = 0;
      _funnelCooldownSec = 0;
      _lastFunnelPos.setZero();
    }

    final (int, int) rawPacCell = _worldToCell(pac.position);
    final (int, int) pacCell = _nearestPassable(rawPacCell.$1, rawPacCell.$2);

    final int curRem = world.pellets.length;
    if (_lastPelletCountForHunger < 0 || curRem < _lastPelletCountForHunger) {
      _lastPelletEatSec = _elapsedSec;
    }
    _lastPelletCountForHunger = curRem;

    final double trailWindowSec = world.homingGhosts ? 0.5 : 3.0;
    if (_recentTrail.isEmpty || _recentTrail.last.$1 != pacCell) {
      _recentTrail.addLast((pacCell, _elapsedSec));
    }
    while (_recentTrail.isNotEmpty &&
        _elapsedSec - _recentTrail.first.$2 > trailWindowSec) {
      _recentTrail.removeFirst();
    }

    final List<SolverGhost> dangerGhosts = _dangerousGhosts();
    final List<List<int>> ghostDist = _computeGhostDistGrid(
      dangerGhosts,
      pacPos: pac.position,
    );
    final int gSteps = ghostDist[pacCell.$1][pacCell.$2];

    if (_recoveryRemaining > 0 && gSteps > 5) {
      _recoveryRemaining -= dt;
      _desiredAngle = _recoveryAngle;
      _preferredRotDir = 0;
      _mode = SolverMode.stuck;
    } else {
      _recoveryRemaining = 0;
      if (gSteps > 5 && pac.position.distanceTo(_lastProgressPos) < 0.35 * bw) {
        _stuckElapsed += dt;
        if (_stuckElapsed >= 1.4) {
          _stuckElapsed = 0;
          _recoveryAngle = smallAngle(_currentAngle + pi / 2);
          _recoveryRemaining = 0.35;
          _mode = SolverMode.stuck;
        }
      } else {
        _lastProgressPos.setFrom(pac.position);
        _stuckElapsed = 0;
      }

      if (_recoveryRemaining <= 0) {
        final ({
          (int, int) target,
          (int, int) waypoint,
          bool isSuper,
          int stepsToTurn,
          bool doubleTurnAhead,
          double? nextLegAngle,
          bool wallStopTurn,
        })?
        macro = _chooseMacroTarget(pacCell, ghostDist);

        if (macro != null) {
          _lastTargetCell = macro.target;
          _lastWaypointCell = macro.waypoint;
          final bool earlySprint = dangerGhosts.length <= 6 && gSteps >= 7;
          final double seekAngle = _computeSeekAngle(
            pac.position,
            macro.waypoint,
            stepsToTurn: macro.stepsToTurn,
            nextLegAngle: macro.nextLegAngle,
            wallStopTurn: macro.wallStopTurn,
            earlySprint: earlySprint,
            dt: dt,
          );
          _desiredAngle = _chooseMicroAngle(
            pac: pac,
            waypoint: macro.waypoint,
            seekAngle: seekAngle,
            isSuper: macro.isSuper,
            gSteps: gSteps,
            dt: dt,
            dangerGhosts: dangerGhosts,
          );
        }
      }
    }

    final bool fastTurn =
        _mode == SolverMode.reposition ||
        _lastMicroReason == 'cageExit' ||
        _lastMicroReason == 'cageGrab' ||
        _lastSeekReason.startsWith('funnel');
    final double maxSpeed = fastTurn ? _evadeAngularSpeed : _seekAngularSpeed;
    final double shortestDiff = smallAngle(_desiredAngle - _currentAngle);
    double diff = shortestDiff;
    if (_preferredRotDir != 0 && shortestDiff.abs() > 0.35) {
      if (_preferredRotDir > 0 && diff < 0) {
        diff += 2 * pi;
      } else if (_preferredRotDir < 0 && diff > 0) {
        diff -= 2 * pi;
      }
    }
    final double step = diff.clamp(-maxSpeed * dt, maxSpeed * dt);
    _currentAngle = smallAngle(_currentAngle + step);
    world.applyAngle(_currentAngle);
  }

  ({
    (int, int) target,
    (int, int) waypoint,
    bool isSuper,
    int stepsToTurn,
    bool doubleTurnAhead,
    double? nextLegAngle,
    bool wallStopTurn,
  })?
  _chooseMacroTarget((int, int) pacCell, List<List<int>> ghostDist) {
    final List<SolverPellet> activePellets = world.pellets;
    if (activePellets.isEmpty) return null;

    final Map<(int, int), SolverPellet> pelletByCell =
        <(int, int), SolverPellet>{};
    for (final SolverPellet p in activePellets) {
      final (int pr, int pc) = _worldToCell(p.position);
      pelletByCell[_nearestPassable(pr, pc)] = p;
    }

    final int topHalfMaxRow = (_rows * 0.32).round();
    int topRem = 0;
    for (final (int, int) c in pelletByCell.keys) {
      if (c.$1 <= topHalfMaxRow) topRem++;
    }

    final List<(int, int)> openRoute = _activeOpeningRoute;
    final bool canUseOpen =
        world.useScriptedOpening &&
        world.deaths == 0 &&
        _rows >= 25 &&
        _openingWaypointIdx < openRoute.length;

    if (canUseOpen) {
      _advanceOpeningRoute(pacCell, pelletByCell);
    }
    final bool inOpening = canUseOpen && _openingWaypointIdx < openRoute.length;
    _lastMacroPhase = inOpening ? 'open' : (topRem > 0 ? 'top' : 'bot');

    final ({List<List<int>> dist, List<List<(int, int)?>> parent}) safeBfs =
        _runBfs(pacCell, ghostDist, minSafeGhostDist: _ghostAvoidSteps);
    final ({List<List<int>> dist, List<List<(int, int)?>> parent}) anyBfs =
        _runBfs(pacCell, ghostDist, minSafeGhostDist: -1);

    if (inOpening) {
      final (int, int) rawWp = openRoute[_openingWaypointIdx];
      final (int, int) openTarget = _nearestPassable(rawWp.$1, rawWp.$2);
      final int minWpGhost = world.homingGhosts ? 3 : 5;
      if (safeBfs.dist[openTarget.$1][openTarget.$2] > 0 &&
          ghostDist[openTarget.$1][openTarget.$2] >= minWpGhost) {
        final (int, int) wp = _waypointAlongPath(
          pacCell,
          openTarget,
          safeBfs.parent,
        );
        final ({
          int stepsToTurn,
          bool doubleTurnAhead,
          double? nextLegAngle,
          bool wallStopTurn,
        })
        turn = _turnProfile(pacCell, openTarget, safeBfs.parent);
        return (
          target: openTarget,
          waypoint: wp,
          isSuper: false,
          stepsToTurn: turn.stepsToTurn,
          doubleTurnAhead: turn.doubleTurnAhead,
          nextLegAngle: turn.nextLegAngle,
          wallStopTurn: turn.wallStopTurn,
        );
      }
    }

    final Set<(int, int)> trailSet = _recentTrail
        .map((((int, int), double) e) => e.$1)
        .toSet();
    final double curGx = -sin(_currentAngle);
    final double curGy = cos(_currentAngle);

    ({
      (int, int) target,
      (int, int) waypoint,
      bool isSuper,
      int stepsToTurn,
      bool doubleTurnAhead,
      double? nextLegAngle,
      bool wallStopTurn,
    })?
    pickFrom(List<List<int>> dist, List<List<(int, int)?>> parent) {
      double bestCost = double.infinity;
      (int, int)? bestCell;
      bool bestIsSuper = false;
      for (final MapEntry<(int, int), SolverPellet> e in pelletByCell.entries) {
        final (int, int) c = e.key;
        final int d = dist[c.$1][c.$2];
        if (d <= 0) continue;
        double cost = d.toDouble();
        if (_lastMacroPhase == 'top') {
          cost -= c.$1 <= topHalfMaxRow ? 32.0 : -45.0;
        } else if (_lastMacroPhase == 'bot' && world.multipleSpawningGhosts) {
          if (c.$1 >= _rows - 4) {
            cost -= 28.0;
          } else if (c.$1 >= _rows - 8) {
            cost -= 18.0;
          }
        }
        if (trailSet.contains(c)) {
          cost += world.homingGhosts ? 14.0 : 4.0;
        }
        final int gD = ghostDist[c.$1][c.$2];
        if (gD < 6) cost += (6 - gD) * 4.5;
        final double dc = _wrappedDc((c.$2 - pacCell.$2).toDouble());
        final double dr = (c.$1 - pacCell.$1).toDouble();
        final double len = sqrt(dc * dc + dr * dr);
        if (len > 0.1) {
          cost -= ((dc * curGx + dr * curGy) / len) * 3.0;
        }
        if (_lastTargetCell == c) {
          cost -= 8.0;
        }
        if (cost < bestCost) {
          bestCost = cost;
          bestCell = c;
          bestIsSuper = e.value.isSuper;
        }
      }
      if (bestCell == null) return null;
      final (int, int) wp = _waypointAlongPath(pacCell, bestCell, parent);
      final ({
        int stepsToTurn,
        bool doubleTurnAhead,
        double? nextLegAngle,
        bool wallStopTurn,
      })
      turn = _turnProfile(pacCell, bestCell, parent);
      return (
        target: bestCell,
        waypoint: wp,
        isSuper: bestIsSuper,
        stepsToTurn: turn.stepsToTurn,
        doubleTurnAhead: turn.doubleTurnAhead,
        nextLegAngle: turn.nextLegAngle,
        wallStopTurn: turn.wallStopTurn,
      );
    }

    return pickFrom(safeBfs.dist, safeBfs.parent) ??
        pickFrom(anyBfs.dist, anyBfs.parent);
  }

  void _advanceOpeningRoute(
    (int, int) pacCell,
    Map<(int, int), SolverPellet> pelletByCell,
  ) {
    final List<(int, int)> route = _activeOpeningRoute;
    bool segmentHasPellets((int, int) a, (int, int) b) {
      final int minR = min(a.$1, b.$1) - 1;
      final int maxR = max(a.$1, b.$1) + 1;
      final int minC = min(a.$2, b.$2) - 1;
      final int maxC = max(a.$2, b.$2) + 1;
      for (final (int, int) p in pelletByCell.keys) {
        if (p.$1 >= minR && p.$1 <= maxR && p.$2 >= minC && p.$2 <= maxC) {
          return true;
        }
      }
      return false;
    }

    while (_openingWaypointIdx < route.length) {
      final (int, int) wp = route[_openingWaypointIdx];
      final (int, int) prevWp = _openingWaypointIdx > 0
          ? route[_openingWaypointIdx - 1]
          : pacCell;
      final int distToWp =
          (pacCell.$1 - wp.$1).abs() + (pacCell.$2 - wp.$2).abs();
      final bool isBridgeWp =
          world.homingGhosts && wp.$1 == 11 && (wp.$2 == 13 || wp.$2 == 16);
      if (distToWp <= 1 || (!isBridgeWp && !segmentHasPellets(prevWp, wp))) {
        _openingWaypointIdx++;
      } else {
        break;
      }
    }

    if (world.homingGhosts &&
        _elapsedSec > 3.5 &&
        _openingWaypointIdx < route.length) {
      final (int, int) curWp = route[_openingWaypointIdx];
      final (int, int) prevWp = _openingWaypointIdx > 0
          ? route[_openingWaypointIdx - 1]
          : pacCell;
      final int minR = min(prevWp.$1, curWp.$1);
      final int maxR = max(prevWp.$1, curWp.$1);
      final int minC = min(prevWp.$2, curWp.$2);
      final int maxC = max(prevWp.$2, curWp.$2);
      final int distToSeg =
          max<int>(0, minR - pacCell.$1) +
          max<int>(0, pacCell.$1 - maxR) +
          max<int>(0, minC - pacCell.$2) +
          max<int>(0, pacCell.$2 - maxC);
      if (distToSeg > 12) {
        int? bestIdx;
        int bestDist = 1 << 20;
        for (int i = _openingWaypointIdx + 1; i < route.length; i++) {
          final (int, int) wp = route[i];
          final int d = (pacCell.$1 - wp.$1).abs() + (pacCell.$2 - wp.$2).abs();
          if (d <= 14 && d < bestDist && segmentHasPellets(route[i - 1], wp)) {
            bestDist = d;
            bestIdx = i;
          }
        }
        _openingWaypointIdx = bestIdx ?? route.length;
      }
    }
  }

  double _computeSeekAngle(
    Vector2 pacPos,
    (int, int) cell, {
    int stepsToTurn = 99,
    double? nextLegAngle,
    bool wallStopTurn = false,
    bool earlySprint = false,
    double dt = 1 / 60,
  }) {
    final Vector2 targetWorld = cellToWorld(cell.$1, cell.$2);
    double dx = targetWorld.x - pacPos.x;
    final double dy = targetWorld.y - pacPos.y;
    final double boardWidth = _cols * world.blockWidth;
    if (dx.abs() > boardWidth * 0.5) dx -= dx.sign * boardWidth;
    final double dist = sqrt(dx * dx + dy * dy);
    if (dist <= 1e-4) return _currentAngle;

    final double ux = dx / dist;
    final double uy = dy / dist;
    final double vDotU = _pacVelBlocks.x * ux + _pacVelBlocks.y * uy;
    final double perpVx = _pacVelBlocks.x - vDotU * ux;
    final double perpVy = _pacVelBlocks.y - vDotU * uy;

    double brakeX = perpVx * _perpBrakeGain;
    double brakeY = perpVy * _perpBrakeGain;
    final double brakeMag = sqrt(brakeX * brakeX + brakeY * brakeY);
    if (brakeMag > 0.85) {
      brakeX *= 0.85 / brakeMag;
      brakeY *= 0.85 / brakeMag;
    }
    double steerX = ux - brakeX;
    double steerY = uy - brakeY;

    final double bw = world.blockWidth;
    final double aheadRange = (vDotU * 0.85 + 2.5).clamp(8.0, 16.0);
    double minGhostAhead = 99.0;
    for (final SolverGhost g in _dangerousGhosts()) {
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

    double cruiseLimit = earlySprint ? 18.0 : (world.homingGhosts ? 10.5 : 9.0);
    if (_dangerousGhosts().length >= 10) {
      cruiseLimit = min(
        cruiseLimit,
        stepsToTurn <= 3 ? 6.5 : (world.homingGhosts ? 9.0 : 7.8),
      );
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
    String seekReason = 'direct';

    if (nextLegAngle != null && wallStopTurn) {
      final double nlx = -sin(nextLegAngle);
      final double nly = cos(nextLegAngle);
      if (stepsToTurn <= 2 || (vDotU > 8.0 && stepsToTurn <= 3)) {
        final double nextBias = stepsToTurn <= 1 ? 0.72 : 0.45;
        steerX = ux * (1.0 - nextBias) + nlx * nextBias;
        steerY = uy * (1.0 - nextBias) + nly * nextBias;
        seekReason = 'wallStop';
      } else if (vDotU > cruiseLimit) {
        final double excess = ((vDotU - cruiseLimit) * 0.3).clamp(0.0, 1.0);
        steerX = ux * (1.0 - excess * 2.0);
        steerY = uy * (1.0 - excess * 2.0);
        seekReason = 'cruiseBrake';
      }
    } else {
      final double leadDist = vDotU > 0
          ? vDotU * 0.45 + (vDotU * vDotU) / 22.0
          : 0.0;
      final double turnSpeedThresh = earlySprint ? 4.0 : 3.2;
      final bool approachTurn =
          nextLegAngle != null &&
          vDotU > turnSpeedThresh &&
          stepsToTurn <= max(4.5, leadDist + 2.0);
      if (approachTurn) {
        final double nlx = -sin(nextLegAngle);
        final double nly = cos(nextLegAngle);
        final double counter = ((vDotU - turnSpeedThresh) * 0.28).clamp(
          0.0,
          1.3,
        );
        steerX = nlx - ux * counter;
        steerY = nly - uy * counter;
        seekReason = 'approachTurn';
      } else if (nextLegAngle != null && stepsToTurn <= 3) {
        final double nlx = -sin(nextLegAngle);
        final double nly = cos(nextLegAngle);
        steerX = ux * 0.6 + nlx * 0.4;
        steerY = uy * 0.6 + nly * 0.4;
        seekReason = 'preTurn';
      } else if (vDotU > cruiseLimit) {
        final double excess = ((vDotU - cruiseLimit) * 0.3).clamp(0.0, 1.0);
        steerX = ux * (1.0 - excess * 2.0);
        steerY = uy * (1.0 - excess * 2.0);
        seekReason = 'cruiseBrake';
      }
    }

    bool homingFunnelHandled = false;
    if (world.homingGhosts) {
      _funnelCooldownSec = max(0.0, _funnelCooldownSec - dt);
      if (_lastFunnelPos.length2 > 0 &&
          pacPos.distanceTo(_lastFunnelPos) >= 3.5 * bw) {
        _funnelPauseSec = 0;
      }
      final (int pr, int pc) = _worldToCell(pacPos);
      final int topBand = (_rows * 0.36).round();
      final int botBand = (_rows * 0.58).round();
      final bool drainDown = _lastMacroPhase != 'bot' && pr <= topBand;
      final bool drainUp = _lastMacroPhase == 'bot' && pr >= botBand;
      if (drainDown || drainUp) {
        int? bestFunnelDc;
        double bestMetric = double.infinity;
        for (final SolverGhost g in _dangerousGhosts()) {
          final (int gr, int gc) = _worldToCell(g.position);
          final bool sameHalf = drainDown ? gr <= topBand + 1 : gr >= botBand;
          if (!sameHalf) continue;
          final double sep = _wrappedDistBlocks(pacPos, g.position, bw);
          if (sep < 2.8 || sep > 14.0) continue;
          final int gdc = _drainDcAt(gr, gc, down: drainDown);
          if (gdc.abs() > 5) continue;
          final double metric = sep + gdc.abs() * 1.4;
          if (metric < bestMetric) {
            bestMetric = metric;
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
              steerX = nudgeDx * 0.80;
              steerY = awayDy * 0.60;
              seekReason = 'funnelMove';
              homingFunnelHandled = true;
              funnelTriggers++;
            } else if (wallInNudgeX &&
                _funnelCooldownSec <= 0 &&
                _funnelPauseSec < 0.40 &&
                ((wallStopTurn && stepsToTurn <= 2) ||
                    _lastSpeedBlocksPerSec < 4.5 ||
                    _funnelPauseSec > 0)) {
              usedCornerPause = true;
              _funnelPauseSec += dt;
              _lastFunnelPos.setFrom(pacPos);
              if (_funnelPauseSec >= 0.40) _funnelCooldownSec = 1.6;
              steerX = nudgeDx * 0.82;
              steerY = awayDy * 0.57;
              seekReason = 'funnelCorner';
              homingFunnelHandled = true;
              funnelTriggers++;
            }
          } else {
            if ((wallLeft || wallRight) &&
                _funnelCooldownSec <= 0 &&
                _funnelPauseSec < 0.40 &&
                ((wallStopTurn && stepsToTurn <= 2) ||
                    _lastSpeedBlocksPerSec < 4.5 ||
                    _funnelPauseSec > 0)) {
              final double sideSign = wallRight ? 1.0 : -1.0;
              usedCornerPause = true;
              _funnelPauseSec += dt;
              _lastFunnelPos.setFrom(pacPos);
              if (_funnelPauseSec >= 0.40) _funnelCooldownSec = 1.6;
              steerX = sideSign * 0.32;
              steerY = awayDy * 0.95;
              seekReason = 'funnelDrop';
              homingFunnelHandled = true;
              funnelTriggers++;
            } else if (ux.abs() > 0.8 && stepsToTurn > 2) {
              steerX = ux * 0.74;
              steerY = awayDy * 0.67;
              seekReason = 'funnelSweep';
              homingFunnelHandled = true;
              funnelTriggers++;
            }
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

    if (!homingFunnelHandled && stepsToTurn > 2 && ux.abs() > 0.8) {
      final (int pr, int pc) = _worldToCell(pacPos);
      final double targetY = _lastMacroPhase == 'bot' ? -1.0 : 1.0;
      final int wallR = pr + targetY.round();
      final bool supported =
          wallR < 0 || wallR >= _rows || !_passable[wallR][pc];
      if (supported) {
        steerY += targetY * 0.48;
      } else if (vDotU >= 5.0) {
        steerY += targetY * 0.38;
      }
    }

    _lastSeekReason = seekReason;
    return atan2(-steerX, steerY);
  }

  double _chooseMicroAngle({
    required SolverPacman pac,
    required (int, int) waypoint,
    required double seekAngle,
    required bool isSuper,
    required int gSteps,
    required double dt,
    required List<SolverGhost> dangerGhosts,
  }) {
    final double bw = world.blockWidth;
    final (double pacR0, double pacC0) = _worldToGridFloat(pac.position);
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

    for (final SolverGhost g in dangerGhosts) {
      final double d = _wrappedDistBlocks(pac.position, g.position, bw);
      if (d <= _simGhostRangeBlocks) {
        final (double gr, double gc) = _worldToGridFloat(g.position);
        simGhosts.add((
          r: gr,
          c: gc,
          vx: g.velocity.x / bw,
          vy: g.velocity.y / bw,
          isSpawning: false,
          landInSec: 0.0,
        ));
      }
    }
    for (final ({Vector2 pos, double landInSec}) spn
        in _spawningGhostsWithEta()) {
      final double d = _wrappedDistBlocks(pac.position, spn.pos, bw);
      if (d <= _simGhostRangeBlocks) {
        final (double gr, double gc) = _worldToGridFloat(spn.pos);
        simGhosts.add((
          r: gr,
          c: gc,
          vx: 0.0,
          vy: 0.0,
          isSpawning: true,
          landInSec: spn.landInSec,
        ));
      }
    }
    if (simGhosts.length > _simMaxGhosts) {
      simGhosts.sort((
        ({
          double c,
          bool isSpawning,
          double landInSec,
          double r,
          double vx,
          double vy,
        })
        a,
        ({
          double c,
          bool isSpawning,
          double landInSec,
          double r,
          double vx,
          double vy,
        })
        b,
      ) {
        final double da =
            (a.r - pacR0) * (a.r - pacR0) +
            _wrappedDc(a.c - pacC0) * _wrappedDc(a.c - pacC0);
        final double db =
            (b.r - pacR0) * (b.r - pacR0) +
            _wrappedDc(b.c - pacC0) * _wrappedDc(b.c - pacC0);
        return da.compareTo(db);
      });
      simGhosts.removeRange(_simMaxGhosts, simGhosts.length);
    }

    if (simGhosts.isEmpty) {
      _mode = isSuper ? SolverMode.superSeek : SolverMode.sweep;
      _preferredRotDir = 0;
      _lastMpcStage2Angle = null;
      _lastMicroReason = 'clear';
      return seekAngle;
    }

    final double simGrav = _simGravityBlocks;
    final double wpR = waypoint.$1.toDouble();
    final double wpC = waypoint.$2.toDouble();
    final List<double> candidateAngles = <double>[
      seekAngle,
      for (int k = 1; k < 12; k++) smallAngle(seekAngle + k * pi / 6),
    ];

    bool segmentOpen(double r1, double c1, double r2, double c2) {
      final double dr = r2 - r1;
      final double dc = _wrappedDc(c2 - c1);
      return _isGridFloatPassable(r1 + dr / 3.0, c1 + dc / 3.0) &&
          _isGridFloatPassable(r1 + dr * (2.0 / 3.0), c1 + dc * (2.0 / 3.0));
    }

    _RolloutResult evalRollout(
      double firstAngle,
      double secondAngle, {
      int rotDir = 0,
    }) {
      double pr = pacR0;
      double pc = pacC0;
      double pvx = _pacVelBlocks.x;
      double pvy = _pacVelBlocks.y;
      final int nG = simGhosts.length;
      final List<double> gr = List<double>.generate(
        nG,
        (int i) => simGhosts[i].r,
      );
      final List<double> gc = List<double>.generate(
        nG,
        (int i) => simGhosts[i].c,
      );
      final List<double> gvx = List<double>.generate(
        nG,
        (int i) => simGhosts[i].vx,
      );
      final List<double> gvy = List<double>.generate(
        nG,
        (int i) => simGhosts[i].vy,
      );
      double minSep = 99.9;
      bool minSepFromSpawning = false;
      int pacBlockedSteps = 0;
      double simAngle = _currentAngle;
      const int halfSteps = _simSteps ~/ 2;

      for (int s = 0; s < _simSteps; s++) {
        final double targetA = s < halfSteps ? firstAngle : secondAngle;
        final double shortDiff = smallAngle(targetA - simAngle);
        double angDiff = shortDiff;
        if (s < halfSteps && rotDir != 0 && shortDiff.abs() > 0.35) {
          if (rotDir > 0 && angDiff < 0) angDiff += 2 * pi;
          if (rotDir < 0 && angDiff > 0) angDiff -= 2 * pi;
        }
        simAngle = smallAngle(
          simAngle +
              angDiff.clamp(
                -_evadeAngularSpeed * _simDt,
                _evadeAngularSpeed * _simDt,
              ),
        );
        final double stepGx = -sin(simAngle) * simGrav;
        final double stepGy = cos(simAngle) * simGrav;
        pvx = (pvx + stepGx * _simDt).clamp(
          -_simMaxSpeedBlocks,
          _simMaxSpeedBlocks,
        );
        pvy = (pvy + stepGy * _simDt).clamp(
          -_simMaxSpeedBlocks,
          _simMaxSpeedBlocks,
        );
        final double prevPr = pr;
        final double prevPc = pc;
        double nextPc = pc + pvx * _simDt;
        if (nextPc < 0) nextPc += _cols;
        if (nextPc >= _cols) nextPc -= _cols;
        if (_isGridFloatPassable(pr, nextPc)) {
          pc = nextPc;
        } else {
          pvx = 0;
        }
        final double nextPr = pr + pvy * _simDt;
        if (_isGridFloatPassable(nextPr, pc)) {
          pr = nextPr;
        } else {
          pvy = 0;
        }
        if ((pc - prevPc).abs() + (pr - prevPr).abs() < 0.08) {
          pacBlockedSteps++;
        }

        final double stepT = (s + 1) * _simDt;
        for (int i = 0; i < nG; i++) {
          final double landIn = simGhosts[i].landInSec;
          if (!simGhosts[i].isSpawning || stepT >= landIn) {
            gvx[i] = (gvx[i] + stepGx * _simDt).clamp(
              -_simMaxSpeedBlocks,
              _simMaxSpeedBlocks,
            );
            gvy[i] = (gvy[i] + stepGy * _simDt).clamp(
              -_simMaxSpeedBlocks,
              _simMaxSpeedBlocks,
            );
            double nextGc = gc[i] + gvx[i] * _simDt;
            if (nextGc < 0) nextGc += _cols;
            if (nextGc >= _cols) nextGc -= _cols;
            if (_isGridFloatPassable(gr[i], nextGc)) {
              gc[i] = nextGc;
            } else {
              gvx[i] = 0;
            }
            final double nextGr = gr[i] + gvy[i] * _simDt;
            if (_isGridFloatPassable(nextGr, gc[i])) {
              gr[i] = nextGr;
            } else {
              gvy[i] = 0;
            }
          }
          final double dr = pr - gr[i];
          final double dc = _wrappedDc(pc - gc[i]);
          double sep = sqrt(dr * dr + dc * dc);
          if (simGhosts[i].isSpawning && stepT < landIn - 0.14) {
            final double initDr = pacR0 - simGhosts[i].r;
            final double initDc = _wrappedDc(pacC0 - simGhosts[i].c);
            final double initSep = sqrt(initDr * initDr + initDc * initDc);
            if (!(sep < initSep - 0.25 && sep < 2.2)) continue;
          }
          final bool midOpen = sep >= 6.0 || segmentOpen(pr, pc, gr[i], gc[i]);
          if (sep < 5.0 && !midOpen) sep += 4.0;
          if (sep < minSep) {
            minSep = sep;
            minSepFromSpawning = simGhosts[i].isSpawning;
          }
        }
      }

      double endMinSep = 99.9;
      for (int i = 0; i < nG; i++) {
        final double dr = gr[i] - pr;
        final double dc = _wrappedDc(gc[i] - pc);
        double sep = sqrt(dr * dr + dc * dc);
        if (sep < 5.0 && !segmentOpen(pr, pc, gr[i], gc[i])) sep += 4.0;
        if (sep < endMinSep) endMinSep = sep;
      }

      double score = 0;
      if (minSep < 2.2) {
        score -= 1200.0 * (2.2 - minSep);
        if (endMinSep < 99.0) score += min(endMinSep, 6.0) * 180.0;
      } else if (minSep < 4.5) {
        score -= (gSteps <= 5 ? 140.0 : 75.0) * (4.5 - minSep);
      } else {
        score += min(minSep, 8.0) * 6.0;
      }
      if (endMinSep < 99.0) score += min(endMinSep, 8.0) * 35.0;

      final double belowWeight = minSep < 2.2 ? 0.0 : 1.0;
      score +=
          _computeBelowRatioAtGrid(pr, pc, dangerGhosts, secondAngle) *
          14.0 *
          belowWeight;
      score -= pacBlockedSteps * (world.homingGhosts ? 45.0 : 25.0);

      final int endR = pr.round().clamp(0, _rows - 1);
      final int endC = (pc.round() % _cols + _cols) % _cols;
      final int endExits = _cellDegree[endR][endC];
      if (minSep < 4.5) {
        if (endExits <= 1) score -= 45.0;
        if (endExits >= 3) score += 18.0;
      }

      final double startWpDist = sqrt(
        (pacR0 - wpR) * (pacR0 - wpR) +
            _wrappedDc(pacC0 - wpC) * _wrappedDc(pacC0 - wpC),
      );
      final double endWpDist = sqrt(
        (pr - wpR) * (pr - wpR) + _wrappedDc(pc - wpC) * _wrappedDc(pc - wpC),
      );
      score += (startWpDist - endWpDist) * 6.0;
      score += cos(smallAngle(firstAngle - seekAngle)) * 6.0;
      if (world.homingGhosts) {
        final double netDisp = sqrt(
          (pr - pacR0) * (pr - pacR0) +
              _wrappedDc(pc - pacC0) * _wrappedDc(pc - pacC0),
        );
        if (netDisp < 2.2) score -= (2.2 - netDisp) * 35.0;
      }
      return (
        score: score,
        minSep: minSep,
        endMinSep: endMinSep,
        minSepFromSpawning: minSepFromSpawning,
      );
    }

    if (_evadeCommitRemaining > 0) {
      _evadeCommitRemaining = max(0.0, _evadeCommitRemaining - dt);
    }
    double bestAngle = seekAngle;
    int bestRotDir = 0;
    double? bestStage2Angle;
    double bestScore = -1e12;
    final List<(double, double, int)> stage1Scored = <(double, double, int)>[];

    for (int i = 0; i < candidateAngles.length; i++) {
      final double cand = candidateAngles[i];
      int rotDir = 0;
      _RolloutResult r = evalRollout(cand, cand);
      if (i > 0 && smallAngle(cand - _currentAngle).abs() > 1.9) {
        final _RolloutResult rCw = evalRollout(cand, cand, rotDir: -1);
        final _RolloutResult rCcw = evalRollout(cand, cand, rotDir: 1);
        if (rCw.score >= rCcw.score && rCw.score > r.score) {
          r = rCw;
          rotDir = -1;
        } else if (rCcw.score > rCw.score && rCcw.score > r.score) {
          r = rCcw;
          rotDir = 1;
        }
      }

      if (i == 0) {
        final bool spawningClear =
            r.minSepFromSpawning && r.minSep >= 1.5 && r.endMinSep >= 2.8;
        if (_mode != SolverMode.reposition) {
          final double speedMargin = _lastSpeedBlocksPerSec * 0.22;
          final bool dangerClose =
              !spawningClear && (gSteps <= 4 || r.minSep < (2.6 + speedMargin));
          if (!dangerClose) {
            _preferredRotDir = 0;
            _lastMpcStage2Angle = null;
            _lastMicroReason = 'sweep';
            _repositionElapsed = 0;
            _mode = isSuper ? SolverMode.superSeek : SolverMode.sweep;
            return seekAngle;
          }
          _mode = SolverMode.reposition;
          _repositionElapsed = 0;
        } else {
          _repositionElapsed += dt;
          final bool hungry = (_elapsedSec - _lastPelletEatSec) >= 2.5;
          final double maxRepo = world.homingGhosts
              ? (hungry ? 0.35 : 0.50)
              : (hungry ? 0.7 : _maxRepositionSec);
          if (spawningClear ||
              (r.minSep >= 4.5 && gSteps >= 6) ||
              (_repositionElapsed >= maxRepo && r.minSep >= 2.2)) {
            _preferredRotDir = 0;
            _lastMpcStage2Angle = null;
            _lastMicroReason = 'exit';
            _repositionElapsed = 0;
            _mode = isSuper ? SolverMode.superSeek : SolverMode.sweep;
            return seekAngle;
          }
        }
      }

      stage1Scored.add((r.score, cand, rotDir));
      if (r.score > bestScore) {
        bestScore = r.score;
        bestAngle = cand;
        bestRotDir = rotDir;
        bestStage2Angle = null;
      }
    }

    stage1Scored.sort(
      ((double, double, int) a, (double, double, int) b) =>
          b.$1.compareTo(a.$1),
    );
    for (int i = 0; i < min(3, stage1Scored.length); i++) {
      final double a1 = stage1Scored[i].$2;
      final int d1 = stage1Scored[i].$3;
      for (final double delta in const <double>[pi / 2, -pi / 2]) {
        final double a2 = smallAngle(a1 + delta);
        final _RolloutResult r2 = evalRollout(a1, a2, rotDir: d1);
        if (r2.score > bestScore) {
          bestScore = r2.score;
          bestAngle = a1;
          bestRotDir = d1;
          bestStage2Angle = a2;
        }
      }
    }

    _lastMpcStage2Angle = bestStage2Angle;
    _evadeCommitRemaining = 0.18;
    _preferredRotDir = bestRotDir;
    _mode = SolverMode.reposition;
    _lastMicroReason = 'evade';
    return bestAngle;
  }
}
