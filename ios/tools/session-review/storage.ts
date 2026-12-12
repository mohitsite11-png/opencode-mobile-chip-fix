import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { labels, type Annotation, type Media, type Notebook } from "./model";

// All notebook changes are synchronous within one server process. The revision
// rejects stale tabs; rename makes readers see either the old or new document.
export function storage(directory: string) {
  mkdirSync(directory, { recursive: true });
  const path = join(directory, "annotations.json");
  function notebook(): Notebook {
    try {
      return JSON.parse(readFileSync(path, "utf8"));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT")
        return { revision: 0, annotations: [] };
      throw error;
    }
  }
  function media(): Media[] {
    try {
      return JSON.parse(readFileSync(join(directory, "catalog.json"), "utf8"))
        .media;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
      throw error;
    }
  }
  function mutate(input: unknown): {
    status: number;
    body: Notebook | { error: string };
  } {
    if (!input || typeof input !== "object")
      return { status: 400, body: { error: "Invalid annotation request" } };
    const value = input as Record<string, unknown>;
    const current = notebook();
    if (value.revision !== current.revision)
      return {
        status: 409,
        body: {
          error:
            "Annotations changed in another tab. Your draft is preserved; refresh and save again.",
        },
      };
    if (typeof value.delete === "string") {
      if (!current.annotations.some((a) => a.id === value.delete))
        return { status: 404, body: { error: "Annotation no longer exists" } };
      current.annotations = current.annotations.filter(
        (a) => a.id !== value.delete,
      );
    } else {
      const note = value.annotation as Partial<Annotation> | undefined;
      const asset = media().find((m) => m.id === note?.mediaId);
      const fraction = (n: unknown) =>
        typeof n === "number" && Number.isFinite(n) && n >= 0 && n <= 1;
      if (
        !note ||
        !asset ||
        typeof note.id !== "string" ||
        !/^[a-zA-Z0-9-]{1,80}$/.test(note.id) ||
        typeof note.text !== "string" ||
        !note.text.trim() ||
        note.text.length > 10000 ||
        !labels.includes(note.label!) ||
        typeof note.resolved !== "boolean" ||
        ((note.x !== undefined || note.y !== undefined) &&
          !(fraction(note.x) && fraction(note.y))) ||
        (note.time !== undefined &&
          (asset.kind !== "video" ||
            typeof note.time !== "number" ||
            !Number.isFinite(note.time) ||
            note.time < 0))
      ) {
        return {
          status: 400,
          body: {
            error:
              "Invalid annotation. Choose a capture, label, and nonempty note.",
          },
        };
      }
      const existing = current.annotations.find((a) => a.id === note.id);
      if (value.mode === "update" && !existing)
        return {
          status: 404,
          body: {
            error:
              "This annotation was deleted. Cancel the editor to begin a new note.",
          },
        };
      if (existing && existing.mediaId !== note.mediaId)
        return {
          status: 400,
          body: { error: "An annotation cannot move between captures" },
        };
      const saved: Annotation = {
        id: note.id,
        mediaId: asset.id,
        text: note.text.trim(),
        label: note.label!,
        resolved: note.resolved,
        ...(note.x === undefined ? {} : { x: note.x, y: note.y }),
        ...(note.time === undefined ? {} : { time: note.time }),
        updatedAt: new Date().toISOString(),
      };
      current.annotations = [
        ...current.annotations.filter((a) => a.id !== saved.id),
        saved,
      ];
    }
    current.revision++;
    const temporary = `${path}.tmp`;
    writeFileSync(temporary, JSON.stringify(current, null, 2) + "\n");
    renameSync(temporary, path);
    return { status: 200, body: notebook() };
  }
  return { notebook, media, mutate };
}
