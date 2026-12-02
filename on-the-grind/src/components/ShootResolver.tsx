import { useMemo, useState } from 'react';
import { BALANCE, getClient, getGear, getGig } from '../data';
import { computeRig, conditionFactor, PERK_LABELS, STAT_LABELS } from '../engine/rig';
import {
  baseEnergyCost,
  bypassAvailable,
  checkChance,
  choiceBlocked,
  finalizeShoot,
  pickOnsetEvent,
  pickPostEvent,
  resolveBypass,
  resolveChoice,
  rigCheck,
  scaledCash,
  scaledDifficulty,
  type Resolution,
} from '../engine/shoot';
import type { Approach, EventChoice, GameEvent, GameState, GigOffer, Outcome, ShootResult } from '../types/game';
import { fmtMoney, fmtNum, GradeBadge, Meter, Modal, RiskBadge } from './ui';

type Stage = 'prep' | 'onset' | 'post' | 'wrap';

const STAGES: { id: Stage; label: string }[] = [
  { id: 'prep', label: 'Rig Check' },
  { id: 'onset', label: 'On Set' },
  { id: 'post', label: 'Post & Delivery' },
];

interface Props {
  state: GameState;
  offer: GigOffer;
  onCancel: () => void;
  onComplete: (result: ShootResult) => void;
}

export function ShootResolver({ state, offer, onCancel, onComplete }: Props) {
  const gig = getGig(offer.gigId);
  const client = getClient(gig.clientId);
  // Snapshot the rig once: gear can't change mid-shoot.
  const [rig] = useState(() => computeRig(state));
  const [stage, setStage] = useState<Stage>('prep');
  const [approach, setApproach] = useState<Approach>(
    BALANCE.approaches.find((a) => a.id === 'standard') ?? BALANCE.approaches[0],
  );
  const [onsetEvent] = useState<GameEvent>(() => pickOnsetEvent(gig, rig.perks));
  const [postEvent] = useState<GameEvent>(() => pickPostEvent(gig, rig.perks));
  const [onsetRes, setOnsetRes] = useState<Resolution | null>(null);
  const [postRes, setPostRes] = useState<Resolution | null>(null);
  const [result, setResult] = useState<ShootResult | null>(null);

  const check = useMemo(() => rigCheck(rig, gig), [rig, gig]);
  const resolutions = [onsetRes, postRes].filter(Boolean) as Resolution[];
  const baseEnergy = baseEnergyCost(state, gig, approach);
  const spentEnergy = baseEnergy + resolutions.reduce((s, r) => s + r.energyCost - (r.outcome.energy ?? 0), 0);
  const spentCash = resolutions.reduce((s, r) => s + r.cashCost, 0);
  const energyLeft = state.energy - spentEnergy;
  const cashLeft = state.cash - spentCash;

  const goWrap = () => {
    setResult(finalizeShoot(state, rig, gig, offer, approach, resolutions));
    setStage('wrap');
  };

  return (
    <Modal wide>
      {/* Header */}
      <div className="sticky top-0 z-10 border-b border-ink-700 bg-ink-850/95 px-4 pb-3 pt-4 backdrop-blur sm:px-6">
        <div className="flex items-start justify-between gap-3">
          <div className="min-w-0">
            <div className="label">
              {client.avatar} {client.name} · {gig.location}
            </div>
            <h2 className="truncate text-lg font-extrabold">{gig.title}</h2>
          </div>
          <div className="shrink-0 text-right font-mono text-xs text-muted">
            <div>⚡ {Math.max(0, energyLeft)} left</div>
            <div>{fmtMoney(cashLeft)}</div>
          </div>
        </div>
        <ol className="mt-3 grid grid-cols-3 gap-1.5">
          {STAGES.map((s, i) => {
            const idx = STAGES.findIndex((x) => x.id === stage);
            const active = s.id === stage;
            const done = stage === 'wrap' || i < idx;
            return (
              <li
                key={s.id}
                className={`rounded-lg border px-2 py-1.5 text-center text-[11px] font-semibold ${
                  active
                    ? 'border-steel-400 bg-steel-500/20 text-steel-300'
                    : done
                      ? 'border-emerald-500/40 bg-emerald-500/10 text-emerald-300'
                      : 'border-ink-700 bg-ink-900 text-muted'
                }`}
              >
                {done ? '✓' : i + 1}. {s.label}
              </li>
            );
          })}
        </ol>
      </div>

      <div className="px-4 py-4 sm:px-6 sm:py-5">
        {stage === 'prep' && (
          <PrepStage
            state={state}
            gig={gig}
            rig={rig}
            check={check}
            approach={approach}
            setApproach={setApproach}
            onCancel={onCancel}
            onRoll={() => setStage('onset')}
          />
        )}

        {stage === 'onset' && (
          <EventStage
            key="onset"
            phaseLabel="🎬 Rolling. Then this happens…"
            event={onsetEvent}
            rig={rig}
            gig={gig}
            approach={approach}
            res={onsetRes}
            cashLeft={cashLeft}
            energyLeft={energyLeft}
            onResolve={setOnsetRes}
            nextLabel="That's a wrap → Post"
            onNext={() => setStage('post')}
          />
        )}

        {stage === 'post' && (
          <EventStage
            key="post"
            phaseLabel="🖥️ Post-production & delivery"
            event={postEvent}
            rig={rig}
            gig={gig}
            approach={approach}
            res={postRes}
            cashLeft={cashLeft}
            energyLeft={energyLeft}
            onResolve={setPostRes}
            nextLabel="Deliver to client →"
            onNext={goWrap}
          />
        )}

        {stage === 'wrap' && result && <WrapStage state={state} result={result} onDone={() => onComplete(result)} />}
      </div>
    </Modal>
  );
}

// ── Stage 1: Rig check ───────────────────────────────────────────────────────

function PrepStage({
  state,
  gig,
  rig,
  check,
  approach,
  setApproach,
  onCancel,
  onRoll,
}: {
  state: GameState;
  gig: ReturnType<typeof getGig>;
  rig: ReturnType<typeof computeRig>;
  check: ReturnType<typeof rigCheck>;
  approach: Approach;
  setApproach: (a: Approach) => void;
  onCancel: () => void;
  onRoll: () => void;
}) {
  const energy = baseEnergyCost(state, gig, approach);
  const projected = state.energy - energy;
  const canAfford = energy <= state.energy;
  const flaky = rig.perks.includes('flakyMedia');

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center gap-2">
        <RiskBadge risk={gig.risk} />
        <span className="chip border-ink-600 bg-ink-800 text-slate-300">{gig.timeOfDay === 'night' ? '🌙 Night shoot' : '☀️ Day shoot'}</span>
        <span className="chip border-emerald-500/40 bg-emerald-500/10 text-emerald-300">
          {gig.payout === 0 ? 'Unpaid (exposure)' : `Rate ${fmtMoney(gig.payout)}`}
        </span>
      </div>

      <section>
        <div className="mb-2 flex items-center justify-between">
          <h3 className="font-bold">1. Pre-shoot rig check</h3>
          <span className="font-mono text-xs text-muted">Base quality {check.rigQuality}/100</span>
        </div>
        <div className="space-y-2.5 rounded-xl border border-ink-700 bg-ink-900/60 p-3">
          {check.lines.map((l) => {
            const pass = l.have >= l.need;
            return (
              <div key={l.stat}>
                <div className="mb-1 flex justify-between text-xs">
                  <span className="font-semibold">
                    {pass ? '✅' : l.ratio >= 0.7 ? '⚠️' : '❌'} {l.label}
                  </span>
                  <span className={`font-mono ${pass ? 'text-emerald-300' : 'text-rose-300'}`}>
                    {fmtNum(l.have)} / {l.need}
                  </span>
                </div>
                <Meter value={l.have} max={l.need} tone={pass ? 'good' : l.ratio >= 0.7 ? 'warn' : 'bad'} />
              </div>
            );
          })}
        </div>
        <div className="mt-2 flex flex-wrap gap-1.5">
          {rig.perks.length === 0 && <span className="text-xs text-muted">No special gear perks equipped.</span>}
          {rig.perks.map((p) => (
            <span
              key={p}
              className={`chip ${p === 'flakyMedia' ? 'border-rose-500/40 bg-rose-500/10 text-rose-300' : 'border-steel-600/50 bg-steel-500/10 text-steel-300'}`}
            >
              {PERK_LABELS[p]}
            </span>
          ))}
        </div>
        {flaky && <p className="mt-2 text-xs text-rose-300">Your gas-station SD card is a ticking time bomb. Card failures are 3× more likely.</p>}
      </section>

      <section>
        <h3 className="mb-2 font-bold">Pick your approach</h3>
        <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
          {BALANCE.approaches.map((a) => {
            const e = baseEnergyCost(state, gig, a);
            const selected = a.id === approach.id;
            return (
              <button
                key={a.id}
                onClick={() => setApproach(a)}
                className={`rounded-xl border p-3 text-left transition ${
                  selected ? 'border-steel-400 bg-steel-500/15 ring-1 ring-steel-400/50' : 'border-ink-700 bg-ink-900/60 hover:border-ink-500'
                }`}
              >
                <div className="flex items-center justify-between">
                  <span className="text-sm font-bold">{a.label}</span>
                  <span className="font-mono text-xs text-amber-200">⚡{e}</span>
                </div>
                <p className="mt-1 text-[11px] leading-snug text-muted">{a.description}</p>
                <div className="mt-2 flex flex-wrap gap-1 font-mono text-[10px]">
                  <Delta v={a.quality} suffix=" quality" />
                  {a.checkBonus !== 0 && <Delta v={Math.round(a.checkBonus * 100)} suffix="% saves" />}
                  {a.wearMult !== 1 && (
                    <span className={a.wearMult > 1 ? 'text-rose-300' : 'text-emerald-300'}>×{a.wearMult} wear</span>
                  )}
                </div>
              </button>
            );
          })}
        </div>
        {projected < BALANCE.burnoutThreshold && canAfford && (
          <p className="mt-2 rounded-lg border border-rose-500/30 bg-rose-500/10 p-2 text-xs text-rose-200">
            🥴 You&apos;ll finish this shoot at {projected} energy, which is burnout territory. Expect a -{BALANCE.burnoutQualityPenalty} quality penalty.
          </p>
        )}
        {!canAfford && (
          <p className="mt-2 text-xs text-rose-300">Not enough energy for this approach. Try Run &amp; Gun or rest first.</p>
        )}
      </section>

      <div className="flex flex-col-reverse gap-2 sm:flex-row sm:justify-end">
        <button className="btn-ghost" onClick={onCancel}>
          Back out
        </button>
        <button className="btn-primary" disabled={!canAfford} onClick={onRoll}>
          🔴 Roll camera
        </button>
      </div>
    </div>
  );
}

// ── Stage 2 & 3: Events ──────────────────────────────────────────────────────

function EventStage({
  phaseLabel,
  event,
  rig,
  gig,
  approach,
  res,
  cashLeft,
  energyLeft,
  onResolve,
  nextLabel,
  onNext,
}: {
  phaseLabel: string;
  event: GameEvent;
  rig: ReturnType<typeof computeRig>;
  gig: ReturnType<typeof getGig>;
  approach: Approach;
  res: Resolution | null;
  cashLeft: number;
  energyLeft: number;
  onResolve: (r: Resolution) => void;
  nextLabel: string;
  onNext: () => void;
}) {
  const bypass = bypassAvailable(event, rig.perks);

  return (
    <div className="space-y-4">
      <div className="label">{phaseLabel}</div>
      <div className="rounded-2xl border border-amber-500/30 bg-gradient-to-br from-amber-500/10 to-transparent p-4">
        <div className="flex items-start gap-3">
          <span className="text-3xl leading-none">{event.emoji}</span>
          <div>
            <h3 className="text-lg font-extrabold">{event.title}</h3>
            <p className="mt-1 text-sm leading-relaxed text-slate-300">{event.description}</p>
          </div>
        </div>
      </div>

      {!res && bypass && event.bypass && (
        <div className="rounded-xl border border-emerald-500/40 bg-emerald-500/10 p-4">
          <div className="label mb-1 text-emerald-300">🛡️ Gear save</div>
          <p className="text-sm text-emerald-100">{event.bypass.text}</p>
          <button className="btn-primary mt-3" onClick={() => onResolve(resolveBypass(event))}>
            Nice. Keep rolling
          </button>
        </div>
      )}

      {!res && !bypass && (
        <div className="grid grid-cols-1 gap-2">
          {event.choices.map((c) => (
            <ChoiceButton
              key={c.id}
              choice={c}
              rig={rig}
              gig={gig}
              approach={approach}
              cashLeft={cashLeft}
              energyLeft={energyLeft}
              onPick={() => onResolve(resolveChoice(event, c, rig, gig, approach))}
            />
          ))}
        </div>
      )}

      {res && (
        <div className="animate-rise space-y-3">
          <OutcomeCard res={res} gig={gig} />
          <div className="flex justify-end">
            <button className="btn-primary" onClick={onNext}>
              {nextLabel}
            </button>
          </div>
        </div>
      )}
    </div>
  );
}

function ChoiceButton({
  choice,
  rig,
  gig,
  approach,
  cashLeft,
  energyLeft,
  onPick,
}: {
  choice: EventChoice;
  rig: ReturnType<typeof computeRig>;
  gig: ReturnType<typeof getGig>;
  approach: Approach;
  cashLeft: number;
  energyLeft: number;
  onPick: () => void;
}) {
  const blocked = choiceBlocked(choice, rig, gig, cashLeft, energyLeft);
  const chance = checkChance(rig, gig, choice, approach);
  const pct = chance == null ? 100 : Math.round(chance * 100);
  const tone = pct >= 70 ? 'text-emerald-300' : pct >= 45 ? 'text-amber-300' : 'text-rose-300';

  return (
    <button
      disabled={!!blocked}
      onClick={onPick}
      className="group rounded-xl border border-ink-700 bg-ink-900/60 p-3 text-left transition hover:border-steel-500 hover:bg-ink-800 disabled:cursor-not-allowed disabled:opacity-45 disabled:hover:border-ink-700"
    >
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <div className="text-sm font-bold group-enabled:group-hover:text-steel-300">{choice.label}</div>
          <p className="mt-0.5 text-xs leading-snug text-muted">{choice.description}</p>
        </div>
        <div className={`shrink-0 text-right font-mono text-sm font-extrabold ${chance == null ? 'text-emerald-300' : tone}`}>
          {chance == null ? 'SURE' : `${pct}%`}
        </div>
      </div>
      <div className="mt-2 flex flex-wrap gap-1.5 text-[11px]">
        {choice.check && (
          <span className="chip border-ink-600 bg-ink-800 font-mono text-slate-300">
            {STAT_LABELS[choice.check.stat]} {fmtNum(rig.stats[choice.check.stat])} vs {fmtNum(scaledDifficulty(gig, choice.check.difficulty))}
          </span>
        )}
        {choice.costCash != null && <span className="chip border-rose-500/40 bg-rose-500/10 font-mono text-rose-300">-{fmtMoney(scaledCash(gig, choice.costCash))}</span>}
        {choice.energyCost != null && <span className="chip border-amber-500/40 bg-amber-500/10 font-mono text-amber-300">-{choice.energyCost}⚡</span>}
        {choice.requiresPerk && (
          <span className={`chip ${blocked === 'perk' ? 'border-rose-500/40 bg-rose-500/10 text-rose-300' : 'border-steel-600/50 bg-steel-500/10 text-steel-300'}`}>
            Needs {choice.requiresPerk.map((p) => PERK_LABELS[p]).join(' or ')}
          </span>
        )}
        {blocked === 'cash' && <span className="chip border-rose-500/40 text-rose-300">Can&apos;t afford</span>}
        {blocked === 'energy' && <span className="chip border-rose-500/40 text-rose-300">Too tired</span>}
      </div>
    </button>
  );
}

function OutcomeCard({ res, gig }: { res: Resolution; gig: ReturnType<typeof getGig> }) {
  const o: Outcome = res.outcome;
  const good = res.success;
  return (
    <div className={`rounded-xl border p-4 ${good ? 'border-emerald-500/40 bg-emerald-500/10' : 'border-rose-500/40 bg-rose-500/10'}`}>
      <div className={`label mb-1 ${good ? 'text-emerald-300' : 'text-rose-300'}`}>
        {res.bypassed ? '🛡️ Saved by gear' : good ? '✅ It worked' : '💥 It did not work'}
        {res.chance != null && ` · rolled at ${Math.round(res.chance * 100)}%`}
      </div>
      {res.choiceLabel && <div className="text-xs text-muted">You chose: {res.choiceLabel}</div>}
      <p className="mt-1 text-sm leading-relaxed">{o.text}</p>
      <div className="mt-2 flex flex-wrap gap-2 font-mono text-[11px]">
        {o.quality != null && o.quality !== 0 && <Delta v={o.quality} suffix=" quality" />}
        {o.rep != null && o.rep !== 0 && <Delta v={o.rep} suffix=" rep" />}
        {o.cash != null && o.cash !== 0 && <Delta v={scaledCash(gig, o.cash)} prefix="$" />}
        {res.cashCost > 0 && <Delta v={-res.cashCost} prefix="$" />}
        {o.payoutMult != null && <span className="text-rose-300">×{o.payoutMult} payout</span>}
        {res.energyCost > 0 && <Delta v={-res.energyCost} suffix="⚡" />}
        {o.energy != null && <Delta v={o.energy} suffix="⚡" />}
        {o.wear != null && <span className="text-rose-300">+{o.wear} gear wear</span>}
        {o.portfolio != null && <Delta v={o.portfolio} suffix=" reel" />}
      </div>
    </div>
  );
}

function Delta({ v, prefix = '', suffix = '' }: { v: number; prefix?: string; suffix?: string }) {
  if (v === 0) return <span className="text-muted">±0{suffix}</span>;
  return (
    <span className={v > 0 ? 'text-emerald-300' : 'text-rose-300'}>
      {v > 0 ? '+' : '-'}
      {prefix}
      {Math.abs(v).toLocaleString()}
      {suffix}
    </span>
  );
}

// ── Wrap: delivery & payout ──────────────────────────────────────────────────

function WrapStage({ state, result, onDone }: { state: GameState; result: ShootResult; onDone: () => void }) {
  const gig = getGig(result.gigId);
  const client = getClient(gig.clientId);
  const wornItems = Object.entries(result.wear)
    .map(([uid, w]) => {
      const owned = state.inventory.find((g) => g.uid === uid);
      return owned ? { owned, item: getGear(owned.itemId), w } : null;
    })
    .filter((x): x is NonNullable<typeof x> => !!x && x.w > 0);

  return (
    <div className="space-y-4">
      <div className="flex items-center gap-4">
        <GradeBadge grade={result.grade} size="lg" />
        <div className="min-w-0 flex-1">
          <div className="label">Final cut quality</div>
          <div className="font-mono text-3xl font-black">{result.quality}<span className="text-base text-muted">/100</span></div>
          <Meter value={result.quality} max={100} tone={result.grade === 'F' ? 'bad' : result.grade === 'C' ? 'warn' : 'good'} className="mt-1" />
        </div>
      </div>

      {/* Client DM */}
      <div className="rounded-2xl border border-ink-700 bg-ink-900/70 p-3">
        <div className="mb-2 flex items-center gap-2 text-xs">
          <span className="grid h-7 w-7 place-items-center rounded-full bg-ink-700 text-base">{client.avatar}</span>
          <span className="font-semibold">{client.name}</span>
          <span className="text-muted">{client.handle} · now</span>
        </div>
        <div className="ml-9 inline-block max-w-[90%] rounded-2xl rounded-tl-sm bg-steel-600/30 px-3 py-2 text-sm leading-relaxed text-slate-100">
          {result.dm}
        </div>
      </div>

      <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
        <div className="rounded-xl border border-ink-700 bg-ink-900/60 p-3">
          <div className="label mb-2">Breakdown</div>
          <ul className="space-y-1 text-xs">
            {result.breakdown.map((b, i) => (
              <li key={i} className="flex justify-between gap-2">
                <span className="text-slate-300">{b.label}</span>
                <span className={`font-mono ${b.tone === 'good' ? 'text-emerald-300' : b.tone === 'bad' ? 'text-rose-300' : 'text-slate-200'}`}>{b.value}</span>
              </li>
            ))}
          </ul>
        </div>
        <div className="space-y-3">
          <div className="grid grid-cols-2 gap-2">
            <Tile label="Cash" value={`${result.cashDelta >= 0 ? '+' : ''}${fmtMoney(result.cashDelta)}`} good={result.cashDelta >= 0} />
            <Tile label="Street Rep" value={`${result.repDelta >= 0 ? '+' : ''}${result.repDelta}`} good={result.repDelta >= 0} />
            <Tile label="Viral Reel" value={`+${result.portfolioDelta}`} good />
            <Tile label="Energy" value={`-${result.energySpent}`} good={false} />
          </div>
          {wornItems.length > 0 && (
            <div className="rounded-xl border border-ink-700 bg-ink-900/60 p-3">
              <div className="label mb-1.5">Gear wear</div>
              <ul className="space-y-1 text-xs">
                {wornItems.map(({ owned, item, w }) => {
                  const after = Math.max(0, owned.condition - w);
                  return (
                    <li key={owned.uid} className="flex justify-between gap-2">
                      <span className="truncate text-slate-300">{item.name}</span>
                      <span className={`shrink-0 font-mono ${conditionFactor(after) === 0 ? 'text-rose-300' : 'text-amber-200'}`}>
                        {owned.condition}% → {after}%
                      </span>
                    </li>
                  );
                })}
              </ul>
            </div>
          )}
        </div>
      </div>

      <div className="flex justify-end">
        <button className="btn-primary w-full sm:w-auto" onClick={onDone}>
          Collect & back to the grind
        </button>
      </div>
    </div>
  );
}

function Tile({ label, value, good }: { label: string; value: string; good: boolean }) {
  return (
    <div className="rounded-xl border border-ink-700 bg-ink-900/60 p-2.5">
      <div className="label">{label}</div>
      <div className={`font-mono text-lg font-extrabold ${good ? 'text-emerald-300' : 'text-rose-300'}`}>{value}</div>
    </div>
  );
}
