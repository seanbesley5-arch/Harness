#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CAPTURE_URL="${CAPTURE_URL:-}"
CAPTURE_DIR="${CAPTURE_DIR:-}"
if [[ -z "$CAPTURE_URL" || -z "$CAPTURE_DIR" ]]; then
  echo 'Set CAPTURE_URL and CAPTURE_DIR.' >&2
  exit 1
fi
if [[ "$CAPTURE_DIR" != /* ]]; then
  echo 'CAPTURE_DIR must be an absolute path outside the project.' >&2
  exit 1
fi
case "$CAPTURE_DIR/" in
  "$PROJECT_DIR/"*) echo 'CAPTURE_DIR must be outside the project source tree.' >&2; exit 1 ;;
esac

run_timed() {
  /usr/bin/time -p "$@"
}

run_timed mkdir -p "$CAPTURE_DIR"
run_timed node <<'NODE'
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createRequire } = require('node:module');
const { pathToFileURL } = require('node:url');

const url = process.env.CAPTURE_URL;
const output = process.env.CAPTURE_DIR;
const runtime = path.join(os.homedir(), '.local/share/omgithub-playwright');
const transient = message => Object.assign(new Error(message), { exitCode: 75 });
const defect = message => Object.assign(new Error(message), { exitCode: 1 });

async function main() {
  let parsed;
  try { parsed = new URL(url); } catch { throw defect('CAPTURE_URL must be an absolute HTTP(S) URL.'); }
  if (!['http:', 'https:'].includes(parsed.protocol)) throw defect('CAPTURE_URL must use HTTP or HTTPS.');
  if (!path.isAbsolute(output)) throw defect('CAPTURE_DIR must be absolute.');

  const require = createRequire(path.join(runtime, 'package.json'));
  let chromium;
  try { ({ chromium } = require('playwright')); }
  catch (error) { throw defect(`Playwright is not installed at ${runtime}: ${error.message}`); }

  let config;
  try {
    config = JSON.parse(fs.readFileSync(path.join(runtime, process.platform === 'darwin' ? 'metal.json' : 'linux.json'), 'utf8'));
    if (process.platform === 'linux') process.env.DISPLAY ||= ':' + fs.readFileSync(path.join(runtime, 'display'), 'utf8').trim();
  } catch (error) { throw defect(`Browser configuration is unavailable: ${error.message}`); }

  let browser;
  let failure;
  try {
    try { browser = await chromium.launch({ ...config.browser.launchOptions, timeout: 30000 }); }
    catch (error) { throw transient(`Browser launch failed: ${error.message}`); }

    for (const [name, width, height] of [['desktop', 1280, 800], ['mobile', 390, 844]]) {
      let context;
      try { context = await browser.newContext({ viewport: { width, height }, deviceScaleFactor: 1 }); }
      catch (error) { throw transient(`Could not create ${name} browser context: ${error.message}`); }
      try {
        const page = await context.newPage();
        page.setDefaultTimeout(20000);
        const pageErrors = [];
        const badResponses = [];
        page.on('pageerror', error => pageErrors.push(error.message));
        page.on('response', response => {
          try {
            if (response.status() >= 400 && new URL(response.url()).origin === parsed.origin) {
              badResponses.push({ status: response.status(), url: response.url() });
            }
          } catch {}
        });

        let response;
        try { response = await page.goto(url, { waitUntil: 'load', timeout: 45000 }); }
        catch (error) { throw transient(`Navigation failed for ${name}: ${error.message}`); }
        if (!response) throw transient(`No document response received for ${name}.`);
        if (!response.ok()) {
          const status = response.status();
          throw Object.assign(new Error(`Preview returned HTTP ${status} for ${name}.`), {
            exitCode: [408, 429, 500, 502, 503, 504].includes(status) ? 75 : 1
          });
        }

        try {
          await page.locator(process.env.CAPTURE_READY_SELECTOR || 'body').waitFor({ state: 'visible', timeout: 20000 });
          await page.evaluate(async () => { if (document.fonts?.ready) await document.fonts.ready; });
        } catch (error) { throw defect(`Rendered content did not become ready in ${name}: ${error.message}`); }

        const rendered = await page.evaluate(() => {
          const body = document.body;
          if (!body) return false;
          const text = body.innerText?.trim() || '';
          const visibleVisual = [...body.querySelectorAll('canvas, img, video, svg, [role="img"]')].some(element => {
            const rect = element.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
          });
          return text.length > 0 || visibleVisual;
        });
        if (!rendered) throw defect(`The page loaded but rendered no visible content in ${name}.`);
        if (badResponses.length) {
          const status = badResponses[0].status;
          throw Object.assign(new Error(`Same-origin asset request failed (${status}): ${badResponses[0].url}`), {
            exitCode: [408, 429, 500, 502, 503, 504].includes(status) ? 75 : 1
          });
        }
        if (pageErrors.length) throw defect(`Page runtime error in ${name}: ${pageErrors.join('; ')}`);

        try {
          await page.screenshot({ path: path.join(output, `final-${name}.png`), fullPage: false, timeout: 30000 });
        } catch (error) {
          if (!browser.isConnected() || error.name === 'TimeoutError') throw transient(`Screenshot capture failed in ${name}: ${error.message}`);
          throw defect(`Screenshot capture failed in ${name}: ${error.message}`);
        }
        console.log(`Captured ${name} ${width}x${height}: ${path.join(output, `final-${name}.png`)}`);
      } catch (error) {
        throw error;
      } finally {
        await context.close().catch(error => { if (!failure) failure = transient(`Could not close ${name} browser context: ${error.message}`); });
      }
      if (failure) throw failure;
    }
  } catch (error) {
    failure = error;
  } finally {
    if (browser) {
      try { await browser.close(); }
      catch (error) { failure ||= transient(`Could not close capture browser: ${error.message}`); }
    }
  }
  if (failure) throw failure;
}

main().catch(error => {
  console.error(error);
  process.exitCode = error.exitCode === 75 ? 75 : 1;
});
NODE
