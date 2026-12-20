import { createCspNonce } from "./security.ts";

function buildSecurityHeaders(nonce: string): Record<string, string> {
	return {
		"Content-Type": "text/html; charset=utf-8",
		"Cache-Control": "no-store",
		"X-Content-Type-Options": "nosniff",
		"X-Frame-Options": "DENY",
		"Referrer-Policy": "same-origin",
		"Content-Security-Policy": [
			"default-src 'self'",
			`script-src 'nonce-${nonce}'`,
			"style-src 'unsafe-inline'",
			"img-src 'self' data:",
			"connect-src 'self'",
			"frame-ancestors 'none'",
			"base-uri 'self'",
			"form-action 'self'",
		].join("; "),
	};
}

export function renderDashboardResponse(authenticated: boolean): Response {
	const nonce = createCspNonce();
	const initialState = authenticated ? "true" : "false";

	const html = `<!doctype html>
<html lang="zh-CN" data-theme="light">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
<meta name="color-scheme" content="light dark" />
<title>POTags Cloud</title>
<script nonce="${nonce}">
(function(){
  try {
    var saved = localStorage.getItem("potags-theme");
    var prefersDark = window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
    var theme = (saved === "dark" || saved === "light") ? saved : (prefersDark ? "dark" : "light");
    document.documentElement.setAttribute("data-theme", theme);
  } catch (_) {}
})();
</script>
<style>
:root {
  --bg: #ffffff;
  --surface: #f5f5f7;
  --surface-hover: #ececef;
  --surface-elevated: #ffffff;
  --ink: #1d1d1f;
  --ink-secondary: #6e6e73;
  --ink-muted: #86868b;
  --hairline: rgba(0, 0, 0, 0.06);
  --hairline-strong: rgba(0, 0, 0, 0.12);
  --pill-bg: #1d1d1f;
  --pill-ink: #ffffff;
  --pill-secondary-bg: rgba(0, 0, 0, 0.05);
  --pill-secondary-hover: rgba(0, 0, 0, 0.09);
  --track: rgba(0, 0, 0, 0.06);
  --fill: #1d1d1f;
  --bar-bg: rgba(255, 255, 255, 0.78);
  --warn: #9a6700;
  --warn-bg: rgba(154, 103, 0, 0.09);
  --crit: #b3261e;
  --crit-bg: rgba(179, 38, 30, 0.09);
  --ok: #1d6f42;
  --ok-bg: rgba(29, 111, 66, 0.09);
  --focus: rgba(0, 113, 227, 0.35);
  --ease: cubic-bezier(0.23, 1, 0.32, 1);
}

html[data-theme="dark"] {
  --bg: #000000;
  --surface: #151517;
  --surface-hover: #1e1e21;
  --surface-elevated: #151517;
  --ink: #f5f5f7;
  --ink-secondary: #98989d;
  --ink-muted: #6e6e73;
  --hairline: rgba(255, 255, 255, 0.08);
  --hairline-strong: rgba(255, 255, 255, 0.14);
  --pill-bg: #f5f5f7;
  --pill-ink: #000000;
  --pill-secondary-bg: rgba(255, 255, 255, 0.08);
  --pill-secondary-hover: rgba(255, 255, 255, 0.14);
  --track: rgba(255, 255, 255, 0.1);
  --fill: #f5f5f7;
  --bar-bg: rgba(0, 0, 0, 0.72);
  --warn: #e0b25c;
  --warn-bg: rgba(224, 178, 92, 0.12);
  --crit: #f28b82;
  --crit-bg: rgba(242, 139, 130, 0.12);
  --ok: #7dc99a;
  --ok-bg: rgba(125, 201, 154, 0.12);
  --focus: rgba(255, 255, 255, 0.28);
}

*, *::before, *::after {
  box-sizing: border-box;
}

html, body {
  margin: 0;
  padding: 0;
  background: var(--bg);
  color: var(--ink);
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro Display", "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", Arial, sans-serif;
  -webkit-font-smoothing: antialiased;
  -moz-osx-font-smoothing: grayscale;
  line-height: 1.55;
  min-height: 100vh;
}

.mono {
  font-family: "SF Mono", ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
}

.num {
  font-variant-numeric: tabular-nums;
}

button, input, textarea, select {
  font: inherit;
  color: inherit;
}

button:focus-visible, input:focus-visible, textarea:focus-visible, select:focus-visible, a:focus-visible {
  outline: 2px solid var(--focus);
  outline-offset: 2px;
}

/* Progressive edge-blurred sticky topbar */
.topbar {
  position: sticky;
  top: 0;
  z-index: 40;
  padding: max(12px, env(safe-area-inset-top)) 24px 12px;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
}

.topbar::before {
  content: "";
  position: fixed;
  top: 0;
  left: 0;
  right: 0;
  height: 76px;
  pointer-events: none;
  z-index: -1;
  background: linear-gradient(to bottom, var(--bar-bg) 0%, transparent 100%);
  backdrop-filter: blur(18px) saturate(140%);
  -webkit-backdrop-filter: blur(18px) saturate(140%);
  mask-image: linear-gradient(to bottom, black 55%, transparent 100%);
  -webkit-mask-image: linear-gradient(to bottom, black 55%, transparent 100%);
}

.topbar-inner {
  width: 100%;
  max-width: 1040px;
  margin: 0 auto;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
}

.brand {
  display: flex;
  align-items: center;
  gap: 10px;
  min-width: 0;
}

.brand-mark {
  width: 28px;
  height: 28px;
  border-radius: 8px;
  background: var(--pill-bg);
  color: var(--pill-ink);
  display: grid;
  place-items: center;
  flex-shrink: 0;
}

.brand-title {
  font-size: 15px;
  font-weight: 600;
  letter-spacing: -0.02em;
  white-space: nowrap;
}

.brand-sub {
  font-size: 12px;
  color: var(--ink-muted);
  white-space: nowrap;
}

.topbar-actions {
  display: flex;
  align-items: center;
  gap: 8px;
}

.btn {
  appearance: none;
  border: none;
  border-radius: 999px;
  padding: 7px 14px;
  font-size: 13px;
  font-weight: 500;
  line-height: 1.2;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  cursor: pointer;
  transition: background-color 180ms var(--ease), transform 140ms var(--ease), opacity 180ms var(--ease);
  white-space: nowrap;
}

.btn:active {
  transform: scale(0.97);
}

.btn:disabled {
  opacity: 0.45;
  cursor: not-allowed;
  transform: none;
}

.btn-primary {
  background: var(--pill-bg);
  color: var(--pill-ink);
}

.btn-primary:hover:not(:disabled) {
  opacity: 0.88;
}

.btn-secondary {
  background: var(--pill-secondary-bg);
  color: var(--ink);
}

.btn-secondary:hover:not(:disabled) {
  background: var(--pill-secondary-hover);
}

.btn-danger {
  background: var(--crit-bg);
  color: var(--crit);
}

.btn-danger:hover:not(:disabled) {
  opacity: 0.82;
}

.btn-icon {
  width: 32px;
  height: 32px;
  padding: 0;
}

.btn-sm {
  padding: 5px 11px;
  font-size: 12px;
}

/* Sign-in view */
.auth-shell {
  min-height: calc(100vh - 68px);
  display: flex;
  align-items: center;
  justify-content: center;
  padding: 32px 20px 80px;
}

.auth-card {
  width: 100%;
  max-width: 368px;
  background: var(--surface);
  border-radius: 22px;
  padding: 32px 28px;
  border: 1px solid var(--hairline);
}

.auth-head {
  display: flex;
  flex-direction: column;
  align-items: center;
  text-align: center;
  gap: 10px;
  margin-bottom: 24px;
}

.auth-mark {
  width: 44px;
  height: 44px;
  border-radius: 12px;
  background: var(--pill-bg);
  color: var(--pill-ink);
  display: grid;
  place-items: center;
}

.auth-title {
  margin: 0;
  font-size: 24px;
  font-weight: 600;
  letter-spacing: -0.03em;
}

.auth-desc {
  margin: 0;
  font-size: 13px;
  color: var(--ink-secondary);
}

.field {
  display: flex;
  flex-direction: column;
  gap: 6px;
  margin-bottom: 14px;
}

.field-label {
  font-size: 12px;
  font-weight: 500;
  color: var(--ink-secondary);
}

.input, .textarea, .select {
  width: 100%;
  border: 1px solid var(--hairline-strong);
  background: var(--bg);
  color: var(--ink);
  border-radius: 12px;
  padding: 10px 12px;
  font-size: 14px;
  transition: border-color 160ms var(--ease), background-color 160ms var(--ease);
}

.textarea {
  resize: vertical;
  min-height: 88px;
  line-height: 1.5;
}

.input:hover, .textarea:hover, .select:hover {
  border-color: var(--ink-muted);
}

.auth-submit {
  width: 100%;
  padding: 11px 16px;
  font-size: 14px;
  margin-top: 6px;
}

.notice-inline {
  margin-top: 12px;
  font-size: 12px;
  line-height: 1.45;
  padding: 9px 12px;
  border-radius: 10px;
}

.notice-error {
  background: var(--crit-bg);
  color: var(--crit);
}

.notice-ok {
  background: var(--ok-bg);
  color: var(--ok);
}

/* Main dashboard shell */
.container {
  width: 100%;
  max-width: 1040px;
  margin: 0 auto;
  padding: 18px 24px 88px;
}

.hero-header {
  display: flex;
  align-items: flex-end;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 16px;
  margin-bottom: 24px;
}

.page-title {
  margin: 0;
  font-size: clamp(26px, 3vw, 34px);
  font-weight: 600;
  letter-spacing: -0.035em;
  line-height: 1.15;
}

.page-meta-row {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 8px 12px;
  margin-top: 6px;
}

.page-meta {
  font-size: 12px;
  color: var(--ink-muted);
}

.channel-pill {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 2px 10px;
  border-radius: 999px;
  background: var(--surface);
  border: 1px solid var(--hairline);
  font-size: 11px;
  font-weight: 500;
  color: var(--ink-secondary);
  white-space: nowrap;
}

.channel-dot {
  width: 6px;
  height: 6px;
  border-radius: 999px;
  background: var(--ink-muted);
  flex-shrink: 0;
}

.channel-dot.stable {
  background: var(--ok);
}

.channel-dot.beta {
  background: var(--warn);
}

.channel-sep {
  color: var(--ink-muted);
}

.tabs {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 4px;
  background: var(--surface);
  border-radius: 999px;
  border: 1px solid var(--hairline);
}

.tab-btn {
  appearance: none;
  border: none;
  background: transparent;
  color: var(--ink-secondary);
  font-size: 13px;
  font-weight: 500;
  padding: 7px 14px;
  border-radius: 999px;
  cursor: pointer;
  display: inline-flex;
  align-items: center;
  gap: 6px;
  transition: background-color 180ms var(--ease), color 180ms var(--ease), transform 140ms var(--ease);
}

.tab-btn:hover {
  color: var(--ink);
}

.tab-btn:active {
  transform: scale(0.97);
}

.tab-btn[aria-selected="true"] {
  background: var(--bg);
  color: var(--ink);
  border: 1px solid var(--hairline);
}

html[data-theme="dark"] .tab-btn[aria-selected="true"] {
  background: #232326;
  border-color: transparent;
}

.panel {
  display: none;
}

.panel.active {
  display: block;
}

/* KPI grid */
.kpi-grid {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 12px;
  margin-bottom: 28px;
}

.kpi-card {
  background: var(--surface);
  border-radius: 18px;
  padding: 18px 20px;
  border: 1px solid var(--hairline);
}

.kpi-label {
  font-size: 12px;
  color: var(--ink-secondary);
  margin-bottom: 8px;
}

.kpi-value {
  font-size: clamp(24px, 2.5vw, 30px);
  font-weight: 600;
  letter-spacing: -0.03em;
  line-height: 1.1;
}

.kpi-sub {
  font-size: 11px;
  color: var(--ink-muted);
  margin-top: 6px;
}

/* Sections */
.section {
  margin-bottom: 32px;
}

.section-head {
  display: flex;
  align-items: baseline;
  justify-content: space-between;
  gap: 12px;
  margin-bottom: 12px;
}

.section-title {
  margin: 0;
  font-size: 16px;
  font-weight: 600;
  letter-spacing: -0.02em;
}

.section-note {
  font-size: 12px;
  color: var(--ink-muted);
}

.surface-block {
  background: var(--surface);
  border-radius: 18px;
  border: 1px solid var(--hairline);
  overflow: hidden;
}

.split-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 16px;
  margin-bottom: 32px;
}

/* Spacious separated rows */
.row-list {
  display: flex;
  flex-direction: column;
}

.row-item {
  padding: 14px 20px;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
  border-bottom: 1px solid var(--hairline);
  transition: background-color 150ms var(--ease);
}

.row-item:last-child {
  border-bottom: none;
}

.row-item:hover {
  background: var(--surface-hover);
}

.pipeline-row {
  padding: 14px 20px;
  border-bottom: 1px solid var(--hairline);
  display: grid;
  grid-template-columns: 160px minmax(0, 1fr) 210px;
  align-items: center;
  gap: 16px;
}

.pipeline-row:last-child {
  border-bottom: none;
}

.pipeline-name {
  font-size: 13px;
  font-weight: 500;
}

.bar-track {
  height: 6px;
  border-radius: 999px;
  background: var(--track);
  overflow: hidden;
}

.bar-fill {
  height: 100%;
  border-radius: 999px;
  background: var(--fill);
  transition: width 320ms var(--ease);
}

.bar-fill.has-err {
  background: var(--warn);
}

.bar-fill.high-err {
  background: var(--crit);
}

.pipeline-metrics {
  font-size: 12px;
  color: var(--ink-secondary);
  text-align: right;
  white-space: nowrap;
}

.feature-row {
  padding: 14px 20px;
  border-bottom: 1px solid var(--hairline);
  display: grid;
  grid-template-columns: 220px minmax(0, 1fr) 96px;
  align-items: center;
  gap: 16px;
}

.feature-row:last-child {
  border-bottom: none;
}

.feature-label-group {
  display: flex;
  align-items: baseline;
  gap: 8px;
  min-width: 0;
}

.feature-label {
  font-size: 13px;
  font-weight: 500;
  color: var(--ink);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.feature-key {
  font-size: 11px;
  color: var(--ink-muted);
  white-space: nowrap;
}

.inline-version-cell {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}

/* Badges */
.badge {
  display: inline-flex;
  align-items: center;
  padding: 2px 8px;
  border-radius: 999px;
  font-size: 11px;
  font-weight: 500;
  line-height: 1.5;
  white-space: nowrap;
}

.badge-info {
  background: var(--pill-secondary-bg);
  color: var(--ink-secondary);
}

.badge-warning {
  background: var(--warn-bg);
  color: var(--warn);
}

.badge-critical {
  background: var(--crit-bg);
  color: var(--crit);
}

.badge-ok {
  background: var(--ok-bg);
  color: var(--ok);
}

/* Table */
.table-wrap {
  overflow-x: auto;
}

table {
  width: 100%;
  border-collapse: collapse;
  font-size: 12px;
}

th, td {
  text-align: left;
  padding: 11px 14px;
  border-bottom: 1px solid var(--hairline);
  white-space: nowrap;
}

th {
  color: var(--ink-muted);
  font-weight: 500;
  font-size: 11px;
}

tbody tr:last-child td {
  border-bottom: none;
}

tbody tr:hover {
  background: var(--surface-hover);
}

.td-right {
  text-align: right;
}

/* Forms */
.form-card {
  background: var(--surface);
  border: 1px solid var(--hairline);
  border-radius: 18px;
  padding: 20px;
  margin-bottom: 24px;
}

.form-grid-2 {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 12px;
}

.form-grid-3 {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 12px;
}

.checkbox-row {
  display: flex;
  align-items: center;
  gap: 18px;
  flex-wrap: wrap;
  margin: 4px 0 14px;
  font-size: 13px;
  color: var(--ink-secondary);
}

.checkbox-row label {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  cursor: pointer;
}

.form-actions {
  display: flex;
  align-items: center;
  gap: 10px;
  flex-wrap: wrap;
}

/* Item cards in lists */
.list-item {
  padding: 16px 20px;
  border-bottom: 1px solid var(--hairline);
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 16px;
}

.list-item:last-child {
  border-bottom: none;
}

.list-item-main {
  min-width: 0;
  flex: 1;
}

.list-item-head {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 8px;
  margin-bottom: 4px;
}

.list-item-title {
  font-size: 14px;
  font-weight: 600;
  letter-spacing: -0.01em;
}

.list-item-body {
  font-size: 13px;
  color: var(--ink-secondary);
  margin: 4px 0 8px;
  white-space: pre-wrap;
  word-break: break-word;
}

.list-item-meta {
  font-size: 11px;
  color: var(--ink-muted);
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
}

.list-item-actions {
  display: flex;
  align-items: center;
  gap: 6px;
  flex-shrink: 0;
}

.empty-state {
  padding: 36px 20px;
  text-align: center;
  font-size: 13px;
  color: var(--ink-muted);
}

.hidden {
  display: none !important;
}

@media (max-width: 820px) {
  .kpi-grid {
    grid-template-columns: repeat(2, minmax(0, 1fr));
  }
  .split-grid,
  .form-grid-2,
  .form-grid-3 {
    grid-template-columns: 1fr;
  }
  .pipeline-row,
  .feature-row {
    grid-template-columns: 1fr;
    gap: 8px;
  }
  .pipeline-metrics {
    text-align: left;
  }
  .list-item {
    flex-direction: column;
  }
  .container {
    padding: 12px 16px 64px;
  }
  .topbar {
    padding-left: 16px;
    padding-right: 16px;
  }
  .brand-sub {
    display: none;
  }
}

@media (max-width: 500px) {
  .kpi-grid {
    grid-template-columns: 1fr;
  }
  .tabs {
    width: 100%;
    justify-content: space-between;
  }
  .tab-btn {
    flex: 1;
    justify-content: center;
    padding: 7px 8px;
    font-size: 12px;
  }
}

@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after {
    transition-duration: 0.01ms !important;
    animation-duration: 0.01ms !important;
  }
}
</style>
</head>
<body>
<header class="topbar">
  <div class="topbar-inner">
    <div class="brand">
      <div class="brand-mark" aria-hidden="true">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">
          <path d="M12 3l8 4.5v9L12 21l-8-4.5v-9L12 3z"/>
          <path d="M12 12l8-4.5"/>
          <path d="M12 12v9"/>
          <path d="M12 12L4 7.5"/>
        </svg>
      </div>
      <span class="brand-title">POTags Cloud</span>
      <span class="brand-sub">Telemetry &amp; Releases</span>
    </div>
    <div class="topbar-actions">
      <button id="theme-toggle" class="btn btn-secondary btn-icon" type="button" aria-label="切换明暗外观" title="切换明暗外观">
        <svg id="icon-moon" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/>
        </svg>
        <svg id="icon-sun" class="hidden" width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <circle cx="12" cy="12" r="4"/>
          <path d="M12 2v2m0 16v2M4.93 4.93l1.41 1.41m11.32 11.32l1.41 1.41M2 12h2m16 0h2M4.93 19.07l1.41-1.41m11.32-11.32l1.41-1.41"/>
        </svg>
      </button>
      <button id="refresh-btn" class="btn btn-secondary hidden" type="button">
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <path d="M21 12a9 9 0 1 1-3-6.7L21 8"/>
          <path d="M21 3v5h-5"/>
        </svg>
        <span>刷新</span>
      </button>
      <button id="logout-btn" class="btn btn-secondary hidden" type="button">
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/>
          <path d="M16 17l5-5-5-5"/>
          <path d="M21 12H9"/>
        </svg>
        <span>退出</span>
      </button>
    </div>
  </div>
</header>

<main id="auth-view" class="auth-shell">
  <section class="auth-card" aria-label="管理员登录">
    <div class="auth-head">
      <div class="auth-mark" aria-hidden="true">
        <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <rect x="4" y="11" width="16" height="10" rx="3"/>
          <path d="M8 11V7a4 4 0 0 1 8 0v4"/>
        </svg>
      </div>
      <h1 class="auth-title">POTags Cloud</h1>
      <p class="auth-desc">输入管理员令牌以查看匿名遥测、公告与签名版本</p>
    </div>
    <form id="login-form">
      <div class="field">
        <label class="field-label" for="admin-token-input">管理员令牌</label>
        <input id="admin-token-input" class="input mono" type="password" autocomplete="current-password" placeholder="ADMIN_TOKEN" required />
      </div>
      <button id="login-submit" class="btn btn-primary auth-submit" type="submit">进入控制台</button>
      <div id="login-error" class="notice-inline notice-error hidden" role="alert"></div>
    </form>
  </section>
</main>

<main id="app-view" class="container hidden">
  <div class="hero-header">
    <div>
      <h1 class="page-title">控制台</h1>
      <div class="page-meta-row">
        <div id="last-updated" class="page-meta num">正在同步数据…</div>
        <div id="channel-pill" class="channel-pill num hidden" aria-label="频道分布"></div>
      </div>
    </div>
    <div class="tabs" role="tablist" aria-label="控制台视图">
      <button class="tab-btn" type="button" role="tab" data-tab="overview" aria-selected="true">
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <path d="M3 3v18h18"/>
          <path d="M7 15l4-4 4 3 5-6"/>
        </svg>
        <span>遥测总览</span>
      </button>
      <button class="tab-btn" type="button" role="tab" data-tab="announcements" aria-selected="false">
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <path d="M18 8a6 6 0 0 0-12 0c0 7-3 9-3 9h18s-3-2-3-9"/>
          <path d="M13.73 21a2 2 0 0 1-3.46 0"/>
        </svg>
        <span>公告推送</span>
      </button>
      <button class="tab-btn" type="button" role="tab" data-tab="releases" aria-selected="false">
        <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
          <path d="M21 16V8a2 2 0 0 0-1-1.73l-7-4a2 2 0 0 0-2 0l-7 4A2 2 0 0 0 3 8v8a2 2 0 0 0 1 1.73l7 4a2 2 0 0 0 2 0l7-4A2 2 0 0 0 21 16z"/>
          <path d="M3.27 6.96L12 12.01l8.73-5.05"/>
          <path d="M12 22.08V12"/>
        </svg>
        <span>版本发布</span>
      </button>
    </div>
  </div>

  <!-- Tab 1: Overview & Errors -->
  <section id="panel-overview" class="panel active" role="tabpanel">
    <div class="kpi-grid" id="kpi-grid"></div>

    <div class="section">
      <div class="section-head">
        <h2 class="section-title">管线健康度</h2>
        <span class="section-note">按每个匿名安装的最新上报快照汇总</span>
      </div>
      <div class="surface-block" id="pipelines-list"></div>
    </div>

    <div class="split-grid">
      <div class="section" style="margin-bottom:0">
        <div class="section-head">
          <h2 class="section-title">版本分布</h2>
        </div>
        <div class="surface-block" id="versions-list"></div>
      </div>
      <div class="section" style="margin-bottom:0">
        <div class="section-head">
          <h2 class="section-title">芯片分布</h2>
        </div>
        <div class="surface-block" id="chips-list"></div>
      </div>
    </div>

    <div class="section">
      <div class="section-head">
        <h2 class="section-title">功能使用分布</h2>
        <span class="section-note">近 30 天累计</span>
      </div>
      <div class="surface-block" id="features-list"></div>
    </div>

    <div class="section">
      <div class="section-head">
        <h2 class="section-title">高频错误码（近 30 天）</h2>
        <span class="section-note">Top 20</span>
      </div>
      <div class="surface-block" id="errors-list"></div>
    </div>

    <div class="section">
      <div class="section-head">
        <h2 class="section-title">最近匿名上报</h2>
        <span class="section-note">最新 30 条</span>
      </div>
      <div class="surface-block table-wrap">
        <table>
          <thead>
            <tr>
              <th>时间</th>
              <th>安装 ID</th>
              <th>版本</th>
              <th>系统 / 芯片</th>
              <th class="td-right">内存</th>
              <th>事件</th>
              <th class="td-right">资产</th>
              <th class="td-right">失败数</th>
              <th class="td-right">CoreML 熔断</th>
            </tr>
          </thead>
          <tbody id="recent-reports-body"></tbody>
        </table>
      </div>
    </div>
  </section>

  <!-- Tab 2: Announcements -->
  <section id="panel-announcements" class="panel" role="tabpanel">
    <div class="form-card">
      <div class="section-head">
        <h2 class="section-title" id="ann-form-title">发布新公告</h2>
        <button id="ann-cancel-edit" class="btn btn-secondary btn-sm hidden" type="button">取消编辑</button>
      </div>
      <form id="ann-form">
        <input id="ann-id" type="hidden" />
        <div class="form-grid-3">
          <div class="field">
            <label class="field-label" for="ann-title">标题</label>
            <input id="ann-title" class="input" maxlength="160" placeholder="例如：v2.2 性能优化说明" required />
          </div>
          <div class="field">
            <label class="field-label" for="ann-severity">等级</label>
            <select id="ann-severity" class="select">
              <option value="info">通知（info）</option>
              <option value="warning">提醒（warning）</option>
              <option value="critical">重要（critical）</option>
            </select>
          </div>
          <div class="field">
            <label class="field-label" for="ann-expires">过期时间（可选 ISO）</label>
            <input id="ann-expires" class="input mono" placeholder="2027-01-31T23:59:59Z" />
          </div>
        </div>
        <div class="field">
          <label class="field-label" for="ann-body">正文</label>
          <textarea id="ann-body" class="textarea" maxlength="2000" placeholder="简短清晰的客户端通知内容" required></textarea>
        </div>
        <div class="form-grid-2">
          <div class="field">
            <label class="field-label" for="ann-min-ver">最低适用版本（可选）</label>
            <input id="ann-min-ver" class="input mono" placeholder="2.0.0" />
          </div>
          <div class="field">
            <label class="field-label" for="ann-max-ver">最高适用版本（可选）</label>
            <input id="ann-max-ver" class="input mono" placeholder="2.1.9" />
          </div>
        </div>
        <div class="form-grid-2">
          <div class="field">
            <label class="field-label" for="ann-action-label">按钮文案（可选）</label>
            <input id="ann-action-label" class="input" maxlength="48" placeholder="查看详情" />
          </div>
          <div class="field">
            <label class="field-label" for="ann-action-url">跳转地址（可选 https://）</label>
            <input id="ann-action-url" class="input mono" placeholder="https://github.com/ZHUOLIN0928/POTags/releases" />
          </div>
        </div>
        <div class="checkbox-row">
          <label><input id="ann-dismissible" type="checkbox" checked /> 允许用户关闭</label>
          <label><input id="ann-active" type="checkbox" checked /> 立即生效</label>
        </div>
        <div class="form-actions">
          <button id="ann-submit" class="btn btn-primary" type="submit">发布公告</button>
          <span id="ann-feedback" class="section-note"></span>
        </div>
      </form>
    </div>

    <div class="section">
      <div class="section-head">
        <h2 class="section-title">公告列表</h2>
        <span id="ann-count" class="section-note num">0 条</span>
      </div>
      <div class="surface-block" id="ann-list"></div>
    </div>
  </section>

  <!-- Tab 3: Releases -->
  <section id="panel-releases" class="panel" role="tabpanel">
    <div class="form-card">
      <div class="section-head">
        <h2 class="section-title">发布或导入签名版本</h2>
        <span class="section-note">支持直接粘贴 POTags-release-meta.json 自动填充</span>
      </div>
      <div class="field">
        <label class="field-label" for="rel-meta-paste">快速导入 JSON</label>
        <textarea id="rel-meta-paste" class="textarea mono" placeholder='{"version":"2.2.0","tag":"v2.2.0","download_url":"https://...","sha256":"...","ed25519_sig":"..."}'></textarea>
      </div>
      <div class="form-actions" style="margin-bottom:18px">
        <button id="rel-parse-btn" class="btn btn-secondary btn-sm" type="button">解析并填充表单</button>
        <span id="rel-parse-msg" class="section-note"></span>
      </div>

      <form id="rel-form">
        <div class="form-grid-3">
          <div class="field">
            <label class="field-label" for="rel-version">版本号</label>
            <input id="rel-version" class="input mono" placeholder="2.2.0" required />
          </div>
          <div class="field">
            <label class="field-label" for="rel-build">Build 号</label>
            <input id="rel-build" class="input mono" placeholder="2.2.0" />
          </div>
          <div class="field">
            <label class="field-label" for="rel-tag">Git Tag</label>
            <input id="rel-tag" class="input mono" placeholder="v2.2.0" required />
          </div>
        </div>
        <div class="form-grid-2">
          <div class="field">
            <label class="field-label" for="rel-url">下载地址（https://）</label>
            <input id="rel-url" class="input mono" placeholder="https://github.com/ZHUOLIN0928/POTags/releases/download/v2.2.0/POTags-2.2.0-arm64.zip" required />
          </div>
          <div class="field">
            <label class="field-label" for="rel-macos">最低 macOS</label>
            <input id="rel-macos" class="input mono" value="15.0" />
          </div>
        </div>
        <div class="form-grid-2">
          <div class="field">
            <label class="field-label" for="rel-sha256">SHA-256（64 位十六进制）</label>
            <input id="rel-sha256" class="input mono" placeholder="64 chars hex" required />
          </div>
          <div class="field">
            <label class="field-label" for="rel-size">包大小（字节）</label>
            <input id="rel-size" class="input mono num" type="number" min="0" value="0" />
          </div>
        </div>
        <div class="field">
          <label class="field-label" for="rel-sig">Ed25519 签名（Base64）</label>
          <input id="rel-sig" class="input mono" placeholder="Ed25519 signature" required />
        </div>
        <div class="form-grid-3">
          <div class="field">
            <label class="field-label" for="rel-channel">发布频道</label>
            <select id="rel-channel" class="select">
              <option value="stable">正式版（stable）</option>
              <option value="beta">测试版（beta）</option>
            </select>
          </div>
          <div class="field">
            <label class="field-label" for="rel-published">发布时间（可选 ISO）</label>
            <input id="rel-published" class="input mono" placeholder="留空默认当前 UTC 时间" />
          </div>
          <div class="checkbox-row" style="margin-top:26px">
            <label><input id="rel-active" type="checkbox" checked /> 设为用户可见激活版本</label>
          </div>
        </div>
        <div class="field">
          <label class="field-label" for="rel-notes">发布说明</label>
          <textarea id="rel-notes" class="textarea" placeholder="本版本更新内容"></textarea>
        </div>
        <div class="form-actions">
          <button id="rel-submit" class="btn btn-primary" type="submit">保存并发布版本</button>
          <span id="rel-feedback" class="section-note"></span>
        </div>
      </form>
    </div>

    <div class="section">
      <div class="section-head">
        <h2 class="section-title">版本记录</h2>
        <span id="rel-count" class="section-note num">0 个</span>
      </div>
      <div class="surface-block" id="rel-list"></div>
    </div>
  </section>
</main>

<script nonce="${nonce}">
(function(){
  const INITIAL_AUTH = ${initialState};
  let activeTab = "overview";
  let announcementsCache = [];

  const $ = (id) => document.getElementById(id);

  function syncThemeIcons() {
    const isDark = document.documentElement.getAttribute("data-theme") === "dark";
    $("icon-moon").classList.toggle("hidden", isDark);
    $("icon-sun").classList.toggle("hidden", !isDark);
  }
  syncThemeIcons();

  $("theme-toggle").addEventListener("click", () => {
    const current = document.documentElement.getAttribute("data-theme");
    const next = current === "dark" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", next);
    try { localStorage.setItem("potags-theme", next); } catch (_) {}
    syncThemeIcons();
  });

  function fmtNum(n) {
    return typeof n === "number" ? n.toLocaleString("en-US") : "0";
  }

  function fmtBytes(bytes) {
    if (!bytes || bytes <= 0) return "0 B";
    const units = ["B", "KB", "MB", "GB"];
    let val = bytes;
    let idx = 0;
    while (val >= 1024 && idx < units.length - 1) {
      val /= 1024;
      idx++;
    }
    return val.toFixed(idx === 0 ? 0 : 1) + " " + units[idx];
  }

  function fmtTime(iso) {
    if (!iso) return "—";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    return d.toLocaleString("zh-CN", {
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      hour12: false,
    });
  }

  function el(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text !== undefined && text !== null) node.textContent = String(text);
    return node;
  }

  function clear(node) {
    while (node.firstChild) node.removeChild(node.firstChild);
  }

  function setAuthView(authenticated) {
    $("auth-view").classList.toggle("hidden", authenticated);
    $("app-view").classList.toggle("hidden", !authenticated);
    $("refresh-btn").classList.toggle("hidden", !authenticated);
    $("logout-btn").classList.toggle("hidden", !authenticated);
  }

  async function apiFetch(url, options) {
    const resp = await fetch(url, Object.assign({ credentials: "same-origin" }, options || {}));
    if (resp.status === 401 && url !== "/v1/admin/login") {
      setAuthView(false);
      throw new Error("登录状态已失效，请重新验证");
    }
    const data = await resp.json().catch(() => ({}));
    if (!resp.ok) {
      throw new Error(data.error || ("请求失败 (" + resp.status + ")"));
    }
    return data;
  }

  function switchTab(tab) {
    activeTab = tab;
    document.querySelectorAll(".tab-btn").forEach((btn) => {
      btn.setAttribute("aria-selected", btn.dataset.tab === tab ? "true" : "false");
    });
    $("panel-overview").classList.toggle("active", tab === "overview");
    $("panel-announcements").classList.toggle("active", tab === "announcements");
    $("panel-releases").classList.toggle("active", tab === "releases");
    loadActiveTab();
  }

  document.querySelectorAll(".tab-btn").forEach((btn) => {
    btn.addEventListener("click", () => switchTab(btn.dataset.tab));
  });

  function renderOverview(data) {
    $("last-updated").textContent = "已更新于 " + fmtTime(data.generated_at) +
      (data.kpis.last_report_at ? " · 最近上报 " + fmtTime(data.kpis.last_report_at) : " · 暂无上报记录");

    const channelPill = $("channel-pill");
    clear(channelPill);
    const ch = data.channel_breakdown || { stable: 0, beta: 0 };
    channelPill.appendChild(el("span", "channel-dot stable"));
    channelPill.appendChild(el("span", "", "正式版 " + fmtNum(ch.stable)));
    channelPill.appendChild(el("span", "channel-sep", "·"));
    channelPill.appendChild(el("span", "channel-dot beta"));
    channelPill.appendChild(el("span", "", "测试版 " + fmtNum(ch.beta)));
    channelPill.classList.remove("hidden");

    const kpiGrid = $("kpi-grid");
    clear(kpiGrid);
    const cards = [
      { label: "24 小时活跃安装", value: fmtNum(data.kpis.unique_24h), sub: "匿名 install_id 去重" },
      { label: "7 天活跃安装", value: fmtNum(data.kpis.unique_7d), sub: "滚动 7 日窗口" },
      { label: "30 天活跃安装", value: fmtNum(data.kpis.unique_30d), sub: "累计唯一安装 " + fmtNum(data.kpis.total_installs) },
      { label: "总索引资产", value: fmtNum(data.kpis.total_assets), sub: "按各安装最新快照合计" },
      { label: "累计上报次数", value: fmtNum(data.kpis.total_reports), sub: "D1 telemetry_reports" },
      { label: "CoreML 熔断累计", value: fmtNum(data.kpis.coreml_circuit_trips), sub: "最新快照合计" },
    ];
    for (const c of cards) {
      const card = el("div", "kpi-card");
      card.appendChild(el("div", "kpi-label", c.label));
      card.appendChild(el("div", "kpi-value num", c.value));
      card.appendChild(el("div", "kpi-sub num", c.sub));
      kpiGrid.appendChild(card);
    }

    const pipelinesList = $("pipelines-list");
    clear(pipelinesList);
    for (const p of data.pipelines) {
      const total = p.done + p.failed;
      const successPct = total > 0 ? Math.max(0, Math.min(100, (p.done / total) * 100)) : 0;
      const row = el("div", "pipeline-row");
      row.appendChild(el("div", "pipeline-name", p.label));

      const track = el("div", "bar-track");
      const fill = el("div", "bar-fill");
      if (p.error_rate_pct >= 5) fill.classList.add("high-err");
      else if (p.error_rate_pct > 0) fill.classList.add("has-err");
      fill.style.width = (total > 0 ? Math.max(2, successPct) : 0) + "%";
      track.appendChild(fill);
      row.appendChild(track);

      const metrics = el(
        "div",
        "pipeline-metrics num",
        "完成 " + fmtNum(p.done) + " · 失败 " + fmtNum(p.failed) + " (" + p.error_rate_pct.toFixed(2) + "%)",
      );
      row.appendChild(metrics);
      pipelinesList.appendChild(row);
    }

    renderDistribution($("versions-list"), data.versions, "暂无版本分布数据");
    renderDistribution($("chips-list"), data.chips, "暂无芯片分布数据");

    const featuresList = $("features-list");
    clear(featuresList);
    if (!data.feature_counts || data.feature_counts.length === 0) {
      featuresList.appendChild(el("div", "empty-state", "近 30 天暂无功能使用记录"));
    } else {
      const maxFeature = Math.max(1, ...data.feature_counts.map((x) => x.count));
      for (const item of data.feature_counts) {
        const row = el("div", "feature-row");
        const labelGroup = el("div", "feature-label-group");
        labelGroup.appendChild(el("span", "feature-label", item.label));
        if (item.label !== item.key) {
          labelGroup.appendChild(el("span", "feature-key mono", item.key));
        }
        row.appendChild(labelGroup);

        const track = el("div", "bar-track");
        const fill = el("div", "bar-fill");
        fill.style.width = Math.max(2, Math.round((item.count / maxFeature) * 100)) + "%";
        track.appendChild(fill);
        row.appendChild(track);

        row.appendChild(el("div", "pipeline-metrics num", fmtNum(item.count) + " 次"));
        featuresList.appendChild(row);
      }
    }

    const errorsList = $("errors-list");
    clear(errorsList);
    if (!data.top_errors || data.top_errors.length === 0) {
      errorsList.appendChild(el("div", "empty-state", "近 30 天无上报错误码"));
    } else {
      for (const item of data.top_errors) {
        const row = el("div", "row-item");
        row.appendChild(el("span", "mono", item.code));
        row.appendChild(el("span", "badge badge-warning num", fmtNum(item.count)));
        errorsList.appendChild(row);
      }
    }

    const tbody = $("recent-reports-body");
    clear(tbody);
    if (!data.recent_reports || data.recent_reports.length === 0) {
      const tr = el("tr");
      const td = el("td", "empty-state", "暂无上报记录");
      td.colSpan = 9;
      tr.appendChild(td);
      tbody.appendChild(tr);
    } else {
      for (const r of data.recent_reports) {
        const tr = el("tr");
        const failTotal = r.ocr_failed + r.siglip_failed + r.face_failed + r.video_failed + r.thumb_failed;
        tr.appendChild(el("td", "num", fmtTime(r.received_at)));
        tr.appendChild(el("td", "mono", r.install_id_prefix));
        const verTd = el("td");
        const verWrap = el("span", "inline-version-cell");
        verWrap.appendChild(el("span", "mono", r.app_version));
        if (r.channel === "beta") {
          verWrap.appendChild(el("span", "badge badge-warning", "beta"));
        }
        verTd.appendChild(verWrap);
        tr.appendChild(verTd);
        tr.appendChild(el("td", "", "macOS " + r.os_version + " · " + r.chip_tier));
        tr.appendChild(el("td", "td-right num", r.ram_gb + " GB"));
        tr.appendChild(el("td", "mono", r.event_type));
        tr.appendChild(el("td", "td-right num", fmtNum(r.total_assets)));
        tr.appendChild(el("td", "td-right num", fmtNum(failTotal)));
        tr.appendChild(el("td", "td-right num", fmtNum(r.coreml_circuit_trips)));
        tbody.appendChild(tr);
      }
    }
  }

  function renderDistribution(container, items, emptyText) {
    clear(container);
    if (!items || items.length === 0) {
      container.appendChild(el("div", "empty-state", emptyText));
      return;
    }
    const maxCount = Math.max(1, ...items.map((x) => x.count));
    for (const item of items) {
      const row = el("div", "row-item");
      const left = el("div", "", "");
      left.style.flex = "1";
      left.style.minWidth = "0";
      left.appendChild(el("div", "mono", item.label));
      const track = el("div", "bar-track");
      track.style.marginTop = "6px";
      const fill = el("div", "bar-fill");
      fill.style.width = Math.max(4, Math.round((item.count / maxCount) * 100)) + "%";
      track.appendChild(fill);
      left.appendChild(track);
      row.appendChild(left);
      row.appendChild(el("span", "num", fmtNum(item.count)));
      container.appendChild(row);
    }
  }

  function renderAnnouncements(items) {
    announcementsCache = items;
    $("ann-count").textContent = items.length + " 条";
    const list = $("ann-list");
    clear(list);
    if (items.length === 0) {
      list.appendChild(el("div", "empty-state", "暂无公告"));
      return;
    }
    for (const a of items) {
      const row = el("div", "list-item");
      const main = el("div", "list-item-main");
      const head = el("div", "list-item-head");
      head.appendChild(el("span", "list-item-title", a.title));
      const sevClass = a.severity === "critical" ? "badge-critical" : (a.severity === "warning" ? "badge-warning" : "badge-info");
      head.appendChild(el("span", "badge " + sevClass, a.severity));
      head.appendChild(el("span", "badge " + (a.active === 1 ? "badge-ok" : "badge-info"), a.active === 1 ? "已启用" : "已停用"));
      main.appendChild(head);
      main.appendChild(el("div", "list-item-body", a.body));
      const meta = el("div", "list-item-meta mono");
      meta.appendChild(el("span", "", "创建 " + fmtTime(a.created_at)));
      if (a.min_version || a.max_version) {
        meta.appendChild(el("span", "", "版本 " + (a.min_version || "*") + " ~ " + (a.max_version || "*")));
      }
      if (a.expires_at) meta.appendChild(el("span", "", "过期 " + fmtTime(a.expires_at)));
      if (a.action_label && a.action_url) meta.appendChild(el("span", "", "按钮: " + a.action_label));
      main.appendChild(meta);

      const actions = el("div", "list-item-actions");
      const toggleBtn = el("button", "btn btn-secondary btn-sm", a.active === 1 ? "停用" : "启用");
      toggleBtn.type = "button";
      toggleBtn.addEventListener("click", async () => {
        try {
          await apiFetch("/v1/admin/announcements/" + encodeURIComponent(a.id), {
            method: "PATCH",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ active: a.active !== 1 }),
          });
          await loadAnnouncements();
        } catch (err) {
          $("ann-feedback").textContent = err.message;
        }
      });

      const editBtn = el("button", "btn btn-secondary btn-sm", "编辑");
      editBtn.type = "button";
      editBtn.addEventListener("click", () => fillAnnouncementForm(a));

      const delBtn = el("button", "btn btn-danger btn-sm", "删除");
      delBtn.type = "button";
      delBtn.addEventListener("click", async () => {
        if (!confirm("确认删除公告「" + a.title + "」？")) return;
        try {
          await apiFetch("/v1/admin/announcements/" + encodeURIComponent(a.id), { method: "DELETE" });
          await loadAnnouncements();
        } catch (err) {
          $("ann-feedback").textContent = err.message;
        }
      });

      actions.appendChild(toggleBtn);
      actions.appendChild(editBtn);
      actions.appendChild(delBtn);
      row.appendChild(main);
      row.appendChild(actions);
      list.appendChild(row);
    }
  }

  function fillAnnouncementForm(a) {
    $("ann-id").value = a.id;
    $("ann-title").value = a.title;
    $("ann-severity").value = a.severity;
    $("ann-expires").value = a.expires_at || "";
    $("ann-body").value = a.body;
    $("ann-min-ver").value = a.min_version || "";
    $("ann-max-ver").value = a.max_version || "";
    $("ann-action-label").value = a.action_label || "";
    $("ann-action-url").value = a.action_url || "";
    $("ann-dismissible").checked = a.dismissible === 1;
    $("ann-active").checked = a.active === 1;
    $("ann-form-title").textContent = "编辑公告";
    $("ann-submit").textContent = "保存修改";
    $("ann-cancel-edit").classList.remove("hidden");
    $("ann-title").focus();
  }

  function resetAnnouncementForm() {
    $("ann-form").reset();
    $("ann-id").value = "";
    $("ann-dismissible").checked = true;
    $("ann-active").checked = true;
    $("ann-form-title").textContent = "发布新公告";
    $("ann-submit").textContent = "发布公告";
    $("ann-cancel-edit").classList.add("hidden");
  }

  $("ann-cancel-edit").addEventListener("click", resetAnnouncementForm);

  $("ann-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const id = $("ann-id").value.trim();
    const payload = {
      title: $("ann-title").value.trim(),
      body: $("ann-body").value.trim(),
      severity: $("ann-severity").value,
      expires_at: $("ann-expires").value.trim() || null,
      min_version: $("ann-min-ver").value.trim() || null,
      max_version: $("ann-max-ver").value.trim() || null,
      action_label: $("ann-action-label").value.trim() || null,
      action_url: $("ann-action-url").value.trim() || null,
      dismissible: $("ann-dismissible").checked,
      active: $("ann-active").checked,
    };
    $("ann-submit").disabled = true;
    $("ann-feedback").textContent = "正在提交…";
    try {
      if (id) {
        await apiFetch("/v1/admin/announcements/" + encodeURIComponent(id), {
          method: "PATCH",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(payload),
        });
        $("ann-feedback").textContent = "已更新公告";
      } else {
        await apiFetch("/v1/admin/announcements", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(payload),
        });
        $("ann-feedback").textContent = "公告已发布";
      }
      resetAnnouncementForm();
      await loadAnnouncements();
    } catch (err) {
      $("ann-feedback").textContent = err.message;
    } finally {
      $("ann-submit").disabled = false;
    }
  });

  function renderReleases(items) {
    $("rel-count").textContent = items.length + " 个";
    const list = $("rel-list");
    clear(list);
    if (items.length === 0) {
      list.appendChild(el("div", "empty-state", "暂无版本记录（清单将自动回退至 GitHub Releases）"));
      return;
    }
    for (const r of items) {
      const row = el("div", "list-item");
      const main = el("div", "list-item-main");
      const head = el("div", "list-item-head");
      head.appendChild(el("span", "list-item-title mono", "v" + r.version));
      head.appendChild(el("span", "badge badge-info mono", r.tag));
      const isBeta = r.channel === "beta";
      head.appendChild(el("span", "badge " + (isBeta ? "badge-warning" : "badge-info"), isBeta ? "测试版" : "正式版"));
      head.appendChild(el("span", "badge " + (r.active === 1 ? "badge-ok" : "badge-info"), r.active === 1 ? "已激活" : "已停用"));
      head.appendChild(el("span", "badge badge-info mono", "macOS " + r.min_macos + "+"));
      main.appendChild(head);
      if (r.notes) main.appendChild(el("div", "list-item-body", r.notes));
      const meta = el("div", "list-item-meta mono");
      meta.appendChild(el("span", "", "发布 " + fmtTime(r.published_at)));
      meta.appendChild(el("span", "", fmtBytes(r.byte_size)));
      meta.appendChild(el("span", "", "SHA-256 " + r.sha256.slice(0, 12) + "…"));
      main.appendChild(meta);

      const actions = el("div", "list-item-actions");
      const delBtn = el("button", "btn btn-danger btn-sm", "删除");
      delBtn.type = "button";
      delBtn.addEventListener("click", async () => {
        if (!confirm("确认删除版本 " + r.version + "？")) return;
        try {
          await apiFetch("/v1/admin/releases/" + encodeURIComponent(r.version), { method: "DELETE" });
          await loadReleases();
        } catch (err) {
          $("rel-feedback").textContent = err.message;
        }
      });
      actions.appendChild(delBtn);
      row.appendChild(main);
      row.appendChild(actions);
      list.appendChild(row);
    }
  }

  $("rel-parse-btn").addEventListener("click", () => {
    const raw = $("rel-meta-paste").value.trim();
    if (!raw) {
      $("rel-parse-msg").textContent = "请先粘贴 JSON 内容";
      return;
    }
    try {
      const m = JSON.parse(raw);
      if (m.version) $("rel-version").value = m.version;
      if (m.build) $("rel-build").value = m.build;
      if (m.tag) $("rel-tag").value = m.tag;
      if (m.download_url) $("rel-url").value = m.download_url;
      if (m.sha256) $("rel-sha256").value = m.sha256;
      if (typeof m.byte_size === "number") $("rel-size").value = String(m.byte_size);
      if (m.ed25519_sig) $("rel-sig").value = m.ed25519_sig;
      if (m.min_macos) $("rel-macos").value = m.min_macos;
      if (m.channel === "beta" || m.channel === "stable") $("rel-channel").value = m.channel;
      if (m.published_at) $("rel-published").value = m.published_at;
      if (m.notes) $("rel-notes").value = m.notes;
      $("rel-parse-msg").textContent = "已解析并填充字段";
    } catch (err) {
      $("rel-parse-msg").textContent = "JSON 解析失败：" + err.message;
    }
  });

  $("rel-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const payload = {
      version: $("rel-version").value.trim(),
      build: $("rel-build").value.trim() || $("rel-version").value.trim(),
      tag: $("rel-tag").value.trim(),
      download_url: $("rel-url").value.trim(),
      sha256: $("rel-sha256").value.trim(),
      byte_size: Number($("rel-size").value || "0"),
      ed25519_sig: $("rel-sig").value.trim(),
      min_macos: $("rel-macos").value.trim() || "15.0",
      channel: $("rel-channel").value,
      published_at: $("rel-published").value.trim() || undefined,
      notes: $("rel-notes").value,
      active: $("rel-active").checked,
    };
    $("rel-submit").disabled = true;
    $("rel-feedback").textContent = "正在发布…";
    try {
      await apiFetch("/v1/admin/releases", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
      });
      $("rel-feedback").textContent = "版本已保存";
      await loadReleases();
    } catch (err) {
      $("rel-feedback").textContent = err.message;
    } finally {
      $("rel-submit").disabled = false;
    }
  });

  async function loadOverview() {
    const data = await apiFetch("/v1/admin/stats");
    renderOverview(data);
  }

  async function loadAnnouncements() {
    const data = await apiFetch("/v1/admin/announcements");
    renderAnnouncements(data.announcements || []);
  }

  async function loadReleases() {
    const data = await apiFetch("/v1/admin/releases");
    renderReleases(data.releases || []);
  }

  async function loadActiveTab() {
    try {
      if (activeTab === "overview") await loadOverview();
      else if (activeTab === "announcements") await loadAnnouncements();
      else if (activeTab === "releases") await loadReleases();
    } catch (err) {
      $("last-updated").textContent = err.message;
    }
  }

  $("refresh-btn").addEventListener("click", () => loadActiveTab());

  $("login-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const token = $("admin-token-input").value;
    $("login-error").classList.add("hidden");
    $("login-submit").disabled = true;
    try {
      await apiFetch("/v1/admin/login", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ token }),
      });
      $("admin-token-input").value = "";
      setAuthView(true);
      await loadActiveTab();
    } catch (err) {
      $("login-error").textContent = err.message;
      $("login-error").classList.remove("hidden");
    } finally {
      $("login-submit").disabled = false;
    }
  });

  $("logout-btn").addEventListener("click", async () => {
    try {
      await apiFetch("/v1/admin/logout", { method: "POST" });
    } catch (_) {}
    setAuthView(false);
  });

  if (INITIAL_AUTH) {
    setAuthView(true);
    loadActiveTab();
  } else {
    setAuthView(false);
  }
})();
</script>
</body>
</html>`;

	return new Response(html, {
		status: 200,
		headers: buildSecurityHeaders(nonce),
	});
}
