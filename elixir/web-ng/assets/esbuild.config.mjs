// esbuild entry point for the Bazel build (//elixir/web-ng/assets:js_bundle).
//
// Why a config file rather than rules_js's generated `bin.esbuild`: the npm esbuild
// package's `bin/esbuild` is the platform-native executable (an ELF binary on the Linux
// RBE executors), and rules_js runs a package bin through node, which fails with
// "SyntaxError: Invalid or unexpected token" on the ELF header. Going through the JS API
// is the supported path -- the module locates and spawns that same native binary itself.
//
// package.json's build:js scripts run this file too. The dev watcher in
// ../config/config.exs uses the esbuild CLI and must keep the same options.
import fs from "node:fs";
import path from "node:path";
import * as esbuild from "esbuild";

const [outdir, mode] = process.argv.slice(2);

if (!outdir) {
  console.error("usage: esbuild.config.mjs <outdir> [--dev]");
  process.exit(1);
}

const minify = mode !== "--dev";

// Chunk names carry a content hash, so files of an earlier local build never collide
// with new ones; they only pile up.
fs.rmSync(path.join(outdir, "chunks"), { recursive: true, force: true });

// Loaded as a classic, render-blocking script, so it is not part of the module graph.
await esbuild.build({
  entryPoints: ["js/theme_init.js"],
  bundle: true,
  format: "iife",
  target: "es2022",
  outdir,
  minify,
});

const { metafile } = await esbuild.build({
  entryPoints: ["js/app.js"],
  bundle: true,
  format: "esm",
  splitting: true,
  chunkNames: "chunks/[name]-[hash]",
  metafile: true,
  target: "es2022",
  outdir,
  publicPath: "/assets/js",
  // Served by Phoenix from priv/static, so they must not be resolved at bundle time.
  external: ["/fonts/*", "/images/*"],
  alias: {
    "@": ".",
    react: "./node_modules/react",
    "react-dom": "./node_modules/react-dom",
    stream: "stream-browserify",
    // Hex phoenix_live_view is on the 1.2 line (see ../mix.lock); the npm
    // package is still pinned at 1.1.27 because 1.2's published npm dep uses a
    // GitHub morphdom pin that Bazel cannot fetch. Vendor the self-contained
    // Hex ESM so the client matches the server.
    phoenix_live_view: "./vendor/phoenix_live_view.esm.js",
  },
  // `file` emits a content-hashed copy and rewrites the reference. The hashed names are
  // why the Bazel target declares out_dirs rather than individual outs.
  loader: {
    ".ttf": "file",
    ".woff": "file",
    ".woff2": "file",
    ".wasm": "file",
  },
  minify,
});

const outputs = new Map(
  Object.entries(metafile.outputs).map(([file, output]) => [path.relative(outdir, file), output]),
);

dropChunkStylesheets();
writePreloadList();

// God View fetches this stable path; see god_view_exec_runtime.js and WasmAssetController.
fs.copyFileSync(
  path.join("js", "wasm", "god_view_exec.wasm"),
  path.join(outdir, "god_view_exec.wasm"),
);

// Nothing loads a stylesheet for a dynamically imported chunk. esbuild also puts those
// rules into app.css, which every page links; fail the build if that ever stops.
function dropChunkStylesheets() {
  const linked = new Set(Object.keys(outputs.get("app.css").inputs));

  for (const [file, output] of outputs) {
    if (!file.endsWith(".css") || file === "app.css") continue;
    const missing = Object.keys(output.inputs).filter((input) => !linked.has(input));
    if (missing.length > 0) throw new Error(`app.css lacks styles used by ${file}: ${missing.join(", ")}`);
    fs.rmSync(path.join(outdir, file));
  }
}

// The browser only discovers app.js's static imports after downloading it. The root
// layout preloads this list (ServiceRadarWebNGWeb.AppScript) to save those round trips.
function writePreloadList() {
  const chunks = new Set();
  const visit = (file) => {
    for (const { path: imported, kind } of outputs.get(file).imports) {
      const chunk = path.relative(outdir, imported);
      if (kind !== "import-statement" || chunks.has(chunk)) continue;
      chunks.add(chunk);
      visit(chunk);
    }
  };
  visit("app.js");

  const list = path.join(outdir, "app_preload.json");
  if (!minify) {
    // The dev watcher renames chunks without updating this list.
    fs.rmSync(list, { force: true });
    return;
  }
  const urls = [...chunks].sort().map((chunk) => `/assets/js/${chunk}`);
  fs.writeFileSync(list, `${JSON.stringify(urls, null, 2)}\n`);
}
