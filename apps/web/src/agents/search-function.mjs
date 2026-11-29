import { readFile } from "node:fs/promises";

import { createSearchHandler } from "./search.mjs";

const chunks = JSON.parse(await readFile(new URL("./search-index.json", import.meta.url), "utf8"));

export default { fetch: createSearchHandler(chunks) };
