# Maze Solver Guide

The maze solver is an autopilot for the existing game. It tries to collect
every remaining pellet while staying away from dangerous ghosts. It does not
move Pac-Man or ghosts directly: it reads the current game state, chooses a
maze angle, and passes that angle through the game's normal rotation and
gravity code. Pac-Man and ghosts then move, collide, spawn, and collect pellets
through the same game logic used during regular play.

The solver is enabled only in debug builds, through the `autosolve` or
`fastrun` options. Its implementation is split between `maze_solver.dart` and
the parts in this directory.

## What the Solver Knows

On each active game tick, a thin adapter gives the solver a read-only view of
the game:

- Pac-Man's position, velocity, and whether Pac-Man is dead or spawning.
- Each ghost's position, velocity, danger/scared/spawning state, and—while it
  is spawning—its landing target and time until landing.
- Remaining pellets, including which ones are super pellets.
- Maze walls and passable cells, board dimensions, portal behavior, ghost
  spawn location, and level rules such as homing ghosts and spawn timing.

The solver also keeps its own planning history: its current target and route,
recently visited cells, how long Pac-Man has gone without a pellet, whether a
repositioning maneuver is underway, and predicted spawn timing. This is
controller bookkeeping, not hidden access to future game state.

## How It Chooses a Plan

The decision is made in two layers. The **macro layer** decides where to go;
the **micro layer** decides which gravity angle to apply now.

### 1. Pick a useful pellet target

The macro layer converts the maze into a passability grid and runs
cost-weighted path searches. Candidate targets include remaining pellets and,
when useful, scared ghosts that can be eaten. The search accounts for route
length, nearby ghost danger, upcoming ghost landing cells, portals, and maze
turns. It generally prefers a route that can use a wall to stop at a corner
over a route that requires a precise mid-corridor turn.

It does not always choose the nearest pellet. Target scoring can favor:

- A planned run of nearby pellets, so Pac-Man clears a line in one pass.
- Pellets in the current quadrant before leaving that region.
- A super pellet when ghosts are close or numerous.
- Routes that keep Pac-Man above the ghost pack relative to gravity. When
  maze geometry allows, gravity then carries the ghosts down and away over
  time, helping Pac-Man maintain or increase separation.
- Avoiding recently crossed paths and risky dead ends.
- Leaving homing ghosts behind or funneling them toward another region.

On levels with a scripted opening, the solver initially follows that route
while still checking whether the next waypoint is reachable and safe. Other
levels use the general pellet-block planner from the start. The target planner
also divides some multi-spawn levels into broad phases, such as clearing the
top half before working through the bottom half. It can switch regions when
the current one becomes too congested or the route is pushed elsewhere.

Once it chooses a target, a path search supplies a waypoint a few cells ahead,
plus information about the next turn. Planning a short waypoint rather than
steering directly at a distant pellet helps it follow corridors and approach
corners correctly.

### 2. Turn the route into a gravity angle

The seek controller points gravity toward the waypoint, but compensates for
Pac-Man's current velocity. It estimates braking distance, damps sideways
motion, slows for turns and ghosts ahead, and steers differently for a
wall-stopped corner versus an opening in the middle of a corridor. This
produces a desired angle; it is not a direct movement command.

### 3. Check whether that angle is safe

The micro controller first predicts what would happen if Pac-Man simply
followed the seek angle. When danger is low, it keeps that angle and continues
the pellet sweep.

When the prediction indicates nearby danger, it enters reposition/evade
behavior and compares candidate angles. A short forward simulation estimates
how Pac-Man and nearby ghosts would move under shared gravity, while respecting
walls and portals. It also accounts for ghosts that are still spawning and
their landing positions. The simulation runs against temporary solver data;
it does not advance or modify the live game.

Candidate angles are scored using several competing goals:

- Avoid predicted collisions and keep separation from ghosts.
- Preserve or regain a position above the ghosts relative to gravity, so they
  tend to fall away rather than catch up.
- Preserve an escape route instead of drifting into a pocket or dead end.
- Avoid getting stuck against walls or losing too much speed.
- Keep making progress toward the waypoint and nearby pellets.
- On multi-spawn levels, use position and gravity to separate, herd, or funnel
  ghosts, and prefer the safer half of the maze when appropriate.

If needed, the solver tests a follow-up turn after the initial steering
segment, rather than assuming one angle will remain best throughout the
prediction. These predictions are approximate; actual movement and collisions
are still determined by the game physics.

### Priorities, modes, and replanning

The normal mode is **sweep**: follow the macro waypoint and collect pellets.
The micro controller checks that route against nearby threats. A predicted
close approach overrides pellet progress and switches to **reposition**,
where candidate angles are compared for safety and an escape route. It can
also reposition proactively to keep ghosts below Pac-Man, flush a crowded
region, or carry out a lure. Once the predicted situation is safe enough—or a
safe reposition timeout is reached—it returns to sweeping. The solver may
briefly commit to a selected evade angle, but rechecks that angle before
continuing the commitment.

During normal steering, macro planning is reconsidered from the live state on
each active tick, but the plan is not always thrown away: it can retain a
pellet block or follow an opening route while the micro controller changes the
immediate steering.
On homing-ghost levels, the broader plan clears one half and then the other;
it can switch halves when one is cleared, becomes congested, or Pac-Man is
pushed across. If Pac-Man is dead or spawning, the solver pauses steering.
If Pac-Man stops making progress while dangerous ghosts are more than five
maze steps away, a short recovery nudge aims away from the spawn point or
nearest ghost; near a ghost, recovery is left to the threat-aware controller.

### How ghost states affect decisions

The solver handles ghost states separately rather than treating every ghost
as an equally immediate threat:

- **Dangerous ghosts** feed the path-distance checks and short movement
  predictions. Their positions and velocities matter: a nearby ghost closing
  quickly is more urgent than one at the same distance moving away.
- **Scared ghosts** are tracked separately from collision threats and can
  become a worthwhile target to chase.
- **Spawning ghosts** are evaluated using their expected landing locations and
  time remaining before landing, so the solver can avoid a future landing
  hazard before it becomes an ordinary moving ghost.
- **Homing-ghost levels** use half-aware threat counts and region planning.
  The solver tries to clear one side while gravity compacts ghosts on the
  other, then changes sides when progress or congestion calls for it.

This is a heuristic controller, not an exhaustive search for a guaranteed
level-clearing solution. It weighs several goals, predicts only a limited
portion of the future, then replans from the next live game state. A run can
still end in a collision or leave pellets behind.

## How the Plan Is Executed

The solver limits how quickly its chosen angle can change, then calls
`applyAngle` on the game adapter. The Flame adapter sends that angle to
`DragRotation.setMazeAngle`, which updates the maze's gravity direction. The
normal game update then moves Pac-Man and ghosts and handles wall contact,
pellet collection, ghost spawning, and collisions.

The solver recomputes from the new game state on later ticks. If Pac-Man is
dead or spawning, it does not steer; after play resumes it plans again from the
new positions and remaining pellets. A stuck detector can choose a brief
recovery angle when Pac-Man makes no progress and ghosts are not immediately
close.

In debug builds, **Maze Rotatable** changes whether solver-selected angles
rotate the visible camera. When enabled, the camera eases toward the selected
angle for smoother viewing, while gravity still uses the selected angle
immediately. This is visual smoothing, not smoothing or delaying the solver's
physics input.

## Running and Repeating Solver Runs

- `autosolve=true` runs the solver during regular-speed gameplay.
- `fastrun=true` starts the fast runner, which advances the same game and
  solver in deterministic fixed simulation steps.
- `seed=<integer>` selects one deterministic seed; `seed=all` runs the ten
  standard seeds for the selected level.
- If no seed is supplied, the default seed is `1000 + level * 100`.

For example:

```text
/?level=6&autosolve=true
/?level=9&fastrun=true&seed=1900
/?level=9&fastrun=true&seed=all
```

The fast runner rebuilds a fresh game/world before each seed. This avoids
carrying physics-engine or component state from one run into the next and is
intended to make repeated runs comparable. It does not give the solver a
different movement mechanism or bypass collisions.

## Reading Solver Logs

The periodic `[SLV]` lines are snapshots of the controller's decisions. The
most useful fields are `rem` (pellets remaining), `p`, `wp`, and `tgt` (Pac-Man,
waypoint, and target cells), `ph` (macro phase), `m` (mode and reason),
`sep` (predicted minimum ghost separation), `below` / `bNext` (the percentage
of dangerous ghosts below Pac-Man now and in the seek prediction), `threats`
(highest-risk ghosts), and `err` (recent prediction error for Pac-Man and
ghosts).

At the end of a run, `[SLV SUMMARY]` reports win/loss, pellets left, deaths,
elapsed time, pellet rate, time spent repositioning, stall time, and grouped
death causes. After a death, a black-box dump includes recent 0.1-second
snapshots plus collision analysis, which can help distinguish a close chase,
same-corridor collision, pincer, spawn-related collision, or stall trap from
an unhelpful route choice.

## Where to Look in the Code

- `maze_solver.dart`: active tick, state tracking, and handoff from macro to
  micro decisions.
- `maze_solver_macro.dart`, `maze_solver_blocks.dart`,
  `maze_solver_opening.dart`, and `maze_solver_pathing.dart`: target selection,
  pellet routes, openings, and grid searches.
- `maze_solver_seek.dart`: velocity-aware angle toward the waypoint.
- `maze_solver_micro.dart`, `maze_solver_micro_rollout.dart`, and
  `maze_solver_micro_geometry.dart`: candidate selection, short prediction,
  scoring, and simulation geometry.
- `flame_solver_adapter.dart` and `solver_world_adapter.dart`: read-only game
  snapshot and the angle-output boundary.
- `maze_solver_logging.dart` and `maze_solver_debug.dart`: telemetry,
  black-box/death reports, and visual debugging.
- `../solver_fast_runner.dart`: deterministic fast runs and seed batches.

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
