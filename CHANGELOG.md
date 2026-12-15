# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/) and the project uses
[Semantic Versioning](https://semver.org/).

## [0.3.0] - 2026-12-15

### Fixed
- **Claude Code's new look no longer breaks.** With `claudeCode.newLook` on, the
  webview links `webview/newLook.css` instead of `index.css`. Only `index.css`
  was patched, so the JS payload ran with none of its CSS: the AUTO / RTL / LTR
  panel showed up as three unstyled buttons laid out as a column of the page,
  squeezing the chat, and the forced modes did nothing. The CSS payload now goes
  into every webview stylesheet (all `webview/*.css` except `monaco.css`), so
  whichever one the host links carries it.
- **AUTO stays out of the new look's way.** The new look sets direction itself
  (`unicode-bidi: plaintext` on blocks, its own `dir` on lists, tables and
  quotes). Stamping `dir` on top of that indented list items twice and dropped
  the bullet of an English item in a Hebrew list. In the new look's chat, AUTO
  now leaves the page alone (`<html data-claude-rtl-native>`); RTL and LTR still
  force the whole webview, including the new look's user bubbles and table boxes.
  The classic look behaves exactly as before.

### Added
- **The plan preview is patched too.** The plan opens in its own webview whose
  HTML is a template inside Claude Code's host bundle (`extension.js`), so
  nothing appended to `webview/` ever reached it and Hebrew plans rendered
  left-to-right. Both payloads are now also placed in that template (escaped for
  a template literal, under the page's own CSP nonce), and the payload knows the
  page (`window.__claudeCodeRtlSurface = 'plan'`): paragraphs, headings, lists,
  quotes and tables get their direction, with the AUTO / RTL / LTR panel on top.
  The step is best-effort and conservative: `extension.js` is backed up to
  `extension.js.bak`, always rebuilt from that backup, syntax-checked before it
  is written, and left untouched when the template is not recognised. New
  setting `claudeCodeRtl.patchPlanPreview` (default `true`) turns it off. The
  standalone scripts do the same (the `.sh` needs `perl` for this step).
- The plugin manager and the other in-chat dialogs live inside the chat webview,
  so they are covered by the stylesheet fix above.

### Changed
- The extension re-applies once after it is itself updated, so a new payload
  reaches a Claude Code install that an older version already patched.
- All three patchers write byte-identical output for the same payloads.

## [0.2.3] - 2026-08-28

### Fixed
- **A paragraph in Cyrillic, Greek or an accented-first Latin word no longer
  flips right-aligned mid-stream.** Strong LTR was `[A-Za-z\u200E]` - Basic Latin
  only - so a paragraph opening in any other script matched neither direction
  class, stayed undecided, and the first Hebrew glyph to stream in later locked
  it RTL for the life of the element. Measured on a fixture: `dir` went from
  `null` to `rtl` on a Cyrillic paragraph the moment one Hebrew word arrived.
  Strong LTR is now `\p{L}` - what the bidi algorithm calls class L - and the
  strong-RTL range was widened from U+07FF to U+08FF so Samaritan, Mandaic,
  Syriac Supplement and Arabic Extended-A/B keep reading as RTL rather than
  falling into "any letter". The two classes now overlap on RTL letters, so
  `firstStrongDir()` breaks a tie at the same index in favour of RTL. A CJK
  paragraph now decides LTR instead of staying undecided, which is what class L
  says and which also closes the same flip.

### Performance
- **A streaming reply no longer costs one tree pass per token.** The mutation
  observer collected every `characterData` mutation into a list without
  de-duplicating it: 200 mutations on one text node cost 401 `querySelectorAll`
  calls in a single frame (measured; 1,000 would cost 2,001). The pending set is
  keyed by element now, and `stampInput()`'s document-wide query runs only on a
  frame that actually inserted an element. Same fixture, same 200 mutations: 2
  calls.

Both found by the 2026-08-27 re-review of the Solevi Cockpit (LOW-U2, LOW-P7),
which vendors this payload byte-identical.

## [0.2.2] — 2026-08-27

### Fixed
- **A paragraph that opens with a curly quote, an em dash, a bullet, a
  check-mark or a CJK character is no longer right-aligned.** The strong-RTL
  character class in `payloads/rtl-inject.js` was written with literal
  characters and had been NFC-normalised somewhere between repositories:
  U+FB1D (HEBREW LETTER YOD WITH HIRIQ) decomposes into U+05D9 U+05B4, so the
  intended `\uFB1D-\uFDFD` range began at U+05B4 and covered most of the Basic
  Multilingual Plane — General Punctuation, arrows, dingbats, box drawing,
  Thai, every Brahmic script, CJK, Hangul and the private-use area. Dumped as
  code points the class read `U+0591-U+07FF U+200F U+05D9 U+05B4-U+FDFD
  U+FE70-U+FEFC`. Because AUTO locks an element on the first strong character
  it finds, any assistant paragraph starting `“…`, `— …`, `• …` or `✅ …` was
  pinned RTL for the life of that element, in the default mode. The class is
  now spelled in `\u` escapes so no normaliser can reach it again. Found by a
  code review of the Solevi Cockpit, which vendors this payload byte-identical.

## [0.2.1] — 2026-08-10

### Fixed
- **Forced RTL/LTR modes now actually apply to every block.** Claude Code
  (observed in 2.1.220) started setting `unicode-bidi: plaintext` on all
  markdown blocks and `dir="auto"` on user-message text, which resolve each
  block's direction from its own first strong character and ignore the
  root-driven forced direction — so under force-RTL a Hebrew paragraph that
  merely *started* with an English word rendered LTR. The CSS payload now
  re-asserts the forced direction on those blocks (`unicode-bidi: isolate`)
  while code blocks, Monaco and file paths stay LTR.
- **AUTO mode's direction lock works again.** The same `plaintext` rule
  overrode the `dir` attribute AUTO pins per block (author CSS beats the
  attribute's UA styles), silently bringing back the left/right streaming
  oscillation the lock was built to prevent. The locked direction is now also
  asserted at author level via `[data-ccr][dir]` rules.
- AUTO: list markers (numbers/bullets) of RTL-locked items are no longer
  clipped — the parent list stays LTR with left-only padding, so right-side
  markers were drawn outside it; they now render inside the item's content.

### Added
- Strip literal bidi-escape text (the six ASCII characters `\u200F`, `\u200E`,
  `\u200B`) that the model sometimes emits into chat prose, where it renders as
  garbage and drags direction detection to LTR. Display-only — the transcript
  is untouched; code blocks, inline code and the composer are never altered.
  Controlled by the new `claudeCodeRtl.stripEscapedBidi` setting (default on;
  standalone script installs: always on).

## [0.2.0] — 2026-06-29

### Added
- Extension icon (`media/icon128.png`), shown in the Extensions view.
- README section pointing to the sibling RTL projects for other Claude surfaces:
  the *Claude.ai RTL Transformer* browser extension (Chrome Web Store / Edge
  Add-ons) and Claude Desktop for Windows (`shaloml/claude-desktop-windows-rtl`).

## [0.1.0] — 2026-06-29

Initial release. Distributed as a `.vsix` attached to the GitHub Release (not
published to any marketplace).

### Added
- Floating, draggable **AUTO / RTL / LTR** control panel pinned at the top of the
  Claude Code chat webview; mode and position persist in `localStorage`.
- **AUTO** mode: per-paragraph first-strong-character direction detection, locked
  once per block to avoid streaming flicker. Code and editors stay LTR.
- **RTL / LTR** forced modes: drive direction across the whole webview from the
  document root while keeping `pre`/`code`/Monaco LTR.
- VS Code extension that locates Claude Code via the official API, applies the
  patch on startup, re-applies after Claude Code updates, and offers a one-click
  window reload. Commands: Enable / Restore / Show status. Settings:
  `claudeCodeRtl.autoApply`, `claudeCodeRtl.defaultMode`.
- Standalone installers (`install/patch-claude-code-vscode.sh` and `.ps1`) for
  using the patch without the extension, including an auto-re-apply watcher.
- GitHub Actions release workflow: build the `.vsix` and attach it to a GitHub
  Release on each `vX.Y.Z` tag.
