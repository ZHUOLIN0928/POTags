import {
	createClearSessionCookieHeader,
	createSessionCookieHeader,
	isAuthenticatedAdmin,
	timingSafeEqualStrings,
} from "./security.ts";
import {
	BodyReadError,
	errorResponse,
	isHttpsUrl,
	isRecord,
	jsonResponse,
	normalizeSeverity,
	normalizeTimestamp,
	readBoundedJson,
	type AnnouncementRow,
	type ReleaseChannel,
	type ReleaseRow,
} from "./types.ts";

const MAX_LOGIN_BYTES = 4 * 1024;
const MAX_ADMIN_JSON_BYTES = 32 * 1024;

const ANNOUNCEMENT_ID_RE = /^[a-zA-Z0-9_-]{1,64}$/;
const VERSION_RE = /^[0-9A-Za-z._+-]{1,32}$/;
const TAG_RE = /^[0-9A-Za-z._+-]{1,40}$/;
const SHA256_RE = /^[0-9a-fA-F]{64}$/;
const BASE64_RE = /^[A-Za-z0-9+/=_-]{16,512}$/;

const FEATURE_LABELS: Record<string, string> = {
	quicklook_open: "空格快速预览",
	hero_lightbox: "大图沉浸浏览",
	semantic_search: "智能搜索",
	map_view: "足迹地图",
	video_jump: "视频时间轴跳转",
	people_view: "人物相册",
	export_run: "导出/归档",
	vault_open: "私密保险箱",
};

interface WindowCountsRow {
	unique_24h: number;
	unique_7d: number;
	unique_30d: number;
	total_reports: number;
	last_report_at: string | null;
}

interface PipelineAggregateRow {
	install_count: number;
	total_assets: number;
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
	coreml_circuit_trips: number;
}

interface DistributionRow {
	label: string;
	count: number;
}

interface ErrorCodesRow {
	error_codes_json: string;
}

interface FeatureCountsRow {
	feature_counts_json: string;
}

interface RecentReportRow {
	id: number;
	received_at: string;
	install_id: string;
	app_version: string;
	os_version: string;
	arch: string;
	chip_tier: string;
	ram_gb: number;
	library_bucket: string;
	event_type: string;
	channel: string;
	total_assets: number;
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
	coreml_circuit_trips: number;
	error_codes_json: string;
}

function errorRatePct(done: number, failed: number): number {
	const total = done + failed;
	if (total <= 0) {
		return 0;
	}
	return Math.round((failed / total) * 10000) / 100;
}

function parseCounterMap(jsonText: string): Record<string, number> {
	try {
		const parsed: unknown = JSON.parse(jsonText);
		if (!isRecord(parsed)) {
			return {};
		}
		const result: Record<string, number> = {};
		for (const [k, v] of Object.entries(parsed)) {
			if (typeof v === "number" && Number.isFinite(v) && v >= 0) {
				result[k] = Math.trunc(v);
			}
		}
		return result;
	} catch {
		return {};
	}
}

function maskInstallId(raw: string): string {
	if (raw.length <= 10) {
		return raw;
	}
	return `${raw.slice(0, 8)}…`;
}

function readOptionalShortString(
	value: unknown,
	maxLen: number,
): string | null | "invalid" {
	if (value === undefined || value === null) {
		return null;
	}
	if (typeof value !== "string") {
		return "invalid";
	}
	const trimmed = value.trim();
	if (trimmed.length === 0) {
		return null;
	}
	if (trimmed.length > maxLen) {
		return "invalid";
	}
	return trimmed;
}

function readOptionalVersion(value: unknown): string | null | "invalid" {
	const str = readOptionalShortString(value, 32);
	if (str === null || str === "invalid") {
		return str;
	}
	return VERSION_RE.test(str) ? str : "invalid";
}

function readBoolInt(value: unknown, fallback: number): number | "invalid" {
	if (value === undefined) {
		return fallback;
	}
	if (typeof value === "boolean") {
		return value ? 1 : 0;
	}
	if (value === 0 || value === 1) {
		return value;
	}
	return "invalid";
}

async function handleLogin(request: Request, env: Env, url: URL): Promise<Response> {
	let body: unknown;
	try {
		body = await readBoundedJson(request, MAX_LOGIN_BYTES);
	} catch (error) {
		if (error instanceof BodyReadError) {
			return errorResponse(error.message, error.status);
		}
		return errorResponse("Invalid JSON body", 400);
	}

	if (!isRecord(body) || typeof body.token !== "string" || body.token.length === 0) {
		return errorResponse("Token is required", 400);
	}

	if (!env.ADMIN_TOKEN) {
		return errorResponse("Admin token is not configured", 503);
	}

	const valid = await timingSafeEqualStrings(body.token, env.ADMIN_TOKEN);
	if (!valid) {
		return errorResponse("Invalid admin token", 401);
	}

	const isHttps = url.protocol === "https:";
	const cookie = await createSessionCookieHeader(env.ADMIN_TOKEN, isHttps);
	return jsonResponse(
		{ ok: true },
		200,
		{
			"Set-Cookie": cookie,
			"Cache-Control": "no-store",
		},
	);
}

function handleLogout(url: URL): Response {
	const isHttps = url.protocol === "https:";
	return jsonResponse(
		{ ok: true },
		200,
		{
			"Set-Cookie": createClearSessionCookieHeader(isHttps),
			"Cache-Control": "no-store",
		},
	);
}

async function handleGetStats(db: D1Database): Promise<Response> {
	const [
		windowCounts,
		pipelineTotals,
		versionDist,
		chipDist,
		channelDist,
		errorRows,
		featureRows,
		recentRows,
	] = await Promise.all([
		db
			.prepare(
				`SELECT
					COUNT(DISTINCT CASE WHEN datetime(received_at) >= datetime('now', '-1 day') THEN install_id END) AS unique_24h,
					COUNT(DISTINCT CASE WHEN datetime(received_at) >= datetime('now', '-7 day') THEN install_id END) AS unique_7d,
					COUNT(DISTINCT CASE WHEN datetime(received_at) >= datetime('now', '-30 day') THEN install_id END) AS unique_30d,
					COUNT(*) AS total_reports,
					MAX(received_at) AS last_report_at
				 FROM telemetry_reports`,
			)
			.first<WindowCountsRow>(),
		db
			.prepare(
				`WITH latest AS (
					SELECT *,
						ROW_NUMBER() OVER (PARTITION BY install_id ORDER BY datetime(received_at) DESC, id DESC) AS rn
					FROM telemetry_reports
				)
				SELECT
					COUNT(*) AS install_count,
					COALESCE(SUM(total_assets), 0) AS total_assets,
					COALESCE(SUM(ocr_done), 0) AS ocr_done,
					COALESCE(SUM(ocr_failed), 0) AS ocr_failed,
					COALESCE(SUM(siglip_done), 0) AS siglip_done,
					COALESCE(SUM(siglip_failed), 0) AS siglip_failed,
					COALESCE(SUM(face_done), 0) AS face_done,
					COALESCE(SUM(face_failed), 0) AS face_failed,
					COALESCE(SUM(video_done), 0) AS video_done,
					COALESCE(SUM(video_failed), 0) AS video_failed,
					COALESCE(SUM(thumb_done), 0) AS thumb_done,
					COALESCE(SUM(thumb_failed), 0) AS thumb_failed,
					COALESCE(SUM(coreml_circuit_trips), 0) AS coreml_circuit_trips
				FROM latest
				WHERE rn = 1`,
			)
			.first<PipelineAggregateRow>(),
		db
			.prepare(
				`WITH latest AS (
					SELECT app_version,
						ROW_NUMBER() OVER (PARTITION BY install_id ORDER BY datetime(received_at) DESC, id DESC) AS rn
					FROM telemetry_reports
				)
				SELECT app_version AS label, COUNT(*) AS count
				FROM latest
				WHERE rn = 1
				GROUP BY app_version
				ORDER BY count DESC, app_version DESC
				LIMIT 12`,
			)
			.all<DistributionRow>(),
		db
			.prepare(
				`WITH latest AS (
					SELECT chip_tier,
						ROW_NUMBER() OVER (PARTITION BY install_id ORDER BY datetime(received_at) DESC, id DESC) AS rn
					FROM telemetry_reports
				)
				SELECT chip_tier AS label, COUNT(*) AS count
				FROM latest
				WHERE rn = 1
				GROUP BY chip_tier
				ORDER BY count DESC, chip_tier ASC
				LIMIT 12`,
			)
			.all<DistributionRow>(),
		db
			.prepare(
				`WITH latest AS (
					SELECT channel,
						ROW_NUMBER() OVER (PARTITION BY install_id ORDER BY datetime(received_at) DESC, id DESC) AS rn
					FROM telemetry_reports
				)
				SELECT channel AS label, COUNT(*) AS count
				FROM latest
				WHERE rn = 1
				GROUP BY channel`,
			)
			.all<DistributionRow>(),
		db
			.prepare(
				`SELECT error_codes_json
				 FROM telemetry_reports
				 WHERE datetime(received_at) >= datetime('now', '-30 day')
					AND error_codes_json != '{}'
				 ORDER BY datetime(received_at) DESC, id DESC
				 LIMIT 2000`,
			)
			.all<ErrorCodesRow>(),
		db
			.prepare(
				`SELECT feature_counts_json
				 FROM telemetry_reports
				 WHERE datetime(received_at) >= datetime('now', '-30 day')
					AND feature_counts_json != '{}'
				 ORDER BY datetime(received_at) DESC, id DESC
				 LIMIT 2000`,
			)
			.all<FeatureCountsRow>(),
		db
			.prepare(
				`SELECT id, received_at, install_id, app_version, os_version, arch,
					chip_tier, ram_gb, library_bucket, event_type, channel, total_assets,
					ocr_done, ocr_failed, siglip_done, siglip_failed,
					face_done, face_failed, video_done, video_failed,
					thumb_done, thumb_failed, coreml_circuit_trips, error_codes_json
				 FROM telemetry_reports
				 ORDER BY datetime(received_at) DESC, id DESC
				 LIMIT 30`,
			)
			.all<RecentReportRow>(),
	]);

	const agg = pipelineTotals ?? {
		install_count: 0,
		total_assets: 0,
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
		coreml_circuit_trips: 0,
	};

	const channelBreakdown = { stable: 0, beta: 0 };
	for (const row of channelDist.results ?? []) {
		if (row.label === "beta") {
			channelBreakdown.beta += row.count;
		} else {
			channelBreakdown.stable += row.count;
		}
	}

	const errorTotals = new Map<string, number>();
	for (const row of errorRows.results ?? []) {
		const map = parseCounterMap(row.error_codes_json);
		for (const [code, count] of Object.entries(map)) {
			if (count > 0) {
				errorTotals.set(code, (errorTotals.get(code) ?? 0) + count);
			}
		}
	}
	const topErrors = Array.from(errorTotals.entries())
		.map(([code, count]) => ({ code, count }))
		.sort((a, b) => b.count - a.count || a.code.localeCompare(b.code))
		.slice(0, 20);

	const featureTotals = new Map<string, number>();
	for (const row of featureRows.results ?? []) {
		const map = parseCounterMap(row.feature_counts_json);
		for (const [key, count] of Object.entries(map)) {
			if (count > 0) {
				featureTotals.set(key, (featureTotals.get(key) ?? 0) + count);
			}
		}
	}
	const featureCounts = Array.from(featureTotals.entries())
		.map(([key, count]) => ({
			key,
			label: FEATURE_LABELS[key] ?? key,
			count,
		}))
		.sort((a, b) => b.count - a.count || a.key.localeCompare(b.key))
		.slice(0, 20);

	const recentReports = (recentRows.results ?? []).map((row) => ({
		id: row.id,
		received_at: row.received_at,
		install_id_prefix: maskInstallId(row.install_id),
		app_version: row.app_version,
		os_version: row.os_version,
		arch: row.arch,
		chip_tier: row.chip_tier,
		ram_gb: row.ram_gb,
		library_bucket: row.library_bucket,
		event_type: row.event_type,
		channel: row.channel === "beta" ? "beta" : "stable",
		total_assets: row.total_assets,
		ocr_done: row.ocr_done,
		ocr_failed: row.ocr_failed,
		siglip_done: row.siglip_done,
		siglip_failed: row.siglip_failed,
		face_done: row.face_done,
		face_failed: row.face_failed,
		video_done: row.video_done,
		video_failed: row.video_failed,
		thumb_done: row.thumb_done,
		thumb_failed: row.thumb_failed,
		coreml_circuit_trips: row.coreml_circuit_trips,
		error_codes: parseCounterMap(row.error_codes_json),
	}));

	return jsonResponse(
		{
			generated_at: new Date().toISOString(),
			kpis: {
				unique_24h: windowCounts?.unique_24h ?? 0,
				unique_7d: windowCounts?.unique_7d ?? 0,
				unique_30d: windowCounts?.unique_30d ?? 0,
				total_reports: windowCounts?.total_reports ?? 0,
				last_report_at: windowCounts?.last_report_at ?? null,
				total_installs: agg.install_count,
				total_assets: agg.total_assets,
				coreml_circuit_trips: agg.coreml_circuit_trips,
			},
			pipelines: [
				{
					key: "ocr",
					label: "OCR 文本识别",
					done: agg.ocr_done,
					failed: agg.ocr_failed,
					error_rate_pct: errorRatePct(agg.ocr_done, agg.ocr_failed),
				},
				{
					key: "siglip",
					label: "SigLIP 语义向量",
					done: agg.siglip_done,
					failed: agg.siglip_failed,
					error_rate_pct: errorRatePct(agg.siglip_done, agg.siglip_failed),
				},
				{
					key: "face",
					label: "人脸聚类",
					done: agg.face_done,
					failed: agg.face_failed,
					error_rate_pct: errorRatePct(agg.face_done, agg.face_failed),
				},
				{
					key: "video",
					label: "视频抽帧分析",
					done: agg.video_done,
					failed: agg.video_failed,
					error_rate_pct: errorRatePct(agg.video_done, agg.video_failed),
				},
				{
					key: "thumb",
					label: "缩略图管线",
					done: agg.thumb_done,
					failed: agg.thumb_failed,
					error_rate_pct: errorRatePct(agg.thumb_done, agg.thumb_failed),
				},
			],
			versions: versionDist.results ?? [],
			chips: chipDist.results ?? [],
			channel_breakdown: channelBreakdown,
			feature_counts: featureCounts,
			top_errors: topErrors,
			recent_reports: recentReports,
		},
		200,
		{ "Cache-Control": "no-store" },
	);
}

async function handleListAnnouncements(db: D1Database): Promise<Response> {
	const result = await db
		.prepare(
			`SELECT id, title, body, severity, min_version, max_version,
				action_label, action_url, dismissible, active, expires_at, created_at
			 FROM announcements
			 ORDER BY datetime(created_at) DESC, created_at DESC
			 LIMIT 100`,
		)
		.all<AnnouncementRow>();

	return jsonResponse(
		{ announcements: result.results ?? [] },
		200,
		{ "Cache-Control": "no-store" },
	);
}

async function handleCreateAnnouncement(
	request: Request,
	db: D1Database,
): Promise<Response> {
	let raw: unknown;
	try {
		raw = await readBoundedJson(request, MAX_ADMIN_JSON_BYTES);
	} catch (error) {
		if (error instanceof BodyReadError) {
			return errorResponse(error.message, error.status);
		}
		return errorResponse("Invalid JSON body", 400);
	}
	if (!isRecord(raw)) {
		return errorResponse("Payload must be a JSON object", 400);
	}

	const title = typeof raw.title === "string" ? raw.title.trim() : "";
	const body = typeof raw.body === "string" ? raw.body.trim() : "";
	if (title.length === 0 || title.length > 160) {
		return errorResponse("Title is required (max 160 chars)", 400);
	}
	if (body.length === 0 || body.length > 2000) {
		return errorResponse("Body is required (max 2000 chars)", 400);
	}

	let id = crypto.randomUUID();
	if (raw.id !== undefined && raw.id !== null) {
		if (typeof raw.id !== "string" || !ANNOUNCEMENT_ID_RE.test(raw.id.trim())) {
			return errorResponse("Invalid announcement id", 400);
		}
		id = raw.id.trim();
	}

	const severity = normalizeSeverity(
		typeof raw.severity === "string" ? raw.severity.trim() : "info",
	);

	const minVersion = readOptionalVersion(raw.min_version);
	if (minVersion === "invalid") return errorResponse("Invalid min_version", 400);

	const maxVersion = readOptionalVersion(raw.max_version);
	if (maxVersion === "invalid") return errorResponse("Invalid max_version", 400);

	const actionLabel = readOptionalShortString(raw.action_label, 48);
	if (actionLabel === "invalid") return errorResponse("Invalid action_label", 400);

	const actionUrl = readOptionalShortString(raw.action_url, 512);
	if (actionUrl === "invalid") return errorResponse("Invalid action_url", 400);
	if (actionUrl !== null && !isHttpsUrl(actionUrl)) {
		return errorResponse("action_url must use https://", 400);
	}

	const dismissible = readBoolInt(raw.dismissible, 1);
	if (dismissible === "invalid") return errorResponse("Invalid dismissible flag", 400);

	const active = readBoolInt(raw.active, 1);
	if (active === "invalid") return errorResponse("Invalid active flag", 400);

	let expiresAt: string | null = null;
	if (raw.expires_at !== undefined && raw.expires_at !== null) {
		if (typeof raw.expires_at !== "string") {
			return errorResponse("Invalid expires_at", 400);
		}
		if (raw.expires_at.trim().length > 0) {
			const normalized = normalizeTimestamp(raw.expires_at);
			if (!normalized) {
				return errorResponse("Invalid expires_at timestamp", 400);
			}
			expiresAt = normalized;
		}
	}

	const createdAt = new Date().toISOString();

	await db
		.prepare(
			`INSERT INTO announcements (
				id, title, body, severity, min_version, max_version,
				action_label, action_url, dismissible, active, expires_at, created_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		)
		.bind(
			id,
			title,
			body,
			severity,
			minVersion,
			maxVersion,
			actionLabel,
			actionUrl,
			dismissible,
			active,
			expiresAt,
			createdAt,
		)
		.run();

	const created: AnnouncementRow = {
		id,
		title,
		body,
		severity,
		min_version: minVersion,
		max_version: maxVersion,
		action_label: actionLabel,
		action_url: actionUrl,
		dismissible,
		active,
		expires_at: expiresAt,
		created_at: createdAt,
	};

	return jsonResponse({ announcement: created }, 201, {
		"Cache-Control": "no-store",
	});
}

async function handlePatchAnnouncement(
	request: Request,
	db: D1Database,
	id: string,
): Promise<Response> {
	if (!ANNOUNCEMENT_ID_RE.test(id)) {
		return errorResponse("Invalid announcement id", 400);
	}

	const existing = await db
		.prepare(
			`SELECT id, title, body, severity, min_version, max_version,
				action_label, action_url, dismissible, active, expires_at, created_at
			 FROM announcements WHERE id = ?`,
		)
		.bind(id)
		.first<AnnouncementRow>();

	if (!existing) {
		return errorResponse("Announcement not found", 404);
	}

	let raw: unknown;
	try {
		raw = await readBoundedJson(request, MAX_ADMIN_JSON_BYTES);
	} catch (error) {
		if (error instanceof BodyReadError) {
			return errorResponse(error.message, error.status);
		}
		return errorResponse("Invalid JSON body", 400);
	}
	if (!isRecord(raw)) {
		return errorResponse("Payload must be a JSON object", 400);
	}

	let title = existing.title;
	if (raw.title !== undefined) {
		if (typeof raw.title !== "string" || raw.title.trim().length === 0 || raw.title.trim().length > 160) {
			return errorResponse("Invalid title", 400);
		}
		title = raw.title.trim();
	}

	let body = existing.body;
	if (raw.body !== undefined) {
		if (typeof raw.body !== "string" || raw.body.trim().length === 0 || raw.body.trim().length > 2000) {
			return errorResponse("Invalid body", 400);
		}
		body = raw.body.trim();
	}

	const severity =
		raw.severity !== undefined && typeof raw.severity === "string"
			? normalizeSeverity(raw.severity.trim())
			: normalizeSeverity(existing.severity);

	let minVersion = existing.min_version;
	if (raw.min_version !== undefined) {
		const res = readOptionalVersion(raw.min_version);
		if (res === "invalid") return errorResponse("Invalid min_version", 400);
		minVersion = res;
	}

	let maxVersion = existing.max_version;
	if (raw.max_version !== undefined) {
		const res = readOptionalVersion(raw.max_version);
		if (res === "invalid") return errorResponse("Invalid max_version", 400);
		maxVersion = res;
	}

	let actionLabel = existing.action_label;
	if (raw.action_label !== undefined) {
		const res = readOptionalShortString(raw.action_label, 48);
		if (res === "invalid") return errorResponse("Invalid action_label", 400);
		actionLabel = res;
	}

	let actionUrl = existing.action_url;
	if (raw.action_url !== undefined) {
		const res = readOptionalShortString(raw.action_url, 512);
		if (res === "invalid") return errorResponse("Invalid action_url", 400);
		if (res !== null && !isHttpsUrl(res)) {
			return errorResponse("action_url must use https://", 400);
		}
		actionUrl = res;
	}

	const dismissible = readBoolInt(raw.dismissible, existing.dismissible);
	if (dismissible === "invalid") return errorResponse("Invalid dismissible flag", 400);

	const active = readBoolInt(raw.active, existing.active);
	if (active === "invalid") return errorResponse("Invalid active flag", 400);

	let expiresAt = existing.expires_at;
	if (raw.expires_at !== undefined) {
		if (raw.expires_at === null) {
			expiresAt = null;
		} else if (typeof raw.expires_at === "string") {
			if (raw.expires_at.trim().length === 0) {
				expiresAt = null;
			} else {
				const normalized = normalizeTimestamp(raw.expires_at);
				if (!normalized) return errorResponse("Invalid expires_at timestamp", 400);
				expiresAt = normalized;
			}
		} else {
			return errorResponse("Invalid expires_at", 400);
		}
	}

	await db
		.prepare(
			`UPDATE announcements
			 SET title = ?, body = ?, severity = ?, min_version = ?, max_version = ?,
				action_label = ?, action_url = ?, dismissible = ?, active = ?, expires_at = ?
			 WHERE id = ?`,
		)
		.bind(
			title,
			body,
			severity,
			minVersion,
			maxVersion,
			actionLabel,
			actionUrl,
			dismissible,
			active,
			expiresAt,
			id,
		)
		.run();

	return jsonResponse(
		{
			announcement: {
				id,
				title,
				body,
				severity,
				min_version: minVersion,
				max_version: maxVersion,
				action_label: actionLabel,
				action_url: actionUrl,
				dismissible,
				active,
				expires_at: expiresAt,
				created_at: existing.created_at,
			},
		},
		200,
		{ "Cache-Control": "no-store" },
	);
}

async function handleDeleteAnnouncement(
	db: D1Database,
	id: string,
): Promise<Response> {
	if (!ANNOUNCEMENT_ID_RE.test(id)) {
		return errorResponse("Invalid announcement id", 400);
	}
	const result = await db
		.prepare("DELETE FROM announcements WHERE id = ?")
		.bind(id)
		.run();

	if ((result.meta.changes ?? 0) === 0) {
		return errorResponse("Announcement not found", 404);
	}
	return jsonResponse({ ok: true, id }, 200, { "Cache-Control": "no-store" });
}

async function handleListReleases(db: D1Database): Promise<Response> {
	const result = await db
		.prepare(
			`SELECT version, build, tag, published_at, notes,
				download_url, sha256, byte_size, ed25519_sig, min_macos, active, channel
			 FROM releases
			 ORDER BY datetime(published_at) DESC, published_at DESC
			 LIMIT 50`,
		)
		.all<ReleaseRow>();

	return jsonResponse(
		{ releases: result.results ?? [] },
		200,
		{ "Cache-Control": "no-store" },
	);
}

async function handleUpsertRelease(
	request: Request,
	db: D1Database,
): Promise<Response> {
	let raw: unknown;
	try {
		raw = await readBoundedJson(request, MAX_ADMIN_JSON_BYTES);
	} catch (error) {
		if (error instanceof BodyReadError) {
			return errorResponse(error.message, error.status);
		}
		return errorResponse("Invalid JSON body", 400);
	}
	if (!isRecord(raw)) {
		return errorResponse("Payload must be a JSON object", 400);
	}

	const version = typeof raw.version === "string" ? raw.version.trim() : "";
	if (!VERSION_RE.test(version)) {
		return errorResponse("Valid version is required", 400);
	}

	const build =
		typeof raw.build === "string" && raw.build.trim().length > 0
			? raw.build.trim()
			: version;
	if (!VERSION_RE.test(build)) {
		return errorResponse("Invalid build string", 400);
	}

	const tag =
		typeof raw.tag === "string" && raw.tag.trim().length > 0
			? raw.tag.trim()
			: `v${version}`;
	if (!TAG_RE.test(tag)) {
		return errorResponse("Invalid tag", 400);
	}

	const downloadUrl =
		typeof raw.download_url === "string" ? raw.download_url.trim() : "";
	if (!isHttpsUrl(downloadUrl)) {
		return errorResponse("download_url must be a valid https:// URL", 400);
	}

	const sha256 =
		typeof raw.sha256 === "string" ? raw.sha256.trim().toLowerCase() : "";
	if (!SHA256_RE.test(sha256)) {
		return errorResponse("sha256 must be a 64-char hex digest", 400);
	}

	const ed25519Sig =
		typeof raw.ed25519_sig === "string" ? raw.ed25519_sig.trim() : "";
	if (!BASE64_RE.test(ed25519Sig)) {
		return errorResponse("Valid ed25519_sig is required", 400);
	}

	const byteSize = raw.byte_size === undefined ? 0 : raw.byte_size;
	if (
		typeof byteSize !== "number" ||
		!Number.isInteger(byteSize) ||
		byteSize < 0 ||
		byteSize > 10_000_000_000
	) {
		return errorResponse("Invalid byte_size", 400);
	}

	const minMacos =
		typeof raw.min_macos === "string" && raw.min_macos.trim().length > 0
			? raw.min_macos.trim()
			: "15.0";
	if (!VERSION_RE.test(minMacos)) {
		return errorResponse("Invalid min_macos", 400);
	}

	const notes = typeof raw.notes === "string" ? raw.notes.slice(0, 8000) : "";

	let publishedAt = new Date().toISOString();
	if (typeof raw.published_at === "string" && raw.published_at.trim().length > 0) {
		const normalized = normalizeTimestamp(raw.published_at);
		if (!normalized) {
			return errorResponse("Invalid published_at timestamp", 400);
		}
		publishedAt = normalized;
	}

	const active = readBoolInt(raw.active, 1);
	if (active === "invalid") {
		return errorResponse("Invalid active flag", 400);
	}

	let channel: ReleaseChannel = "stable";
	if (raw.channel !== undefined && raw.channel !== null) {
		if (typeof raw.channel !== "string") {
			return errorResponse("Invalid channel", 400);
		}
		const trimmedChannel = raw.channel.trim();
		if (trimmedChannel === "stable" || trimmedChannel === "beta") {
			channel = trimmedChannel;
		} else {
			return errorResponse("Invalid channel", 400);
		}
	}

	await db
		.prepare(
			`INSERT INTO releases (
				version, build, tag, published_at, notes,
				download_url, sha256, byte_size, ed25519_sig, min_macos, active, channel
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(version) DO UPDATE SET
				build = excluded.build,
				tag = excluded.tag,
				published_at = excluded.published_at,
				notes = excluded.notes,
				download_url = excluded.download_url,
				sha256 = excluded.sha256,
				byte_size = excluded.byte_size,
				ed25519_sig = excluded.ed25519_sig,
				min_macos = excluded.min_macos,
				active = excluded.active,
				channel = excluded.channel`,
		)
		.bind(
			version,
			build,
			tag,
			publishedAt,
			notes,
			downloadUrl,
			sha256,
			byteSize,
			ed25519Sig,
			minMacos,
			active,
			channel,
		)
		.run();

	const release: ReleaseRow = {
		version,
		build,
		tag,
		published_at: publishedAt,
		notes,
		download_url: downloadUrl,
		sha256,
		byte_size: byteSize,
		ed25519_sig: ed25519Sig,
		min_macos: minMacos,
		active,
		channel,
	};

	return jsonResponse({ release }, 201, { "Cache-Control": "no-store" });
}

async function handleDeleteRelease(
	db: D1Database,
	version: string,
): Promise<Response> {
	if (!VERSION_RE.test(version)) {
		return errorResponse("Invalid version", 400);
	}
	const result = await db
		.prepare("DELETE FROM releases WHERE version = ?")
		.bind(version)
		.run();

	if ((result.meta.changes ?? 0) === 0) {
		return errorResponse("Release not found", 404);
	}
	return jsonResponse({ ok: true, version }, 200, { "Cache-Control": "no-store" });
}

export async function handleAdminApi(
	request: Request,
	env: Env,
	url: URL,
): Promise<Response> {
	const path = url.pathname;
	const method = request.method;

	if (path === "/v1/admin/login" && method === "POST") {
		return handleLogin(request, env, url);
	}
	if (path === "/v1/admin/logout" && method === "POST") {
		return handleLogout(url);
	}

	const authorized = await isAuthenticatedAdmin(request, env.ADMIN_TOKEN);
	if (!authorized) {
		return errorResponse("Unauthorized", 401);
	}

	if (path === "/v1/admin/stats" && method === "GET") {
		return handleGetStats(env.DB);
	}

	if (path === "/v1/admin/announcements") {
		if (method === "GET") {
			return handleListAnnouncements(env.DB);
		}
		if (method === "POST") {
			return handleCreateAnnouncement(request, env.DB);
		}
		return errorResponse("Method not allowed", 405);
	}

	if (path.startsWith("/v1/admin/announcements/")) {
		const rawId = path.slice("/v1/admin/announcements/".length);
		let id: string;
		try {
			id = decodeURIComponent(rawId);
		} catch {
			return errorResponse("Invalid announcement id", 400);
		}
		if (method === "PATCH") {
			return handlePatchAnnouncement(request, env.DB, id);
		}
		if (method === "DELETE") {
			return handleDeleteAnnouncement(env.DB, id);
		}
		return errorResponse("Method not allowed", 405);
	}

	if (path === "/v1/admin/releases") {
		if (method === "GET") {
			return handleListReleases(env.DB);
		}
		if (method === "POST") {
			return handleUpsertRelease(request, env.DB);
		}
		return errorResponse("Method not allowed", 405);
	}

	if (path.startsWith("/v1/admin/releases/")) {
		const rawVersion = path.slice("/v1/admin/releases/".length);
		let version: string;
		try {
			version = decodeURIComponent(rawVersion);
		} catch {
			return errorResponse("Invalid version", 400);
		}
		if (method === "DELETE") {
			return handleDeleteRelease(env.DB, version);
		}
		return errorResponse("Method not allowed", 405);
	}

	return errorResponse("Not found", 404);
}
