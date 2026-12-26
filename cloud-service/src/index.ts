import { handleAdminApi } from "./admin.ts";
import { renderDashboardResponse } from "./dashboardHtml.ts";
import { handleGetManifest } from "./manifest.ts";
import { isAuthenticatedAdmin } from "./security.ts";
import { handlePostTelemetry } from "./telemetry.ts";
import { errorResponse, jsonResponse } from "./types.ts";

export default {
	async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
		const url = new URL(request.url);
		const path = url.pathname;
		const method = request.method;

		try {
			if (path === "/health" && method === "GET") {
				return jsonResponse(
					{
						ok: true,
						service: "potags-cloud",
						release_public_key: env.RELEASE_PUBLIC_KEY,
					},
					200,
					{ "Cache-Control": "no-store" },
				);
			}

			if (path === "/v1/telemetry" && method === "POST") {
				return await handlePostTelemetry(request, env);
			}

			if (path === "/v1/manifest.json" && method === "GET") {
				return await handleGetManifest(env, url, ctx);
			}

			if (path.startsWith("/v1/admin/")) {
				return await handleAdminApi(request, env, url, ctx);
			}

			if ((path === "/" || path === "/admin") && method === "GET") {
				const authenticated = await isAuthenticatedAdmin(request, env.ADMIN_TOKEN);
				return renderDashboardResponse(authenticated);
			}

			return errorResponse("Not found", 404);
		} catch (error) {
			const message = error instanceof Error ? error.message : String(error);
			console.error(
				JSON.stringify({
					message: "unhandled worker error",
					method,
					path,
					error: message,
				}),
			);
			return errorResponse("Internal server error", 500);
		}
	},
} satisfies ExportedHandler<Env>;
