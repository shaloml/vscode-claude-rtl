<#
.SYNOPSIS
    In-place patcher for the Claude Code VS Code extension (auto-RTL), Windows.
.DESCRIPTION
    Sibling of patch-claude-code-vscode.sh. The extension renders its UI as a
    plain webview — <ext>\webview\index.js plus a stylesheet (index.css in the
    classic look, newLook.css in the new look) on disk, no asar, no integrity
    hash, no code-signing, owned by the user. So this patcher appends the two
    shared payloads (payloads\rtl-inject.js / .css) between sentinel comments:
    the JS to index.js, the CSS to every webview stylesheet. The plan preview is
    a separate page whose HTML is a template inside the host bundle
    (<ext>\extension.js), so the same payloads are also placed in that template;
    that step is best-effort and leaves extension.js untouched when this build's
    template is not recognised.
    Result: a small floating, draggable AUTO / RTL / LTR panel at the top
    of the webview. AUTO (default) flips each paragraph to RTL/LTR on its own first
    strong character (English and code stay LTR); RTL/LTR force one direction across
    the whole webview while code/editors stay LTR. Mode + panel position persist in
    localStorage. The payloads are shared with the macOS/Linux patcher, so this
    script needs no per-machine editing — it auto-discovers the extension.

    Unlike patch-claude-windows.ps1 this needs NO Administrator rights (the files
    live under %USERPROFILE%). Idempotent: backs up the originals to *.bak on the
    first run and restores from them before every re-patch.
.PARAMETER Action
    Install (default), Restore, EnableAutoUpdate, or DisableAutoUpdate.
.PARAMETER Yes
    Unattended: auto-approve the patch prompt.
.PARAMETER NoAutoUpdate
    Skip registering the auto-re-patch Scheduled Task during Install.
.NOTES
    After any (re)patch, reload the webview: VS Code command palette ->
    "Developer: Reload Window" (or restart VS Code).
#>
[CmdletBinding()]
param(
	[ValidateSet('Install', 'Restore', 'EnableAutoUpdate', 'DisableAutoUpdate')]
	[string]$Action = 'Install',
	[switch]$Yes,
	[switch]$NoAutoUpdate
)

$ErrorActionPreference = 'Stop'

# User-level state (no admin needed): stable bundle + state + watcher live here.
$script:StateDir      = Join-Path $env:LOCALAPPDATA 'ClaudeCodeVscodeRtl'
$script:StateFile     = Join-Path $script:StateDir 'state.json'
$script:StableApp     = Join-Path $script:StateDir 'app'
$script:WatcherPs1    = Join-Path $script:StateDir 'watcher.ps1'
$script:TaskName      = 'ClaudeCodeVscodeRtlAutoPatch'
$script:SentinelBegin = '/* >>> claude-code-rtl (auto) >>> */'
$script:SentinelEnd   = '/* <<< claude-code-rtl (auto) <<< */'

# -----------------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------------
function Write-Log($m)   { Write-Host "  [*] $m" -ForegroundColor Cyan }
function Write-Step($m)  { Write-Host "`n> $m" -ForegroundColor Magenta }
function Write-Ok($m)    { Write-Host "  [+] $m" -ForegroundColor Green }
function Write-Warn2($m) { Write-Host "  [!] $m" -ForegroundColor Yellow }

function Confirm-Action([string]$Question) {
	if ($Yes) { Write-Log "$Question -> auto-yes (-Yes)"; return $true }
	$ans = Read-Host "$Question [Y/n]"
	return ($ans -eq '' -or $ans -match '^(y|yes)$')
}

# -----------------------------------------------------------------------------
# The stylesheets the webview can link
#
# index.css (classic look), newLook.css (new look) and whatever a later build
# adds: the host picks one per look, so all of them get the CSS payload.
# monaco.css is the code editor's own sheet and is left alone.
# -----------------------------------------------------------------------------
function Get-Stylesheets([string]$WebviewDir) {
	if (-not (Test-Path $WebviewDir)) { return @() }
	return @(Get-ChildItem -Path $WebviewDir -File -Filter '*.css' -ErrorAction SilentlyContinue |
		Where-Object { $_.Extension -eq '.css' -and $_.Name -ne 'monaco.css' } |
		Sort-Object Name | ForEach-Object { $_.FullName })
}

# -----------------------------------------------------------------------------
# Locate the Claude Code extension
#
# Search the editors that can host it; pick the most recently modified install
# that actually has a webview (so during an update we patch the NEW folder).
# -----------------------------------------------------------------------------
function Find-ExtDir {
	$roots = @(
		(Join-Path $env:USERPROFILE '.vscode\extensions'),
		(Join-Path $env:USERPROFILE '.vscode-insiders\extensions'),
		(Join-Path $env:USERPROFILE '.cursor\extensions'),
		(Join-Path $env:USERPROFILE '.windsurf\extensions')
	)
	$best = $null
	foreach ($root in $roots) {
		if (-not (Test-Path $root)) { continue }
		Get-ChildItem -Path $root -Directory -Filter 'anthropic.claude-code-*' -ErrorAction SilentlyContinue |
			ForEach-Object {
				$js  = Join-Path $_.FullName 'webview\index.js'
				$css = @(Get-Stylesheets (Join-Path $_.FullName 'webview'))
				if ((Test-Path $js) -and ($css.Count -gt 0)) {
					if ((-not $best) -or ($_.LastWriteTime -gt $best.LastWriteTime)) { $best = $_ }
				}
			}
	}
	if ($best) { return $best.FullName }
	return $null
}

# Resolve the two payload files: repo payloads\, or a flat bundle next to the script.
function Resolve-SrcDir {
	$scriptDir = Split-Path -Parent $PSCommandPath
	$payloads = Join-Path $scriptDir '..\payloads'
	if (Test-Path (Join-Path $payloads 'rtl-inject.js')) { return (Resolve-Path $payloads).Path }
	if (Test-Path (Join-Path $scriptDir 'rtl-inject.js')) { return $scriptDir }
	return $null
}

function Test-HasInjection([string]$Path) {
	if (-not (Test-Path $Path)) { return $false }
	try { return ([IO.File]::ReadAllText($Path)).Contains($script:SentinelBegin) }
	catch { return $false }
}

# -----------------------------------------------------------------------------
# Preflight
# -----------------------------------------------------------------------------
function Invoke-Preflight {
	Write-Step 'Checking prerequisites...'
	$extDir = Find-ExtDir
	Write-Host ''
	Write-Host '  Prerequisite check' -ForegroundColor Cyan
	if ($extDir) { Write-Host "  [+] Claude Code extension   $extDir" }
	else { Write-Host '  [X] Claude Code extension   NOT FOUND' }
	Write-Host ''

	if (-not $extDir) {
		throw ('The Claude Code VS Code extension was not found. ' +
			'Install it from the VS Code Marketplace, then re-run.')
	}
	if (-not (Confirm-Action 'Patch the Claude Code webview for auto-RTL now?')) {
		throw 'Aborted by user.'
	}
	return $extDir
}

# -----------------------------------------------------------------------------
# Plan preview
#
# The plan preview is its own page: an HTML template literal inside the host
# bundle. Both payloads go right before that template's </body>, escaped for a
# template literal, in a <style> and a <script nonce="{{NONCE}}"> (the host fills
# every {{NONCE}} itself, so the script passes the page's CSP). Always built from
# the pristine .bak, written beside the file and moved over it, and skipped on
# any doubt — this file is Claude Code itself. Byte-for-byte the same block as
# src\patcher.ts and the .sh produce.
#
# The bundle is handled as Latin-1 text: one char per byte, so nothing outside
# the inserted block can change, whatever bytes the bundle holds.
# -----------------------------------------------------------------------------
function Install-PlanPatch([string]$HostPath, [string]$CssPayload, [string]$JsPayload) {
	if (-not (Test-Path $HostPath)) { return $false }
	$bak = "$HostPath.bak"
	if (-not (Test-Path $bak)) { Copy-Item $HostPath $bak -Force }
	$tmp = [IO.Path]::ChangeExtension($HostPath, '.rtl-tmp.js')
	try {
		# A payload that closes the element it is put in would spill into the page.
		if (($CssPayload + $JsPayload) -match '</(script|style|body)') { throw 'payload closes its own element' }
		$latin1 = [Text.Encoding]::GetEncoding(28591)
		$src = $latin1.GetString([IO.File]::ReadAllBytes($bak))
		$ordinal = [StringComparison]::Ordinal
		$anchor = -1
		foreach ($a in @('id="comment-banner"', 'placeholder="Find in plan"')) {
			$anchor = $src.IndexOf($a, $ordinal)
			if ($anchor -ge 0) { break }
		}
		if ($anchor -lt 0) { throw 'plan template not found' }
		$close = $src.IndexOf('</body>', $anchor, $ordinal)
		if ($close -lt 0) { throw 'plan template has no </body>' }
		$between = $src.Substring($anchor, $close - $anchor)
		# The page must still take its script nonce from the placeholder, and the
		# anchor and that </body> must sit in one template literal: no unescaped
		# backtick between them.
		if ($between.IndexOf('nonce="{{NONCE}}"', $ordinal) -lt 0) { throw 'no nonce placeholder' }
		if ([regex]::Replace($between, '\\[\s\S]', '').Contains('`')) { throw 'template ends before </body>' }
		$html = "<style>`n$($script:SentinelBegin)`n$CssPayload`n$($script:SentinelEnd)`n</style>`n" +
			"<script nonce=`"{{NONCE}}`">`n$($script:SentinelBegin)`n" +
			"window.__claudeCodeRtlSurface=`"plan`";`n$JsPayload`n$($script:SentinelEnd)`n</script>`n"
		# Escape for a template literal: a backslash before each \, backtick and $.
		$escaped = [regex]::Replace($html, '[\\`$]', '\$0')
		$utf8 = New-Object System.Text.UTF8Encoding $false
		$block = $latin1.GetString($utf8.GetBytes($escaped))
		[IO.File]::WriteAllBytes($tmp, $latin1.GetBytes($src.Substring(0, $close) + $block + $src.Substring($close)))
		# Last line of defence when node is around: never install a bundle that
		# does not parse.
		$node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
		if ($node) {
			$ErrorActionPreference = 'Continue'
			& $node.Source --check $tmp 2>$null | Out-Null
			$ErrorActionPreference = 'Stop'
			if ($LASTEXITCODE -ne 0) { throw 'patched bundle does not parse' }
		}
		Move-Item -LiteralPath $tmp -Destination $HostPath -Force
		return $true
	} catch {
		$ErrorActionPreference = 'Stop'
		Write-Log "Plan preview skipped: $($_.Exception.Message)"
		if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force }
		Copy-Item $bak $HostPath -Force
		return $false
	}
}

# -----------------------------------------------------------------------------
# Patch state + stable bundle
# -----------------------------------------------------------------------------
function Save-PatchState([string]$ExtPath) {
	if (-not (Test-Path $script:StateDir)) {
		New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
	}
	@{ patchedExtPath = $ExtPath } | ConvertTo-Json | Set-Content -Path $script:StateFile -Encoding UTF8
}

function Save-StableBundle([string]$SrcDir) {
	if (Test-Path $script:StableApp) { Remove-Item $script:StableApp -Recurse -Force }
	New-Item -ItemType Directory -Path $script:StableApp -Force | Out-Null
	Copy-Item $PSCommandPath (Join-Path $script:StableApp 'patch-claude-code-vscode.ps1') -Force
	Copy-Item (Join-Path $SrcDir 'rtl-inject.js')  (Join-Path $script:StableApp 'rtl-inject.js')  -Force
	Copy-Item (Join-Path $SrcDir 'rtl-inject.css') (Join-Path $script:StableApp 'rtl-inject.css') -Force
}

# -----------------------------------------------------------------------------
# Auto-update watcher (Scheduled Task)
#
# The extension auto-updates into a fresh, pristine, versioned folder — wiping
# the patch. A logon + periodic task re-applies it. Identity = the extension
# folder path; a change (or a missing injection) triggers a re-patch. No admin:
# the task runs as the current interactive user, like the files it edits.
# -----------------------------------------------------------------------------
function Save-WatcherScript {
	if (-not (Test-Path $script:StateDir)) {
		New-Item -ItemType Directory -Path $script:StateDir -Force | Out-Null
	}
	# Single-quoted here-string: written verbatim, evaluated at run time. Closing
	# '@ MUST be at column 0.
	$body = @'
# Claude Code VS Code RTL — auto-re-patch watcher. Runs from a Scheduled Task at
# logon and every few hours; re-applies the patch when the extension updates into
# a new folder (or if VS Code restored the webview files).
$ErrorActionPreference = 'Continue'
$stateDir  = Join-Path $env:LOCALAPPDATA 'ClaudeCodeVscodeRtl'
$stateFile = Join-Path $stateDir 'state.json'
$patcher   = Join-Path $stateDir 'app\patch-claude-code-vscode.ps1'
$logFile   = Join-Path $stateDir 'watcher.log'
$sentinel  = '/* >>> claude-code-rtl (auto) >>> */'

function WLog($m) {
	try {
		if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 1MB) {
			Move-Item $logFile "$logFile.old" -Force
		}
		"$([DateTime]::Now.ToString('o'))  $m" | Out-File -Append -FilePath $logFile -Encoding UTF8
	} catch {}
}

function FindExt {
	$roots = @(
		(Join-Path $env:USERPROFILE '.vscode\extensions'),
		(Join-Path $env:USERPROFILE '.vscode-insiders\extensions'),
		(Join-Path $env:USERPROFILE '.cursor\extensions'),
		(Join-Path $env:USERPROFILE '.windsurf\extensions')
	)
	$best = $null
	foreach ($root in $roots) {
		if (-not (Test-Path $root)) { continue }
		Get-ChildItem -Path $root -Directory -Filter 'anthropic.claude-code-*' -ErrorAction SilentlyContinue |
			ForEach-Object {
				if (Test-Path (Join-Path $_.FullName 'webview\index.js')) {
					if ((-not $best) -or ($_.LastWriteTime -gt $best.LastWriteTime)) { $best = $_ }
				}
			}
	}
	if ($best) { return $best.FullName }
	return $null
}

$cur = FindExt
if (-not $cur) { WLog 'No extension found; nothing to do.'; return }
$recorded = $null
if (Test-Path $stateFile) {
	try { $recorded = (Get-Content $stateFile -Raw | ConvertFrom-Json).patchedExtPath } catch {}
}
$js = Join-Path $cur 'webview\index.js'
$hasInjection = $false
try { $hasInjection = ([IO.File]::ReadAllText($js)).Contains($sentinel) } catch {}
if (($cur -eq $recorded) -and $hasInjection) { return }

WLog "Re-patching ($recorded -> $cur)"
if (-not (Test-Path $patcher)) { WLog "Patcher missing at $patcher; cannot auto-repatch."; return }
try {
	& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $patcher -Action Install -Yes -NoAutoUpdate *>&1 |
		ForEach-Object { WLog "  $_" }
	WLog 'Re-patch finished.'
} catch {
	WLog "Re-patch failed: $($_.Exception.Message)"
}
'@
	$utf8Bom = New-Object System.Text.UTF8Encoding $true
	[IO.File]::WriteAllText($script:WatcherPs1, $body, $utf8Bom)
}

function Install-AutoUpdateTask {
	Write-Step 'Enabling auto-re-patch (Scheduled Task)...'
	if (-not (Test-Path $script:StateFile)) {
		Write-Warn2 'No patch state yet — run the patch (Install) first.'
		return
	}
	Save-WatcherScript
	try {
		$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
		$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
			-Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script:WatcherPs1`""
		$atLogon = New-ScheduledTaskTrigger -AtLogOn -User $user
		# Catch a mid-session update without a logon: every 3 hours, effectively
		# forever. [TimeSpan]::MaxValue serializes to a duration Task Scheduler
		# rejects (P99999999...), so use a large but valid finite span.
		$periodic = New-ScheduledTaskTrigger -Once -At ([DateTime]::Today.AddMinutes(5)) `
			-RepetitionInterval (New-TimeSpan -Hours 3) -RepetitionDuration (New-TimeSpan -Days 3650)
		$triggers = @($atLogon, $periodic)
		$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable `
			-MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
			-ExecutionTimeLimit ([TimeSpan]::FromMinutes(15))
		# Limited (no admin): the task edits user-owned files and needs nothing more.
		$principal = New-ScheduledTaskPrincipal -UserId $user -RunLevel Limited -LogonType Interactive
		Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $triggers `
			-Settings $settings -Principal $principal `
			-Description 'Re-applies the Claude Code VS Code RTL patch after the extension updates.' `
			-Force | Out-Null
		Write-Ok "Auto-re-patch enabled (task '$script:TaskName')."
		Write-Log "Watcher log: $(Join-Path $script:StateDir 'watcher.log')"
		Write-Warn2 'After an auto-re-patch you still need to reload the VS Code window once.'
	} catch {
		Write-Warn2 "Failed to register scheduled task: $($_.Exception.Message)"
	}
}

function Uninstall-AutoUpdateTask {
	Write-Step 'Disabling auto-re-patch...'
	$existing = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
	if (-not $existing) { Write-Warn2 "Task '$script:TaskName' is not installed."; return }
	try {
		Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction Stop
		Write-Ok 'Auto-re-patch disabled.'
	} catch { Write-Warn2 "Failed to remove task: $($_.Exception.Message)" }
}

# =============================================================================
# INSTALL
# =============================================================================
function Install-Patch {
	Write-Host "`n=== Claude Code (VS Code) auto-RTL patch ===`n" -ForegroundColor Cyan
	$extDir = Invoke-Preflight
	$webview = Join-Path $extDir 'webview'
	$cssFiles = @(Get-Stylesheets $webview)
	$js       = Join-Path $webview 'index.js'
	$hostJs   = Join-Path $extDir 'extension.js'
	$srcDir = Resolve-SrcDir
	if (-not $srcDir) { throw 'Payload files (rtl-inject.*) not found next to this script.' }
	if ($cssFiles.Count -eq 0) { throw "No webview stylesheet found in $webview." }

	# Safety: an injection already present but no .bak means we'd bake the patch
	# into the backup — refuse rather than lose the pristine original.
	foreach ($f in @($cssFiles + $js + $hostJs)) {
		if ((-not (Test-Path "$f.bak")) -and (Test-HasInjection $f)) {
			throw "$(Split-Path -Leaf $f) already contains an injection but has no .bak. Reinstall the extension, then re-run."
		}
	}

	Write-Step 'Backing up pristine webview files (first run only)...'
	foreach ($f in @($cssFiles + $js)) {
		if (-not (Test-Path "$f.bak")) { Copy-Item $f "$f.bak" -Force; Write-Ok "$(Split-Path -Leaf $f).bak" }
	}

	Write-Step 'Restoring originals before re-injecting (idempotency)...'
	foreach ($f in @($cssFiles + $js)) { Copy-Item "$f.bak" $f -Force }

	Write-Step 'Injecting auto-RTL payloads...'
	# UTF-8 without BOM: the originals are UTF-8 and the JS payload carries Hebrew
	# glyphs; a BOM mid-file would corrupt both.
	$utf8 = New-Object System.Text.UTF8Encoding $false
	$cssPayload = [IO.File]::ReadAllText((Join-Path $srcDir 'rtl-inject.css'))
	$jsPayload  = [IO.File]::ReadAllText((Join-Path $srcDir 'rtl-inject.js'))
	foreach ($css in $cssFiles) {
		[IO.File]::AppendAllText($css,
			"`n$($script:SentinelBegin)`n$cssPayload`n$($script:SentinelEnd)`n", $utf8)
		Write-Ok "$(Split-Path -Leaf $css) <- rtl-inject.css"
	}
	# Lead with a bare ';' so we never glue onto a trailing call expression in the
	# minified bundle; the payload runs under the page's existing CSP nonce.
	[IO.File]::AppendAllText($js,
		"`n;`n$($script:SentinelBegin)`n$jsPayload`n$($script:SentinelEnd)`n", $utf8)
	Write-Ok 'index.js <- rtl-inject.js'

	Write-Step 'Patching the plan preview (extension.js)...'
	if (Install-PlanPatch $hostJs $cssPayload $jsPayload) {
		Write-Ok 'extension.js <- rtl-inject.css + rtl-inject.js (plan preview)'
	} else {
		Write-Warn2 'Plan preview not patched (template not recognised); extension.js left untouched. The chat is patched.'
	}

	Save-PatchState $extDir
	Save-StableBundle $srcDir

	if ($NoAutoUpdate) {
		Write-Log 'Auto-re-patch skipped (-NoAutoUpdate). Re-run after an extension update, or use -Action EnableAutoUpdate.'
	} else {
		Install-AutoUpdateTask
	}

	Write-Host "`n=== PATCH COMPLETE ===" -ForegroundColor Green
	Write-Host '    Reload the webview: VS Code -> "Developer: Reload Window" (or restart VS Code).' -ForegroundColor Yellow
	Write-Host ''
}

# =============================================================================
# RESTORE
# =============================================================================
function Restore-Patch {
	$extDir = Find-ExtDir
	if (-not $extDir) { throw 'Claude Code extension not found.' }
	$js     = Join-Path $extDir 'webview\index.js'
	$hostJs = Join-Path $extDir 'extension.js'

	Write-Step 'Restoring original files from backup...'
	$restored = $false
	foreach ($css in @(Get-Stylesheets (Join-Path $extDir 'webview'))) {
		if (Test-Path "$css.bak") {
			Copy-Item "$css.bak" $css -Force; Write-Ok "$(Split-Path -Leaf $css) restored"; $restored = $true
		}
	}
	if (-not $restored) { Write-Warn2 'no stylesheet backup (*.css.bak)' }
	if (Test-Path "$js.bak") { Copy-Item "$js.bak" $js -Force; Write-Ok 'index.js restored' }
	else { Write-Warn2 'no index.js.bak' }
	if (Test-Path "$hostJs.bak") { Copy-Item "$hostJs.bak" $hostJs -Force; Write-Ok 'extension.js restored' }
	Uninstall-AutoUpdateTask
	Write-Host "`n=== Restore complete (reload the VS Code window) ===`n" -ForegroundColor Green
}

# =============================================================================
switch ($Action) {
	'Install'           { Install-Patch }
	'Restore'           { Restore-Patch }
	'EnableAutoUpdate'  { Install-AutoUpdateTask }
	'DisableAutoUpdate' { Uninstall-AutoUpdateTask }
}
