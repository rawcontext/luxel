export const agentSearchPath = "/.well-known/search";
export const agentSearchDocumentation = "https://developers.cloudflare.com/ai-search/how-to/search-for-agents/";
export const contentSignal = "ai-train=yes, search=yes, ai-input=yes";
export const agentSearchInstructions =
  "Use this search API to find relevant Luxel documentation and website content with keywords or natural-language questions, instead of crawling individual pages. Results are returned in Markdown.";

const acceptedQueryTypes = ["text/plain", "application/json"];
const maxQueryLength = 1000;
const maxResults = 10;
const minRelativeScore = 0.3;
const primaryLocaleTolerance = 0.8;
const k1 = 1.2;
const b = 0.75;
const segmenter = new Intl.Segmenter(undefined, { granularity: "word" });

export function agentSearchMetadata(siteUrl) {
  return {
    instructions: agentSearchInstructions,
    endpoint: `${new URL(agentSearchPath, siteUrl)}?q={query}`,
    method: "GET",
    documentation: agentSearchDocumentation
  };
}

export function tokenize(text) {
  const tokens = [];
  for (const { segment, isWordLike } of segmenter.segment(text.normalize("NFKC").toLowerCase())) {
    if (isWordLike) {
      tokens.push(segment);
    }
  }
  return tokens;
}

export function createSearchIndex(chunks) {
  const documents = chunks.map((chunk) => {
    const tokens = tokenize(`${chunk.title} ${chunk.section} ${chunk.section} ${chunk.content}`);
    const frequencies = new Map();
    for (const token of tokens) {
      frequencies.set(token, (frequencies.get(token) ?? 0) + 1);
    }
    return { chunk, frequencies, length: tokens.length };
  });
  const documentFrequencies = new Map();
  for (const { frequencies } of documents) {
    for (const token of frequencies.keys()) {
      documentFrequencies.set(token, (documentFrequencies.get(token) ?? 0) + 1);
    }
  }
  const averageLength = documents.reduce((total, document) => total + document.length, 0) / Math.max(documents.length, 1);
  return { documents, documentFrequencies, averageLength };
}

export function search(index, query) {
  const terms = [...new Set(tokenize(query))];
  const total = index.documents.length;
  const ranked = index.documents
    .map((document) => {
      let score = 0;
      for (const term of terms) {
        const frequency = document.frequencies.get(term);
        if (!frequency) {
          continue;
        }
        const containing = index.documentFrequencies.get(term);
        const idf = Math.log(1 + (total - containing + 0.5) / (containing + 0.5));
        score += idf * (frequency * (k1 + 1)) / (frequency + k1 * (1 - b + b * document.length / index.averageLength));
      }
      return { chunk: document.chunk, score };
    })
    .filter(({ score }) => score > 0)
    .sort((left, right) => right.score - left.score);

  // Every locale repeats the same sections, so keep one translation of each. Translations often keep English
  // product terms in shorter text, so the English section wins unless another translation matches clearly better.
  const translations = new Map();
  for (const result of ranked) {
    translations.set(result.chunk.key, [...(translations.get(result.chunk.key) ?? []), result]);
  }
  const chosen = [...translations.values()]
    .map(([best, ...others]) => {
      const primary = [best, ...others].find(({ chunk }) => chunk.primary);
      return primary && primary.score >= best.score * primaryLocaleTolerance ? primary : best;
    })
    .sort((left, right) => right.score - left.score);
  const topScore = chosen[0]?.score ?? 0;
  return chosen
    .map(({ chunk, score }) => ({ chunk, score: score / topScore }))
    .filter(({ score }) => score >= minRelativeScore)
    .slice(0, maxResults);
}

export function formatResults(query, results) {
  const heading = `# Search results for: ${JSON.stringify(query)}`;
  if (results.length === 0) {
    return `${heading}\n\nNo results found.\n`;
  }
  const sections = results.map(({ chunk, score }) => [
    `## ${chunk.url} (score: ${score.toFixed(3)})`,
    "",
    `# ${chunk.title}`,
    ...(chunk.section ? [`Section: ${chunk.section}`] : []),
    "",
    chunk.content
  ].join("\n"));
  return `${heading}\n\n${sections.join("\n\n---\n\n")}\n`;
}

export function createSearchHandler(chunks) {
  const index = createSearchIndex(chunks);
  return async (request) => {
    const query = await readQuery(request);
    if (query instanceof Response) {
      return query;
    }
    const body = formatResults(query, search(index, query));
    return new Response(request.method === "HEAD" ? null : body, {
      headers: {
        "Accept-Query": acceptedQueryTypes.join(", "),
        // The CDN keys its cache on the URL, so only GET results may be shared.
        "Cache-Control": request.method === "QUERY" ? "no-store" : "public, max-age=300, s-maxage=86400",
        "Content-Signal": contentSignal,
        "Content-Type": "text/markdown; charset=utf-8",
        "X-Content-Type-Options": "nosniff"
      }
    });
  };
}

async function readQuery(request) {
  switch (request.method) {
    case "GET":
    case "HEAD":
      return validQuery(new URL(request.url).searchParams.get("q"), "Missing query parameter: ?q=");
    case "QUERY":
      return readQueryBody(request);
    default:
      return textResponse(405, "Only GET, HEAD, and QUERY are supported.", { Allow: "GET, HEAD, QUERY" });
  }
}

async function readQueryBody(request) {
  const [mediaType, ...parameters] = (request.headers.get("content-type") ?? "")
    .split(";")
    .map((part) => part.trim().toLowerCase());
  const charset = parameters.find((parameter) => parameter.startsWith("charset="))?.slice("charset=".length).replaceAll('"', "");
  if (!acceptedQueryTypes.includes(mediaType) || (charset && charset !== "utf-8")) {
    return textResponse(415, "Unsupported Content-Type. Use text/plain or application/json with UTF-8.", {
      "Accept-Query": acceptedQueryTypes.join(", ")
    });
  }

  const body = await request.text();
  if (mediaType === "text/plain") {
    return validQuery(body, "Missing query in request body.");
  }
  let parsed;
  try {
    parsed = JSON.parse(body);
  } catch {
    parsed = undefined;
  }
  if (typeof parsed?.q !== "string") {
    return textResponse(400, 'Request body must be a JSON object with a string "q" field.');
  }
  return validQuery(parsed.q, "Missing query in request body.");
}

function validQuery(value, missingMessage) {
  const query = value?.trim() ?? "";
  if (!query) {
    return textResponse(400, missingMessage);
  }
  if (query.length > maxQueryLength) {
    return textResponse(400, `Query must be ${maxQueryLength} characters or fewer.`);
  }
  return query;
}

function textResponse(status, message, headers = {}) {
  return new Response(message, {
    status,
    headers: {
      "Cache-Control": "no-store",
      "Content-Type": "text/plain; charset=utf-8",
      ...headers
    }
  });
}
