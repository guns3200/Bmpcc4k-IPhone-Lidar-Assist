import { BALANCE } from '../data';
import type { Action } from '../engine/state';
import type { GameState } from '../types/game';
import { fmtMoney } from './ui';

export function WeekPanel({ state, dispatch }: { state: GameState; dispatch: (a: Action) => void }) {
  const idle = state.gigsThisWeek === 0;
  const recovery = BALANCE.weeklyRecovery + (idle ? BALANCE.idleWeekRecoveryBonus : 0);
  return (
    <aside className="card card-pad">
      <h3 className="mb-1 font-bold">🛋️ Recover & Reset</h3>
      <p className="mb-3 text-xs text-muted">Each recovery option can be used once per week. Burnout below {BALANCE.burnoutThreshold} energy tanks shoot quality.</p>
      <div className="grid grid-cols-1 gap-2">
        {BALANCE.restOptions.map((opt) => {
          const used = state.restsUsed.includes(opt.id);
          const full = state.energy >= BALANCE.maxEnergy;
          return (
            <button
              key={opt.id}
              className="group flex items-center justify-between gap-3 rounded-xl border border-ink-700 bg-ink-900/60 px-3 py-2 text-left transition hover:border-steel-600 disabled:opacity-40 disabled:hover:border-ink-700"
              disabled={used || full || opt.cost > state.cash}
              onClick={() => dispatch({ type: 'REST', optionId: opt.id })}
              title={opt.description}
            >
              <div className="min-w-0">
                <div className="truncate text-sm font-semibold">{opt.label}</div>
                <div className="truncate text-[11px] text-muted">{used ? 'Used this week' : opt.description}</div>
              </div>
              <div className="shrink-0 text-right font-mono text-xs">
                <div className="text-emerald-300">+{opt.energy}⚡</div>
                <div className="text-muted">{opt.cost ? fmtMoney(opt.cost) : 'free'}</div>
              </div>
            </button>
          );
        })}
      </div>
      <div className="mt-4 rounded-xl border border-ink-700 bg-ink-900/60 p-3 text-xs text-muted">
        <div className="flex justify-between">
          <span>Rent & bills</span>
          <span className="font-mono text-rose-300">-{fmtMoney(BALANCE.weeklyExpenses)}</span>
        </div>
        <div className="flex justify-between">
          <span>Weekend recovery{idle ? ' (rest week bonus)' : ''}</span>
          <span className="font-mono text-emerald-300">+{recovery}⚡</span>
        </div>
      </div>
      <button className="btn-primary mt-3 w-full" onClick={() => dispatch({ type: 'END_WEEK' })}>
        End Week {state.week} →
      </button>
    </aside>
  );
}
