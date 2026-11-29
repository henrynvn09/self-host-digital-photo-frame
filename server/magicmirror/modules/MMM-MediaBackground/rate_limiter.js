"use strict";

const crypto = require("node:crypto");

const DEFAULT_WINDOW_MS = 60 * 1000;
const DEFAULT_MAX_REQUESTS = 30;
const DEFAULT_AUTH_WINDOW_MS = 15 * 60 * 1000;
const DEFAULT_MAX_AUTH_FAILURES = 5;
const DEFAULT_LOCKOUT_MS = 15 * 60 * 1000;
const MAX_TRACKED_IPS = 2048;

function normalizeClientIp(req) {
	const raw = String(
		(req && req.socket && req.socket.remoteAddress) ||
		(req && req.connection && req.connection.remoteAddress) ||
		"unknown"
	).trim();
	return raw.startsWith("::ffff:") ? raw.slice(7) : raw;
}

function isLoopbackIp(ip) {
	return ip === "127.0.0.1" || ip === "::1" || ip === "localhost";
}

function verifyApiKey(provided, expected) {
	const exp = String(expected ?? "");
	if (!exp) {
		return false;
	}
	const prov = String(provided ?? "");
	const hProv = crypto.createHash("sha256").update(prov, "utf8").digest();
	const hExp = crypto.createHash("sha256").update(exp, "utf8").digest();
	return crypto.timingSafeEqual(hProv, hExp);
}

function boundMapSize(map, maxEntries = MAX_TRACKED_IPS) {
	while (map.size > maxEntries) {
		const oldestKey = map.keys().next().value;
		if (oldestKey === undefined) {
			break;
		}
		map.delete(oldestKey);
	}
}

function createRateLimiter({
	windowMs = DEFAULT_WINDOW_MS,
	maxRequests = DEFAULT_MAX_REQUESTS,
	authWindowMs = DEFAULT_AUTH_WINDOW_MS,
	maxAuthFailures = DEFAULT_MAX_AUTH_FAILURES,
	lockoutMs = DEFAULT_LOCKOUT_MS,
	nowFn = () => Date.now()
} = {}) {
	const authStates = new Map();
	const requestStates = new Map();

	function checkLockout(ip, now) {
		const entry = authStates.get(ip);
		if (!entry) {
			return 0;
		}
		if (entry.lockedUntil > now) {
			return Math.max(1, Math.ceil((entry.lockedUntil - now) / 1000));
		}
		if (now - entry.windowStart >= authWindowMs) {
			authStates.delete(ip);
		}
		return 0;
	}

	function recordAuthFailure(ip, now) {
		let entry = authStates.get(ip);
		if (!entry || now - entry.windowStart >= authWindowMs) {
			entry = { count: 0, windowStart: now, lockedUntil: 0 };
		}
		entry.count += 1;
		if (entry.count >= maxAuthFailures) {
			entry.lockedUntil = now + lockoutMs;
		}
		authStates.delete(ip);
		authStates.set(ip, entry);
		boundMapSize(authStates);
		return entry.lockedUntil > now
			? Math.max(1, Math.ceil((entry.lockedUntil - now) / 1000))
			: 0;
	}

	function clearAuthFailures(ip) {
		authStates.delete(ip);
	}

	function checkRequestQuota(ip, now) {
		if (isLoopbackIp(ip)) {
			return 0;
		}
		let entry = requestStates.get(ip);
		if (!entry || now - entry.windowStart >= windowMs) {
			entry = { count: 0, windowStart: now };
		}
		entry.count += 1;
		requestStates.delete(ip);
		requestStates.set(ip, entry);
		boundMapSize(requestStates);

		if (entry.count > maxRequests) {
			return Math.max(1, Math.ceil((entry.windowStart + windowMs - now) / 1000));
		}
		return 0;
	}

	/**
	 * Authenticates and rate-limits an incoming HTTP request.
	 * Returns true if allowed; writes HTTP error response and returns false otherwise.
	 */
	function guard(req, res, expectedApiKey, { allowQueryKey = false } = {}) {
		const now = nowFn();
		const ip = normalizeClientIp(req);

		const lockedRetrySec = checkLockout(ip, now);
		if (lockedRetrySec > 0) {
			res.statusCode = 429;
			res.setHeader("Retry-After", String(lockedRetrySec));
			res.setHeader("Content-Type", "application/json; charset=utf-8");
			res.end(JSON.stringify({ error: "Too many failed authentication attempts. Try again later.", retryAfterSeconds: lockedRetrySec }));
			return false;
		}

		if (!expectedApiKey) {
			res.statusCode = 503;
			res.setHeader("Content-Type", "application/json; charset=utf-8");
			res.end(JSON.stringify({ error: "API_KEY is not configured on server" }));
			return false;
		}

		let provided = req && req.headers ? req.headers["x-api-key"] : "";
		if (!provided && req && req.headers && typeof req.headers.authorization === "string") {
			const m = req.headers.authorization.match(/^Bearer\s+(.+)$/i);
			if (m) {
				provided = m[1].trim();
			}
		}
		if (!provided && allowQueryKey && req) {
			if (req.query && req.query.apiKey) {
				provided = String(req.query.apiKey);
			} else if (typeof req.url === "string") {
				try {
					provided = new URL(req.url, "http://127.0.0.1").searchParams.get("apiKey") || "";
				} catch (_err) {
					provided = "";
				}
			}
		}

		if (!verifyApiKey(provided, expectedApiKey)) {
			const newlyLockedSec = recordAuthFailure(ip, now);
			if (newlyLockedSec > 0) {
				res.statusCode = 429;
				res.setHeader("Retry-After", String(newlyLockedSec));
				res.setHeader("Content-Type", "application/json; charset=utf-8");
				res.end(JSON.stringify({ error: "Too many failed authentication attempts. Locked out.", retryAfterSeconds: newlyLockedSec }));
				return false;
			}
			res.statusCode = 401;
			res.setHeader("Content-Type", "application/json; charset=utf-8");
			res.end(JSON.stringify({ error: "Invalid or missing API key" }));
			return false;
		}

		clearAuthFailures(ip);

		const rateRetrySec = checkRequestQuota(ip, now);
		if (rateRetrySec > 0) {
			res.statusCode = 429;
			res.setHeader("Retry-After", String(rateRetrySec));
			res.setHeader("Content-Type", "application/json; charset=utf-8");
			res.end(JSON.stringify({ error: "Rate limit exceeded", retryAfterSeconds: rateRetrySec }));
			return false;
		}

		return true;
	}

	return {
		guard,
		verifyApiKey,
		normalizeClientIp
	};
}

module.exports = {
	createRateLimiter,
	verifyApiKey,
	normalizeClientIp
};
