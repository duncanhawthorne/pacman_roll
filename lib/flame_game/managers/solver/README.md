# Auto-Solver Determinism & Repeat-Run Divergence Notes

## Summary of the Issue

The first run after a fresh app load / hot restart matches 1:1 across all three runners:
1. Live Chrome (`flutter run -d chrome` with `kDeterministicTimestepEnabled = true`)
2. In-browser Chrome Fast Runner (`lib/flame_game/managers/solver_fast_runner.dart`)
3. Headless Chrome terminal tests (`test/solver/live_game_test.dart`)

However, **re-running the same seed a second time (without a hot restart)** diverges from the first run, even as early as `t=2.0s`.

There are **two independent causes**:

---

## Cause 1: Box2D v3 (`b2World`) internal state persists across `CustomWorld.reset()`

`CustomWorld` extends `Forge2DWorld` and reuses a **single** underlying `forge2d.World` (`b2World`) for the lifetime of the app.

When a level runs and then resets (`CustomWorld.reset()`):
- On **startup + 1 reset** (which is what all 3 runners execute on Run 1 — `worldResetCount == 1`, odd):
  - `onLoad()` allocates `WallGround` (slot 0), `Ghost 0..2` (slots 1, 2, 3), `Pacman` (slot 4).
  - The 1st reset destroys slots `1, 2, 3` (pushing them onto Box2D v3's LIFO body-slot free-list) and recreates the 3 starting ghosts in **reversed** slot order `[3, 2, 1]`, with `Pacman` at slot `4`.
- During a full run (especially homing-ghost levels like L8–L10):
  - Dozens of extra homing ghosts are spawned and destroyed (and death resets destroy/recreate ghosts).
  - Box2D v3's internal **LIFO body-slot free-list**, **dynamic broadphase BVH tree**, and **contact/island solver iteration order** retain the entire allocation/movement history of the prior run.
- On **Run 2+**, even when `worldResetCount` parity is aligned (odd), the newly created `Ghost 0..2` and `Pacman` bodies receive different Box2D body slot indices / broadphase tree positions, causing floating-point tie-breaks and contact resolution order to diverge within the first 2 seconds.

> **Important note on reference runs:** Recreating a brand-new `b2World` on every reset makes Run 1, Run 2, Run 3, ... 100% identical to each other, **but** shifts Run 1's ghost body-slot order from `[3, 2, 1]` (1st-reset LIFO order) to `[1, 2, 3]` (pristine world order). That means Run 1 under a pristine-world fix will produce a *different* deterministic trajectory than the earlier `worldResetCount == 1` reference run (e.g. L9 `seed=1900` `WIN sim=161.2s rem=0 d=2`), even though all three runners (Live Chrome, Fast Runner, Headless Chrome) will match each other on every run.

---

## Cause 2: Fields not reset in `MazeSolver.reset()`

In `lib/flame_game/managers/maze_solver.dart`, `MazeSolver.reset()` resets most runtime state, but leaves several fields holding values from the previous run (visibly showing up in logs at `t=2.0s` as stale `q=Q1(1)` / `q=Q2(37)` / `q=Q3(0)`):

- Quadrant / HUD / heuristic flags:
  - `_lastPacQuad = 0`
  - `_lastPacQuadRem = 0`
  - `_lastBelowPct = 100`
  - `_lastNextBelowPct = 100`
  - `_lastWallStopTurn = false`
  - `_lastFlushActive = false`
  - `_lastHighGroundActive = false`
  - `_lastLCornerAnchor = false`
- Block planner state:
  - `_primaryBlockWeight = 20.0`
  - `_secondaryBlockWeight = 14.0`
  - `_lastPelletCountForBlock = -1`
- Per-frame snapshot & cache metadata:
  - `_frameGhosts = const <SolverGhost>[]`
  - `_frameDangerGhosts.clear()`
  - `_frameScaredGhosts.clear()`
  - `_frameSpawningEtas.clear()`
  - `_curSpawningIdsBuf.clear()`
  - `_activeGhostIdsBuf.clear()`
  - `_cachedMazeId = -999`
  - `_gDistPrevFixedSeed = -1`
  - `_gDistPrevFixedVal = -1`
  - `_bfsCache0StartIdx = -1`, `_bfsCache0GhostDistGen = -1`, `_bfsCache0MinSafe = -999`, `_bfsCache0Fly0 = -1`, `_bfsCache0Fly1 = -1`, `_bfsCache0ForbSig = -1`
  - `_bfsCache1StartIdx = -1`, `_bfsCache1GhostDistGen = -1`, `_bfsCache1MinSafe = -999`, `_bfsCache1Fly0 = -1`, `_bfsCache1Fly1 = -1`, `_bfsCache1ForbSig = -1`

---

## Breadcrumbs to Re-Implement the Fix Later

### Step A — Clean up `MazeSolver.reset()` (safe, independent of Box2D)
1. Open `lib/flame_game/managers/maze_solver.dart` and reset all fields listed under **Cause 2** inside `MazeSolver.reset()`.
2. This alone eliminates stale solver state across runs without touching Box2D.

### Step B — Recreate a pristine `b2World` on every `CustomWorld.reset()` (for full repeat-run determinism)
1. **Override `physicsWorld` lifecycle in `lib/flame_game/custom_world.dart`**
   - Import `package:flame_forge2d/flame_forge2d.dart` as `f2d show World` (and `hide World` for the main import; `flame_forge2d` re-exports `forge2d`, so no extra `pubspec.yaml` dependency is needed).
   - Override `physicsWorld`, `bodies`, `createBody`, `destroyBody`, and `gravity` getter/setter on `CustomWorld` using private `_customPhysicsWorld`, `_customBodies`, and `_customGravity`.
   - In `destroyBody(Body body)`, guard with `if (_customBodies.remove(body) && body.isValid) body.destroy();` so any stale handle from a destroyed world is a safe no-op.
   - Add `_resetPhysicsWorld()` that clears `_customBodies`, destroys the old `f2d.World` (`oldWorld.destroy()` — critical because Box2D enforces a finite simultaneous world limit), and sets `_customPhysicsWorld = null`.
   - Also call `_resetPhysicsWorld()` in `CustomWorld.onRemove()`.
2. **Three-phase `CustomWorld.reset({bool firstRun = false})`**
   - First `await wrapper.loaded` for every wrapper in `_wrappers` so the teardown/recreate phases run without yielding to `rAF`.
   - **Phase 1 (flush removals while old `b2World` is still alive):** Remove `WallGround` (`WallWrapper`), `WallDynamic` (`MovingWallWrapper` if enabled), all `Ghost`s (`Ghosts`), all `Pacman`s (`Pacmans`), and any direct `PhysicsBall` children of `CustomWorld`. Loop `game.processLifecycleEvents()` (up to ~6 times) until no `PhysicsBall`, `WallGround`, `Ghost`, or `Pacman` remains in the tree. *(Gotcha: do NOT destroy `oldWorld` before flushing removals — `BodyComponent.renderTree` reads `body.position.x` and will crash in WASM if an unremoved component renders against a destroyed world.)*
   - **Phase 2:** Call `_resetPhysicsWorld()`.
   - **Phase 3:** Run `await wrapper.reset()` for each wrapper in `_wrappers` to create fresh bodies in the pristine `b2World`.
3. **Rebuild `WallGround` on same-maze resets (`lib/flame_game/components/wall_layer.dart`)**
   - `WallWrapper.reset()` normally returns early when `maze.mazeId == _mazeIdLast`.
   - Add `removeGroundBody()` / `hasGroundBody` so Phase 1 removes only the `WallGround` `BodyComponent` (keeping visual `WallVisual` children and the cached `Snapshot`), and Phase 3 adds a fresh `WallGround(shapeSpecs: maze.physicsFactory.wallShapeSpecs())` when `!hasGroundBody`.
4. **Simplify callers once every reset is pristine**
   - In `lib/flame_game/managers/solver_fast_runner.dart`: replace the `alreadyCleanOnTargetLevel` + `worldResetCount.isEven` double-reset workaround with a single `game.level = levels.getLevel(levelNum); await doReset();` (matching `test/solver/live_game_test.dart`).
   - In `lib/flame_game/custom_game.dart`: remove `_worldResetCount` / `worldResetCount`, and make `resetAndStart()` `async` (`await reset(); _startGame();`) so `_startGame()` never races ahead of Phase 1–3.
   - *(Optional)* If you ever wanted to preserve the old `[3, 2, 1]` ghost slot order instead of `[1, 2, 3]`, you would either create ghosts in reverse order or accept the one-time baseline shift to `[1, 2, 3]` across all three runners.
