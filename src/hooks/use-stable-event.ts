"use client";

import { useCallback, useLayoutEffect, useRef } from "react";

/** Keeps a callback identity stable while always invoking the latest implementation. */
export function useStableEvent<Arguments extends unknown[], Result>(
  handler: (...arguments_: Arguments) => Result,
) {
  const handlerRef = useRef(handler);
  useLayoutEffect(() => {
    handlerRef.current = handler;
  }, [handler]);
  return useCallback((...arguments_: Arguments) => handlerRef.current(...arguments_), []);
}
