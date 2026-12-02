import { BALANCE, EVENTS, getClient, getEvent } from '../data';
import type {
  Approach,
  EventChoice,
  GameEvent,
  GameState,
  Gig,
  GigOffer,
  Grade,
  Outcome,
  Perk,
  RigSnapshot,
  ShootResult,
  StatKey,
} from '../types/game';
import { equippedGear, getTier, STAT_KEYS, STAT_LABELS } from './rig';
import { clamp, pick, rand, randRange, weightedPick } from './random';

// ── Scaling helpers ──────────────────────────────────────────────────────────

const tierIndex = (gig: Gig) => clamp(gig.tier - 1, 0, BALANCE.difficultyByTier.length - 1);

export function scaledDifficulty(gig: Gig, difficulty: number): number {
  return Math.round(difficulty * BALANCE.difficultyByTier[tierIndex(gig)] * 10) / 10;
}

export function scaledCash(gig: Gig, amount: number): number {
  return Math.round(amount * BALANCE.cashScaleByTier[tierIndex(gig)]);
}

export function baseEnergyCost(state: GameState, gig: Gig, approach: Approach): number {
  const discount = getTier(state.rep).perks.energyDiscount;
  return Math.max(5, Math.round(gig.energyCost * approach.energyMult * (1 - discount)));
}

// ── Pre-shoot rig check ──────────────────────────────────────────────────────

export interface RigCheckLine {
  stat: StatKey;
  label: string;
  have: number;
  need: number;
  ratio: number;
}

export function rigCheck(rig: RigSnapshot, gig: Gig): { lines: RigCheckLine[]; avgRatio: number; rigQuality: number } {
  const lines: RigCheckLine[] = [];
  for (const stat of STAT_KEYS) {
    const need = gig.recommended[stat];
    if (!need) continue;
    const have = rig.stats[stat];
    lines.push({ stat, label: STAT_LABELS[stat], have, need, ratio: Math.min(have / need, BALANCE.quality.ratioCap) });
  }
  const avgRatio = lines.length ? lines.reduce((s, l) => s + l.ratio, 0) / lines.length : 1;
  return { lines, avgRatio, rigQuality: Math.round(BALANCE.quality.base + BALANCE.quality.rigWeight * avgRatio) };
}

// ── Event selection ──────────────────────────────────────────────────────────

function eventFits(ev: GameEvent, gig: Gig): boolean {
  const tod = ev.conditions?.timeOfDay;
  return !tod || tod.includes(gig.timeOfDay);
}

function eventWeight(ev: GameEvent, perks: Perk[]): number {
  if (ev.weightBoost && ev.weightBoost.perks.some((p) => perks.includes(p))) return ev.weightBoost.weight;
  return 1;
}

export function pickOnsetEvent(gig: Gig, perks: Perk[]): GameEvent {
  let pool = gig.events.map(getEvent).filter((e) => eventFits(e, gig));
  if (pool.length === 0) pool = EVENTS.filter((e) => e.phase === 'onset' && eventFits(e, gig));
  return weightedPick(pool.map((e) => ({ item: e, weight: eventWeight(e, perks) })));
}

export function pickPostEvent(gig: Gig, perks: Perk[]): GameEvent {
  const pool = gig.postEvents.map(getEvent).filter((e) => eventFits(e, gig));
  if (pool.length > 0 && rand() < BALANCE.postEventChance) {
    return weightedPick(pool.map((e) => ({ item: e, weight: eventWeight(e, perks) })));
  }
  return getEvent(BALANCE.defaultPostEvent);
}

// ── Choices & checks ─────────────────────────────────────────────────────────

export function checkChance(rig: RigSnapshot, gig: Gig, choice: EventChoice, approach: Approach): number | null {
  if (!choice.check) return null;
  const { base, scale, min, max } = BALANCE.check;
  const diff = scaledDifficulty(gig, choice.check.difficulty);
  const have = rig.stats[choice.check.stat];
  return clamp(base + scale * (have / diff) + approach.checkBonus, min, max);
}

export type ChoiceBlock = 'perk' | 'cash' | 'energy' | null;

export function choiceBlocked(
  choice: EventChoice,
  rig: RigSnapshot,
  gig: Gig,
  cashAvailable: number,
  energyAvailable: number,
): ChoiceBlock {
  if (choice.requiresPerk && !choice.requiresPerk.some((p) => rig.perks.includes(p))) return 'perk';
  if (choice.costCash && scaledCash(gig, choice.costCash) > cashAvailable) return 'cash';
  if (choice.energyCost && choice.energyCost > energyAvailable) return 'energy';
  return null;
}

/** One resolved crisis (either a gear auto-save or a player choice). */
export interface Resolution {
  eventId: string;
  bypassed: boolean;
  choiceId?: string;
  choiceLabel?: string;
  chance: number | null;
  success: boolean;
  outcome: Outcome;
  energyCost: number;
  cashCost: number;
}

export function resolveBypass(ev: GameEvent): Resolution {
  return {
    eventId: ev.id,
    bypassed: true,
    chance: null,
    success: true,
    outcome: ev.bypass!.outcome,
    energyCost: 0,
    cashCost: 0,
  };
}

export function bypassAvailable(ev: GameEvent, perks: Perk[]): boolean {
  return !!ev.bypass && ev.bypass.perks.some((p) => perks.includes(p));
}

export function resolveChoice(ev: GameEvent, choice: EventChoice, rig: RigSnapshot, gig: Gig, approach: Approach): Resolution {
  const chance = checkChance(rig, gig, choice, approach);
  const success = chance == null ? true : rand() < chance;
  const outcome = success ? choice.success : choice.failure ?? choice.success;
  return {
    eventId: ev.id,
    bypassed: false,
    choiceId: choice.id,
    choiceLabel: choice.label,
    chance,
    success,
    outcome,
    energyCost: choice.energyCost ?? 0,
    cashCost: choice.costCash ? scaledCash(gig, choice.costCash) : 0,
  };
}

// ── Final delivery ───────────────────────────────────────────────────────────

export function gradeFor(quality: number): Grade {
  const t = BALANCE.gradeThresholds;
  if (quality >= t.S) return 'S';
  if (quality >= t.A) return 'A';
  if (quality >= t.B) return 'B';
  if (quality >= t.C) return 'C';
  return 'F';
}

const money = (n: number) => `${n < 0 ? '-' : ''}$${Math.abs(Math.round(n)).toLocaleString()}`;
const signed = (n: number) => (n > 0 ? `+${n}` : `${n}`);

export function finalizeShoot(
  state: GameState,
  rig: RigSnapshot,
  gig: Gig,
  offer: GigOffer,
  approach: Approach,
  resolutions: Resolution[],
): ShootResult {
  const tier = getTier(state.rep);
  const client = getClient(gig.clientId);
  const breakdown: ShootResult['breakdown'] = [];

  // Energy
  const baseEnergy = baseEnergyCost(state, gig, approach);
  const extraEnergy = resolutions.reduce((s, r) => s + r.energyCost - (r.outcome.energy ?? 0), 0);
  const energySpent = Math.max(0, baseEnergy + extraEnergy);
  const energyAfter = state.energy - energySpent;

  // Quality
  const { rigQuality } = rigCheck(rig, gig);
  breakdown.push({ label: 'Rig vs. recommended', value: `${rigQuality}`, tone: 'neutral' });
  let quality = rigQuality;
  if (approach.quality) {
    quality += approach.quality;
    breakdown.push({ label: approach.label, value: signed(approach.quality), tone: approach.quality > 0 ? 'good' : 'bad' });
  }
  for (const r of resolutions) {
    const q = r.outcome.quality ?? 0;
    if (q) {
      quality += q;
      const ev = getEvent(r.eventId);
      breakdown.push({ label: `${ev.emoji} ${ev.title}`, value: signed(q), tone: q > 0 ? 'good' : 'bad' });
    }
  }
  const portBonus = Math.min(
    BALANCE.quality.portfolioBonusCap,
    Math.floor(state.portfolio / BALANCE.quality.portfolioBonusDivisor),
  );
  if (portBonus) {
    quality += portBonus;
    breakdown.push({ label: 'Experience (portfolio)', value: signed(portBonus), tone: 'good' });
  }
  if (energyAfter < BALANCE.burnoutThreshold) {
    quality -= BALANCE.burnoutQualityPenalty;
    breakdown.push({ label: '🥴 Burnout penalty', value: signed(-BALANCE.burnoutQualityPenalty), tone: 'bad' });
  }
  const variance = Math.round(randRange(-BALANCE.quality.variance, BALANCE.quality.variance));
  quality += variance;
  breakdown.push({ label: 'On-the-day luck', value: signed(variance), tone: variance >= 0 ? 'good' : 'bad' });
  quality = clamp(Math.round(quality), 0, 100);
  const grade = gradeFor(quality);
  const gm = BALANCE.gradeMultipliers[grade];

  // Money
  const payoutMult = resolutions.reduce((m, r) => m * (r.outcome.payoutMult ?? 1), 1);
  const payout = Math.round(offer.payout * gm.payout * client.payMultiplier * payoutMult * (1 + tier.perks.payoutBonus));
  const tip =
    offer.payout > 0 && grade !== 'F' && grade !== 'C' && rand() < client.tipChance
      ? Math.round(offer.payout * client.tipPct)
      : 0;
  const eventCash = resolutions.reduce((s, r) => s + scaledCash(gig, r.outcome.cash ?? 0) - r.cashCost, 0);
  const cashDelta = payout + tip + eventCash;

  breakdown.push({ label: 'Agreed rate', value: money(offer.payout), tone: 'neutral' });
  breakdown.push({ label: `Grade ${grade} multiplier`, value: `×${gm.payout}`, tone: gm.payout >= 1 ? 'good' : 'bad' });
  if (client.payMultiplier !== 1)
    breakdown.push({
      label: client.payMultiplier < 1 ? 'Client haggled' : 'Client generosity',
      value: `×${client.payMultiplier}`,
      tone: client.payMultiplier < 1 ? 'bad' : 'good',
    });
  if (payoutMult !== 1)
    breakdown.push({ label: 'Event penalties', value: `×${payoutMult.toFixed(2)}`, tone: payoutMult < 1 ? 'bad' : 'good' });
  if (tier.perks.payoutBonus)
    breakdown.push({ label: `${tier.name} rate bump`, value: `+${Math.round(tier.perks.payoutBonus * 100)}%`, tone: 'good' });
  if (tip) breakdown.push({ label: '💸 Tip', value: money(tip), tone: 'good' });
  if (eventCash) breakdown.push({ label: 'On-set spending / fees', value: money(eventCash), tone: eventCash > 0 ? 'good' : 'bad' });

  // Rep & portfolio
  const eventRep = resolutions.reduce((s, r) => s + (r.outcome.rep ?? 0), 0);
  const repDelta = Math.round(gig.repReward * gm.rep) + eventRep;
  const portfolioDelta = Math.max(
    0,
    Math.round(gig.portfolioReward * gm.portfolio) + resolutions.reduce((s, r) => s + (r.outcome.portfolio ?? 0), 0),
  );

  // Gear wear
  const extraWear = resolutions.reduce((s, r) => s + (r.outcome.wear ?? 0), 0);
  const wear: Record<string, number> = {};
  for (const g of equippedGear(state)) {
    wear[g.uid] = Math.round(BALANCE.condition.baseWear * approach.wearMult * randRange(0.5, 1.5) + extraWear);
  }

  return {
    offerId: offer.offerId,
    gigId: gig.id,
    approachId: approach.id,
    quality,
    grade,
    basePayout: offer.payout,
    payout,
    tip,
    cashDelta,
    repDelta,
    portfolioDelta,
    energySpent,
    wear,
    breakdown,
    dm: pick(client.reactions[grade]),
  };
}
