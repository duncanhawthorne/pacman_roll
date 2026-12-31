import 'dart:async';
import 'dart:math';

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../level_selection/levels.dart';
import '../../router.dart';
import '../../style/dialog.dart';
import '../../style/palette.dart';
import '../../utils/constants.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import '../managers/maze_solver.dart';
import '../maze/maze.dart';
import '../maze/mini_test_mazes.dart';

/// This dialog is shown before starting the game.

/// Main menu and level/maze selection dialog shown before a game session begins.
class LevelChooseDialog extends StatelessWidget {
  const LevelChooseDialog({super.key, required this.level, required this.game});

  /// The level configuration for the current game session.
  final GameLevel level;

  final CustomGame game;

  @override
  Widget build(BuildContext context) {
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
                      game.fastRunner.stop(showResultsDialog: true);
                    },
                    child: const Text('Stop Run', style: textStyleBody),
                  ),
                  TextButton(
                    style: buttonStyle(borderColor: Palette.warning.color),
                    onPressed: () {
                      unawaited(game.fastRunner.stopAndReset());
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
                  if (MazeSolver.enabled)
                    TextButton(
                      style: buttonStyle(borderColor: Palette.warning.color),
                      onPressed: () {
                        game.dialogs.switchTo(GameScreen.fastRunnerDialogKey);
                      },
                      child: const Text('Fast Test', style: textStyleBody),
                    ),
                  if (game.lifecycle.stopwatchStarted) ...<Widget>[
                    TextButton(
                      style: buttonStyle(borderColor: Palette.warning.color),
                      onPressed: () {
                        game.overlays.remove(GameScreen.startDialogKey);
                        game
                          ..resetAndStart()
                          ..playState = PlayState.gaming;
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
                      onPressed: () {
                        game.overlays.remove(GameScreen.startDialogKey);
                        game.playState = PlayState.gaming;
                      },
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
                    game.fastRunner.stop(showResultsDialog: false);
                  }
                  context.go(
                    '/?$levelUrlKey=${m.id}&$mazeUrlKey=${m.shortLabel}',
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
        game.fastRunner.stop(showResultsDialog: false);
      }
      context.go(
        '/?$levelUrlKey=$levelNum&$mazeUrlKey=${mazeNames[fixedMazeId]}',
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
          game.level.isTutorial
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
          game.fastRunner.stop(showResultsDialog: false);
        }
        context.go(
          '/?$levelUrlKey=${game.level.number}&$mazeUrlKey=${mazeNames[mazeId]}',
        );
      }
    },
    child: Text(mazeNames[mazeId] ?? "X", style: textStyleBody),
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
        game.fastRunner.stop(showResultsDialog: false);
      }
      game.dialogs.toggle(GameScreen.resetDialogKey);
    },
    icon: const Icon(Icons.refresh, color: Palette.textColor),
  );
}
