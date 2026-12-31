import 'dart:collection';
import 'dart:math';
import 'dart:ui';

import 'package:flame/components.dart';
import 'package:flutter/foundation.dart';

import '../components/base_component.dart';
import '../custom_game.dart';
import '../custom_world.dart';
import '../effects/rotate_effect.dart';
import '../maze/maze.dart';
import 'solver/flame_solver_adapter.dart';
import 'solver/solver_world_adapter.dart';

part 'solver/maze_solver_blocks.dart';
part 'solver/maze_solver_debug.dart';
part 'solver/maze_solver_grid.dart';
part 'solver/maze_solver_logging.dart';
part 'solver/maze_solver_macro.dart';
part 'solver/maze_solver_micro.dart';
part 'solver/maze_solver_opening.dart';
part 'solver/maze_solver_pathing.dart';
part 'solver/maze_solver_seek.dart';

enum _SolverMode { sweep, reposition, superSeek, stuck }

typedef _GhostThreat = ({
  SolverGhost ghost,
  int x,
  int y,
  int riskPct,
  int prev1sRiskPct,
  double highRiskSec,
});

/// Automated two-layer (Macro + Micro) solver that rotates the maze to collect
/// all pellets while avoiding ghosts under shared-gravity physics.
///
/// Split into logical parts under `solver/`:
/// - `maze_solver_grid.dart`: Grid cache, coordinate transforms, ghost spatial/velocity helpers.
/// - `maze_solver_pathing.dart`: Cost-weighted BFS, waypoint extraction, turn-profile analysis.
/// - `maze_solver_opening.dart`: Scripted opening route & top-down cage-pocket attack.
/// - `maze_solver_blocks.dart`: Multi-pellet sweep block planning & disconnected-line chaining.
/// - `maze_solver_macro.dart`: Macro target selection orchestrator.
/// - `maze_solver_seek.dart`: Velocity-compensated seek angle, turn braking, corridor herding, cage exit.
/// - `maze_solver_micro.dart`: Short-horizon shared-gravity MPC rollout & mode selection.
/// - `maze_solver_logging.dart`: Terminal telemetry logging.
/// - `maze_solver_debug.dart`: On-board visual debug overlays.
class MazeSolver extends BaseComponent
    with HasWorldRef<CustomWorld>, HasGameRef<CustomGame> {
  MazeSolver() : _adapterOverride = null;

  /// Creates a headless [MazeSolver] driven directly by [adapter] (for tests).
  MazeSolver.headless(SolverWorldAdapter adapter) : _adapterOverride = adapter;

  final SolverWorldAdapter? _adapterOverride;
  FlameSolverAdapter? _flameAdapter;
  SolverWorldAdapter get _adapter =>
      _adapterOverride ??
      (_flameAdapter ??= FlameSolverAdapter(game: game, world: world));

  late final CustomGame game = gameRef;
  late final CustomWorld world = worldRef;

  /// Toggle to enable/disable the automated solver in debug builds.
  static const bool enabled = kDebugMode && true;

  /// Number of ticks where column-funnel steering was active (for tests).
  int funnelTriggers = 0;

  @override
  final int priority = 10;

  static final Paint _arrowShaftPaint = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  static final Paint _arrowHeadPaint = Paint()..style = PaintingStyle.fill;

  // --- Tuning parameters ---
  static const double _seekAngularSpeed = 9.0; // ~0.35s for 180 deg
  static const double _evadeAngularSpeed = 14.0; // ~0.22s for 180 deg
  static const int _ghostAvoidSteps = 4;
  static const double _perpBrakeGain = 0.28;
  static const int _lookaheadSteps = 3;

  // --- Micro shared-gravity simulation parameters ---
  static const int _simSteps = 10;
  static const double _simDt = 0.09; // 0.90s total horizon
  static const double _simMaxSpeedBlocks = 26.0;
  static const double _simGhostRangeBlocks = 14.0;
  static const int _simMaxGhosts = 14;

  /// Exact Forge2D gravity acceleration in grid blocks/s² for the active level.
  double get _simGravityBlocks => _adapter.levelSpeed / _adapter.blockWidth;

  // --- Stuck detection ---
  static const double _stuckDistanceBlocks = 0.35;
  static const double _stuckTimeSec = 1.4;
  static const double _stuckRecoverySec = 0.35;
  static const double _logIntervalSec = 0.5;

  // --- Grid cache ---
  int _cachedMazeId = -999;
  int _rows = 0;
  int _cols = 0;
  bool _hasPortal = false;
  List<bool> _portalRow = <bool>[];
  List<List<bool>> _passable = <List<bool>>[];
  List<List<int>> _cellDegree = <List<int>>[];
  List<List<int>> _downDrop = <List<int>>[];
  List<List<int>> _upDrop = <List<int>>[];
  List<List<int>> _downDrainDc = <List<int>>[];
  List<List<int>> _upDrainDc = <List<int>>[];

  // --- Runtime state ---
  double _currentAngle = 0;
  double _desiredAngle = 0;
  int _preferredRotDir = 0; // -1 CW, +1 CCW, 0 shortest smallAngle
  _SolverMode _mode = _SolverMode.sweep;
  double _repositionElapsed = 0;
  double _sweepElapsed = 0;
  static const double _maxRepositionSec = 1.1;
  static const double _minSweepBeforeAboveTriggerSec = 1.2;
  (int, int)? _lastTargetCell;
  (int, int)? _lastWaypointCell;
  double _lastPredMinSep = 99.9;
  int _lastBelowPct = 100;
  int _lastNextBelowPct = 100;
  int _lastStepsToTurn = 99;
  bool _lastWallStopTurn = false;
  bool _lastFlushActive = false;
  bool _lastHighGroundActive = false;
  bool _lastLCornerAnchor = false;
  int _lastPacQuad = 0;
  int _lastPacQuadRem = 0;
  String _lastMacroPhase = 'open';
  int _openingWaypointIdx = 0;
  String _lastStrategyTag = 'free';
  double _lastSeekAngle = 0;
  String _lastMicroReason = 'clear';
  bool _lastEmergencyEvade = false;
  int _lastEscapeExits = 2;
  int _lastStage1Blocked = 0;
  double _evadeCommitRemaining = 0;
  double _evadeCommitAngle = 0;
  double _lastPelletEatSec = 0;
  int _lastPelletCountForHunger = -1;
  double? _lastMpcStage2Angle;
  double _lastGhostSpread = 0;
  String _lastSeekReason = 'direct';
  double _lastCruiseLimit = 9.0;
  double _lastGhostAhead = 99.0;
  int _lastGhostSteps = 99;
  double _lastSeekMinSep = 99.9;

  // --- Velocity & trail tracking ---
  final Vector2 _pacVelBlocks = Vector2.zero();
  double _lastSpeedBlocksPerSec = 0;
  final Map<Object, Vector2> _ghostVelBlocks = <Object, Vector2>{};
  final Map<Object, Queue<(double, int)>> _ghostRiskHistory =
      <Object, Queue<(double, int)>>{};
  List<_GhostThreat> _lastTopThreats = <_GhostThreat>[];
  String _pendingDeathAnalysis = '';
  bool _capturedDeathSnapshot = false;
  final Queue<((int, int), double)> _recentTrail =
      Queue<((int, int), double)>();
  double _elapsedSec = 0;

  // --- Stuck detection & brief homing corner-funnel budget ---
  final Vector2 _lastProgressPos = Vector2.zero();
  double _stuckElapsed = 0;
  final Vector2 _lastStationaryPos = Vector2.zero();
  double _stationarySec = 0;
  double _recoveryRemaining = 0;
  double _recoveryAngle = 0;
  double _funnelPauseSec = 0;
  double _funnelCooldownSec = 0;
  final Vector2 _lastFunnelPos = Vector2.zero();

  // --- Locked safe pellet blocks (primary + secondary non-overlapping routes) ---
  final List<(int, int)> _lockedBlockCells = <(int, int)>[];
  double _primaryBlockWeight = 20.0;
  final List<(int, int)> _secondaryBlockCells = <(int, int)>[];
  double _secondaryBlockWeight = 14.0;
  double _lastBlockPlanSec = -10.0;
  int _lastPelletCountForBlock = -1;
  static const double _blockReplanSec = 0.25;

  // --- Telemetry ---
  double _logTimer = 0;
  int _initialPellets = 0;
  int _lastDeaths = 0;
  bool _reportedEnd = false;

  static const List<(int, int)> _dirs = <(int, int)>[
    (-1, 0),
    (1, 0),
    (0, -1),
    (0, 1),
  ];

  @override
  Future<void> reset() async {
    _currentAngle = 0;
    _desiredAngle = 0;
    _preferredRotDir = 0;
    _mode = _SolverMode.sweep;
    _repositionElapsed = 0;
    _sweepElapsed = 0;
    _lastTargetCell = null;
    _lastWaypointCell = null;
    _lockedBlockCells.clear();
    _secondaryBlockCells.clear();
    _lastBlockPlanSec = -10.0;
    _lastPredMinSep = 99.9;
    _lastStepsToTurn = 99;
    _lastMacroPhase = 'open';
    _openingWaypointIdx = 0;
    _lastStrategyTag = 'free';
    _lastSeekAngle = 0;
    _lastMicroReason = 'clear';
    _lastEmergencyEvade = false;
    _lastEscapeExits = 2;
    _evadeCommitRemaining = 0;
    _evadeCommitAngle = 0;
    _lastPelletEatSec = 0;
    _lastPelletCountForHunger = -1;
    _lastMpcStage2Angle = null;
    _lastGhostSpread = 0;
    _lastSeekReason = 'direct';
    _lastCruiseLimit = 9.0;
    _lastGhostAhead = 99.0;
    _lastGhostSteps = 99;
    _lastSeekMinSep = 99.9;
    _pacVelBlocks.setZero();
    _lastSpeedBlocksPerSec = 0;
    _ghostVelBlocks.clear();
    _ghostRiskHistory.clear();
    _lastTopThreats = <_GhostThreat>[];
    _pendingDeathAnalysis = '';
    _capturedDeathSnapshot = false;
    _recentTrail.clear();
    _elapsedSec = 0;
    _lastProgressPos.setZero();
    _stuckElapsed = 0;
    _lastStationaryPos.setZero();
    _stationarySec = 0;
    _recoveryRemaining = 0;
    _recoveryAngle = 0;
    _funnelPauseSec = 0;
    _funnelCooldownSec = 0;
    _lastFunnelPos.setZero();
    _logTimer = 0;
    _initialPellets = 0;
    _lastDeaths = 0;
    _reportedEnd = false;
  }

  @override
  void render(Canvas canvas) {
    super.render(canvas);
    if (!enabled) return;
    _renderDebugOverlay(canvas);
  }

  @override
  void update(double dt) {
    if (_adapterOverride == null) {
      super.update(dt);
      if (!enabled) return;
    }

    // Capture collision-frame death analysis even when playState transitions
    // to PlayState.flourish on the death tick (before deathReset moves Pacman
    // and ghosts back to spawn).
    final SolverPacman? pacCheck = _adapter.pacman;
    if (pacCheck != null) {
      if (pacCheck.isDead && !_capturedDeathSnapshot) {
        _capturedDeathSnapshot = true;
        _ensureGridCache();
        _pendingDeathAnalysis = _buildDeathAnalysis(
          pacCheck.position,
          _dangerousGhosts(),
        );
      } else if (!pacCheck.isDead) {
        _capturedDeathSnapshot = false;
      }
    }

    if (!_adapter.isLive) return;

    _ensureGridCache();
    _elapsedSec += dt;
    if (_initialPellets == 0) {
      _initialPellets = _adapter.pelletsRemaining;
    }

    // Report win/loss once.
    if (_adapter.isWonOrLost) {
      if (!_reportedEnd) {
        _reportedEnd = true;
        final String evt = _adapter.winState ? 'WIN' : 'LOSE';
        final Vector2 pos = _adapter.pacman?.position ?? Vector2.zero();
        _log('EVT=$evt', pacPos: pos, ghostCount: 0, ghostsStr: '-');
      }
      return;
    }

    final SolverPacman? pac = _adapter.pacman;
    if (pac == null) return;
    final double bw = _adapter.blockWidth;
    if (pac.isDead || pac.isSpawning) {
      _pacVelBlocks.setZero();
      _lastSpeedBlocksPerSec = 0;
    } else {
      _pacVelBlocks.setValues(pac.velocity.x / bw, pac.velocity.y / bw);
      _lastSpeedBlocksPerSec = _pacVelBlocks.length;
    }

    final (int, int) rawPacCell = _worldToCell(pac.position);
    final (int, int) pacCell = _nearestPassable(rawPacCell.$1, rawPacCell.$2);

    // Track pellet-collection tempo (hunger timer).
    final int curRemPellets = _adapter.pelletsRemaining;
    if (_lastPelletCountForHunger < 0 ||
        curRemPellets < _lastPelletCountForHunger) {
      _lastPelletEatSec = _elapsedSec;
    }
    _lastPelletCountForHunger = curRemPellets;

    // Record recent trail (0.5s on homing levels L7-L10 so immediate
    // backtracking is penalized while allowing crossing earlier paths once
    // clear of any flying-ghost landing target; 3.0s otherwise).
    final double trailWindowSec = _adapter.homingGhosts ? 0.5 : 3.0;
    if (_recentTrail.isEmpty || _recentTrail.last.$1 != pacCell) {
      _recentTrail.addLast((pacCell, _elapsedSec));
    }
    while (_recentTrail.isNotEmpty &&
        _elapsedSec - _recentTrail.first.$2 > trailWindowSec) {
      _recentTrail.removeFirst();
    }

    final List<SolverGhost> dangerGhosts = _dangerousGhosts();
    _updateGhostVelocities(dangerGhosts, dt);
    _lastBelowPct = _computeBelowPct(pac.position, dangerGhosts, _currentAngle);

    final List<List<int>> ghostDist = _computeGhostDistGrid(
      dangerGhosts,
      pacPos: pac.position,
    );
    final int gSteps = ghostDist[pacCell.$1][pacCell.$2];

    String getGhostsStr() {
      final ({List<List<int>> dist, List<List<(int, int)?>> parent}) pacBfs =
          _runBfs(pacCell, ghostDist, minSafeGhostDist: -1);
      return _formatAllGhosts(dangerGhosts, pacBfs.dist);
    }

    if (!pac.isDead) {
      _updateGhostThreats(pac.position, dangerGhosts);
    }

    // Detect death event and sync angle after respawn flourish.
    final int deaths = _adapter.deaths;
    if (deaths > _lastDeaths) {
      _lastDeaths = deaths;
      _log(
        'EVT=DEATH',
        pacPos: pac.position,
        ghostCount: dangerGhosts.length,
        ghostsStr: getGhostsStr(),
        deathAnalysis: _pendingDeathAnalysis,
      );
      _pendingDeathAnalysis = '';
      _currentAngle = 0;
      _desiredAngle = 0;
      _preferredRotDir = 0;
      _pacVelBlocks.setZero();
      _recentTrail.clear();
      _stuckElapsed = 0;
      _lastStationaryPos.setZero();
      _stationarySec = 0;
      _recoveryRemaining = 0;
      _funnelPauseSec = 0;
      _funnelCooldownSec = 0;
      _lastFunnelPos.setZero();
    }

    if (pac.isDead || pac.isSpawning) {
      _currentAngle = 0;
      _preferredRotDir = 0;
      return;
    }

    if (pac.position.distanceTo(_lastStationaryPos) <
        _stuckDistanceBlocks * bw) {
      _stationarySec += dt;
    } else {
      _lastStationaryPos.setFrom(pac.position);
      _stationarySec = 0;
    }

    // Stuck detection: only run blind stuck-recovery nudge when no ghost is
    // within 5 steps; otherwise let _chooseMicroAngle handle it with full
    // ghost avoidance.
    if (_recoveryRemaining > 0 && gSteps > 5) {
      _recoveryRemaining -= dt;
      _desiredAngle = _recoveryAngle;
      _preferredRotDir = 0;
      _mode = _SolverMode.stuck;
    } else {
      _recoveryRemaining = 0;
      if (gSteps > 5 &&
          pac.position.distanceTo(_lastProgressPos) <
              _stuckDistanceBlocks * bw) {
        _stuckElapsed += dt;
        if (_stuckElapsed >= _stuckTimeSec) {
          _stuckElapsed = 0;
          // Pick a recovery angle that moves away from the ghost spawn point
          // (or nearest ghost), never into it.
          final Vector2 hazardPos =
              (_adapter.multipleSpawningGhosts && !_adapter.homingGhosts)
              ? _adapter.ghostStart
              : (dangerGhosts.isNotEmpty
                    ? dangerGhosts.first.position
                    : Vector2.zero());
          final double awayAngle = atan2(
            -(pac.position.x - hazardPos.x),
            pac.position.y - hazardPos.y,
          );
          final double opt1 = smallAngle(_currentAngle + pi / 2);
          final double opt2 = smallAngle(_currentAngle - pi / 2);
          final double opt3 = smallAngle(_currentAngle + pi);
          double bestRec = opt1;
          double bestDiff = smallAngle(opt1 - awayAngle).abs();
          for (final double opt in <double>[opt2, opt3]) {
            final double d = smallAngle(opt - awayAngle).abs();
            if (d < bestDiff) {
              bestDiff = d;
              bestRec = opt;
            }
          }
          _recoveryAngle = bestRec;
          _recoveryRemaining = _stuckRecoverySec;
          _mode = _SolverMode.stuck;
          _log(
            'EVT=STUCK',
            pacPos: pac.position,
            ghostCount: dangerGhosts.length,
            ghostsStr: getGhostsStr(),
          );
        }
      } else {
        _lastProgressPos.setFrom(pac.position);
        _stuckElapsed = 0;
      }

      if (_recoveryRemaining <= 0) {
        // 1. MACRO LAYER: Choose best pellet target & lookahead waypoint.
        final ({
          (int, int) target,
          (int, int) waypoint,
          bool isSuper,
          int stepsToTurn,
          bool doubleTurnAhead,
          double? nextLegAngle,
          bool wallStopTurn,
        })?
        macro = _chooseMacroTarget(
          pac,
          pacCell,
          ghostDist,
          dangerGhosts.length,
        );

        if (macro != null) {
          _lastTargetCell = macro.target;
          _lastWaypointCell = macro.waypoint;
          _lastStepsToTurn = macro.stepsToTurn;
          _lastWallStopTurn = macro.wallStopTurn;
          final bool earlySprint = dangerGhosts.length <= 6 && gSteps >= 7;
          final double seekAngle = _computeSeekAngle(
            pac.position,
            macro.waypoint,
            stepsToTurn: macro.stepsToTurn,
            doubleTurnAhead: macro.doubleTurnAhead,
            nextLegAngle: macro.nextLegAngle,
            wallStopTurn: macro.wallStopTurn,
            earlySprint: earlySprint,
            dt: dt,
          );

          // 2. MICRO LAYER: Two-mode control (sweep vs reposition).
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

    if (_lastSeekReason.startsWith('funnel')) {
      funnelTriggers++;
    }

    // Smoothly rotate toward desired angle along the chosen arc direction.
    final bool fastTurn =
        _mode == _SolverMode.reposition ||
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
    final double maxStep = maxSpeed * dt;
    final double step = diff.clamp(-maxStep, maxStep);
    _currentAngle = smallAngle(_currentAngle + step);
    _adapter.applyAngle(_currentAngle);

    // Periodic compact telemetry.
    _logTimer += dt;
    if (_logTimer >= _logIntervalSec) {
      _logTimer = 0;
      _log(
        'TICK',
        pacPos: pac.position,
        ghostCount: dangerGhosts.length,
        ghostsStr: getGhostsStr(),
      );
    }
  }
}
