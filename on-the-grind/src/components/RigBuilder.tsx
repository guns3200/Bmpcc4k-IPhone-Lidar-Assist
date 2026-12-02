import { useState } from 'react';
import { BALANCE, GEAR } from '../data';
import {
  computeRig,
  conditionFactor,
  getTier,
  isBroken,
  itemOf,
  PERK_LABELS,
  repairCost,
  sellValue,
  SLOTS,
  STAT_KEYS,
  STAT_LABELS,
  STAT_SHORT,
  usedPrice,
} from '../engine/rig';
import type { Action } from '../engine/state';
import type { GameState, GearItem, OwnedGear, Slot } from '../types/game';
import { fmtMoney, fmtNum, Meter, SectionTitle } from './ui';

type Dispatch = (a: Action) => void;

export function RigBuilder({ state, dispatch }: { state: GameState; dispatch: Dispatch }) {
  const [filter, setFilter] = useState<Slot | 'all'>('all');
  const rig = computeRig(state);
  const equippedUids = new Set(Object.values(state.equipped));
  const spare = state.inventory.filter((g) => !equippedUids.has(g.uid));
  const groups = [...new Set(SLOTS.map((s) => s.group))];
  const statMax = 60;

  const shopItems = GEAR.filter((g) => !g.starter && (filter === 'all' || g.slot === filter)).sort(
    (a, b) => SLOTS.findIndex((s) => s.slot === a.slot) - SLOTS.findIndex((s) => s.slot === b.slot) || a.rank - b.rank,
  );

  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.15fr)]">
      {/* ── Left: Rig ── */}
      <section className="min-w-0 space-y-4">
        <SectionTitle>🎛️ Your Rig</SectionTitle>

        <div className="card card-pad">
          <div className="label mb-3">Combined live stats</div>
          <div className="space-y-2.5">
            {STAT_KEYS.map((k) => (
              <div key={k}>
                <div className="mb-1 flex justify-between text-xs">
                  <span className="font-semibold">{STAT_LABELS[k]}</span>
                  <span className="font-mono text-steel-300">{fmtNum(rig.stats[k])}</span>
                </div>
                <Meter value={rig.stats[k]} max={statMax} />
              </div>
            ))}
          </div>
          <p className="mt-3 text-[11px] text-muted">
            Street Cred = gear {fmtNum(rig.gearStats.streetCred)} + rep {rig.repCred} + {getTier(state.rep).name} bonus {rig.tierCred}. Worn gear
            contributes less; gear at {BALANCE.condition.brokenThreshold}% or below is busted.
          </p>
          <div className="mt-3 flex flex-wrap gap-1.5">
            {rig.perks.map((p) => (
              <span
                key={p}
                className={`chip ${p === 'flakyMedia' ? 'border-rose-500/40 bg-rose-500/10 text-rose-300' : 'border-steel-600/50 bg-steel-500/10 text-steel-300'}`}
              >
                {PERK_LABELS[p]}
              </span>
            ))}
          </div>
        </div>

        {groups.map((group) => (
          <div key={group} className="card card-pad">
            <div className="label mb-2">{group}</div>
            <div className="divide-y divide-ink-700/70">
              {SLOTS.filter((s) => s.group === group).map(({ slot, label }) => {
                const uid = state.equipped[slot];
                const owned = uid ? state.inventory.find((g) => g.uid === uid) : undefined;
                return (
                  <div key={slot} className="py-2.5 first:pt-0 last:pb-0">
                    <div className="flex items-start justify-between gap-3">
                      <div className="min-w-0">
                        <div className="text-[11px] font-semibold uppercase tracking-wider text-steel-400">{label}</div>
                        {owned ? (
                          <OwnedLine owned={owned} />
                        ) : (
                          <div className="text-sm italic text-muted">Empty slot</div>
                        )}
                      </div>
                      {owned && (
                        <div className="flex shrink-0 gap-1.5">
                          <RepairButton owned={owned} cash={state.cash} dispatch={dispatch} />
                          <button className="btn-ghost btn-sm" onClick={() => dispatch({ type: 'UNEQUIP', slot })}>
                            Unmount
                          </button>
                        </div>
                      )}
                    </div>
                  </div>
                );
              })}
            </div>
          </div>
        ))}

        <div className="card card-pad">
          <div className="label mb-2">Gear bag ({spare.length})</div>
          {spare.length === 0 && <p className="text-sm text-muted">Nothing spare. Everything you own is on the rig.</p>}
          <div className="divide-y divide-ink-700/70">
            {spare.map((owned) => (
              <div key={owned.uid} className="flex flex-wrap items-start justify-between gap-2 py-2.5 first:pt-0 last:pb-0">
                <div className="min-w-0 flex-1">
                  <OwnedLine owned={owned} />
                </div>
                <div className="flex shrink-0 flex-wrap gap-1.5">
                  <button className="btn-ghost btn-sm" onClick={() => dispatch({ type: 'EQUIP', uid: owned.uid })}>
                    Mount
                  </button>
                  <RepairButton owned={owned} cash={state.cash} dispatch={dispatch} />
                  <button className="btn-danger btn-sm" onClick={() => dispatch({ type: 'SELL', uid: owned.uid })}>
                    Pawn {fmtMoney(sellValue(owned))}
                  </button>
                </div>
              </div>
            ))}
          </div>
        </div>
      </section>

      {/* ── Right: Store ── */}
      <section className="min-w-0">
        <SectionTitle right={<span className="font-mono text-sm text-emerald-300">{fmtMoney(state.cash)}</span>}>
          🏪 Camera Store &amp; Pawn Shop
        </SectionTitle>
        <div className="scrollbar-thin -mx-1 mb-3 flex gap-1.5 overflow-x-auto px-1 pb-1">
          {(['all', ...SLOTS.map((s) => s.slot)] as const).map((s) => (
            <button
              key={s}
              onClick={() => setFilter(s)}
              className={`shrink-0 rounded-full border px-3 py-1 text-xs font-semibold capitalize transition ${
                filter === s ? 'border-steel-400 bg-steel-500/20 text-steel-200' : 'border-ink-600 bg-ink-850 text-muted hover:text-slate-200'
              }`}
            >
              {s}
            </button>
          ))}
        </div>
        <div className="grid grid-cols-1 gap-3">
          {shopItems.map((item) => (
            <ShopItem key={item.id} item={item} state={state} dispatch={dispatch} />
          ))}
        </div>
      </section>
    </div>
  );
}

function OwnedLine({ owned }: { owned: OwnedGear }) {
  const item = itemOf(owned);
  const broken = isBroken(owned);
  const tone = broken ? 'bad' : owned.condition < 40 ? 'warn' : 'good';
  return (
    <div className="min-w-0">
      <div className="truncate text-sm font-semibold">{item.name}</div>
      <div className="mt-1 flex items-center gap-2">
        <Meter value={owned.condition} max={100} tone={tone} className="max-w-[120px]" />
        <span className={`font-mono text-[11px] ${broken ? 'text-rose-300' : 'text-muted'}`}>
          {broken ? 'BUSTED' : `${owned.condition}%`} · ×{conditionFactor(owned.condition).toFixed(2)}
        </span>
      </div>
      <div className="mt-1 flex flex-wrap gap-1">
        {STAT_KEYS.filter((k) => item.stats[k]).map((k) => (
          <span key={k} className="font-mono text-[10px] text-steel-300">
            {STAT_SHORT[k]}+{item.stats[k]}
          </span>
        ))}
      </div>
    </div>
  );
}

function RepairButton({ owned, cash, dispatch }: { owned: OwnedGear; cash: number; dispatch: Dispatch }) {
  if (owned.condition >= 100) return null;
  const cost = repairCost(owned);
  return (
    <button className="btn-ghost btn-sm" disabled={cost > cash} onClick={() => dispatch({ type: 'REPAIR', uid: owned.uid })}>
      🔧 {fmtMoney(cost)}
    </button>
  );
}

function ShopItem({ item, state, dispatch }: { item: GearItem; state: GameState; dispatch: Dispatch }) {
  const used = usedPrice(item, state.rep);
  const currentUid = state.equipped[item.slot];
  const current = currentUid ? state.inventory.find((g) => g.uid === currentUid) : undefined;
  const currentItem = current ? itemOf(current) : undefined;
  const ownedCount = state.inventory.filter((g) => g.itemId === item.id).length;

  return (
    <article className="card card-pad">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <div className="flex flex-wrap items-center gap-1.5">
            <span className="chip border-ink-600 bg-ink-800 capitalize text-muted">{item.slot}</span>
            {ownedCount > 0 && <span className="chip border-emerald-500/40 bg-emerald-500/10 text-emerald-300">Owned ×{ownedCount}</span>}
            {item.perks.map((p) => (
              <span key={p} className="chip border-steel-600/50 bg-steel-500/10 text-steel-300">
                {PERK_LABELS[p]}
              </span>
            ))}
          </div>
          <h3 className="mt-1.5 font-bold leading-snug">{item.name}</h3>
        </div>
      </div>
      <p className="mt-1 text-sm leading-relaxed text-slate-300">{item.description}</p>
      {item.flavor && <p className="mt-1 text-xs italic text-muted">“{item.flavor}”</p>}
      <div className="mt-2 flex flex-wrap gap-1.5">
        {STAT_KEYS.filter((k) => item.stats[k] || currentItem?.stats[k]).map((k) => {
          const v = item.stats[k] ?? 0;
          const diff = v - (currentItem?.stats[k] ?? 0);
          return (
            <span key={k} className="chip border-ink-600 bg-ink-900 font-mono text-slate-200" title={STAT_LABELS[k]}>
              {STAT_SHORT[k]} {v}
              {diff !== 0 && <span className={diff > 0 ? 'text-emerald-300' : 'text-rose-300'}>({diff > 0 ? '+' : ''}{diff})</span>}
            </span>
          );
        })}
      </div>
      <div className="mt-3 flex flex-wrap gap-2">
        <button className="btn-primary btn-sm" disabled={item.cost > state.cash} onClick={() => dispatch({ type: 'BUY', itemId: item.id, used: false })}>
          Buy new · {fmtMoney(item.cost)}
        </button>
        {used != null && (
          <button className="btn-ghost btn-sm" disabled={used > state.cash} onClick={() => dispatch({ type: 'BUY', itemId: item.id, used: true })}>
            Pawn shop · {fmtMoney(used)}{' '}
            <span className="text-muted">({item.usedCondition ?? BALANCE.usedStartCondition}% cond.)</span>
          </button>
        )}
      </div>
    </article>
  );
}
