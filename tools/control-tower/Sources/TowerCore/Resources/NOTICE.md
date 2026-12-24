# Vendored: highlight.js

- File: `highlight.min.js` (the "common" browser build, 35 languages)
- Version: 11.12.0 (git f7f7d3803b)
- Source: https://registry.npmjs.org/@highlightjs/cdn-assets/-/cdn-assets-11.12.0.tgz, `package/highlight.min.js`
- sha256: 8ab71eb09c51f501e5e25157d9cff100e46cc29bcbfc744d0b746d451fca7f53
- License: BSD-3-Clause, full text in `highlight.js-LICENSE` (shipped in the app bundle beside this file)

Runs in a JavaScriptCore context with no network APIs. Diff lines are passed as call arguments, never spliced into script text.
To update: replace the file from the same npm path, then update the version and sha256 here.

# Built at bundle time: the editor page (Monaco) and the drawing page (Excalidraw)

- Source: `editor-web/` (Vite). `scripts/bundle-app.sh` runs `npm ci && npm run build`, which writes `Resources/editor/`;
  that folder is built, never committed. Versions are pinned exactly in `editor-web/package.json` and `package-lock.json`.
- The drawing page (`drawing.html`): `@excalidraw/utils` 0.1.10 (MIT, https://github.com/excalidraw/excalidraw). It carries
  the fonts a drawing is written in, as data in its own file. What each font's name table says of itself:
  - Virgil (© 2011 Your Own Font Foundry), Lilita One (© 2011 Juan Montoreano), Nunito (© 2014 The Nunito Project
    Authors) and Cascadia Code (© 2020 Microsoft): SIL Open Font License, https://scripts.sil.org/OFL
  - Comic Shanns (© 2018 Shannon Miwa, 2023 Jesus Gonzalez and others): MIT
  - Excalifont (© 2024 Excalidraw) and Xiaolai SC (© 2020 LXGW): no license named
  - Liberation Sans (© 2007 Ascender Corporation): the Liberation font license, http://www.ascendercorp.com/liberation.html
- Main packages of the editor page, all MIT:
  - `@codingame/monaco-vscode-api` and `@codingame/monaco-vscode-editor-api` 37.6.1 (Monaco and VS Code services,
    https://github.com/CodinGame/monaco-vscode-api)
  - `@codingame/monaco-vscode-*-default-extension` 37.6.1: the VS Code grammars for Swift, TypeScript, JavaScript, Java,
    Python, JSON, Markdown, shell and YAML, and the default themes
  - `monaco-languageclient` 11.0.3 (https://github.com/TypeFox/monaco-languageclient)
- Every production package of the lockfile, with its license text: `editor/THIRD-PARTY-LICENSES.md`, written by the
  build (`editor-web/scripts/licenses.mjs`) and shipped in the app bundle beside this file. The `@codingame/monaco-vscode-*`
  packages ship no license file; the build gives them CodinGame's MIT text and VS Code's MIT text (Microsoft), kept in
  `editor-web/licenses/`. A package with no license text at all stops the build. All are MIT except
  `jschardet` (LGPL-2.1+, file encoding detection, its own files in `editor/assets/`), `dompurify` (MPL-2.0 or
  Apache-2.0), `minimatch` (BlueOak-1.0.0), `semver` (ISC), `browser-fs-access` and `crc-32`
  (Apache-2.0) and `pako` (MIT and Zlib).
- No web extension code runs in the page (extension host off): grammars and themes are data only.
