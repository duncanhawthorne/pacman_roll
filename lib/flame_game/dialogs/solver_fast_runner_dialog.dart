import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../style/dialog.dart';
import '../../style/palette.dart';
import '../custom_game.dart';
import '../game_screen.dart';
import '../managers/solver_fast_runner.dart';

/// Debug-only in-browser fast batch runner dialog for [MazeSolver].
///
/// Shown as a Flame overlay ([GameScreen.fastRunnerDialogKey]) backed by
/// [CustomGame.fastRunner]. Clicking **Run Fast** dismisses this dialog so the
/// live fast-forwarded game is unobstructed; the dialog automatically pops back
/// up with results when the run completes (or is stopped from the hamburger
/// menu).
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

  String? _validationError;

  SolverFastRunner get _runner => widget.game.fastRunner;

  @override
  void initState() {
    super.initState();
    final String initialLevel =
        _runner.levelText ?? '${widget.game.level.number.clamp(1, 10)}';
    final bool hasSeed = _runner.seedText.trim().isNotEmpty;
    _levelCtrl = TextEditingController(text: initialLevel);
    _seedCtrl = TextEditingController(text: _runner.seedText);
    _runsCtrl = TextEditingController(text: hasSeed ? '1' : _runner.runsText);

    _levelCtrl.addListener(_onLevelChanged);
    _seedCtrl.addListener(_onSeedChanged);
    _runsCtrl.addListener(_onRunsChanged);
  }

  @override
  void dispose() {
    _levelCtrl
      ..removeListener(_onLevelChanged)
      ..dispose();
    _seedCtrl
      ..removeListener(_onSeedChanged)
      ..dispose();
    _runsCtrl
      ..removeListener(_onRunsChanged)
      ..dispose();
    super.dispose();
  }

  void _onLevelChanged() {
    _runner.levelText = _levelCtrl.text;
  }

  void _onSeedChanged() {
    final bool hasSeed = _seedCtrl.text.trim().isNotEmpty;
    _runner.seedText = _seedCtrl.text;
    if (hasSeed) {
      if (_runsCtrl.text != '1') {
        _runsCtrl.text = '1';
      }
    } else {
      final String restored = _runner.savedBatchRunsText;
      if (_runsCtrl.text != restored) {
        _runsCtrl.text = restored;
      }
    }
    setState(() => _validationError = null);
  }

  void _onRunsChanged() {
    if (_seedCtrl.text.trim().isEmpty) {
      _runner.savedBatchRunsText = _runsCtrl.text;
    }
    _runner.runsText = _runsCtrl.text;
  }

  void _startRun() {
    if (_runner.isRunning) return;
    final int? levelNum = int.tryParse(_levelCtrl.text.trim());
    if (levelNum == null || levelNum < 1 || levelNum > 10) {
      setState(() => _validationError = 'Enter a valid level (1-10).');
      return;
    }
    final String seedRaw = _seedCtrl.text.trim();
    final int? forcedSeed = seedRaw.isEmpty ? null : int.tryParse(seedRaw);
    if (seedRaw.isNotEmpty && forcedSeed == null) {
      setState(
        () => _validationError = 'Enter a valid integer seed or leave blank.',
      );
      return;
    }
    final int runs = forcedSeed != null
        ? 1
        : (int.tryParse(_runsCtrl.text.trim()) ?? 10).clamp(1, 50);

    _validationError = null;
    unawaited(
      _runner.start(levelNum: levelNum, forcedSeed: forcedSeed, runs: runs),
    );
  }

  void _closeDialog() {
    if (widget.game.playState == PlayState.levelChooseScreen) {
      widget.game.dialogs.switchTo(GameScreen.startDialogKey);
    } else {
      widget.game.overlays.remove(GameScreen.fastRunnerDialogKey);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _runner,
      builder: (BuildContext context, _) {
        final bool running = _runner.isRunning;
        final bool hasSeed = _seedCtrl.text.trim().isNotEmpty;
        final String statusText = _validationError ?? _runner.status;
        final List<String> results = _runner.results;

        return ColoredBox(
          color: const Color(0x88000000),
          child: Dialog(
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
                    const Text(
                      'Solver Fast Runner (Chrome)',
                      style: textStyleBody,
                    ),
                    Row(
                      spacing: 8,
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _levelCtrl,
                            enabled: !running,
                            decoration: const InputDecoration(
                              labelText: 'Level (1-10)',
                              isDense: true,
                            ),
                          ),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _seedCtrl,
                            enabled: !running,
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
                            enabled: !running && !hasSeed,
                            decoration: const InputDecoration(
                              labelText: 'Runs',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Text(
                      statusText,
                      style: textStyleBody.copyWith(fontSize: 12),
                    ),
                    if (results.isNotEmpty)
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 160),
                        child: SingleChildScrollView(
                          child: Text(
                            results.join('\n'),
                            style: textStyleBody.copyWith(fontSize: 11),
                          ),
                        ),
                      ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: 8,
                      children: <Widget>[
                        if (running)
                          TextButton(
                            style: buttonStyle(
                              borderColor: Palette.warning.color,
                            ),
                            onPressed: () =>
                                _runner.stop(showResultsDialog: true),
                            child: const Text('Stop', style: textStyleBody),
                          )
                        else ...<Widget>[
                          TextButton(
                            style: buttonStyle(),
                            onPressed: _startRun,
                            child: const Text('Run Fast', style: textStyleBody),
                          ),
                          TextButton(
                            style: buttonStyle(
                              borderColor: Palette.transp.color,
                            ),
                            onPressed: _closeDialog,
                            child: const Text('Close', style: textStyleBody),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
