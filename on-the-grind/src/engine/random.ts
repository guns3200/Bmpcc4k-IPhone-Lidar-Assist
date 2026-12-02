export const rand = () => Math.random();
export const randRange = (min: number, max: number) => min + Math.random() * (max - min);
export const pick = <T,>(list: T[]): T => list[Math.floor(Math.random() * list.length)];

export function weightedPick<T>(items: { item: T; weight: number }[]): T {
  const total = items.reduce((s, x) => s + x.weight, 0);
  let r = Math.random() * total;
  for (const x of items) {
    r -= x.weight;
    if (r <= 0) return x.item;
  }
  return items[items.length - 1].item;
}

export const clamp = (v: number, min: number, max: number) => Math.max(min, Math.min(max, v));
