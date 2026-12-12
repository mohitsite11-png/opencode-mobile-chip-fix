import { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { competitors, features } from "./comparison-data";
import type { Catalog } from "./model";
import "./compare.css";
import { ThemeSwitch, type Appearance } from "./theme";
type Reference = {
  id: string;
  name: string;
  version: string;
  storeURL: string;
  retrievedAt: string;
  images: { index: number; file: string; sourceURL: string }[];
};
function App() {
  const [feature, setFeature] = useState(features[0]);
  const [refs, setRefs] = useState<Reference[]>([]);
  const [catalog, setCatalog] = useState<Catalog>();
  const [error, setError] = useState("");
  const [all, setAll] = useState(false);
  const [appearance, setAppearance] = useState<Appearance>("light");
  useEffect(() => {
    Promise.all([
      fetch("/api/references").then((r) => {
        if (!r.ok) throw Error("Download references first");
        return r.json();
      }),
      fetch("/api/catalog").then((r) => r.json()),
    ])
      .then(([r, c]) => {
        setRefs(r.apps);
        setCatalog(c);
      })
      .catch((e) => setError(e.message));
  }, []);
  const ours = catalog?.media.find(
    (m) =>
      m.platform !== "web" &&
      m.kind === "image" &&
      m.appearance === appearance &&
      m.checkpoint === feature.checkpoint &&
      m.id.endsWith("-end"),
  );
  return (
    <div className="comparison">
      <header>
        <div>
          <p>OPENCODE / REFERENCE LIBRARY</p>
          <h1>Compare the feature.</h1>
        </div>
        <ThemeSwitch />
        <a href="/">← Native captures & annotations</a>
      </header>
      <div className="intro">
        <p>
          Four reference apps · ten feature areas · publisher evidence alongside
          our native captures.
        </p>
        <p>
          Mobbin full library unavailable on the current plan. Downloaded App
          Store images are promotional compositions, not controlled recordings.
          Missing evidence means <strong>unknown</strong>, not unsupported.
        </p>
      </div>
      <nav aria-label="Feature">
        {features.map((f) => (
          <button
            key={f.id}
            aria-pressed={feature.id === f.id}
            onClick={() => {
              setFeature(f);
              setAll(false);
            }}
          >
            {f.title}
          </button>
        ))}
      </nav>
      {error && <p role="alert">{error}</p>}
      <section className="focus">
        <h2>{feature.title}</h2>
        <label>
          Native capture appearance{" "}
          <select
            aria-label="Native capture appearance"
            value={appearance}
            onChange={(e) => setAppearance(e.target.value as Appearance)}
          >
            <option value="light">Light</option>
            <option value="dark">Dark</option>
          </select>
        </label>
        <p>
          Reference images retain their published appearance. Opposite-mode
          counterparts are not yet collected; changing the page theme never
          recolors evidence.
        </p>
        <p>{feature.inspect}</p>
        <label>
          <input
            type="checkbox"
            checked={all}
            onChange={(e) => setAll(e.target.checked)}
          />{" "}
          Browse all downloaded screens instead of feature-matched references
        </label>
      </section>
      <div className="columns">
        <article className="ours">
          <div className="card-head">
            <p className="badge">NATIVE CAPTURE / SOURCE REVIEW</p>
            <h3>OpenCode iOS</h3>
            <p>{feature.ours}</p>
          </div>
          {ours ? (
            <a href={`/media/${ours.file}`} target="_blank" rel="noreferrer">
              <img
                src={`/media/${ours.file}`}
                alt={`OpenCode ${feature.title}`}
              />
            </a>
          ) : (
            <p className="gap">No matched native screenshot yet.</p>
          )}
          <a className="source" href="/">
            Review and annotate our captures →
          </a>
        </article>
        {competitors.map((app) => {
          const ref = refs.find((r) => r.id === app.id);
          const cell = feature.cells[app.id];
          const images = all
            ? ref?.images
            : ref?.images.filter((i) => cell.images?.includes(i.index));
          return (
            <article key={app.id}>
              <div className="card-head">
                <p className="badge">PUBLISHER REFERENCE / DOCUMENTATION</p>
                <h3>{app.name}</h3>
                <p>{cell.text}</p>
                <small>{app.scope}</small>
              </div>
              {images?.length ? (
                images.map((image) => (
                  <figure key={image.index}>
                    <a
                      href={`/reference-media/${image.file}`}
                      target="_blank"
                      rel="noreferrer"
                    >
                      <img
                        loading="lazy"
                        src={`/reference-media/${image.file}`}
                        alt={`${app.name} publisher screenshot ${image.index}`}
                      />
                    </a>
                    <figcaption>
                      App Store screen {image.index} · v{ref?.version} ·
                      promotional image
                    </figcaption>
                  </figure>
                ))
              ) : (
                <p className="gap">
                  No matched screenshot. Use the source for documented behavior.
                </p>
              )}
              <footer>
                <a href={app.source} target="_blank" rel="noreferrer">
                  Product documentation ↗
                </a>
                <a
                  href={ref?.storeURL ?? app.source}
                  target="_blank"
                  rel="noreferrer"
                >
                  App Store ↗
                </a>
                {ref && (
                  <small>
                    Retrieved {new Date(ref.retrievedAt).toLocaleDateString()}
                  </small>
                )}
              </footer>
            </article>
          );
        })}
      </div>
      <section className="further">
        <h2>Other apps worth a second pass</h2>
        <p>
          <a
            href="https://apps.apple.com/us/app/remotecode-mobile-ai-coding/id6760873850"
            target="_blank"
            rel="noreferrer"
          >
            RemoteCode
          </a>{" "}
          is another multi-agent remote companion. Paseo and Happier are
          candidates for source-build exploration; their current feature sets
          are not scored here. GitHub Mobile is an adjacent reference for
          pull-request review rather than agent control.
        </p>
        <p>
          Next evidence to collect: actual Codex and Claude Code tool cards,
          permission sheets, code blocks, and reconnect states. General-chat
          screens cannot fill those gaps.
        </p>
      </section>
    </div>
  );
}
createRoot(document.getElementById("root")!).render(<App />);
