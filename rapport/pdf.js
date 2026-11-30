// Convertit rapport.html en PDF (A4) avec Microsoft Edge / Chromium via Playwright.
// Usage : node rapport/pdf.js rapport/rapport.html rapport/Rapport_TP_5G.pdf
// Prerequis : npm install playwright-core   (utilise le navigateur Edge deja installe)
const { chromium } = require('playwright-core');
const path = require('path');

(async () => {
  const [src, out] = process.argv.slice(2);
  const browser = await chromium.launch({ channel: 'msedge', headless: true });
  const page = await browser.newPage();
  await page.goto('file:///' + path.resolve(src).replace(/\\/g, '/'), { waitUntil: 'networkidle' });
  await page.pdf({
    path: out, format: 'A4', printBackground: true,
    displayHeaderFooter: true,
    headerTemplate: '<div style="font-size:7.5pt;color:#94a3b8;width:100%;padding:0 17mm;display:flex;justify-content:space-between">' +
      '<span>TP Réseaux Large Bande 2 : réseau 5G SA conteneurisé</span><span>free5GC · UERANSIM · Docker · Grafana</span></div>',
    footerTemplate: '<div style="font-size:8pt;color:#64748b;width:100%;text-align:center">' +
      '<span class="pageNumber"></span> / <span class="totalPages"></span></div>',
    margin: { top: '17mm', bottom: '15mm', left: '0', right: '0' },
  });
  await browser.close();
  console.log('PDF genere :', out);
})().catch(e => { console.error(e); process.exit(1); });
