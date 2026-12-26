import {
	isHttpsUrl,
	isRecord,
	isValidBase64,
	jsonResponse,
	normalizeTimestamp,
	readBoundedText,
	toManifestAnnouncement,
	toManifestRelease,
	type AnnouncementRow,
	type ManifestRelease,
	type ReleaseChannel,
	type ReleaseRow,
} from "./types.ts";

const GITHUB_FETCH_MAX_BYTES = 128 * 1024;
const RELEASE_META_ASSET_NAME = "POTags-release-meta.json";
const SHA256_RE = /^[0-9a-f]{64}$/i;
const MANIFEST_CACHE_CONTROL = "public, max-age=120, s-maxage=300";

interface GitHubAsset {
	name: string;
	browser_download_url: string;
	size: number;
}

function parseGitHubAssets(raw: unknown): GitHubAsset[] {
	if (!Array.isArray(raw)) {
		return [];
	}
	const assets: GitHubAsset[] = [];
	for (const item of raw) {
		if (
			isRecord(item) &&
			typeof item.name === "string" &&
			typeof item.browser_download_url === "string" &&
			isHttpsUrl(item.browser_download_url)
		) {
			const size = typeof item.size === "number" && Number.isFinite(item.size) ? item.size : 0;
			assets.push({
				name: item.name,
				browser_download_url: item.browser_download_url,
				size,
			});
		}
	}
	return assets;
}

export function parseReleaseMetaJson(
	raw: unknown,
	fallbackTag: string,
	fallbackPublishedAt: string,
	fallbackNotes: string,
	fallbackChannel: ReleaseChannel,
): ManifestRelease | null {
	if (!isRecord(raw)) {
		return null;
	}
	const version = typeof raw.version === "string" ? raw.version.trim() : "";
	const downloadUrl =
		typeof raw.download_url === "string" ? raw.download_url.trim() : "";
	const sha256 = typeof raw.sha256 === "string" ? raw.sha256.trim().toLowerCase() : "";
	const ed25519Sig =
		typeof raw.ed25519_sig === "string" ? raw.ed25519_sig.trim() : "";
	if (
		!version ||
		!isHttpsUrl(downloadUrl) ||
		!SHA256_RE.test(sha256) ||
		!isValidBase64(ed25519Sig)
	) {
		return null;
	}
	const tag =
		typeof raw.tag === "string" && raw.tag.trim().length > 0
			? raw.tag.trim()
			: fallbackTag || `v${version}`;
	const build =
		typeof raw.build === "string" && raw.build.trim().length > 0
			? raw.build.trim()
			: version;
	const rawPublishedAt =
		typeof raw.published_at === "string" && raw.published_at.trim().length > 0
			? raw.published_at.trim()
			: fallbackPublishedAt;
	const publishedAt =
		normalizeTimestamp(rawPublishedAt) ??
		normalizeTimestamp(fallbackPublishedAt) ??
		new Date().toISOString();
	const notes =
		typeof raw.notes === "string" && raw.notes.length > 0
			? raw.notes
			: fallbackNotes;
	const byteSize =
		typeof raw.byte_size === "number" &&
		Number.isInteger(raw.byte_size) &&
		raw.byte_size >= 0
			? raw.byte_size
			: 0;
	const minMacos =
		typeof raw.min_macos === "string" && raw.min_macos.trim().length > 0
			? raw.min_macos.trim()
			: "15.0";
	const channel: ReleaseChannel =
		raw.channel === "beta" || raw.channel === "stable" ? raw.channel : fallbackChannel;

	return {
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
		channel,
	};
}

async function fetchBoundedJson(
	url: string,
	accept: string,
): Promise<{ status: number; data: unknown } | null> {
	let response: Response;
	try {
		response = await fetch(url, {
			headers: {
				"User-Agent": "potags-cloud/1.0",
				Accept: accept,
			},
			cf: {
				cacheTtl: 300,
				cacheEverything: true,
			},
		});
	} catch (error) {
		console.error(
			JSON.stringify({
				message: "github fetch failed",
				url,
				error: error instanceof Error ? error.message : String(error),
			}),
		);
		return null;
	}

	if (response.status === 404) {
		return { status: 404, data: null };
	}
	if (!response.ok) {
		console.error(
			JSON.stringify({
				message: "github unexpected status",
				url,
				status: response.status,
			}),
		);
		return null;
	}

	try {
		const text = await readBoundedText(response.body, GITHUB_FETCH_MAX_BYTES);
		return { status: response.status, data: JSON.parse(text) as unknown };
	} catch (error) {
		console.error(
			JSON.stringify({
				message: "github response parse failed",
				url,
				error: error instanceof Error ? error.message : String(error),
			}),
		);
		return null;
	}
}

export async function buildManifestReleaseFromGitHub(
	gh: Record<string, unknown>,
	fallbackChannel: ReleaseChannel,
	fetchJson: typeof fetchBoundedJson = fetchBoundedJson,
): Promise<ManifestRelease | null> {
	const tagName = typeof gh.tag_name === "string" ? gh.tag_name.trim() : "";
	const publishedAt =
		typeof gh.published_at === "string" && gh.published_at.trim().length > 0
			? gh.published_at.trim()
			: new Date().toISOString();
	const notes = typeof gh.body === "string" ? gh.body : "";
	const assets = parseGitHubAssets(gh.assets);

	const metaAsset = assets.find((asset) => asset.name === RELEASE_META_ASSET_NAME);
	if (!metaAsset) {
		return null;
	}
	const metaResult = await fetchJson(
		metaAsset.browser_download_url,
		"application/json",
	);
	if (!metaResult || metaResult.status !== 200) {
		return null;
	}
	return parseReleaseMetaJson(
		metaResult.data,
		tagName,
		publishedAt,
		notes,
		fallbackChannel,
	);
}

async function fetchLatestGitHubRelease(
	githubRepo: string,
	channel: ReleaseChannel,
): Promise<ManifestRelease | null> {
	if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(githubRepo)) {
		return null;
	}

	if (channel === "beta") {
		const listResult = await fetchBoundedJson(
			`https://api.github.com/repos/${githubRepo}/releases?per_page=5`,
			"application/vnd.github+json",
		);
		if (!listResult || listResult.status === 404 || !Array.isArray(listResult.data)) {
			return null;
		}
		for (const item of listResult.data) {
			if (!isRecord(item) || item.draft === true) {
				continue;
			}
			const itemChannel: ReleaseChannel = item.prerelease === true ? "beta" : "stable";
			const parsed = await buildManifestReleaseFromGitHub(item, itemChannel);
			if (parsed) {
				return parsed;
			}
		}
		return null;
	}

	const releaseResult = await fetchBoundedJson(
		`https://api.github.com/repos/${githubRepo}/releases/latest`,
		"application/vnd.github+json",
	);
	if (!releaseResult || releaseResult.status === 404 || !isRecord(releaseResult.data)) {
		return null;
	}
	if (releaseResult.data.draft === true || releaseResult.data.prerelease === true) {
		return null;
	}
	return buildManifestReleaseFromGitHub(releaseResult.data, "stable");
}

export function manifestCacheKeyUrl(
	origin: string,
	channel: ReleaseChannel,
): string {
	return `${origin}/v1/manifest.json?channel=${channel}`;
}

function getDefaultEdgeCache(): Cache | null {
	if (typeof caches === "undefined" || !caches?.default) {
		return null;
	}
	return caches.default;
}

export async function purgeManifestCache(
	origin: string,
	ctx?: Pick<ExecutionContext, "waitUntil">,
): Promise<void> {
	const cache = getDefaultEdgeCache();
	if (!cache) {
		return;
	}
	const purgeTask = Promise.all([
		cache.delete(new Request(manifestCacheKeyUrl(origin, "stable"), { method: "GET" })),
		cache.delete(new Request(manifestCacheKeyUrl(origin, "beta"), { method: "GET" })),
	]).then(() => undefined);

	if (ctx) {
		ctx.waitUntil(purgeTask);
	} else {
		await purgeTask;
	}
}

export async function handleGetManifest(
	env: Pick<Env, "DB" | "GITHUB_REPO" | "RELEASE_PUBLIC_KEY">,
	url: URL,
	ctx?: Pick<ExecutionContext, "waitUntil">,
): Promise<Response> {
	const rawChannel = url.searchParams.get("channel");
	const channel: ReleaseChannel = rawChannel === "beta" ? "beta" : "stable";
	const cache = getDefaultEdgeCache();
	const cacheKey = cache
		? new Request(manifestCacheKeyUrl(url.origin, channel), { method: "GET" })
		: null;

	if (cache && cacheKey) {
		const cached = await cache.match(cacheKey);
		if (cached) {
			return cached;
		}
	}

	const nowIso = new Date().toISOString();

	const releaseQuery =
		channel === "beta"
			? env.DB.prepare(
					`SELECT version, build, tag, published_at, notes,
						download_url, sha256, byte_size, ed25519_sig, min_macos, active, channel
					 FROM releases
					 WHERE active = 1 AND channel IN ('stable', 'beta')
					 ORDER BY published_at DESC
					 LIMIT 1`,
				)
			: env.DB.prepare(
					`SELECT version, build, tag, published_at, notes,
						download_url, sha256, byte_size, ed25519_sig, min_macos, active, channel
					 FROM releases
					 WHERE active = 1 AND channel = 'stable'
					 ORDER BY published_at DESC
					 LIMIT 1`,
				);

	const [announcementsResult, releaseResult] = await Promise.all([
		env.DB.prepare(
			`SELECT id, title, body, severity, min_version, max_version,
				action_label, action_url, dismissible, active, expires_at, created_at
			 FROM announcements
			 WHERE active = 1
				AND (expires_at IS NULL OR expires_at = '' OR expires_at > ?)
			 ORDER BY created_at DESC
			 LIMIT 20`,
		)
			.bind(nowIso)
			.all<AnnouncementRow>(),
		releaseQuery.first<ReleaseRow>(),
	]);

	let latestRelease: ManifestRelease | null = releaseResult
		? toManifestRelease(releaseResult)
		: null;

	if (!latestRelease) {
		latestRelease = await fetchLatestGitHubRelease(env.GITHUB_REPO, channel);
	}

	const announcements = (announcementsResult.results ?? []).map(
		toManifestAnnouncement,
	);

	const response = jsonResponse(
		{
			schema_version: 1,
			generated_at: nowIso,
			release_public_key: env.RELEASE_PUBLIC_KEY,
			latest_release: latestRelease,
			announcements,
		},
		200,
		{ "Cache-Control": MANIFEST_CACHE_CONTROL },
	);

	if (cache && cacheKey) {
		const putTask = cache.put(cacheKey, response.clone());
		if (ctx) {
			ctx.waitUntil(putTask);
		} else {
			await putTask;
		}
	}

	return response;
}
