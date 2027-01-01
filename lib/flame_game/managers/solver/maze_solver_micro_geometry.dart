part of '../maze_solver.dart';

/// Portal-aware grid geometry used by micro-solver trajectories.
extension _MazeSolverMicroGeometry on MazeSolver {
  bool _microIsPass(double r, double c) {
    final int ri = r.round();
    if (ri < 0 || ri >= _rows) return false;
    final int cols = _cols;
    int ci = c.round();
    if (ci < 0) {
      ci += cols;
    } else if (ci >= cols) {
      ci -= cols;
    }
    if (ci < 0 || ci >= cols) return false;
    return _passableFlat[ri * cols + ci] != 0;
  }

  double _microWrappedDc(double dc) {
    if (_hasPortal) {
      final double half = _cols * 0.5;
      if (dc > half) return dc - _cols;
      if (dc < -half) return dc + _cols;
    }
    return dc;
  }

  double _microWrappedDcAt(double dc, double r1, double r2) {
    if (!_hasPortal) return dc;
    final double half = _cols * 0.5;
    if (dc <= half && dc >= -half) return dc;
    final int maxR = _rows - 1;
    int ri1 = r1.round();
    if (ri1 < 0) {
      ri1 = 0;
    } else if (ri1 > maxR) {
      ri1 = maxR;
    }
    if (_portalRowFlat[ri1] == 0) return dc;
    int ri2 = r2.round();
    if (ri2 < 0) {
      ri2 = 0;
    } else if (ri2 > maxR) {
      ri2 = maxR;
    }
    if (_portalRowFlat[ri2] == 0) return dc;
    return dc > 0 ? dc - _cols : dc + _cols;
  }

  // 2-point line-of-sight wall check (1/3 and 2/3 along segment).
  bool _microSegmentOpen(double r1, double c1, double r2, double c2) {
    final double dr = r2 - r1;
    final double dc = _microWrappedDc(c2 - c1);
    return _microIsPass(r1 + dr / 3.0, c1 + dc / 3.0) &&
        _microIsPass(r1 + dr * (2.0 / 3.0), c1 + dc * (2.0 / 3.0));
  }

  // Detects when two bodies are around a single open 90-degree L-corner
  // within physical corner-collision / imminent T-bone range (< 2.55 blocks)
  // so MPC never adds the +4.0 parallel wall bonus to an actual corner hit,
  // without triggering false evades for ghosts 3+ blocks away around a bend.
  bool _microAroundCornerOpen(double r1, double c1, double r2, double c2) {
    final double dr = r2 - r1;
    final double dc = _microWrappedDc(c2 - c1);
    if (dr * dr + dc * dc >= 2.55 * 2.55) {
      return false;
    }
    final int rows = _rows;
    final int cols = _cols;
    final int maxR = rows - 1;
    int r1i = r1.round();
    if (r1i < 0) {
      r1i = 0;
    } else if (r1i > maxR) {
      r1i = maxR;
    }
    int r2i = r2.round();
    if (r2i < 0) {
      r2i = 0;
    } else if (r2i > maxR) {
      r2i = maxR;
    }
    int c1i = c1.round() % cols;
    if (c1i < 0) c1i += cols;
    int c2i = c2.round() % cols;
    if (c2i < 0) c2i += cols;

    final Uint8List passFlat = _passableFlat;
    if (passFlat[r1i * cols + c2i] != 0) {
      final int dci1 = _microWrappedDc((c2i - c1i).toDouble()).round();
      int mc1 = (c1i + (dci1 ~/ 2)) % cols;
      if (mc1 < 0) mc1 += cols;
      if (passFlat[r1i * cols + mc1] != 0) {
        final int mr2 = (r2i + r1i) ~/ 2;
        if (passFlat[mr2 * cols + c2i] != 0) {
          return true;
        }
      }
    }
    if (passFlat[r2i * cols + c1i] != 0) {
      final int mr1 = (r1i + r2i) ~/ 2;
      if (passFlat[mr1 * cols + c1i] != 0) {
        final int dci2 = _microWrappedDc((c1i - c2i).toDouble()).round();
        int mc2 = (c2i + (dci2 ~/ 2)) % cols;
        if (mc2 < 0) mc2 += cols;
        if (passFlat[r2i * cols + mc2] != 0) {
          return true;
        }
      }
    }
    return false;
  }

  // Full straight-ray passability check along a corridor so the speed-brake
  // penalty never fires for ghosts sitting behind solid walls.
  bool _microRayClear(double r0, double c0, double r1, double c1) {
    final double dr = r1 - r0;
    final double dc = _microWrappedDc(c1 - c0);
    final double absDr = dr < 0 ? -dr : dr;
    final double absDc = dc < 0 ? -dc : dc;
    final int ceilMax = (absDr > absDc ? absDr : absDc).ceil();
    final int steps = ceilMax > 2 ? ceilMax : 2;
    final double invSteps = 1.0 / steps;
    for (int k = 1; k < steps; k++) {
      final double t = k * invSteps;
      if (!_microIsPass(r0 + dr * t, c0 + dc * t)) {
        return false;
      }
    }
    return true;
  }

  int _microDrainDcAt(int r, int c, bool down) {
    final int rows = _rows;
    final int cols = _cols;
    if (rows == 0 || cols == 0) return 99;
    int cc = c % cols;
    if (cc < 0) cc += cols;
    int rr = r;
    if (rr < 0) {
      rr = 0;
    } else if (rr >= rows) {
      rr = rows - 1;
    }
    final Uint8List passFlat = _passableFlat;
    final Int32List table = down ? _downDrainDcFlat : _upDrainDcFlat;
    final int idx = rr * cols + cc;
    if (passFlat[idx] != 0) return table[idx];
    if (rr > 0 && passFlat[idx - cols] != 0) return table[idx - cols];
    if (rr + 1 < rows && passFlat[idx + cols] != 0) return table[idx + cols];
    return 99;
  }
}
