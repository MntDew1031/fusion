export const DEFAULT_LINE_WINDOW_SIZE = 160;

export interface LineWindowProjection<T> {
  readonly items: readonly T[];
  readonly totalItems: number;
  readonly pageIndex: number;
  readonly pageCount: number;
  readonly startIndex: number;
  readonly endIndex: number;
  readonly hiddenBefore: number;
  readonly hiddenAfter: number;
  readonly canPrevious: boolean;
  readonly canNext: boolean;
}

function boundedWindowSize(value: number) {
  if (!Number.isFinite(value)) return DEFAULT_LINE_WINDOW_SIZE;
  return Math.max(20, Math.min(500, Math.trunc(value)));
}

export function projectLineWindow<T>(
  items: readonly T[],
  requestedPage = 0,
  requestedWindowSize = DEFAULT_LINE_WINDOW_SIZE,
): LineWindowProjection<T> {
  const windowSize = boundedWindowSize(requestedWindowSize);
  const pageCount = Math.max(1, Math.ceil(items.length / windowSize));
  const pageIndex = Math.max(0, Math.min(pageCount - 1, Math.trunc(requestedPage) || 0));
  const startIndex = pageIndex * windowSize;
  const endIndex = Math.min(items.length, startIndex + windowSize);

  return {
    items: items.slice(startIndex, endIndex),
    totalItems: items.length,
    pageIndex,
    pageCount,
    startIndex,
    endIndex,
    hiddenBefore: startIndex,
    hiddenAfter: Math.max(0, items.length - endIndex),
    canPrevious: pageIndex > 0,
    canNext: pageIndex < pageCount - 1,
  };
}

export function splitTextLines(content: string) {
  return content.split("\n");
}
