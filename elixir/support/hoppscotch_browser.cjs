#!/usr/bin/env node
"use strict";

const fs = require("node:fs/promises");
const path = require("node:path");
const { setTimeout: hold } = require("node:timers/promises");
const { drawRecordingCursor, pointAt } = require("./recording_cursor.cjs");

const viewport = { width: 1280, height: 760 };
const blockers = new Set([
  "vpn_unavailable", "session_missing", "credential_missing", "credential_rejected",
  "environment_mismatch", "executor_unavailable",
]);

class Blocked extends Error {}

async function privatePath(filename, directory) {
  if (!path.isAbsolute(filename) || await fs.realpath(filename) !== filename) {
    throw new Blocked("executor_unavailable");
  }
  const info = await fs.lstat(filename);
  if (info.uid !== process.getuid() || (info.mode & 0o077) ||
      (directory ? !info.isDirectory() : !info.isFile() || info.nlink !== 1)) {
    throw new Blocked("executor_unavailable");
  }
  return filename;
}

async function load(filename) {
  await privatePath(path.dirname(filename), true);
  const config = JSON.parse(await fs.readFile(await privatePath(filename, false), "utf8"));
  const url = new URL(config.url);
  const local = url.protocol === "http:" && url.hostname === "127.0.0.1";
  const channel = config.channel ?? "chrome";
  if ((!local && url.protocol !== "https:") || url.username || url.password || url.search || url.hash ||
      !path.isAbsolute(config.playwright) || !["chrome", "chromium"].includes(channel)) {
    throw new Blocked("executor_unavailable");
  }
  // Chrome must use a dedicated child of the private host directory.
  const profile = path.join(path.dirname(filename), "chrome");
  await fs.mkdir(profile, { mode: 0o700, recursive: true });
  await privatePath(profile, true);
  if (config.scenario && !/^[a-zA-Z0-9_-]+\.cjs$/.test(config.scenario)) {
    throw new Blocked("executor_unavailable");
  }
  const scenario = config.scenario && require(await privatePath(path.join(path.dirname(filename), config.scenario), false));
  return { url, profile, scenario, channel, chromium: require(config.playwright).chromium };
}

async function open(page, url) {
  let response;
  try {
    response = await page.goto(url.href, { waitUntil: "domcontentloaded", timeout: 8_000 });
  } catch (error) {
    // Chrome can abort a top-level navigation on an empty HTTP error response.
    // Use the same context to classify it without exporting any session data.
    if (!error.message.includes("ERR_HTTP_RESPONSE_CODE_FAILURE")) throw new Blocked("executor_unavailable");
    const diagnostic = await page.request.get(url.href, { maxRedirects: 0, timeout: 4_000 });
    const status = diagnostic.status();
    await diagnostic.dispose();
    if (status === 403) throw new Blocked("vpn_unavailable");
    if (status === 401) throw new Blocked("session_missing");
    throw new Blocked("executor_unavailable");
  }
  if (response?.status() === 403) throw new Blocked("vpn_unavailable");
  if (response?.status() === 401) throw new Blocked("session_missing");
  if (new URL(page.url()).origin !== url.origin) throw new Blocked("session_missing");
  if (!response?.ok()) throw new Blocked("executor_unavailable");
}

async function check(page, config) {
  await open(page, config.url);
  if (typeof config.scenario?.check !== "function") throw new Blocked("session_missing");
  const status = await config.scenario.check(page);
  if (status !== "ready") throw new Blocked(blockers.has(status) ? status : "executor_unavailable");
}

async function ensureNewOutput(filename) {
  try {
    await fs.lstat(filename);
  } catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  throw new Blocked("executor_unavailable");
}

async function click(page, target) {
  await pointAt(page, target);
  await hold(250);
  // A locator click also checks that the pointer will hit an actionable target.
  await target.click();
}

async function run(mode, filename, output) {
  const config = await load(filename);
  const capturing = mode === "record";
  const enrolling = mode === "enroll";
  if (capturing && (typeof config.scenario?.record !== "function" ||
      !path.isAbsolute(output || "") || path.extname(output) !== ".webm")) {
    throw new Blocked("executor_unavailable");
  }
  const outputDir = capturing ? await privatePath(path.dirname(output), true) : undefined;
  if (capturing) await ensureNewOutput(output);
  const scratch = capturing ? await fs.mkdtemp(path.join(outputDir, ".hoppscotch-")) : undefined;
  try {
    const context = await config.chromium.launchPersistentContext(config.profile, {
      channel: config.channel, headless: !enrolling, timeout: 14_000, viewport,
      ...(capturing && { recordVideo: { dir: scratch, size: viewport } }),
    });
    let videoPath;
    try {
      const page = (enrolling ? context.pages()[0] : undefined) || await context.newPage();
      page.setDefaultTimeout(4_000);
      if (enrolling) {
        await page.goto(config.url.href, { waitUntil: "domcontentloaded" });
        await new Promise((resolve) => context.once("close", resolve));
        return;
      }
      await check(page, config);
      if (!capturing) return;

      await page.addInitScript(drawRecordingCursor);
      await page.evaluate(drawRecordingCursor);
      await page.mouse.move(25, 28);
      await hold(600);
      await config.scenario.record(page, { pointAt, click });
      if (new URL(page.url()).origin !== config.url.origin) throw new Blocked("session_missing");
      await hold(750);
      // Closing a persistent context also closes the local browser connection.
      videoPath = await page.video().path();
    } finally {
      await context.close();
    }
    if (capturing) {
      // Publish only a completed take and never overwrite existing evidence.
      const take = await fs.stat(videoPath);
      if (!take.isFile() || !take.size) throw new Blocked("executor_unavailable");
      await fs.link(videoPath, output);
    }
  } finally {
    if (scratch) await fs.rm(scratch, { recursive: true, force: true });
  }
}

async function main([mode, filename, output]) {
  process.umask(0o077);
  let status = "ready";
  try {
    if (!["check", "record", "enroll"].includes(mode)) throw new Blocked("executor_unavailable");
    await run(mode, filename, output);
  } catch (error) {
    status = error instanceof Blocked ? error.message : "executor_unavailable";
  }
  if (mode === "check") {
    console.log(JSON.stringify({ type: "project", result: { status } }));
  } else if (status !== "ready") {
    console.error(`Hoppscotch browser: ${status}`);
    process.exitCode = 1;
  }
}

main(process.argv.slice(2));
