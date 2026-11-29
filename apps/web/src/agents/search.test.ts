import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

import { agentSearchMetadata, createSearchHandler } from "./search.mjs";

const webRoot = path.resolve(import.meta.dir, "../..");
const vercelOutput = path.join(webRoot, ".vercel/output");
const endpoint = "https://luxel.media/.well-known/search";
const chunks = [
  {
    key: "docs#replay-buffer",
    primary: true,
    url: "https://luxel.media/docs#replay-buffer",
    title: "Luxel Documentation",
    section: "Replay buffer",
    content: "Keep the last minutes of screen activity and clip the replay buffer."
  },
  {
    key: "docs#replay-buffer",
    url: "https://luxel.media/de/docs#replay-buffer",
    title: "Luxel Dokumentation",
    section: "Wiederholungspuffer",
    content: "Behalte den Replay Buffer und speichere den Wiederholungspuffer als Clip."
  },
  {
    key: "docs#cli",
    primary: true,
    url: "https://luxel.media/docs#cli",
    title: "Luxel Documentation",
    section: "Command line",
    content: "Run luxel record from Terminal."
  }
];
const handle = createSearchHandler(chunks);

describe("agent search endpoint", () => {
  test("returns ranked Markdown results for GET", async () => {
    const response = await handle(new Request(`${endpoint}?q=replay+buffer`));
    const body = await response.text();
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toBe("text/markdown; charset=utf-8");
    expect(response.headers.get("accept-query")).toBe("text/plain, application/json");
    expect(response.headers.get("content-signal")).toBe("ai-train=yes, search=yes, ai-input=yes");
    expect(body).toStartWith('# Search results for: "replay buffer"\n\n## https://luxel.media/docs#replay-buffer (score: 1.000)\n\n# Luxel Documentation\nSection: Replay buffer\n');
    expect(body).not.toContain("https://luxel.media/docs#cli");
  });

  test("keeps the best-matching translation of a section", async () => {
    const body = await (await handle(new Request(`${endpoint}?q=Wiederholungspuffer`))).text();
    expect(body).toContain("## https://luxel.media/de/docs#replay-buffer");
    expect(body).not.toContain("## https://luxel.media/docs#replay-buffer");
  });

  test("prefers the English section when a translation matches about as well", async () => {
    const body = await (await handle(new Request(`${endpoint}?q=replay+buffer`))).text();
    expect(body).toContain("## https://luxel.media/docs#replay-buffer");
    expect(body).not.toContain("## https://luxel.media/de/docs#replay-buffer");
  });

  test("accepts QUERY with plain text and JSON bodies", async () => {
    for (const [contentType, body] of [
      ["text/plain", "how do I use the command line?"],
      ["application/json; charset=utf-8", JSON.stringify({ q: "command line" })]
    ]) {
      const response = await handle(new Request(endpoint, { method: "QUERY", headers: { "Content-Type": contentType }, body }));
      expect(response.status).toBe(200);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.text()).toContain("## https://luxel.media/docs#cli (score: 1.000)");
    }
  });

  test("reports when nothing matches", async () => {
    expect(await (await handle(new Request(`${endpoint}?q=zebra`))).text()).toBe('# Search results for: "zebra"\n\nNo results found.\n');
  });

  test("rejects invalid requests", async () => {
    const cases: [Request, number, Record<string, string>][] = [
      [new Request(endpoint), 400, {}],
      [new Request(`${endpoint}?q=${"a".repeat(1001)}`), 400, {}],
      [new Request(endpoint, { method: "QUERY", headers: { "Content-Type": "application/xml" }, body: "<q/>" }), 415, { "accept-query": "text/plain, application/json" }],
      [new Request(endpoint, { method: "QUERY", headers: { "Content-Type": "application/json" }, body: "{" }), 400, {}],
      [new Request(endpoint, { method: "QUERY", headers: { "Content-Type": "text/plain" }, body: " " }), 400, {}],
      [new Request(endpoint, { method: "POST", body: "q" }), 405, { allow: "GET, HEAD, QUERY" }]
    ];
    for (const [request, status, headers] of cases) {
      const response = await handle(request);
      expect(response.status).toBe(status);
      for (const [name, value] of Object.entries(headers)) {
        expect(response.headers.get(name)).toBe(value);
      }
    }
  });
});

describe("agent search build output", () => {
  test("advertises the search endpoint on every page", () => {
    const metadata = agentSearchMetadata("https://luxel.media");
    expect(metadata.endpoint).toBe("https://luxel.media/.well-known/search?q={query}");
    for (const page of ["index.html", "docs/index.html", "ja/support/index.html"]) {
      const html = readFileSync(path.join(webRoot, "dist/client", page), "utf8");
      expect(html).toContain('<meta name="agent:endpoint" content="https://luxel.media/.well-known/search?q={query}">');
      expect(html).toContain('<meta name="agent:method" content="GET">');
    }
  });

  test("publishes a Markdown twin with agent front matter for every page", () => {
    for (const output of ["dist/client", ".vercel/output/static"]) {
      const markdown = readFileSync(path.join(webRoot, output, "de/docs/index.md"), "utf8");
      expect(markdown).toStartWith("---\ntitle: ");
      expect(markdown).toContain('agent:\n  instructions: "Use this search API');
      expect(markdown).toContain('  endpoint: "https://luxel.media/.well-known/search?q={query}"');
    }
  });

  test("routes search and Markdown negotiation before static files", () => {
    const { routes } = JSON.parse(readFileSync(path.join(vercelOutput, "config.json"), "utf8"));
    const filesystem = routes.findIndex((route: { handle?: string }) => route.handle === "filesystem");
    const search = routes.findIndex((route: { dest?: string }) => route.dest === "agent-search");
    const markdown = routes.find((route: { dest?: string }) => route.dest === "/$1/index.md");
    expect(search).toBeGreaterThan(-1);
    expect(search).toBeLessThan(filesystem);
    expect(new RegExp(routes[search].src).test("/.well-known/search")).toBe(true);
    expect(new RegExp(markdown.src).test("/pt-BR/privacy")).toBe(true);
    expect(new RegExp(markdown.src).test("/llms.txt")).toBe(false);
    expect(markdown.headers["Content-Signal"]).toBe("ai-train=yes, search=yes, ai-input=yes");
  });

  test("serves the generated index from the search function", async () => {
    const functionModule = await import(path.join(vercelOutput, "functions/agent-search.func/index.mjs"));
    const response = await functionModule.default.fetch(new Request(`${endpoint}?q=replay+buffer`));
    expect(response.status).toBe(200);
    expect(await response.text()).toContain("(score: 1.000)");
  });
});
