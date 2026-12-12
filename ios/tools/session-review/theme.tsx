import { useState } from "react";
import "./theme.css";

export type Appearance = "light" | "dark";
function initial(): Appearance {
  try {
    const saved = localStorage.getItem("session-review-theme");
    if (saved === "light" || saved === "dark") return saved;
  } catch {}
  return matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
}
const start = initial();
document.documentElement.dataset.theme = start;
export function ThemeSwitch() {
  const [theme, setTheme] = useState<Appearance>(start);
  return (
    <label className="theme-switch">
      Appearance{" "}
      <select
        aria-label="Page appearance"
        value={theme}
        onChange={(event) => {
          const next = event.target.value as Appearance;
          document.documentElement.dataset.theme = next;
          setTheme(next);
          try {
            localStorage.setItem("session-review-theme", next);
          } catch {}
        }}
      >
        <option value="light">Light</option>
        <option value="dark">Dark</option>
      </select>
    </label>
  );
}
