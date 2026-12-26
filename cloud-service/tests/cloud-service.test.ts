import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { handleAdminApi } from "../src/admin.ts";
import {
	buildManifestReleaseFromGitHub,
	handleGetManifest,
	manifestCacheKeyUrl,
	parseReleaseMetaJson,
} from "../src/manifest.ts";
import { BoundedTokenBucketLimiter } from "../src/security.ts";
import { handlePostTelemetry } from "../src/telemetry.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT_DIR = path.resolve(__dirname, "..");
const MIGRATIONS_DIR = path.join(ROOT_DIR, "migrations");
const SRC_DIR = path.join(ROOT_DIR, "src");

function loadMigrationsSql(): string {
	const files = readdirSync(MIGRATIONS_DIR)
		.filter((name) => name.endsWith(".sql"))
		.sort();
	return files
		.map((file) => readFileSync(path.join(MIGRATIONS_DIR, file), "utf8"))
		.join("\n;\n");
}

function createSqliteD1Shim(): { db: D1Database; raw: DatabaseSync } {
	const raw = new DatabaseSync(":memory:");
	raw.exec(loadMigrationsSql());

	class StatementShim {
		private readonly sql: string;
		private readonly params: unknown[];

		constructor(sql: string, params: unknown[] = []) {
			this.sql = sql;
			this.params = params;
		}

		bind(...values: unknown[]): D1PreparedStatement {
			return new StatementShim(this.sql, values) as unknown as D1PreparedStatement;
		}

		async first<T = unknown>(colName?: string): Promise<T | null> {
			const stmt = raw.prepare(this.sql);
			const row = stmt.get(...(this.params as never[])) as
				| Record<string, unknown>
				| undefined;
			if (!row) {
				return null;
			}
			if (colName) {
				return (row[colName] as T) ?? null;
			}
			return row as T;
		}

		async all<T = unknown>(): Promise<D1Result<T>> {
			const stmt = raw.prepare(this.sql);
			const rows = stmt.all(...(this.params as never[])) as T[];
			return {
				results: rows,
				success: true,
				meta: {
					duration: 0,
					size_after: 0,
					rows_read: rows.length,
					rows_written: 0,
					last_row_id: 0,
					changed_db: false,
					changes: 0,
				},
			};
		}

		async run<T = unknown>(): Promise<D1Result<T>> {
			const stmt = raw.prepare(this.sql);
			const info = stmt.run(...(this.params as never[]));
			return {
				results: [],
				success: true,
				meta: {
					duration: 0,
					size_after: 0,
					rows_read: 0,
					rows_written: Number(info.changes),
					last_row_id: Number(info.lastInsertRowid),
					changed_db: Number(info.changes) > 0,
					changes: Number(info.changes),
				},
			};
		}

		async raw<T = unknown[]>(): Promise<T[]> {
			throw new Error("raw() not implemented in shim");
		}
	}

	const db = {
		prepare(sql: string) {
			return new StatementShim(sql) as unknown as D1PreparedStatement;
		},
		async batch<T = unknown>(
			statements: D1PreparedStatement[],
		): Promise<D1Result<T>[]> {
			raw.exec("BEGIN");
			try {
				const results: D1Result<T>[] = [];
				for (const stmt of statements) {
					results.push(await stmt.run<T>());
				}
				raw.exec("COMMIT");
				return results;
			} catch (error) {
				raw.exec("ROLLBACK");
				throw error;
			}
		},
		async exec(sql: string): Promise<D1ExecResult> {
			raw.exec(sql);
			return { count: 1, duration: 0 };
		},
		async dump(): Promise<ArrayBuffer> {
			return new ArrayBuffer(0);
		},
	} as unknown as D1Database;

	return { db, raw };
}

function makeTelemetryBody(overrides: Record<string, unknown> = {}) {
	return {
		install_id: "11111111-2222-4333-8444-555555555555",
		app_version: "2.1.0",
		os_version: "15.2",
		arch: "arm64",
		chip_tier: "M3 Max",
		ram_gb: 64,
		library_bucket: "10k-50k",
		event_type: "heartbeat",
		channel: "stable",
		total_assets: 12000,
		pipelines: {
			ocr_done: 500,
			ocr_failed: 2,
			siglip_done: 11000,
			siglip_failed: 1,
			face_done: 3000,
			face_failed: 0,
			video_done: 150,
			video_failed: 1,
			thumb_done: 12000,
			thumb_failed: 0,
		},
		coreml_circuit_trips: 1,
		error_codes: { coreml_timeout: 2 },
		feature_counts: { semantic_search: 42 },
		...overrides,
	};
}

test("parseReleaseMetaJson enforces strict sha256 and Base64 ed25519_sig", () => {
	const validSig = Buffer.from(new Uint8Array(64).fill(7)).toString("base64");
	const validSha = "a".repeat(64);

	const valid = parseReleaseMetaJson(
		{
			version: "2.1.0",
			download_url: "https://github.com/ZHUOLIN0928/POTags/releases/download/v2.1.0/POTags.zip",
			sha256: validSha.toUpperCase(),
			ed25519_sig: validSig,
			byte_size: 123456,
			channel: "stable",
		},
		"v2.1.0",
		"2026-12-20T00:00:00.000Z",
		"Release notes",
		"stable",
	);
	assert.ok(valid);
	assert.equal(valid.sha256, validSha);
	assert.equal(valid.ed25519_sig, validSig);

	const invalidSha = parseReleaseMetaJson(
		{
			version: "2.1.0",
			download_url: "https://example.com/app.zip",
			sha256: "short-hash",
			ed25519_sig: validSig,
		},
		"v2.1.0",
		"2026-12-20T00:00:00.000Z",
		"",
		"stable",
	);
	assert.equal(invalidSha, null);

	const invalidSig = parseReleaseMetaJson(
		{
			version: "2.1.0",
			download_url: "https://example.com/app.zip",
			sha256: validSha,
			ed25519_sig: "not-valid-base64!!!",
		},
		"v2.1.0",
		"2026-12-20T00:00:00.000Z",
		"",
		"stable",
	);
	assert.equal(invalidSig, null);

	const emptySig = parseReleaseMetaJson(
		{
			version: "2.1.0",
			download_url: "https://example.com/app.zip",
			sha256: validSha,
			ed25519_sig: "",
		},
		"v2.1.0",
		"2026-12-20T00:00:00.000Z",
		"",
		"stable",
	);
	assert.equal(emptySig, null);
});

test("buildManifestReleaseFromGitHub never synthesizes unsigned fallback", async () => {
	const missingMeta = await buildManifestReleaseFromGitHub(
		{
			tag_name: "v2.1.0",
			published_at: "2026-12-20T00:00:00Z",
			body: "notes",
			assets: [
				{
					name: "POTags-2.1.0.dmg",
					browser_download_url: "https://github.com/ZHUOLIN0928/POTags/releases/download/v2.1.0/POTags-2.1.0.dmg",
					size: 1024,
				},
			],
		},
		"stable",
	);
	assert.equal(missingMeta, null);

	const unsignedMeta = await buildManifestReleaseFromGitHub(
		{
			tag_name: "v2.1.0",
			published_at: "2026-12-20T00:00:00Z",
			body: "notes",
			assets: [
				{
					name: "POTags-release-meta.json",
					browser_download_url: "https://example.com/POTags-release-meta.json",
					size: 512,
				},
			],
		},
		"stable",
		async () => ({
			status: 200,
			data: {
				version: "2.1.0",
				download_url: "https://example.com/POTags.dmg",
				sha256: "",
				ed25519_sig: "",
			},
		}),
	);
	assert.equal(unsignedMeta, null);

	const validSig = Buffer.from(new Uint8Array(64).fill(9)).toString("base64");
	const signedMeta = await buildManifestReleaseFromGitHub(
		{
			tag_name: "v2.1.0",
			published_at: "2026-12-20T00:00:00Z",
			body: "notes",
			assets: [
				{
					name: "POTags-release-meta.json",
					browser_download_url: "https://example.com/POTags-release-meta.json",
					size: 512,
				},
			],
		},
		"stable",
		async () => ({
			status: 200,
			data: {
				version: "2.1.0",
				download_url: "https://example.com/POTags.dmg",
				sha256: "b".repeat(64),
				ed25519_sig: validSig,
			},
		}),
	);
	assert.ok(signedMeta);
	assert.equal(signedMeta.sha256, "b".repeat(64));
	assert.equal(signedMeta.ed25519_sig, validSig);
});

test("no datetime() SQL wrappers remain in src/", () => {
	const files = readdirSync(SRC_DIR).filter((name) => name.endsWith(".ts"));
	for (const file of files) {
		const content = readFileSync(path.join(SRC_DIR, file), "utf8");
		assert.equal(
			content.includes("datetime("),
			false,
			`Unexpected datetime( found in ${file}`,
		);
	}
});

test("SQLite migrations 0001+0002+0003 apply cleanly and use indexes", () => {
	const { raw } = createSqliteD1Shim();
	const tables = raw
		.prepare(
			"SELECT name FROM sqlite_master WHERE type='table' AND name IN ('telemetry_reports', 'install_snapshots', 'announcements', 'releases')",
		)
		.all() as Array<{ name: string }>;
	assert.equal(tables.length, 4);

	const plan = raw
		.prepare(
			"EXPLAIN QUERY PLAN SELECT version FROM releases WHERE active = 1 AND channel = 'stable' ORDER BY published_at DESC LIMIT 1",
		)
		.all() as Array<{ detail: string }>;
	assert.ok(
		plan.some((row) => row.detail.includes("idx_releases_channel_pub")),
		`Expected idx_releases_channel_pub in query plan: ${JSON.stringify(plan)}`,
	);
});

test("handlePostTelemetry batches snapshot upsert and soft-deduplicates 10m heartbeats", async () => {
	const { db, raw } = createSqliteD1Shim();
	const baseTime = Date.parse("2026-12-26T12:00:00.000Z");

	const req1 = new Request("https://example.test/v1/telemetry", {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			"CF-Connecting-IP": "198.51.100.10",
		},
		body: JSON.stringify(makeTelemetryBody()),
	});
	const res1 = await handlePostTelemetry(req1, { DB: db }, baseTime);
	assert.equal(res1.status, 202);

	// Duplicate heartbeat within 10 minutes should be coalesced without adding a raw row.
	const req2 = new Request("https://example.test/v1/telemetry", {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			"CF-Connecting-IP": "198.51.100.10",
		},
		body: JSON.stringify(makeTelemetryBody()),
	});
	const res2 = await handlePostTelemetry(req2, { DB: db }, baseTime + 5 * 60 * 1000);
	assert.equal(res2.status, 200);
	const body2 = (await res2.json()) as { ok: boolean; deduplicated?: boolean };
	assert.equal(body2.deduplicated, true);

	// Non-heartbeat event within 10 minutes should still be persisted and increment report_count.
	const req3 = new Request("https://example.test/v1/telemetry", {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			"CF-Connecting-IP": "198.51.100.10",
		},
		body: JSON.stringify(makeTelemetryBody({ event_type: "launch", total_assets: 12500 })),
	});
	const res3 = await handlePostTelemetry(req3, { DB: db }, baseTime + 6 * 60 * 1000);
	assert.equal(res3.status, 202);

	// Heartbeat more than 10 minutes after last_seen_at (12:06) should be accepted.
	const req4 = new Request("https://example.test/v1/telemetry", {
		method: "POST",
		headers: {
			"Content-Type": "application/json",
			"CF-Connecting-IP": "198.51.100.10",
		},
		body: JSON.stringify(makeTelemetryBody({ total_assets: 13000 })),
	});
	const res4 = await handlePostTelemetry(req4, { DB: db }, baseTime + 17 * 60 * 1000);
	assert.equal(res4.status, 202);

	const reportCount = raw
		.prepare("SELECT COUNT(*) AS cnt FROM telemetry_reports")
		.get() as { cnt: number };
	assert.equal(reportCount.cnt, 3);

	const snapshot = raw
		.prepare("SELECT total_assets, report_count, first_seen_at, last_seen_at FROM install_snapshots")
		.get() as {
		total_assets: number;
		report_count: number;
		first_seen_at: string;
		last_seen_at: string;
	};
	assert.equal(snapshot.total_assets, 13000);
	assert.equal(snapshot.report_count, 3);
	assert.equal(snapshot.first_seen_at, "2026-12-26T12:00:00.000Z");
	assert.equal(snapshot.last_seen_at, "2026-12-26T12:17:00.000Z");
});

test("handleGetStats uses install_snapshots and falls back gracefully to single-CTE before backfill", async () => {
	const { db, raw } = createSqliteD1Shim();
	const nowIso = new Date().toISOString();

	// Pre-backfill: insert directly into telemetry_reports while install_snapshots is empty.
	raw
		.prepare(
			`INSERT INTO telemetry_reports (
				received_at, install_id, app_version, os_version, arch, chip_tier, ram_gb,
				library_bucket, event_type, channel, total_assets, ocr_done, ocr_failed,
				error_codes_json, feature_counts_json
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		)
		.run(
			nowIso,
			"install-fallback-1",
			"2.0.0",
			"15.1",
			"arm64",
			"M2 Pro",
			32,
			"1k-10k",
			"heartbeat",
			"beta",
			500,
			400,
			5,
			'{"disk_full":1}',
			'{"map_view":3}',
		);

	const env = {
		DB: db,
		ADMIN_TOKEN: "secret-admin-token",
		GITHUB_REPO: "ZHUOLIN0928/POTags",
		RELEASE_PUBLIC_KEY: "k7+GdKmIGH+zdrtwY2r8XlzqPEiJ293q4lJCU38inbY=",
	} as unknown as Env;

	const fallbackStatsRes = await handleAdminApi(
		new Request("https://example.test/v1/admin/stats", {
			headers: { Authorization: "Bearer secret-admin-token" },
		}),
		env,
		new URL("https://example.test/v1/admin/stats"),
	);
	assert.equal(fallbackStatsRes.status, 200);
	const fallbackStats = (await fallbackStatsRes.json()) as {
		kpis: { total_installs: number; total_assets: number; unique_24h: number };
		channel_breakdown: { stable: number; beta: number };
		top_errors: Array<{ code: string; count: number }>;
		feature_counts: Array<{ key: string; count: number }>;
	};
	assert.equal(fallbackStats.kpis.total_installs, 1);
	assert.equal(fallbackStats.kpis.total_assets, 500);
	assert.equal(fallbackStats.kpis.unique_24h, 1);
	assert.equal(fallbackStats.channel_breakdown.beta, 1);
	assert.equal(fallbackStats.top_errors[0]?.code, "disk_full");
	assert.equal(fallbackStats.feature_counts[0]?.key, "map_view");

	// Now populate install_snapshots via telemetry ingestion and verify snapshot path.
	await handlePostTelemetry(
		new Request("https://example.test/v1/telemetry", {
			method: "POST",
			headers: {
				"Content-Type": "application/json",
				"CF-Connecting-IP": "198.51.100.20",
			},
			body: JSON.stringify(
				makeTelemetryBody({
					install_id: "install-snapshot-1",
					total_assets: 2000,
					error_codes: { ocr_timeout: 4 },
					feature_counts: { semantic_search: 10 },
				}),
			),
		}),
		{ DB: db },
	);

	const snapshotStatsRes = await handleAdminApi(
		new Request("https://example.test/v1/admin/stats", {
			headers: { Authorization: "Bearer secret-admin-token" },
		}),
		env,
		new URL("https://example.test/v1/admin/stats"),
	);
	assert.equal(snapshotStatsRes.status, 200);
	const snapshotStats = (await snapshotStatsRes.json()) as typeof fallbackStats;
	assert.equal(snapshotStats.kpis.total_installs, 1);
	assert.equal(snapshotStats.kpis.total_assets, 2000);
	assert.equal(snapshotStats.channel_breakdown.stable, 1);
	assert.equal(snapshotStats.top_errors[0]?.code, "ocr_timeout");
	assert.equal(snapshotStats.feature_counts[0]?.key, "semantic_search");
});

test("rate limiting enforces bounded 2048-key LRU map and returns HTTP 429 + Retry-After", async () => {
	const bounded = new BoundedTokenBucketLimiter(5, 60, 2048);
	for (let i = 0; i < 2500; i++) {
		bounded.consume(`key-${i}`, 1000);
	}
	assert.equal(bounded.size, 2048);

	const { db } = createSqliteD1Shim();
	const env = {
		DB: db,
		ADMIN_TOKEN: "correct-token",
		GITHUB_REPO: "ZHUOLIN0928/POTags",
		RELEASE_PUBLIC_KEY: "k7+GdKmIGH+zdrtwY2r8XlzqPEiJ293q4lJCU38inbY=",
	} as unknown as Env;

	for (let i = 0; i < 5; i++) {
		const res = await handleAdminApi(
			new Request("https://example.test/v1/admin/login", {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					"CF-Connecting-IP": "203.0.113.99",
				},
				body: JSON.stringify({ token: "wrong-token" }),
			}),
			env,
			new URL("https://example.test/v1/admin/login"),
		);
		assert.equal(res.status, 401);
	}

	const blockedLogin = await handleAdminApi(
		new Request("https://example.test/v1/admin/login", {
			method: "POST",
			headers: {
				"Content-Type": "application/json",
				"CF-Connecting-IP": "203.0.113.99",
			},
			body: JSON.stringify({ token: "wrong-token" }),
		}),
		env,
		new URL("https://example.test/v1/admin/login"),
	);
	assert.equal(blockedLogin.status, 429);
	assert.ok(Number(blockedLogin.headers.get("Retry-After")) >= 1);

	// Telemetry binding override returning { success: false } -> HTTP 429 + Retry-After.
	const limitedTelemetry = await handlePostTelemetry(
		new Request("https://example.test/v1/telemetry", {
			method: "POST",
			headers: {
				"Content-Type": "application/json",
				"CF-Connecting-IP": "203.0.113.100",
			},
			body: JSON.stringify(makeTelemetryBody()),
		}),
		{
			DB: db,
			TELEMETRY_LIMITER: {
				async limit() {
					return { success: false };
				},
			},
		},
	);
	assert.equal(limitedTelemetry.status, 429);
	assert.ok(Number(limitedTelemetry.headers.get("Retry-After")) >= 1);
});

test("manifest uses caches.default canonical keys and purges on admin mutations", async () => {
	const { db } = createSqliteD1Shim();
	const cacheStore = new Map<string, Response>();
	const waitUntilPromises: Promise<unknown>[] = [];

	const originalCaches = globalThis.caches;
	Object.defineProperty(globalThis, "caches", {
		configurable: true,
		value: {
			default: {
				async match(req: Request) {
					const hit = cacheStore.get(req.url);
					return hit ? hit.clone() : undefined;
				},
				async put(req: Request, res: Response) {
					cacheStore.set(req.url, res.clone());
				},
				async delete(req: Request) {
					return cacheStore.delete(req.url);
				},
			},
		},
	});

	try {
		const ctx: Pick<ExecutionContext, "waitUntil"> = {
			waitUntil(promise: Promise<unknown>) {
				waitUntilPromises.push(promise);
			},
		};
		const env = {
			DB: db,
			ADMIN_TOKEN: "secret-admin-token",
			GITHUB_REPO: "",
			RELEASE_PUBLIC_KEY: "k7+GdKmIGH+zdrtwY2r8XlzqPEiJ293q4lJCU38inbY=",
		} as unknown as Env;

		const url1 = new URL("https://example.test/v1/manifest.json?channel=stable&ignored=1");
		const res1 = await handleGetManifest(env, url1, ctx);
		await Promise.all(waitUntilPromises.splice(0));
		assert.equal(res1.status, 200);
		assert.equal(res1.headers.get("Cache-Control"), "public, max-age=120, s-maxage=300");

		const canonicalStable = manifestCacheKeyUrl("https://example.test", "stable");
		const canonicalBeta = manifestCacheKeyUrl("https://example.test", "beta");
		assert.equal(cacheStore.has(canonicalStable), true);

		// Second request without query param hits canonical cache entry.
		const res2 = await handleGetManifest(
			env,
			new URL("https://example.test/v1/manifest.json"),
			ctx,
		);
		assert.equal(res2.status, 200);
		const body1 = (await res1.json()) as { generated_at: string };
		const body2 = (await res2.json()) as { generated_at: string };
		assert.equal(body1.generated_at, body2.generated_at);

		// Populate beta cache too.
		await handleGetManifest(
			env,
			new URL("https://example.test/v1/manifest.json?channel=beta"),
			ctx,
		);
		await Promise.all(waitUntilPromises.splice(0));
		assert.equal(cacheStore.has(canonicalBeta), true);

		// Admin announcement creation purges both stable & beta cache keys.
		const createRes = await handleAdminApi(
			new Request("https://example.test/v1/admin/announcements", {
				method: "POST",
				headers: {
					"Content-Type": "application/json",
					Authorization: "Bearer secret-admin-token",
				},
				body: JSON.stringify({ title: "Notice", body: "Updated!" }),
			}),
			env,
			new URL("https://example.test/v1/admin/announcements"),
			ctx,
		);
		await Promise.all(waitUntilPromises.splice(0));
		assert.equal(createRes.status, 201);
		assert.equal(cacheStore.has(canonicalStable), false);
		assert.equal(cacheStore.has(canonicalBeta), false);
	} finally {
		Object.defineProperty(globalThis, "caches", {
			configurable: true,
			value: originalCaches,
		});
	}
});
