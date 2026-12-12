import { resolve, sep } from "node:path";
import page from "./index.html";
import comparison from "./compare.html";
import { storage } from "./storage";

const directory = resolve(import.meta.dir, "../../.lab-output/review");
const data = storage(directory);
const port = Number(process.env.REVIEW_PORT ?? 4111);
const host = `127.0.0.1:${port}`;
Bun.serve({
  hostname: "127.0.0.1",
  port,
  development: true,
  routes: { "/": page, "/compare": comparison },
  async fetch(request) {
    const url = new URL(request.url);
    if (request.headers.get("host") !== host)
      return new Response("Unexpected host", { status: 403 });
    if (request.method === "GET" && url.pathname === "/api/references") {
      const file = Bun.file(resolve(directory, "references.json"));
      return (await file.exists())
        ? new Response(file, { headers: { "Cache-Control": "no-store" } })
        : Response.json(
            { error: "Run import-references.py first" },
            { status: 404 },
          );
    }
    if (
      request.method === "GET" &&
      url.pathname.startsWith("/reference-media/")
    ) {
      const manifest = Bun.file(resolve(directory, "references.json"));
      if (!(await manifest.exists()))
        return new Response("Not found", { status: 404 });
      const references = (await manifest.json()) as {
        apps: { images: { file: string }[] }[];
      };
      const asset = references.apps
        .flatMap((a) => a.images)
        .find((i) => `/reference-media/${i.file}` === url.pathname);
      if (!asset) return new Response("Unknown reference", { status: 404 });
      const path = resolve(directory, asset.file);
      if (!path.startsWith(directory + sep))
        return new Response("Invalid path", { status: 400 });
      const file = Bun.file(path);
      return (await file.exists())
        ? new Response(file)
        : new Response("Missing reference", { status: 404 });
    }
    if (request.method === "GET" && url.pathname === "/api/catalog") {
      return Response.json(
        { media: data.media(), notebook: data.notebook() },
        { headers: { "Cache-Control": "no-store" } },
      );
    }
    if (request.method === "POST" && url.pathname === "/api/annotations") {
      if (request.headers.get("origin") !== `http://${host}`)
        return new Response("Unexpected origin", { status: 403 });
      const text = await request.text();
      if (text.length > 20000)
        return new Response("Request too large", { status: 413 });
      let input: unknown;
      try {
        input = JSON.parse(text);
      } catch {
        return new Response("Invalid JSON", { status: 400 });
      }
      const result = data.mutate(input);
      return Response.json(result.body, { status: result.status });
    }
    if (request.method === "GET" && url.pathname.startsWith("/media/")) {
      const asset = data
        .media()
        .find((m) => `/media/${m.file}` === url.pathname);
      if (!asset) return new Response("Unknown capture", { status: 404 });
      const path = resolve(directory, asset.file);
      if (!path.startsWith(directory + sep))
        return new Response("Invalid capture path", { status: 400 });
      const file = Bun.file(path);
      if (!(await file.exists()))
        return new Response("Capture is missing", { status: 404 });
      return new Response(file);
    }
    return new Response("Not found", { status: 404 });
  },
});
console.log(
  `Session review: http://${host}\nCaptures and annotations: ${directory}`,
);
