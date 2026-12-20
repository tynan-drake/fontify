#!/usr/bin/env node
// Regenerates the browser-drawn text samples used by FontMatchBenchmark.
//
//   node scripts/render-font-corpus.mjs
//
// Text is drawn by headless Chrome in a throwaway profile, and the correct font for each sample is
// what Chrome itself reports. Only fonts that ship with macOS are used. Needs Node 22+.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const CHROME = process.env.CHROME ?? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const out = path.join(import.meta.dirname, '../Tests/FontifyCoreTests/Fixtures/BrowserText');

const families = ['system-ui', 'American Typewriter', 'Helvetica', 'Helvetica Neue', 'Arial', 'Georgia', 'Times New Roman',
  'Verdana', 'Courier New', 'Palatino', 'Optima', 'Futura', 'Avenir Next', 'Menlo', 'Monaco', 'Baskerville',
  'Trebuchet MS', 'Tahoma', 'Gill Sans', 'Charter'];
const label = 'white-space:nowrap';
const kinds = [
  { kind: 'label', text: 'Workspace settings', css: label },
  { kind: 'label', text: 'Manage billing', css: label },
  { kind: 'wrapped', text: 'Changes are synced to every device that is signed in to your account', css: 'width:220px;line-height:1.45' },
  { kind: 'cutoff', text: 'Meeting agenda for the regional sales team', css: 'width:150px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap' },
];
const sizes = [12, 13, 14, 16, 20], weights = [400, 400, 700], spacing = [0, 0, -0.01, 0, 0.02];

const samples = families.flatMap((family, f) => kinds.map((k, i) => ({
  ...k, family, size: sizes[(f + i * 2) % 5], weight: weights[(f + i) % 3],
  letterSpacing: spacing[(f * 2 + i) % 5], dark: (f + i) % 2 === 1,
})));
const html = '<body style="margin:20px">' + samples.map((s, i) => `
  <div style="padding:12px;background:${s.dark ? '#212329' : '#fafaf8'};color:${s.dark ? '#ededed' : '#141414'}">
  <span id="s${i}" style="display:inline-block;font:${s.weight} ${s.size}px ${s.family === 'system-ui' ? s.family : `'${s.family}'`};letter-spacing:${s.letterSpacing}em;${s.css}">${s.text}</span></div>`).join('');

const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'fontify-corpus-'));
const chrome = spawn(CHROME, ['--headless=new', '--remote-debugging-port=0', '--no-first-run',
  `--user-data-dir=${profile}`, 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const url = await new Promise((resolve, reject) => {
  let log = '';
  chrome.stderr.on('data', d => { log += d; const m = log.match(/listening on (ws:\S+)/); if (m) resolve(m[1]); });
  chrome.on('error', reject);
  chrome.on('exit', () => reject(new Error('Chrome exited\n' + log)));
});
const ws = new WebSocket(url);
await new Promise(resolve => { ws.onopen = resolve; });
const pending = new Map();
let nextId = 0, sessionId;
ws.onmessage = e => {
  const m = JSON.parse(e.data), p = pending.get(m.id);
  if (!p) return;
  pending.delete(m.id);
  m.error ? p.reject(new Error(m.error.message)) : p.resolve(m.result);
};
const send = (method, params = {}) => new Promise((resolve, reject) => {
  pending.set(++nextId, { resolve, reject });
  ws.send(JSON.stringify({ id: nextId, method, params, sessionId }));
});

const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
({ sessionId } = await send('Target.attachToTarget', { targetId, flatten: true }));
await send('Emulation.setDeviceMetricsOverride', { width: 900, height: 800, deviceScaleFactor: 2, mobile: false });
await send('DOM.enable');
await send('CSS.enable');
const { frameTree } = await send('Page.getFrameTree');
await send('Page.setDocumentContent', { frameId: frameTree.frame.id, html });
const { root } = await send('DOM.getDocument', { depth: 1 });

fs.mkdirSync(out, { recursive: true });
const rows = [];
for (const [i, s] of samples.entries()) {
  const { nodeId } = await send('DOM.querySelector', { nodeId: root.nodeId, selector: `#s${i}` });
  const { fonts } = await send('CSS.getPlatformFontsForNode', { nodeId });
  fonts.sort((a, b) => b.glyphCount - a.glyphCount);
  const { model } = await send('DOM.getBoxModel', { nodeId });
  const [x, y] = model.border;
  const clip = { x: Math.floor(x - 4), y: Math.floor(y - 4), width: Math.ceil(model.width + 9), height: Math.ceil(model.height + 9), scale: 1 };
  const { data } = await send('Page.captureScreenshot', { format: 'png', clip, captureBeyondViewport: true });
  const image = `${String(i).padStart(3, '0')}.png`;
  fs.writeFileSync(path.join(out, image), Buffer.from(data, 'base64'));
  rows.push({ image, kind: s.kind, text: s.text, postScriptName: fonts[0].postScriptName, requested: s.family, size: s.size });
}
fs.writeFileSync(path.join(out, 'corpus.json'), JSON.stringify(rows, null, 1) + '\n');
console.log(`Wrote ${rows.length} samples to ${out}`);
ws.close();
chrome.removeAllListeners('exit');
chrome.kill();
