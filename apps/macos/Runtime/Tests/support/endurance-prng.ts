/**
 * Deterministic Linear Congruential / Mulberry32 Pseudo-Random Number Generator.
 * Guarantees bit-for-bit identical test sequence generation across all platforms.
 */
export class DeterministicPRNG {
  private state: number;
  readonly initialSeed: number;

  constructor(seed: number = 0x46555349) {
    this.initialSeed = seed >>> 0;
    this.state = this.initialSeed;
  }

  /**
   * Reset PRNG to its initial seed.
   */
  reset(): void {
    this.state = this.initialSeed;
  }

  /**
   * Generates a deterministic pseudo-random float in [0, 1).
   */
  next(): number {
    this.state = (this.state + 0x6d2b79f5) | 0;
    let t = Math.imul(this.state ^ (this.state >>> 15), 1 | this.state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  }

  /**
   * Returns a deterministic integer in [min, max] inclusive.
   */
  nextInt(min: number, max: number): number {
    if (min > max) [min, max] = [max, min];
    return Math.floor(this.next() * (max - min + 1)) + min;
  }

  /**
   * Picks a random item from a non-empty array deterministically.
   */
  choice<T>(items: readonly T[]): T {
    if (items.length === 0) throw new Error("Cannot pick from empty array");
    return items[this.nextInt(0, items.length - 1)];
  }

  /**
   * Returns a deterministic permutation of the array.
   */
  shuffle<T>(items: readonly T[]): T[] {
    const copy = [...items];
    for (let i = copy.length - 1; i > 0; i--) {
      const j = this.nextInt(0, i);
      [copy[i], copy[j]] = [copy[j], copy[i]];
    }
    return copy;
  }
}
