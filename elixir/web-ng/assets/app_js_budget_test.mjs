// Holds the size of what every page must download before app.js can run, and
// checks that the root layout's preload list names exactly those files.
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { gzipSync } from "node:zlib";

// About a third above the size when code splitting landed (185 KB).
const BUDGET_GZIP_BYTES = 250_000;

const root = process.argv[2];
const publicPath = "/assets/js/";
const read = (url) => fs.readFileSync(path.join(root, url.slice(publicPath.length)));

const loaded = new Map();
function visit(url) {
  if (loaded.has(url)) return;
  const source = read(url);
  loaded.set(url, gzipSync(source).length);
  for (const [, imported] of source
    .toString()
    .matchAll(/(?:\bfrom|\bimport)"(\/assets\/js\/chunks\/[^"]+\.js)"/g)) {
    visit(imported);
  }
}
visit(`${publicPath}app.js`);

const chunks = [...loaded.keys()].filter((url) => url !== `${publicPath}app.js`).sort();
assert.ok(chunks.length > 0, "app.js imports no chunks: is code splitting off?");
assert.deepEqual(JSON.parse(read(`${publicPath}app_preload.json`)), chunks);

const total = [...loaded.values()].reduce((sum, size) => sum + size, 0);
const report = [...loaded].sort((a, b) => b[1] - a[1]).map(([url, size]) => `  ${size} ${url}`).join("\n");
console.log(`app.js loads ${total} gzip bytes (budget ${BUDGET_GZIP_BYTES}):\n${report}`);
assert.ok(
  total <= BUDGET_GZIP_BYTES,
  "app.js is over budget: load the new hook with lazyHook in js/hooks/index.js instead of importing it",
);
