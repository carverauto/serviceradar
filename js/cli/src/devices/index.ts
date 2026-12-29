// `serviceradar-cli devices` subcommand group: dispatcher.

import {importDevicesCommand, templateCommand} from "./import.js"
import {deviceSnmpCommand} from "./snmp.js"

export async function dispatchDevices(
  subcommand: string,
  options: Record<string, any>,
  printHelp: () => void,
): Promise<void> {
  switch (subcommand) {
    case "import":
      return importDevicesCommand(options)
    case "snmp":
      return deviceSnmpCommand(options)
    case "template":
      return templateCommand(options)
    case "help":
    case "--help":
    case "-h":
      printHelp()
      return
    default:
      throw new Error(`unknown subcommand: devices ${subcommand}\n\nRun \`serviceradar-cli help\` for usage.`)
  }
}
