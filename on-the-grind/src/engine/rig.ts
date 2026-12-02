import { BALANCE, GEAR_BY_ID, TIERS } from '../data';
import type { GameState, GearItem, OwnedGear, Perk, RepTier, RigSnapshot, Slot, StatKey, Stats } from '../types/game';

export const STAT_KEYS: StatKey[] = ['cinematicLook', 'lowLight', 'reliability', 'audioPro', 'streetCred'];

export const STAT_LABELS: Record<StatKey, string> = {
  cinematicLook: 'Cinematic Look',
  lowLight: 'Low Light',
  reliability: 'Reliability',
  audioPro: 'Audio Pro',
  streetCred: 'Street Cred',
};

export const STAT_SHORT: Record<StatKey, string> = {
  cinematicLook: 'CINE',
  lowLight: 'LOW',
  reliability: 'REL',
  audioPro: 'AUD',
  streetCred: 'CRED',
};

export const SLOTS: { slot: Slot; label: string; group: string }[] = [
  { slot: 'camera', label: 'Camera', group: 'Camera & Glass' },
  { slot: 'lens', label: 'Lens', group: 'Camera & Glass' },
  { slot: 'support', label: 'Support', group: 'Rig, Storage & Power' },
  { slot: 'storage', label: 'Storage', group: 'Rig, Storage & Power' },
  { slot: 'power', label: 'Power', group: 'Rig, Storage & Power' },
  { slot: 'filter', label: 'Filter', group: 'Rig, Storage & Power' },
  { slot: 'audio', label: 'Audio', group: 'Audio & Lighting' },
  { slot: 'lighting', label: 'Lighting', group: 'Audio & Lighting' },
];

export const emptyStats = (): Stats => ({ cinematicLook: 0, lowLight: 0, reliability: 0, audioPro: 0, streetCred: 0 });

/** Stat contribution multiplier for a given condition (0–100). Busted gear contributes nothing. */
export function conditionFactor(condition: number): number {
  const { floorFactor, brokenThreshold } = BALANCE.condition;
  if (condition <= brokenThreshold) return 0;
  return floorFactor + (1 - floorFactor) * (condition / 100);
}

export function isBroken(owned: OwnedGear): boolean {
  return owned.condition <= BALANCE.condition.brokenThreshold;
}

export function itemOf(owned: OwnedGear): GearItem {
  const item = GEAR_BY_ID.get(owned.itemId);
  if (!item) throw new Error(`Unknown gear ${owned.itemId}`);
  return item;
}

export function getTier(rep: number): RepTier {
  let current = TIERS[0];
  for (const t of TIERS) if (rep >= t.minRep) current = t;
  return current;
}

export function getNextTier(rep: number): RepTier | null {
  return TIERS.find((t) => t.minRep > rep) ?? null;
}

export function equippedGear(state: GameState): OwnedGear[] {
  const out: OwnedGear[] = [];
  for (const uid of Object.values(state.equipped)) {
    const g = state.inventory.find((x) => x.uid === uid);
    if (g) out.push(g);
  }
  return out;
}

export interface RigBreakdown extends RigSnapshot {
  gearStats: Stats;
  repCred: number;
  tierCred: number;
}

/** Combined live rig stats: gear (scaled by condition) + street cred from rep and tier perks. */
export function computeRig(state: GameState): RigBreakdown {
  const gearStats = emptyStats();
  const perks = new Set<Perk>();
  for (const owned of equippedGear(state)) {
    const item = itemOf(owned);
    const f = conditionFactor(owned.condition);
    for (const k of STAT_KEYS) gearStats[k] += (item.stats[k] ?? 0) * f;
    if (f > 0) item.perks.forEach((p) => perks.add(p));
  }
  for (const k of STAT_KEYS) gearStats[k] = Math.round(gearStats[k] * 10) / 10;
  const repCred = Math.min(BALANCE.repCredCap, Math.floor(state.rep / BALANCE.repToCredDivisor));
  const tierCred = getTier(state.rep).perks.credBonus;
  const stats = { ...gearStats, streetCred: Math.round((gearStats.streetCred + repCred + tierCred) * 10) / 10 };
  return { stats, perks: [...perks], gearStats, repCred, tierCred };
}

export function repairCost(owned: OwnedGear): number {
  const item = itemOf(owned);
  return Math.ceil(item.cost * BALANCE.condition.repairCostFactor * ((100 - owned.condition) / 100));
}

export function sellValue(owned: OwnedGear): number {
  const item = itemOf(owned);
  return Math.floor(item.cost * BALANCE.condition.sellFactor * (owned.condition / 100));
}

export function usedPrice(item: GearItem, rep: number): number | null {
  if (item.usedCost == null) return null;
  return Math.round(item.usedCost * (1 - getTier(rep).perks.usedDiscount));
}

export const PERK_LABELS: Record<Perk, string> = {
  ssd: 'SSD Recording',
  nd: 'ND Filtration',
  cinema: 'Cinema Sensor',
  raw: 'RAW Codec',
  slowmo: 'High-FPS Slow-Mo',
  dualIso: 'Dual Native ISO',
  anamorphic: 'Anamorphic Glass',
  gimbal: 'Stabilized',
  easyrig: 'EasyRig Support',
  vmount: 'V-Mount Power',
  spareBatteries: 'Spare Batteries',
  wirelessAudio: 'Pro Audio',
  rgb: 'RGB Color',
  keyLight: 'Key Light',
  flakyMedia: '⚠ Flaky Media',
};
