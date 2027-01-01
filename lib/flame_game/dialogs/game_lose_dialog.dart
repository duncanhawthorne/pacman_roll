import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../level_selection/levels.dart';
import '../../style/dialog.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import 'level_choose.dart';

/// This dialog is shown when a level is lost.

/// Dialog displayed when the user loses the game.
class GameLoseDialog extends StatelessWidget {
  const GameLoseDialog({super.key, required this.level, required this.game});

  /// The properties of the level that was just lost.
  final GameLevel level;
  final CustomGame game;

  @override
  Widget build(BuildContext context) {
    final String? fastSummary = game.fastRunner.resultSummary;
    return popupDialog(
      children: <Widget>[
        titleText(text: 'Game Over'),
        bodyWidget(
          child: Text(
            "Dots left: ${game.session.itemsRemainingNotifier.value}",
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
        levelSelector(context, game),
        mazeSelector(context, game),
        bottomRowWidget(
          children: <Widget>[
            TextButton(
              style: buttonStyle(),
              onPressed: () {
                if (game.fastRunner.hasLastRun) {
                  unawaited(game.fastRunner.restartLastRun());
                  return;
                }
                game.fastRunner.clearResultSummary();
                game.overlays.remove(GameScreen.loseDialogKey);
                unawaited(
                  game.fastRunner.resetGame(levelNum: game.level.number),
                );
              },
              child: const Text('Retry', style: textStyleBody),
            ),
          ],
        ),
      ],
    );
  }
}
