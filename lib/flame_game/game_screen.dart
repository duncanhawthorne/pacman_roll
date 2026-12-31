import 'dart:async';

import 'package:flame/game.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../app_lifecycle/app_lifecycle.dart';
import '../audio/audio_controller.dart';
import '../level_selection/levels.dart';
import '../player_progress/player_progress.dart';
import '../style/palette.dart';
import '../utils/src/workarounds.dart';
import 'components/ghost.dart';
import 'custom_game.dart';
import 'dialogs/debug_dialog.dart';
import 'dialogs/game_lose_dialog.dart';
import 'dialogs/game_overlays.dart';
import 'dialogs/game_won_dialog.dart';
import 'dialogs/level_choose.dart';
import 'dialogs/playback_dialog.dart';
import 'dialogs/reset_dialog.dart';
import 'dialogs/solver_fast_runner_dialog.dart';
import 'dialogs/tutorial_dialog.dart';
import 'managers/solver_fast_runner.dart';
import 'maze/maze.dart';
import 'maze/mini_test_mazes.dart';

/// This widget defines the properties of the game screen.
///
/// It mostly sets up the overlays (widgets shown on top of the Flame game) and
/// gets the [AudioController] from the context and passes it into the
/// [CustomGame] class so that it can play audio.
class GameScreen extends StatefulWidget {
  const GameScreen({required this.level, required this.mazeId, super.key});

  /// The level configuration for this session.
  final GameLevel level;

  /// The ID of the maze to load.
  final int mazeId;

  static const String loseDialogKey = 'lose_dialog';
  static const String wonDialogKey = 'won_dialog';
  static const String startDialogKey = 'start_dialog';
  static const String tutorialDialogKey = 'tutorial_dialog';
  static const String resetDialogKey = 'reset_dialog';
  static const String beginDialogKey = 'begin_dialog';
  static const String topOverlayKey = 'top_overlay';
  static const String debugDialogKey = 'debug_dialog';
  static const String fastRunnerDialogKey = 'fast_runner_dialog';

  @override
  State<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends State<GameScreen> {
  late final SolverFastRunner _fastRunner = SolverFastRunner(
    rebuildGame: _rebuildGameForFastTest,
  );

  int _gameGeneration = 0;
  bool _unmountingForRebuild = false;
  bool _autoFastRunTriggered = false;
  CustomGame? _testRebuiltGame;
  GameLevel? _overrideLevel;
  int? _overrideMazeId;

  @override
  void initState() {
    super.initState();
    final int? levelNum = autoFastRunLevel;
    if (kDebugMode && levelNum != null && levelNum >= 1 && levelNum <= 10) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _autoFastRunTriggered) return;
        _autoFastRunTriggered = true;
        unawaited(_triggerAutoFastRun(levelNum));
      });
    }
  }

  Future<void> _triggerAutoFastRun(int levelNum) async {
    // Wait until the initial CustomGame (including Forge2D WASM init) has
    // finished loading before tearing it down for the first test run.
    for (int i = 0; i < 600 && mounted; i++) {
      final CustomGame? g = _currentGame;
      if (g != null && g.isLoaded && g.world.isMounted) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (!mounted) return;
    final int? seed = autoFastRunSeed;
    final int runs = seed != null ? 1 : autoFastRunRuns;
    _fastRunner
      ..levelText = '$levelNum'
      ..seedText = seed == null ? '' : '$seed'
      ..runsText = '$runs'
      ..savedBatchRunsText = '$autoFastRunRuns';
    unawaited(
      _fastRunner.start(levelNum: levelNum, forcedSeed: seed, runs: runs),
    );
  }

  @override
  void didUpdateWidget(covariant GameScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.level.number != oldWidget.level.number ||
        widget.mazeId != oldWidget.mazeId) {
      // Normal navigation via go_router clears any fast-test level override.
      _overrideLevel = null;
      _overrideMazeId = null;
      _testRebuiltGame = null;
    }
  }

  Future<void> _waitFrame() {
    final Completer<void> completer = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!completer.isCompleted) completer.complete();
    });
    WidgetsBinding.instance.scheduleFrame();
    return completer.future;
  }

  /// Completely tears down the current [CustomGame] + [CustomWorld] + Box2D
  /// world and mounts a brand-new instance. Only called by [SolverFastRunner].
  Future<CustomGame> _rebuildGameForFastTest({required int levelNum}) async {
    final CustomGame? oldGame = _fastRunner.isRunning ? _currentGame : null;
    oldGame?.prepareForTestRebuild();

    // Step 1: Unmount the old GameWidget so Flame runs full component removal
    // and destroys old Box2D bodies while the old world is still valid.
    setState(() {
      _unmountingForRebuild = true;
      _testRebuiltGame = null;
    });
    await _waitFrame();
    await _waitFrame();

    // Step 2: Destroy the old Box2D world and clear game/world singletons.
    CustomGame.disposeInstanceForTest();

    // Step 3: Instantiate and mount a brand-new CustomGame on the target level.
    final GameLevel targetLevel = levels.getLevel(levelNum);
    final int targetMazeId = (maze.isTutorial || isMiniTestMazeId(maze.mazeId))
        ? Maze.defaultMazeId
        : maze.mazeId;
    if (!mounted) {
      throw StateError('GameScreen unmounted during fast test rebuild.');
    }
    final CustomGame freshGame = CustomGame(
      level: targetLevel,
      mazeId: targetMazeId,
      playerProgress: context.read<PlayerProgress>(),
      audioController: context.read<AudioController>(),
      appLifecycleStateNotifier: context.read<AppLifecycleStateNotifier>(),
    )..fastRunner = _fastRunner;
    _fastRunner.attachGame(freshGame);

    setState(() {
      _overrideLevel = targetLevel;
      _overrideMazeId = targetMazeId;
      _testRebuiltGame = freshGame;
      _gameGeneration++;
      _unmountingForRebuild = false;
    });

    // Step 4: Wait for the brand-new GameWidget & CustomWorld to finish onLoad
    // and mount initial characters (deterministic dt is 0.0 on levelChooseScreen
    // so no physics advances during startup).
    for (int i = 0; i < 600; i++) {
      final bool ready =
          freshGame.isLoaded &&
          freshGame.isMounted &&
          freshGame.world.isMounted &&
          freshGame.playState == PlayState.levelChooseScreen &&
          freshGame.world.ghosts.ghostList.length ==
              freshGame.level.numStartingGhosts &&
          freshGame.world.ghosts.ghostList.every(
            (Ghost g) => g.isLoaded && g.isMounted,
          ) &&
          freshGame.world.pacmans.pacmanList.isNotEmpty &&
          freshGame.world.pacmans.pacmanList.first.isLoaded &&
          freshGame.world.pacmans.pacmanList.first.isMounted;
      if (ready) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    return freshGame;
  }

  CustomGame? _currentGame;

  @override
  Widget build(BuildContext context) {
    final GameLevel effectiveLevel = _overrideLevel ?? widget.level;
    final int effectiveMazeId = _overrideMazeId ?? widget.mazeId;

    Widget body;
    if (_unmountingForRebuild) {
      body = ColoredBox(color: Palette.background.color);
    } else {
      // During fast-test runs (or right after a fast-test rebuild), reuse the
      // freshly created instance without re-entering the singleton factory's
      // reset branch on incidental widget rebuilds. Normal gameplay keeps the
      // exact existing CustomGame(...) singleton behavior untouched.
      final CustomGame game =
          (_testRebuiltGame ??
                CustomGame(
                  level: effectiveLevel,
                  mazeId: effectiveMazeId,
                  playerProgress: context.read<PlayerProgress>(),
                  audioController: context.read<AudioController>(),
                  appLifecycleStateNotifier: context
                      .read<AppLifecycleStateNotifier>(),
                ))
            ..fastRunner = _fastRunner;
      _fastRunner.attachGame(game);
      _currentGame = game;

      body = GameWidget<CustomGame>(
        key: ValueKey<String>('play session $_gameGeneration'),
        game: game,
        overlayBuilderMap: <String, OverlayWidgetBuilder<CustomGame>>{
          GameScreen.topOverlayKey: (BuildContext context, CustomGame g) {
            return topOverlayWidget(context, g);
          },
          GameScreen.loseDialogKey: (BuildContext context, CustomGame g) {
            return GameLoseDialog(level: g.level, game: g);
          },
          GameScreen.wonDialogKey: (BuildContext context, CustomGame g) {
            return GameWonDialog(
              level: g.level,
              levelCompletedInMillis: g.session.stopwatchMilliSeconds,
              game: g,
            );
          },
          GameScreen.startDialogKey: (BuildContext context, CustomGame g) {
            return LevelChooseDialog(level: g.level, game: g);
          },
          GameScreen.tutorialDialogKey: (BuildContext context, CustomGame g) {
            return TutorialDialog(game: g);
          },
          GameScreen.resetDialogKey: (BuildContext context, CustomGame g) {
            return ResetDialog(game: g);
          },
          GameScreen.beginDialogKey: (BuildContext context, CustomGame g) {
            return PlaybackDialog(game: g);
          },
          GameScreen.debugDialogKey: (BuildContext context, CustomGame g) {
            return DebugDialog(game: g);
          },
          GameScreen.fastRunnerDialogKey: (BuildContext context, CustomGame g) {
            return SolverFastRunnerDialog(game: g);
          },
        },
        initialActiveOverlays: const <String>[GameScreen.topOverlayKey],
      );
    }

    return PopScope(
      canPop: false,
      child: Container(
        decoration: BoxDecoration(color: Palette.background.color),
        child: SafeArea(
          child: Padding(
            padding: EdgeInsets.only(bottom: gestureInset()),
            child: Scaffold(
              backgroundColor: Palette.background.color,
              body: body,
            ),
          ),
        ),
      ),
    );
  }
}
