import { BALANCE, getClient, getGig } from '../data';
import { computeRig, getTier, STAT_KEYS } from '../engine/rig';
import { baseEnergyCost, rigCheck } from '../engine/shoot';
import type { GameState, GigOffer } from '../types/game';
import { fmtMoney, RiskBadge, SectionTitle, StatPill } from './ui';

const TIER_NAMES = ['', 'Broke Hustle', 'Local Buzz', 'Industry Radar'];

export function GigBoard({ state, onStart }: { state: GameState; onStart: (offer: GigOffer) => void }) {
  const rig = computeRig(state);
  const standard = BALANCE.approaches.find((a) => a.id === 'standard') ?? BALANCE.approaches[0];
  const tier = getTier(state.rep);

  return (
    <section>
      <SectionTitle right={<span className="text-xs text-muted">Unlocked: Tier {tier.unlocksGigTier} gigs</span>}>
        📋 Gig Board <span className="font-normal text-muted">· Week {state.week}</span>
      </SectionTitle>

      {state.board.length === 0 && (
        <div className="card card-pad text-center text-sm text-muted">
          The DMs are dry. You&apos;ve worked every lead this week. End the week to get fresh offers.
        </div>
      )}

      <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
        {state.board.map((offer) => {
          const gig = getGig(offer.gigId);
          const client = getClient(gig.clientId);
          const energy = baseEnergyCost(state, gig, standard);
          const check = rigCheck(rig, gig);
          const readiness = Math.round(Math.min(check.avgRatio, 1) * 100);
          const tooTired = state.energy < Math.round(energy * 0.7);
          return (
            <article
              key={offer.offerId}
              className={`card card-pad flex flex-col gap-3 animate-rise ${gig.breakthrough ? 'ring-1 ring-violet-400/50' : ''}`}
            >
              <div className="flex items-start justify-between gap-3">
                <div className="min-w-0">
                  <div className="mb-1 flex flex-wrap items-center gap-1.5">
                    <span className="chip border-steel-600/50 bg-steel-500/10 text-steel-300">
                      T{gig.tier} · {TIER_NAMES[gig.tier]}
                    </span>
                    <RiskBadge risk={gig.risk} />
                    <span className="chip border-ink-600 bg-ink-800 text-slate-300">{gig.timeOfDay === 'night' ? '🌙 Night' : '☀️ Day'}</span>
                    {gig.breakthrough && <span className="chip border-violet-400/50 bg-violet-500/15 text-violet-200">⭐ BREAKTHROUGH</span>}
                  </div>
                  <h3 className="text-base font-bold leading-snug">{gig.title}</h3>
                  <div className="mt-0.5 text-xs text-muted">📍 {gig.location}</div>
                </div>
                <div className="shrink-0 text-right">
                  <div className={`font-mono text-lg font-extrabold ${offer.payout === 0 ? 'text-amber-300' : 'text-emerald-300'}`}>
                    {offer.payout === 0 ? 'UNPAID' : fmtMoney(offer.payout)}
                  </div>
                  <div className="font-mono text-[11px] text-muted">⚡ {energy} energy</div>
                </div>
              </div>

              <div className="rounded-xl border border-ink-700 bg-ink-900/70 p-3">
                <div className="mb-1 flex items-center gap-2 text-xs">
                  <span className="text-base">{client.avatar}</span>
                  <span className="font-semibold">{client.name}</span>
                  <span className="text-muted">{client.handle}</span>
                </div>
                <p className="text-sm leading-relaxed text-slate-300">{gig.pitch}</p>
              </div>

              <div>
                <div className="mb-1.5 flex items-center justify-between">
                  <span className="label">Recommended rig</span>
                  <span className={`font-mono text-xs font-bold ${readiness >= 100 ? 'text-emerald-300' : readiness >= 70 ? 'text-amber-300' : 'text-rose-300'}`}>
                    {readiness}% ready
                  </span>
                </div>
                <div className="flex flex-wrap gap-1.5">
                  {STAT_KEYS.filter((k) => gig.recommended[k]).map((k) => (
                    <StatPill key={k} stat={k} value={rig.stats[k]} need={gig.recommended[k]} />
                  ))}
                </div>
              </div>

              <div className="mt-auto flex items-center justify-between gap-3 pt-1">
                <div className="text-xs text-muted">
                  +{gig.repReward} rep · +{gig.portfolioReward} reel
                </div>
                <button className="btn-primary" disabled={tooTired} onClick={() => onStart(offer)}>
                  {tooTired ? 'Too tired' : 'Take the gig →'}
                </button>
              </div>
            </article>
          );
        })}
      </div>
    </section>
  );
}
