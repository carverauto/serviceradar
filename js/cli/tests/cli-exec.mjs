// Runs the package's real CLI bin, shared by the CLI test files.

import {execFile} from "node:child_process"
import {promisify} from "node:util"

export const execFileAsync = promisify(execFile)
export const cliPath = new URL("../bin/serviceradar-cli.js", import.meta.url)
