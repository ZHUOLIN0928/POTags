import {
	BoundedTokenBucketLimiter,
	checkRateLimit,
	getClientIp,
} from "./security.ts";
import {
	BodyReadError,
	errorResponse,
	isRecord,
	jsonResponse,
	readBoundedJson,
	tooManyRequestsResponse,
	type ReleaseChannel,
	type TelemetryPipelines,
	type ValidatedTelemetry,
} from "./types.ts";

const MAX_TELEMETRY_BYTES = 8 * 1024;
const MAX_COUNT = 50_000_000;
const MAX_MAP_COUNT = 10_000_000;
const MAX_MAP_KEYS = 32;
const HEARTBEAT_DEDUP_WINDOW_MS = 10 * 60 * 1000;
const TELEMETRY_RATE_WINDOW_SECONDS = 60;

const telemetryIpLimiter = new BoundedTokenBucketLimiter(
	30,
	TELEMETRY_RATE_WINDOW_SECONDS,
);
const telemetryInstallLimiter = new BoundedTokenBucketLimiter(
	12,
	TELEMETRY_RATE_WINDOW_SECONDS,
);

const INSTALL_ID_RE = /^[a-zA-Z0-9-]{8,64}$/;
const VERSION_RE = /^[0-9A-Za-z._+-]{1,32}$/;
const OS_VERSION_RE = /^[0-9A-Za-z._ -]{1,32}$/;
const ARCH_RE = /^[a-zA-Z0-9_-]{1,24}$/;
const CHIP_TIER_RE = /^[a-zA-Z0-9 ._+()-]{1,48}$/;
const LIBRARY_BUCKET_RE = /^[a-zA-Z0-9<>_+ -]{1,24}$/;
const EVENT_TYPE_RE = /^[a-z0-9_-]{1,32}$/;
const COUNTER_KEY_RE = /^[a-z0-9_]{1,48}$/;

function containsForbiddenPiiChar(value: string): boolean {
	return value.includes("/") || value.includes("\\") || value.includes("@");
}

function readSafeString(
	value: unknown,
	pattern: RegExp,
	fieldName: string,
): { ok: true; value: string } | { ok: false; error: string } {
	if (typeof value !== "string") {
		return { ok: false, error: `Invalid ${fieldName}` };
	}
	const trimmed = value.trim();
	if (containsForbiddenPiiChar(trimmed) || !pattern.test(trimmed)) {
		return { ok: false, error: `Invalid ${fieldName}` };
	}
	return { ok: true, value: trimmed };
}

function readSafeInt(
	value: unknown,
	min: number,
	max: number,
	fieldName: string,
): { ok: true; value: number } | { ok: false; error: string } {
	if (value === undefined) {
		return { ok: true, value: 0 };
	}
	if (typeof value !== "number" || !Number.isInteger(value) || value < min || value > max) {
		return { ok: false, error: `Invalid ${fieldName}` };
	}
	return { ok: true, value };
}

function validatePipelines(
	raw: unknown,
): { ok: true; value: TelemetryPipelines } | { ok: false; error: string } {
	if (raw === undefined) {
		return {
			ok: true,
			value: {
				ocr_done: 0,
				ocr_failed: 0,
				siglip_done: 0,
				siglip_failed: 0,
				face_done: 0,
				face_failed: 0,
				video_done: 0,
				video_failed: 0,
				thumb_done: 0,
				thumb_failed: 0,
			},
		};
	}
	if (!isRecord(raw)) {
		return { ok: false, error: "Invalid pipelines" };
	}

	const keys = [
		"ocr_done",
		"ocr_failed",
		"siglip_done",
		"siglip_failed",
		"face_done",
		"face_failed",
		"video_done",
		"video_failed",
		"thumb_done",
		"thumb_failed",
	] as const;

	const parsed: TelemetryPipelines = {
		ocr_done: 0,
		ocr_failed: 0,
		siglip_done: 0,
		siglip_failed: 0,
		face_done: 0,
		face_failed: 0,
		video_done: 0,
		video_failed: 0,
		thumb_done: 0,
		thumb_failed: 0,
	};

	for (const key of keys) {
		const res = readSafeInt(raw[key], 0, MAX_COUNT, `pipelines.${key}`);
		if (!res.ok) {
			return res;
		}
		parsed[key] = res.value;
	}
	return { ok: true, value: parsed };
}

function validateChannel(
	raw: unknown,
): { ok: true; value: ReleaseChannel } | { ok: false; error: string } {
	if (raw === undefined || raw === null) {
		return { ok: true, value: "stable" };
	}
	if (typeof raw !== "string") {
		return { ok: false, error: "Invalid channel" };
	}
	const trimmed = raw.trim();
	if (trimmed === "stable" || trimmed === "beta") {
		return { ok: true, value: trimmed };
	}
	return { ok: false, error: "Invalid channel" };
}

function validateCounterMap(
	raw: unknown,
	fieldName: string,
): { ok: true; value: Record<string, number> } | { ok: false; error: string } {
	if (raw === undefined || raw === null) {
		return { ok: true, value: {} };
	}
	if (!isRecord(raw)) {
		return { ok: false, error: `Invalid ${fieldName}` };
	}
	const entries = Object.entries(raw);
	if (entries.length > MAX_MAP_KEYS) {
		return { ok: false, error: `${fieldName} exceeds ${MAX_MAP_KEYS} keys` };
	}
	const result: Record<string, number> = {};
	for (const [key, value] of entries) {
		if (containsForbiddenPiiChar(key) || !COUNTER_KEY_RE.test(key)) {
			return { ok: false, error: `Invalid ${fieldName} key` };
		}
		const countRes = readSafeInt(value, 0, MAX_MAP_COUNT, `${fieldName}.${key}`);
		if (!countRes.ok) {
			return countRes;
		}
		result[key] = countRes.value;
	}
	return { ok: true, value: result };
}

function validateTelemetryPayload(
	body: unknown,
): { ok: true; value: ValidatedTelemetry } | { ok: false; error: string } {
	if (!isRecord(body)) {
		return { ok: false, error: "Payload must be a JSON object" };
	}

	const installId = readSafeString(body.install_id, INSTALL_ID_RE, "install_id");
	if (!installId.ok) return installId;

	const appVersion = readSafeString(body.app_version, VERSION_RE, "app_version");
	if (!appVersion.ok) return appVersion;

	const osVersion = readSafeString(body.os_version, OS_VERSION_RE, "os_version");
	if (!osVersion.ok) return osVersion;

	const arch = readSafeString(body.arch, ARCH_RE, "arch");
	if (!arch.ok) return arch;

	const chipTier = readSafeString(body.chip_tier, CHIP_TIER_RE, "chip_tier");
	if (!chipTier.ok) return chipTier;

	const ramGb = readSafeInt(body.ram_gb, 0, 2048, "ram_gb");
	if (!ramGb.ok) return ramGb;

	const libraryBucket = readSafeString(
		body.library_bucket,
		LIBRARY_BUCKET_RE,
		"library_bucket",
	);
	if (!libraryBucket.ok) return libraryBucket;

	const eventType = readSafeString(body.event_type, EVENT_TYPE_RE, "event_type");
	if (!eventType.ok) return eventType;

	const channel = validateChannel(body.channel);
	if (!channel.ok) return channel;

	const totalAssets = readSafeInt(body.total_assets, 0, MAX_COUNT, "total_assets");
	if (!totalAssets.ok) return totalAssets;

	const pipelines = validatePipelines(body.pipelines);
	if (!pipelines.ok) return pipelines;

	const coremlTrips = readSafeInt(
		body.coreml_circuit_trips,
		0,
		1_000_000,
		"coreml_circuit_trips",
	);
	if (!coremlTrips.ok) return coremlTrips;

	const errorCodes = validateCounterMap(body.error_codes, "error_codes");
	if (!errorCodes.ok) return errorCodes;

	const featureCounts = validateCounterMap(body.feature_counts, "feature_counts");
	if (!featureCounts.ok) return featureCounts;

	return {
		ok: true,
		value: {
			install_id: installId.value,
			app_version: appVersion.value,
			os_version: osVersion.value,
			arch: arch.value,
			chip_tier: chipTier.value,
			ram_gb: ramGb.value,
			library_bucket: libraryBucket.value,
			event_type: eventType.value,
			channel: channel.value,
			total_assets: totalAssets.value,
			pipelines: pipelines.value,
			coreml_circuit_trips: coremlTrips.value,
			error_codes: errorCodes.value,
			feature_counts: featureCounts.value,
		},
	};
}

export async function handlePostTelemetry(
	request: Request,
	env: Pick<Env, "DB" | "TELEMETRY_LIMITER">,
	nowMs = Date.now(),
): Promise<Response> {
	const clientIp = getClientIp(request);
	const ipLimit = await checkRateLimit(
		`telemetry:ip:${clientIp}`,
		telemetryIpLimiter,
		TELEMETRY_RATE_WINDOW_SECONDS,
		env.TELEMETRY_LIMITER,
	);
	if (!ipLimit.allowed) {
		return tooManyRequestsResponse(
			"Too many telemetry requests from this IP",
			ipLimit.retryAfterSeconds,
		);
	}

	let rawBody: unknown;
	try {
		rawBody = await readBoundedJson(request, MAX_TELEMETRY_BYTES);
	} catch (error) {
		if (error instanceof BodyReadError) {
			return errorResponse(error.message, error.status);
		}
		return errorResponse("Invalid request body", 400);
	}

	const validated = validateTelemetryPayload(rawBody);
	if (!validated.ok) {
		return errorResponse(validated.error, 400);
	}

	const data = validated.value;
	const installLimit = await checkRateLimit(
		`telemetry:install:${data.install_id}`,
		telemetryInstallLimiter,
		TELEMETRY_RATE_WINDOW_SECONDS,
		env.TELEMETRY_LIMITER,
	);
	if (!installLimit.allowed) {
		return tooManyRequestsResponse(
			"Too many telemetry requests for this install_id",
			installLimit.retryAfterSeconds,
		);
	}

	const db = env.DB;
	if (data.event_type === "heartbeat") {
		const snapshot = await db
			.prepare("SELECT last_seen_at FROM install_snapshots WHERE install_id = ?")
			.bind(data.install_id)
			.first<{ last_seen_at: string }>();
		if (snapshot?.last_seen_at) {
			const lastSeenMs = Date.parse(snapshot.last_seen_at);
			if (
				!Number.isNaN(lastSeenMs) &&
				nowMs - lastSeenMs >= 0 &&
				nowMs - lastSeenMs < HEARTBEAT_DEDUP_WINDOW_MS
			) {
				return jsonResponse({ ok: true, deduplicated: true }, 200, {
					"Cache-Control": "no-store",
				});
			}
		}
	}

	const receivedAt = new Date(nowMs).toISOString();
	const errorCodesJson = JSON.stringify(data.error_codes);
	const featureCountsJson = JSON.stringify(data.feature_counts);

	const insertReport = db
		.prepare(
			`INSERT INTO telemetry_reports (
				received_at,
				install_id,
				app_version,
				os_version,
				arch,
				chip_tier,
				ram_gb,
				library_bucket,
				event_type,
				channel,
				total_assets,
				ocr_done,
				ocr_failed,
				siglip_done,
				siglip_failed,
				face_done,
				face_failed,
				video_done,
				video_failed,
				thumb_done,
				thumb_failed,
				coreml_circuit_trips,
				error_codes_json,
				feature_counts_json
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		)
		.bind(
			receivedAt,
			data.install_id,
			data.app_version,
			data.os_version,
			data.arch,
			data.chip_tier,
			data.ram_gb,
			data.library_bucket,
			data.event_type,
			data.channel,
			data.total_assets,
			data.pipelines.ocr_done,
			data.pipelines.ocr_failed,
			data.pipelines.siglip_done,
			data.pipelines.siglip_failed,
			data.pipelines.face_done,
			data.pipelines.face_failed,
			data.pipelines.video_done,
			data.pipelines.video_failed,
			data.pipelines.thumb_done,
			data.pipelines.thumb_failed,
			data.coreml_circuit_trips,
			errorCodesJson,
			featureCountsJson,
		);

	const upsertSnapshot = db
		.prepare(
			`INSERT INTO install_snapshots (
				install_id,
				app_version,
				chip_tier,
				channel,
				total_assets,
				ocr_done,
				ocr_failed,
				siglip_done,
				siglip_failed,
				face_done,
				face_failed,
				video_done,
				video_failed,
				thumb_done,
				thumb_failed,
				coreml_circuit_trips,
				error_codes_json,
				features_json,
				first_seen_at,
				last_seen_at,
				report_count
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
			ON CONFLICT(install_id) DO UPDATE SET
				app_version = excluded.app_version,
				chip_tier = excluded.chip_tier,
				channel = excluded.channel,
				total_assets = excluded.total_assets,
				ocr_done = excluded.ocr_done,
				ocr_failed = excluded.ocr_failed,
				siglip_done = excluded.siglip_done,
				siglip_failed = excluded.siglip_failed,
				face_done = excluded.face_done,
				face_failed = excluded.face_failed,
				video_done = excluded.video_done,
				video_failed = excluded.video_failed,
				thumb_done = excluded.thumb_done,
				thumb_failed = excluded.thumb_failed,
				coreml_circuit_trips = excluded.coreml_circuit_trips,
				error_codes_json = excluded.error_codes_json,
				features_json = excluded.features_json,
				last_seen_at = excluded.last_seen_at,
				report_count = install_snapshots.report_count + 1`,
		)
		.bind(
			data.install_id,
			data.app_version,
			data.chip_tier,
			data.channel,
			data.total_assets,
			data.pipelines.ocr_done,
			data.pipelines.ocr_failed,
			data.pipelines.siglip_done,
			data.pipelines.siglip_failed,
			data.pipelines.face_done,
			data.pipelines.face_failed,
			data.pipelines.video_done,
			data.pipelines.video_failed,
			data.pipelines.thumb_done,
			data.pipelines.thumb_failed,
			data.coreml_circuit_trips,
			errorCodesJson,
			featureCountsJson,
			receivedAt,
			receivedAt,
		);

	await db.batch([insertReport, upsertSnapshot]);

	return jsonResponse({ ok: true }, 202, { "Cache-Control": "no-store" });
}
