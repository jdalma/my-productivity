// The editor page: monaco-vscode-api in its extended configuration (VS Code TextMate grammars and themes) with one editor,
// driven by the app over the bridge (bridge.ts). Files come from Swift and go back through it; the page never names a
// file Swift did not open, and Swift judges every path again (EditorBridge.swift).
import './bridge'
import '@codingame/monaco-vscode-swift-default-extension'
import '@codingame/monaco-vscode-typescript-basics-default-extension'
import '@codingame/monaco-vscode-javascript-default-extension'
import '@codingame/monaco-vscode-java-default-extension'
import '@codingame/monaco-vscode-python-default-extension'
import '@codingame/monaco-vscode-json-default-extension'
import '@codingame/monaco-vscode-markdown-basics-default-extension'
import '@codingame/monaco-vscode-shellscript-default-extension'
import '@codingame/monaco-vscode-yaml-default-extension'
import { editor as monacoEditor, KeyCode, KeyMod, MarkerSeverity, Uri } from '@codingame/monaco-vscode-editor-api'
import { createModelReference } from '@codingame/monaco-vscode-api/monaco'
import { getService, IConfigurationService } from '@codingame/monaco-vscode-api/services'
import { MonacoVscodeApiWrapper } from 'monaco-languageclient/vscodeApiWrapper'
import { configureDefaultWorkerFactory } from 'monaco-languageclient/workerFactory'
import { EditorApp } from 'monaco-languageclient/editorApp'
import { call, fire, type Reply } from './bridge'
import { fileCommands } from './files'
import { closed, connectLanguageServer, receive } from './lsp-transport'
import { keepEditorKeys } from './keys'

const theme = (dark: boolean) => (dark ? 'Default Dark Modern' : 'Default Light Modern')

async function main() {
  await new MonacoVscodeApiWrapper({
    $type: 'extended',
    viewsConfig: { $type: 'EditorService' },
    userConfiguration: {
      json: JSON.stringify({
        'workbench.colorTheme': theme(matchMedia('(prefers-color-scheme: dark)').matches),
        'editor.wordBasedSuggestions': 'off',
      }),
    },
    monacoWorkerFactory: configureDefaultWorkerFactory,
    // no web extension code runs in the page (D#10 a): grammars and themes only
    advanced: { enableExtHostWorker: false },
  }).start()
  const app = new EditorApp({ codeResources: { modified: { text: '', uri: '/untitled.txt' } } })
  await app.start(document.getElementById('root')!)
  const editor = app.getEditor()!
  // squiggles for LSP diagnostics in a read-only editor too: Monaco's default ('editable') hides them there, and this
  // editor starts read-only (D#5 b)
  // the findings' markers need it too (T34)
  editor.updateOptions({ readOnly: true, renderValidationDecorations: 'on' })
  const configuration = await getService(IConfigurationService)

  // Swift saves (its 'save' command comes back here) and shows a refusal, as for the bar's button
  editor.addCommand(KeyMod.CtrlCmd | KeyCode.KeyS, () => fire('saveKey'))
  keepEditorKeys(editor)
  const commands: Record<string, (m: any) => Promise<Reply> | Reply> = {
    ...fileCommands({ editor, monacoEditor, MarkerSeverity, Uri, createModelReference, call, fire, connectLanguageServer }),
    async setTheme(m) {
      await configuration.updateValue('workbench.colorTheme', theme(m.dark))
      return { result: 'ok' }
    },
    async setFontSize(m) {
      await configuration.updateValue('editor.fontSize', m.size)
      return { result: 'ok' }
    },
    lspReceive(m) {
      receive(m.channel, m.message)
      return { result: 'ok' }
    },
    lspClosed(m) {
      closed(m.channel)
      return { result: 'ok' }
    },
  }
  ;(window as any).ctBridge = {
    receive: async (m: { kind: string }) => {
      const run = commands[m?.kind]
      return run ? run(m) : { result: 'refused', reason: `unknown ${m?.kind}` }
    },
  }
  await call('ready')
}

main().catch((e) => console.error('editor failed to start', e))
