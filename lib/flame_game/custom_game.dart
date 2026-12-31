import 'dart:math';
import 'dart:ui';

import 'package:flame/camera.dart';
import 'package:flame/collisions.dart';
import 'package:flame/components.dart';
import 'package:flame/game.dart';
import 'package:flame_forge2d/flame_forge2d.dart';
import 'package:flutter/foundation.dart';

import '../app_lifecycle/app_lifecycle.dart';
import '../audio/audio_controller.dart';
import '../audio/sounds.dart';
import '../level_selection/levels.dart';
import '../player_progress/player_progress.dart';
import '../style/palette.dart';
import '../utils/helper.dart';
import '../utils/src/workarounds.dart';
import 'custom_world.dart';
import 'game_screen.dart';
import 'managers/dialog_manager.dart';
import 'managers/game_lifecycle.dart';
import 'managers/game_session.dart';
import 'managers/playback.dart';
import 'managers/solver_fast_runner.dart';
import 'maze/maze.dart';

/// The core physics-driven game loop class that mounts inside the [GameWidget].
///
/// This class handles the initialization, state management, and lifecycle events
/// of the Pacman simulation. It configures:
/// * A [FixedResolutionViewport] mapping to a square [worldSquareSize] canvas to
///   ensure aspect ratio consistency across diverse device screens.
/// * A specialized [Forge2DGame] simulation utilizing a dedicated [CustomWorld].
/// * Custom QuadTree broadphase collision optimizations appropriate for high-density maps.
///
/// Both the world and fixed-resolution camera configurations are directly initialized
/// through the super constructor to guarantee stable object layout scaling upon instantiation.
///
/// Note flame_forge2d has a maximum allowed speed for physical objects.
/// Reducing map size 30x, scaling up gravity 30x, & zooming 30x changes nothing,
/// but reduces chance of hitting maximum allowed speed.
const double _visualZoomMultiplier = 0.92;

/// Determines the baseline layout coordinates and relative speed of the game.
const double mapSizeScale = 1;
const double _kVirtualGameSize = 1700 / 30;
const double worldSquareSize = _kVirtualGameSize * mapSizeScale;

/// Fast-forward batch simulation flags (debug mode only).
/// When [kFastSimEnabled] is true, rendering is completely skipped during
/// simulation, each frame chomps through up to [kFastSimMaxStepsPerFrame]
/// 60fps (`1/60s ± kFastSimDtJitterSec`) physics ticks within
/// [kFastSimFrameBudgetMs]ms, and [kFastSimBatchRuns] runs execute back-to-back.
const bool kFastSimEnabled = kDebugMode && false;
const int kFastSimMaxStepsPerFrame = 2000;
const int kFastSimFrameBudgetMs = 200;
const double kFastSimDtJitterSec = 0.002;
const int kFastSimBatchRuns = 10;

/// Deterministic fixed-timestep mode (debug mode only).
/// When enabled, [CustomGame.update] replaces real wall-clock `dt` during
/// gameplay with the exact same seeded `1/60s ± kFastSimDtJitterSec` sequence
/// (and re-seeded global [random]) used by `test/solver/live_game_test.dart`,
/// so runs in the main Chrome window match headless Chrome runs identically.
const bool kDeterministicTimestepEnabled = kDebugMode && true;

/// Optional seed override for [kDeterministicTimestepEnabled]. When `null`,
/// defaults to `1000 + level.number * 100` (e.g. `1600` for Level 6), matching
/// the first seed in `live_game_test.dart` and `full_levels_test.dart`.
const int? kDeterministicSeedOverride = null;

class CustomGame extends Forge2DGame<CustomWorld>
    with
        HasCollisionDetection<Broadphase<ShapeHitbox>>,
        SingleGameInstance,
        HasTimeScale {
  /// Private generative constructor initialized by the singleton factory wrapper.
  CustomGame._({
    required this.level,
    required int mazeId,
    required this.playerProgress,
    required this.audioController,
    required this.appLifecycleStateNotifier,
  }) : super(
         world: CustomWorld(),
         camera: CameraComponent.withFixedResolution(
           width: worldSquareSize,
           height: worldSquareSize,
         )..viewfinder.zoom = _visualZoomMultiplier,
         metersToPixels: 1, //pixels per meter
       ) {
    maze.mazeId = mazeId;
  }

  /// Factory constructor managing a single global instance of [CustomGame].
  ///
  /// On subsequent calls, instead of re-instantiating, it updates the mutable configuration properties
  /// of the existing instance and issues an internal soft reset sequence.
  factory CustomGame({
    required GameLevel level,
    required int mazeId,
    required PlayerProgress playerProgress,
    required AudioController audioController,
    required AppLifecycleStateNotifier appLifecycleStateNotifier,
  }) {
    if (_instance == null) {
      _instance = CustomGame._(
        level: level,
        mazeId: mazeId,
        playerProgress: playerProgress,
        audioController: audioController,
        appLifecycleStateNotifier: appLifecycleStateNotifier,
      );
    } else {
      maze.mazeId = mazeId;
      _instance!
        ..level = level
        ..reset(firstRun: false, showStartDialog: true);
    }
    return _instance!;
  }

  /// Cached reference enforcing the singleton instance pattern.
  static CustomGame? _instance;

  /// Holds structural metadata configuration relating to the current stage/level.
  GameLevel level;

  /// General audio controller handling sound effects, loops, and device integrations.
  final AudioController audioController;

  /// Notifier handling application focus state changes from the OS host platform layer.
  final AppLifecycleStateNotifier appLifecycleStateNotifier;

  /// Component mapping user persistent state progress records.
  final PlayerProgress playerProgress;

  /// Manages the scoring, win/loss conditions, and session data.
  final GameSession session = GameSession();

  /// Manages the game lifecycle, pausing/resuming, and stopwatch.
  final GameLifecycle lifecycle = GameLifecycle();

  /// Handles recording and replaying of maze rotations.
  late final Playback playback = Playback()..game = this;

  /// Manages game overlays and dialog visibility.
  late final DialogManager dialogs = DialogManager()..game = this;

  /// Controller for the debug-only in-browser fast batch runner.
  late final SolverFastRunner fastRunner = SolverFastRunner(this);

  /// Evaluates whether the simulation frame is ready, running, and active inside the widget tree.
  bool get isLive => !isPaused && isLoaded && isMounted && timeScale != 0;

  // --- Fast-forward batch simulator state ---
  final Random _fastSimRng = Random();
  final Stopwatch _fastSimFrameClock = Stopwatch();
  final List<({bool won, int rem, int deaths, double timeSec})>
  _fastSimResults = <({bool won, int rem, int deaths, double timeSec})>[];
  bool _fastSimHandledEnd = false;
  bool _fastSimResetting = false;

  // --- Deterministic timestep state ---
  Random? _deterministicDtRng;
  int? _pendingDeterministicSeed;

  /// When true, ignores Flame's rAF `update(dt)` ticks (while still rendering
  /// the live canvas!) so `SolverFastRunnerDialog` drives all physics steps
  /// deterministically via [fastRunnerStep].
  bool fastRunnerActive = false;
  bool _fastRunnerStepping = false;

  /// Advances a single deterministic frame while [fastRunnerActive] is true.
  void fastRunnerStep(double dt) {
    _fastRunnerStepping = true;
    try {
      update(dt);
    } finally {
      _fastRunnerStepping = false;
    }
  }

  int _worldResetCount = 0;

  /// Number of non-firstRun `world.reset()` cycles executed since startup.
  /// Box2D v3 reuses destroyed body slots via a LIFO free-list, so odd vs even
  /// reset counts flip the 4 starting character body slots (`[D,C,B,A]` vs
  /// `[A,B,C,D]`). Both `live_game_test.dart` (first seed) and live Chrome
  /// (clicking Play after startup) start with an odd count (`1`).
  int get worldResetCount => _worldResetCount;

  /// Arms the global [random] and per-frame `dt` jitter RNGs with [seed]
  /// (defaults to `kDeterministicSeedOverride ?? 1000 + level.number * 100`).
  int armDeterministicRun({int? seed}) {
    if (seed != null) {
      _pendingDeterministicSeed = seed;
    }
    final int resolved =
        seed ??
        _pendingDeterministicSeed ??
        kDeterministicSeedOverride ??
        (1000 + level.number * 100);
    reseedRandom(resolved);
    _deterministicDtRng = Random(resolved ^ 0x5A5A5A5A);
    debugPrint('[DETERMINISTIC L${level.number}] armed seed=$resolved');
    return resolved;
  }

  /// Returns the next seeded timestep (`1/60s ± kFastSimDtJitterSec`).
  double nextDeterministicDt() {
    const double baseDt = 1.0 / 60.0;
    final Random rng = _deterministicDtRng ??= Random(
      (kDeterministicSeedOverride ?? (1000 + level.number * 100)) ^ 0x5A5A5A5A,
    );
    return baseDt + (rng.nextDouble() * 2.0 - 1.0) * kFastSimDtJitterSec;
  }

  @override
  void update(double dt) {
    if ((fastRunnerActive ||
            overlays.isActive(GameScreen.fastRunnerDialogKey)) &&
        !_fastRunnerStepping) {
      return;
    }
    final bool fastSteppable =
        playState == PlayState.gaming || playState == PlayState.flourish;
    if (!kFastSimEnabled ||
        _fastSimResetting ||
        !fastSteppable ||
        !isLive ||
        session.isWonOrLost) {
      final double effectiveDt =
          (kDeterministicTimestepEnabled &&
              playState == PlayState.levelChooseScreen)
          ? 0.0
          : (kDeterministicTimestepEnabled &&
                dt > 0 &&
                fastSteppable &&
                isLive &&
                !session.isWonOrLost)
          ? nextDeterministicDt()
          : dt;
      super.update(effectiveDt);
      _checkFastSimRunEnd();
      return;
    }

    _fastSimFrameClock
      ..reset()
      ..start();
    const double baseDt = 1.0 / 60.0;
    final int deathsBefore = session.numberOfDeathsNotifier.value;
    for (int i = 0; i < kFastSimMaxStepsPerFrame; i++) {
      final double jitter =
          (_fastSimRng.nextDouble() * 2.0 - 1.0) * kFastSimDtJitterSec;
      super.update(baseDt + jitter);
      if (session.isWonOrLost ||
          session.numberOfDeathsNotifier.value != deathsBefore) {
        break;
      }
      if (_fastSimFrameClock.elapsedMilliseconds >= kFastSimFrameBudgetMs) {
        break;
      }
    }
    _checkFastSimRunEnd();
  }

  @override
  void render(Canvas canvas) {
    final bool fastSteppable =
        playState == PlayState.gaming || playState == PlayState.flourish;
    if (kFastSimEnabled && fastSteppable && !session.isWonOrLost) {
      return;
    }
    super.render(canvas);
  }

  void _checkFastSimRunEnd() {
    if (!kFastSimEnabled || !session.isWonOrLost || _fastSimHandledEnd) return;
    _fastSimHandledEnd = true;
    final bool won = world.pellets.winState;
    final int rem = world.pellets.pelletsRemainingNotifier.value;
    final int deaths = session.numberOfDeathsNotifier.value;
    final double timeSec = session.stopwatchMilliSeconds / 1000.0;
    _fastSimResults.add((won: won, rem: rem, deaths: deaths, timeSec: timeSec));
    final int runNum = _fastSimResults.length;
    debugPrint(
      '[FASTSIM RUN $runNum/$kFastSimBatchRuns L${level.number}] '
      '${won ? 'WIN' : 'LOSE'} rem=$rem d=$deaths t=${timeSec.toStringAsFixed(1)}s',
    );
    if (runNum < kFastSimBatchRuns) {
      _fastSimResetting = true;
      Future<void>.microtask(() async {
        dialogs.clean();
        await reset();
        _startGame();
        playState = PlayState.gaming;
        _fastSimResetting = false;
        _fastSimHandledEnd = false;
      });
    } else {
      int wins = 0;
      int sumRem = 0;
      int sumDeaths = 0;
      double sumTime = 0;
      double sumWinTime = 0;
      for (final ({bool won, int rem, int deaths, double timeSec}) r
          in _fastSimResults) {
        if (r.won) {
          wins++;
          sumWinTime += r.timeSec;
        }
        sumRem += r.rem;
        sumDeaths += r.deaths;
        sumTime += r.timeSec;
      }
      final double avgRem = sumRem / runNum;
      final double avgDeaths = sumDeaths / runNum;
      final double avgTime = sumTime / runNum;
      final String avgWinTimeStr = wins == 0
          ? '-'
          : '${(sumWinTime / wins).toStringAsFixed(1)}s';
      debugPrint(
        '[FASTSIM SUMMARY L${level.number}] '
        'wins=$wins/$runNum (${(wins * 100 / runNum).toStringAsFixed(0)}%) '
        'avgRem=${avgRem.toStringAsFixed(1)} '
        'avgDeaths=${avgDeaths.toStringAsFixed(2)} '
        'avgTime=${avgTime.toStringAsFixed(1)}s '
        'avgWinTime=$avgWinTimeStr',
      );
      _fastSimResults.clear();
    }
  }

  @override
  Color backgroundColor() => Palette.background.color;

  @override
  void onGameResize(Vector2 size) {
    camera.viewport = FixedResolutionViewport(
      resolution: _sanitizeScreenSize(size),
    );
    super.onGameResize(size);
  }

  /// Resets game and world.
  ///
  /// * Set [firstRun] to `true` on initial canvas allocation to avoid resetting unbuilt items.
  /// * Set [showStartDialog] to `true` to push standard overlays over the current viewport layer.
  Future<void> reset({
    bool firstRun = false,
    bool showStartDialog = false,
    int? deterministicSeed,
  }) async {
    _pendingDeterministicSeed = deterministicSeed;
    if (kDeterministicTimestepEnabled || deterministicSeed != null) {
      armDeterministicRun(seed: deterministicSeed);
    }
    if (!firstRun) {
      await world.loaded;
      _worldResetCount++;
      await world.reset();
    }
    if (showStartDialog) {
      playState = playback.isPlaybackAppropriate()
          ? PlayState.playbackMode
          : PlayState.levelChooseScreen;
    }
  }

  /// Orchestrates a clean state wipe sequence and immediately begins game loops.
  void resetAndStart() {
    reset();
    _startGame();
  }

  /// Begins primary gameplay activities, including audio and world updates.
  void _startGame() {
    if (kDeterministicTimestepEnabled || _pendingDeterministicSeed != null) {
      armDeterministicRun(seed: _pendingDeterministicSeed);
    }
    audioController.play(SfxType.startMusic);
    world.start();
  }

  @override
  Future<void> onLoad() async {
    if (kFastSimEnabled) {
      audioController.forceMute = true;
    }
    await super.onLoad();
    bugFixes();
    await reset(firstRun: true, showStartDialog: true);
  }

  @override
  Future<void> onRemove() async {
    await audioController.stopAllSounds();
    await audioController.iosWorkaround.releaseWorkaround();
    super.onRemove();
  }

  PlayState _playState = PlayState.playbackMode;

  /// Returns the current high-level state of the game.
  PlayState get playState => _playState;

  /// Updates the game state and handles transition logic (e.g., showing/hiding overlays).
  set playState(PlayState s) => _setState(s);

  /// State handler managing state shifts.
  void _setState(PlayState s) {
    logGlobal(s);
    final PlayState origState = _playState;
    _playState = s;
    switch (s) {
      case PlayState.playbackMode:
        playback.enable();
        dialogs.switchTo(GameScreen.beginDialogKey);
      case PlayState.levelChooseScreen:
        playback.disable();
        dialogs.switchTo(GameScreen.startDialogKey);
      case PlayState.gaming:
        playback.disable();
        if (!session.isWonOrLost && !lifecycle.stopwatchStarted) {
          dialogs.clean();
        }
        if (origState == PlayState.levelChooseScreen) {
          _startGame();
        }
      case PlayState.flourish:
        null;
      case PlayState.unflourish:
        assert(origState == PlayState.flourish);
        if (playback.isPlaybackAppropriate()) {
          playState = PlayState.playbackMode;
        } else {
          playState = PlayState.gaming;
        }
    }
  }
}

/// Helper recalculating appropriate canvas dimensions to ensure core square game area unchanged.
Vector2 _sanitizeScreenSize(Vector2 size) {
  final double aspectRatio = size.x / size.y;
  return size.x > size.y
      ? Vector2(worldSquareSize * aspectRatio, worldSquareSize)
      : Vector2(worldSquareSize, worldSquareSize / aspectRatio);
}

enum PlayState { playbackMode, levelChooseScreen, gaming, flourish, unflourish }
