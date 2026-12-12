import { useEffect, useRef, useState, type MouseEvent } from "react";
import { createRoot } from "react-dom/client";
import {
  labels,
  type Annotation,
  type Catalog,
  type Label,
  type Media,
} from "./model";
import "./style.css";
import { ThemeSwitch } from "./theme";
import "./catalog.css";

const clock = (time: number) =>
  `${Math.floor(time / 60)}:${Math.floor(time % 60)
    .toString()
    .padStart(2, "0")}`;
async function load(): Promise<Catalog> {
  const response = await fetch("/api/catalog");
  if (!response.ok) throw Error("Could not load the review library");
  return response.json();
}

function App() {
  const [catalog, setCatalog] = useState<Catalog>();
  const [state, setState] = useState("tool-running");
  const [phase, setPhase] = useState("start");
  const [appearance, setAppearance] = useState("dark");
  const [revision, setRevision] = useState("");
  const [query, setQuery] = useState("");
  const [notesOpen, setNotesOpen] = useState(false);
  const [compareWeb, setCompareWeb] = useState(true);
  const [helpOpen, setHelpOpen] = useState(false);
  const search = useRef<HTMLInputElement>(null);
  const [error, setError] = useState("");
  const [dirty, setDirty] = useState(false);
  const [busy, setBusy] = useState(false);
  const acceptCatalog = (fresh: Catalog) =>
    setCatalog((old) =>
      !old || fresh.notebook.revision >= old.notebook.revision ? fresh : old,
    );
  useEffect(() => {
    load()
      .then(setCatalog)
      .catch((e) => setError(e.message));
  }, []);
  const media = (catalog?.media ?? []).filter(
    (item) => item.platform !== "web",
  );
  const order = [
    "intro",
    "markdown",
    "tool-running",
    "tool-completed",
    "permission",
    "question",
    "complete",
    "error",
    "long",
    "subagent",
    "history",
  ];
  const states = order.filter((key) => media.some((m) => m.checkpoint === key));
  const visible = states.filter(
    (key) =>
      key.includes(query.toLowerCase()) ||
      media
        .find((m) => m.checkpoint === key)
        ?.title.toLowerCase()
        .includes(query.toLowerCase()),
  );
  const versions = media.filter(
    (m) =>
      m.checkpoint === state &&
      m.appearance === appearance &&
      (phase === "video"
        ? m.kind === "video"
        : m.kind === "image" && m.id.endsWith(`-${phase}`)),
  );
  const current = versions.find((m) => m.id === revision) ?? versions[0];
  const webReference = catalog?.media.find(
    (item) =>
      item.platform === "web" &&
      item.checkpoint === state &&
      item.appearance === appearance &&
      item.id.endsWith(phase === "end" ? "-end" : "-start"),
  );
  const notes = catalog?.notebook.annotations ?? [];
  const open = notes.filter((n) => !n.resolved).length;
  function navigate(change: () => void) {
    if (busy || (dirty && !confirm("Discard the unsaved annotation draft?")))
      return;
    setDirty(false);
    change();
  }
  function selectState(key: string) {
    if (key === state) return;
    navigate(() => {
      setState(key);
      setRevision("");
    });
  }
  useEffect(() => {
    const item = document.querySelector<HTMLElement>('[aria-current="true"]');
    item?.scrollIntoView({ block: "nearest" });
    if (document.activeElement?.closest('[aria-label="Catalog states"]')) {
      item?.focus({ preventScroll: true });
    }
  }, [state]);
  useEffect(() => {
    function keydown(event: KeyboardEvent) {
      const target = event.target as HTMLElement;
      if (event.metaKey || event.ctrlKey || event.altKey || event.isComposing)
        return;
      if (event.key === "Escape") {
        if (target === search.current) {
          setQuery("");
          search.current?.blur();
        } else if (helpOpen) setHelpOpen(false);
        else if (!busy) setNotesOpen(false);
        return;
      }
      if (target.closest("input, textarea, select, [contenteditable=true]"))
        return;
      if (event.key === "/") {
        event.preventDefault();
        search.current?.focus();
        return;
      }
      if (event.key === "?") {
        event.preventDefault();
        setHelpOpen(!helpOpen);
        return;
      }
      if (busy) return;
      if (event.key === "n") {
        event.preventDefault();
        setNotesOpen(!notesOpen);
        return;
      }
      if (["j", "k", "ArrowDown", "ArrowUp"].includes(event.key)) {
        event.preventDefault();
        const index = visible.indexOf(state);
        const direction =
          event.key === "j" || event.key === "ArrowDown" ? 1 : -1;
        const next =
          visible[Math.max(0, Math.min(visible.length - 1, index + direction))];
        if (next) selectState(next);
      }
      if (["h", "l", "ArrowLeft", "ArrowRight"].includes(event.key)) {
        if (target.closest("video")) return;
        event.preventDefault();
        const phases = ["start", "end", "video"];
        const direction =
          event.key === "l" || event.key === "ArrowRight" ? 1 : -1;
        navigate(() => {
          setPhase(phases[(phases.indexOf(phase) + direction + 3) % 3]!);
          setRevision("");
        });
      }
      if (event.key === "d") {
        event.preventDefault();
        navigate(() => {
          setAppearance(appearance === "dark" ? "light" : "dark");
          setRevision("");
        });
      }
    }
    window.addEventListener("keydown", keydown);
    return () => window.removeEventListener("keydown", keydown);
  });
  function exportNotes() {
    const url = URL.createObjectURL(
      new Blob([JSON.stringify(catalog, null, 2)], {
        type: "application/json",
      }),
    );
    const a = document.createElement("a");
    a.href = url;
    a.download = "session-review.json";
    a.click();
    URL.revokeObjectURL(url);
  }
  return (
    <div className="app catalog-app">
      <header className="header">
        <h1>
          opencode <span>/ ios lab</span>
        </h1>
        <div className="header-actions">
          <button
            type="button"
            aria-pressed={notesOpen}
            onClick={() => setNotesOpen(!notesOpen)}
          >
            Notes {open || ""} <kbd>n</kbd>
          </button>
          <button
            type="button"
            aria-expanded={helpOpen}
            onClick={() => setHelpOpen(!helpOpen)}
          >
            Keys <kbd>?</kbd>
          </button>
          <details className="catalog-menu">
            <summary>More</summary>
            <div>
              <ThemeSwitch />
              <a href="/compare">Compare apps ↗</a>
              <button
                type="button"
                disabled={busy || dirty}
                onClick={() =>
                  load()
                    .then(acceptCatalog)
                    .catch((e) => setError(e.message))
                }
              >
                Refresh captures
              </button>
              <button type="button" onClick={exportNotes} disabled={!catalog}>
                Export notes
              </button>
            </div>
          </details>
        </div>
      </header>
      {helpOpen && (
        <div
          className="keyboard-help"
          role="region"
          aria-label="Keyboard shortcuts"
        >
          <span>
            <kbd>j k</kbd> state
          </span>
          <span>
            <kbd>h l</kbd> initial / detail / video
          </span>
          <span>
            <kbd>/</kbd> search
          </span>
          <span>
            <kbd>d</kbd> capture light / dark
          </span>
          <span>
            <kbd>n</kbd> notes
          </span>
          <span>
            <kbd>Space</kbd> play / pause video
          </span>
          <span>
            <kbd>Esc</kbd> close
          </span>
        </div>
      )}
      <div className={`workspace ${notesOpen ? "notes-open" : ""}`}>
        <aside className="library">
          <input
            ref={search}
            type="search"
            aria-label="Find state"
            placeholder="Find state  /"
            value={query}
            onChange={(event) => setQuery(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter" && visible[0]) {
                selectState(visible[0]);
                search.current?.blur();
              }
            }}
          />
          <nav aria-label="Catalog states">
            {visible.map((key) => (
              <button
                type="button"
                key={key}
                disabled={busy}
                className={`capture ${state === key ? "selected" : ""}`}
                aria-current={state === key ? "true" : undefined}
                onClick={() => selectState(key)}
              >
                <span className="capture-number">
                  {String(order.indexOf(key) + 1).padStart(2, "0")}
                </span>
                <span>{key}</span>
              </button>
            ))}
          </nav>
          {!visible.length && (
            <p className="empty-small">No matching states.</p>
          )}
          <div className="library-footer">
            <p>
              <kbd>↑ ↓</kbd> state <kbd>← →</kbd> frame
            </p>
            <p>
              {states.length} states · {media.length} captures
            </p>
          </div>
        </aside>
        <div className="catalog-controls">
          <div role="group" aria-label="Capture frame">
            {[
              ["start", "Initial"],
              ["end", "Detail"],
              ["video", "Video"],
            ].map(([value, title]) => (
              <button
                key={value}
                type="button"
                aria-pressed={phase === value}
                disabled={busy}
                onClick={() => {
                  if (phase !== value)
                    navigate(() => {
                      setPhase(value!);
                      setRevision("");
                    });
                }}
              >
                {title}
              </button>
            ))}
          </div>
          <select
            aria-label="Capture appearance"
            value={appearance}
            disabled={busy}
            onChange={(event) =>
              navigate(() => {
                setAppearance(event.target.value);
                setRevision("");
              })
            }
          >
            <option value="dark">Dark</option>
            <option value="light">Light</option>
          </select>
          <button
            type="button"
            aria-pressed={compareWeb}
            onClick={() => setCompareWeb(!compareWeb)}
          >
            Compare web
          </button>
          <select
            aria-label="Capture version"
            value={current?.id ?? ""}
            disabled={busy || !versions.length}
            onChange={(event) =>
              navigate(() => setRevision(event.target.value))
            }
          >
            {versions.map((item, index) => (
              <option key={item.id} value={item.id}>
                {index === 0 ? "Latest · " : ""}
                {new Date(item.capturedAt).toLocaleString()} ·{" "}
                {item.sourceRevision.slice(0, 7)}
                {notes.some((n) => n.mediaId === item.id && !n.resolved)
                  ? " · notes"
                  : ""}
              </option>
            ))}
          </select>
        </div>
        {current && catalog ? (
          <Review
            key={current.id}
            media={current}
            catalog={catalog}
            onSaved={acceptCatalog}
            onDirty={setDirty}
            onBusy={setBusy}
            notesOpen={notesOpen}
            onOpenNotes={() => setNotesOpen(true)}
            compareWeb={compareWeb}
            webReference={webReference}
          />
        ) : (
          <main className="empty">
            <h2>{error ? "Library unavailable" : "Your review starts here"}</h2>
            <p>
              {error ||
                "Native screenshots and recordings will appear here after a capture run."}
            </p>
            <button
              type="button"
              onClick={() =>
                load()
                  .then(acceptCatalog)
                  .catch((e) => setError(e.message))
              }
            >
              Reload library
            </button>
          </main>
        )}
      </div>
    </div>
  );
}

function Review({
  media,
  catalog,
  onSaved,
  onDirty,
  onBusy,
  notesOpen,
  onOpenNotes,
  compareWeb,
  webReference,
}: {
  media: Media;
  catalog: Catalog;
  onSaved: (c: Catalog) => void;
  onDirty: (dirty: boolean) => void;
  onBusy: (busy: boolean) => void;
  notesOpen: boolean;
  onOpenNotes: () => void;
  compareWeb: boolean;
  webReference?: Media;
}) {
  const video = useRef<HTMLVideoElement>(null);
  const textarea = useRef<HTMLTextAreaElement>(null);
  const [draft, setDraft] = useState("");
  const [label, setLabel] = useState<Label>("Layout");
  const [pin, setPin] = useState<{ x: number; y: number }>();
  const [time, setTime] = useState<number>();
  const [editing, setEditing] = useState<Annotation>();
  const [draftID, setDraftID] = useState<string>(() => crypto.randomUUID());
  const [selectedAnchor, setSelectedAnchor] = useState<Annotation>();
  const [playhead, setPlayhead] = useState(0);
  const [pinning, setPinning] = useState(false);
  const [saving, setSaving] = useState(false);
  const [message, setMessage] = useState("");
  const [failed, setFailed] = useState(false);
  const [mediaError, setMediaError] = useState(false);
  const notes = catalog.notebook.annotations.filter(
    (n) => n.mediaId === media.id,
  );
  useEffect(() => {
    const keydown = (event: KeyboardEvent) => {
      if (
        event.code !== "Space" ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.isComposing ||
        saving
      )
        return;
      if (
        (event.target as HTMLElement).closest(
          "input, textarea, select, button, a, summary, video, [contenteditable=true]",
        )
      )
        return;
      const player = video.current;
      if (!player) return;
      event.preventDefault();
      if (player.paused) void player.play().catch(() => setMediaError(true));
      else player.pause();
    };
    window.addEventListener("keydown", keydown);
    return () => window.removeEventListener("keydown", keydown);
  }, [saving]);
  useEffect(() => {
    onDirty(Boolean(draft));
  }, [draft, onDirty]);
  useEffect(() => {
    const warn = (event: BeforeUnloadEvent) => {
      if (draft) event.preventDefault();
    };
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [draft]);
  function clear() {
    setDraft("");
    setPin(undefined);
    setTime(undefined);
    setEditing(undefined);
    setPinning(false);
    setDraftID(crypto.randomUUID());
  }
  async function save(
    change: { annotation: Annotation } | { delete: string },
    mode: "create" | "update" = "update",
  ) {
    setSaving(true);
    onBusy(true);
    setMessage("");
    setFailed(false);
    try {
      const response = await fetch("/api/annotations", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          revision: catalog.notebook.revision,
          mode,
          ...change,
        }),
      });
      if (!response.ok) {
        const problem = await response.json();
        if (response.status === 409) onSaved(await load());
        throw Error(problem.error ?? "Could not save annotation");
      }
      const fresh = await load();
      const verified =
        "delete" in change
          ? !fresh.notebook.annotations.some((n) => n.id === change.delete)
          : fresh.notebook.annotations.some(
              (n) =>
                n.id === change.annotation.id &&
                n.text === change.annotation.text.trim() &&
                n.resolved === change.annotation.resolved,
            );
      if (!verified)
        throw Error("Save could not be verified. Your draft is still here.");
      onSaved(fresh);
      setMessage("Saved to local file");
      return true;
    } catch (error) {
      setFailed(true);
      setMessage(error instanceof Error ? error.message : "Could not save");
      return false;
    } finally {
      setSaving(false);
      onBusy(false);
    }
  }
  function place(event: MouseEvent<HTMLDivElement>) {
    if (!pinning) return;
    const box = event.currentTarget.getBoundingClientRect();
    setPin({
      x: (event.clientX - box.left) / box.width,
      y: (event.clientY - box.top) / box.height,
    });
    setSelectedAnchor(undefined);
    if (video.current) {
      video.current.pause();
      setTime(video.current.currentTime);
    }
    setPinning(false);
    textarea.current?.focus();
  }
  function edit(note: Annotation) {
    onOpenNotes();
    if (draft && !confirm("Discard the unsaved draft?")) return;
    setEditing(note);
    setDraftID(note.id);
    setSelectedAnchor(undefined);
    setDraft(note.text);
    setLabel(note.label);
    setPin(note.x === undefined ? undefined : { x: note.x, y: note.y! });
    setTime(note.time);
    if (video.current && note.time !== undefined) {
      video.current.currentTime = note.time;
      video.current.pause();
    }
    textarea.current?.focus();
  }
  return (
    <>
      <main className="stage" inert={saving}>
        <div className="stage-heading">
          <div>
            <h2>session/{media.checkpoint}</h2>
          </div>
          <a href={`/media/${media.file}`} target="_blank" rel="noreferrer">
            Open original ↗
          </a>
        </div>
        <div className={`canvas ${compareWeb ? "with-web-reference" : ""}`}>
          <div className={`phone ${pinning ? "pinning" : ""}`} onClick={place}>
            {media.kind === "image" ? (
              <img
                src={`/media/${media.file}`}
                alt={`${media.title} in the native iPhone app`}
                onError={() => setMediaError(true)}
              />
            ) : (
              <video
                ref={video}
                src={`/media/${media.file}`}
                controls={!pinning}
                playsInline
                preload="metadata"
                onTimeUpdate={(e) => setPlayhead(e.currentTarget.currentTime)}
                onError={() => setMediaError(true)}
              />
            )}
            {media.kind === "image" &&
              notes.map(
                (note, index) =>
                  note.x !== undefined && (
                    <button
                      type="button"
                      key={note.id}
                      className={`pin ${note.resolved ? "resolved" : ""}`}
                      style={{
                        left: `${note.x * 100}%`,
                        top: `${note.y! * 100}%`,
                      }}
                      aria-label={`Annotation ${index + 1}: ${note.text}`}
                      onClick={(event) => {
                        event.stopPropagation();
                        edit(note);
                      }}
                    >
                      {index + 1}
                    </button>
                  ),
              )}
            {selectedAnchor?.x !== undefined &&
            selectedAnchor.time !== undefined &&
            Math.abs(playhead - selectedAnchor.time) < 0.35 ? (
              <div
                className="pin"
                aria-label="Selected video annotation"
                style={{
                  left: `${selectedAnchor.x * 100}%`,
                  top: `${selectedAnchor.y! * 100}%`,
                }}
              >
                {notes.findIndex((n) => n.id === selectedAnchor.id) + 1}
              </div>
            ) : (
              !selectedAnchor &&
              pin &&
              (media.kind === "image" ||
                (time !== undefined && Math.abs(playhead - time) < 0.35)) && (
                <div
                  className="pin draft-pin"
                  style={{ left: `${pin.x * 100}%`, top: `${pin.y * 100}%` }}
                >
                  +
                </div>
              )
            )}
          </div>
          {compareWeb && (
            <section
              className="web-reference"
              aria-label="OpenCode web reference"
            >
              <header>
                <span>OpenCode web / desktop UI</span>
                {webReference && (
                  <a
                    href={`/media/${webReference.file}`}
                    target="_blank"
                    rel="noreferrer"
                  >
                    Open original ↗
                  </a>
                )}
              </header>
              {webReference ? (
                <>
                  <img
                    src={`/media/${webReference.file}`}
                    alt={`OpenCode V2 web: ${media.checkpoint}, ${media.appearance}`}
                  />
                  <p>
                    {webReference.sourceRevision.slice(0, 7)} ·{" "}
                    {webReference.device}
                  </p>
                  <p>{webReference.fixtureNote}</p>
                  {media.kind === "video" && (
                    <p>
                      Web reference is a still; native preview is a recording.
                    </p>
                  )}
                </>
              ) : (
                <p>
                  No matched capture yet. Run{" "}
                  <code>
                    bun tools/session-review/capture-web.mjs session/
                    {media.checkpoint}
                  </code>
                  .
                </p>
              )}
            </section>
          )}
          {mediaError && <p role="alert">This capture could not be loaded.</p>}
        </div>
        <div className="stage-toolbar">
          <button
            type="button"
            onClick={async () => {
              const command = `python3 tools/session-review/lab.py reproduce session/${media.checkpoint} --appearance ${media.appearance ?? "both"}`;
              try {
                await navigator.clipboard.writeText(command);
                setMessage(`Copied: ${command}`);
              } catch {
                setMessage(command);
              }
            }}
          >
            Copy reproduce command
          </button>
          <button
            type="button"
            className={pinning ? "primary" : ""}
            aria-pressed={pinning}
            onClick={() => {
              video.current?.pause();
              onOpenNotes();
              setPinning(!pinning);
            }}
          >
            {pinning
              ? "Click a point on the capture"
              : "+ Place annotation pin"}
          </button>
          {media.kind === "video" && (
            <button
              type="button"
              onClick={() => {
                video.current?.pause();
                onOpenNotes();
                setTime(video.current?.currentTime ?? 0);
                textarea.current?.focus();
              }}
            >
              Annotate current time
            </button>
          )}
          <p>
            session/{media.checkpoint} <span>·</span>{" "}
            {media.sourceRevision.slice(0, 7)}
            {media.sourceDirty ? " + local edits" : ""}
          </p>
          {message && (
            <p className={failed ? "save-error" : "save-message"} role="status">
              {message}
            </p>
          )}
        </div>
      </main>
      <aside
        className="inspector"
        hidden={!notesOpen}
        inert={saving}
        aria-busy={saving}
      >
        <div className="section-heading">
          <h2>Review notes</h2>
          <span>{notes.length.toString().padStart(2, "0")}</span>
        </div>
        <form
          onSubmit={async (event) => {
            event.preventDefault();
            const ok = await save(
              {
                annotation: {
                  id: draftID,
                  mediaId: media.id,
                  text: draft,
                  label,
                  resolved:
                    notes.find((n) => n.id === draftID)?.resolved ?? false,
                  ...pin,
                  ...(time === undefined ? {} : { time }),
                  updatedAt: "",
                },
              },
              editing ? "update" : "create",
            );
            if (ok) clear();
          }}
        >
          <label htmlFor="note-label">Category</label>
          <select
            id="note-label"
            name="label"
            value={label}
            onChange={(e) => setLabel(e.target.value as Label)}
          >
            {labels.map((value) => (
              <option key={value}>{value}</option>
            ))}
          </select>
          <label htmlFor="note-text">
            {editing ? "Edit annotation" : "New annotation"}
          </label>
          <textarea
            id="note-text"
            name="annotation"
            ref={textarea}
            value={draft}
            onChange={(e) => setDraft(e.target.value)}
            placeholder="The tool output is hard to read…"
            rows={4}
            maxLength={10000}
            required
          />
          {(pin || time !== undefined) && (
            <div className="anchor-summary">
              {pin ? "↗ Point selected" : "◷ Timestamp"}
              {time !== undefined ? ` · ${clock(time)}` : ""}
              <button
                type="button"
                onClick={() => {
                  setPin(undefined);
                  setTime(undefined);
                }}
              >
                Clear
              </button>
            </div>
          )}
          <div className="form-actions">
            <button
              className="primary"
              type="submit"
              disabled={saving || !draft.trim()}
            >
              {saving ? "Saving…" : editing ? "Save changes" : "Add annotation"}
            </button>
            {(draft || editing) && (
              <button type="button" onClick={clear}>
                Cancel
              </button>
            )}
          </div>
        </form>
        <div className="notes">
          {notes.length === 0 ? (
            <div className="no-notes">
              <div>↗</div>
              <h3>A fresh pair of eyes</h3>
              <p>
                Click “Place annotation pin” to mark a specific detail, or leave
                a general note above.
              </p>
            </div>
          ) : (
            notes.map((note, i) => (
              <article
                key={note.id}
                className={`note ${note.resolved ? "is-resolved" : ""}`}
              >
                <div className="note-top">
                  <div className="note-index">{i + 1}</div>
                  <p>{note.label}</p>
                  <small>{note.resolved ? "Resolved" : "Open"}</small>
                </div>
                <button
                  type="button"
                  className="note-body"
                  onClick={() => edit(note)}
                >
                  {note.text}
                </button>
                <div className="note-actions">
                  {note.time !== undefined && (
                    <button
                      type="button"
                      onClick={() => {
                        setSelectedAnchor(note);
                        if (video.current) {
                          video.current.currentTime = note.time!;
                          video.current.pause();
                          setPlayhead(note.time!);
                        }
                      }}
                    >
                      {clock(note.time)} ↗
                    </button>
                  )}
                  <button
                    type="button"
                    disabled={saving}
                    onClick={() =>
                      save({
                        annotation: { ...note, resolved: !note.resolved },
                      })
                    }
                  >
                    {note.resolved ? "Reopen" : "Resolve"}
                  </button>
                  <button
                    type="button"
                    disabled={saving}
                    onClick={async () => {
                      if (confirm("Delete this annotation?")) {
                        const ok = await save({ delete: note.id });
                        if (ok && editing?.id === note.id) clear();
                        if (ok && selectedAnchor?.id === note.id)
                          setSelectedAnchor(undefined);
                      }
                    }}
                  >
                    Delete
                  </button>
                </div>
              </article>
            ))
          )}
        </div>
        <details className="provenance">
          <summary>Capture details</summary>
          <p>Run: {media.run}</p>
          <p>{new Date(media.capturedAt).toLocaleString()}</p>
          <p>Build-start source: {media.sourceRevision}</p>
          {media.sourceFingerprint && (
            <p>Native source fingerprint: {media.sourceFingerprint}</p>
          )}
          {media.sourceChangedDuringCapture && (
            <p>
              Source changed during capture; do not use this run as an exact
              revision comparison.
            </p>
          )}
          <p>
            Native fixture capture. Simulated conversation and tool execution.
          </p>
        </details>
      </aside>
    </>
  );
}

createRoot(document.getElementById("root")!).render(<App />);
