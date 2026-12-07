/* RoomEQ page: start measurements on the server, analyze the recordings here, draw the response, fit a PEQ.
   Analysis: FFT deconvolution of the recording by the played sweep -> impulse response -> window around
   the direct sound -> magnitude -> minus mic calibration -> fractional-octave smoothing -> power average. */
(function () {
	'use strict';

	var F_MIN = 20, F_MAX = 20000;
	var PRE_MS = 5, POST_MS = 500;       // window around the direct-sound peak
	var SPEC_N = 65536;                  // FFT size of the windowed impulse response
	var GRID_PER_OCT = 48;

	var $ = function (id) { return document.getElementById(id); };
	var state = { status: null, cal: null, cache: {}, sweeps: {}, busy: false, poll: null, queue: [], fit: {} };

	// ---------- server ----------

	function rpc(player, cmd) {
		return fetch('/jsonrpc.js', {
			method: 'POST',
			headers: { 'Content-Type': 'application/json' },
			body: JSON.stringify({ id: 1, method: 'slim.request', params: [player || '', cmd] })
		}).then(function (r) { return r.json(); }).then(function (j) { return j.result || {}; });
	}

	function msg(text, kind) {
		var m = $('msg');
		if (!text) { m.hidden = true; return; }
		m.textContent = text;
		m.className = 'msg' + (kind ? ' ' + kind : '');
		m.hidden = false;
	}

	var ERRORS = {
		busy: 'A measurement is already running.',
		no_mic: 'No capture device found. Plug in the measurement microphone.',
		mic_failed: 'The microphone could not be opened (in use, or a wrong device).',
		arecord_failed: 'arecord could not be started.',
		short_recording: 'The recording ended too early.',
		timeout: 'The measurement did not finish in time.',
		no_player: 'Choose a player.',
		bad_cal: 'This does not look like a calibration file.'
	};

	// ---------- WAV ----------

	function parseWav(buf, want) {
		var dv = new DataView(buf), p = 12, fmt = null;
		while (p + 8 <= dv.byteLength) {
			var id = String.fromCharCode(dv.getUint8(p), dv.getUint8(p + 1), dv.getUint8(p + 2), dv.getUint8(p + 3));
			var len = dv.getUint32(p + 4, true);
			if (id === 'fmt ') {
				fmt = { ch: dv.getUint16(p + 10, true), rate: dv.getUint32(p + 12, true), bits: dv.getUint16(p + 22, true) };
			} else if (id === 'data' && fmt) {
				var bps = fmt.bits / 8, frame = bps * fmt.ch;
				if (len === 0 || p + 8 + len > dv.byteLength) len = dv.byteLength - p - 8;
				var n = Math.floor(len / frame), out = new Float64Array(n), c = Math.min(want || 0, fmt.ch - 1);
				var o = p + 8 + c * bps, v, i;
				for (i = 0; i < n; i++, o += frame) {
					if (bps === 3) {
						v = dv.getUint8(o) | (dv.getUint8(o + 1) << 8) | (dv.getInt8(o + 2) << 16);
						out[i] = v / 8388608;
					} else if (bps === 2) {
						out[i] = dv.getInt16(o, true) / 32768;
					} else {
						out[i] = dv.getInt32(o, true) / 2147483648;
					}
				}
				return { rate: fmt.rate, data: out };
			}
			p += 8 + len + (len & 1);
		}
		throw new Error('not a WAV file');
	}

	// ---------- FFT (in place, radix 2) ----------

	var twiddle = {};
	function fft(re, im, inverse) {
		var n = re.length, i, j, k, len;
		for (i = 1, j = 0; i < n; i++) {
			var bit = n >> 1;
			for (; j & bit; bit >>= 1) j ^= bit;
			j ^= bit;
			if (i < j) {
				var t = re[i]; re[i] = re[j]; re[j] = t;
				t = im[i]; im[i] = im[j]; im[j] = t;
			}
		}
		var tw = twiddle[n];
		if (!tw) {
			tw = { c: new Float64Array(n / 2), s: new Float64Array(n / 2) };
			for (i = 0; i < n / 2; i++) { tw.c[i] = Math.cos(2 * Math.PI * i / n); tw.s[i] = Math.sin(2 * Math.PI * i / n); }
			twiddle[n] = tw;
		}
		var sgn = inverse ? 1 : -1;
		for (len = 2; len <= n; len <<= 1) {
			var half = len >> 1, step = n / len;
			for (i = 0; i < n; i += len) {
				for (k = 0; k < half; k++) {
					var wr = tw.c[k * step], wi = sgn * tw.s[k * step];
					var a = i + k, b = a + half;
					var xr = re[b] * wr - im[b] * wi, xi = re[b] * wi + im[b] * wr;
					re[b] = re[a] - xr; im[b] = im[a] - xi;
					re[a] += xr; im[a] += xi;
				}
			}
		}
		if (inverse) for (i = 0; i < n; i++) { re[i] /= n; im[i] /= n; }
	}

	function pow2(n) { var p = 1; while (p < n) p <<= 1; return p; }

	// ---------- analysis ----------

	// Impulse response from recording and sweep; returns the windowed IR around the direct sound.
	function impulse(rec, sweep, rate) {
		var n = pow2(rec.length + sweep.length);
		var rr = new Float64Array(n), ri = new Float64Array(n), sr = new Float64Array(n), si = new Float64Array(n), i;
		rr.set(rec); sr.set(sweep);
		fft(rr, ri, false); fft(sr, si, false);
		var maxS = 0;
		for (i = 0; i < n; i++) { var m = sr[i] * sr[i] + si[i] * si[i]; if (m > maxS) maxS = m; }
		var df = rate / n;
		for (i = 0; i <= n / 2; i++) {
			var f = i * df;
			var inBand = f >= F_MIN * 0.8 && f <= Math.min(F_MAX * 1.05, rate / 2);
			var lam = maxS * (inBand ? 1e-6 : 1e3);
			var s2 = sr[i] * sr[i] + si[i] * si[i] + lam;
			var hr = (rr[i] * sr[i] + ri[i] * si[i]) / s2, hi = (ri[i] * sr[i] - rr[i] * si[i]) / s2;
			rr[i] = hr; ri[i] = hi;
			if (i > 0 && i < n / 2) { rr[n - i] = hr; ri[n - i] = -hi; }
		}
		fft(rr, ri, true);
		// direct sound: largest peak among the possible delays (0 .. recording length)
		var peak = 0, pv = 0, lim = rec.length;
		for (i = 0; i < lim; i++) { var a = Math.abs(rr[i]); if (a > pv) { pv = a; peak = i; } }
		var pre = Math.round(PRE_MS * rate / 1000), post = Math.round(POST_MS * rate / 1000);
		var start = Math.max(0, peak - pre), end = Math.min(n, peak + post);
		var len = end - start, w = new Float64Array(len), tail = Math.round(len * 0.2);
		for (i = 0; i < len; i++) {
			var g = 1;
			if (i < peak - start) g = 0.5 * (1 - Math.cos(Math.PI * i / Math.max(1, peak - start)));
			else if (i >= len - tail) g = 0.5 * (1 + Math.cos(Math.PI * (i - (len - tail)) / tail));
			w[i] = rr[start + i] * g;
		}
		return { ir: w, delay: peak / rate };
	}

	// Power spectrum of the windowed IR, kept as a prefix sum for fast fractional-octave averages.
	function spectrum(ir, rate) {
		var n = Math.max(SPEC_N, pow2(ir.length));
		var re = new Float64Array(n), im = new Float64Array(n), i;
		re.set(ir);
		fft(re, im, false);
		var half = n / 2, cum = new Float64Array(half + 2);
		for (i = 0; i <= half; i++) cum[i + 1] = cum[i] + re[i] * re[i] + im[i] * im[i];
		return { cum: cum, df: rate / n, half: half };
	}

	function grid() {
		var g = [], f = F_MIN;
		while (f <= F_MAX * 1.0001) { g.push(f); f *= Math.pow(2, 1 / GRID_PER_OCT); }
		return g;
	}
	var GRID = grid();

	function calDb(f) {
		var c = state.cal;
		if (!c || !c.length) return 0;
		if (f <= c[0][0]) return c[0][1];
		if (f >= c[c.length - 1][0]) return c[c.length - 1][1];
		var lo = 0, hi = c.length - 1;
		while (hi - lo > 1) { var mid = (lo + hi) >> 1; if (c[mid][0] <= f) lo = mid; else hi = mid; }
		var t = Math.log(f / c[lo][0]) / Math.log(c[hi][0] / c[lo][0]);
		return c[lo][1] + t * (c[hi][1] - c[lo][1]);
	}

	// Smoothed response on GRID as linear power (calibration applied).
	// The calibration file belongs to the measurement microphone; a phone's own mic has none.
	function calibratedMic(m) { return !m || /umik|umm-|emm-|minidsp/i.test(m.device_name || ''); }

	function smoothed(sp, frac, noCal) {
		var out = new Float64Array(GRID.length), k = Math.pow(2, 1 / (2 * frac));
		for (var j = 0; j < GRID.length; j++) {
			var f = GRID[j];
			var a = Math.max(1, Math.floor(f / k / sp.df)), b = Math.min(sp.half, Math.ceil(f * k / sp.df));
			if (b < a) b = a;
			var p = (sp.cum[b + 1] - sp.cum[a]) / (b - a + 1);
			out[j] = noCal ? p : p * Math.pow(10, -calDb(f) / 10);
		}
		return out;
	}

	function getSweep(name, ch) {
		if (state.sweeps[name]) return Promise.resolve(state.sweeps[name]);
		return fetch('/plugins/RoomEQ/sweep/' + name + '.wav').then(function (r) {
			if (!r.ok) throw new Error('sweep ' + r.status);
			return r.arrayBuffer();
		}).then(function (b) {
			var w = parseWav(b, ch === 'R' ? 1 : 0);
			state.sweeps[name] = w.data;
			return w.data;
		});
	}

	function analyze(m) {
		if (state.cache[m.id]) return Promise.resolve(state.cache[m.id]);
		var sweepName = m.sweep;
		return Promise.all([
			fetch('/plugins/RoomEQ/rec/' + m.id + '.wav').then(function (r) {
				if (!r.ok) throw new Error('recording ' + r.status);
				return r.arrayBuffer();
			}),
			getSweep(sweepName, m.channel)
		]).then(function (x) {
			var rec = parseWav(x[0], 0), peak = 0, i;
			for (i = 0; i < rec.data.length; i++) { var a = Math.abs(rec.data[i]); if (a > peak) peak = a; }
			var imp = impulse(rec.data, x[1], rec.rate);
			var res = { sp: spectrum(imp.ir, rec.rate), peakDb: 20 * Math.log10(peak + 1e-12), delay: imp.delay };
			state.cache[m.id] = res;
			return res;
		});
	}

	// ---------- room modes ----------

	var SOUND = 343, MODE_MAX = 200;    // above about 200 Hz a home room no longer acts as separate modes

	// Axial modes of each dimension (orders 1..) and the first tangential modes, below MODE_MAX Hz.
	function roomModes(d) {
		var out = [], names = ['L', 'W', 'H'], i, n;
		for (i = 0; i < 3; i++) {
			for (n = 1; n * SOUND / (2 * d[i]) <= MODE_MAX; n++) {
				out.push({ f: n * SOUND / (2 * d[i]), kind: names[i], label: names[i] + n });
			}
		}
		[[0, 1], [0, 2], [1, 2]].forEach(function (p) {
			var f = SOUND / 2 * Math.sqrt(1 / (d[p[0]] * d[p[0]]) + 1 / (d[p[1]] * d[p[1]]));
			if (f <= MODE_MAX) out.push({ f: f, kind: 'T', label: names[p[0]] + names[p[1]] });
		});
		return out.sort(function (a, b) { return a.f - b.f; });
	}

	function roomDims() {
		var d = [+$('room-l').value, +$('room-w').value, +$('room-h').value];
		return d.every(function (x) { return x >= 1 && x <= 50; }) ? d : null;
	}

	// ---------- graph ----------

	function css(v) { return getComputedStyle(document.documentElement).getPropertyValue(v).trim(); }

	function draw(curves, modes) {
		var cv = $('graph'), dpr = window.devicePixelRatio || 1;
		var W = cv.clientWidth, H = Math.round(Math.min(420, Math.max(260, W * 0.5)));
		cv.style.height = H + 'px';
		cv.width = W * dpr; cv.height = H * dpr;
		var g = cv.getContext('2d');
		g.setTransform(dpr, 0, 0, dpr, 0, 0);
		g.clearRect(0, 0, W, H);
		var L = 40, R = 10, T = 10, B = 24, pw = W - L - R, ph = H - T - B;
		var yMin = -30, yMax = 15;
		curves.forEach(function (c) {
			for (var j = 0; j < c.db.length; j++) {
				if (c.db[j] > yMax - 3) yMax = Math.ceil((c.db[j] + 3) / 5) * 5;
				if (c.db[j] < yMin + 3) yMin = Math.floor((c.db[j] - 3) / 5) * 5;
			}
		});
		yMin = Math.max(yMin, -60); yMax = Math.min(yMax, 40);
		var lx = function (f) { return L + pw * Math.log(f / F_MIN) / Math.log(F_MAX / F_MIN); };
		var ly = function (d) { return T + ph * (yMax - d) / (yMax - yMin); };
		g.font = '11px system-ui, sans-serif';
		g.lineWidth = 1;
		g.strokeStyle = css('--grid'); g.fillStyle = css('--axis');
		[20, 30, 50, 100, 200, 300, 500, 1000, 2000, 3000, 5000, 10000, 20000].forEach(function (f) {
			var x = Math.round(lx(f)) + 0.5;
			g.beginPath(); g.moveTo(x, T); g.lineTo(x, T + ph); g.stroke();
			if ([30, 300, 3000].indexOf(f) < 0) {
				g.textAlign = 'center';
				g.fillText(f >= 1000 ? (f / 1000) + 'k' : String(f), x, H - 6);
			}
		});
		for (var d = yMin; d <= yMax; d += 5) {
			var y = Math.round(ly(d)) + 0.5;
			g.beginPath(); g.moveTo(L, y); g.lineTo(L + pw, y); g.stroke();
			g.textAlign = 'right';
			g.fillText(String(d), L - 6, y + 4);
		}
		// room modes: dashed lines, labels staggered in three rows so close ones do not overlap
		(modes || []).forEach(function (m, i) {
			var x = Math.round(lx(m.f)) + 0.5, col = css('--mode-' + m.kind.toLowerCase());
			g.save();
			g.strokeStyle = col; g.fillStyle = col;
			g.globalAlpha = m.kind === 'T' ? 0.45 : 0.75;
			g.setLineDash(m.kind === 'T' ? [2, 4] : [5, 4]);
			g.beginPath(); g.moveTo(x, T + 14 + (i % 3) * 11); g.lineTo(x, T + ph); g.stroke();
			g.setLineDash([]);
			g.globalAlpha = 1;
			g.textAlign = 'center';
			g.font = '10px system-ui, sans-serif';
			g.fillText(m.label, x, T + 10 + (i % 3) * 11);
			g.restore();
		});
		g.save();
		g.beginPath(); g.rect(L, T, pw, ph); g.clip();
		curves.forEach(function (c) {
			g.strokeStyle = c.color; g.globalAlpha = c.alpha; g.lineWidth = c.width;
			g.setLineDash(c.dash || []);
			g.beginPath();
			for (var j = 0; j < GRID.length; j++) {
				var x = lx(GRID[j]), yy = ly(c.db[j]);
				if (j) g.lineTo(x, yy); else g.moveTo(x, yy);
			}
			g.stroke();
		});
		g.restore();
		g.setLineDash([]);
		g.globalAlpha = 1;
	}

	// ---------- correction (F2) ----------

	var PEQ = window.RoomEQPeq;
	var FIT_FRAC = 6;    // the fit works on 1/6 octave: finer detail is not the same two seats apart

	function corrOpts() {
		return { target: $('target').value, fmax: +$('fmax').value, maxBoost: +$('boost').value, count: +$('count').value };
	}

	function corrSave() {
		var r = curRoom();
		if (!r) return;
		try { localStorage.setItem('roomeq.corr.' + r.id, JSON.stringify(corrOpts())); } catch (e) { /* private mode */ }
	}

	function corrLoad() {
		var r = curRoom(), o = null;
		if (!r || state.corrRoom === r.id) return;
		state.corrRoom = r.id;
		try { o = JSON.parse(localStorage.getItem('roomeq.corr.' + r.id) || 'null'); } catch (e) { /* private mode */ }
		o = o || { target: 'harman', fmax: 500, maxBoost: 0, count: 8 };
		$('target').value = o.target; $('fmax').value = String(o.fmax);
		$('boost').value = String(o.maxBoost); $('count').value = String(o.count);
	}

	// fit per channel, remembered until the measurements or the settings change
	function corrections(byCh, off) {
		var o = corrOpts(), tgt = PEQ.target(o.target, GRID), out = { target: tgt, ch: {} };
		['L', 'R'].forEach(function (ch) {
			var list = byCh[ch];
			if (!list.length) return;
			var key = JSON.stringify([o, list.map(function (m) { return m.id; }), !!state.cal, off.toFixed(2)]);
			if (state.fit[ch] && state.fit[ch].key === key) { out.ch[ch] = state.fit[ch]; return; }
			var a = new Float64Array(GRID.length);
			list.forEach(function (m) {
				var p = smoothed(state.cache[m.id].sp, FIT_FRAC, !calibratedMic(m));
				for (var j = 0; j < a.length; j++) a[j] += p[j] / list.length;
			});
			for (var j = 0; j < a.length; j++) a[j] = 10 * Math.log10(a[j] + 1e-30) - off;
			var r = PEQ.fit(a, tgt, GRID, { fmax: o.fmax, maxBoost: o.maxBoost, count: o.count });
			r.key = key;
			r.preamp = Math.max(0, Math.max.apply(null, Array.prototype.slice.call(r.db)));
			state.fit[ch] = r;
			out.ch[ch] = r;
		});
		return out;
	}

	function copyText(t) {
		if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(t);
		var ta = document.createElement('textarea');
		ta.value = t; ta.style.position = 'fixed'; ta.style.opacity = '0';
		document.body.appendChild(ta); ta.select();
		try { document.execCommand('copy'); } finally { document.body.removeChild(ta); }
		return Promise.resolve();
	}

	function renderPeq(corr) {
		var html = ['L', 'R'].filter(function (ch) { return corr && corr.ch[ch]; }).map(function (ch) {
			var r = corr.ch[ch], color = css(ch === 'L' ? '--left' : '--right');
			var rows = r.filters.map(function (p, i) {
				return '<tr><td>' + (i + 1) + '</td><td>' + p.f.toFixed(1) + ' Hz</td><td>' + (p.g > 0 ? '+' : '') + p.g.toFixed(1)
					+ ' dB</td><td>' + p.q.toFixed(2) + '</td></tr>';
			}).join('') || '<tr><td colspan="4" class="muted">Nothing to correct: within 1 dB of the target.</td></tr>';
			return '<div class="peq-ch"><div class="row between"><b style="color:' + color + '">' + (ch === 'L' ? 'Left' : 'Right')
				+ '</b><button data-copy="' + ch + '"' + (r.filters.length ? '' : ' disabled') + '>Copy (REW format)</button></div>'
				+ '<table class="list"><thead><tr><th>#</th><th>Frequency</th><th>Gain</th><th>Q</th></tr></thead><tbody>' + rows + '</tbody></table>'
				+ (r.preamp > 0.05 ? '<div class="muted">Needs a preamp of -' + r.preamp.toFixed(1) + ' dB (no clipping on the boosts).</div>' : '')
				+ '</div>';
		}).join('');
		$('peq').innerHTML = html || '<p class="muted">No measurements selected.</p>';
		state.lastCorr = corr;
	}

	function render() {
		var st = state.status;
		if (!st) return;
		var frac = +$('smooth').value;
		var sel = roomMs().filter(function (m) { return state.checked[m.id] !== false && state.cache[m.id]; });
		var byCh = { L: [], R: [] };
		sel.forEach(function (m) { byCh[m.channel].push(smoothed(state.cache[m.id].sp, frac, !calibratedMic(m))); });
		var avg = {}, ref = 0, refN = 0;
		['L', 'R'].forEach(function (ch) {
			var list = byCh[ch];
			if (!list.length) return;
			var a = new Float64Array(GRID.length);
			list.forEach(function (p) { for (var j = 0; j < a.length; j++) a[j] += p[j] / list.length; });
			avg[ch] = a;
			for (var j = 0; j < GRID.length; j++) {
				if (GRID[j] >= 200 && GRID[j] <= 2000) { ref += 10 * Math.log10(a[j] + 1e-30); refN++; }
			}
		});
		var off = refN ? ref / refN : 0;
		var toDb = function (p) { var o = new Float64Array(p.length); for (var j = 0; j < p.length; j++) o[j] = 10 * Math.log10(p[j] + 1e-30) - off; return o; };
		var curves = [], color = { L: css('--left'), R: css('--right') };
		corrLoad();
		var selCh = { L: [], R: [] };
		sel.forEach(function (m) { selCh[m.channel].push(m); });
		var corr = refN ? corrections(selCh, off) : null, showC = corr && $('showcorr').checked;
		renderPeq(corr);
		['L', 'R'].forEach(function (ch) {
			if (byCh[ch].length > 1 && !showC) byCh[ch].forEach(function (p) { curves.push({ db: toDb(p), color: color[ch], alpha: 0.35, width: 1 }); });
			if (!avg[ch]) return;
			var db = toDb(avg[ch]);
			curves.push({ db: db, color: color[ch], alpha: showC ? 0.45 : 1, width: showC ? 1.5 : 2.2 });
			if (showC && corr.ch[ch]) {
				var c = new Float64Array(db.length), f = corr.ch[ch].db;
				for (var j = 0; j < db.length; j++) c[j] = db[j] + f[j];
				curves.push({ db: c, color: color[ch], alpha: 1, width: 2.2 });
			}
		});
		if (showC) curves.push({ db: corr.target, color: css('--fg'), alpha: 0.7, width: 1.5, dash: [6, 4] });
		var dims = roomDims(), modes = dims && $('modes').checked ? roomModes(dims) : null;
		draw(curves, modes);
		var leg = [];
		['L', 'R'].forEach(function (ch) {
			if (avg[ch]) leg.push('<span><i style="background:' + color[ch] + '"></i>' + (ch === 'L' ? 'Left' : 'Right')
				+ (showC ? ' (thin: measured, thick: corrected)' : byCh[ch].length > 1 ? ' (average of ' + byCh[ch].length + ', thin: positions)' : '') + '</span>');
		});
		if (showC) leg.push('<span><i style="background:none;border-top:2px dashed ' + css('--fg') + '"></i>Target: '
			+ esc(PEQ.TARGETS[$('target').value].name) + '</span>');
		if (modes) {
			leg.push('<span>Room modes: <b style="color:' + css('--mode-l') + '">L</b> length, <b style="color:' + css('--mode-w')
				+ '">W</b> width, <b style="color:' + css('--mode-h') + '">H</b> height (axial, order 1, 2...), '
				+ '<b style="color:' + css('--mode-t') + '">LW LH WH</b> first tangential</span>');
		}
		leg.push('<span>0 dB = mean of 200 Hz - 2 kHz' + (state.cal ? '' : ', no mic calibration') + '</span>');
		$('legend').innerHTML = leg.join('');
	}

	// ---------- list ----------

	function esc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }

	function fmtTime(id) { return id.slice(6, 8) + '.' + id.slice(4, 6) + '. ' + id.slice(9, 11) + ':' + id.slice(11, 13) + ':' + id.slice(13, 15); }

	function renderList() {
		var ms = roomMs();
		// a position being typed in must not be wiped by a refresh
		if (document.activeElement && document.activeElement.classList.contains('pos')) return;
		$('list').innerHTML = ms.slice().reverse().map(function (m) {
			var c = state.cache[m.id], pk = c ? c.peakDb : null;
			var bad = pk != null && (pk > -1 || pk < -40);
			return '<tr><td><input type="checkbox" data-id="' + esc(m.id) + '"' + (state.checked[m.id] !== false ? ' checked' : '') + '></td>'
				+ '<td>' + esc(fmtTime(m.id)) + '</td><td>' + esc(m.channel) + '</td><td><input class="pos" type="text" maxlength="40" data-pos="' + esc(m.id)
					+ '" value="' + esc(m.label) + '" placeholder="add position" aria-label="Position"></td>'
				+ '<td>' + esc(m.level) + '</td><td' + (bad ? ' class="bad"' : '') + '>' + (pk == null ? '...' : pk.toFixed(1)) + '</td>'
				+ '<td>' + esc((m.device === 'browser' ? 'device: ' : 'server: ') + (m.device_name || '')) + (calibratedMic(m) && state.cal ? ' (cal)' : '') + '</td>'
				+ '<td>' + esc(m.player_name) + '</td></tr>';
		}).join('') || '<tr><td colspan="8" class="muted">No measurements yet.</td></tr>';
	}

	function analyzeAll() {
		var ms = roomMs();
		var todo = ms.filter(function (m) { return !state.cache[m.id]; });
		var next = function () {
			var m = todo.shift();
			if (!m) { renderList(); render(); return; }
			setTimeout(function () {
				analyze(m).then(function (r) {
					if (r.peakDb > -1) msg('Recording ' + fmtTime(m.id) + ' clipped (peak ' + r.peakDb.toFixed(1) + ' dBFS). Lower the level.', 'warn');
					else if (r.peakDb < -40) msg('Recording ' + fmtTime(m.id) + ' is very quiet (peak ' + r.peakDb.toFixed(1) + ' dBFS). Raise the level or the amplifier.', 'warn');
				}).catch(function (e) { msg('Analysis of ' + m.id + ' failed: ' + e.message, 'err'); })
					.then(function () { renderList(); render(); next(); });
			}, 10);
		};
		next();
	}

	// ---------- rooms ----------

	function curRoom() {
		var st = state.status || {};
		return (st.rooms || []).filter(function (r) { return r.id === st.room; })[0];
	}

	// measurements of the current room
	function roomMs() {
		var st = state.status || {};
		return (st.measurements || []).filter(function (m) { return m.room === st.room; });
	}

	function roomCmd(args) {
		return rpc('', ['roomeq', 'room'].concat(args)).then(function (r) {
			if (r.error) msg({ bad_room: 'Room size: three numbers in meters, 1 to 50.', last_room: 'The last room cannot be deleted.' }[r.error] || r.error, 'err');
			return refresh();
		}).then(render);
	}

	// ---------- microphone on this device (phone, laptop) ----------

	var local = { stream: null, ctx: null, raf: 0 };

	function localSection(st) {
		var secure = window.isSecureContext && !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
		$('local-secure').hidden = !secure;
		$('local-insecure').hidden = secure || !st.https_port;
		$('local-nohttps').hidden = secure || !!st.https_port;
		var rw = $('recwith');
		rw.options[1].disabled = !secure;
		if (!state.recwithSet) {
			var saved = null;
			try { saved = localStorage.getItem('roomeq.recwith'); } catch (e) { /* private mode */ }
			rw.value = secure && saved === 'local' ? 'local' : 'server';
			state.recwithSet = true;
		}
		if (!secure) rw.value = 'server';
		$('device-wrap').hidden = rw.value === 'local';
		if (!secure && st.https_port) {
			var url = 'https://' + location.hostname + ':' + st.https_port + location.pathname;
			$('https-link').href = url;
			$('https-link').textContent = url;
		}
	}

	function localStop() {
		cancelAnimationFrame(local.raf);
		if (local.stream) local.stream.getTracks().forEach(function (t) { t.stop(); });
		if (local.ctx) local.ctx.close();
		local.stream = local.ctx = null;
		$('local-meter').hidden = true;
		$('local-test').textContent = 'Test microphone';
	}

	// The raw microphone: no echo cancellation, noise suppression or automatic gain (they ruin a measurement).
	function localOpen() {
		var dev = $('local-dev').value;
		var c = { echoCancellation: false, noiseSuppression: false, autoGainControl: false, channelCount: 1, sampleRate: 48000 };
		if (dev) c.deviceId = { exact: dev };
		return navigator.mediaDevices.getUserMedia({ audio: c });
	}

	function localDevices() {
		return navigator.mediaDevices.enumerateDevices().then(function (list) {
			var sel = $('local-dev'), cur = sel.value;
			var ins = list.filter(function (d) { return d.kind === 'audioinput'; });
			sel.innerHTML = '<option value="">Default microphone</option>' + ins.map(function (d, i) {
				return '<option value="' + esc(d.deviceId) + '">' + esc(d.label || 'Microphone ' + (i + 1)) + '</option>';
			}).join('');
			if (cur && ins.some(function (d) { return d.deviceId === cur; })) sel.value = cur;
			else {
				var umik = ins.filter(function (d) { return /umik|umm-|minidsp/i.test(d.label); })[0];
				if (umik) sel.value = umik.deviceId;
			}
		});
	}

	function localTest() {
		if (local.stream) { localStop(); return; }
		localOpen().then(function (stream) {
			local.stream = stream;
			var tr = stream.getAudioTracks()[0], s = tr.getSettings ? tr.getSettings() : {};
			local.ctx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate: 48000 });
			var src = local.ctx.createMediaStreamSource(stream), an = local.ctx.createAnalyser();
			an.fftSize = 4096;
			src.connect(an);
			var buf = new Float32Array(an.fftSize), peakHold = -120, holdT = 0;
			var tick = function () {
				an.getFloatTimeDomainData(buf);
				var pk = 0, sum = 0;
				for (var i = 0; i < buf.length; i++) { var a = Math.abs(buf[i]); if (a > pk) pk = a; sum += buf[i] * buf[i]; }
				var rms = 10 * Math.log10(sum / buf.length + 1e-20), pkDb = 20 * Math.log10(pk + 1e-10);
				var now = performance.now();
				if (pkDb > peakHold || now - holdT > 2000) { peakHold = pkDb; holdT = now; }
				var f = $('local-fill');
				f.style.width = Math.max(0, Math.min(100, (rms + 90) / 90 * 100)) + '%';
				f.className = peakHold > -1 ? 'hot' : '';
				$('local-info').innerHTML = 'Level ' + rms.toFixed(1) + ' dBFS RMS, peak ' + peakHold.toFixed(1) + ' dBFS<br>'
					+ esc(tr.label || 'microphone') + ' - ' + (local.ctx.sampleRate / 1000) + ' kHz'
					+ (s.sampleRate && s.sampleRate !== local.ctx.sampleRate ? ' (device ' + s.sampleRate / 1000 + ' kHz)' : '')
					+ '<br>Echo cancellation ' + onOff(s.echoCancellation) + ', noise suppression ' + onOff(s.noiseSuppression)
					+ ', automatic gain ' + onOff(s.autoGainControl)
					+ (s.echoCancellation || s.noiseSuppression || s.autoGainControl ? ' - <b>processing is on: not usable for measuring</b>' : '');
				local.raf = requestAnimationFrame(tick);
			};
			$('local-meter').hidden = false;
			$('local-test').textContent = 'Stop test';
			tick();
			return localDevices();
		}).catch(function (e) {
			localStop();
			msg('Microphone: ' + (e.name === 'NotAllowedError' ? 'permission denied.' : e.message || e.name), 'err');
		});
	}

	// ---------- measuring with this device's microphone ----------

	function wait(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }

	function wav24(x, rate) {
		var n = x.length, b = new ArrayBuffer(44 + n * 3), dv = new DataView(b), i;
		var s = function (o, t) { for (var k = 0; k < 4; k++) dv.setUint8(o + k, t.charCodeAt(k)); };
		s(0, 'RIFF'); dv.setUint32(4, 36 + n * 3, true); s(8, 'WAVE'); s(12, 'fmt ');
		dv.setUint32(16, 16, true); dv.setUint16(20, 1, true); dv.setUint16(22, 1, true);
		dv.setUint32(24, rate, true); dv.setUint32(28, rate * 3, true); dv.setUint16(32, 3, true); dv.setUint16(34, 24, true);
		s(36, 'data'); dv.setUint32(40, n * 3, true);
		for (i = 0; i < n; i++) {
			var v = Math.max(-8388608, Math.min(8388607, Math.round(x[i] * 8388607)));
			dv.setUint8(44 + i * 3, v & 255); dv.setUint8(45 + i * 3, (v >> 8) & 255); dv.setUint8(46 + i * 3, (v >> 16) & 255);
		}
		return new Uint8Array(b);
	}

	// stereo 24-bit WAV from two channels of the same length
	function wav24stereo(l, r, rate) {
		var n = l.length, b = new ArrayBuffer(44 + n * 6), dv = new DataView(b), i, k;
		var s = function (o, t) { for (var j = 0; j < 4; j++) dv.setUint8(o + j, t.charCodeAt(j)); };
		s(0, 'RIFF'); dv.setUint32(4, 36 + n * 6, true); s(8, 'WAVE'); s(12, 'fmt ');
		dv.setUint32(16, 16, true); dv.setUint16(20, 1, true); dv.setUint16(22, 2, true);
		dv.setUint32(24, rate, true); dv.setUint32(28, rate * 6, true); dv.setUint16(32, 6, true); dv.setUint16(34, 24, true);
		s(36, 'data'); dv.setUint32(40, n * 6, true);
		for (i = 0; i < n; i++) {
			[l[i], r[i]].forEach(function (x, c) {
				var v = Math.max(-8388608, Math.min(8388607, Math.round(x * 8388607))), o = 44 + i * 6 + c * 3;
				dv.setUint8(o, v & 255); dv.setUint8(o + 1, (v >> 8) & 255); dv.setUint8(o + 2, (v >> 16) & 255);
			});
		}
		return new Uint8Array(b);
	}

	// ---------- SqueezeDSP ----------

	var FIR_N = 32768;    // 0.34 s at 96 kHz: the filters have died out long before

	function dspRefresh() {
		return rpc('', ['roomeq', 'dsp']).then(function (d) {
			state.dsp = d;
			dspShow();
		});
	}

	function dspShow() {
		var d = state.dsp || {}, pl = $('player'), id = pl.value;
		$('dsp').hidden = !d.installed;
		$('dsp-missing').hidden = !!d.installed;
		if (!d.installed) return;
		var name = pl.options[pl.selectedIndex] ? pl.options[pl.selectedIndex].text : 'player';
		$('dsp-apply').textContent = 'Apply to ' + name;
		var p = (d.players || []).filter(function (x) { return x.id === id; })[0];
		$('dsp-off').disabled = !(p && p.eq);
		var t = 'Not corrected: plays natively.';
		if (p && p.eq) {
			t = 'Correction on' + (p.time ? ' since ' + new Date(p.time * 1000).toLocaleString() : '')
				+ (p.room ? ', room ' + p.room : '') + (p.target ? ', target ' + p.target : '')
				+ '. FLAC/PCM: ' + p.flc + ', DSD: ' + p.dsf + '.';
		}
		$('dsp-state').textContent = t;
	}

	function dspApply() {
		var corr = state.lastCorr, player = $('player').value;
		if (!corr || !player) return;
		var irs = ['L', 'R'].map(function (ch) { return PEQ.impulse(corr.ch[ch] ? corr.ch[ch].filters : [], FIR_N); });
		var pre = Math.max(corr.ch.L ? corr.ch.L.preamp : 0, corr.ch.R ? corr.ch.R.preamp : 0);
		pre = pre > 0 ? -Math.ceil(pre * 10) / 10 : 0;
		var r = curRoom() || {}, o = corrOpts();
		var info = {
			room: r.name, target: PEQ.TARGETS[o.target].name, fmax: o.fmax, boost: o.maxBoost,
			left: corr.ch.L ? PEQ.rewText(corr.ch.L.filters) : '', right: corr.ch.R ? PEQ.rewText(corr.ch.R.filters) : ''
		};
		var infoB64 = btoa(unescape(encodeURIComponent(JSON.stringify(info))));
		$('dsp-apply').disabled = true;
		rpc(player, ['roomeq', 'dspapply', 'wav:' + b64(wav24stereo(irs[0], irs[1], PEQ.FS)), 'preamp:' + pre, 'info:' + infoB64])
			.then(function (res) {
				if (res.error) msg('Could not apply the correction: ' + res.error, 'err');
				else msg('Correction applied. A track that is playing picks it up at once; DSD stays native.');
				return dspRefresh();
			}).then(function () { $('dsp-apply').disabled = false; });
	}

	function dspOff() {
		var player = $('player').value;
		rpc(player, ['roomeq', 'dspoff']).then(function (res) {
			if (res.error) msg('Could not turn the correction off: ' + res.error, 'err');
			else msg('Correction off: the player plays natively again.');
			return dspRefresh();
		});
	}

	function b64(u8) {
		var s = '', i;
		for (i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000));
		return btoa(s);
	}

	// The server stops the sweep and waits for the upload when its state leaves 'measuring'.
	function waitIdle(tries) {
		return rpc('', ['roomeq', 'status']).then(function (st) {
			if (st.state !== 'measuring' || tries <= 0) return st;
			return wait(500).then(function () { return waitIdle(tries - 1); });
		});
	}

	function localMeasure(chs) {
		if (state.localBusy) return;
		state.localBusy = true;
		$('measure').disabled = true;
		msg('');
		var wake = null;
		try { if (navigator.wakeLock) navigator.wakeLock.request('screen').then(function (w) { wake = w; }, function () {}); } catch (e) { /* none */ }
		if (local.stream) localStop();
		// made inside the click handler: iOS allows audio only from a user action
		var ctx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate: 48000 });
		if (ctx.resume) ctx.resume();
		var stream = null, rec = null;
		var player = $('player').value, att = Math.abs(Math.round(+$('level').value || -20)), label = $('label').value.trim();
		localOpen().then(function (s) {
			stream = s;
			if (ctx.sampleRate !== 48000) throw new Error('this browser records at ' + ctx.sampleRate + ' Hz, 48000 Hz is needed');
			var tr = stream.getAudioTracks()[0], mic = tr.label || 'device microphone';
			var src = ctx.createMediaStreamSource(stream), sp = ctx.createScriptProcessor(4096, 1, 1), mute = ctx.createGain();
			mute.gain.value = 0;
			src.connect(sp); sp.connect(mute); mute.connect(ctx.destination);
			sp.onaudioprocess = function (e) { if (rec) rec.push(new Float32Array(e.inputBuffer.getChannelData(0))); };
			var one = function (i) {
				if (i >= chs.length) return null;
				rec = [];    // recording starts before the sweep is asked for
				return wait(300).then(function () {
					return rpc(player, ['roomeq', 'measure', 'channel:' + chs[i], 'level:' + att, 'label:' + label, 'remote:1', 'mic:' + mic]);
				}).then(function (r) {
					if (r.error) throw new Error(ERRORS[r.error] || r.error);
					schedule(300);
					return wait((+r.seconds + 0.5) * 1000).then(function () { return waitIdle(30); }).then(function (st) {
						var chunks = rec, n = 0, k = 0, j, pk = 0;
						rec = null;
						if (st.last_error) throw new Error(ERRORS[st.last_error] || st.last_error);
						chunks.forEach(function (c) { n += c.length; });
						var all = new Float32Array(n);
						chunks.forEach(function (c) { all.set(c, k); k += c.length; });
						for (j = 0; j < n; j++) { var a = Math.abs(all[j]); if (a > pk) pk = a; }
						$('prog-text').textContent = 'Uploading the recording...';
						return rpc('', ['roomeq', 'upload', 'id:' + r.id, 'b64:' + b64(wav24(all, ctx.sampleRate)),
							'peak:' + (20 * Math.log10(pk + 1e-12)).toFixed(1)]);
					}).then(function (u) {
						if (u.error) throw new Error('upload: ' + (ERRORS[u.error] || u.error));
						return refresh();
					});
				}).then(function () { return one(i + 1); });
			};
			return one(0);
		}).catch(function (e) {
			msg('Measuring with this device: ' + (e.name === 'NotAllowedError' ? 'microphone permission denied.' : e.message || e.name), 'err');
		}).then(function () {
			if (stream) stream.getTracks().forEach(function (t) { t.stop(); });
			ctx.close();
			if (wake) wake.release();
			state.localBusy = false;
			$('prog-text').textContent = '';
			refresh();
		});
	}

	function onOff(v) { return v === undefined ? 'unknown' : (v ? 'ON' : 'off'); }

	// ---------- status / measure ----------

	function applyStatus(st) {
		state.status = st;
		$('ver').textContent = st.version ? 'v' + st.version : '';
		var saved = null;
		try { saved = localStorage.getItem('roomeq.player'); } catch (e) { /* private mode */ }
		var ps = $('player'), cur = ps.value || saved || document.body.dataset.player;
		ps.innerHTML = (st.players || []).map(function (p) { return '<option value="' + esc(p.id) + '">' + esc(p.name) + '</option>'; }).join('');
		if (cur) ps.value = cur;
		var ds = $('device');
		ds.innerHTML = (st.devices || []).map(function (d) { return '<option value="' + esc(d.device) + '">' + esc(d.name) + '</option>'; }).join('')
			|| '<option value="">(none)</option>';
		if (st.device) ds.value = st.device;
		if (!state.levelSet && st.level) { $('level').value = -st.level; state.levelSet = true; }
		localSection(st);
		if (!state.modesSet) { $('modes').checked = st.modes !== 0; state.modesSet = true; }
		var rs = $('room'), rooms = st.rooms || [];
		rs.innerHTML = rooms.map(function (r) { return '<option value="' + esc(r.id) + '">' + esc(r.name) + '</option>'; }).join('');
		rs.value = st.room;
		$('room-delete').disabled = rooms.length < 2;
		if (state.roomId !== st.room) {
			// another room: its size, its player, its measurements
			var room = curRoom() || {};
			var rd = String(room.dims || '').split('x');
			['room-l', 'room-w', 'room-h'].forEach(function (id, i) { $(id).value = rd.length === 3 ? rd[i] : ''; });
			if (room.player && (st.players || []).some(function (p) { return p.id === room.player; })) ps.value = room.player;
			state.roomId = st.room;
			render();
		}
		$('calstate').textContent = st.calibrated ? (state.calInfo || 'Calibration loaded.') : 'No calibration file loaded.';
		$('calstate').className = st.calibrated ? 'ok' : 'muted';
		var running = st.state === 'measuring';
		$('measure').disabled = running || !!state.localBusy;
		$('stop').hidden = !running;
		$('prog').hidden = !running;
		if (running) {
			$('prog-fill').style.width = Math.min(100, 100 * st.elapsed / st.total) + '%';
			$('prog-text').textContent = 'Measuring ' + (st.channel === 'R' ? 'right' : 'left') + ' channel...';
		} else {
			$('prog-text').textContent = '';
		}
		renderList();
	}

	function refresh() {
		return rpc('', ['roomeq', 'status']).then(function (st) {
			var was = state.status && state.status.state;
			applyStatus(st);
			if (st.state === 'measuring') { schedule(500); return st; }
			if (was === 'measuring') {
				if (st.last_error) { msg(ERRORS[st.last_error] || st.last_error, 'err'); state.queue = []; }
				else if (state.queue.length) { startOne(state.queue.shift()); }
				else msg('');
			}
			analyzeAll();
			return st;
		});
	}

	function schedule(ms) { clearTimeout(state.poll); state.poll = setTimeout(refresh, ms); }

	function startOne(ch) {
		var player = $('player').value;
		var att = Math.abs(Math.round(+$('level').value || -20));
		rpc(player, ['roomeq', 'measure', 'channel:' + ch, 'level:' + att, 'label:' + $('label').value.trim()]).then(function (r) {
			if (r.error) { msg(ERRORS[r.error] || r.error, 'err'); state.queue = []; return refresh(); }
			msg('');
			schedule(300);
		});
	}

	function loadCal() {
		return rpc('', ['roomeq', 'calget']).then(function (r) {
			var pts = [], head = '';
			String(r.text || '').split(/\r?\n/).forEach(function (l) {
				var m = l.match(/^\s*(\d+(?:\.\d+)?)\s+([-+]?\d+(?:\.\d+)?)/);
				if (m) pts.push([+m[1], +m[2]]);
				else if (!head && l.trim()) head = l.trim().replace(/^"|"$/g, '');
			});
			var serno = head.match(/SERNO:\s*(\S+)/);
			state.calInfo = pts.length ? 'Loaded: ' + (serno ? 'serial ' + serno[1] + ', ' : '') + pts.length + ' points, '
				+ pts[0][0].toFixed(0) + ' Hz - ' + (pts[pts.length - 1][0] / 1000).toFixed(1) + ' kHz.' : '';
			pts.sort(function (a, b) { return a[0] - b[0]; });
			state.cal = pts.length ? pts : null;
		});
	}

	state.checked = {};

	$('measure').addEventListener('click', function () {
		var ch = $('channel').value;
		try { localStorage.setItem('roomeq.player', $('player').value); } catch (e) { /* private mode */ }
		if ($('recwith').value === 'local') {
			state.queue = [];
			localMeasure(ch === 'LR' ? ['L', 'R'] : [ch]);
			return;
		}
		state.queue = ch === 'LR' ? ['R'] : [];
		startOne(ch === 'LR' ? 'L' : ch);
	});
	$('recwith').addEventListener('change', function () {
		$('device-wrap').hidden = $('recwith').value === 'local';
		try { localStorage.setItem('roomeq.recwith', $('recwith').value); } catch (e) { /* private mode */ }
	});
	$('stop').addEventListener('click', function () { state.queue = []; rpc('', ['roomeq', 'stop']).then(refresh); });
	$('device').addEventListener('change', function () { rpc('', ['roomeq', 'device', 'device:' + $('device').value]); });
	$('smooth').addEventListener('change', render);
	['target', 'fmax', 'boost', 'count'].forEach(function (id) {
		$(id).addEventListener('change', function () { corrSave(); render(); });
	});
	$('showcorr').addEventListener('change', render);
	$('dsp-apply').addEventListener('click', dspApply);
	$('dsp-off').addEventListener('click', dspOff);
	$('player').addEventListener('change', dspShow);
	$('peq').addEventListener('click', function (e) {
		var ch = e.target.dataset.copy, r = ch && state.lastCorr && state.lastCorr.ch[ch];
		if (!r) return;
		copyText(PEQ.rewText(r.filters)).then(function () {
			e.target.textContent = 'Copied';
			setTimeout(function () { e.target.textContent = 'Copy (REW format)'; }, 1500);
		});
	});
	['room-l', 'room-w', 'room-h'].forEach(function (id) {
		$(id).addEventListener('change', function () {
			var d = roomDims();
			if (d) roomCmd(['dims:' + d.join('x')]);
			else render();
		});
	});
	$('local-test').addEventListener('click', localTest);
	$('local-dev').addEventListener('change', function () { if (local.stream) { localStop(); localTest(); } });
	$('room').addEventListener('change', function () { msg(''); roomCmd(['select:' + $('room').value]); });
	$('room-new').addEventListener('click', function () {
		var name = (prompt('Name of the new room:', '') || '').trim();
		if (name) roomCmd(['new:' + name]);
	});
	$('room-rename').addEventListener('click', function () {
		var r = curRoom();
		var name = (prompt('New name of the room:', r ? r.name : '') || '').trim();
		if (name) roomCmd(['name:' + name]);
	});
	$('room-delete').addEventListener('click', function () {
		var r = curRoom();
		if (!r) return;
		var n = roomMs().length;
		if (confirm('Delete the room "' + r.name + '"' + (n ? ' and its ' + n + ' measurement(s)' : '') + '? This cannot be undone.')) {
			roomCmd(['delete:' + r.id]);
		}
	});
	$('modes').addEventListener('change', function () {
		rpc('', ['roomeq', 'room', 'modes:' + ($('modes').checked ? 1 : 0)]);
		render();
	});
	$('list').addEventListener('change', function (e) {
		if (e.target.dataset.id) { state.checked[e.target.dataset.id] = e.target.checked; render(); }
		var id = e.target.dataset.pos;
		if (!id) return;
		var m = roomMs().filter(function (x) { return x.id === id; })[0], val = e.target.value.trim();
		if (!m || val === (m.label || '')) return;
		rpc('', ['roomeq', 'label', 'id:' + id, 'label:' + val]).then(function (r) {
			if (r.error) { msg('Position not saved: ' + r.error, 'err'); return; }
			m.label = r.label;
			render();
		});
	});
	$('list').addEventListener('keydown', function (e) {
		if (e.target.dataset.pos && e.key === 'Enter') e.target.blur();
		if (e.target.dataset.pos && e.key === 'Escape') {
			var m = roomMs().filter(function (x) { return x.id === e.target.dataset.pos; })[0];
			e.target.value = m ? m.label || '' : '';
			e.target.blur();
		}
	});
	$('delete').addEventListener('click', function () {
		var all = roomMs().map(function (m) { return m.id; });
		var del = all.filter(function (id) { return state.checked[id] !== false; });
		if (!del.length || !confirm('Delete ' + del.length + ' selected measurement(s)?')) return;
		rpc('', ['roomeq', 'delete', 'id:' + del.join(',')]).then(function () {
			del.forEach(function (id) { delete state.cache[id]; delete state.checked[id]; });
			refresh().then(render);
		});
	});
	$('calfile').addEventListener('change', function (e) {
		var f = e.target.files[0];
		if (!f) return;
		f.text().then(function (t) {
			// base64: LMS takes a tagged value only up to the first line break
			return rpc('', ['roomeq', 'calset', 'b64:' + btoa(unescape(encodeURIComponent(t)))]);
		}).then(function (r) {
			if (r.error) msg(ERRORS[r.error] || r.error, 'err');
			else msg('Calibration loaded (' + r.points + ' points).');
			return loadCal();
		}).then(function () { refresh(); render(); });
		e.target.value = '';
	});
	$('calclear').addEventListener('click', function () {
		rpc('', ['roomeq', 'calset', 'text:']).then(loadCal).then(function () { refresh(); render(); });
	});
	window.addEventListener('resize', function () { clearTimeout(state.rs); state.rs = setTimeout(render, 150); });

	// for tests (tests/analysis.test.js)
	window.RoomEQ = { parseWav: parseWav, impulse: impulse, spectrum: spectrum, smoothed: smoothed, GRID: GRID, state: state };

	loadCal().then(refresh).then(dspRefresh);
})();
