import 'dart:async';

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../firebase/firebase_saves.dart';
import '../../level_selection/levels.dart';
import '../../router.dart';
import '../../style/dialog.dart';
import '../../style/palette.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import '../maze/maze.dart';
import 'level_choose.dart';

/// This dialog is shown when a level is won.
///
/// It shows what time the level was completed
/// and a comparison vs the leaderboard

/// Dialog displayed when the user successfully completes a level.
class GameWonDialog extends StatelessWidget {
  const GameWonDialog({
    super.key,
    required this.level,
    required this.levelCompletedInMillis,
    required this.game,
  });

  /// The properties of the level that was just finished.
  final GameLevel level;

  final CustomGame game;

  /// How many milliseconds the level took to complete.
  final int levelCompletedInMillis;

  @override
  Widget build(BuildContext context) {
    final bool showNextButton = game.level.number + 1 <= Levels.maxLevel;
    final String? fastSummary = game.fastRunner.resultSummary;
    return popupDialog(
      children: <Widget>[
        titleText(text: 'Complete'),
        bodyWidget(
          child: Text(
            _levelCompleteText(levelCompletedInMillis),
            style: textStyleBody,
          ),
        ),
        if (fastSummary != null)
          bodyWidget(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 160),
              child: SingleChildScrollView(
                child: Text(
                  fastSummary,
                  style: textStyleBody.copyWith(fontSize: 10),
                ),
              ),
            ),
          ),
        !FBase.firebaseOn || game.level.isTutorial
            ? const SizedBox.shrink()
            : bodyWidget(
                child: FutureBuilder<String>(
                  future: _scoreboardRankText(
                    levelNum: level.number,
                    levelCompletedInMillis: levelCompletedInMillis,
                    mazeId: maze.mazeId,
                  ),
                  initialData: _scoreboardLoadingText(),
                  builder: (BuildContext context, AsyncSnapshot<String> text) {
                    return Text(text.data!, style: textStyleBody);
                  },
                ),
              ),
        levelSelector(context, game),
        mazeSelector(context, game),
        bottomRowWidget(
          children: <Widget>[
            TextButton(
              style: buttonStyle(
                borderColor: showNextButton ? Palette.transp.color : null,
              ),
              onPressed: () {
                if (game.fastRunner.hasLastRun) {
                  unawaited(game.fastRunner.restartLastRun());
                  return;
                }
                game.fastRunner.clearResultSummary();
                game.overlays.remove(GameScreen.wonDialogKey);
                unawaited(
                  game.fastRunner.resetGame(levelNum: game.level.number),
                );
              },
              child: const Text('Retry', style: textStyleBody),
            ),
            !showNextButton
                ? const SizedBox.shrink()
                : TextButton(
                    style: buttonStyle(),
                    onPressed: () {
                      game.fastRunner.clearResultSummary();
                      game.playState = PlayState.levelChooseScreen;
                      final Uri currentUri = GoRouterState.of(context).uri;
                      context.go(
                        gameUriWithOptions(
                          currentUri,
                          levelNum: game.level.number + 1,
                          mazeName: '${mazeNames[maze.mazeId]}',
                        ).toString(),
                      );
                    },
                    child: const Text('Next', style: textStyleBody),
                  ),
          ],
        ),
      ],
    );
  }
}

String _levelCompleteText(int levelCompletedInMillis) {
  return "Time: ${(levelCompletedInMillis / 1000).toStringAsFixed(1)} seconds";
}

String _scoreboardLoadingText() {
  return !FBase.firebaseOn ? "" : "Rank: Loading...";
}

Future<String> _scoreboardRankText({
  required int levelNum,
  required int levelCompletedInMillis,
  required int mazeId,
}) async {
  if (!FBase.firebaseOn) {
    return "";
  }
  final double percentile =
      await fBase.firebasePercentile(
        levelNum: levelNum,
        levelCompletedInMillis: levelCompletedInMillis,
        mazeId: mazeId,
      ) *
      100.0;
  return "Rank: ${percentile == 0 ? "World Record" : "Top ${percentile.toStringAsFixed(0)}%"}";
}
