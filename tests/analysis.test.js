// node tests/analysis.test.js - checks the deconvolution on a synthetic room:
// the played sweep is delayed by 1.3 s, passed through a known filter (direct sound + an echo,
// which makes a comb with known peaks/dips), plus noise; the measured response must match.
'use strict';
const fs = require('fs');
const path = require('path');

const el = () => ({ addEventListener() {}, style: {}, dataset: {}, value: '6', hidden: false, textContent: '', innerHTML: '' });
global.window = { addEventListener() {} };
global.document = { getElementById: el, addEventListener() {}, body: { dataset: {} }, documentElement: {} };
global.fetch = () => new Promise(() => {});
global.getComputedStyle = () => ({ getPropertyValue: () => '' });
eval(fs.readFileSync(path.join(__dirname, '../src/RoomEQ/HTML/EN/plugins/RoomEQ/roomeq.js'), 'utf8'));
const R = window.RoomEQ;

const rate = 48000, T = 8, f1 = 20, f2 = 20000, L = Math.log(f2 / f1);
const n = T * rate, sweep = new Float64Array(Math.round(10.5 * rate));
for (let i = 0; i < n; i++) sweep[Math.round(0.5 * rate) + i] = 0.1 * Math.sin(2 * Math.PI * f1 * T / L * (Math.exp(i / rate * L / T) - 1));

// room: gain 0.5 direct + 0.4 echo 2 ms later -> |H| = |0.5 + 0.4 e^{-jw 0.002}|
const delay = Math.round(1.3 * rate), echo = Math.round(0.002 * rate);
const rec = new Float64Array(Math.round(16 * rate));
for (let i = 0; i < sweep.length; i++) {
	if (delay + i < rec.length) rec[delay + i] += 0.5 * sweep[i];
	if (delay + echo + i < rec.length) rec[delay + echo + i] += 0.4 * sweep[i];
}
let seed = 1;
for (let i = 0; i < rec.length; i++) { seed = (seed * 16807) % 2147483647; rec[i] += 1e-4 * (seed / 2147483647 - 0.5); }

const t0 = Date.now();
const imp = R.impulse(rec, sweep, rate);
const sp = R.spectrum(imp.ir, rate);
const p = R.smoothed(sp, 48);
console.log('analysis ms', Date.now() - t0, 'delay s', imp.delay.toFixed(4));

let worst = 0, checked = 0;
for (let j = 0; j < R.GRID.length; j++) {
	const f = R.GRID[j];
	if (f < 40 || f > 15000) continue;
	const w = 2 * Math.PI * f * echo / rate;
	const want = 10 * Math.log10(Math.pow(0.5 + 0.4 * Math.cos(w), 2) + Math.pow(0.4 * Math.sin(w), 2));
	const got = 10 * Math.log10(p[j]);
	// 1/48 oct smoothing blurs the deep notches; compare only where the comb is not in a notch
	if (want > -6) { worst = Math.max(worst, Math.abs(got - want)); checked++; }
}
console.log('points', checked, 'worst error dB', worst.toFixed(2));
if (Math.abs(imp.delay - 1.3) > 0.001 || worst > 1) { console.error('FAIL'); process.exit(1); }
console.log('OK');
