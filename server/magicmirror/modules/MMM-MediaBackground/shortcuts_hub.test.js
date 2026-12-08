"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

const { createRateLimiter } = require("./rate_limiter");
const { createSlideshowController } = require("./slideshow_controller");
const {
	buildHttpShortcutsExport,
	registerShortcutsAndControlRoutes
} = require("./shortcuts_hub");
const mediaBgDef = require("./MMM-MediaBackground");

// Same strict shape as HTTP-Shortcuts' UUID_REGEX (version 4, variant 8/9/a/b); required for {{id}} placeholders.
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function createMiniExpressApp() {
	const routes = [];
	const matchRoute = (method, pathname) => {
		for (const r of routes) {
			if (r.method !== method) continue;
			const m = pathname.match(r.regex);
			if (!m) continue;
			const params = {};
			r.keys.forEach((k, idx) => {
				params[k] = decodeURIComponent(m[idx + 1]);
			});
			return { handler: r.handler, params };
		}
		return null;
	};

	const compilePattern = (pattern) => {
		const keys = [];
		const regexStr = "^" + pattern.replace(/:([A-Za-z0-9_]+)/g, (_full, key) => {
			keys.push(key);
			return "([^/]+)";
		}) + "$";
		return { regex: new RegExp(regexStr), keys };
	};

	return {
		get(pattern, handler) {
			routes.push({ method: "GET", ...compilePattern(pattern), handler });
		},
		post(pattern, handler) {
			routes.push({ method: "POST", ...compilePattern(pattern), handler });
		},
		handle(req, res) {
			const parsed = new URL(req.url, "http://127.0.0.1");
			const matched = matchRoute(req.method, parsed.pathname);
			if (!matched) {
				res.statusCode = 404;
				res.end("Not found");
				return;
			}
			req.params = matched.params;
			req.query = Object.fromEntries(parsed.searchParams.entries());
			matched.handler(req, res);
		}
	};
}

function httpRequest(port, method, reqPath, headers = {}) {
	return new Promise((resolve, reject) => {
		const req = http.request(
			{ hostname: "127.0.0.1", port, method, path: reqPath, headers },
			(res) => {
				const chunks = [];
				res.on("data", (c) => chunks.push(c));
				res.on("end", () => {
					resolve({
						status: res.statusCode,
						headers: res.headers,
						body: Buffer.concat(chunks).toString("utf8")
					});
				});
			}
		);
		req.on("error", reject);
		req.end();
	});
}

test("createRateLimiter enforces 5-attempt brute-force lockout and per-IP request rate cap", () => {
	let now = 1_000_000;
	const limiter = createRateLimiter({
		windowMs: 60_000,
		maxRequests: 3,
		authWindowMs: 900_000,
		maxAuthFailures: 5,
		lockoutMs: 900_000,
		nowFn: () => now
	});

	const callGuard = (ip, key) => {
		const headersOut = {};
		let bodyOut = "";
		const req = { socket: { remoteAddress: ip }, headers: key ? { "x-api-key": key } : {}, url: "/" };
		const res = {
			statusCode: 200,
			setHeader(k, v) { headersOut[k.toLowerCase()] = v; },
			end(b) { bodyOut = b; }
		};
		const ok = limiter.guard(req, res, "superSecretKey123");
		return { ok, status: res.statusCode, headers: headersOut, body: bodyOut };
	};

	// 4 wrong attempts -> 401, 5th wrong attempt -> 429 locked out
	for (let i = 1; i <= 4; i++) {
		const r = callGuard("192.168.4.99", `wrong-${i}`);
		assert.equal(r.ok, false);
		assert.equal(r.status, 401);
	}
	const fifth = callGuard("192.168.4.99", "wrong-5");
	assert.equal(fifth.ok, false);
	assert.equal(fifth.status, 429);
	assert.equal(fifth.headers["retry-after"], "900");

	// Even valid key is rejected while locked out
	const blockedValid = callGuard("192.168.4.99", "superSecretKey123");
	assert.equal(blockedValid.ok, false);
	assert.equal(blockedValid.status, 429);

	// Different IP is unaffected and hits normal request rate limit after 3 requests
	for (let i = 1; i <= 3; i++) {
		assert.equal(callGuard("192.168.4.50", "superSecretKey123").ok, true);
	}
	const fourthValid = callGuard("192.168.4.50", "superSecretKey123");
	assert.equal(fourthValid.ok, false);
	assert.equal(fourthValid.status, 429);

	// After 15 minutes, lockout expires
	now += 900_001;
	assert.equal(callGuard("192.168.4.99", "superSecretKey123").ok, true);
});

test("slideshow_controller supports prev/next wrap-around, togglePause, pauseAutoResumeMinutes=0 forever, and ⏸ overlay badge", async () => {
	const upstream = http.createServer((req, res) => {
		if (req.url === "/api/search/random") {
			res.setHeader("Content-Type", "application/json");
			res.end(JSON.stringify([
				{ id: "a1", type: "IMAGE", exifInfo: { city: "Cypress", state: "CA", country: "US", dateTimeOriginal: "2025-01-01T10:00:00Z" } },
				{ id: "a2", type: "IMAGE", exifInfo: { city: "Dallas", state: "TX", country: "US", dateTimeOriginal: "2025-01-02T10:00:00Z" } },
				{ id: "a3", type: "IMAGE", exifInfo: { city: "HCMC", state: "", country: "Vietnam", dateTimeOriginal: "2025-01-03T10:00:00Z" } }
			]));
			return;
		}
		res.statusCode = 200;
		res.end("{}");
	});
	await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
	const upPort = upstream.address().port;

	const notifications = [];
	const controller = createSlideshowController({
		sendNotification: (name, payload) => notifications.push({ name, payload })
	});

	try {
		await controller.configure("mod_1", {
			slideshowSpeed: 60000,
			prefetchNext: false,
			pauseAutoResumeMinutes: 0,
			sources: [{ url: `http://127.0.0.1:${upPort}`, apiKey: "k1", mode: "random" }]
		});

		assert.equal(controller.getStatus().index, 1);

		// Prev from slide 1 wraps to slide 3
		const prevStatus = await controller.prev();
		assert.equal(prevStatus.index, 3);
		assert.equal(prevStatus.location, "HCMC, Vietnam");

		// Pause with pauseAutoResumeMinutes=0 -> pausedUntilMs stays 0 (indefinite)
		const pausedStatus = controller.togglePause();
		assert.equal(pausedStatus.paused, true);
		assert.equal(pausedStatus.pauseAutoResumeMinutes, 0);
		assert.equal(pausedStatus.pausedUntilMs, 0);
		assert.equal(notifications.at(-1).name, "MEDIABACKGROUND_PAUSE_STATE");
		assert.equal(notifications.at(-1).payload.paused, true);

		// Next while paused advances to slide 1 (wrap) and stays paused
		const nextWhilePaused = await controller.next();
		assert.equal(nextWhilePaused.index, 1);
		assert.equal(nextWhilePaused.paused, true);

		// Verify DOM overlay updates in-place with ⏸ without creating a duplicate slide
		const makeEl = (tag) => {
			let txt = "";
			return {
				tagName: tag.toUpperCase(),
				className: "",
				style: {},
				children: [],
				parentNode: null,
				get textContent() { return txt; },
				set textContent(v) { txt = String(v); if (txt === "") this.children = []; },
				appendChild(c) { c.parentNode = this; this.children.push(c); return c; },
				removeChild(c) { this.children = this.children.filter((x) => x !== c); c.parentNode = null; },
				remove() { if (this.parentNode) this.parentNode.removeChild(this); },
				removeAttribute() {},
				addEventListener() {}
			};
		};
		const doc = {
			createElement: makeEl,
			createTextNode: (t) => ({ textContent: t })
		};
		const inst = Object.assign(Object.create(mediaBgDef), {
			identifier: "mod_1",
			config: {},
			documentRef: doc,
			sendSocketNotification() {}
		});
		inst.start();
		const root = inst.getDom();
		const stage = root.children[0];
		const info = root.children[1];

		const lastDisplay = notifications.filter((n) => n.name === "MEDIABACKGROUND_DISPLAY").at(-1).payload;
		inst.socketNotificationReceived("MEDIABACKGROUND_DISPLAY", Object.assign({}, lastDisplay, { paused: false }));
		stage.children[0].children[1].onload();
		assert.equal(info.children[0].children[0].textContent, "1 of 3");

		inst.socketNotificationReceived("MEDIABACKGROUND_PAUSE_STATE", { identifier: "mod_1", paused: true });
		assert.equal(stage.children.length, 1, "must not re-render slide on pause toggle");
		assert.equal(info.children[0].children[0].textContent, "⏸ 1 of 3");
	} finally {
		controller.stopAll();
		upstream.close();
	}
});

test("buildHttpShortcutsExport produces valid Waboodoo/HTTP-Shortcuts schema and auto-discovers custom folders/scripts", () => {
	const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "pf-shortcuts-"));
	try {
		const repoScripts = path.resolve(__dirname, "../../../scripts");
		fs.cpSync(repoScripts, tmp, { recursive: true });

		// Drop a brand-new custom folder + plain zero-metadata bash script
		fs.mkdirSync(path.join(tmp, "LivingRoom"));
		fs.writeFileSync(path.join(tmp, "LivingRoom", "party-mode.sh"), "#!/bin/bash\necho 'Party mode!'\n");

		const exported = buildHttpShortcutsExport({
			scriptsDir: tmp,
			baseUrl: "http://192.168.4.45:8036",
			apiKey: "mySecretKey2026"
		});

		assert.equal(exported.version, 91);
		assert.equal(exported.compatibilityVersion, 80);
		assert.equal(exported.variables.length, 2);
		for (const v of exported.variables) {
			assert.match(v.id, UUID_RE);
			assert.equal(v.type, "constant");
		}

		assert.equal(exported.categories.length, 1);
		const cat = exported.categories[0];
		assert.match(cat.id, UUID_RE);
		assert.equal(cat.name, "Photo Frame");
		assert.deepEqual(cat.sections.map((s) => s.name), ["Slideshow", "Display", "LivingRoom"]);

		const syncShortcut = cat.shortcuts.find((s) => s.name.includes("Sync Status"));
		assert.ok(syncShortcut, "Sync Status shortcut exists");
		assert.equal(syncShortcut.runOnAppStart, true);

		const customShortcut = cat.shortcuts.find((s) => s.name === "Party Mode");
		assert.ok(customShortcut, "plain party-mode.sh auto-discovered with humanized title");
		assert.ok(customShortcut.timeout >= 250);
		assert.equal(customShortcut.headers[0].key, "x-api-key");
		assert.match(customShortcut.url, /^\{\{[0-9a-f-]{36}\}\}\/shortcuts\/run\/LivingRoom\/party-mode\.sh$/i);
		const urlVarId = customShortcut.url.match(/^\{\{([0-9a-f-]{36})\}\}/i)[1];
		assert.match(urlVarId, UUID_RE, "URL placeholder id must be a v4 UUID or the app reports Invalid URL");
		assert.ok(exported.variables.some((v) => v.id === urlVarId && v.key === "nas_url"));
		for (const sc of cat.shortcuts) {
			assert.match(sc.id, UUID_RE);
		}
		for (const s of cat.sections) {
			assert.match(s.id, UUID_RE);
		}
	} finally {
		fs.rmSync(tmp, { recursive: true, force: true });
	}
});

test("End-to-end: NAS bash scripts execute over HTTP against MagicMirror + Python client/control.py with LABEL/SYNC output", async () => {
	const tmpPiDir = fs.mkdtempSync(path.join(os.tmpdir(), "pf-pi-"));
	const controlPySrc = path.resolve(__dirname, "../../../../client/control.py");
	const controlPyCopy = path.join(tmpPiDir, "control.py");
	fs.copyFileSync(controlPySrc, controlPyCopy);

	// Pick free port for Pi control.py
	const freePort = await new Promise((resolve) => {
		const s = http.createServer();
		s.listen(0, "127.0.0.1", () => {
			const p = s.address().port;
			s.close(() => resolve(p));
		});
	});

	fs.writeFileSync(
		path.join(tmpPiDir, "config.conf"),
		`CONTROL_BIND=127.0.0.1\nCONTROL_PORT=${freePort}\nAPI_KEY=e2eKey999\n`
	);

	const pyProc = spawn("python3", [controlPyCopy], {
		env: Object.assign({}, process.env, { DISPLAY: ":99" }),
		stdio: ["ignore", "pipe", "pipe"]
	});

	await new Promise((resolve, reject) => {
		const timer = setTimeout(() => reject(new Error("control.py startup timeout")), 5000);
		pyProc.stdout.on("data", (d) => {
			if (String(d).includes("Listening on")) {
				clearTimeout(timer);
				resolve();
			}
		});
		pyProc.on("exit", (code) => {
			clearTimeout(timer);
			reject(new Error(`control.py exited early (${code})`));
		});
	});

	// Upstream fake photo-api + NAS Express server
	const upstream = http.createServer((req, res) => {
		if (req.url === "/api/search/random") {
			res.setHeader("Content-Type", "application/json");
			res.end(JSON.stringify([
				{ id: "p1", type: "IMAGE", originalPath: "2021/Trip/IMG_0001.HEIC", exifInfo: { city: "Cypress", state: "CA", country: "US" } },
				{ id: "p2", type: "IMAGE", originalPath: "2019/Tet Holiday/IMG_1747.HEIC", exifInfo: { city: "HCMC", state: "", country: "Vietnam" } }
			]));
			return;
		}
		res.end("{}");
	});
	await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
	const upPort = upstream.address().port;

	const controller = createSlideshowController({ sendNotification() {} });
	const app = createMiniExpressApp();
	const nasServer = http.createServer((req, res) => app.handle(req, res));
	await new Promise((r) => nasServer.listen(0, "127.0.0.1", r));
	const nasPort = nasServer.address().port;

	const prevEnv = {
		PI_HOST: process.env.PI_HOST,
		PI_PORT: process.env.PI_PORT,
		API_KEY: process.env.API_KEY
	};
	process.env.PI_HOST = "127.0.0.1";
	process.env.PI_PORT = String(freePort);
	process.env.API_KEY = "e2eKey999";

	registerShortcutsAndControlRoutes(app, controller, {
		scriptsDir: path.resolve(__dirname, "../../../scripts"),
		localPort: nasPort
	});

	try {
		await controller.configure("mod_e2e", {
			slideshowSpeed: 60000,
			prefetchNext: false,
			sources: [{ url: `http://127.0.0.1:${upPort}`, apiKey: "e2eKey999", mode: "random" }]
		});

		// 1. Toggle pause script
		const pauseRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Slideshow/02-toggle-pause.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(pauseRes.status, 200);
		assert.match(pauseRes.body, /LABEL: ⏸️ Slideshow: Paused/);
		assert.match(pauseRes.body, /SYNC:[0-9a-f-]{36}=⏸️ Slideshow: Paused/);

		// 2. Next photo script
		const nextRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Slideshow/03-next.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(nextRes.status, 200);
		assert.match(nextRes.body, /⏭️ 2 of 2 — HCMC, Vietnam/);

		// 2b. Toggle filename label via NAS bash script (current slide is p2)
		const fileRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Slideshow/04-toggle-filename.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(fileRes.status, 200);
		assert.match(fileRes.body, /LABEL: 🏷️ Filename: Shown/);
		assert.match(fileRes.body, /Showing Tet Holiday\/IMG_1747\.HEIC/);
		assert.match(fileRes.body, /SYNC:[0-9a-f-]{36}=🏷️ Filename: Shown/);

		// 3. Toggle Monitor on Pi via NAS bash script -> calls Python control.py!
		const monRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/01-toggle-monitor.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(monRes.status, 200);
		assert.match(monRes.body, /LABEL: 🟢 Monitor: ON \(override\)/);

		// 4. Toggle PIR on Pi via NAS bash script
		const pirRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/02-toggle-pir.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(pirRes.status, 200);
		assert.match(pirRes.body, /LABEL: 🟢 PIR: ON \(override\)/);

		// 5. Reset Auto schedule on Pi
		const resetRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/03-reset-auto.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(resetRes.status, 200);
		assert.match(resetRes.body, /Reset Monitor & PIR to automatic schedule/);

		// 6. Trigger remote Pi update via NAS bash script -> invokes update-client.sh stub
		const markerFile = path.join(tmpPiDir, "updated.marker");
		fs.writeFileSync(
			path.join(tmpPiDir, "update-client.sh"),
			`#!/bin/bash\necho "updated" > "${markerFile}"\n`,
			{ mode: 0o755 }
		);
		const updateRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/05-update-pi.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(updateRes.status, 200);
		assert.match(updateRes.body, /Pulling latest code & restarting Pi viewer/);
		await new Promise((r) => setTimeout(r, 200));
		assert.equal(fs.existsSync(markerFile), true, "update-client.sh must be triggered");

		// 7. Verify Pi control.py brute-force lockout (5 bad keys -> 429)
		for (let i = 1; i <= 4; i++) {
			const bad = await httpRequest(freePort, "GET", "/control/status", { "x-api-key": "wrong" });
			assert.equal(bad.status, 401);
		}
		const locked = await httpRequest(freePort, "GET", "/control/status", { "x-api-key": "wrong" });
		assert.equal(locked.status, 429);

		// 8. Verify Pi-unreachable error handling returns clean 502 + Offline SYNC labels
		pyProc.kill("SIGTERM");
		await new Promise((r) => setTimeout(r, 150));
		const offlineMonRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/01-toggle-monitor.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(offlineMonRes.status, 502);
		assert.match(offlineMonRes.body, /Raspberry Pi unreachable/);

		const offlineSyncRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/04-sync-status.sh", {
			"x-api-key": "e2eKey999"
		});
		assert.equal(offlineSyncRes.status, 200);
		assert.match(offlineSyncRes.body, /⚠️ Monitor: Pi Offline/);
		assert.match(offlineSyncRes.body, /⚠️ PIR: Pi Offline/);
	} finally {
		Object.assign(process.env, prevEnv);
		controller.stopAll();
		nasServer.close();
		upstream.close();
		pyProc.kill("SIGTERM");
		fs.rmSync(tmpPiDir, { recursive: true, force: true });
	}
});

test("filename overlay: hidden by default, toggled live with in-place DOM update showing '<parent>/<file>' below location", async () => {
	const upstream = http.createServer((req, res) => {
		if (req.url === "/api/search/random") {
			res.setHeader("Content-Type", "application/json");
			res.end(JSON.stringify([
				{ id: "f1", type: "IMAGE", originalPath: "2019/Tet Holiday/IMG_1747.HEIC", exifInfo: { city: "HCMC", state: "", country: "Vietnam", dateTimeOriginal: "2019-11-22T22:50:00Z" } },
				{ id: "f2", type: "IMAGE", originalPath: "root-photo.jpg", exifInfo: { dateTimeOriginal: "2020-01-01T10:00:00Z" } }
			]));
			return;
		}
		res.end("{}");
	});
	await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
	const upPort = upstream.address().port;

	const notifications = [];
	const controller = createSlideshowController({
		sendNotification: (name, payload) => notifications.push({ name, payload })
	});

	try {
		await controller.configure("mod_f", {
			slideshowSpeed: 60000,
			prefetchNext: false,
			sources: [{ url: `http://127.0.0.1:${upPort}`, apiKey: "k", mode: "random" }]
		});

		const firstDisplay = notifications.filter((n) => n.name === "MEDIABACKGROUND_DISPLAY").at(-1).payload;
		assert.equal(firstDisplay.showFileName, false, "hidden by default");
		assert.equal(firstDisplay.originalPath, "2019/Tet Holiday/IMG_1747.HEIC");
		assert.equal(controller.getStatus().fileLabel, "Tet Holiday/IMG_1747.HEIC");

		const makeEl = (tag) => {
			let txt = "";
			return {
				tagName: tag.toUpperCase(),
				className: "",
				style: {},
				children: [],
				parentNode: null,
				get textContent() { return txt; },
				set textContent(v) { txt = String(v); if (txt === "") this.children = []; },
				appendChild(c) { c.parentNode = this; this.children.push(c); return c; },
				removeChild(c) { this.children = this.children.filter((x) => x !== c); c.parentNode = null; },
				remove() { if (this.parentNode) this.parentNode.removeChild(this); },
				removeAttribute() {},
				addEventListener() {}
			};
		};
		const inst = Object.assign(Object.create(mediaBgDef), {
			identifier: "mod_f",
			config: {},
			documentRef: { createElement: makeEl, createTextNode: (t) => ({ textContent: t }) },
			sendSocketNotification() {}
		});
		inst.start();
		const root = inst.getDom();
		const stage = root.children[0];
		const info = root.children[1];

		inst.socketNotificationReceived("MEDIABACKGROUND_DISPLAY", firstDisplay);
		stage.children[0].children[1].onload();
		const rowTexts = () => info.children.slice(1).map((r) => `${r.className}|${r.textContent}`);
		assert.deepEqual(rowTexts(), ["infoLine|2019-11-22 22:50", "infoLine|HCMC, Vietnam"]);

		// Toggle ON -> live notification, file row appended LAST (below location), no re-render of the slide
		const shown = controller.toggleFileName();
		assert.equal(shown.showFileName, true);
		assert.deepEqual(notifications.at(-1), {
			name: "MEDIABACKGROUND_INFO_STATE",
			payload: { identifier: "mod_f", showFileName: true }
		});
		inst.socketNotificationReceived("MEDIABACKGROUND_INFO_STATE", notifications.at(-1).payload);
		assert.equal(stage.children.length, 1);
		assert.deepEqual(rowTexts(), [
			"infoLine|2019-11-22 22:50",
			"infoLine|HCMC, Vietnam",
			"infoLine infoFile|Tet Holiday/IMG_1747.HEIC"
		]);

		// Setting persists for the next slide; root-level media shows just the file name
		await controller.next();
		const nextDisplay = notifications.filter((n) => n.name === "MEDIABACKGROUND_DISPLAY").at(-1).payload;
		assert.equal(nextDisplay.showFileName, true);
		inst.socketNotificationReceived("MEDIABACKGROUND_DISPLAY", nextDisplay);
		stage.children[stage.children.length - 1].children[1].onload();
		assert.equal(info.children.at(-1).textContent, "root-photo.jpg");

		// Toggle OFF removes the row in place
		controller.toggleFileName();
		inst.socketNotificationReceived("MEDIABACKGROUND_INFO_STATE", notifications.at(-1).payload);
		assert.ok(!info.children.some((r) => r.className.includes("infoFile")));
	} finally {
		controller.stopAll();
		upstream.close();
	}
});

test("phone 05-toggle-demo.sh switches live between real library and ?demo=1 Rickroll + stock photos", async () => {
	const upstream = http.createServer((req, res) => {
		res.setHeader("Content-Type", "application/json");
		if (req.url === "/api/search/random?demo=1") {
			res.end(JSON.stringify([
				{ id: "demo-rick", type: "VIDEO", durationSeconds: 11.94, originalPath: "Demo/Never_Gonna_Give_You_Up.mp4", exifInfo: { city: "London", country: "United Kingdom" } },
				{ id: "demo-fjord", type: "IMAGE", originalPath: "Travel/Preikestolen_Fjord.jpg" },
				{ id: "demo-camp", type: "IMAGE", originalPath: "Hiking/Himalayan_Basecamp.jpg" }
			]));
			return;
		}
		if (req.url === "/api/search/random") {
			res.end(JSON.stringify([
				{ id: "real-family-1", type: "IMAGE", originalPath: "Family/Private_Photo.jpg" }
			]));
			return;
		}
		res.end("{}");
	});
	await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
	const upPort = upstream.address().port;

	const displayed = [];
	const controller = createSlideshowController({
		sendNotification: (name, payload) => {
			if (name === "MEDIABACKGROUND_DISPLAY") displayed.push(payload);
		}
	});

	const app = createMiniExpressApp();
	const nasServer = http.createServer((req, res) => app.handle(req, res));
	await new Promise((r) => nasServer.listen(0, "127.0.0.1", r));
	const nasPort = nasServer.address().port;

	registerShortcutsAndControlRoutes(app, controller, {
		scriptsDir: path.resolve(__dirname, "../../../scripts"),
		localPort: nasPort
	});

	try {
		await controller.configure("mod_demo", {
			slideshowSpeed: 60000,
			prefetchNext: false,
			sources: [{ url: `http://127.0.0.1:${upPort}`, apiKey: "demoKey123", mode: "random" }]
		});
		assert.equal(displayed.at(-1).assetId, "real-family-1");
		assert.equal(controller.getStatus().demoMode, false);

		// 1. Tap 🎬 Demo button -> turns ON, immediately displays Rickroll (1 of 3), renames shortcut to "🎬 Demo: On"
		const onRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Slideshow/05-toggle-demo.sh", {
			"x-api-key": "demoKey123"
		});
		assert.equal(onRes.status, 200);
		assert.match(onRes.body, /LABEL: 🎬 Demo: On/);
		assert.match(onRes.body, /🎬 Demo Mode ON/);
		assert.match(onRes.body, /=🎬 Demo: On/);
		assert.equal(controller.getStatus().demoMode, true);
		assert.equal(controller.getStatus().total, 3);
		assert.equal(displayed.at(-1).assetId, "demo-rick");
		assert.equal(displayed.at(-1).type, "VIDEO");

		// 2. Tap 🎬 Demo button again -> turns OFF, restores real photo library, renames shortcut to "🎬 Demo: Off"
		const offRes = await httpRequest(nasPort, "POST", "/shortcuts/run/Slideshow/05-toggle-demo.sh", {
			"x-api-key": "demoKey123"
		});
		assert.equal(offRes.status, 200);
		assert.match(offRes.body, /LABEL: 🎬 Demo: Off/);
		assert.match(offRes.body, /🖼️ Live Photo Library restored/);
		assert.match(offRes.body, /=🎬 Demo: Off/);
		assert.equal(controller.getStatus().demoMode, false);
		assert.equal(displayed.at(-1).assetId, "real-family-1");
	} finally {
		controller.stopAll();
		nasServer.close();
		upstream.close();
	}
});

test("phone 04-sync-status.sh and 06-library-health.sh surface permission-denied counts and stay quiet when healthy", async () => {
	let unreadablePayload = {
		permissionDeniedCount: 0,
		corruptCount: 0,
		permissionDeniedFolders: [],
		corruptFolders: []
	};

	const upstream = http.createServer((req, res) => {
		req.resume();
		req.on("end", () => {
			res.setHeader("Content-Type", "application/json");
			if (req.url === "/api/admin/unreadable") {
				res.end(JSON.stringify(unreadablePayload));
				return;
			}
			res.end(JSON.stringify([{ id: "p1", type: "IMAGE", exifInfo: {} }]));
		});
	});
	await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
	const upPort = upstream.address().port;

	const controller = createSlideshowController({ sendNotification() {} });
	const app = createMiniExpressApp();
	const nasServer = http.createServer((req, res) => app.handle(req, res));
	await new Promise((r) => nasServer.listen(0, "127.0.0.1", r));
	const nasPort = nasServer.address().port;
	const realScriptsDir = path.resolve(__dirname, "../../../scripts");

	registerShortcutsAndControlRoutes(app, controller, {
		scriptsDir: realScriptsDir,
		localPort: nasPort
	});

	try {
		await controller.configure("mod_health", {
			slideshowSpeed: 60000,
			prefetchNext: false,
			sources: [{ url: `http://127.0.0.1:${upPort}`, apiKey: "healthKey", mode: "random" }]
		});

		// Healthy library: Sync Status emits only SYNC lines (no toast warning), Library Health prints ✅
		const syncOk = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/04-sync-status.sh", {
			"x-api-key": "healthKey"
		});
		assert.equal(syncOk.status, 200);
		assert.doesNotMatch(syncOk.body, /permission-denied/);

		const healthOk = await httpRequest(nasPort, "POST", "/shortcuts/run/Slideshow/06-library-health.sh", {
			"x-api-key": "healthKey"
		});
		assert.equal(healthOk.status, 200);
		assert.match(healthOk.body, /✅ Library healthy/);

		// Broken permissions appear: both Sync Status and Library Health report exact counts
		unreadablePayload = {
			permissionDeniedCount: 14,
			corruptCount: 2,
			permissionDeniedFolders: [{ folder: "Family/Hoc 2021-2022", count: 14 }]
		};
		const syncWarn = await httpRequest(nasPort, "POST", "/shortcuts/run/Display/04-sync-status.sh", {
			"x-api-key": "healthKey"
		});
		assert.equal(syncWarn.status, 200);
		assert.match(syncWarn.body, /⚠️ 14 permission-denied files/);

		const healthWarn = await httpRequest(nasPort, "POST", "/shortcuts/run/Slideshow/06-library-health.sh", {
			"x-api-key": "healthKey"
		});
		assert.equal(healthWarn.status, 200);
		assert.match(healthWarn.body, /🔒 14 permission-denied \(Family\/Hoc 2021-2022: 14\)/);
		assert.match(healthWarn.body, /⚠️ 2 corrupt/);
	} finally {
		controller.stopAll();
		nasServer.close();
		upstream.close();
	}
});
