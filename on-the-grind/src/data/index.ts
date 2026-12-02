import type { Balance, ClientArchetype, GameEvent, GearItem, Gig, RepTier } from '../types/game';
import gearJson from './gear.json';
import gigsJson from './gigs.json';
import eventsJson from './events.json';
import tiersJson from './tiers.json';
import clientsJson from './clients.json';
import balanceJson from './balance.json';

// JSON imports widen string unions to `string`, so we cast through `unknown` once here.
// `validateContent()` below catches broken cross-references at startup in dev.
export const GEAR = gearJson as unknown as GearItem[];
export const GIGS = gigsJson as unknown as Gig[];
export const EVENTS = eventsJson as unknown as GameEvent[];
export const TIERS = (tiersJson as unknown as RepTier[]).slice().sort((a, b) => a.minRep - b.minRep);
export const CLIENTS = clientsJson as unknown as ClientArchetype[];
export const BALANCE = balanceJson as unknown as Balance;

const byId = <T extends { id: string }>(list: T[]) => new Map(list.map((x) => [x.id, x]));

export const GEAR_BY_ID = byId(GEAR);
export const GIG_BY_ID = byId(GIGS);
export const EVENT_BY_ID = byId(EVENTS);
export const CLIENT_BY_ID = byId(CLIENTS);
export const TIER_BY_ID = byId(TIERS);

export function getGear(id: string): GearItem {
  const g = GEAR_BY_ID.get(id);
  if (!g) throw new Error(`Unknown gear id: ${id}`);
  return g;
}
export function getGig(id: string): Gig {
  const g = GIG_BY_ID.get(id);
  if (!g) throw new Error(`Unknown gig id: ${id}`);
  return g;
}
export function getEvent(id: string): GameEvent {
  const e = EVENT_BY_ID.get(id);
  if (!e) throw new Error(`Unknown event id: ${id}`);
  return e;
}
export function getClient(id: string): ClientArchetype {
  const c = CLIENT_BY_ID.get(id);
  if (!c) throw new Error(`Unknown client id: ${id}`);
  return c;
}

/** Returns a list of human-readable problems with the content files (empty = all good). */
export function validateContent(): string[] {
  const problems: string[] = [];
  const dupes = (name: string, list: { id: string }[]) => {
    const seen = new Set<string>();
    for (const x of list) {
      if (seen.has(x.id)) problems.push(`${name}: duplicate id "${x.id}"`);
      seen.add(x.id);
    }
  };
  dupes('gear', GEAR);
  dupes('gigs', GIGS);
  dupes('events', EVENTS);
  dupes('clients', CLIENTS);
  dupes('tiers', TIERS);

  for (const id of BALANCE.start.gear) if (!GEAR_BY_ID.has(id)) problems.push(`balance.start.gear: unknown "${id}"`);
  if (!EVENT_BY_ID.has(BALANCE.defaultPostEvent)) problems.push(`balance.defaultPostEvent: unknown event`);

  for (const gig of GIGS) {
    if (!CLIENT_BY_ID.has(gig.clientId)) problems.push(`gig ${gig.id}: unknown client "${gig.clientId}"`);
    for (const e of gig.events) {
      const ev = EVENT_BY_ID.get(e);
      if (!ev) problems.push(`gig ${gig.id}: unknown event "${e}"`);
      else if (ev.phase !== 'onset') problems.push(`gig ${gig.id}: "${e}" is not an onset event`);
    }
    for (const e of gig.postEvents) {
      const ev = EVENT_BY_ID.get(e);
      if (!ev) problems.push(`gig ${gig.id}: unknown post event "${e}"`);
      else if (ev.phase !== 'post') problems.push(`gig ${gig.id}: "${e}" is not a post event`);
    }
  }
  for (const ev of EVENTS) {
    if (ev.choices.length === 0) problems.push(`event ${ev.id}: no choices`);
    // At least one choice must be usable with zero perks and zero cash, so the player is never stuck.
    if (!ev.choices.some((c) => !c.requiresPerk && !c.costCash))
      problems.push(`event ${ev.id}: needs at least one free, perk-less choice`);
    for (const c of ev.choices) if (c.check && !c.failure) problems.push(`event ${ev.id}/${c.id}: check without failure outcome`);
  }
  return problems;
}
