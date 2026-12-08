"use client";

import { useEffect, useRef } from "react";

export function useComposerViewport() {
  const composerRef = useRef<HTMLFormElement>(null);

  useEffect(() => {
    const composer = composerRef.current;
    const shell = composer?.closest<HTMLElement>(".fusion-shell");
    const viewport = window.visualViewport;
    if (!composer || !shell || !viewport) return;

    const compactTouch = window.matchMedia("(max-width: 1040px) and (pointer: coarse)");
    const update = () => {
      const editor = document.activeElement;
      const bottom = Math.round(viewport.offsetTop + viewport.height);
      // Browser chrome can shorten the visible area slightly even at rest.
      const keyboardOpen = compactTouch.matches && viewport.scale === 1 &&
        editor instanceof HTMLTextAreaElement && composer.contains(editor) &&
        window.innerHeight - bottom >= 80;
      if (keyboardOpen) shell.style.setProperty("--keyboard-viewport-height", `${bottom}px`);
      else shell.style.removeProperty("--keyboard-viewport-height");
    };
    const clear = () => shell.style.removeProperty("--keyboard-viewport-height");

    viewport.addEventListener("resize", update);
    viewport.addEventListener("scroll", update);
    compactTouch.addEventListener("change", update);
    composer.addEventListener("focusin", update);
    composer.addEventListener("focusout", clear);
    return () => {
      viewport.removeEventListener("resize", update);
      viewport.removeEventListener("scroll", update);
      compactTouch.removeEventListener("change", update);
      composer.removeEventListener("focusin", update);
      composer.removeEventListener("focusout", clear);
      clear();
    };
  }, []);

  return composerRef;
}
