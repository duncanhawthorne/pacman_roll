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

/// Reusable mutable output buffer for `evalRollout` (avoids allocating a
/// 17-field Record on every MPC candidate evaluation).
class _RolloutOut {
  double score = 0;
  double minSep = 99.9;
  double endMinSep = 99.9;
  bool minSepFromSpawning = false;
  double nextSeekBelowRatio = 1.0;
  double combinedBelowRatio = 1.0;
  bool tacticalLCorner = false;
  int endExits = 2;
  int stage1BlockedSteps = 0;
  double safScore = 0;
  double hiScore = 0;
  double flowScore = 0;
  double blkScore = 0;
  double predPacR = 0;
  double predPacC = 0;
  double predGhostR = 0;
  double predGhostC = 0;
}

/// Reusable mutable tick-constant context passed to `_evalRollout` so the
/// rollout function does not need to be a nested closure capturing 35+ locals.
class _MicroCtx {
  double pacR0 = 0;
  double pacC0 = 0;
  double wpR = 0;
  double wpC = 0;
  double seekAngle = 0;
  double seekGxUnit = 0;
  double seekGyUnit = 0;
  double simGrav = 0;
  double splitRow = 0;
  int nG = 0;
  int belowCount = 0;
  int nearbyPelletCount = 0;
  int gSteps = 99;
  int remPelletsMicro = 0;
  int dangerGhostCount = 0;
  double hungerSecMicro = 0;
  double initSpread = 0;
  bool lureActive = false;
  double lureR = 0;
  double lureC = 0;
  bool homingDrainDown = false;
  bool homingDrainUp = false;
  bool homingCanFunnel = false;
  bool hasSpawnHazard = false;
  double spawnHazardR = 0;
  double spawnHazardC = 0;
  bool hasImminentSpawn = false;
  double imminentSpawnR = 0;
  double imminentSpawnC = 0;
  bool spawningNearPac = false;
  double initAheadThreat = 0;
  double initVux0 = 0;
  double initVuy0 = 0;
  bool isHoming = false;
  bool hasPortal = false;
  bool useScriptedOpening = false;
  bool multipleSpawningGhosts = false;
  int ghostSpawnTimerLength = 0;
}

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

  /// Temporary profiling mode: records microsecond breakdowns across solver
  /// phases and suppresses normal autosolver telemetry output.
  static const bool profilingEnabled = false;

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
  static const double _logIntervalSec = 2.0;
  static const double _flightRecorderIntervalSec = 0.10;
  static const int _flightRecorderMaxFrames = 25;

  // --- Grid cache ---
  int _cachedMazeId = -999;
  int _rows = 0;
  int _cols = 0;
  bool _hasPortal = false;
  List<bool> _portalRow = <bool>[];
  Uint8List _portalRowFlat = Uint8List(0);
  List<List<bool>> _passable = <List<bool>>[];
  Uint8List _passableFlat = Uint8List(0);
  List<List<int>> _cellDegree = <List<int>>[];
  Int32List _cellDegreeFlat = Int32List(0);
  List<List<int>> _downDrop = <List<int>>[];
  List<List<int>> _upDrop = <List<int>>[];
  List<List<int>> _downDrainDc = <List<int>>[];
  List<List<int>> _upDrainDc = <List<int>>[];
  Int32List _downDrainDcFlat = Int32List(0);
  Int32List _upDrainDcFlat = Int32List(0);

  // --- Reusable typed-array scratch buffers (zero per-call GC overhead) ---
  Int32List _ghostDistFlat = Int32List(0);
  int _ghostDistGen = 0;
  int _gDistPrevMazeId = -999;
  int _gDistPrevSeedCount = -1;
  int _gDistPrevFixedSeed = -1;
  int _gDistPrevFixedVal = -1;
  Int32List _gDistPrevSeeds = Int32List(0);
  Int32List _gDistCurSeeds = Int32List(0);

  Int32List _bfsDist = Int32List(0);
  Int32List _bfsParent = Int32List(0);
  Int32List _bfsDist2 = Int32List(0);
  Int32List _bfsParent2 = Int32List(0);
  Int32List _bfsDistAlt = Int32List(0);
  Int32List _bfsParentAlt = Int32List(0);
  Float64List _bfsMoveCost = Float64List(0);
  Int32List _bfsQueue = Int32List(0);
  Uint8List _bfsInQueue = Uint8List(0);
  Int32List _pathBuf = Int32List(0);

  // Exact-input 2-slot cache for `_runBfs` (slot 0: default minSafe=4; slot 1:
  // fallback minSafe=1/-1) so consecutive ticks in the same cell skip SPFA.
  int _bfsCache0MazeId = -999;
  int _bfsCache0StartIdx = -1;
  int _bfsCache0GhostDistGen = -1;
  int _bfsCache0MinSafe = -999;
  int _bfsCache0Fly0 = -1;
  int _bfsCache0Fly1 = -1;
  int _bfsCache0ForbSig = -1;
  int _bfsCache1MazeId = -999;
  int _bfsCache1StartIdx = -1;
  int _bfsCache1GhostDistGen = -1;
  int _bfsCache1MinSafe = -999;
  int _bfsCache1Fly0 = -1;
  int _bfsCache1Fly1 = -1;
  int _bfsCache1ForbSig = -1;

  Int32List _lockedRankAtCell = Int32List(0);
  Int32List _cellStampBuf = Int32List(0);
  int _cellStampGen = 0;
  Int32List _trailStampBuf = Int32List(0);
  int _trailStampGen = 0;
  Int32List _blkVisitStamp = Int32List(0);
  int _blkVisitGen = 0;
  Int32List _blkPrevStamp = Int32List(0);
  int _blkPrevGen = 0;
  Float64List _simInitR = Float64List(0);
  Float64List _simInitC = Float64List(0);
  Float64List _simInitVx = Float64List(0);
  Float64List _simInitVy = Float64List(0);
  Float64List _simLandIn = Float64List(0);
  Uint8List _simIsSpawning = Uint8List(0);
  Float64List _simGr = Float64List(0);
  Float64List _simGc = Float64List(0);
  Float64List _simGvx = Float64List(0);
  Float64List _simGvy = Float64List(0);
  Float64List _belowGhostR = Float64List(0);
  Float64List _belowGhostC = Float64List(0);
  Float64List _nearbyPelletR = Float64List(0);
  Float64List _nearbyPelletC = Float64List(0);
  Int32List _nearbyIdxBuf = Int32List(0);
  Float64List _nearbyDistBuf = Float64List(0);
  final Float64List _candAnglesBuf = Float64List(14);
  final _MicroCtx _microCtx = _MicroCtx();
  final _RolloutOut _rollMain = _RolloutOut();
  final _RolloutOut _rollCw = _RolloutOut();
  final _RolloutOut _rollCcw = _RolloutOut();

  // --- Static-until-eaten flat pellet cache (pellets never move!) ---
  int _cachedPelletMazeId = -999;
  int _cachedPelletCount = -1;
  int _pelCount = 0;
  int _pelUniqueCount = 0;
  Int32List _pelRow = Int32List(0);
  Int32List _pelCol = Int32List(0);
  Int32List _pelCellIdx = Int32List(0);
  Int32List _pelUniqueIdx = Int32List(0);
  Int32List _pelIndexAtCell = Int32List(0);
  Float64List _pelWorldX = Float64List(0);
  Float64List _pelWorldY = Float64List(0);
  Float64List _pelGridR = Float64List(0);
  Float64List _pelGridC = Float64List(0);
  Uint8List _pelIsSuper = Uint8List(0);

  // --- Per-frame adapter snapshot cache & flat ghost arrays ---
  bool _frameCacheActive = false;
  List<SolverGhost> _frameGhosts = const <SolverGhost>[];
  final List<SolverGhost> _frameDangerGhosts = <SolverGhost>[];
  final List<SolverGhost> _frameScaredGhosts = <SolverGhost>[];
  final List<({Vector2 pos, double landInSec})> _frameSpawningEtas =
      <({Vector2 pos, double landInSec})>[];
  final Set<Object> _curSpawningIdsBuf = <Object>{};
  final Set<Object> _activeGhostIdsBuf = <Object>{};
  int _fgDangerCount = 0;
  Float64List _fgDangerX = Float64List(0);
  Float64List _fgDangerY = Float64List(0);
  Float64List _fgDangerGr = Float64List(0);
  Float64List _fgDangerGc = Float64List(0);
  Float64List _fgDangerVx = Float64List(0);
  Float64List _fgDangerVy = Float64List(0);
  Int32List _fgDangerCellR = Int32List(0);
  Int32List _fgDangerCellC = Int32List(0);
  int _fgSpawnCount = 0;
  Float64List _fgSpawnX = Float64List(0);
  Float64List _fgSpawnY = Float64List(0);
  Float64List _fgSpawnGr = Float64List(0);
  Float64List _fgSpawnGc = Float64List(0);
  Float64List _fgSpawnLandIn = Float64List(0);
  double _threatUpdateTimer = 0;
  final Map<Object, double> _ghostHighRiskStartSec = <Object, double>{};

  // --- Temporary microsecond profiling diagnostics ---
  final Stopwatch _profSw = Stopwatch()..start();
  int _profTicks = 0;
  int _profSolverTotalUs = 0;
  int _profSnapshotUs = 0;
  int _profPelletsSnapUs = 0;
  int _profPreMacroUs = 0;
  int _profGhostDistUs = 0;
  int _profThreatsUs = 0;
  int _profMacroUs = 0;
  int _profBfsUs = 0;
  int _profBfsCalls = 0;
  int _profBlocksUs = 0;
  int _profBlocksReplans = 0;
  int _profSeekUs = 0;
  int _profMicroUs = 0;
  int _profRolloutUs = 0;
  int _profRolloutCalls = 0;
  int _profSweepTicks = 0;
  int _profCommitTicks = 0;
  int _profFullMpcTicks = 0;
  int _profPostUs = 0;
  int _profFlightRecUs = 0;
  int _profTelemetryUs = 0;
  int _profGhostSum = 0;
  int _profMaxGhosts = 0;
  int _profFirstTickWallUs = -1;
  double _profReportTimer = 0;

  int get profSolverTotalUs => _profSolverTotalUs;

  void _resetProfileCounters() {
    _profTicks = 0;
    _profSolverTotalUs = 0;
    _profSnapshotUs = 0;
    _profPelletsSnapUs = 0;
    _profPreMacroUs = 0;
    _profGhostDistUs = 0;
    _profThreatsUs = 0;
    _profMacroUs = 0;
    _profBfsUs = 0;
    _profBfsCalls = 0;
    _profBlocksUs = 0;
    _profBlocksReplans = 0;
    _profSeekUs = 0;
    _profMicroUs = 0;
    _profRolloutUs = 0;
    _profRolloutCalls = 0;
    _profSweepTicks = 0;
    _profCommitTicks = 0;
    _profFullMpcTicks = 0;
    _profPostUs = 0;
    _profFlightRecUs = 0;
    _profTelemetryUs = 0;
    _profGhostSum = 0;
    _profMaxGhosts = 0;
    _profFirstTickWallUs = -1;
    _profReportTimer = 0;
  }

  /// Formats a concise multi-line profiling breakdown for this run.
  String formatProfileReport({
    int? gameUpdateUs,
    int? yieldUs,
    int? wallUs,
    int? totalFrames,
  }) {
    final int ticks = max(1, _profTicks);
    final int slv = max(1, _profSolverTotalUs);
    String ms(int us) => '${(us / 1000.0).toStringAsFixed(1)}ms';
    String pct(int part, int whole) =>
        '${(part * 100.0 / max(1, whole)).toStringAsFixed(1)}%';
    final int macroPickUs = max(0, _profMacroUs - _profBfsUs - _profBlocksUs);
    final int microSetupUs = max(0, _profMicroUs - _profRolloutUs);
    final double avgG = _profGhostSum / ticks;
    final double avgRoll = _profRolloutCalls / ticks;
    final StringBuffer sb = StringBuffer()
      ..writeln(
        '[SLV PROF L${_adapter.levelNumber}] ticks=$_profTicks '
        'sim=${_elapsedSec.toStringAsFixed(1)}s '
        'avgG=${avgG.toStringAsFixed(1)} maxG=$_profMaxGhosts '
        'solver=${ms(_profSolverTotalUs)} (${(slv / ticks).toStringAsFixed(0)}us/tick)',
      );
    if (wallUs != null && gameUpdateUs != null && yieldUs != null) {
      final int nonSolverGameUs = max(0, gameUpdateUs - _profSolverTotalUs);
      final int otherWallUs = max(0, wallUs - gameUpdateUs - yieldUs);
      sb.writeln(
        '[SLV PROF WALL] wall=${ms(wallUs)} frames=${totalFrames ?? ticks} | '
        'forge2d+flame=${ms(nonSolverGameUs)}(${pct(nonSolverGameUs, wallUs)}) '
        'solver=${ms(_profSolverTotalUs)}(${pct(_profSolverTotalUs, wallUs)}) '
        'yield=${ms(yieldUs)}(${pct(yieldUs, wallUs)}) '
        'other=${ms(otherWallUs)}(${pct(otherWallUs, wallUs)})',
      );
    } else if (_profFirstTickWallUs >= 0) {
      final int liveWallUs = max(
        1,
        _profSw.elapsedMicroseconds - _profFirstTickWallUs,
      );
      final int nonSolverWallUs = max(0, liveWallUs - _profSolverTotalUs);
      final double rtRatio = _elapsedSec / (liveWallUs / 1e6);
      sb.writeln(
        '[SLV PROF LIVE] wall=${ms(liveWallUs)} speed=${rtRatio.toStringAsFixed(2)}x | '
        'solver=${ms(_profSolverTotalUs)}(${pct(_profSolverTotalUs, liveWallUs)}) '
        'other(forge2d+flame+render+vsync)=${ms(nonSolverWallUs)}(${pct(nonSolverWallUs, liveWallUs)})',
      );
    }
    sb
      ..writeln(
        '[SLV PROF TOP] snap=${ms(_profSnapshotUs)}(${pct(_profSnapshotUs, slv)}) '
        'pelSnap=${ms(_profPelletsSnapUs)}(${pct(_profPelletsSnapUs, slv)}) '
        'gDist=${ms(_profGhostDistUs)}(${pct(_profGhostDistUs, slv)}) '
        'threats=${ms(_profThreatsUs)}(${pct(_profThreatsUs, slv)}) '
        'macro=${ms(_profMacroUs)}(${pct(_profMacroUs, slv)}) '
        'seek=${ms(_profSeekUs)}(${pct(_profSeekUs, slv)}) '
        'micro=${ms(_profMicroUs)}(${pct(_profMicroUs, slv)}) '
        'post=${ms(_profPostUs)}(${pct(_profPostUs, slv)})',
      )
      ..writeln(
        '[SLV PROF MACRO] bfs=${ms(_profBfsUs)}(${pct(_profBfsUs, slv)},calls=$_profBfsCalls) '
        'blocks=${ms(_profBlocksUs)}(${pct(_profBlocksUs, slv)},replans=$_profBlocksReplans) '
        'pick=${ms(macroPickUs)}(${pct(macroPickUs, slv)}) '
        'pre=${ms(_profPreMacroUs)}(${pct(_profPreMacroUs, slv)})',
      )
      ..writeln(
        '[SLV PROF MICRO] rollout=${ms(_profRolloutUs)}(${pct(_profRolloutUs, slv)},'
        'calls=$_profRolloutCalls,${avgRoll.toStringAsFixed(1)}/t,'
        '${(_profRolloutUs / max(1, _profRolloutCalls)).toStringAsFixed(1)}us/call) '
        'setup=${ms(microSetupUs)}(${pct(microSetupUs, slv)}) '
        'modes=(swp=$_profSweepTicks,cmt=$_profCommitTicks,mpc=$_profFullMpcTicks)',
      )
      ..write(
        '[SLV PROF LOG] flightRec=${ms(_profFlightRecUs)}(${pct(_profFlightRecUs, slv)}) '
        'telem=${ms(_profTelemetryUs)}(${pct(_profTelemetryUs, slv)})',
      );
    return sb.toString();
  }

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
  double _evadeCommitRemaining = 0;
  double _evadeCommitAngle = 0;
  double _lastPelletEatSec = 0;
  int _lastPelletCountForHunger = -1;
  double? _lastMpcStage2Angle;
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

  // --- Homing multi-pass, airlock & spawn-clock tracking ---
  String _homingActiveHalf = 'top';
  double _homingHalfSwitchSec = 0.0;
  double _homingHalfArrivedSec = 0.0;
  bool _homingReachedActiveHalf = true;
  bool _homingAirlockActive = false;
  int _homingSameHalfGhosts = 0;
  int _homingOtherHalfGhosts = 0;
  int _lastTopGhosts = 0;
  int _lastBotGhosts = 0;
  int _lastTopRem = 0;
  int _lastBotRem = 0;
  int _homingHalfSwitchCount = 0;
  final Set<Object> _seenSpawningGhostIds = <Object>{};
  final Map<Object, double> _ghostLandTimeSec = <Object, double>{};
  double _lastHomingSpawnSec = 0;
  double _timeToNextHomingSpawnSec = 99.0;

  // --- Diagnostic brain-state, flight recorder & prediction error ---
  double _lastCrossAhead = 99.0;
  bool _lastSpawnCleared = false;
  String _lastMpcDebug = '';
  double _lowSpeedSec = 0;
  double _totalEvadeSec = 0;
  double _totalStallSec = 0;
  double _flightRecorderTimer = 0;
  final Queue<String> _flightRecorder = Queue<String>();
  List<String> _pendingDeathBlackBox = <String>[];
  final List<String> _deathCauses = <String>[];
  final Queue<
    ({
      double targetT,
      double predPacR,
      double predPacC,
      Object? ghostId,
      double predGhostR,
      double predGhostC,
    })
  >
  _predHistory =
      Queue<
        ({
          double targetT,
          double predPacR,
          double predPacC,
          Object? ghostId,
          double predGhostR,
          double predGhostC,
        })
      >();
  double _lastPredPacErr = 0;
  double _lastPredGhostErr = 0;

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
    _homingActiveHalf = 'top';
    _homingHalfSwitchSec = 0.0;
    _homingHalfArrivedSec = 0.0;
    _homingReachedActiveHalf = true;
    _homingAirlockActive = false;
    _homingSameHalfGhosts = 0;
    _homingOtherHalfGhosts = 0;
    _lastTopGhosts = 0;
    _lastBotGhosts = 0;
    _lastTopRem = 0;
    _lastBotRem = 0;
    _homingHalfSwitchCount = 0;
    _seenSpawningGhostIds.clear();
    _ghostLandTimeSec.clear();
    _lastHomingSpawnSec = 0;
    _timeToNextHomingSpawnSec = 99.0;
    _lastCrossAhead = 99.0;
    _lastSpawnCleared = false;
    _lastMpcDebug = '';
    _lowSpeedSec = 0;
    _totalEvadeSec = 0;
    _totalStallSec = 0;
    _flightRecorderTimer = 0;
    _flightRecorder.clear();
    _pendingDeathBlackBox = <String>[];
    _deathCauses.clear();
    _predHistory.clear();
    _lastPredPacErr = 0;
    _lastPredGhostErr = 0;
    _logTimer = 0;
    _initialPellets = 0;
    _lastDeaths = 0;
    _reportedEnd = false;
    _frameCacheActive = false;
    _fgDangerCount = 0;
    _fgSpawnCount = 0;
    _gDistPrevMazeId = -999;
    _gDistPrevSeedCount = -1;
    _bfsCache0MazeId = -999;
    _bfsCache1MazeId = -999;
    _cachedPelletCount = -1;
    _cachedPelletMazeId = -999;
    _pelCount = 0;
    _pelUniqueCount = 0;
    _threatUpdateTimer = 0;
    _ghostHighRiskStartSec.clear();
    _resetProfileCounters();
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
        final List<SolverGhost> dGhosts = _dangerousGhosts();
        _pendingDeathAnalysis = _buildDeathAnalysis(pacCheck.position, dGhosts);
        _pendingDeathBlackBox = <String>[
          ..._flightRecorder,
          _formatBlackBoxLine(
            pacPos: pacCheck.position,
            dangerGhosts: dGhosts,
            tag: 'IMPACT',
          ),
        ];
      } else if (!pacCheck.isDead) {
        _capturedDeathSnapshot = false;
      }
    }

    if (!_adapter.isLive) return;

    final int tSolverStart = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
    if (profilingEnabled && _profFirstTickWallUs < 0) {
      _profFirstTickWallUs = tSolverStart;
    }
    _ensureGridCache();
    _elapsedSec += dt;
    if (_initialPellets == 0) {
      _initialPellets = _adapter.pelletsRemaining;
    }

    // Report win/loss once (dumping the final death black-box replay on LOSE).
    if (_adapter.isWonOrLost) {
      if (!_reportedEnd) {
        _reportedEnd = true;
        final String evt = _adapter.winState ? 'WIN' : 'LOSE';
        final Vector2 pos = _adapter.pacman?.position ?? Vector2.zero();
        if (!_adapter.winState && _pendingDeathBlackBox.isNotEmpty) {
          _dumpPendingBlackBox(deathNum: _adapter.deaths);
        }
        _log(
          'EVT=$evt',
          pacPos: pos,
          ghostCount: 0,
          ghostsStr: '-',
          deathAnalysis: _adapter.winState ? '' : _pendingDeathAnalysis,
        );
        _logRunSummary(won: _adapter.winState);
        if (profilingEnabled && FlameSolverAdapter.logCaptureBuffer == null) {
          _adapter.logLine(formatProfileReport());
        }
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

    // Record recent trail (1.2s on homing levels L7-L10 matching the 1.0s
    // homing ghost flight time + safety margin so Pacman never reverses back
    // into a cell where a ghost is flying or just landed; 3.0s otherwise).
    final double trailWindowSec = _adapter.homingGhosts ? 1.2 : 3.0;
    if (_recentTrail.isEmpty || _recentTrail.last.$1 != pacCell) {
      _recentTrail.addLast((pacCell, _elapsedSec));
    }
    while (_recentTrail.isNotEmpty &&
        _elapsedSec - _recentTrail.first.$2 > trailWindowSec) {
      _recentTrail.removeFirst();
    }

    // Refresh per-frame snapshot once so all sub-systems share a single list
    // of ghosts/pellets instead of re-allocating Records 6+ times per tick.
    final int tSnap = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
    _refreshFrameSnapshot();
    if (profilingEnabled) {
      _profSnapshotUs += _profSw.elapsedMicroseconds - tSnap;
    }
    try {
      _updateLiveTick(dt, pac, bw, pacCell);
    } finally {
      _frameCacheActive = false;
      if (profilingEnabled) {
        _profTicks++;
        _profSolverTotalUs += _profSw.elapsedMicroseconds - tSolverStart;
      }
    }
  }

  void _refreshFrameSnapshot() {
    final List<SolverGhost> allGhosts = _adapter.ghosts;
    final List<SolverGhost> danger = _frameDangerGhosts..clear();
    final List<SolverGhost> scared = _frameScaredGhosts..clear();
    final List<({Vector2 pos, double landInSec})> spawning = _frameSpawningEtas
      ..clear();
    for (int i = 0; i < allGhosts.length; i++) {
      final SolverGhost g = allGhosts[i];
      if (g.isDangerous) {
        danger.add(g);
      } else if (g.isScared) {
        scared.add(g);
      }
      if (g.isSpawning && g.spawnTargetPosition != null) {
        spawning.add((
          pos: g.spawnTargetPosition!,
          landInSec: g.spawnRemainingSec,
        ));
      }
    }
    _frameGhosts = allGhosts;

    // Precompute flat world/grid/cell/velocity arrays ONCE per frame so pre,
    // gDist, macro, seek, and micro avoid repeated _worldToGridFloat and map
    // lookups.
    final double bw = _adapter.blockWidth;
    final double halfColsOff = _adapter.layoutCols * 0.5 - 1.0;
    final double halfRowsOff = _adapter.layoutRows * 0.5 - 1.0;
    final int maxR = _rows - 1;
    final int maxC = _cols - 1;
    final int nD = danger.length;
    if (_fgDangerX.length < nD) {
      _fgDangerX = Float64List(nD);
      _fgDangerY = Float64List(nD);
      _fgDangerGr = Float64List(nD);
      _fgDangerGc = Float64List(nD);
      _fgDangerVx = Float64List(nD);
      _fgDangerVy = Float64List(nD);
      _fgDangerCellR = Int32List(nD);
      _fgDangerCellC = Int32List(nD);
    }
    for (int i = 0; i < nD; i++) {
      final SolverGhost g = danger[i];
      final double gx = g.position.x;
      final double gy = g.position.y;
      final double gc = gx / bw + halfColsOff;
      final double gr = gy / bw + halfRowsOff;
      int ri = gr.round();
      if (ri < 0) {
        ri = 0;
      } else if (ri > maxR) {
        ri = maxR;
      }
      int ci = gc.round();
      if (ci < 0) {
        ci = 0;
      } else if (ci > maxC) {
        ci = maxC;
      }
      _fgDangerX[i] = gx;
      _fgDangerY[i] = gy;
      _fgDangerGr[i] = gr;
      _fgDangerGc[i] = gc;
      _fgDangerVx[i] = g.velocity.x / bw;
      _fgDangerVy[i] = g.velocity.y / bw;
      _fgDangerCellR[i] = ri;
      _fgDangerCellC[i] = ci;
    }
    _fgDangerCount = nD;

    final int nS = spawning.length;
    if (_fgSpawnX.length < nS) {
      _fgSpawnX = Float64List(nS);
      _fgSpawnY = Float64List(nS);
      _fgSpawnGr = Float64List(nS);
      _fgSpawnGc = Float64List(nS);
      _fgSpawnLandIn = Float64List(nS);
    }
    for (int i = 0; i < nS; i++) {
      final ({Vector2 pos, double landInSec}) sp = spawning[i];
      final double sx = sp.pos.x;
      final double sy = sp.pos.y;
      _fgSpawnX[i] = sx;
      _fgSpawnY[i] = sy;
      _fgSpawnGr[i] = sy / bw + halfRowsOff;
      _fgSpawnGc[i] = sx / bw + halfColsOff;
      _fgSpawnLandIn[i] = sp.landInSec;
    }
    _fgSpawnCount = nS;
    _frameCacheActive = true;
  }

  void _updateLiveTick(
    double dt,
    SolverPacman pac,
    double bw,
    (int, int) pacCell,
  ) {
    // Track ghost landing times (for SELF_SPAWN death classification) and
    // homing spawn rhythm (period = 5s/3s/2s/1s on L7-L10).
    final Set<Object> curSpawningIds = _curSpawningIdsBuf..clear();
    for (int i = 0; i < _frameGhosts.length; i++) {
      final SolverGhost g = _frameGhosts[i];
      if (g.isSpawning) {
        curSpawningIds.add(g.id);
        if (_seenSpawningGhostIds.add(g.id)) {
          _lastHomingSpawnSec = _elapsedSec;
        }
      } else if (g.isDangerous && _seenSpawningGhostIds.contains(g.id)) {
        _ghostLandTimeSec[g.id] = _elapsedSec;
      }
    }
    _seenSpawningGhostIds.retainAll(curSpawningIds);
    if (_adapter.homingGhosts &&
        _adapter.multipleSpawningGhosts &&
        _adapter.ghostSpawnTimerLength > 0) {
      final double period = _adapter.ghostSpawnTimerLength.toDouble();
      final double sinceLast = max(0.0, _elapsedSec - _lastHomingSpawnSec);
      final double remInCycle = period - (sinceLast % period);
      _timeToNextHomingSpawnSec = remInCycle >= period - 1e-4
          ? period
          : remInCycle;
    } else {
      _timeToNextHomingSpawnSec = 99.0;
    }

    final int tPre = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
    final List<SolverGhost> dangerGhosts = _frameDangerGhosts;
    if (profilingEnabled) {
      _profGhostSum += dangerGhosts.length;
      if (dangerGhosts.length > _profMaxGhosts) {
        _profMaxGhosts = dangerGhosts.length;
      }
    }
    if (!profilingEnabled) {
      final Set<Object> activeGhostIds = _updateGhostVelocities(
        dangerGhosts,
        dt,
      );
      if (_ghostLandTimeSec.isNotEmpty) {
        _ghostLandTimeSec.removeWhere(
          (Object id, _) => !activeGhostIds.contains(id),
        );
      }
      _updatePredictionError(pac.position, dangerGhosts);
    }
    if (_adapter.homingGhosts) {
      final int splitRow = _rows ~/ 2;
      final bool pacInTop = pacCell.$1 < splitRow;
      int sameHalf = 0;
      int otherHalf = 0;
      final Int32List cellR = _fgDangerCellR;
      final int nD = _fgDangerCount;
      for (int i = 0; i < nD; i++) {
        final bool gInTop = cellR[i] < splitRow;
        if (gInTop == pacInTop) {
          sameHalf++;
        } else {
          otherHalf++;
        }
      }
      _homingSameHalfGhosts = sameHalf;
      _homingOtherHalfGhosts = otherHalf;
    } else {
      _homingSameHalfGhosts = dangerGhosts.length;
      _homingOtherHalfGhosts = 0;
    }
    _lastBelowPct = _computeBelowPct(pac.position, dangerGhosts, _currentAngle);
    if (profilingEnabled) {
      _profPreMacroUs += _profSw.elapsedMicroseconds - tPre;
    }

    final int tGdist = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
    final Int32List ghostDist = _computeGhostDistGrid(
      dangerGhosts,
      pacPos: pac.position,
    );
    if (profilingEnabled) {
      _profGhostDistUs += _profSw.elapsedMicroseconds - tGdist;
    }
    final int gSteps = ghostDist[pacCell.$1 * _cols + pacCell.$2];

    String getGhostsStr() {
      final ({Int32List dist, Int32List parent}) pacBfs = _runBfs(
        pacCell,
        ghostDist,
        minSafeGhostDist: -1,
        useAltBuffer: true,
      );
      return _formatAllGhosts(dangerGhosts, pacBfs.dist);
    }

    if (!pac.isDead && !profilingEnabled) {
      _threatUpdateTimer += dt;
      if (_threatUpdateTimer >= _flightRecorderIntervalSec) {
        _threatUpdateTimer = 0;
        final int tThr = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
        _updateGhostThreats(pac.position, dangerGhosts);
        if (profilingEnabled) {
          _profThreatsUs += _profSw.elapsedMicroseconds - tThr;
        }
      }
    }

    // Detect death event and sync angle after respawn flourish.
    final int deaths = _adapter.deaths;
    if (deaths > _lastDeaths) {
      _lastDeaths = deaths;
      _dumpPendingBlackBox(deathNum: deaths);
      _log(
        'EVT=DEATH',
        pacPos: pac.position,
        ghostCount: dangerGhosts.length,
        ghostsStr: getGhostsStr(),
        deathAnalysis: _pendingDeathAnalysis,
      );
      _pendingDeathAnalysis = '';
      _flightRecorder.clear();
      _predHistory.clear();
      _lowSpeedSec = 0;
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
      _homingActiveHalf = 'bot';
      _homingHalfSwitchSec = _elapsedSec;
      _homingHalfArrivedSec = _elapsedSec;
      _homingReachedActiveHalf = true;
      _homingAirlockActive = false;
      _seenSpawningGhostIds.clear();
      _ghostLandTimeSec.clear();
      _lastHomingSpawnSec = _elapsedSec;
      _timeToNextHomingSpawnSec = _adapter.ghostSpawnTimerLength > 0
          ? _adapter.ghostSpawnTimerLength.toDouble()
          : 99.0;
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
        final int tMacro = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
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
        if (profilingEnabled) {
          _profMacroUs += _profSw.elapsedMicroseconds - tMacro;
        }

        if (macro != null) {
          _lastTargetCell = macro.target;
          _lastWaypointCell = macro.waypoint;
          _lastStepsToTurn = macro.stepsToTurn;
          _lastWallStopTurn = macro.wallStopTurn;
          final bool earlySprint = dangerGhosts.length <= 6 && gSteps >= 7;
          final int tSeek = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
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
          if (profilingEnabled) {
            _profSeekUs += _profSw.elapsedMicroseconds - tSeek;
          }

          // 2. MICRO LAYER: Two-mode control (sweep vs reposition).
          final int tMicro = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
          _desiredAngle = _chooseMicroAngle(
            pac: pac,
            waypoint: macro.waypoint,
            seekAngle: seekAngle,
            isSuper: macro.isSuper,
            gSteps: gSteps,
            dt: dt,
            dangerGhosts: dangerGhosts,
          );
          if (profilingEnabled) {
            _profMicroUs += _profSw.elapsedMicroseconds - tMicro;
          }
        }
      }
    }

    final int tPost = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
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

    // Efficiency & stall counters + 0.1s flight-recorder ring buffer.
    if (_mode == _SolverMode.reposition) {
      _totalEvadeSec += dt;
    }
    if (_lastSpeedBlocksPerSec < 2.0) {
      _lowSpeedSec += dt;
      if (_lastSpeedBlocksPerSec < 1.5) {
        _totalStallSec += dt;
      }
    } else {
      _lowSpeedSec = 0;
    }
    if (!profilingEnabled) {
      _flightRecorderTimer += dt;
      if (_flightRecorderTimer >= _flightRecorderIntervalSec) {
        _flightRecorderTimer = 0;
        final int tFr = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
        _flightRecorder.addLast(
          _formatBlackBoxLine(pacPos: pac.position, dangerGhosts: dangerGhosts),
        );
        while (_flightRecorder.length > _flightRecorderMaxFrames) {
          _flightRecorder.removeFirst();
        }
        if (profilingEnabled) {
          _profFlightRecUs += _profSw.elapsedMicroseconds - tFr;
        }
      }

      // Sparse periodic cruise telemetry (every 2.0s; high-res replay dumps on death).
      _logTimer += dt;
      if (_logTimer >= _logIntervalSec) {
        _logTimer = 0;
        final int tLog = profilingEnabled ? _profSw.elapsedMicroseconds : 0;
        _log(
          'TICK',
          pacPos: pac.position,
          ghostCount: dangerGhosts.length,
          ghostsStr: getGhostsStr(),
        );
        if (profilingEnabled) {
          _profTelemetryUs += _profSw.elapsedMicroseconds - tLog;
        }
      }
    }
    if (profilingEnabled) {
      _profPostUs += _profSw.elapsedMicroseconds - tPost;
      if (FlameSolverAdapter.logCaptureBuffer == null) {
        _profReportTimer += dt;
        if (_profReportTimer >= 1.0) {
          _profReportTimer = 0;
          _adapter.logLine(formatProfileReport());
        }
      }
    }
  }
}
