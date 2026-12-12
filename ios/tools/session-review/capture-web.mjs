#!/usr/bin/env bun
// Capture the real V2 app using its own isolated API test transport.
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { execFileSync } from "node:child_process";
import { mkdir, readFile, writeFile, rename } from "node:fs/promises";

const root = resolve(import.meta.dir, "../..");
const checkout = resolve(process.env.OPENCODE_SOURCE ?? `${root}/../opencode`);
const baseURL = process.env.OPENCODE_WEB_URL ?? "http://127.0.0.1:4112";
process.env.PLAYWRIGHT_BASE_URL = baseURL;
process.env.PLAYWRIGHT_SERVER_HOST = "127.0.0.1";
process.env.PLAYWRIGHT_SERVER_PORT = "4096";
const require = createRequire(`${checkout}/packages/app/package.json`);
const { chromium, expect } = require("@playwright/test");
const { mockOpenCodeServer } = await import(
  `${checkout}/packages/app/e2e/utils/mock-server.ts`
);
const states = JSON.parse(
  execFileSync("python3", [`${import.meta.dir}/export-fixtures.py`], {
    encoding: "utf8",
  }),
);
const requested = process.argv[2]?.replace(/^session\//, "");
if (requested && !states.some((state) => state.id === requested))
  throw Error(`Unknown state: ${requested}`);
const revision = execFileSync("git", ["-C", checkout, "rev-parse", "HEAD"], {
  encoding: "utf8",
}).trim();
const dirty = Boolean(
  execFileSync("git", ["-C", checkout, "status", "--porcelain"], {
    encoding: "utf8",
  }).trim(),
);
const run = `web-${new Date().toISOString().replace(/[:.]/g, "-")}`;
const output = resolve(root, ".lab-output/review", run);
await mkdir(output, { recursive: true });
await writeFile(`${output}/fixtures.json`, JSON.stringify(states, null, 2));
const provider = {
  all: [
    {
      id: "fixture",
      name: "Fixture",
      models: {
        "fixture-model": {
          id: "fixture-model",
          name: "Fixture model",
          limit: { context: 200000, output: 32000 },
        },
      },
    },
  ],
  connected: ["fixture"],
  default: { providerID: "fixture", modelID: "fixture-model" },
};
const timestamp = 1789440000000;
function messages(rows, running) {
  return rows.map((row, index) => ({
    ...row,
    time: {
      created: timestamp + index * 1000,
      ...(row.type === "assistant" && !running
        ? { completed: timestamp + index * 1000 + 900 }
        : {}),
    },
    ...(row.type === "assistant"
      ? {
          model: { id: "fixture-model", providerID: "fixture" },
          agent: "build",
          cost: 0,
          tokens: {
            input: 100,
            output: 200,
            reasoning: 0,
            cache: { read: 0, write: 0 },
          },
          content: row.content.map((part) =>
            part.type === "tool"
              ? {
                  ...part,
                  state: {
                    ...part.state,
                    metadata: {
                      ...part.state.metadata,
                      ...(part.state.status === "running"
                        ? {
                            output: (part.state.content ?? [])
                              .filter((item) => item.type === "text")
                              .map((item) => item.text)
                              .join("\n"),
                          }
                        : {}),
                    },
                  },
                  time: {
                    created: timestamp,
                    ran: timestamp,
                    ...(part.state.status === "completed"
                      ? { completed: timestamp + 1000 }
                      : {}),
                  },
                }
              : part,
          ),
        }
      : {}),
  }));
}
const browser = await chromium.launch({
  headless: true,
  ...(process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE
    ? { executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE }
    : {}),
});
const media = [];
try {
  for (const state of states.filter(
    (state) => !requested || state.id === requested,
  )) {
    for (const appearance of ["light", "dark"]) {
      const context = await browser.newContext({
        viewport: { width: 1440, height: 1000 },
        colorScheme: appearance,
        locale: "en-US",
      });
      const page = await context.newPage();
      const errors = [];
      page.on("pageerror", (error) => errors.push(error.message));
      const requestState = state.id === "permission" || state.id === "question";
      const sessionID = requestState
        ? "ses_approval_child"
        : "ses_approval_root";
      await mockOpenCodeServer(page, {
        provider,
        directory: state.directory,
        project: state.project,
        sessions: state.sessions,
        permissions: state.permissions,
        forms: state.forms,
        sessionStatus: state.active,
        pageMessages: (id) => ({
          items: messages(state.messages[id] ?? [], Boolean(state.active[id])),
        }),
        message: (id, messageID) =>
          messages(state.messages[id] ?? [], Boolean(state.active[id])).find(
            (row) => row.id === messageID,
          ),
      });
      await page.addInitScript(
        ({ directory }) => {
          localStorage.setItem(
            "opencode.global.dat:server",
            JSON.stringify({
              projects: { local: [{ worktree: directory, expanded: true }] },
              lastProject: { local: directory },
            }),
          );
          localStorage.setItem(
            "settings.v3",
            JSON.stringify({
              general: {
                shellToolPartsExpanded: false,
                editToolPartsExpanded: true,
                showReasoningSummaries: true,
              },
            }),
          );
        },
        { directory: state.directory },
      );
      const server = Buffer.from("http://127.0.0.1:4096").toString("base64url");
      await page.goto(`${baseURL}/server/${server}/session/${sessionID}`);
      try {
        await expect(page.locator("[data-session-title]").first()).toBeVisible({
          timeout: 60000,
        });
        if (state.id === "permission")
          await expect(
            page.getByRole("button", { name: /allow once/i }),
          ).toBeVisible({ timeout: 20000 });
        else if (state.id === "question")
          await expect(
            page.getByText("How should we handle approval requests?", {
              exact: true,
            }),
          ).toBeVisible({ timeout: 20000 });
        else
          await expect(
            page.getByRole("textbox", { name: "Prompt" }),
          ).toBeVisible({ timeout: 20000 });
        await page.evaluate(() => document.fonts.ready);
        if (!requestState) {
          const marker =
            state.id === "history"
              ? "History message 240"
              : state.id === "long"
              ? "Detail 12"
              : state.id === "complete"
                ? "Ready to review"
                : state.id === "error"
                  ? "The layout check failed."
                  : "I found the layout issue in";
          await expect(
            page.getByText(marker, { exact: false }).first(),
          ).toBeVisible({ timeout: 20000 });
        }
        for (const phase of ["start", "end"]) {
          if (phase === "end" && state.id === "intro") {
            await page
              .getByRole("textbox", { name: "Prompt" })
              .fill("How does the composer feel?");
          }
          if (phase === "end" && state.id === "question") {
            await page
              .getByText("Use native controls", { exact: true })
              .click();
            await page
              .getByRole("button", { name: "Next", exact: true })
              .click();
            await expect(
              page.getByText("What should we verify?", { exact: true }),
            ).toBeVisible();
            await page
              .locator(
                'button[data-slot="question-option"][data-custom="true"]',
              )
              .click();
            await page
              .locator('[data-slot="question-custom-input"]')
              .fill("Spacing, keyboard behavior, and tool readability");
          }
          if (
            phase === "end" &&
            ["tool-running", "tool-completed", "error", "subagent"].includes(state.id)
          ) {
            // The web timeline has a tool-group disclosure around the tool's
            // own disclosure. Open both before calling this the detail state.
            for (let depth = 0; depth < 3; depth++) {
              const trigger = page
                .locator(
                  '[data-slot="collapsible-trigger"][aria-expanded="false"]',
                )
                .filter({
                  hasText: /shell|sessionlayouttests|check session layout|agent/i,
                })
                .last();
              if (!(await trigger.count())) break;
              await trigger.click();
            }
          }
          const filename = `${state.id}-${appearance}-${phase}.png`;
          if (phase === "end" && state.id === "subagent") {
            await expect(page.locator('[data-component="task-tool-card"]')).toBeVisible();
          }
          await expect(
            page.locator("[data-session-title]").first(),
          ).toBeVisible();
          await expect(
            page.getByText("Something went wrong", { exact: true }),
          ).toHaveCount(0);
          if (
            phase === "end" &&
            ["tool-running", "tool-completed"].includes(state.id)
          ) {
            await expect(
              page.getByText("Building fixture…", { exact: false }).first(),
            ).toBeVisible();
          }
          await page.screenshot({ path: `${output}/${filename}` });
          media.push({
            id: `${run}-${state.id}-${appearance}-${phase}`,
            platform: "web",
            checkpoint: state.id,
            title: `OpenCode web · ${state.title}`,
            appearance,
            kind: "image",
            file: `${run}/${filename}`,
            run,
            capturedAt: new Date().toISOString(),
            sourceRevision: revision,
            sourceDirty: dirty,
            device: "Web · 1440 × 1000",
            referenceSession: sessionID,
            fixtureNote: requestState
              ? "Same child request; web opened on child, iOS reviews it from parent."
              : "Same native fixture content; required web message timing/model metadata supplied.",
          });
        }
        if (errors.length) throw Error(errors.join("\n"));
        console.log(`Captured session/${state.id} · ${appearance}`);
      } catch (error) {
        await page.screenshot({
          path: `${output}/failure-${state.id}-${appearance}.png`,
        });
        await writeFile(
          `${output}/failure.txt`,
          `${error}\n${errors.join("\n")}\n${await page.locator("body").innerText()}`,
        );
        throw error;
      } finally {
        await context.close();
      }
    }
  }
} finally {
  await browser.close();
}
const catalogPath = resolve(root, ".lab-output/review/catalog.json");
const existing = JSON.parse(await readFile(catalogPath, "utf8"));
await writeFile(
  `${catalogPath}.web-tmp`,
  JSON.stringify({ media: [...media, ...existing.media] }, null, 2),
);
await rename(`${catalogPath}.web-tmp`, catalogPath);
console.log(
  `Published ${media.length} actual V2 web captures (${revision.slice(0, 7)})`,
);
