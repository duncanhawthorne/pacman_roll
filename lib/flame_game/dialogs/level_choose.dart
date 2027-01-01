import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../level_selection/levels.dart';
import '../../router.dart';
import '../../style/dialog.dart';
import '../../style/palette.dart';
import '../../utils/constants.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import '../managers/drag_rotation.dart';
import '../managers/maze_solver.dart';
import '../managers/solver_fast_runner.dart';
import '../maze/maze.dart';
import '../maze/mini_test_mazes.dart';

/// This dialog is shown before starting the game.

/// Main menu and level/maze selection dialog shown before a game session begins.
class LevelChooseDialog extends StatefulWidget {
  const LevelChooseDialog({
    super.key,
    required this.level,
    required this.game,
    required this.autoSolve,
    required this.fastRun,
    required this.seed,
    required this.showDebugOptions,
  });

  /// The level configuration for the current game session.
  final GameLevel level;

  final CustomGame game;

  final bool autoSolve;
  final bool fastRun;
  final String? seed;
  final bool showDebugOptions;

  @override
  State<LevelChooseDialog> createState() => _LevelChooseDialogState();
}

class _LevelChooseDialogState extends State<LevelChooseDialog> {
  late final TextEditingController _seedController;
  late bool _showDebugOptions;
  String? _seedError;

  @override
  void initState() {
    super.initState();
    _seedController = TextEditingController(text: widget.seed ?? '');
    _showDebugOptions = kDebugMode || widget.showDebugOptions;
  }

  @override
  void didUpdateWidget(covariant LevelChooseDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    _showDebugOptions =
        _showDebugOptions || kDebugMode || widget.showDebugOptions;
    if (widget.seed != oldWidget.seed &&
        _seedController.text != (widget.seed ?? '')) {
      _seedController.text = widget.seed ?? '';
    }
  }

  @override
  void dispose() {
    _seedController.dispose();
    super.dispose();
  }

  void _updateUrl(
    BuildContext context, {
    bool? autoSolve,
    bool? fastRun,
    String? seed,
  }) {
    final Uri currentUri = GoRouterState.of(context).uri;
    context.go(
      gameUriWithOptions(
        currentUri,
        autoSolve: autoSolve,
        fastRun: fastRun,
        seed: seed,
      ).toString(),
    );
  }

  void _startPlay(BuildContext context) {
    final Map<String, String> queryParameters = GoRouterState.of(
      context,
    ).uri.queryParameters;
    final bool fastRun =
        queryParameters[fastRunUrlKey]?.toLowerCase() == 'true';
    final bool autoSolve =
        queryParameters[autoSolveUrlKey]?.toLowerCase() == 'true';
    final int levelNum =
        int.tryParse(queryParameters[levelUrlKey] ?? '') ??
        widget.game.level.number;

    if (fastRun) {
      final String seedText = _seedController.text.trim();
      final bool allSeeds = seedText.toLowerCase() == 'all';
      final int? forcedSeed = seedText.isEmpty
          ? defaultSolverSeed(levelNum)
          : (allSeeds ? null : int.tryParse(seedText));
      if (forcedSeed == null && !allSeeds) {
        setState(() => _seedError = 'Enter an integer seed or "all".');
        return;
      }
      setState(() => _seedError = null);
      unawaited(
        widget.game.fastRunner.start(
          levelNum: levelNum,
          forcedSeed: forcedSeed,
          runs: allSeeds ? 10 : 1,
        ),
      );
      return;
    }

    if (autoSolve) {
      final String seedText = _seedController.text.trim();
      final int? seed = seedText.isEmpty
          ? defaultSolverSeed(levelNum)
          : int.tryParse(seedText);
      if (seed == null) {
        setState(
          () => _seedError =
              'Auto Solve needs an integer seed; "all" needs Fast Test.',
        );
        return;
      }
      unawaited(
        widget.game.fastRunner.startAutoSolve(
          levelNum: levelNum,
          seed: seed,
        ),
      );
      return;
    }

    setState(() => _seedError = null);
    widget.game.fastRunner.clearResultSummary();
    if (widget.game.level.number != levelNum) {
      unawaited(widget.game.fastRunner.resetGame(levelNum: levelNum));
      return;
    }
    widget.game.overlays.remove(GameScreen.startDialogKey);
    widget.game.playState = PlayState.gaming;
  }

  @override
  Widget build(BuildContext context) {
    final CustomGame game = widget.game;
    assert(!(game.playState == PlayState.playbackMode));
    return ListenableBuilder(
      listenable: game.fastRunner,
      builder: (BuildContext context, _) {
        final bool fastRunning = game.fastRunner.isRunning;
        return popupDialog(
          children: <Widget>[
            rotatedTitle(),
            ...<Widget>[
              levelSelector(context, game),
              mazeSelector(context, game),
              if (_showDebugOptions) ...<Widget>[
                _debugOptions(context, fastRunning),
                SizedBox(
                  width: 240,
                  child: TextField(
                    controller: _seedController,
                    enabled: !fastRunning,
                    decoration: InputDecoration(
                      labelText: 'Seed (blank=default; all=10 seeds)',
                      isDense: true,
                      errorText: _seedError,
                    ),
                    onChanged: (String value) {
                      setState(() => _seedError = null);
                      _updateUrl(context, seed: value.trim());
                    },
                  ),
                ),
              ],
            ],
            if (fastRunning)
              Text(
                'Fast run paused: ${game.fastRunner.status}',
                style: textStyleBody.copyWith(fontSize: 12),
                textAlign: TextAlign.center,
              ),
            bottomRowWidget(
              children: <Widget>[
                if (fastRunning) ...<Widget>[
                  TextButton(
                    style: buttonStyle(borderColor: Palette.warning.color),
                    onPressed: () {
                      game.fastRunner.stop(showSummary: true);
                    },
                    child: const Text('Stop Run', style: textStyleBody),
                  ),
                  TextButton(
                    style: buttonStyle(borderColor: Palette.warning.color),
                    onPressed: () {
                      unawaited(game.fastRunner.restartLastRun());
                    },
                    child: const Text('Reset', style: textStyleBody),
                  ),
                  TextButton(
                    style: buttonStyle(),
                    onPressed: () {
                      game.overlays.remove(GameScreen.startDialogKey);
                    },
                    child: const Text('Resume', style: textStyleBody),
                  ),
                ] else ...<Widget>[
                  if (game.lifecycle.stopwatchStarted &&
                      !widget.fastRun) ...<Widget>[
                    TextButton(
                      style: buttonStyle(borderColor: Palette.warning.color),
                      onPressed: () {
                        final Map<String, String> queryParameters =
                            GoRouterState.of(context).uri.queryParameters;
                        if (game.fastRunner.isAutoSolveRun) {
                          unawaited(game.fastRunner.restartLastRun());
                        } else if (queryParameters[autoSolveUrlKey]
                                    ?.toLowerCase() ==
                                'true' ||
                            queryParameters[fastRunUrlKey]?.toLowerCase() ==
                                'true') {
                          _startPlay(context);
                        } else {
                          game.overlays.remove(GameScreen.startDialogKey);
                          final int levelNum =
                              int.tryParse(
                                queryParameters[levelUrlKey] ?? '',
                              ) ??
                              game.level.number;
                          unawaited(
                            game.fastRunner.resetGame(
                              levelNum: levelNum,
                            ),
                          );
                        }
                      },
                      child: const Text('Reset', style: textStyleBody),
                    ),
                    TextButton(
                      style: buttonStyle(),
                      onPressed: () {
                        game.overlays.remove(GameScreen.startDialogKey);
                      },
                      child: const Text('Resume', style: textStyleBody),
                    ),
                  ] else
                    TextButton(
                      style: buttonStyle(),
                      onPressed: () => _startPlay(context),
                      child: const Text('Play', style: textStyleBody),
                    ),
                ],
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _debugOptions(BuildContext context, bool fastRunning) {
    final bool solverRunActive =
        fastRunning ||
        (MazeSolver.enabled && widget.game.lifecycle.stopwatchStarted);
    return Column(
      children: <Widget>[
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Checkbox(
              value: widget.autoSolve,
              onChanged: fastRunning
                  ? null
                  : (bool? value) =>
                        _updateUrl(context, autoSolve: value ?? false),
            ),
            const Text('Auto Solve', style: textStyleBody),
            const SizedBox(width: 12),
            Checkbox(
              value: widget.fastRun,
              onChanged: fastRunning
                  ? null
                  : (bool? value) =>
                        _updateUrl(context, fastRun: value ?? false),
            ),
            const Text('Fast Test', style: textStyleBody),
          ],
        ),
        if (kDebugMode)
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Checkbox(
                value: DragRotation.solverCameraRotationEnabled,
                onChanged: solverRunActive
                    ? null
                    : (bool? value) {
                        setState(() {
                          DragRotation.solverCameraRotationEnabled =
                              value ?? false;
                        });
                      },
              ),
              const Text('Maze Rotatable', style: textStyleBody),
            ],
          ),
      ],
    );
  }
}

/// Widget that allows the user to select a game level.
Widget levelSelector(BuildContext context, CustomGame game) {
  return ListenableBuilder(
    listenable: game.playerProgress,
    builder: (BuildContext context, _) {
      return levelSelectorReal(context, game);
    },
  );
}

const int _cols = 5;
const int _negativeRows = 1;

Widget levelSelectorReal(BuildContext context, CustomGame game) {
  final int maxLevelToShowCache = _maxLevelToShow(game);
  return bodyWidget(
    child: Column(
      spacing: 8,
      children: <Widget>[
        ...List<Widget>.generate(
          maxLevelToShowCache ~/ _cols + 1 + _negativeRows,
          (int rowIndex) =>
              levelSelectorRow(context, game, maxLevelToShowCache, rowIndex),
        ),
        if (MazeSolver.enabled) ..._miniTestMazeRows(context, game),
      ],
    ),
  );
}

List<Widget> _miniTestMazeRows(BuildContext context, CustomGame game) {
  const int perRow = 4;
  final List<Widget> rows = <Widget>[];
  for (int start = 0; start < miniTestMazes.length; start += perRow) {
    final Iterable<MiniTestMaze> slice = miniTestMazes.skip(start).take(perRow);
    rows.add(
      Row(
        spacing: 4,
        children: slice
            .map(
              (MiniTestMaze m) => TextButton(
                style: game.level.number == m.id
                    ? buttonStyle(small: true)
                    : buttonStyle(
                        small: true,
                        borderColor: Palette.transp.color,
                      ),
                onPressed: () {
                  if (game.fastRunner.isRunning) {
                    game.fastRunner.stop(showSummary: false);
                  }
                  _navigateToLevel(
                    context,
                    levelNum: m.id,
                    mazeName: m.shortLabel,
                  );
                },
                child: Text(m.shortLabel, style: textStyleBody),
              ),
            )
            .toList(growable: false),
      ),
    );
  }
  return rows;
}

Widget levelSelectorRow(
  BuildContext context,
  CustomGame game,
  int maxLevelToShowCache,
  int rowIndex,
) {
  final bool showResetButton = true;
  return Row(
    spacing: 4,
    children: <Widget>[
      showResetButton && rowIndex == 0
          ? resetWidget(context, game)
          : const SizedBox.shrink(),
      ...List<Widget>.generate(
        max(
          0,
          min(
            _cols,
            maxLevelToShowCache - rowIndex * _cols + _cols * _negativeRows,
          ),
        ),
        (int colIndex) => levelButtonSingle(
          context,
          game,
          rowIndex * _cols + colIndex + 1 - _cols * _negativeRows,
        ),
      ),
    ],
  );
}

Widget levelButtonSingle(BuildContext context, CustomGame game, int levelNum) {
  if (levelNum < Levels.minLevel || levelNum > Levels.maxLevel) {
    return const SizedBox.shrink();
  }
  final GameLevel level = levels.getLevel(levelNum);
  final int fixedMazeId =
      !level.isTutorial && (maze.isTutorial || isMiniTestMazeId(maze.mazeId))
      ? Maze.defaultMazeId
      : level.isTutorial && !maze.isTutorial
      ? Maze.tutorialMazeId
      : maze.mazeId;
  return TextButton(
    style: game.level.number == levelNum
        ? buttonStyle(small: true)
        : buttonStyle(small: true, borderColor: Palette.transp.color),
    onPressed: () {
      if (game.fastRunner.isRunning) {
        game.fastRunner.stop(showSummary: false);
      }
      _navigateToLevel(
        context,
        levelNum: levelNum,
        mazeName: mazeNames[fixedMazeId]!,
      );
    },
    child: Text(
      level.levelString,
      style: game.playerProgress.isComplete(levelNum)
          ? textStyleBody
          : textStyleBodyDull,
    ),
  );
}

/// Widget that allows the user to select a maze layout.
Widget mazeSelector(BuildContext context, CustomGame game) {
  return ListenableBuilder(
    listenable: game.playerProgress,
    builder: (BuildContext context, _) {
      return mazeSelectorReal(context, game);
    },
  );
}

Widget mazeSelectorReal(BuildContext context, CustomGame game) {
  const bool enableMazeSelector = true;
  final int maxLevelToShowCache = _maxLevelToShow(game);
  return !enableMazeSelector ||
          maxLevelToShowCache == 1 ||
          game.level.isTutorial ||
          isMiniTestMazeId(game.level.number)
      ? const SizedBox.shrink()
      : bodyWidget(
          child: Column(
            children: <Widget>[
              Row(
                spacing: 4,
                children: List<Widget>.generate(
                  3,
                  (int index) => mazeButtonSingle(context, game, index),
                ),
              ),
            ],
          ),
        );
}

Widget mazeButtonSingle(BuildContext context, CustomGame game, int mazeId) {
  return TextButton(
    style: maze.mazeId == mazeId
        ? buttonStyle(small: true)
        : buttonStyle(small: true, borderColor: Palette.transp.color),
    onPressed: () {
      if (mazeId != maze.mazeId) {
        if (game.fastRunner.isRunning) {
          game.fastRunner.stop(showSummary: false);
        }
        _navigateToLevel(
          context,
          levelNum: game.level.number,
          mazeName: mazeNames[mazeId]!,
        );
      }
    },
    child: Text(mazeNames[mazeId] ?? "X", style: textStyleBody),
  );
}

void _navigateToLevel(
  BuildContext context, {
  required int levelNum,
  required String mazeName,
}) {
  final Uri currentUri = GoRouterState.of(context).uri;
  context.go(
    gameUriWithOptions(
      currentUri,
      levelNum: levelNum,
      mazeName: mazeName,
    ).toString(),
  );
}

int _maxLevelToShow(CustomGame game) {
  return max(1, levelAfterPlaybackScreen(game));
}

int levelAfterPlaybackScreen(CustomGame game) {
  return <int>[
    game.level.number,
    game.playerProgress.maxLevelCompleted + 1,
  ].reduce(max).clamp(Levels.minLevel, Levels.maxLevel);
}

Widget rotatedTitle() {
  return titleWidget(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(0, 16, 0, 8),
      child: Transform.rotate(
        angle: -0.1,
        child: const Text(
          appTitle,
          style: textStyleHeading,
          textAlign: TextAlign.center,
        ),
      ),
    ),
  );
}

Widget resetWidget(BuildContext context, CustomGame game) {
  return IconButton(
    onPressed: () {
      if (game.fastRunner.isRunning) {
        game.fastRunner.stop(showSummary: false);
      }
      game.dialogs.toggle(GameScreen.resetDialogKey);
    },
    icon: const Icon(Icons.refresh, color: Palette.textColor),
  );
}
