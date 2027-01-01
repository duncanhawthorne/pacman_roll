# Auto-Solver Determinism & Repeat-Run Architecture

## How Repeat-Run Determinism Works (Test-Gated Full Game Rebuild)

Normal gameplay keeps the existing `CustomGame` / `CustomWorld` singletons untouched.

When running automated solver tests — both the **in-browser Chrome Fast Runner** (`SolverFastRunner`) and the **headless Chrome terminal suite** (`test/solver/live_game_test.dart`) — each seeded run completely tears down the previous `CustomGame` + `CustomWorld` + Box2D `b2World` and mounts a brand-new instance before running the single post-mount `reset(deterministicSeed: seed)` (`worldResetCount == 1`).

### Why full teardown/rebuild is used instead of in-place resets
1. **Box2D v3 (`b2World`) history:** Reusing one `b2World` across runs leaves prior homing-ghost body slots in Box2D v3's LIFO free-list and mutates the dynamic broadphase BVH tree and solver iteration order, causing repeat runs of the same seed to diverge by `t=2.0s`.
2. **Exact preservation of Run 1 reference trajectories:** Fresh `CustomGame` (`onLoad`) + 1 `reset()` produces the exact same `worldResetCount == 1` Box2D slot state on every run (Run 1, Run 2, …, Run N) as Live Chrome's first run.
3. **Zero leaked Dart state:** Every component (`MazeSolver`, `Ghosts`, `Pacmans`, `DragRotation`, `GameSession`, `GameLifecycle`, etc.) is constructed fresh with no risk of missed fields in a `reset()` method.

### Key Files
- `lib/flame_game/custom_game.dart`: `prepareForTestRebuild()` (skips global iOS audio teardown during internal rebuild) and `CustomGame.disposeInstanceForTest()`.
- `lib/flame_game/custom_world.dart`: `CustomWorld.disposeInstanceForTest()` (clears singleton and calls `physicsWorld.destroy()` so Box2D never hits its simultaneous world cap).
- `lib/flame_game/components/ghost.dart`: `clearGhostSpriteAnimationCache()` (clears sprites tied to a disposed game's image cache).
- `lib/flame_game/components/ghost_siren.dart`: cancels its periodic siren timer in `onRemove()`.
- `lib/flame_game/game_screen.dart`: owns `SolverFastRunner` above `CustomGame` and exposes `_rebuildGameForFastTest`, which unmounts the old `GameWidget`, calls `disposeInstanceForTest()`, mounts a fresh `GameWidget(key: ValueKey('play session $_gameGeneration'))`, and awaits startup mount.
- `lib/flame_game/managers/solver_fast_runner.dart`: calls `_rebuildGame` before every seed so Run 1..N match identically.
- `test/solver/live_game_test.dart`: calls `_createFreshTestGame` / `_disposeTestGame` per seed.

## Chrome URL Debug Options

The live Chrome game accepts debug options as query parameters. They default
to off and only take effect in debug builds:

```text
/?level=6&autosolve=true
/?level=9&fastrun=true
/?level=9&fastrun=true&seed=1900
/?level=9&fastrun=true&seed=all
```

`autosolve=true` enables the live maze solver during normal-speed gameplay.
`fastrun=true` starts the fast runner on the selected level and enables the
solver, using that level's default seed when `seed` is omitted.
`seed=<integer>` runs only that seed; `seed=all` runs the ten standard seeds
(`1000 + level * 100` through the next nine seeds). Both options default to off.
The level chooser exposes these URL-backed options; press **Play** to start the
selected normal or fast run.
