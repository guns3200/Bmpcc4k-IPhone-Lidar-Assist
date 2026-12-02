import { useEffect, useReducer, useState } from 'react';
import { CareerPanel } from './components/CareerPanel';
import { GigBoard } from './components/GigBoard';
import { RigBuilder } from './components/RigBuilder';
import { ShootResolver } from './components/ShootResolver';
import { StatusBar } from './components/StatusBar';
import { Modal } from './components/ui';
import { WeekPanel } from './components/WeekPanel';
import { TIER_BY_ID } from './data';
import { loadGame, reducer, saveGame } from './engine/state';
import type { GigOffer } from './types/game';

type Tab = 'board' | 'rig' | 'career';

const TABS: { id: Tab; label: string; icon: string }[] = [
  { id: 'board', label: 'Gig Board', icon: '📋' },
  { id: 'rig', label: 'Rig & Store', icon: '🎛️' },
  { id: 'career', label: 'Career', icon: '🏆' },
];

export default function App() {
  const [state, dispatch] = useReducer(reducer, undefined, loadGame);
  const [tab, setTab] = useState<Tab>('board');
  const [activeOffer, setActiveOffer] = useState<GigOffer | null>(null);

  useEffect(() => saveGame(state), [state]);

  const promotion = state.pendingPromotion ? TIER_BY_ID.get(state.pendingPromotion) : undefined;

  return (
    <div className="min-h-dvh pb-24 sm:pb-10">
      <StatusBar state={state} />

      {/* Desktop tabs */}
      <nav className="mx-auto hidden max-w-6xl gap-2 px-5 pt-4 sm:flex">
        {TABS.map((t) => (
          <button
            key={t.id}
            onClick={() => setTab(t.id)}
            className={`rounded-xl px-4 py-2 text-sm font-semibold transition ${
              tab === t.id ? 'bg-steel-500/20 text-steel-200 ring-1 ring-steel-400/50' : 'text-muted hover:bg-ink-800 hover:text-slate-200'
            }`}
          >
            {t.icon} {t.label}
          </button>
        ))}
      </nav>

      <main className="mx-auto max-w-6xl px-3 pt-4 sm:px-5">
        {tab === 'board' && (
          <div className="grid grid-cols-1 gap-5 lg:grid-cols-[minmax(0,1fr)_300px]">
            <div className="min-w-0">
              <GigBoard state={state} onStart={setActiveOffer} />
            </div>
            <div className="lg:pt-10">
              <WeekPanel state={state} dispatch={dispatch} />
            </div>
          </div>
        )}
        {tab === 'rig' && <RigBuilder state={state} dispatch={dispatch} />}
        {tab === 'career' && <CareerPanel state={state} dispatch={dispatch} />}
      </main>

      {/* Mobile bottom tabs */}
      <nav className="fixed inset-x-0 bottom-0 z-40 grid grid-cols-3 border-t border-ink-700 bg-ink-950/95 pb-[env(safe-area-inset-bottom)] backdrop-blur-md sm:hidden">
        {TABS.map((t) => (
          <button
            key={t.id}
            onClick={() => setTab(t.id)}
            className={`flex flex-col items-center gap-0.5 py-2.5 text-[11px] font-semibold ${tab === t.id ? 'text-steel-300' : 'text-muted'}`}
          >
            <span className="text-lg leading-none">{t.icon}</span>
            {t.label}
          </button>
        ))}
      </nav>

      {activeOffer && (
        <ShootResolver
          key={activeOffer.offerId}
          state={state}
          offer={activeOffer}
          onCancel={() => setActiveOffer(null)}
          onComplete={(result) => {
            dispatch({ type: 'COMPLETE_SHOOT', result });
            setActiveOffer(null);
          }}
        />
      )}

      {promotion && !activeOffer && (
        <Modal onClose={() => dispatch({ type: 'DISMISS_PROMOTION' })}>
          <div className="card-pad text-center">
            <div className="text-6xl">{promotion.badge}</div>
            <div className="label mt-3">{promotion.breakthrough ? 'Breakthrough' : 'Promotion'}</div>
            <h2 className="mt-1 text-2xl font-black" style={{ color: promotion.color }}>
              {promotion.name}
            </h2>
            <p className="mt-2 text-sm text-slate-300">{promotion.description}</p>
            <ul className="mx-auto mt-4 max-w-xs space-y-1 text-left text-sm">
              {promotion.perkText.map((p) => (
                <li key={p} className="rounded-lg bg-ink-900/70 px-3 py-1.5">
                  ✨ {p}
                </li>
              ))}
            </ul>
            <button className="btn-primary mt-5 w-full" onClick={() => dispatch({ type: 'DISMISS_PROMOTION' })}>
              Let&apos;s get it
            </button>
          </div>
        </Modal>
      )}
    </div>
  );
}
