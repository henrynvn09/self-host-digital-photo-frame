"use strict";

const crypto = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");
const { execFile } = require("node:child_process");
const { createRateLimiter } = require("./rate_limiter");

const SAFE_SEGMENT_RE = /^[A-Za-z0-9._ -]+$/;
const SCRIPT_TIMEOUT_MS = 12000;
const MAX_OUTPUT_BYTES = 64 * 1024;
const MAX_QUEUED_RUNS = 4;

const EXPORT_VERSION = 91;
const EXPORT_COMPAT_VERSION = 80;

const CODE_ON_SUCCESS = [
	'const lines = (response.body || "").split(/\\r?\\n/);',
	"const msg = [];",
	"for (const line of lines) {",
	'  if (line.startsWith("LABEL:")) {',
	"    const lbl = line.slice(6).trim();",
	'    if (lbl) renameShortcut("", lbl);',
	'  } else if (line.startsWith("SYNC:")) {',
	"    const rest = line.slice(5);",
	'    const eq = rest.indexOf("=");',
	"    if (eq > 0) {",
	"      const targetId = rest.slice(0, eq).trim();",
	"      const targetLabel = rest.slice(eq + 1).trim();",
	"      if (targetId && targetLabel) renameShortcut(targetId, targetLabel);",
	"    }",
	"  } else if (line.trim()) {",
	"    msg.push(line.trim());",
	"  }",
	"}",
	'if (msg.length) showToast(msg.join(" • "));'
].join("\n");

function deterministicUuid(seed) {
	const sum = crypto.createHash("sha256").update(`photoframe-shortcuts:${seed}`, "utf8").digest();
	// HTTP Shortcuts only resolves {{<uuid>}} placeholders for version-4 UUIDs ([4]xxx-[89ab]xxx).
	sum[6] = (sum[6] & 0x0f) | 0x40;
	sum[8] = (sum[8] & 0x3f) | 0x80;
	const hex = sum.subarray(0, 16).toString("hex");
	return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`;
}

function humanizeScriptName(filename) {
	const stem = filename
		.replace(/\.sh$/i, "")
		.replace(/^\d+[-_.\s]+/, "");
	return stem
		.split(/[-_.\s]+/)
		.filter(Boolean)
		.map((word) => word.charAt(0).toUpperCase() + word.slice(1))
		.join(" ") || filename;
}

function toEnvSlug(str) {
	return String(str)
		.replace(/\.sh$/i, "")
		.replace(/^\d+[-_.\s]+/, "")
		.replace(/[^A-Za-z0-9]+/g, "_")
		.replace(/^_+|_+$/g, "")
		.toUpperCase();
}

function parseScriptMetadata(filePath, filename) {
	const meta = {
		name: humanizeScriptName(filename),
		description: "",
		order: null,
		runOnAppStart: false
	};

	const orderPrefix = filename.match(/^(\d+)[-_.\s]/);
	if (orderPrefix) {
		meta.order = Number(orderPrefix[1]);
	}

	let head = "";
	try {
		const fd = fs.openSync(filePath, "r");
		try {
			const buf = Buffer.alloc(2048);
			const bytesRead = fs.readSync(fd, buf, 0, buf.length, 0);
			head = buf.subarray(0, bytesRead).toString("utf8");
		} finally {
			fs.closeSync(fd);
		}
	} catch (_err) {
		return meta;
	}

	const lines = head.split(/\r?\n/).slice(0, 20);
	for (const rawLine of lines) {
		const m = rawLine.match(/^\s*#\s*([a-zA-Z0-9_-]+)\s*:\s*(.+?)\s*$/);
		if (!m) {
			continue;
		}
		const key = m[1].toLowerCase();
		const val = m[2].trim();
		if (key === "name" && val) {
			meta.name = val;
		} else if (key === "description") {
			meta.description = val;
		} else if (key === "order") {
			const n = Number(val);
			if (Number.isFinite(n)) {
				meta.order = n;
			}
		} else if (key === "run_on_app_start" || key === "runonappstart") {
			meta.runOnAppStart = val.toLowerCase() === "true" || val === "1" || val.toLowerCase() === "yes";
		}
	}
	return meta;
}

function sectionRank(sectionName) {
	const lower = sectionName.toLowerCase();
	if (lower === "slideshow" || lower === "photos") return 0;
	if (lower === "display" || lower === "monitor") return 1;
	return 2;
}

function scanScriptsDirectory(scriptsDir) {
	if (!scriptsDir || !fs.existsSync(scriptsDir)) {
		return { sections: [], shortcuts: [], shortcutIdEnv: {} };
	}

	const entries = fs.readdirSync(scriptsDir, { withFileTypes: true });
	const sectionDirs = [];
	const rootScripts = [];

	for (const entry of entries) {
		if (entry.name.startsWith(".") || entry.name.startsWith("_")) {
			continue;
		}
		if (!SAFE_SEGMENT_RE.test(entry.name)) {
			continue;
		}
		if (entry.isDirectory()) {
			sectionDirs.push(entry.name);
		} else if (entry.isFile() && entry.name.toLowerCase().endsWith(".sh")) {
			rootScripts.push(entry.name);
		}
	}

	sectionDirs.sort((a, b) => {
		const ra = sectionRank(a);
		const rb = sectionRank(b);
		if (ra !== rb) return ra - rb;
		return a.localeCompare(b);
	});

	const sections = [];
	const shortcuts = [];
	const shortcutIdEnv = {};

	const addScriptItems = (sectionName, sectionId, dirPath, filenames) => {
		const parsed = filenames.map((fname) => {
			const fullPath = path.join(dirPath, fname);
			const meta = parseScriptMetadata(fullPath, fname);
			const relKey = sectionName ? `${sectionName}/${fname}` : fname;
			const shortcutId = deterministicUuid(`shortcut:${relKey}`);
			const envName = sectionName
				? `SC_ID_${toEnvSlug(sectionName)}_${toEnvSlug(fname)}`
				: `SC_ID_${toEnvSlug(fname)}`;
			if (envName !== "SC_ID_") {
				shortcutIdEnv[envName] = shortcutId;
			}
			return {
				id: shortcutId,
				relKey,
				sectionName,
				sectionId,
				filename: fname,
				fullPath,
				...meta
			};
		});

		parsed.sort((a, b) => {
			const oa = a.order !== null ? a.order : 9999;
			const ob = b.order !== null ? b.order : 9999;
			if (oa !== ob) return oa - ob;
			return a.filename.localeCompare(b.filename);
		});

		shortcuts.push(...parsed);
	};

	if (rootScripts.length > 0) {
		const generalId = deterministicUuid("section:_root");
		sections.push({ id: generalId, name: "General" });
		addScriptItems("", generalId, scriptsDir, rootScripts);
	}

	for (const secName of sectionDirs) {
		const secPath = path.join(scriptsDir, secName);
		let files = [];
		try {
			files = fs.readdirSync(secPath, { withFileTypes: true })
				.filter((e) => e.isFile() && !e.name.startsWith(".") && !e.name.startsWith("_") && SAFE_SEGMENT_RE.test(e.name) && e.name.toLowerCase().endsWith(".sh"))
				.map((e) => e.name);
		} catch (_err) {
			files = [];
		}
		if (files.length === 0) {
			continue;
		}
		const secId = deterministicUuid(`section:${secName}`);
		sections.push({ id: secId, name: secName });
		addScriptItems(secName, secId, secPath, files);
	}

	return { sections, shortcuts, shortcutIdEnv };
}

function buildHttpShortcutsExport({ scriptsDir, baseUrl, apiKey, categoryName = "Photo Frame" }) {
	const { sections, shortcuts } = scanScriptsDirectory(scriptsDir);
	const varNasUrlId = deterministicUuid("var:nas_url");
	const varApiKeyId = deterministicUuid("var:api_key");
	const categoryId = deterministicUuid(`category:${categoryName}`);

	const cleanBaseUrl = String(baseUrl || "http://192.168.4.45:8036").replace(/\/+$/, "");

	const exportShortcuts = shortcuts.map((item) => {
		const encodedPath = item.sectionName
			? `${encodeURIComponent(item.sectionName)}/${encodeURIComponent(item.filename)}`
			: encodeURIComponent(item.filename);

		return {
			id: item.id,
			executionType: "app",
			name: item.name,
			description: item.description || item.relKey,
			method: "POST",
			url: `{{${varNasUrlId}}}/shortcuts/run/${encodedPath}`,
			section: item.sectionId,
			timeout: 15000,
			launcherShortcut: true,
			runOnAppStart: Boolean(item.runOnAppStart),
			headers: [
				{
					key: "x-api-key",
					value: `{{${varApiKeyId}}}`
				}
			],
			responseHandling: {
				uiType: "toast",
				successOutput: "none",
				failureOutput: "detailed"
			},
			codeOnSuccess: CODE_ON_SUCCESS
		};
	});

	return {
		version: EXPORT_VERSION,
		compatibilityVersion: EXPORT_COMPAT_VERSION,
		categories: [
			{
				id: categoryId,
				name: categoryName,
				layoutType: "linear_list",
				sections,
				shortcuts: exportShortcuts
			}
		],
		variables: [
			{
				id: varNasUrlId,
				key: "nas_url",
				type: "constant",
				value: cleanBaseUrl,
				isSecret: false
			},
			{
				id: varApiKeyId,
				key: "api_key",
				type: "constant",
				value: String(apiKey || ""),
				isSecret: true
			}
		]
	};
}

function resolveSafeScriptPath(scriptsDir, sectionParam, scriptParam) {
	if (!scriptsDir) {
		return null;
	}
	const scriptName = String(scriptParam || "");
	if (
		!scriptName ||
		scriptName.startsWith(".") ||
		scriptName.startsWith("_") ||
		!SAFE_SEGMENT_RE.test(scriptName) ||
		!scriptName.toLowerCase().endsWith(".sh")
	) {
		return null;
	}

	let targetPath;
	if (sectionParam !== undefined && sectionParam !== null && sectionParam !== "") {
		const secName = String(sectionParam);
		if (secName.startsWith(".") || secName.startsWith("_") || !SAFE_SEGMENT_RE.test(secName)) {
			return null;
		}
		targetPath = path.resolve(scriptsDir, secName, scriptName);
	} else {
		targetPath = path.resolve(scriptsDir, scriptName);
	}

	const resolvedRoot = path.resolve(scriptsDir);
	if (!targetPath.startsWith(`${resolvedRoot}${path.sep}`)) {
		return null;
	}
	if (!fs.existsSync(targetPath) || !fs.statSync(targetPath).isFile()) {
		return null;
	}
	return targetPath;
}

function createScriptExecutor() {
	let active = false;
	const queue = [];

	function pump() {
		if (active || queue.length === 0) {
			return;
		}
		active = true;
		const job = queue.shift();
		execFile(
			"/bin/bash",
			[job.scriptPath],
			{
				cwd: path.dirname(job.scriptPath),
				env: job.env,
				timeout: job.timeoutMs,
				maxBuffer: MAX_OUTPUT_BYTES,
				killSignal: "SIGKILL"
			},
			(err, stdout, stderr) => {
				active = false;
				job.resolve({ err, stdout: String(stdout || ""), stderr: String(stderr || "") });
				pump();
			}
		);
	}

	return {
		run(scriptPath, env, timeoutMs = SCRIPT_TIMEOUT_MS) {
			if (active && queue.length >= MAX_QUEUED_RUNS) {
				return Promise.resolve({
					busy: true,
					err: new Error("Too many scripts already queued"),
					stdout: "",
					stderr: ""
				});
			}
			return new Promise((resolve) => {
				queue.push({ scriptPath, env, timeoutMs, resolve });
				pump();
			});
		}
	};
}

function inferBaseUrl(req, fallbackPort = 8036) {
	const proto = (req && req.headers && req.headers["x-forwarded-proto"]) || "http";
	const host = (req && req.headers && req.headers.host) || `127.0.0.1:${fallbackPort}`;
	return `${proto}://${host}`;
}

function sendJson(res, statusCode, obj) {
	res.statusCode = statusCode;
	res.setHeader("Content-Type", "application/json; charset=utf-8");
	res.setHeader("Cache-Control", "no-store");
	res.end(JSON.stringify(obj));
}

function sendText(res, statusCode, text) {
	res.statusCode = statusCode;
	res.setHeader("Content-Type", "text/plain; charset=utf-8");
	res.setHeader("Cache-Control", "no-store");
	res.end(String(text));
}

function resolveScriptsDirectory(explicitDir) {
	if (explicitDir && fs.existsSync(explicitDir)) {
		return explicitDir;
	}
	const candidates = [
		process.env.SHORTCUTS_DIR,
		"/opt/magic_mirror/scripts",
		"/opt/magic_mirror/default-scripts",
		path.resolve(__dirname, "../../../../scripts")
	].filter(Boolean);
	for (const dir of candidates) {
		if (fs.existsSync(dir)) {
			return dir;
		}
	}
	return candidates[0] || "/opt/magic_mirror/scripts";
}

function registerShortcutsAndControlRoutes(expressApp, controller, {
	scriptsDir = null,
	rateLimiter = null,
	localPort = Number(process.env.PORT || 8080),
	logger = null
} = {}) {
	if (!expressApp || typeof expressApp.get !== "function" || typeof expressApp.post !== "function") {
		return;
	}

	const limiter = rateLimiter || createRateLimiter();
	const executor = createScriptExecutor();
	const getApiKey = () => (controller && typeof controller.resolveApiKey === "function" ? controller.resolveApiKey() : "") || process.env.API_KEY || "";
	const getScriptsDir = () => resolveScriptsDirectory(scriptsDir);

	// 1. Slideshow Control API (/mediabackground/control/*)
	expressApp.get("/mediabackground/control/status", (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		sendJson(res, 200, controller.getStatus());
	});

	expressApp.get("/mediabackground/control/library-health", async (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		if (!controller || typeof controller.getLibraryHealth !== "function") {
			sendJson(res, 200, { permissionDeniedCount: 0, corruptCount: 0 });
			return;
		}
		try {
			const health = await controller.getLibraryHealth();
			sendJson(res, 200, health);
		} catch (err) {
			sendJson(res, 502, { error: err.message || "Failed to query library health" });
		}
	});

	expressApp.post("/mediabackground/control/next", async (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		try {
			const status = await controller.next();
			sendJson(res, 200, status);
		} catch (err) {
			sendJson(res, 500, { error: err.message || "Failed to advance slide" });
		}
	});

	expressApp.post("/mediabackground/control/prev", async (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		try {
			const status = await controller.prev();
			sendJson(res, 200, status);
		} catch (err) {
			sendJson(res, 500, { error: err.message || "Failed to step back" });
		}
	});

	expressApp.post("/mediabackground/control/toggle-pause", (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		sendJson(res, 200, controller.togglePause());
	});

	expressApp.post("/mediabackground/control/toggle-filename", (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		sendJson(res, 200, controller.toggleFileName());
	});

	expressApp.post("/mediabackground/control/toggle-demo", async (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		try {
			const status = await controller.toggleDemoMode();
			sendJson(res, 200, status);
		} catch (err) {
			sendJson(res, 500, { error: err.message || "Failed to toggle demo mode" });
		}
	});

	expressApp.post("/mediabackground/control/demo", async (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		try {
			const q = (req && req.query) || {};
			const raw = String(q.enabled ?? "true").trim().toLowerCase();
			const enabled = raw !== "false" && raw !== "0" && raw !== "off";
			const status = await controller.setDemoMode(enabled);
			sendJson(res, 200, status);
		} catch (err) {
			sendJson(res, 500, { error: err.message || "Failed to set demo mode" });
		}
	});

	expressApp.post("/mediabackground/control/pause", (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		sendJson(res, 200, controller.setPaused(true));
	});

	expressApp.post("/mediabackground/control/resume", (req, res) => {
		if (!limiter.guard(req, res, getApiKey())) return;
		sendJson(res, 200, controller.setPaused(false));
	});

	// 2. Live HTTP Shortcuts JSON Exporter
	expressApp.get("/shortcuts/export.json", (req, res) => {
		const apiKey = getApiKey();
		if (!limiter.guard(req, res, apiKey, { allowQueryKey: true })) return;
		const exportObj = buildHttpShortcutsExport({
			scriptsDir: getScriptsDir(),
			baseUrl: inferBaseUrl(req),
			apiKey
		});
		res.statusCode = 200;
		res.setHeader("Content-Type", "application/json; charset=utf-8");
		res.setHeader("Content-Disposition", 'attachment; filename="photoframe-shortcuts.json"');
		res.setHeader("Cache-Control", "no-store");
		res.end(JSON.stringify(exportObj, null, 2));
	});

	// 3. Folder-driven Bash Script Runner
	const handleRunScript = async (req, res, sectionParam, scriptParam) => {
		const apiKey = getApiKey();
		if (!limiter.guard(req, res, apiKey)) return;

		const activeScriptsDir = getScriptsDir();
		const scriptPath = resolveSafeScriptPath(activeScriptsDir, sectionParam, scriptParam);
		if (!scriptPath) {
			sendText(res, 404, "Shortcut script not found");
			return;
		}

		const { shortcutIdEnv } = scanScriptsDirectory(activeScriptsDir);
		const env = Object.assign({}, process.env, shortcutIdEnv, {
			API_KEY: apiKey,
			MM_LOCAL_URL: `http://127.0.0.1:${localPort}`,
			SCRIPTS_ROOT: activeScriptsDir,
			PI_HOST: process.env.PI_HOST || "",
			PI_PORT: process.env.PI_PORT || "8037",
			PAUSE_AUTO_RESUME_MINUTES: String(process.env.PAUSE_AUTO_RESUME_MINUTES ?? "60")
		});

		const result = await executor.run(scriptPath, env);
		if (result.busy) {
			res.setHeader("Retry-After", "2");
			sendText(res, 429, "Another shortcut is still running — try again in a moment");
			return;
		}
		if (result.err) {
			if (logger && typeof logger.warn === "function") {
				logger.warn(`[ShortcutsHub] Script failed (${scriptPath}): ${result.err.message}`);
			}
			const detail = (result.stderr || result.stdout || result.err.message || "Script execution failed").trim();
			const statusCode = /unreachable|not set in server\/\.env/i.test(detail) ? 502 : 500;
			sendText(res, statusCode, detail);
			return;
		}
		sendText(res, 200, result.stdout);
	};

	expressApp.post("/shortcuts/run/:section/:script", (req, res) => {
		handleRunScript(req, res, req.params.section, req.params.script);
	});

	expressApp.post("/shortcuts/run/:script", (req, res) => {
		handleRunScript(req, res, "", req.params.script);
	});
}

module.exports = {
	deterministicUuid,
	humanizeScriptName,
	parseScriptMetadata,
	scanScriptsDirectory,
	buildHttpShortcutsExport,
	resolveSafeScriptPath,
	registerShortcutsAndControlRoutes
};
