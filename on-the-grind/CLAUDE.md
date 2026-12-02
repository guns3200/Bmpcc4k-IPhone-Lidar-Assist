# CLAUDE.md: On The Grind: Director's Cut

Rules for every future session working on this game. They are strict. Follow them.

This folder (`on-the-grind/`) is a self-contained Vite + React + TypeScript + Tailwind project. It lives
inside a repository that also holds an unrelated iOS app at the repository root. Do not touch files
outside `on-the-grind/` when working on the game, and run every npm command from this folder.

## Hard rules

1. **Content lives in JSON, never in components.** All game balance numbers, gear items, gigs, client
   archetypes and their DM reactions, mid-shoot disasters/post-production events, rest options and reputation
   tiers belong in `src/data/*.json`:
   - `gear.json`: cameras, lenses, rigging/storage/power/filters, audio, lighting
   - `gigs.json`: every shoot on the gig board
   - `events.json`: on-set (`phase: "onset"`) and post-production (`phase: "post"`) events
   - `clients.json`: client archetypes, pay behavior, DM reactions per grade
   - `tiers.json`: reputation tiers, unlocks and perks
   - `balance.json`: starting state, formulas' constants, approaches, rest options

   UI components in `src/components/` must read content through `src/data/index.ts` and the engine in
   `src/engine/`. Never hardcode a gig, item, price, payout, threshold or joke string in a `.tsx` file.
   UI chrome text (button labels, headings) is fine.
2. **Strict types live in `src/types/game.ts`.** Every JSON file must match an interface there. When you add
   a field to a JSON file, add it to the interface first. No `any`. The single `as unknown as` cast per data
   file in `src/data/index.ts` is the only allowed escape hatch.
3. **Always run `npm run build` before committing.** It runs `tsc -b` and `vite build`; it must finish with
   zero TypeScript or bundling errors. Do not commit a red build.

## Architecture

```
src/
  types/game.ts       ← canonical interfaces (Gig, GearItem, GameEvent, GameState, ShootResult…)
  data/*.json         ← ALL content and balance
  data/index.ts       ← typed exports, id lookups, validateContent() (cross-reference checks)
  engine/rig.ts       ← combined rig stats, condition scaling, tiers, prices
  engine/shoot.ts     ← event selection, stat checks, final quality/grade/payout resolution
  engine/state.ts     ← reducer (all state changes), new game, board generation, localStorage save
  components/         ← presentation only; dispatch reducer actions
```

- State changes only happen in `reducer()` in `engine/state.ts`. A finished shoot is applied atomically
  through `COMPLETE_SHOOT` with a precomputed `ShootResult`.
- Randomness lives in `engine/random.ts`. Keep rolls inside the engine, never in components.
- Saves are stored in `localStorage` under `SAVE_KEY`. If you change the shape of `GameState`, bump
  `SAVE_VERSION` (old saves then reset cleanly) or write a migration in `loadGame()`.

## Content checklist (when adding stuff)

- New event: give it at least one choice with no `requiresPerk` and no `costCash` (the player must
  never be stuck), and give every `check` choice a `failure` outcome. `validateContent()` enforces both
  and logs problems to the console in dev.
- New gig: reference only existing `clientId` and event ids of the right phase.
- Check difficulties in events are authored at Tier 1 scale; `balance.difficultyByTier` and
  `balance.cashScaleByTier` scale them for higher-tier gigs.
- After balance changes, play a few weeks or run a quick headless sim of the engine to sanity-check pacing
  (target: Hood Legend at about week 10, Go-To at about week 20, Label-Verified at about week 30).

## Commands

```bash
npm install
npm run dev        # local dev server
npm run typecheck  # tsc only
npm run build      # REQUIRED before every commit
npm run preview    # serve the production build
```
