#!/usr/bin/env bash
set -euo pipefail

: "${CAPTURE_URL:?Set CAPTURE_URL to the exact preview URL to capture.}"
: "${CAPTURE_DIR:?Set CAPTURE_DIR to the evidence output directory.}"
/usr/bin/time -p mkdir -p "$CAPTURE_DIR"
/usr/bin/time -p node - <<'NODE'
const { createRequire } = require('node:module');
const { readFileSync, mkdirSync } = require('node:fs');
const { join } = require('node:path');

const output = process.env.CAPTURE_DIR;
const target = process.env.CAPTURE_URL;
const runtime = join(process.env.HOME, '.local/share/omgithub-playwright');
const playwrightRequire = createRequire(join(runtime, 'package.json'));
const { chromium } = playwrightRequire('playwright');
const configPath = join(runtime, process.platform === 'darwin' ? 'metal.json' : 'linux.json');
const config = JSON.parse(readFileSync(configPath, 'utf8'));
if (process.platform === 'linux') {
  const display = readFileSync(join(runtime, 'display'), 'utf8').trim();
  if (!display) throw new Error('Playwright display configuration is empty.');
  process.env.DISPLAY ||= `:${display}`;
}
if (!output || !target) throw new Error('Set CAPTURE_URL and CAPTURE_DIR.');
let parsed;
try { parsed = new URL(target); } catch { throw new Error(`CAPTURE_URL is not an absolute URL: ${target}`); }
if (!['http:', 'https:'].includes(parsed.protocol)) throw new Error('CAPTURE_URL must use http or https.');
mkdirSync(output, { recursive: true });
const readySelector = process.env.CAPTURE_READY_SELECTOR || '#game-root';
const duration = async (label, task) => {
  const start = process.hrtime.bigint();
  try { return await task(); }
  finally { console.log(`${label}: ${(Number(process.hrtime.bigint() - start) / 1e9).toFixed(3)}s`); }
};
const temporary = error => Object.assign(error instanceof Error ? error : new Error(String(error)), { exitCode: 75 });
let browser;
let exitCode = 0;
(async () => {
  try {
    browser = await duration('browser launch', () => chromium.launch({ ...config.browser.launchOptions, timeout: 30000 }).catch(temporary));
    for (const [name, width, height] of [['desktop', 1440, 1000], ['mobile', 390, 844]]) {
      const page = await duration(`${name} page creation`, () => browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1 }).catch(temporary));
      page.setDefaultTimeout(20000);
      const pageErrors = [];
      page.on('pageerror', error => pageErrors.push(error.message));
      page.on('response', response => {
        if (response.status() >= 500 && new URL(response.url()).origin === parsed.origin) {
          pageErrors.push(`HTTP ${response.status()} from ${response.url()}`);
        }
      });
      let response;
      try {
        response = await duration(`${name} navigation`, () => page.goto(target, { waitUntil: 'domcontentloaded', timeout: 45000 }).catch(temporary));
      } catch (error) {
        await page.close().catch(() => {});
        throw error;
      }
      if (!response || !response.ok()) {
        const status = response?.status();
        await page.close().catch(() => {});
        throw Object.assign(new Error(`Preview returned HTTP ${status ?? 'no response'} for ${target}`), {
          exitCode: !status || status === 408 || status === 429 || status >= 500 ? 75 : 1
        });
      }
      try {
        await duration(`${name} render wait`, async () => {
          await page.locator(readySelector).waitFor({ state: 'visible', timeout: 20000 });
          await page.waitForFunction(() => document.fonts.status === 'loaded' && document.readyState !== 'loading', null, { timeout: 15000 });
          await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
          await page.waitForTimeout(400);
          const rendered = await page.evaluate(selector => {
            const root = document.querySelector(selector);
            if (!root) return false;
            const box = root.getBoundingClientRect();
            return box.width > 0 && box.height > 0 && document.body.innerText.trim().length > 0;
          }, readySelector);
          if (!rendered) throw new Error(`Rendered content is missing or empty (${readySelector}).`);
        });
        if (pageErrors.length) throw new Error(`${name} page reported render/runtime errors: ${pageErrors.join('; ')}`);
        await duration(`${name} screenshot`, () => page.screenshot({ path: join(output, `final-${name}.png`), fullPage: true, timeout: 30000 }).catch(error => {
          if (!browser.isConnected() || error.name === 'TimeoutError') throw temporary(error);
          throw error;
        }));
        console.log(`Saved ${join(output, `final-${name}.png`)}`);
      } finally {
        await duration(`${name} page close`, () => page.close().catch(error => {
          if (!browser?.isConnected()) throw temporary(error);
          throw error;
        }));
      }
    }
  } catch (error) {
    console.error(error);
    exitCode = error.exitCode || 1;
  } finally {
    if (browser) {
      try { await duration('browser close', () => browser.close()); }
      catch (error) { console.error(error); if (!exitCode) exitCode = 75; }
    }
  }
})().then(() => { process.exitCode = exitCode; });
NODE
