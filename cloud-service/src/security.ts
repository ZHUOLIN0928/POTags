const SESSION_COOKIE_NAME = "potags_admin_session";
const SESSION_TTL_SECONDS = 604_800; // 7 days
const SESSION_VERSION = "v1";
const SESSION_KEY_DOMAIN = "potags-cloud-admin-session-v1";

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
	return crypto.subtle.timingSafeEqual(providedDigest, expectedDigest);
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
