import { BALANCE } from '../data';
import { getNextTier, getTier } from '../engine/rig';
import type { GameState } from '../types/game';
import { fmtMoney, Meter } from './ui';

export function StatusBar({ state }: { state: GameState }) {
  const tier = getTier(state.rep);
  const next = getNextTier(state.rep);
  const repProgress = next ? (state.rep - tier.minRep) / (next.minRep - tier.minRep) : 1;
  const burnout = state.energy < BALANCE.burnoutThreshold;
  const energyTone = burnout ? 'bad' : state.energy < 45 ? 'warn' : 'good';

  return (
    <header className="sticky top-0 z-30 border-b border-ink-700/70 bg-ink-950/85 backdrop-blur-md">
      <div className="mx-auto max-w-6xl px-3 py-2.5 sm:px-5">
        <div className="flex items-center justify-between gap-3">
          <div className="flex min-w-0 items-center gap-2">
            <span className="grid h-8 w-8 shrink-0 place-items-center rounded-lg bg-steel-500/15 text-lg ring-1 ring-steel-500/30">🎥</span>
            <div className="min-w-0 leading-tight">
              <div className="truncate text-sm font-extrabold tracking-tight">
                ON THE GRIND<span className="text-steel-400">: Director&apos;s Cut</span>
              </div>
              <div className="font-mono text-[11px] text-muted">WEEK {state.week}</div>
            </div>
          </div>
          <span
            className="chip shrink-0 border-current/40 bg-ink-800 py-1 text-xs"
            style={{ color: tier.color, borderColor: `${tier.color}66` }}
            title={tier.description}
          >
            {tier.badge} <span className="max-w-[8.5rem] truncate sm:max-w-none">{tier.name}</span>
          </span>
        </div>

        <div className="mt-2.5 grid grid-cols-2 gap-x-4 gap-y-2 sm:grid-cols-4">
          <Stat label="Cash" value={fmtMoney(state.cash)} valueClass={state.cash < 0 ? 'text-rose-300' : 'text-emerald-300'} />
          <div>
            <div className="flex items-baseline justify-between">
              <span className="label">Street Rep</span>
              <span className="font-mono text-sm font-bold">
                {state.rep}
                {next && <span className="text-[11px] font-medium text-muted"> / {next.minRep}</span>}
              </span>
            </div>
            <Meter value={repProgress} max={1} className="mt-1" />
          </div>
          <div>
            <div className="flex items-baseline justify-between">
              <span className="label">{burnout ? '🥴 Burnout' : 'Energy'}</span>
              <span className={`font-mono text-sm font-bold ${burnout ? 'text-rose-300' : ''}`}>
                {state.energy}
                <span className="text-[11px] font-medium text-muted">/{BALANCE.maxEnergy}</span>
              </span>
            </div>
            <Meter value={state.energy} max={BALANCE.maxEnergy} tone={energyTone} className="mt-1" />
          </div>
          <Stat label="Viral Reel" value={`${state.portfolio} pts`} valueClass="text-violet-300" />
        </div>
      </div>
    </header>
  );
}

function Stat({ label, value, valueClass = '' }: { label: string; value: string; valueClass?: string }) {
  return (
    <div className="flex items-baseline justify-between sm:block">
      <div className="label">{label}</div>
      <div className={`font-mono text-sm font-bold sm:text-base ${valueClass}`}>{value}</div>
    </div>
  );
}
