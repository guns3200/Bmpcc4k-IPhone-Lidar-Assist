import { BALANCE, GEAR_BY_ID, getGear, getGig, GIGS } from '../data';
import type { GameState, GigOffer, Grade, LogEntry, OwnedGear, ShootResult, Slot } from '../types/game';
import { getTier, itemOf, repairCost, sellValue, usedPrice } from './rig';
import { clamp, rand, weightedPick } from './random';

export const SAVE_KEY = 'otg-directors-cut-save';
export const SAVE_VERSION = 1;
const MAX_LOG = 80;

const GRADE_ORDER: Grade[] = ['F', 'C', 'B', 'A', 'S'];

// ── Board ────────────────────────────────────────────────────────────────────

export function generateBoard(rep: number, week: number): GigOffer[] {
  const maxTier = getTier(rep).unlocksGigTier;
  const candidates = GIGS.filter((g) => g.tier <= maxTier).map((g) => ({
    item: g,
    weight: g.tier === maxTier ? 3 : g.tier === maxTier - 1 ? 1.5 : 0.6,
  }));
  const board: GigOffer[] = [];
  const size = Math.min(BALANCE.boardSize, candidates.length);
  while (board.length < size) {
    const gig = weightedPick(candidates);
    candidates.splice(candidates.findIndex((c) => c.item.id === gig.id), 1);
    const swing = 1 + (rand() * 2 - 1) * BALANCE.payoutVariance;
    board.push({
      offerId: `w${week}-${gig.id}`,
      gigId: gig.id,
      payout: Math.round((gig.payout * swing) / 10) * 10,
    });
  }
  return board.sort((a, b) => getGig(a.gigId).tier - getGig(b.gigId).tier || a.payout - b.payout);
}

// ── New game ─────────────────────────────────────────────────────────────────

export function newGame(): GameState {
  const inventory: OwnedGear[] = BALANCE.start.gear.map((id, i) => ({ uid: `g${i + 1}`, itemId: id, condition: 80 + i * 5 }));
  const equipped: Partial<Record<Slot, string>> = {};
  for (const g of inventory) equipped[getGear(g.itemId).slot] = g.uid;
  return {
    version: SAVE_VERSION,
    week: 1,
    cash: BALANCE.start.cash,
    rep: BALANCE.start.rep,
    energy: BALANCE.start.energy,
    portfolio: BALANCE.start.portfolio,
    inventory,
    equipped,
    board: generateBoard(BALANCE.start.rep, 1),
    gigsThisWeek: 0,
    restsUsed: [],
    completedGigs: 0,
    highestTierLevel: getTier(BALANCE.start.rep).level,
    bestGrade: null,
    log: [
      {
        week: 1,
        text: "Week 1. $150 in the account, a battered DSLR and a dream. Rent is due every week. Let's get it.",
        tone: 'milestone',
      },
    ],
    uidCounter: inventory.length + 1,
    pendingPromotion: null,
  };
}

// ── Persistence ──────────────────────────────────────────────────────────────

export function loadGame(): GameState {
  try {
    const raw = localStorage.getItem(SAVE_KEY);
    if (!raw) return newGame();
    const s = JSON.parse(raw) as GameState;
    if (s.version !== SAVE_VERSION) return newGame();
    // Drop gear or gigs that no longer exist in the content files.
    s.inventory = s.inventory.filter((g) => GEAR_BY_ID.has(g.itemId));
    const uids = new Set(s.inventory.map((g) => g.uid));
    for (const [slot, uid] of Object.entries(s.equipped)) if (!uid || !uids.has(uid)) delete s.equipped[slot as Slot];
    s.board = s.board.filter((o) => GIGS.some((g) => g.id === o.gigId));
    s.pendingPromotion ??= null;
    return s;
  } catch {
    return newGame();
  }
}

export function saveGame(state: GameState): void {
  try {
    localStorage.setItem(SAVE_KEY, JSON.stringify(state));
  } catch {
    /* storage unavailable (private mode etc.): play continues without saving */
  }
}

// ── Actions ──────────────────────────────────────────────────────────────────

export type Action =
  | { type: 'NEW_GAME' }
  | { type: 'EQUIP'; uid: string }
  | { type: 'UNEQUIP'; slot: Slot }
  | { type: 'BUY'; itemId: string; used: boolean }
  | { type: 'SELL'; uid: string }
  | { type: 'REPAIR'; uid: string }
  | { type: 'REST'; optionId: string }
  | { type: 'COMPLETE_SHOOT'; result: ShootResult }
  | { type: 'END_WEEK' }
  | { type: 'DISMISS_PROMOTION' };

const log = (s: GameState, text: string, tone: LogEntry['tone'] = 'neutral'): LogEntry[] =>
  [{ week: s.week, text, tone }, ...s.log].slice(0, MAX_LOG);

const money = (n: number) => `$${Math.round(n).toLocaleString()}`;

export function reducer(state: GameState, action: Action): GameState {
  switch (action.type) {
    case 'NEW_GAME':
      return newGame();

    case 'EQUIP': {
      const owned = state.inventory.find((g) => g.uid === action.uid);
      if (!owned) return state;
      return { ...state, equipped: { ...state.equipped, [itemOf(owned).slot]: owned.uid } };
    }

    case 'UNEQUIP': {
      const equipped = { ...state.equipped };
      delete equipped[action.slot];
      return { ...state, equipped };
    }

    case 'BUY': {
      const item = getGear(action.itemId);
      const price = action.used ? usedPrice(item, state.rep) : item.cost;
      if (price == null || price > state.cash || item.starter) return state;
      const uid = `g${state.uidCounter}`;
      const owned: OwnedGear = {
        uid,
        itemId: item.id,
        condition: action.used ? item.usedCondition ?? BALANCE.usedStartCondition : 100,
      };
      // Auto-equip when the slot is empty or the new item ranks higher than what's mounted.
      const currentUid = state.equipped[item.slot];
      const current = currentUid ? state.inventory.find((g) => g.uid === currentUid) : undefined;
      const autoEquip = !current || item.rank > itemOf(current).rank;
      return {
        ...state,
        cash: state.cash - price,
        uidCounter: state.uidCounter + 1,
        inventory: [...state.inventory, owned],
        equipped: autoEquip ? { ...state.equipped, [item.slot]: uid } : state.equipped,
        log: log(state, `Bought ${action.used ? 'used ' : ''}${item.name} for ${money(price)}.`, 'neutral'),
      };
    }

    case 'SELL': {
      const owned = state.inventory.find((g) => g.uid === action.uid);
      if (!owned) return state;
      const item = itemOf(owned);
      const value = sellValue(owned);
      const equipped = { ...state.equipped };
      if (equipped[item.slot] === owned.uid) delete equipped[item.slot];
      return {
        ...state,
        cash: state.cash + value,
        inventory: state.inventory.filter((g) => g.uid !== owned.uid),
        equipped,
        log: log(state, `Pawned ${item.name} for ${money(value)}.`),
      };
    }

    case 'REPAIR': {
      const owned = state.inventory.find((g) => g.uid === action.uid);
      if (!owned) return state;
      const cost = repairCost(owned);
      if (cost > state.cash || owned.condition >= 100) return state;
      return {
        ...state,
        cash: state.cash - cost,
        inventory: state.inventory.map((g) => (g.uid === owned.uid ? { ...g, condition: 100 } : g)),
        log: log(state, `Repaired ${itemOf(owned).name} for ${money(cost)}.`),
      };
    }

    case 'REST': {
      const opt = BALANCE.restOptions.find((o) => o.id === action.optionId);
      if (!opt || state.restsUsed.includes(opt.id) || opt.cost > state.cash) return state;
      return {
        ...state,
        cash: state.cash - opt.cost,
        energy: clamp(state.energy + opt.energy, 0, BALANCE.maxEnergy),
        restsUsed: [...state.restsUsed, opt.id],
      };
    }

    case 'COMPLETE_SHOOT': {
      const r = action.result;
      const gig = getGig(r.gigId);
      const rep = Math.max(0, state.rep + r.repDelta);
      const tier = getTier(rep);
      let next: GameState = {
        ...state,
        cash: state.cash + r.cashDelta,
        rep,
        energy: clamp(state.energy - r.energySpent, 0, BALANCE.maxEnergy),
        portfolio: state.portfolio + r.portfolioDelta,
        inventory: state.inventory.map((g) =>
          r.wear[g.uid] != null ? { ...g, condition: clamp(g.condition - r.wear[g.uid], 0, 100) } : g,
        ),
        board: state.board.filter((o) => o.offerId !== r.offerId),
        gigsThisWeek: state.gigsThisWeek + 1,
        completedGigs: state.completedGigs + 1,
        bestGrade:
          !state.bestGrade || GRADE_ORDER.indexOf(r.grade) > GRADE_ORDER.indexOf(state.bestGrade) ? r.grade : state.bestGrade,
      };
      next.log = log(
        state,
        `${gig.breakthrough ? '⭐ ' : ''}Wrapped "${gig.title}": grade ${r.grade}, ${r.cashDelta >= 0 ? '+' : '-'}${money(Math.abs(r.cashDelta))}, ${r.repDelta >= 0 ? '+' : ''}${r.repDelta} rep.`,
        r.grade === 'S' || r.grade === 'A' ? 'good' : r.grade === 'F' ? 'bad' : 'neutral',
      );
      if (tier.level > state.highestTierLevel) {
        next = {
          ...next,
          highestTierLevel: tier.level,
          pendingPromotion: tier.id,
          log: [{ week: state.week, text: `${tier.badge} PROMOTED: ${tier.name}!`, tone: 'milestone' as const }, ...next.log].slice(0, MAX_LOG),
        };
      }
      return next;
    }

    case 'END_WEEK': {
      const recovery = BALANCE.weeklyRecovery + (state.gigsThisWeek === 0 ? BALANCE.idleWeekRecoveryBonus : 0);
      const week = state.week + 1;
      const cash = state.cash - BALANCE.weeklyExpenses;
      let entries = log(
        state,
        `End of week ${state.week}: rent & bills -${money(BALANCE.weeklyExpenses)}, recovered +${recovery} energy.`,
      );
      if (cash < 0) entries = [{ week, text: 'Account is in the red. Rent check bounced. Find paid work, fast.', tone: 'bad' as const }, ...entries];
      return {
        ...state,
        week,
        cash,
        energy: clamp(state.energy + recovery, 0, BALANCE.maxEnergy),
        board: generateBoard(state.rep, week),
        gigsThisWeek: 0,
        restsUsed: [],
        log: entries.slice(0, MAX_LOG),
      };
    }

    case 'DISMISS_PROMOTION':
      return { ...state, pendingPromotion: null };
  }
}
