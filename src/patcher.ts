// Core patch logic: locate the installed Claude Code extension and inject /
// restore the RTL payloads in its files. Kept free of UI so it can be
// unit-reasoned and reused; extension.ts wires it to commands + notifications.
//
// Three kinds of file carry the injection:
//   webview/index.js   the bundle behind the chat, the sidebar, the session list
//                      and every dialog they open - the JS payload is appended.
//   webview/*.css      every stylesheet the host may link for that page. Which
//                      one it links depends on the look: index.css for the
//                      classic one, newLook.css for the new one. Patching only
//                      index.css left the new look with the JS payload and no
//                      styles at all - an unstyled panel squeezed in beside the
//                      whole UI.
//   extension.js       the plan / markdown preview tab is a separate page whose
//                      whole HTML is a template literal in the host bundle; it
//                      never loads the two files above. Both payloads go into
//                      that template, just before its </body>.

import * as fs from 'fs';
import * as path from 'path';
import * as vm from 'vm';
import * as vscode from 'vscode';

/** Publisher.name of the official Claude Code extension. */
export const CLAUDE_CODE_ID = 'anthropic.claude-code';

const SENTINEL_BEGIN = '/* >>> claude-code-rtl (auto) >>> */';
const SENTINEL_END = '/* <<< claude-code-rtl (auto) <<< */';

/** The editor's own stylesheet: never the page stylesheet, nothing to add to it. */
const SKIPPED_STYLESHEETS = ['monaco.css'];

/**
 * Text that only the plan preview's HTML template contains. The template is
 * found by content, never by its (minified, per-build) variable name.
 */
const PLAN_ANCHORS = ['id="comment-banner"', 'placeholder="Find in plan"'];

export interface Target {
	extPath: string;
	version: string;
	/** webview/index.js */
	jsPath: string;
	/** Every page stylesheet in webview/ (index.css, newLook.css, ...). */
	cssPaths: string[];
	/** extension.js, the host bundle that holds the plan preview's template. */
	hostPath: string | undefined;
}

/** What happened to the plan preview on an apply. */
export type PlanResult = 'patched' | 'disabled' | 'unsupported';

/** The page stylesheets in a webview folder, in a stable order. */
function listStylesheets(webviewDir: string): string[] {
	let names: string[];
	try {
		names = fs.readdirSync(webviewDir);
	} catch {
		return [];
	}
	return names
		.filter((n) => n.toLowerCase().endsWith('.css') && !SKIPPED_STYLESHEETS.includes(n.toLowerCase()))
		.sort()
		.map((n) => path.join(webviewDir, n));
}

/**
 * Find the installed Claude Code extension via the official API (no filesystem
 * globbing) and the files we patch. Returns undefined if Claude Code isn't
 * installed or its layout is unexpected.
 */
export function findClaudeCode(): Target | undefined {
	const ext = vscode.extensions.getExtension(CLAUDE_CODE_ID);
	if (!ext) {
		return undefined;
	}
	const extPath = ext.extensionPath;
	const webviewDir = path.join(extPath, 'webview');
	const jsPath = path.join(webviewDir, 'index.js');
	const cssPaths = listStylesheets(webviewDir);
	if (!fs.existsSync(jsPath) || cssPaths.length === 0) {
		return undefined;
	}
	const host = path.join(extPath, 'extension.js');
	const hostPath = fs.existsSync(host) ? host : undefined;
	const version: string = (ext.packageJSON && ext.packageJSON.version) || '';
	return { extPath, version, jsPath, cssPaths, hostPath };
}

/** True if `file` already carries our injection. */
export function isPatched(file: string): boolean {
	try {
		return fs.readFileSync(file, 'utf8').includes(SENTINEL_BEGIN);
	} catch {
		return false;
	}
}

/** True if the webview bundle and every stylesheet it may link are patched. */
export function isWebviewPatched(target: Target): boolean {
	return isPatched(target.jsPath) && target.cssPaths.every(isPatched);
}

/** True if the plan preview's template carries our injection. */
export function isPlanPatched(target: Target): boolean {
	return target.hostPath !== undefined && isPatched(target.hostPath);
}

function backupOnce(file: string): void {
	const bak = file + '.bak';
	if (!fs.existsSync(bak)) {
		fs.copyFileSync(file, bak);
	}
}

function restoreFromBakOrStrip(file: string): void {
	const bak = file + '.bak';
	if (fs.existsSync(bak)) {
		fs.copyFileSync(bak, file);
		return;
	}
	// No .bak (shouldn't normally happen): strip our sentinel block in place.
	const txt = fs.readFileSync(file, 'utf8');
	const start = txt.indexOf(SENTINEL_BEGIN);
	const end = txt.indexOf(SENTINEL_END);
	if (start !== -1 && end !== -1 && end > start) {
		fs.writeFileSync(file, txt.slice(0, start) + txt.slice(end + SENTINEL_END.length));
	}
}

/**
 * Build the host bundle with both payloads inside the plan preview's template,
 * or undefined when this build's template isn't one we know how to patch.
 *
 * The template is a JS template literal, so the block is escaped for one, and
 * it goes right before the template's own </body>: the host later adds its own
 * pieces with first-match replaces of "</head>", "<script" and "</body>", all
 * of which still hit the original markup because ours sits after the first two
 * and never contains the third. The page's CSP wants a nonce on every script;
 * the host fills each {{NONCE}} in the template with replaceAll, ours included.
 */
function withPlanInjection(src: Buffer, cssPayload: string, jsPayload: string, pre: string): Buffer | undefined {
	// A payload that closes the element it is put in would spill into the page.
	if (/<\/(?:script|style|body)/i.test(cssPayload + jsPayload)) {
		return undefined;
	}
	let anchor = -1;
	for (const a of PLAN_ANCHORS) {
		anchor = src.indexOf(a);
		if (anchor !== -1) {
			break;
		}
	}
	if (anchor === -1) {
		return undefined;
	}
	const close = src.indexOf('</body>', anchor);
	if (close === -1) {
		return undefined;
	}
	const between = src.subarray(anchor, close).toString('utf8');
	// The page must still take its script nonce from the placeholder...
	if (!between.includes('nonce="{{NONCE}}"')) {
		return undefined;
	}
	// ...and the anchor and that </body> must be in one template literal: no
	// unescaped backtick between them.
	if (between.replace(/\\[\s\S]/g, '').includes('`')) {
		return undefined;
	}
	const html =
		`<style>\n${SENTINEL_BEGIN}\n${cssPayload}\n${SENTINEL_END}\n</style>\n` +
		`<script nonce="{{NONCE}}">\n${SENTINEL_BEGIN}\n` +
		`window.__claudeCodeRtlSurface="plan";\n${pre}${jsPayload}\n${SENTINEL_END}\n</script>\n`;
	const escaped = html.replace(/[\\`$]/g, '\\$&');
	const out = Buffer.concat([src.subarray(0, close), Buffer.from(escaped, 'utf8'), src.subarray(close)]);
	// Last line of defence: this file is Claude Code itself. If the result does
	// not parse, it is never written.
	try {
		new vm.Script(`(function(){${out.toString('utf8')}\n})`, { filename: 'extension.js' });
	} catch {
		return undefined;
	}
	return out;
}

/** Inject into the plan preview's template. Leaves the file pristine on any doubt. */
function applyPlan(hostPath: string, cssPayload: string, jsPayload: string, pre: string): PlanResult {
	backupOnce(hostPath);
	const out = withPlanInjection(fs.readFileSync(hostPath + '.bak'), cssPayload, jsPayload, pre);
	if (!out) {
		fs.copyFileSync(hostPath + '.bak', hostPath);
		return 'unsupported';
	}
	// Write beside the file and rename over it, so an interrupted write can
	// never leave a half-written host bundle behind.
	const tmp = hostPath + '.rtl-tmp';
	fs.writeFileSync(tmp, out);
	fs.renameSync(tmp, hostPath);
	return 'patched';
}

/**
 * Apply the RTL payloads to `target`. Idempotent: backs up the pristine files to
 * *.bak on first run and restores from them before every re-inject, so calling
 * this repeatedly always patches a clean original. Returns what happened to the
 * plan preview, which is best-effort: the webview is patched either way.
 */
export function apply(
	target: Target,
	payloadsDir: string,
	defaultMode: string,
	stripEscapedBidi = true,
	patchPlanPreview = true
): PlanResult {
	const { jsPath: js, cssPaths, hostPath } = target;

	// Safety: an injection present but no .bak means we'd bake the patch into the
	// backup — refuse rather than lose the pristine original.
	for (const f of [js, ...cssPaths, ...(hostPath ? [hostPath] : [])]) {
		if (!fs.existsSync(f + '.bak') && isPatched(f)) {
			throw new Error(
				`${path.basename(f)} already contains an injection but has no .bak. ` +
				`Reinstall the Claude Code extension, then re-apply.`
			);
		}
	}

	const cssPayload = fs.readFileSync(path.join(payloadsDir, 'rtl-inject.css'), 'utf8');
	const jsPayload = fs.readFileSync(path.join(payloadsDir, 'rtl-inject.js'), 'utf8');

	for (const css of cssPaths) {
		backupOnce(css);
		fs.copyFileSync(css + '.bak', css);
		fs.appendFileSync(css, `\n${SENTINEL_BEGIN}\n${cssPayload}\n${SENTINEL_END}\n`);
	}

	// An install-time default mode (the extension's claudeCodeRtl.defaultMode
	// setting); the payload reads it only when localStorage has no saved choice.
	let pre = '';
	if (defaultMode === 'rtl' || defaultMode === 'ltr') {
		pre = `try{window.__claudeCodeRtlDefaultMode=${JSON.stringify(defaultMode)};}catch(e){}\n`;
	}
	// Escape stripping is on by default in the payload; only an explicit opt-out
	// (claudeCodeRtl.stripEscapedBidi = false) needs to be passed in.
	if (!stripEscapedBidi) {
		pre += `try{window.__claudeCodeRtlStripEscapes=false;}catch(e){}\n`;
	}
	backupOnce(js);
	fs.copyFileSync(js + '.bak', js);
	// Lead with a bare ';' so we never glue onto a trailing call expression in the
	// minified bundle; the payload runs under the page's existing CSP nonce.
	fs.appendFileSync(js, `\n;\n${SENTINEL_BEGIN}\n${pre}${jsPayload}\n${SENTINEL_END}\n`);

	if (!hostPath) {
		return 'unsupported';
	}
	if (!patchPlanPreview) {
		// Turned off after an earlier apply: put the host bundle back.
		if (fs.existsSync(hostPath + '.bak')) {
			fs.copyFileSync(hostPath + '.bak', hostPath);
		}
		return 'disabled';
	}
	return applyPlan(hostPath, cssPayload, jsPayload, pre);
}

/** Revert every file we patched to its pristine original. */
export function restore(target: Target): void {
	restoreFromBakOrStrip(target.jsPath);
	for (const css of target.cssPaths) {
		restoreFromBakOrStrip(css);
	}
	// The host bundle is only ever restored whole: its injection is escaped into
	// a template literal, not a block that can be cut out between two comments.
	if (target.hostPath && fs.existsSync(target.hostPath + '.bak')) {
		fs.copyFileSync(target.hostPath + '.bak', target.hostPath);
	}
}
