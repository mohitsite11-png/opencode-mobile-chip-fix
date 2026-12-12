import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { storage } from "./storage";

const directories: string[] = [];
function fixture() {
  const path = mkdtempSync(join(tmpdir(), "session-review-"));
  directories.push(path);
  writeFileSync(
    join(path, "catalog.json"),
    JSON.stringify({
      media: [
        { id: "shot", kind: "image" },
        { id: "clip", kind: "video" },
      ],
    }),
  );
  return { path, data: storage(path) };
}
afterEach(() => {
  for (const path of directories.splice(0))
    rmSync(path, { recursive: true, force: true });
});
const note = {
  id: "test-note",
  mediaId: "shot",
  text: "The composer overlaps this line",
  label: "Composer",
  resolved: false,
  x: 0.3,
  y: 0.8,
};

test("persists pin coordinates and rejects a stale tab without losing the saved note", () => {
  const { path, data } = fixture();
  expect(data.mutate({ revision: 0, annotation: note }).status).toBe(200);
  const reloaded = storage(path);
  expect(reloaded.notebook().annotations[0]).toMatchObject(note);
  expect(
    reloaded.mutate({
      revision: 0,
      annotation: { ...note, text: "stale edit" },
    }).status,
  ).toBe(409);
  expect(
    JSON.parse(readFileSync(join(path, "annotations.json"), "utf8"))
      .annotations[0].text,
  ).toBe(note.text);
  expect(
    reloaded.mutate({ revision: 1, annotation: { ...note, resolved: true } })
      .status,
  ).toBe(200);
  expect(reloaded.notebook().annotations[0].resolved).toBe(true);
  expect(reloaded.mutate({ revision: 2, delete: note.id }).status).toBe(200);
  expect(storage(path).notebook()).toEqual({ revision: 3, annotations: [] });
});

test("anchors stay with the captured asset and video timestamps roundtrip", () => {
  const { data } = fixture();
  expect(
    data.mutate({ revision: 0, annotation: { ...note, time: 1 } }).status,
  ).toBe(400);
  expect(
    data.mutate({
      revision: 0,
      annotation: { ...note, mediaId: "clip", time: 1.25 },
    }).status,
  ).toBe(200);
  expect(data.notebook().annotations[0].time).toBe(1.25);
  expect(data.mutate({ revision: 1, annotation: note }).status).toBe(400);
  expect(
    data.mutate({ revision: 1, annotation: { ...note, id: "bad-point", x: 2 } })
      .status,
  ).toBe(400);
  expect(
    data.mutate({
      revision: 1,
      annotation: { ...note, id: "unknown", mediaId: "missing" },
    }).status,
  ).toBe(400);
  expect(
    data.mutate({
      revision: 1,
      mode: "update",
      annotation: { ...note, id: "deleted" },
    }).status,
  ).toBe(404);
});

test("retrying the same creation ID does not duplicate a committed annotation", () => {
  const { data } = fixture();
  expect(
    data.mutate({ revision: 0, mode: "create", annotation: note }).status,
  ).toBe(200);
  // Simulate a lost response followed by a refreshed revision and identical retry.
  expect(
    data.mutate({ revision: 1, mode: "create", annotation: note }).status,
  ).toBe(200);
  expect(data.notebook().annotations).toHaveLength(1);
  expect(data.notebook().annotations[0].id).toBe(note.id);
});

test("corrupt notebook is reported rather than silently replaced", () => {
  const { path, data } = fixture();
  writeFileSync(join(path, "annotations.json"), "broken json");
  expect(() => data.mutate({ revision: 0, annotation: note })).toThrow();
  expect(readFileSync(join(path, "annotations.json"), "utf8")).toBe(
    "broken json",
  );
});
