// Renders integrity.html into ../shots/integrity-<state>.png at 2x.  NODE_PATH=$(npm root -g) node shoot.js [state ...]
const { chromium } = require('playwright'); const path = require('path');
const ALL = ['setup', 'running', 'results', 'row'];
(async () => {
  const b = await chromium.launch();
  const p = await b.newPage({ viewport: { width: 1200, height: 780 }, deviceScaleFactor: 2 });
  p.on('pageerror', e => { console.error('PAGE ERROR', e.message); process.exitCode = 1; });
  for (const s of process.argv.length > 2 ? process.argv.slice(2) : ALL) {
    await p.goto('file://' + path.join(__dirname, 'integrity.html') + '?s=' + s);
    await p.evaluate(() => document.fonts.ready);
    await p.screenshot({ path: path.join(__dirname, '..', 'shots', 'integrity-' + s + '.png') });
  }
  await b.close();
})();
