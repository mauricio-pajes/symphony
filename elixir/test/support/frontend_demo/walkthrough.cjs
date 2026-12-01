const assert = require("node:assert/strict");
const path = require("node:path");
const { setTimeout: hold } = require("node:timers/promises");
const { chromium } = require("playwright");
const { drawRecordingCursor, pointAt } = require("../../../support/recording_cursor.cjs");

async function verifyLayout(page) {
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
}

async function click(page, target) {
  await pointAt(page, target);
  await hold(280);
  await page.mouse.down();
  await page.mouse.up();
}

async function record(origin, scenario, viewport, holdSeconds, destination) {
  const size = viewport === "mobile" ? { width: 430, height: 740 } : { width: 1280, height: 760 };
  console.error("Starting the isolated Chrome recorder.");
  const browser = await chromium.launch({ channel: "chrome", headless: true, timeout: 20_000 });
  try {
    const context = await browser.newContext({
      viewport: size,
      reducedMotion: "reduce",
      recordVideo: { dir: destination, size },
    });
    try {
      await context.route("**/*", (route) =>
        new URL(route.request().url()).origin === origin ? route.continue() : route.abort()
      );
      console.error("Opening the recording page.");
      const page = await context.newPage();
      page.setDefaultTimeout(12_000);
      const video = page.video();
      console.error("Opening the local Stockroom catalog.");
      await page.goto(origin, { waitUntil: "domcontentloaded" });
      const available = page.getByRole("rowheader", { name: "Field notebook" });
      const reserved = page.getByRole("rowheader", { name: "Graphite pencil" });
      const items = page.getByRole("rowheader");
      const count = page.getByRole("status");
      await available.waitFor();
      await reserved.waitFor();
      await verifyLayout(page);
      assert.deepEqual(await items.allTextContents(), ["Field notebook", "Graphite pencil"]);
      await page.evaluate(drawRecordingCursor);
      await page.mouse.move(25, 28);
      await hold(850);

      if (scenario === "filter") {
        const filter = page.getByRole("button", { name: "In stock only" });
        assert.equal(await filter.getAttribute("aria-pressed"), "false");
        await click(page, filter);
        await reserved.waitFor({ state: "hidden" });
        assert.equal(await count.innerText(), "1 of 2 items");
        assert.equal(await filter.getAttribute("aria-pressed"), "true");
        await hold(450);
        await pointAt(page, count);
        await page.screenshot({ path: path.join(destination, "browser-result.png") });
        await hold(holdSeconds * 1000);
        await click(page, filter);
        await reserved.waitFor();
        assert.equal(await filter.getAttribute("aria-pressed"), "false");
      } else if (scenario === "sort") {
        const sort = page.getByRole("group", { name: "Sort by" });
        const original = sort.getByRole("radio", { name: "Catalog order" });
        const lowest = sort.getByRole("radio", { name: "Lowest availability" });
        assert.equal(await original.isChecked(), true);
        await click(page, lowest);
        assert.equal(await lowest.isChecked(), true);
        assert.deepEqual(await items.allTextContents(), ["Graphite pencil", "Field notebook"]);
        await hold(450);
        await pointAt(page, reserved);
        await page.screenshot({ path: path.join(destination, "browser-result.png") });
        await hold(holdSeconds * 1000);
        await click(page, original);
        assert.equal(await original.isChecked(), true);
      } else {
        throw new Error("Unknown catalog scenario");
      }
      assert.deepEqual(await items.allTextContents(), ["Field notebook", "Graphite pencil"]);
      assert.equal(await count.innerText(), "2 of 2 items");
      await verifyLayout(page);
      await hold(1100);
      console.error("Finalizing the captured video.");
      await context.close();
      await video.saveAs(path.join(destination, "stockroom.webm"));
    } finally {
      await context.close();
    }
  } finally {
    await browser.close();
  }
}

record(...process.argv.slice(2)).catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
