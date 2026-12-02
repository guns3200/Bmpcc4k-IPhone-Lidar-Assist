import { useState } from 'react';
import { TIERS } from '../data';
import { getTier } from '../engine/rig';
import type { Action } from '../engine/state';
import type { GameState } from '../types/game';
import { fmtMoney, GradeBadge, SectionTitle } from './ui';

const TONE: Record<string, string> = {
  good: 'border-l-emerald-400',
  bad: 'border-l-rose-400',
  neutral: 'border-l-ink-500',
  milestone: 'border-l-violet-400',
};

export function CareerPanel({ state, dispatch }: { state: GameState; dispatch: (a: Action) => void }) {
  const [confirming, setConfirming] = useState(false);
  const current = getTier(state.rep);

  return (
    <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1fr)_minmax(0,1fr)]">
      <section className="min-w-0 space-y-4">
        <SectionTitle>🏆 Career Ladder</SectionTitle>
        <ol className="space-y-2.5">
          {TIERS.map((t) => {
            const reached = state.rep >= t.minRep;
            const isCurrent = t.id === current.id;
            return (
              <li
                key={t.id}
                className={`card card-pad transition ${isCurrent ? 'ring-1' : ''} ${reached ? '' : 'opacity-60'}`}
                style={isCurrent ? { boxShadow: `0 0 0 1px ${t.color}88` } : undefined}
              >
                <div className="flex items-center justify-between gap-3">
                  <div className="flex items-center gap-2">
                    <span className="text-2xl">{t.badge}</span>
                    <div>
                      <div className="font-bold" style={{ color: reached ? t.color : undefined }}>
                        {t.name}
                      </div>
                      <div className="font-mono text-[11px] text-muted">{t.minRep}+ rep</div>
                    </div>
                  </div>
                  {isCurrent ? (
                    <span className="chip border-steel-400/50 bg-steel-500/15 text-steel-200">YOU ARE HERE</span>
                  ) : reached ? (
                    <span className="chip border-emerald-500/40 bg-emerald-500/10 text-emerald-300">✓</span>
                  ) : (
                    <span className="chip border-ink-600 text-muted">🔒 {t.minRep - state.rep} to go</span>
                  )}
                </div>
                <p className="mt-2 text-sm text-slate-300">{t.description}</p>
                <ul className="mt-2 space-y-0.5 text-xs text-muted">
                  {t.perkText.map((p) => (
                    <li key={p}>• {p}</li>
                  ))}
                </ul>
              </li>
            );
          })}
        </ol>
      </section>

      <section className="min-w-0 space-y-4">
        <SectionTitle>📊 Career Stats</SectionTitle>
        <div className="card card-pad grid grid-cols-2 gap-3 sm:grid-cols-4">
          <Mini label="Weeks" value={`${state.week}`} />
          <Mini label="Shoots wrapped" value={`${state.completedGigs}`} />
          <Mini label="Gear owned" value={`${state.inventory.length}`} />
          <div>
            <div className="label">Best grade</div>
            <div className="mt-1">{state.bestGrade ? <GradeBadge grade={state.bestGrade} size="sm" /> : <span className="text-muted">-</span>}</div>
          </div>
        </div>

        <div className="card card-pad">
          <div className="label mb-2">Career log</div>
          <ul className="scrollbar-thin max-h-[420px] space-y-1.5 overflow-y-auto pr-1">
            {state.log.map((e, i) => (
              <li key={i} className={`rounded-r-lg border-l-2 bg-ink-900/50 px-3 py-1.5 text-sm ${TONE[e.tone]}`}>
                <span className="mr-2 font-mono text-[11px] text-muted">W{e.week}</span>
                {e.text}
              </li>
            ))}
          </ul>
        </div>

        <div className="card card-pad">
          <div className="label mb-1">Danger zone</div>
          <p className="mb-3 text-sm text-muted">
            Progress auto-saves to this browser. Starting over wipes your {fmtMoney(state.cash)}, {state.rep} rep and every piece of gear.
          </p>
          {confirming ? (
            <div className="flex flex-wrap gap-2">
              <button
                className="btn-danger"
                onClick={() => {
                  dispatch({ type: 'NEW_GAME' });
                  setConfirming(false);
                }}
              >
                Yes, sell everything and start over
              </button>
              <button className="btn-ghost" onClick={() => setConfirming(false)}>
                Cancel
              </button>
            </div>
          ) : (
            <button className="btn-danger" onClick={() => setConfirming(true)}>
              New Career / Reset
            </button>
          )}
        </div>
      </section>
    </div>
  );
}

function Mini({ label, value }: { label: string; value: string }) {
  return (
    <div>
      <div className="label">{label}</div>
      <div className="mt-1 font-mono text-xl font-extrabold">{value}</div>
    </div>
  );
}
