# Game Design Document: On The Grind: Director's Cut

*Working title. Version 0.1, the playable vertical slice.*

## Pitch

You're a broke indie filmmaker with a battered DSLR, a $20 tripod and a gas-station SD card. Shoot parking-lot
rap videos, barbershop reels and taco-truck promos. Survive cops, corrupted cards and artists who show up 3 hours
late. Grow your street rep from **Craigslist Cam-Op** to **Label-Verified Filmmaker**, upgrading your rig all the
way to a full-frame cinema camera with anamorphic glass.

Tone: funny, specific and authentic to real indie music-video and freelance-video culture.

## Core loop

```
 ┌─────────────── WEEK ────────────────┐
 │ 1. Check the Gig Board (4 offers)    │
 │ 2. Take a gig → 3-stage shoot:       │
 │      Rig Check → On Set → Post       │
 │ 3. Get paid, gain rep, gear wears    │
 │ 4. Buy / repair / pawn gear          │
 │ 5. Recover energy (rest options)     │
 │ 6. End week: pay rent, recover,      │
 │    fresh board                       │
 └──────────────────────────────────────┘
```

Each week you can take as many gigs as your **energy** allows. Running yourself into the ground (energy below
the burnout threshold) tanks the quality of whatever you shoot.

## Starting state (`balance.json → start`)

| Resource | Value |
|---|---|
| Cash | $150 |
| Energy | 100 / 100 |
| Street Rep | 0 (Craigslist Cam-Op) |
| Viral Reel (portfolio) | 0 |
| Gear | Battered Entry DSLR, 18-55 kit zoom, wobbly $20 tripod, off-brand SD card (all used, 80–95% condition) |
| Weekly expenses | $75 rent & bills |

The off-brand SD card carries the `flakyMedia` perk, which triples the odds of the *SD Card Corrupted* disaster.
Replacing it is the first lesson.

## Stats

Five rig stats: **Cinematic Look**, **Low Light**, **Reliability**, **Audio Pro**, **Street Cred**.

```
gearStat      = Σ equipped item.stats[k] × conditionFactor(item.condition)
conditionFactor(c) = 0                               if c ≤ brokenThreshold (10)
                   = floor + (1 − floor) × c/100     otherwise (floor = 0.4)
streetCred    = gearCred + min(repCredCap, ⌊rep / 50⌋) + tier.credBonus
```

Gear slots: camera, lens, support, storage, power, filter, audio, lighting (one item each).
Gear perks (e.g. `ssd`, `nd`, `cinema`, `slowmo`, `gimbal`, `vmount`, `wirelessAudio`) auto-save specific
disasters or unlock special choices.

## The 3-stage shoot resolver

### 1. Pre-shoot rig check
Every gig lists recommended stats. For each:
```
ratio_k     = min(rig_k / recommended_k, ratioCap = 1.2)
rigQuality  = base (30) + rigWeight (40) × avg(ratio_k)
```
Meeting every recommendation means rigQuality 70. Overkill caps at 78.

Then pick an **approach**:

| Approach | Energy | Quality | Save chance | Gear wear |
|---|---|---|---|---|
| Run & Gun | ×0.7 | −8 | −5% | ×1.4 |
| Standard Prep | ×1.0 | 0 | 0 | ×1.0 |
| Overprepare | ×1.35 | +8 | +10% | ×0.85 |

Energy cost = `gig.energyCost × approach.energyMult × (1 − tier.energyDiscount)`.

### 2. On set: crisis choice
One on-set event is drawn from the gig's pool (filtered by day/night; `weightBoost` perks make some likelier).
- If an equipped perk matches the event's `bypass`, gear auto-saves it (bonus quality/rep).
- Otherwise pick a choice. Choices may be:
  - **Stat checks**: `chance = clamp(0.25 + 0.6 × stat / difficulty + approach.checkBonus, 5%, 95%)`.
    Difficulty is authored at Tier 1 scale and multiplied by `difficultyByTier` = [1, 2.4, 5.2].
  - **Cash solutions**: a guaranteed result for money (scaled by `cashScaleByTier` = [1, 3, 10]).
  - **Perk-gated options**: e.g. slow-mo needs a high-FPS camera, gimbal weaves need a gimbal.
  - **Energy costs**: drain extra energy.

### 3. Post-production & delivery
With probability `postEventChance` (55%) a gig-specific post event fires (raw footage tonight, fix it in post,
revision #14, the artist changed the song). Otherwise it's the standard edit choice (quick / proper grade /
trendy transitions).

### Final resolution
```
quality = rigQuality + approach.quality + Σ event quality
        + min(6, ⌊portfolio / 40⌋)          // experience
        − 12 if energy after shoot < 20      // burnout
        ± 8 random                           // on-the-day luck
grade   = S ≥ 88 · A ≥ 75 · B ≥ 60 · C ≥ 42 · F
payout  = offerRate × gradeMult × client.payMultiplier × Π event payoutMult × (1 + tier.payoutBonus)
        + tip (chance per client, grade B or better) + event cash − cash spent on set
rep     = gig.repReward × gradeRepMult + Σ event rep        (F grades LOSE rep)
reel    = gig.portfolioReward × gradePortfolioMult + Σ event portfolio
wear    = per equipped item: 4 × approach.wearMult × U(0.5, 1.5) + Σ event wear
```

| Grade | Payout | Rep | Reel |
|---|---|---|---|
| S | ×1.35 | ×2.0 | ×2.0 |
| A | ×1.15 | ×1.4 | ×1.4 |
| B | ×1.0 | ×1.0 | ×1.0 |
| C | ×0.8 | ×0.4 | ×0.5 |
| F | ×0.5 | ×−0.5 | ×0 |

Each client archetype sends a grade-specific DM reaction.

## Risk / reward

- **Gig risk badge** signals the event pool's danger (cops, crowds, rental clocks).
- **Unpaid "exposure" gigs** pay $0 but give the most rep and reel per energy at Tier 1. They're tempting, but
  rent is due every week.
- **Approach choice** trades energy against quality and save odds.
- **Cash outs** on events guarantee a result but scale with gig tier.
- **Used gear** from the pawn shop is 30–35% cheaper but starts at 60–80% condition (weaker stats, sooner repairs).
- **Repairs** cost `item.cost × 0.3 × missing%`. **Pawning** returns `item.cost × 0.35 × condition%`.
- **Negative cash** is allowed (rent bounces) but blocks purchases.

## Progression (`tiers.json`)

| Tier | Rep | Unlocks | Perks |
|---|---|---|---|
| 📼 Craigslist Cam-Op | 0 | Tier 1 "Broke Hustle" gigs | none |
| 🔥 Hood Legend | 150 | Tier 2 "Local Buzz" gigs | −10% energy, +5% pay, +3 cred, −5% used gear |
| 🎬 Go-To Visual Director | 500 | Tier 3 "Industry Radar" gigs | −20% energy, +12% pay, +6 cred, −10% used gear |
| 💎 Label-Verified Filmmaker | 1200 | Breakthrough | −30% energy, +25% pay, +10 cred, −15% used gear |

Target pacing (from a headless greedy-bot simulation): Hood Legend ≈ week 10, Go-To ≈ week 20,
Label-Verified ≈ week 27–30.

The gig board draws 4 offers per week, weighted toward the highest unlocked tier, with ±15% payout variance.

## Content inventory (v0.1)

- **Gear**: 25 items across 8 slots (4-step camera and lens paths, plus rigging, storage, power, filters, audio, lighting)
- **Gigs**: 14 (5 × T1, 5 × T2, 4 × T3 including the A&R breakthrough showcase)
- **Events**: 11 on-set disasters + 5 post-production events
- **Clients**: 14 archetypes with 10 DM reactions each (2 per grade)
- **Rest options**: 4 (once per week each)

## Upcoming milestones

1. **v0.2 Crew & Contacts**: hire a PA, gaffer and editor (each a slot with weekly salary and stat or energy
   bonuses); a recurring client relationship meter that unlocks repeat bookings and higher rates.
2. **v0.3 Portfolio & Virality**: publish finished videos to your reel; a "viral roll" based on grade, genre trend
   of the week and platform; follower count feeds street cred and inbound gig quality.
3. **v0.4 Multi-day productions**: Tier 3+ gigs span multiple shoot days with call sheets, crew scheduling and a
   budget you manage (rentals vs. buying).
4. **v0.5 Story beats & rivals**: a rival videographer who undercuts your rates, scripted breakthrough
   moments (the first label call, the first award submission), and an end-game "Director's Cut" short film you fund
   yourself.
5. **v0.6 Meta**: achievements, career summary sharing card, difficulty modes (Hard Mode: rent scales with tier),
   cloud save.
