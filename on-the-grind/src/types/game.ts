// ─────────────────────────────────────────────────────────────────────────────
// On The Grind: Director's Cut: canonical game types.
// Every JSON file in src/data/ must conform to one of these interfaces.
// ─────────────────────────────────────────────────────────────────────────────

/** The five rig stats every gear item, gig recommendation and stat check uses. */
export type StatKey = 'cinematicLook' | 'lowLight' | 'reliability' | 'audioPro' | 'streetCred';

export type Stats = Record<StatKey, number>;

/** Equipment slots on the rig. */
export type Slot =
  | 'camera'
  | 'lens'
  | 'support'
  | 'storage'
  | 'power'
  | 'filter'
  | 'audio'
  | 'lighting';

/** Special abilities that gear grants; events check these to unlock auto-saves or choices. */
export type Perk =
  | 'ssd'
  | 'nd'
  | 'cinema'
  | 'raw'
  | 'slowmo'
  | 'dualIso'
  | 'anamorphic'
  | 'gimbal'
  | 'easyrig'
  | 'vmount'
  | 'spareBatteries'
  | 'wirelessAudio'
  | 'rgb'
  | 'keyLight'
  | 'flakyMedia';

export type TimeOfDay = 'day' | 'night';
export type Risk = 'low' | 'medium' | 'high' | 'extreme';
export type Grade = 'S' | 'A' | 'B' | 'C' | 'F';

// ── Gear ─────────────────────────────────────────────────────────────────────

export interface GearItem {
  id: string;
  name: string;
  slot: Slot;
  /** Upgrade path order within its slot, 0 = starter junk. */
  rank: number;
  /** Retail price new. Starter items still carry a nominal value for repair/resale math. */
  cost: number;
  /** Pawn-shop price. Omitted when the item is not sold used. */
  usedCost?: number;
  /** Starting condition (0–100) when bought used. Defaults to balance.usedStartCondition. */
  usedCondition?: number;
  stats: Partial<Stats>;
  perks: Perk[];
  description: string;
  /** Flavor line shown in the shop. */
  flavor?: string;
  /** Starter gear isn't stocked in the store. */
  starter?: boolean;
}

/** A specific piece of gear the player owns. */
export interface OwnedGear {
  uid: string;
  itemId: string;
  /** 0–100. Scales stat contribution; at or below balance.brokenThreshold the item is busted. */
  condition: number;
}

// ── Clients ──────────────────────────────────────────────────────────────────

export interface ClientArchetype {
  id: string;
  name: string;
  handle: string;
  avatar: string;
  vibe: string;
  /** Multiplier on agreed payout (hagglers < 1, generous > 1). */
  payMultiplier: number;
  tipChance: number;
  /** Tip as a fraction of the base payout. */
  tipPct: number;
  /** DM reactions keyed by final grade. One is picked at random. */
  reactions: Record<Grade, string[]>;
}

// ── Gigs ─────────────────────────────────────────────────────────────────────

export interface Gig {
  id: string;
  /** 1 = Broke Hustle, 2 = Local Buzz, 3 = Industry Radar. */
  tier: number;
  title: string;
  clientId: string;
  pitch: string;
  location: string;
  timeOfDay: TimeOfDay;
  payout: number;
  energyCost: number;
  risk: Risk;
  recommended: Partial<Stats>;
  repReward: number;
  portfolioReward: number;
  /** On-set crisis pool (event ids, phase 'onset'). */
  events: string[];
  /** Post-production pool (event ids, phase 'post'). */
  postEvents: string[];
  tags: string[];
  /** Breakthrough gigs carry extra weight in the career log and on the board. */
  breakthrough?: boolean;
}

/** An instance of a gig on this week's board (payout is rolled with variance). */
export interface GigOffer {
  offerId: string;
  gigId: string;
  payout: number;
}

// ── Events ───────────────────────────────────────────────────────────────────

export interface Outcome {
  text: string;
  quality?: number;
  rep?: number;
  /** Flat cash change (negative = spent). */
  cash?: number;
  /** Multiplies the gig payout. */
  payoutMult?: number;
  energy?: number;
  /** Extra wear applied to every equipped item. */
  wear?: number;
  portfolio?: number;
}

export interface StatCheck {
  stat: StatKey;
  difficulty: number;
}

export interface EventChoice {
  id: string;
  label: string;
  description: string;
  check?: StatCheck;
  costCash?: number;
  energyCost?: number;
  /** Choice is only available when at least one of these perks is equipped. */
  requiresPerk?: Perk[];
  success: Outcome;
  /** Used when a check fails. Choices without a check always succeed. */
  failure?: Outcome;
}

export interface EventBypass {
  /** Any one of these equipped perks triggers the auto-save. */
  perks: Perk[];
  text: string;
  outcome: Outcome;
}

export interface GameEvent {
  id: string;
  phase: 'onset' | 'post';
  title: string;
  emoji: string;
  description: string;
  conditions?: { timeOfDay?: TimeOfDay[] };
  bypass?: EventBypass;
  /** Makes the event more likely when any listed perk is equipped (e.g. flaky SD cards). */
  weightBoost?: { perks: Perk[]; weight: number };
  choices: EventChoice[];
}

// ── Tiers ────────────────────────────────────────────────────────────────────

export interface RepTier {
  id: string;
  level: number;
  name: string;
  minRep: number;
  badge: string;
  color: string;
  description: string;
  /** Highest gig tier available at this rep level. */
  unlocksGigTier: number;
  perks: {
    energyDiscount: number;
    payoutBonus: number;
    usedDiscount: number;
    credBonus: number;
  };
  perkText: string[];
  breakthrough?: boolean;
}

// ── Balance ──────────────────────────────────────────────────────────────────

export interface Approach {
  id: string;
  label: string;
  description: string;
  energyMult: number;
  quality: number;
  wearMult: number;
  checkBonus: number;
}

export interface RestOption {
  id: string;
  label: string;
  description: string;
  energy: number;
  cost: number;
}

export interface Balance {
  start: { cash: number; energy: number; rep: number; portfolio: number; gear: string[] };
  maxEnergy: number;
  weeklyExpenses: number;
  weeklyRecovery: number;
  idleWeekRecoveryBonus: number;
  burnoutThreshold: number;
  burnoutQualityPenalty: number;
  boardSize: number;
  payoutVariance: number;
  repToCredDivisor: number;
  /** Max street cred that reputation alone can add. */
  repCredCap: number;
  /** Event check difficulty multiplier, indexed by gig tier - 1. */
  difficultyByTier: number[];
  /** Event cash cost/reward multiplier, indexed by gig tier - 1. */
  cashScaleByTier: number[];
  quality: {
    base: number;
    rigWeight: number;
    ratioCap: number;
    variance: number;
    portfolioBonusDivisor: number;
    portfolioBonusCap: number;
  };
  gradeThresholds: { S: number; A: number; B: number; C: number };
  gradeMultipliers: Record<Grade, { payout: number; rep: number; portfolio: number }>;
  check: { base: number; scale: number; min: number; max: number };
  condition: {
    floorFactor: number;
    brokenThreshold: number;
    baseWear: number;
    repairCostFactor: number;
    sellFactor: number;
  };
  usedStartCondition: number;
  postEventChance: number;
  defaultPostEvent: string;
  approaches: Approach[];
  restOptions: RestOption[];
}

// ── Runtime state ────────────────────────────────────────────────────────────

export type Equipped = Partial<Record<Slot, string>>; // slot -> OwnedGear.uid

export interface LogEntry {
  week: number;
  text: string;
  tone: 'good' | 'bad' | 'neutral' | 'milestone';
}

export interface GameState {
  version: number;
  week: number;
  cash: number;
  rep: number;
  energy: number;
  portfolio: number;
  inventory: OwnedGear[];
  equipped: Equipped;
  board: GigOffer[];
  gigsThisWeek: number;
  restsUsed: string[];
  completedGigs: number;
  highestTierLevel: number;
  bestGrade: Grade | null;
  log: LogEntry[];
  uidCounter: number;
  /** Tier id awaiting a promotion popup, if any. */
  pendingPromotion: string | null;
}

export interface RigSnapshot {
  stats: Stats;
  perks: Perk[];
}

/** The fully resolved result of one shoot, applied to state in one action. */
export interface ShootResult {
  offerId: string;
  gigId: string;
  approachId: string;
  quality: number;
  grade: Grade;
  basePayout: number;
  payout: number;
  tip: number;
  cashDelta: number;
  repDelta: number;
  portfolioDelta: number;
  energySpent: number;
  /** Condition lost per equipped item (OwnedGear.uid -> points). */
  wear: Record<string, number>;
  breakdown: { label: string; value: string; tone: 'good' | 'bad' | 'neutral' }[];
  dm: string;
}
