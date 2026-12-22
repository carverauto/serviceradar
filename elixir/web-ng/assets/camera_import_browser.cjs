const assert = require("node:assert/strict")
const {readFile} = require("node:fs/promises")
const {chromium} = require("@playwright/test")

async function main() {
  const browser = await chromium.launch()
  try {
    const page = await browser.newPage()
    await page.setContent(await readFile(process.argv[2], "utf8"))
    // The standalone HEEx fixture has no LiveView hook to open the dialog.
    await page.locator("dialog").evaluate(dialog => dialog.showModal())
    const [download] = await Promise.all([
      page.waitForEvent("download", {timeout: 10000}),
      page.getByRole("link", {name: "Download Camera CSV template"}).click({timeout: 10000}),
    ])
    assert.equal(download.suggestedFilename(), "cameras-template.csv")
    const csv = await readFile(await download.path(), "utf8")
    const [header, ...examples] = csv.trim().split(/\r?\n/)
    const columns = header.split(",")
    assert.ok(columns.includes("ip") && columns.includes("hostname") && columns.includes("type"))
    assert.ok(examples.length > 0)
    for (const row of examples) {
      assert.equal(row.split(",")[columns.indexOf("type")], "camera")
    }
  } finally {
    await browser.close()
  }
}

main().catch(error => {
  console.error(error)
  process.exitCode = 1
})
