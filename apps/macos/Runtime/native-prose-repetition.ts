const maximumParagraphLength = 2048;
const minimumParagraphLength = 80;
const maximumParagraphs = 16;
const repeatedPairs = 4;

const fenceLine = /^ {0,3}(`{3,}|~{3,})(.*)$/;
const nonProse = /^(?: {2}|\t|#{1,6}\s|>|[-+*]\s|\d{1,9}[.)]\s|<|(?:[-*_]\s*){3,}$)/;

export function userRequestedProseRepetition(prompt: string): boolean {
  const explicitRequest = /^\s*(?:(?:can|could|would|will)\s+you\s+)?(?:please\s+)?(?:repeat|echo|reprint|write|print|say|output)\b/iu;
  const count = /\b(?:twice|thrice|(?:[1-9]\d{0,3}|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twenty)\s+times)\b/iu;
  return explicitRequest.test(prompt) && count.test(prompt.slice(0, 1024));
}

/** A bounded window over long, ordinary prose paragraphs. A short changing
 * aside does not hide a repeated pair. New long prose restarts the count.
 * Structured Markdown clears the entire window. */
export class NativeProseRepetition {
  #line = "";
  #lineTooLong = false;
  #paragraph = "";
  #excluded = false;
  #fence: string | undefined;
  #repeatLength = 0;
  readonly #previous: string[] = [];

  /** Return the accepted UTF-16 offset when a loop is established. */
  consume(delta: string): number | undefined {
    let offset = 0;
    while (offset < delta.length) {
      const newline = delta.indexOf("\n", offset);
      const end = newline === -1 ? delta.length : newline;
      const available = maximumParagraphLength - this.#line.length;
      if (end - offset > available) this.#lineTooLong = true;
      this.#line += delta.slice(offset, Math.min(end, offset + available));
      if (newline === -1) break;
      offset = newline + 1;
      const repeated = this.#finishLine();
      this.#line = "";
      this.#lineTooLong = false;
      if (repeated) return offset;
    }
  }

  #finishLine(): boolean {
    const line = this.#line.trimEnd();
    const fence = fenceLine.exec(line);
    if (this.#fence) {
      const marker = fence?.[1];
      if (marker && marker[0] === this.#fence[0] && marker.length >= this.#fence.length && !fence?.[2]) {
        this.#fence = undefined;
        this.#excluded = false;
      }
      return false;
    }
    if (fence?.[1]) {
      this.#fence = fence[1];
      this.#breakProse();
      return false;
    }
    if (!line && !this.#lineTooLong) {
      const paragraph = this.#paragraph;
      this.#paragraph = "";
      if (this.#excluded) {
        this.#excluded = false;
        return false;
      }
      if (paragraph.length < minimumParagraphLength) return false;
      return this.#addParagraph(paragraph);
    }

    if (this.#excluded) return false;
    if (this.#lineTooLong || nonProse.test(line) || line.includes("|")
        || this.#paragraph.length + line.length + 1 > maximumParagraphLength) {
      this.#breakProse();
      return false;
    }
    const prose = line.trim().replace(/\s+/g, " ");
    this.#paragraph = this.#paragraph ? `${this.#paragraph} ${prose}` : prose;
    return false;
  }

  #breakProse() {
    this.#paragraph = "";
    this.#previous.length = 0;
    this.#repeatLength = 0;
    this.#excluded = true;
  }

  #addParagraph(paragraph: string): boolean {
    const previous = this.#previous;
    const preceding = previous.at(-1);
    // Keep the recent paragraphs to recognize repeats after new prose arrives.
    // Count only the pairs in the uninterrupted suffix of already-seen prose.
    this.#repeatLength = previous.includes(paragraph)
      ? Math.min(maximumParagraphs, this.#repeatLength + 1) : 0;
    previous.push(paragraph);
    if (previous.length > maximumParagraphs) previous.shift();
    // A single refrain, even a long one, is not a repeated passage.
    if (this.#repeatLength < 2 || preceding === undefined || preceding === paragraph) return false;
    let occurrences = 1;
    for (let index = previous.length - this.#repeatLength; index < previous.length - 2; index++) {
      if (previous[index] === preceding && previous[index + 1] === paragraph
          && ++occurrences === repeatedPairs) return true;
    }
    return false;
  }
}
