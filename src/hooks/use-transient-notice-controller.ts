"use client";

import { useCallback, useEffect, useRef, useState } from "react";

const NOTICE_DURATION_MS = 3_200;

export function useTransientNoticeController(onShow?: () => void) {
  const [notice, setNotice] = useState<string | null>(null);
  const timerRef = useRef<number | null>(null);

  const showNotice = useCallback((message: string) => {
    setNotice(message);
    onShow?.();
    if (timerRef.current) window.clearTimeout(timerRef.current);
    timerRef.current = window.setTimeout(() => setNotice(null), NOTICE_DURATION_MS);
  }, [onShow]);

  useEffect(() => () => {
    if (timerRef.current) window.clearTimeout(timerRef.current);
  }, []);

  return { notice, setNotice, showNotice };
}
