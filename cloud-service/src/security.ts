const SESSION_COOKIE_NAME = "potags_admin_session";
const SESSION_TTL_SECONDS = 604_800; // 7 days
const SESSION_VERSION = "v1";
const SESSION_KEY_DOMAIN = "potags-cloud-admin-session-v1";
const MAX_RATE_LIMIT_KEYS = 2048;

const textEncoder = new TextEncoder();

function base64UrlEncode(bytes: Uint8Array): string {
	let binary = "";
	for (let i = 0; i < bytes.byteLength; i++) {
		binary += String.fromCharCode(bytes[i]!);
	}
	return btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replaceAll("=", "");
}

function bytesToHex(bytes: Uint8Array): string {
	let hex = "";
	for (let i = 0; i < bytes.byteLength; i++) {
		hex += bytes[i]!.toString(16).padStart(2, "0");
	}
	return hex;
}

export function createCspNonce(): string {
	const bytes = new Uint8Array(16);
	crypto.getRandomValues(bytes);
	return base64UrlEncode(bytes);
}

/**
 * Constant-time string comparison via SHA-256 digesting first so differing
 * string lengths cannot leak timing information.
 */
export async function timingSafeEqualStrings(
	provided: string,
	expected: string,
): Promise<boolean> {
	const [providedDigest, expectedDigest] = await Promise.all([
		crypto.subtle.digest("SHA-256", textEncoder.encode(provided)),
		crypto.subtle.digest("SHA-256", textEncoder.encode(expected)),
	]);
	if (typeof crypto.subtle.timingSafeEqual === "function") {
		return crypto.subtle.timingSafeEqual(providedDigest, expectedDigest);
	}
	const a = new Uint8Array(providedDigest);
	const b = new Uint8Array(expectedDigest);
	if (a.length !== b.length) {
		return false;
	}
	let diff = 0;
	for (let i = 0; i < a.length; i++) {
		diff |= a[i]! ^ b[i]!;
	}
	return diff === 0;
}

async function deriveSessionSigningKey(adminToken: string): Promise<CryptoKey> {
	const rootKey = await crypto.subtle.importKey(
		"raw",
		textEncoder.encode(adminToken),
		{ name: "HMAC", hash: "SHA-256" },
		false,
		["sign"],
	);
	const derivedRaw = await crypto.subtle.sign(
		"HMAC",
		rootKey,
		textEncoder.encode(SESSION_KEY_DOMAIN),
	);
	return crypto.subtle.importKey(
		"raw",
		derivedRaw,
		{ name: "HMAC", hash: "SHA-256" },
		false,
		["sign"],
	);
}

async function signSessionPayload(
	payload: string,
	adminToken: string,
): Promise<string> {
	const key = await deriveSessionSigningKey(adminToken);
	const signature = await crypto.subtle.sign(
		"HMAC",
		key,
		textEncoder.encode(payload),
	);
	return base64UrlEncode(new Uint8Array(signature));
}

export async function createSessionCookieHeader(
	adminToken: string,
	isHttps: boolean,
): Promise<string> {
	const expiresAt = Math.floor(Date.now() / 1000) + SESSION_TTL_SECONDS;
	const nonceBytes = new Uint8Array(16);
	crypto.getRandomValues(nonceBytes);
	const payload = `${SESSION_VERSION}.${expiresAt}.${bytesToHex(nonceBytes)}`;
	const sig = await signSessionPayload(payload, adminToken);
	const value = `${payload}.${sig}`;
	const secureAttr = isHttps ? "; Secure" : "";
	return `${SESSION_COOKIE_NAME}=${value}; HttpOnly; SameSite=Strict; Path=/; Max-Age=${SESSION_TTL_SECONDS}${secureAttr}`;
}

export function createClearSessionCookieHeader(isHttps: boolean): string {
	const secureAttr = isHttps ? "; Secure" : "";
	return `${SESSION_COOKIE_NAME}=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0${secureAttr}`;
}

function readCookieValue(cookieHeader: string | null, name: string): string | null {
	if (!cookieHeader) {
		return null;
	}
	const parts = cookieHeader.split(";");
	for (const part of parts) {
		const trimmed = part.trim();
		const eqIndex = trimmed.indexOf("=");
		if (eqIndex <= 0) {
			continue;
		}
		const key = trimmed.slice(0, eqIndex).trim();
		if (key === name) {
			return trimmed.slice(eqIndex + 1).trim();
		}
	}
	return null;
}

export async function verifySessionCookie(
	request: Request,
	adminToken: string,
): Promise<boolean> {
	if (!adminToken) {
		return false;
	}
	const token = readCookieValue(request.headers.get("Cookie"), SESSION_COOKIE_NAME);
	if (!token) {
		return false;
	}
	const segments = token.split(".");
	if (segments.length !== 4) {
		return false;
	}
	const [version, expiresRaw, nonce, providedSig] = segments;
	if (
		version !== SESSION_VERSION ||
		!expiresRaw ||
		!nonce ||
		!providedSig ||
		!/^[0-9]+$/.test(expiresRaw) ||
		!/^[0-9a-f]{32}$/.test(nonce)
	) {
		return false;
	}
	const expiresAt = Number(expiresRaw);
	const now = Math.floor(Date.now() / 1000);
	if (!Number.isSafeInteger(expiresAt) || expiresAt <= now) {
		return false;
	}
	const payload = `${version}.${expiresRaw}.${nonce}`;
	const expectedSig = await signSessionPayload(payload, adminToken);
	return timingSafeEqualStrings(providedSig, expectedSig);
}

export async function isAuthenticatedAdmin(
	request: Request,
	adminToken: string,
): Promise<boolean> {
	if (!adminToken) {
		return false;
	}
	const authHeader = request.headers.get("Authorization");
	if (authHeader && authHeader.startsWith("Bearer ")) {
		const bearer = authHeader.slice("Bearer ".length).trim();
		if (bearer.length > 0 && (await timingSafeEqualStrings(bearer, adminToken))) {
			return true;
		}
		return false;
	}
	return verifySessionCookie(request, adminToken);
}

interface TokenBucketEntry {
	tokens: number;
	lastRefillMs: number;
}

export interface RateLimitDecision {
	allowed: boolean;
	retryAfterSeconds: number;
}

/**
 * In-isolate LRU-evicting token-bucket fallback bounded to 2048 keys.
 * Protects endpoints even when Cloudflare Rate Limiting bindings are not provisioned.
 */
export class BoundedTokenBucketLimiter {
	private readonly buckets = new Map<string, TokenBucketEntry>();
	private readonly maxKeys: number;
	private readonly capacity: number;
	private readonly windowSeconds: number;
	private readonly refillRatePerMs: number;

	constructor(capacity: number, windowSeconds: number, maxKeys = MAX_RATE_LIMIT_KEYS) {
		this.capacity = Math.max(1, capacity);
		this.windowSeconds = Math.max(1, windowSeconds);
		this.maxKeys = Math.max(1, maxKeys);
		this.refillRatePerMs = this.capacity / (this.windowSeconds * 1000);
	}

	consume(key: string, nowMs = Date.now()): RateLimitDecision {
		const existing = this.buckets.get(key);
		if (existing) {
			// Refresh insertion order for O(1) LRU eviction.
			this.buckets.delete(key);
			const elapsedMs = Math.max(0, nowMs - existing.lastRefillMs);
			const refilled = Math.min(
				this.capacity,
				existing.tokens + elapsedMs * this.refillRatePerMs,
			);
			if (refilled >= 1) {
				this.buckets.set(key, {
					tokens: refilled - 1,
					lastRefillMs: nowMs,
				});
				return { allowed: true, retryAfterSeconds: 0 };
			}
			const missingTokens = 1 - refilled;
			const retryAfterSeconds = Math.max(
				1,
				Math.ceil(missingTokens / this.refillRatePerMs / 1000),
			);
			this.buckets.set(key, {
				tokens: refilled,
				lastRefillMs: nowMs,
			});
			return { allowed: false, retryAfterSeconds };
		}

		if (this.buckets.size >= this.maxKeys) {
			const oldestKey = this.buckets.keys().next().value;
			if (oldestKey !== undefined) {
				this.buckets.delete(oldestKey);
			}
		}

		this.buckets.set(key, {
			tokens: this.capacity - 1,
			lastRefillMs: nowMs,
		});
		return { allowed: true, retryAfterSeconds: 0 };
	}

	get size(): number {
		return this.buckets.size;
	}
}

export function getClientIp(request: Request): string {
	const cfIp = request.headers.get("CF-Connecting-IP");
	if (cfIp && cfIp.trim().length > 0) {
		return cfIp.trim().slice(0, 64);
	}
	const forwardedFor = request.headers.get("X-Forwarded-For");
	if (forwardedFor) {
		const first = forwardedFor.split(",")[0]?.trim();
		if (first && first.length > 0) {
			return first.slice(0, 64);
		}
	}
	return "unknown";
}

export async function checkRateLimit(
	key: string,
	fallback: BoundedTokenBucketLimiter,
	windowSeconds: number,
	binding?: RateLimit,
): Promise<RateLimitDecision> {
	if (binding) {
		try {
			const outcome = await binding.limit({ key });
			if (!outcome.success) {
				return { allowed: false, retryAfterSeconds: windowSeconds };
			}
			return { allowed: true, retryAfterSeconds: 0 };
		} catch (error) {
			console.error(
				JSON.stringify({
					message: "rate limit binding failed, falling back to isolate bucket",
					key,
					error: error instanceof Error ? error.message : String(error),
				}),
			);
		}
	}
	return fallback.consume(key);
}
