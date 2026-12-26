declare global {
	interface Env {
		TELEMETRY_LIMITER?: RateLimit;
		ADMIN_LOGIN_LIMITER?: RateLimit;
	}
}

export interface JsonErrorBody {
	error: string;
}

export interface TelemetryPipelines {
	ocr_done: number;
	ocr_failed: number;
	siglip_done: number;
	siglip_failed: number;
	face_done: number;
	face_failed: number;
	video_done: number;
	video_failed: number;
	thumb_done: number;
	thumb_failed: number;
}

export type ReleaseChannel = "stable" | "beta";

export interface ValidatedTelemetry {
	install_id: string;
	app_version: string;
	os_version: string;
	arch: string;
	chip_tier: string;
	ram_gb: number;
	library_bucket: string;
	event_type: string;
	channel: ReleaseChannel;
	total_assets: number;
	pipelines: TelemetryPipelines;
	coreml_circuit_trips: number;
	error_codes: Record<string, number>;
	feature_counts: Record<string, number>;
}

export type AnnouncementSeverity = "info" | "warning" | "critical";

export interface AnnouncementRow {
	id: string;
	title: string;
	body: string;
	severity: string;
	min_version: string | null;
	max_version: string | null;
	action_label: string | null;
	action_url: string | null;
	dismissible: number;
	active: number;
	expires_at: string | null;
	created_at: string;
}

export interface ManifestAnnouncement {
	id: string;
	title: string;
	body: string;
	severity: AnnouncementSeverity;
	min_version: string | null;
	max_version: string | null;
	action_label: string | null;
	action_url: string | null;
	dismissible: boolean;
	expires_at: string | null;
	created_at: string;
}

export interface ReleaseRow {
	version: string;
	build: string;
	tag: string;
	published_at: string;
	notes: string;
	download_url: string;
	sha256: string;
	byte_size: number;
	ed25519_sig: string;
	min_macos: string;
	active: number;
	channel: string;
}

export interface ManifestRelease {
	version: string;
	build: string;
	tag: string;
	published_at: string;
	notes: string;
	download_url: string;
	sha256: string;
	byte_size: number;
	ed25519_sig: string;
	min_macos: string;
	channel: ReleaseChannel;
}

export class BodyReadError extends Error {
	readonly status: number;

	constructor(message: string, status: number) {
		super(message);
		this.name = "BodyReadError";
		this.status = status;
	}
}

export function isRecord(value: unknown): value is Record<string, unknown> {
	return typeof value === "object" && value !== null && !Array.isArray(value);
}

export async function readBoundedText(
	stream: ReadableStream<Uint8Array> | null,
	maxBytes: number,
): Promise<string> {
	if (!stream) {
		return "";
	}
	const reader = stream.getReader();
	const chunks: Uint8Array[] = [];
	let total = 0;

	try {
		while (true) {
			const { done, value } = await reader.read();
			if (done) {
				break;
			}
			total += value.byteLength;
			if (total > maxBytes) {
				await reader.cancel("payload too large");
				throw new BodyReadError(`Request body exceeds ${maxBytes} bytes`, 413);
			}
			chunks.push(value);
		}
	} finally {
		reader.releaseLock();
	}

	const combined = new Uint8Array(total);
	let offset = 0;
	for (const chunk of chunks) {
		combined.set(chunk, offset);
		offset += chunk.byteLength;
	}
	return new TextDecoder("utf-8", { fatal: true }).decode(combined);
}

export async function readBoundedJson(
	request: Request,
	maxBytes: number,
): Promise<unknown> {
	const contentLength = request.headers.get("Content-Length");
	if (contentLength !== null) {
		const parsedLength = Number(contentLength);
		if (Number.isFinite(parsedLength) && parsedLength > maxBytes) {
			throw new BodyReadError(`Request body exceeds ${maxBytes} bytes`, 413);
		}
	}

	let text: string;
	try {
		text = await readBoundedText(request.body, maxBytes);
	} catch (error) {
		if (error instanceof BodyReadError) {
			throw error;
		}
		throw new BodyReadError("Invalid UTF-8 body", 400);
	}

	if (text.trim().length === 0) {
		throw new BodyReadError("Empty request body", 400);
	}

	try {
		return JSON.parse(text) as unknown;
	} catch {
		throw new BodyReadError("Invalid JSON body", 400);
	}
}

export function jsonResponse(
	data: unknown,
	status = 200,
	extraHeaders?: Record<string, string>,
): Response {
	const headers = new Headers({
		"Content-Type": "application/json; charset=utf-8",
		"X-Content-Type-Options": "nosniff",
	});
	if (extraHeaders) {
		for (const [key, value] of Object.entries(extraHeaders)) {
			headers.set(key, value);
		}
	}
	return new Response(JSON.stringify(data), { status, headers });
}

export function errorResponse(message: string, status: number): Response {
	const body: JsonErrorBody = { error: message };
	return jsonResponse(body, status, { "Cache-Control": "no-store" });
}

export function tooManyRequestsResponse(
	message: string,
	retryAfterSeconds: number,
): Response {
	const retryAfter = Math.max(1, Math.ceil(retryAfterSeconds));
	const body: JsonErrorBody = { error: message };
	return jsonResponse(body, 429, {
		"Cache-Control": "no-store",
		"Retry-After": String(retryAfter),
	});
}

export function isValidBase64(raw: string): boolean {
	if (raw.length === 0 || raw.length > 512) {
		return false;
	}
	if (!/^[A-Za-z0-9+/]+={0,2}$/.test(raw) || raw.length % 4 === 1) {
		return false;
	}
	try {
		return atob(raw).length > 0;
	} catch {
		return false;
	}
}

export function isHttpsUrl(raw: string): boolean {
	if (raw.length === 0 || raw.length > 512) {
		return false;
	}
	try {
		const parsed = new URL(raw);
		return parsed.protocol === "https:";
	} catch {
		return false;
	}
}

export function normalizeTimestamp(raw: string): string | null {
	const trimmed = raw.trim();
	if (trimmed.length === 0) {
		return null;
	}
	const parsed = Date.parse(trimmed);
	if (Number.isNaN(parsed)) {
		return null;
	}
	return new Date(parsed).toISOString();
}

export function normalizeSeverity(raw: string): AnnouncementSeverity {
	if (raw === "warning" || raw === "critical") {
		return raw;
	}
	return "info";
}

export function normalizeChannel(raw: string): ReleaseChannel {
	return raw === "beta" ? "beta" : "stable";
}

export function toManifestAnnouncement(row: AnnouncementRow): ManifestAnnouncement {
	return {
		id: row.id,
		title: row.title,
		body: row.body,
		severity: normalizeSeverity(row.severity),
		min_version: row.min_version,
		max_version: row.max_version,
		action_label: row.action_label,
		action_url: row.action_url,
		dismissible: row.dismissible === 1,
		expires_at: row.expires_at,
		created_at: row.created_at,
	};
}

export function toManifestRelease(row: ReleaseRow): ManifestRelease {
	return {
		version: row.version,
		build: row.build,
		tag: row.tag,
		published_at: row.published_at,
		notes: row.notes,
		download_url: row.download_url,
		sha256: row.sha256,
		byte_size: row.byte_size,
		ed25519_sig: row.ed25519_sig,
		min_macos: row.min_macos,
		channel: normalizeChannel(row.channel),
	};
}
