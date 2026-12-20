import { bindings, defineConfig } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

export default defineConfig({
	worker: {
		name: "potags-cloud",
		compatibilityDate: "2026-12-20",
		entrypoint,
		observability: {
			enabled: true,
			logs: {
				enabled: true,
				headSamplingRate: 1,
			},
			traces: {
				enabled: true,
				headSamplingRate: 0.1,
			},
		},
		env: {
			DB: bindings.d1({
				id: "c9569fbc-2e14-48de-ae5e-57b42da26565",
				name: "potags-cloud-db",
			}),
			ADMIN_TOKEN: bindings.secret(),
			GITHUB_REPO: bindings.text("ZHUOLIN0928/POTags"),
			RELEASE_PUBLIC_KEY: bindings.text(
				"k7+GdKmIGH+zdrtwY2r8XlzqPEiJ293q4lJCU38inbY=",
			),
		},
	},
});
