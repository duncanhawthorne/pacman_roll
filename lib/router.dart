import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import 'flame_game/game_screen.dart';
import 'flame_game/managers/maze_solver.dart';
import 'flame_game/managers/solver_fast_runner.dart';
import 'flame_game/maze/maze.dart';
import 'flame_game/maze/mini_test_mazes.dart';
import 'level_selection/levels.dart';

/// The router describes the game's navigational hierarchy, from the main
/// screen through settings screens all the way to each individual level.

/// Key for the level parameter in the URL.
const String levelUrlKey = "level";

/// Key for the maze parameter in the URL.
const String mazeUrlKey = "maze";
const String autoSolveUrlKey = "autosolve";
const String fastRunUrlKey = "fastrun";
const String seedUrlKey = "seed";

Uri gameUriWithOptions(
  Uri uri, {
  bool? autoSolve,
  bool? fastRun,
  String? seed,
  int? levelNum,
  String? mazeName,
}) {
  final Map<String, String> query = Map<String, String>.of(uri.queryParameters);
  final int previousLevel =
      int.tryParse(query[levelUrlKey] ?? '') ?? Levels.defaultLevelNum;
  final bool hadSeedParameter = query.containsKey(seedUrlKey);
  final bool previousSeedWasDefault =
      query[seedUrlKey] == null ||
      query[seedUrlKey]!.isEmpty ||
      query[seedUrlKey] == defaultSolverSeed(previousLevel).toString();

  if (autoSolve != null) {
    if (autoSolve) {
      query[autoSolveUrlKey] = 'true';
    } else {
      query.remove(autoSolveUrlKey);
    }
  }
  if (fastRun != null) {
    if (fastRun) {
      query[fastRunUrlKey] = 'true';
    } else {
      query.remove(fastRunUrlKey);
    }
  }
  if (seed != null) {
    if (seed.isEmpty) {
      query.remove(seedUrlKey);
    } else {
      query[seedUrlKey] = seed;
    }
  }
  final bool seedWasDefault = seed == null
      ? previousSeedWasDefault
      : (seed.isEmpty || seed == defaultSolverSeed(previousLevel).toString());
  if (levelNum != null) query[levelUrlKey] = '$levelNum';
  if (mazeName != null) query[mazeUrlKey] = mazeName;

  final bool solverEnabled =
      kDebugMode &&
      (query[autoSolveUrlKey]?.toLowerCase() == 'true' ||
          query[fastRunUrlKey]?.toLowerCase() == 'true');
  if ((solverEnabled || (levelNum != null && hadSeedParameter)) &&
      seedWasDefault) {
    final int level =
        int.tryParse(query[levelUrlKey] ?? '') ?? Levels.defaultLevelNum;
    query[seedUrlKey] = '${defaultSolverSeed(level)}';
  }

  return uri.replace(queryParameters: query);
}

final Map<String, int> _reversedMazeNames = <String, int>{
  for (final MapEntry<int, String> entry in mazeNames.entries)
    entry.value: entry.key,
};

/// Main router configuration for the application.
final GoRouter router = GoRouter(
  routes: <RouteBase>[
    GoRoute(
      path: '/',
      redirect: (BuildContext context, GoRouterState state) {
        final String currentUrl = state.uri.toString();
        final String normalizedUrl = gameUriWithOptions(state.uri).toString();
        return normalizedUrl == currentUrl ? null : normalizedUrl;
      },
      builder: (BuildContext context, GoRouterState state) {
        final bool fastRun =
            state.uri.queryParameters[fastRunUrlKey]?.toLowerCase() == 'true';
        final bool autoSolve =
            state.uri.queryParameters[autoSolveUrlKey]?.toLowerCase() == 'true';
        final bool showDebugOptions =
            state.uri.queryParameters.containsKey(autoSolveUrlKey) ||
            state.uri.queryParameters.containsKey(fastRunUrlKey) ||
            state.uri.queryParameters.containsKey(seedUrlKey);
        MazeSolver.enabled = kDebugMode && (autoSolve || fastRun);
        final GameLevel level = _parseGameLevel(
          state.uri.queryParameters[levelUrlKey],
        );
        int mazeId = _parseMazeId(state.uri.queryParameters[mazeUrlKey]);
        if (isMiniTestMazeId(level.number)) {
          mazeId = level.number;
        } else {
          if (isMiniTestMazeId(mazeId)) {
            mazeId = Maze.defaultMazeId;
          }
          if (level.isTutorial && !isTutorialMaze(mazeId)) {
            mazeId = Maze.tutorialMazeId;
          }
          if (!level.isTutorial && isTutorialMaze(mazeId)) {
            mazeId = Maze.defaultMazeId;
          }
        }
        return GameScreen(
          level: level,
          mazeId: mazeId,
          autoSolve: autoSolve,
          fastRun: fastRun,
          seed: state.uri.queryParameters[seedUrlKey],
          showDebugOptions: showDebugOptions,
        );
      },
    ),
  ],
);

GameLevel _parseGameLevel(String? levelString) {
  final int levelNumber =
      int.tryParse(levelString ?? '') ?? Levels.defaultLevelNum;
  return levels.getLevel(levelNumber);
}

int _parseMazeId(String? mazeString) {
  return _reversedMazeNames[mazeString ?? ''] ?? Maze.defaultMazeId;
}
