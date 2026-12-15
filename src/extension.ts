// Claude Code RTL — VS Code extension entry point.
//
// On startup (and when the installed extension set changes, e.g. Claude Code
// updates into a fresh folder) it (re)applies the RTL payloads to the Claude Code
// webview, then offers a one-click window reload. All file work is delegated to
// patcher.ts. The extension never touches anything except the Claude Code files
// it patches (webview/index.js, the webview stylesheets and - for the plan
// preview tab - extension.js) and its own *.bak backups, and does no network /
// telemetry.

import * as path from 'path';
import * as vscode from 'vscode';
import { findClaudeCode, isWebviewPatched, isPlanPatched, apply, restore, PlanResult } from './patcher';

const STATE_LAST_EXT = 'claudeCodeRtl.lastPatchedExtPath';
// Which version of this extension did the last apply. A new version carries new
// payloads, so it must re-apply even though the files already hold an injection.
const STATE_LAST_VERSION = 'claudeCodeRtl.lastAppliedVersion';

interface Cfg {
	autoApply: boolean;
	defaultMode: string;
	stripEscapedBidi: boolean;
	patchPlanPreview: boolean;
}

function getConfig(): Cfg {
	const c = vscode.workspace.getConfiguration('claudeCodeRtl');
	return {
		autoApply: c.get<boolean>('autoApply', true),
		defaultMode: c.get<string>('defaultMode', 'auto'),
		stripEscapedBidi: c.get<boolean>('stripEscapedBidi', true),
		patchPlanPreview: c.get<boolean>('patchPlanPreview', true),
	};
}

export function activate(context: vscode.ExtensionContext): void {
	const payloadsDir = path.join(context.extensionPath, 'payloads');

	context.subscriptions.push(
		vscode.commands.registerCommand('claudeCodeRtl.enable', () =>
			runApply(context, payloadsDir, true)
		),
		vscode.commands.registerCommand('claudeCodeRtl.restore', () =>
			runRestore(context)
		),
		vscode.commands.registerCommand('claudeCodeRtl.status', () => showStatus()),
		// Re-check when extensions change (Claude Code install/update wipes the patch).
		vscode.extensions.onDidChange(() => {
			if (getConfig().autoApply) {
				void runApply(context, payloadsDir, false);
			}
		})
	);

	if (getConfig().autoApply) {
		void runApply(context, payloadsDir, false);
	}
}

export function deactivate(): void {
	/* nothing to clean up — the patch persists by design */
}

async function runApply(
	context: vscode.ExtensionContext,
	payloadsDir: string,
	interactive: boolean
): Promise<void> {
	const target = findClaudeCode();
	if (!target) {
		if (interactive) {
			vscode.window.showWarningMessage(
				'Claude Code RTL: the Claude Code extension was not found. Install it, then run "Claude Code RTL: Enable".'
			);
		}
		return;
	}

	const ownVersion: string = context.extension.packageJSON.version || '';
	const lastExt = context.globalState.get<string>(STATE_LAST_EXT);
	const lastVersion = context.globalState.get<string>(STATE_LAST_VERSION);
	// On a silent (startup / onDidChange) pass, do nothing if nothing changed:
	// same Claude Code folder, same payloads, injection still in place. The plan
	// preview is left out of the test on purpose - a build whose template we
	// cannot patch would otherwise re-apply and ask for a reload on every start.
	if (
		!interactive &&
		isWebviewPatched(target) &&
		lastExt === target.extPath &&
		lastVersion === ownVersion
	) {
		return;
	}

	let plan: PlanResult;
	try {
		const cfg = getConfig();
		plan = apply(target, payloadsDir, cfg.defaultMode, cfg.stripEscapedBidi, cfg.patchPlanPreview);
		await context.globalState.update(STATE_LAST_EXT, target.extPath);
		await context.globalState.update(STATE_LAST_VERSION, ownVersion);
	} catch (e) {
		vscode.window.showErrorMessage(`Claude Code RTL: ${errMsg(e)}`);
		return;
	}

	const note =
		plan === 'unsupported'
			? ' (The plan preview tab of this Claude Code build could not be patched; the chat is.)'
			: '';
	await promptReload(
		`Claude Code RTL applied to Claude Code ${target.version}. Reload the window for it to take effect.${note}`
	);
}

async function runRestore(context: vscode.ExtensionContext): Promise<void> {
	const target = findClaudeCode();
	if (!target) {
		vscode.window.showWarningMessage('Claude Code RTL: Claude Code extension not found.');
		return;
	}
	try {
		restore(target);
		await context.globalState.update(STATE_LAST_EXT, undefined);
		await context.globalState.update(STATE_LAST_VERSION, undefined);
	} catch (e) {
		vscode.window.showErrorMessage(`Claude Code RTL: ${errMsg(e)}`);
		return;
	}
	await promptReload('Claude Code RTL: restored the original Claude Code files. Reload the window.');
}

function showStatus(): void {
	const target = findClaudeCode();
	if (!target) {
		vscode.window.showInformationMessage('Claude Code RTL: Claude Code extension not found.');
		return;
	}
	const patched = isWebviewPatched(target);
	const plan = isPlanPatched(target) ? 'patched' : 'not patched';
	vscode.window.showInformationMessage(
		`Claude Code RTL: Claude Code ${target.version} — ${patched ? 'PATCHED' : 'not patched'} (plan preview: ${plan}).`
	);
}

async function promptReload(message: string): Promise<void> {
	const reload = 'Reload Window';
	const pick = await vscode.window.showInformationMessage(message, reload);
	if (pick === reload) {
		void vscode.commands.executeCommand('workbench.action.reloadWindow');
	}
}

function errMsg(e: unknown): string {
	return e instanceof Error ? e.message : String(e);
}
