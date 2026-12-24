// The CLI as an installed package, for commands that need its dependencies.
// After `npm ci` that is this directory. Under Bazel the freshly built CLI is
// put next to the dependencies of the published one, which the dashboard SDK in
// web-ng's lockfile brings along.

import {existsSync} from "node:fs"
import {cp, mkdir, mkdtemp, readdir, symlink} from "node:fs/promises"
import {createRequire} from "node:module"
import {tmpdir} from "node:os"
import {dirname, join} from "node:path"
import {fileURLToPath} from "node:url"

const PACKAGE_DIR = fileURLToPath(new URL("../..", import.meta.url))
const WEB_ASSETS = fileURLToPath(new URL("../../../../elixir/web-ng/assets/package.json", import.meta.url))

let installed = null

/** `{bin, dependencies}`: the CLI's entry file and the node_modules directory it uses. */
export function installedCli() {
  installed ??= install()
  return installed
}

async function install() {
  if (existsSync(join(PACKAGE_DIR, "node_modules/vite"))) {
    return {bin: join(PACKAGE_DIR, "bin/serviceradar-cli.js"), dependencies: join(PACKAGE_DIR, "node_modules")}
  }
  const sdk = createRequire(WEB_ASSETS).resolve("@carverauto/serviceradar-dashboard-sdk/config")
  const published = createRequire(sdk).resolve("@carverauto/serviceradar-cli/package.json")
  const source = join(dirname(published), "../..")

  const dependencies = join(await mkdtemp(join(tmpdir(), "sr-cli-install-")), "node_modules")
  const target = join(dependencies, "@carverauto/serviceradar-cli")
  await mkdir(target, {recursive: true})
  for (const name of ["bin", "dist", "harness", "schemas", "templates", "package.json"]) {
    await cp(join(PACKAGE_DIR, name), join(target, name), {recursive: true, dereference: true})
  }
  for (const name of await packageNames(source)) {
    if (name === "@carverauto/serviceradar-cli") continue
    await mkdir(dirname(join(dependencies, name)), {recursive: true})
    await symlink(join(source, name), join(dependencies, name))
  }
  return {bin: join(target, "bin/serviceradar-cli.js"), dependencies}
}

async function packageNames(directory) {
  const names = []
  for (const name of await readdir(directory)) {
    if (name.startsWith("@")) names.push(...(await readdir(join(directory, name))).map((child) => `${name}/${child}`))
    else if (!name.startsWith(".")) names.push(name)
  }
  return names
}
