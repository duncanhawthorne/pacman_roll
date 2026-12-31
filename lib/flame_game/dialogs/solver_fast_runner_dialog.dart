import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../level_selection/levels.dart';
import '../../style/dialog.dart';
import '../../style/palette.dart';
import '../custom_game.dart';
import '../managers/solver/flame_solver_adapter.dart';

/// Debug-only in-browser fast batch runner for [MazeSolver].
///
/// Drives the live visible [CustomGame] via `fastRunnerActive` +
/// `fastRunnerStep(dt)` so Flame's `rAF` loop keeps rendering the game live on
/// screen while ignoring `rAF` physics updates — keeping physics 100% in sync
/// with `test/solver/live_game_test.dart` at fast-forward speed.
class SolverFastRunnerDialog extends StatefulWidget {
  const SolverFastRunnerDialog({super.key, required this.game});

  final CustomGame game;

  @override
  State<SolverFastRunnerDialog> createState() => _SolverFastRunnerDialogState();
}

class _SolverFastRunnerDialogState extends State<SolverFastRunnerDialog> {
  late final TextEditingController _levelCtrl;
  late final TextEditingController _seedCtrl;
  late final TextEditingController _runsCtrl;

  bool _running = false;
  bool _cancelRequested = false;
  String _status = 'Ready. Leave Seed blank to run 10 seeded runs.';
  final List<String> _results = <String>[];

  @override
  void initState() {
    super.initState();
    final int curLevel = widget.game.level.number.clamp(1, 10);
    _levelCtrl = TextEditingController(text: '$curLevel');
    _seedCtrl = TextEditingController();
    _runsCtrl = TextEditingController(text: '10');
  }

  @override
  void dispose() {
    _cancelRequested = true;
    _levelCtrl.dispose();
    _seedCtrl.dispose();
    _runsCtrl.dispose();
    super.dispose();
  }

  Future<void> _pumpLifecycle(CustomGame game, {int steps = 10}) async {
    for (int i = 0; i < steps; i++) {
      game.fastRunnerStep(0);
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> _startRun() async {
    if (_running) return;
    final int? levelNum = int.tryParse(_levelCtrl.text.trim());
    if (levelNum == null || levelNum < 1 || levelNum > 10) {
      setState(() => _status = 'Enter a valid level (1-10).');
      return;
    }
    final String seedRaw = _seedCtrl.text.trim();
    final int? forcedSeed = seedRaw.isEmpty ? null : int.tryParse(seedRaw);
    if (seedRaw.isNotEmpty && forcedSeed == null) {
      setState(() => _status = 'Enter a valid integer seed or leave blank.');
      return;
    }
    final int runs = (int.tryParse(_runsCtrl.text.trim()) ?? 10).clamp(1, 50);
    final List<int> seeds = forcedSeed != null
        ? <int>[forcedSeed]
        : List<int>.generate(runs, (int i) => 1000 + levelNum * 100 + i);

    final CustomGame game = widget.game;
    setState(() {
      _running = true;
      _cancelRequested = false;
      _results.clear();
      _status = 'Starting L$levelNum (${seeds.length} run(s))...';
    });

    const double maxSimSeconds = 180.0;
    const double maxWallSeconds = 120.0;
    const double baseDt = 1.0 / 60.0;

    // Keep Flame's engine running (isLive == true, live canvas renders!) while
    // blocking rAF from calling `update(dt)` so only `fastRunnerStep` advances
    // physics.
    game.lifecycle.resumeGame();
    game.fastRunnerActive = true;
    int wins = 0;
    int completed = 0;
    int totalDeaths = 0;
    int totalRem = 0;
    double totalSimSec = 0;
    final List<int> failedSeeds = <int>[];
    final List<({String header, List<String> logs})> detailedFailures =
        <({String header, List<String> logs})>[];

    try {
      for (int idx = 0; idx < seeds.length; idx++) {
        if (_cancelRequested) break;
        final int seed = seeds[idx];
        if (mounted) {
          setState(
            () => _status =
                'Running L$levelNum ${idx + 1}/${seeds.length} seed=$seed...',
          );
        }
        await _pumpLifecycle(game, steps: 10);

        final List<String> logs = <String>[];
        FlameSolverAdapter.logCaptureBuffer = forcedSeed != null ? null : logs;

        bool won = false;
        bool wallTimedOut = false;
        int rem = 0;
        int deaths = 0;
        double simSec = 0;
        double wallSec = 0;

        Future<void> doReset() async {
          final Future<void> resetFuture = game.reset(deterministicSeed: seed);
          bool resetDone = false;
          unawaited(resetFuture.whenComplete(() => resetDone = true));
          while (!resetDone) {
            game.fastRunnerStep(0);
            await Future<void>.delayed(Duration.zero);
          }
          await resetFuture;
          await _pumpLifecycle(game, steps: 10);
        }

        try {
          game.dialogs.clean();
          // Both regular live Chrome (Play button after startup) and
          // live_game_test.dart (seed 0) start on an odd worldResetCount so
          // Box2D v3's LIFO body-slot allocator assigns the exact same slot
          // order to the starting characters. Skip the redundant reset when
          // already freshly reset on the target level, and align parity on
          // idx == 0 when switching levels or re-running.
          final bool alreadyCleanOnTargetLevel =
              idx == 0 &&
              game.level.number == levelNum &&
              !game.lifecycle.stopwatchStarted &&
              !game.session.isWonOrLost &&
              game.worldResetCount.isOdd;
          if (alreadyCleanOnTargetLevel) {
            game.armDeterministicRun(seed: seed);
          } else {
            game.level = levels.getLevel(levelNum);
            await doReset();
            if (idx == 0 && game.worldResetCount.isEven) {
              await doReset();
            }
          }

          game
            ..playState = PlayState.levelChooseScreen
            ..playState = PlayState.gaming;

          final Stopwatch wallClock = Stopwatch()..start();
          double elapsedSim = 0;
          int step = 0;
          int prevGhostChildren = game.world.ghosts.children.length;
          while (!_cancelRequested &&
              !game.session.isWonOrLost &&
              elapsedSim < maxSimSeconds &&
              wallClock.elapsedMilliseconds < maxWallSeconds * 1000) {
            final double stepDt = kDeterministicTimestepEnabled
                ? baseDt
                : game.nextDeterministicDt();
            game.fastRunnerStep(stepDt);
            elapsedSim += baseDt;
            step++;
            for (int m = 0; m < 8; m++) {
              await Future<void>.value();
            }
            final int ghostChildren = game.world.ghosts.children.length;
            if (ghostChildren != prevGhostChildren || step % 60 == 0) {
              prevGhostChildren = ghostChildren;
              await Future<void>.delayed(Duration.zero);
            }
          }
          wallClock.stop();
          wallSec = wallClock.elapsedMilliseconds / 1000.0;
          wallTimedOut =
              !game.session.isWonOrLost &&
              wallClock.elapsedMilliseconds >= maxWallSeconds * 1000;
          won = game.world.pellets.winState;
          rem = game.world.pellets.pelletsRemainingNotifier.value;
          deaths = game.session.numberOfDeathsNotifier.value;
          simSec = game.session.stopwatchMilliSeconds / 1000.0;
        } finally {
          FlameSolverAdapter.logCaptureBuffer = null;
        }

        if (_cancelRequested) break;
        completed++;
        if (won) {
          wins++;
        } else {
          failedSeeds.add(seed);
          detailedFailures.add((
            header:
                '--- [FAST L$levelNum FAILED seed=$seed rem=$rem d=$deaths '
                't=${simSec.toStringAsFixed(1)}s wall=${wallSec.toStringAsFixed(1)}s'
                '${wallTimedOut ? ' WALL_TIMEOUT' : ''}] ---',
            logs: logs,
          ));
        }
        totalDeaths += deaths;
        totalRem += rem;
        totalSimSec += simSec;

        final String line =
            '[FAST L$levelNum $completed/${seeds.length} seed=$seed] '
            '${won ? 'WIN' : (wallTimedOut ? 'WALL_TIMEOUT' : 'FAIL')} '
            'wall=${wallSec.toStringAsFixed(1)}s sim=${simSec.toStringAsFixed(1)}s '
            'rem=$rem d=$deaths';
        // ignore: avoid_print
        print(line);
        if (mounted) {
          setState(() => _results.add(line));
        }
      }

      if (completed > 0) {
        final String summary =
            '[FAST L$levelNum] wins=$wins/$completed '
            'avgDeaths=${(totalDeaths / completed).toStringAsFixed(2)} '
            'avgRem=${(totalRem / completed).toStringAsFixed(1)} '
            'avgTime=${(totalSimSec / completed).toStringAsFixed(1)}s'
            '${failedSeeds.isNotEmpty ? ' failedSeeds=$failedSeeds' : ''}';
        // ignore: avoid_print
        print(summary);
        for (final ({String header, List<String> logs}) f in detailedFailures) {
          // ignore: avoid_print
          print(f.header);
          for (final String l in f.logs) {
            // ignore: avoid_print
            print(l);
          }
        }
        if (mounted) {
          setState(() {
            _status = _cancelRequested ? 'Stopped. $summary' : 'Done. $summary';
          });
        }
      } else if (mounted) {
        setState(() => _status = 'Stopped.');
      }
    } finally {
      FlameSolverAdapter.logCaptureBuffer = null;
      game.fastRunnerActive = false;
      if (mounted) {
        setState(() => _running = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Palette.background.color,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: <Widget>[
              const Text('Solver Fast Runner (Chrome)', style: textStyleBody),
              Row(
                spacing: 8,
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      controller: _levelCtrl,
                      enabled: !_running,
                      decoration: const InputDecoration(
                        labelText: 'Level (1-10)',
                        isDense: true,
                      ),
                    ),
                  ),
                  Expanded(
                    child: TextField(
                      controller: _seedCtrl,
                      enabled: !_running,
                      decoration: const InputDecoration(
                        labelText: 'Seed (blank=batch)',
                        isDense: true,
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 72,
                    child: TextField(
                      controller: _runsCtrl,
                      enabled: !_running,
                      decoration: const InputDecoration(
                        labelText: 'Runs',
                        isDense: true,
                      ),
                    ),
                  ),
                ],
              ),
              Text(_status, style: textStyleBody.copyWith(fontSize: 12)),
              if (_results.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 160),
                  child: SingleChildScrollView(
                    child: Text(
                      _results.join('\n'),
                      style: textStyleBody.copyWith(fontSize: 11),
                    ),
                  ),
                ),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 8,
                children: <Widget>[
                  if (_running)
                    TextButton(
                      style: buttonStyle(borderColor: Palette.warning.color),
                      onPressed: () => _cancelRequested = true,
                      child: const Text('Stop', style: textStyleBody),
                    )
                  else ...<Widget>[
                    TextButton(
                      style: buttonStyle(),
                      onPressed: _startRun,
                      child: const Text('Run Fast', style: textStyleBody),
                    ),
                    TextButton(
                      style: buttonStyle(borderColor: Palette.transp.color),
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('Close', style: textStyleBody),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
