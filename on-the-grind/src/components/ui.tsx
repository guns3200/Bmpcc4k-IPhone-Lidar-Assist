import type { ReactNode } from 'react';
import type { Grade, Risk, StatKey } from '../types/game';
import { STAT_LABELS, STAT_SHORT } from '../engine/rig';

export const fmtMoney = (n: number) => `${n < 0 ? '-' : ''}$${Math.abs(Math.round(n)).toLocaleString()}`;
export const fmtNum = (n: number) => (Number.isInteger(n) ? `${n}` : n.toFixed(1));

export function Meter({
  value,
  max,
  tone = 'steel',
  className = '',
}: {
  value: number;
  max: number;
  tone?: 'steel' | 'good' | 'warn' | 'bad';
  className?: string;
}) {
  const pct = Math.max(0, Math.min(100, (value / max) * 100));
  const color = { steel: 'bg-steel-400', good: 'bg-emerald-400', warn: 'bg-amber-400', bad: 'bg-rose-400' }[tone];
  return (
    <div className={`h-1.5 w-full overflow-hidden rounded-full bg-ink-700 ${className}`}>
      <div className={`h-full rounded-full transition-all duration-500 ${color}`} style={{ width: `${pct}%` }} />
    </div>
  );
}

const RISK_STYLE: Record<Risk, string> = {
  low: 'border-emerald-500/40 bg-emerald-500/10 text-emerald-300',
  medium: 'border-amber-500/40 bg-amber-500/10 text-amber-300',
  high: 'border-orange-500/40 bg-orange-500/10 text-orange-300',
  extreme: 'border-rose-500/50 bg-rose-500/15 text-rose-300',
};

export function RiskBadge({ risk }: { risk: Risk }) {
  return (
    <span className={`chip ${RISK_STYLE[risk]}`}>
      {risk === 'extreme' ? '☠ ' : ''}
      {risk.toUpperCase()} RISK
    </span>
  );
}

const GRADE_STYLE: Record<Grade, string> = {
  S: 'from-violet-300 to-fuchsia-400 text-ink-950',
  A: 'from-emerald-300 to-emerald-500 text-ink-950',
  B: 'from-steel-300 to-steel-500 text-ink-950',
  C: 'from-amber-300 to-amber-500 text-ink-950',
  F: 'from-rose-400 to-rose-600 text-white',
};

export function GradeBadge({ grade, size = 'md' }: { grade: Grade; size?: 'sm' | 'md' | 'lg' }) {
  const s = { sm: 'h-7 w-7 text-sm', md: 'h-10 w-10 text-xl', lg: 'h-20 w-20 text-5xl' }[size];
  return (
    <span className={`inline-flex shrink-0 items-center justify-center rounded-xl bg-gradient-to-br font-black ${s} ${GRADE_STYLE[grade]}`}>
      {grade}
    </span>
  );
}

export function StatPill({ stat, value, need }: { stat: StatKey; value?: number; need?: number }) {
  const compare = need != null && value != null;
  const ok = !compare || value >= need;
  const style = !compare
    ? 'border-ink-600 bg-ink-800 text-slate-300'
    : ok
      ? 'border-emerald-500/40 bg-emerald-500/10 text-emerald-300'
      : 'border-rose-500/40 bg-rose-500/10 text-rose-300';
  return (
    <span title={STAT_LABELS[stat]} className={`chip font-mono ${style}`}>
      {STAT_SHORT[stat]} {compare ? `${fmtNum(value)}/${need}` : fmtNum(value ?? need ?? 0)}
    </span>
  );
}

export function SectionTitle({ children, right }: { children: ReactNode; right?: ReactNode }) {
  return (
    <div className="mb-3 flex flex-wrap items-end justify-between gap-3">
      <h2 className="text-lg font-bold tracking-tight text-slate-100">{children}</h2>
      {right}
    </div>
  );
}

export function Modal({ children, onClose, wide = false }: { children: ReactNode; onClose?: () => void; wide?: boolean }) {
  return (
    <div
      className="fixed inset-0 z-50 flex items-end justify-center bg-ink-950/80 backdrop-blur-sm sm:items-center sm:p-4"
      onClick={onClose}
    >
      <div
        role="dialog"
        aria-modal="true"
        className={`card animate-rise max-h-[94dvh] w-full overflow-y-auto rounded-b-none scrollbar-thin sm:rounded-2xl ${
          wide ? 'sm:max-w-3xl' : 'sm:max-w-lg'
        }`}
        onClick={(e) => e.stopPropagation()}
      >
        {children}
      </div>
    </div>
  );
}
