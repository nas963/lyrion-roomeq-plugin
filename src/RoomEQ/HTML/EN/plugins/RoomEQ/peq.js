/* RoomEQ F2: target curves and a parametric EQ fit.
   Works on a response in dB on a log-frequency grid (the page's GRID). The fit puts peaking filters on
   the parts that stand above the target and, unless boosts are allowed, never fills dips: a dip that
   comes from the room (a reflection, a mode null) moves with the listener and needs a lot of power to
   fill, while a peak is cut for every seat at once. */
(function (root) {
	'use strict';

	var FS = 96000;    // sample rate the filters are evaluated at (they are applied at the player's rate)
	var BOOST_FMIN = 30, DEEP_NULL = 8;    // no boost below 30 Hz, none into a dip deeper than 8 dB

	// Targets: dB at breakpoints, read in between on a log-frequency scale. Only the shape matters: the
	// page lines a target up with the measurement (0 dB = mean of 200 Hz - 2 kHz).
	var TARGETS = {
		flat: { name: 'Flat', pts: [[20, 0], [20000, 0]] },
		harman: {
			name: 'Harman in-room',
			pts: [[20, 6.5], [40, 6], [63, 5], [100, 3.8], [160, 2], [250, 0.8], [400, 0.3], [1000, 0],
				[2000, -0.6], [4000, -1.6], [8000, -2.8], [12500, -3.8], [20000, -5]]
		},
		bbc: {
			name: 'BBC dip',
			pts: [[20, 1], [200, 0.5], [1000, 0], [1600, -1], [2500, -2.5], [4000, -1.5], [6300, -1.5],
				[10000, -2.5], [20000, -4]]
		},
		tilt: { name: 'B&K tilt (-1 dB per octave)', pts: [[20, Math.log2(1000 / 20)], [20000, -Math.log2(20)]] }
	};

	function targetDb(key, f) {
		var p = (TARGETS[key] || TARGETS.flat).pts;
		if (f <= p[0][0]) return p[0][1];
		for (var i = 1; i < p.length; i++) {
			if (f <= p[i][0]) {
				var t = Math.log(f / p[i - 1][0]) / Math.log(p[i][0] / p[i - 1][0]);
				return p[i - 1][1] + t * (p[i][1] - p[i - 1][1]);
			}
		}
		return p[p.length - 1][1];
	}

	// target on the grid, shifted so its mean over 200 Hz - 2 kHz is 0 dB (the page's reference)
	function target(key, grid) {
		var out = new Float64Array(grid.length), s = 0, n = 0, j;
		for (j = 0; j < grid.length; j++) {
			out[j] = targetDb(key, grid[j]);
			if (grid[j] >= 200 && grid[j] <= 2000) { s += out[j]; n++; }
		}
		for (j = 0; j < grid.length; j++) out[j] -= n ? s / n : 0;
		return out;
	}

	// Magnitude in dB of one RBJ peaking filter {f, g, q} at frequency fr.
	function peakDb(p, fr) {
		var A = Math.pow(10, p.g / 40), w0 = 2 * Math.PI * p.f / FS, al = Math.sin(w0) / (2 * p.q), c = Math.cos(w0);
		var b0 = 1 + al * A, b1 = -2 * c, b2 = 1 - al * A, a0 = 1 + al / A, a1 = -2 * c, a2 = 1 - al / A;
		var w = 2 * Math.PI * fr / FS, c1 = Math.cos(w), s1 = Math.sin(w), c2 = Math.cos(2 * w), s2 = Math.sin(2 * w);
		var nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2);
		var dr = a0 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2);
		return 10 * Math.log10((nr * nr + ni * ni) / (dr * dr + di * di));
	}

	// summed response of the filters on the grid, in dB
	function response(filters, grid) {
		var out = new Float64Array(grid.length);
		filters.forEach(function (p) { for (var j = 0; j < grid.length; j++) out[j] += peakDb(p, grid[j]); });
		return out;
	}

	function clamp(v, lo, hi) { return v < lo ? lo : v > hi ? hi : v; }

	/* fit(meas, tgt, grid, opt) -> { filters: [{f, g, q}], db: Float64Array }
	   meas, tgt: dB on grid. opt: fmin, fmax (range corrected), maxBoost (dB, 0 = cuts only),
	   maxCut (dB), count (filters), tol (dB: good enough). */
	function fit(meas, tgt, grid, opt) {
		opt = opt || {};
		var fmin = opt.fmin || 20, fmax = opt.fmax || 500, maxBoost = opt.maxBoost || 0;
		var maxCut = opt.maxCut || 15, count = opt.count || 8, tol = opt.tol || 1;
		var qMin = 0.5, qMax = 6;
		var N = grid.length, inR = new Uint8Array(N), canBoost = new Uint8Array(N), j;
		// above fmax the filters must stay out of the way, up to two octaves on
		for (j = 0; j < N; j++) inR[j] = grid[j] >= fmin && grid[j] <= fmax ? 1 : grid[j] > fmax && grid[j] <= fmax * 4 ? 2 : 0;
		// where a boost may fill a dip: not below the speaker's bass range, not into a deep null
		for (j = 0; j < N; j++) canBoost[j] = maxBoost > 0 && inR[j] === 1 && grid[j] >= BOOST_FMIN && meas[j] - tgt[j] > -DEEP_NULL ? 1 : 0;

		var filters = [], sum = new Float64Array(N);

		// error to minimise: everything above the target, and whatever the filters push below the target or
		// below a dip that was already there; the dip itself counts only when boosts are allowed (a little)
		// the filters together never lift any frequency more than maxBoost, nor anything where boosts are not
		// allowed
		function cost(fs) {
			var e = 0;
			for (var j = 0; j < N; j++) {
				if (!inR[j]) continue;
				var d = 0;
				for (var k = 0; k < fs.length; k++) d += fs[k].cache[j];
				var over = d - (canBoost[j] ? maxBoost : 0);
				if (over > 0) e += 50 * over * over;
				if (inR[j] === 2) { e += 2 * d * d; continue; }
				var r0 = meas[j] - tgt[j], r = r0 + d;
				if (r > 0) { e += r * r; continue; }
				var deeper = r - Math.min(0, r0);    // < 0: the filters made it lower than it was
				if (deeper < 0) e += deeper * deeper;
				if (canBoost[j]) e += 0.5 * r * r;
			}
			return e;
		}
		function prep(p) {
			p.cache = new Float64Array(N);
			for (var j = 0; j < N; j++) if (inR[j]) p.cache[j] = peakDb(p, grid[j]);
			return p;
		}

		// a place already worked on (a filter within 1/6 octave) is not given a second filter
		function taken(f) {
			return filters.some(function (p) { return Math.abs(Math.log2(f / p.f)) < 1 / 6; });
		}
		var current = cost(filters);
		for (var round = 0; round < count; round++) {
			for (j = 0; j < N; j++) sum[j] = 0;
			filters.forEach(function (p) { for (var j = 0; j < N; j++) sum[j] += p.cache[j]; });
			// the worst free place: the highest peak above the target, or (boosts allowed) the deepest dip
			var best = -1, bestV = tol, sign = -1;
			for (j = 0; j < N; j++) {
				if (inR[j] !== 1 || taken(grid[j])) continue;
				var r = meas[j] + sum[j] - tgt[j];
				if (r > bestV) { bestV = r; best = j; sign = -1; }
				if (canBoost[j] && -r > bestV * 1.5 && sum[j] < maxBoost - 0.5) { bestV = -r / 1.5; best = j; sign = 1; }
			}
			if (best < 0) break;
			var r0 = meas[best] + sum[best] - tgt[best], half = r0 / 2, lo = best, hi = best;
			while (lo > 0 && inR[lo - 1] === 1 && (meas[lo - 1] + sum[lo - 1] - tgt[lo - 1] - half) * sign < 0) lo--;
			while (hi < N - 1 && inR[hi + 1] === 1 && (meas[hi + 1] + sum[hi + 1] - tgt[hi + 1] - half) * sign < 0) hi++;
			var bw = Math.max(1 / 12, Math.log2(grid[hi] / grid[lo]));
			var q = Math.sqrt(Math.pow(2, bw)) / (Math.pow(2, bw) - 1);
			var keep = filters.map(function (p) { return { f: p.f, g: p.g, q: p.q, sign: p.sign }; });
			filters.push(prep({ f: grid[best], g: clamp(-r0, -maxCut, maxBoost), q: clamp(q, qMin, qMax), sign: sign }));
			refine(filters);
			var after = cost(filters);
			// a filter that hardly helps is not worth it: undo it and stop
			if (after > current * 0.98) {
				filters = keep.map(function (p) { return prep(p); });
				break;
			}
			current = after;
		}

		// coordinate descent on all filters: frequency, gain and Q, with shrinking steps
		function refine(fs) {
			var c = cost(fs), steps = { f: Math.pow(2, 1 / 6), g: 1, q: 1.3 };
			for (var it = 0; it < 6; it++) {
				for (var k = 0; k < fs.length; k++) {
					var p = fs[k];
					['f', 'g', 'q'].forEach(function (key) {
						var moved = true, guard = 0;
						while (moved && guard++ < 12) {
							moved = false;
							[1, -1].forEach(function (dir) {
								if (moved) return;
								var old = p[key];
								var v = key === 'g' ? old + dir * steps.g : old * Math.pow(steps[key], dir);
								// a cut stays a cut and a boost a boost (two of opposite sign would just fight)
								v = key === 'f' ? clamp(v, fmin, fmax)
									: key === 'g' ? (p.sign > 0 ? clamp(v, 0, maxBoost) : clamp(v, -maxCut, 0))
									: clamp(v, qMin, qMax);
								if (v === old) return;
								p[key] = v; prep(p);
								var c2 = cost(fs);
								if (c2 < c - 1e-9) { c = c2; moved = true; } else { p[key] = old; prep(p); }
							});
						}
					});
				}
				steps.f = Math.sqrt(steps.f); steps.g /= 2; steps.q = Math.sqrt(steps.q);
			}
		}

		// filters that ended up doing almost nothing are dropped
		filters = filters.filter(function (p) { return Math.abs(p.g) >= 1; });
		filters.sort(function (a, b) { return a.f - b.f; });
		var out = filters.map(function (p) {
			return { f: Math.round(p.f * 10) / 10, g: Math.round(p.g * 10) / 10, q: Math.round(p.q * 100) / 100 };
		});
		return { filters: out, db: response(out, grid) };
	}

	// Impulse response of the filters in a row (RBJ peaking biquads at FS), n samples, the end faded out.
	// It is exactly the PEQ, so a player that convolves it sounds as with the filters themselves.
	function impulse(filters, n) {
		var h = new Float64Array(n);
		h[0] = 1;
		filters.forEach(function (p) {
			var A = Math.pow(10, p.g / 40), w0 = 2 * Math.PI * p.f / FS, al = Math.sin(w0) / (2 * p.q), c = Math.cos(w0);
			var a0 = 1 + al / A;
			var b0 = (1 + al * A) / a0, b1 = -2 * c / a0, b2 = (1 - al * A) / a0, a1 = -2 * c / a0, a2 = (1 - al / A) / a0;
			var x1 = 0, x2 = 0, y1 = 0, y2 = 0;
			for (var i = 0; i < n; i++) {
				var x = h[i], y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2;
				x2 = x1; x1 = x; y2 = y1; y1 = y;
				h[i] = y;
			}
		});
		var fade = Math.floor(n / 10);
		for (var i = 0; i < fade; i++) h[n - fade + i] *= 0.5 * (1 + Math.cos(Math.PI * i / fade));
		return h;
	}

	// REW "filter settings" text, which SqueezeDSP (and most EQ software) can import
	function rewText(filters) {
		return filters.map(function (p, i) {
			return 'Filter ' + (i + 1) + ': ON PK Fc ' + p.f.toFixed(1) + ' Hz Gain ' + p.g.toFixed(1) + ' dB Q ' + p.q.toFixed(2);
		}).join('\n');
	}

	var api = { TARGETS: TARGETS, FS: FS, target: target, fit: fit, response: response, peakDb: peakDb, impulse: impulse, rewText: rewText };
	if (typeof module === 'object' && module.exports) module.exports = api;
	else root.RoomEQPeq = api;
})(this);
