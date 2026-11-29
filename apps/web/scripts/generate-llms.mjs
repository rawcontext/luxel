#!/usr/bin/env node
import { copyFile, mkdir, readdir, readFile, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

import * as cheerio from "cheerio";
import TurndownService from "turndown";
import { gfm } from "turndown-plugin-gfm";

import { agentSearchMetadata, agentSearchPath, contentSignal } from "../src/agents/search.mjs";

const siteUrl = process.env.LUXEL_SITE_URL ?? "https://luxel.media";
const appRoot = path.resolve(fileURLToPath(new URL("..", import.meta.url)));
const distDir = path.join(appRoot, "dist");
const outputDirs = await existingOutputDirs([
  path.join(distDir, "client"),
  distDir,
  path.join(appRoot, ".vercel", "output", "static")
]);
const primaryOutputDir = outputDirs[0] ?? distDir;
const vercelOutputDir = path.join(appRoot, ".vercel", "output");
const agentSearch = agentSearchMetadata(siteUrl);

const projectSummary =
  "Luxel is a Mac menu bar recorder for screen capture, replay buffer clips, local transcripts, command-line automation, and polished exports.";
const localizedLocales = [
  "de",
  "es",
  "fr",
  "it",
  "ja",
  "ko",
  "vi",
  "zh-Hans",
  "pt-BR",
  "pt-PT"
];
const publicPages = [
  { path: "/", changefreq: "weekly", priority: "1.0" },
  { path: "/docs", changefreq: "weekly", priority: "0.8" },
  { path: "/support", changefreq: "monthly", priority: "0.6" },
  { path: "/privacy", changefreq: "monthly", priority: "0.6" }
];

const turndown = new TurndownService({
  bulletListMarker: "-",
  codeBlockStyle: "fenced",
  headingStyle: "atx",
  hr: "---",
  strongDelimiter: "**"
});

turndown.use(gfm);

const pages = await renderedPages(primaryOutputDir);
const docsPage = pages.find((page) => page.dir === "docs");

if (!docsPage) {
  throw new Error(`Could not find the documentation page in ${primaryOutputDir}`);
}

const docsMarkdown = docsPage.markdown;

const llmsIndex = normalizeMarkdown(`# Luxel

> ${projectSummary}

## Documentation

- [Luxel documentation](${siteUrl}/docs): Canonical human-readable documentation for installation, permissions, capture, replay buffer, editing, export, transcripts, CLI, automation, localization, settings, and troubleshooting.
- [Complete Luxel documentation Markdown](${siteUrl}/llms-full.txt): Complete text of the Luxel documentation.
- [Search Luxel for agents](${siteUrl}${agentSearchPath}?q={query}): Markdown search results across the Luxel website and documentation. Send \`GET\` with a \`q\` parameter, or an HTTP \`QUERY\` request with a \`text/plain\` or \`application/json\` body.
- [Install the Luxel CLI](${siteUrl}/cli/install.sh): Shell installer for the standalone Luxel command.
- [Luxel CLI source and installation](https://github.com/rawcontext/luxel/tree/master/apps/cli): Rust command-line client in the Luxel monorepo, with installation and development instructions.

## Website

- [Luxel marketing site](${siteUrl}/): Product overview, feature summary, screenshots, and CLI demo.
- [Luxel support](${siteUrl}/support): Contact form for bug reports, feature requests, and support questions.
- [Luxel privacy policy](${siteUrl}/privacy): Privacy policy for the Luxel Mac app and marketing website.
`);

const llmsFull = normalizeMarkdown(`# Luxel Documentation

> Luxel installation, capture, editing, export, transcription, CLI, and troubleshooting documentation.

${docsMarkdown}
`);

const sitemapUrls = [
  ...publicPages,
  ...localizedLocales.flatMap((locale) => publicPages.map((page) => ({
    ...page,
    path: page.path === "/" ? `/${locale}/` : `/${locale}${page.path}`
  }))),
  { path: "/llms.txt", changefreq: "weekly", priority: "0.4" },
  { path: "/llms-full.txt", changefreq: "weekly", priority: "0.4" }
];

const sitemap = buildSitemap(sitemapUrls, siteUrl);

await Promise.all(outputDirs.flatMap(async (outputDir) => {
  await mkdir(outputDir, { recursive: true });
  return Promise.all([
    writeFile(path.join(outputDir, "llms.txt"), `${llmsIndex}\n`, "utf8"),
    writeFile(path.join(outputDir, "llms-full.txt"), `${llmsFull}\n`, "utf8"),
    writeFile(path.join(outputDir, "sitemap.xml"), `${sitemap}\n`, "utf8"),
    ...pages.map(async (page) => {
      const pageDir = path.join(outputDir, page.dir);
      if (await isFile(path.join(pageDir, "index.html"))) {
        await writeFile(path.join(pageDir, "index.md"), `${frontMatter(page)}\n\n${page.markdown}\n`, "utf8");
      }
    })
  ]);
}));

if (await isDirectory(path.join(vercelOutputDir, "functions"))) {
  await writeAgentSearchFunction(pages.flatMap((page) => page.chunks));
  await addAgentRoutes(pages);
}

console.log(`Generated llms.txt, llms-full.txt, sitemap.xml, and ${pages.length} Markdown pages in ${outputDirs.length} output director${outputDirs.length === 1 ? "y" : "ies"}`);

async function renderedPages(root) {
  const entries = (await readdir(root, { recursive: true }))
    .filter((entry) => path.basename(entry) === "index.html")
    .sort();

  return Promise.all(entries.map(async (entry) => {
    const htmlPath = path.join(root, entry);
    const $ = cheerio.load(await readFile(htmlPath, "utf8"));
    const docsContent = $(".docs-content").first();
    const content = docsContent.length > 0 ? docsContent : $("main").first();

    if (content.length === 0) {
      throw new Error(`Could not find page content in ${htmlPath}`);
    }

    const dir = path.dirname(entry) === "." ? "" : path.dirname(entry).split(path.sep).join("/");
    const page = {
      dir,
      url: $('link[rel="canonical"]').attr("href") ?? `${siteUrl}/${dir}`,
      title: $("title").first().text().trim(),
      description: $('meta[name="description"]').attr("content")?.trim() ?? ""
    };

    prepareContent($, content);
    page.markdown = toMarkdown(content);
    page.chunks = sectionChunks($, content, page);
    return page;
  }));
}

function prepareContent($, content) {
  content.find("script, style, noscript, svg, img, video, source, figure").remove();
  content.find(".docs-eyebrow").remove();
  content.find(".shortcut-keys").each((_, element) => {
    const labels = $(element)
      .find("kbd")
      .map((__, key) => $(key).attr("title") ?? $(key).text())
      .get()
      .map((label) => label.trim())
      .filter(Boolean);

    if (labels.length > 0) {
      $(element).replaceWith(`<code>${escapeHtml(labels.join("+"))}</code>`);
    }
  });
  content.find("kbd").each((_, element) => {
    const label = $(element).attr("title") ?? $(element).text();
    $(element).replaceWith(`<code>${escapeHtml(label.trim())}</code>`);
  });
}

function toMarkdown(content) {
  return normalizeMarkdown(turndown.turndown(content.html() ?? ""));
}

function sectionChunks($, content, page) {
  let parentHeading = "";
  const sections = content.find("h2, h3").map((index, heading) => {
    const text = $(heading).text().replace(/\s+/g, " ").trim();
    const isSubsection = heading.tagName === "h3";
    parentHeading = isSubsection ? parentHeading : text;
    $(heading).prepend(`LUXELSECTION${index}END `);
    return {
      anchor: $(heading).parent().closest("section[id], article[id]").attr("id") ?? $(heading).attr("id"),
      heading: isSubsection && parentHeading ? `${parentHeading} › ${text}` : text
    };
  }).get();
  const parts = toMarkdown(content).split(/^#{2,3} LUXELSECTION(\d+)END .*$/m);
  const pageKey = page.dir.replace(new RegExp(`^(?:${localizedLocales.join("|")})(?:/|$)`), "");
  const chunks = [];

  for (let index = 0; index < parts.length; index += 2) {
    const sectionIndex = index === 0 ? undefined : Number(parts[index - 1]);
    const section = sectionIndex === undefined ? undefined : sections[sectionIndex];
    const chunkContent = normalizeMarkdown(parts[index]);

    if (!chunkContent) {
      continue;
    }

    chunks.push({
      key: `${pageKey}#${sectionIndex ?? "intro"}`,
      primary: pageKey === page.dir,
      url: section?.anchor ? `${page.url}#${section.anchor}` : page.url,
      title: page.title,
      section: section?.heading ?? "",
      content: chunkContent
    });
  }

  return chunks;
}

function frontMatter(page) {
  return [
    "---",
    `title: ${JSON.stringify(page.title)}`,
    ...(page.description ? [`description: ${JSON.stringify(page.description)}`] : []),
    "agent:",
    ...Object.entries(agentSearch).map(([key, value]) => `  ${key}: ${JSON.stringify(value)}`),
    "---"
  ].join("\n");
}

async function writeAgentSearchFunction(chunks) {
  const functionsDir = path.join(vercelOutputDir, "functions");
  const functionDir = path.join(functionsDir, "agent-search.func");
  const agentsDir = path.join(appRoot, "src", "agents");
  const renderConfig = JSON.parse(await readFile(path.join(functionsDir, "_render.func", ".vc-config.json"), "utf8"));

  await mkdir(functionDir, { recursive: true });
  await Promise.all([
    copyFile(path.join(agentsDir, "search.mjs"), path.join(functionDir, "search.mjs")),
    copyFile(path.join(agentsDir, "search-function.mjs"), path.join(functionDir, "index.mjs")),
    writeFile(path.join(functionDir, "search-index.json"), JSON.stringify(chunks), "utf8"),
    writeFile(path.join(functionDir, ".vc-config.json"), `${JSON.stringify({
      runtime: renderConfig.runtime,
      handler: "index.mjs",
      launcherType: "Nodejs",
      maxDuration: renderConfig.maxDuration
    }, null, 2)}\n`, "utf8")
  ]);
}

async function addAgentRoutes(pages) {
  const configPath = path.join(vercelOutputDir, "config.json");
  const config = JSON.parse(await readFile(configPath, "utf8"));
  const filesystemIndex = config.routes.findIndex((route) => route.handle === "filesystem");
  const pagePattern = pages.map((page) => page.dir).filter(Boolean).map(escapeRegExp).join("|");
  const acceptsMarkdown = [{ type: "header", key: "accept", value: { re: "text/markdown" } }];
  const markdownHeaders = { "Content-Signal": contentSignal, "Content-Type": "text/markdown; charset=utf-8", Vary: "Accept" };

  if (filesystemIndex === -1) {
    throw new Error(`Could not find the filesystem route in ${configPath}`);
  }

  config.routes.splice(
    filesystemIndex,
    0,
    { src: `^${escapeRegExp(agentSearchPath)}/?$`, dest: "agent-search" },
    { src: `^/(?:${pagePattern})?/?$`, headers: { Vary: "Accept" }, continue: true },
    { src: "^/$", has: acceptsMarkdown, dest: "/index.md", headers: markdownHeaders, check: true },
    { src: `^/(${pagePattern})/?$`, has: acceptsMarkdown, dest: "/$1/index.md", headers: markdownHeaders, check: true }
  );
  await writeFile(configPath, `${JSON.stringify(config, null, "\t")}\n`, "utf8");
}

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

async function existingOutputDirs(candidates) {
  const seen = new Set();
  const dirs = [];

  for (const candidate of candidates) {
    if (seen.has(candidate)) {
      continue;
    }
    seen.add(candidate);

    if (await isDirectory(candidate)) {
      dirs.push(candidate);
    }
  }

  return dirs.length > 0 ? dirs : [distDir];
}

async function isDirectory(candidate) {
  try {
    return (await stat(candidate)).isDirectory();
  } catch {
    return false;
  }
}

async function isFile(candidate) {
  try {
    return (await stat(candidate)).isFile();
  } catch {
    return false;
  }
}

function normalizeMarkdown(value) {
  return value
    .replace(/\u00a0/g, " ")
    .replace(/[ \t]+\n/g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function escapeHtml(value) {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function buildSitemap(urls, baseUrl) {
  const origin = baseUrl.replace(/\/+$/, "");

  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">',
    ...urls.map(({ path: urlPath, changefreq, priority }) => [
      "  <url>",
      `    <loc>${escapeXml(`${origin}${urlPath}`)}</loc>`,
      `    <changefreq>${changefreq}</changefreq>`,
      `    <priority>${priority}</priority>`,
      "  </url>"
    ].join("\n")),
    "</urlset>"
  ].join("\n");
}

function escapeXml(value) {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}
