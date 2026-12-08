"use client";

import { useSyncExternalStore } from "react";
import { APPEARANCES, getAppearance, setAppearance, subscribeAppearance } from "@/lib/theme";
import styles from "./theme-preference.module.css";

export function ThemePreference() {
  const appearance = useSyncExternalStore(subscribeAppearance, getAppearance, () => "system");

  return (
    <section className={`settings-section ${styles.preference}`}>
      <label htmlFor="fusion-appearance">
        Appearance
      </label>
      <select
        id="fusion-appearance"
        value={appearance}
        onChange={(event) => {
          const value = APPEARANCES.find((option) => option === event.currentTarget.value);
          if (value) setAppearance(value);
        }}
      >
        <option value="system">System</option>
        <option value="light">Light</option>
        <option value="dark">Dark</option>
      </select>
    </section>
  );
}
