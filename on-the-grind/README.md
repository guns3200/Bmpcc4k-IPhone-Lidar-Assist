# 🎥 On The Grind: Director's Cut

A browser-based career sim about grinding from a broke music-video shooter with a battered DSLR to a
label-verified filmmaker. React + TypeScript + Vite + Tailwind. Runs on phones and laptops.

## Play locally

```bash
cd on-the-grind
npm install
npm run dev        # open the printed localhost URL
```

Production build: `npm run build`, then `npm run preview`.

## Deploy

The game is a static site; the build output is `on-the-grind/dist`.

- **Vercel**: import the repository, set **Root Directory** to `on-the-grind`. Framework preset: Vite
  (build `npm run build`, output `dist`).
- **Netlify**: set **Base directory** to `on-the-grind`. `netlify.toml` there sets the build command
  (`npm run build`) and publish directory (`dist`).
- **GitHub Pages / any static host**: upload `dist/`. The build uses relative asset paths, so it works from a subpath.

## Docs

- `GDD.md`: gameplay loop, formulas, progression and roadmap
- `CLAUDE.md`: rules for contributors and AI sessions (data-driven content, strict types, build before commit)
- `src/data/`: all game content (gear, gigs, events, clients, tiers, balance). Edit these to mod the game.
