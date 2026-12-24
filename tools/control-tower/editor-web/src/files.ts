// The commands about files (EditorBridge.swift's EditorCommand). Monaco and the bridge come in as Page, not as imports:
// both need a browser to load, and `npm test` runs these commands in node.
import type { editor as monacoEditor, MarkerSeverity, Uri } from '@codingame/monaco-vscode-editor-api'
import type { createModelReference } from '@codingame/monaco-vscode-api/monaco'
import type { call, fire, Reply } from './bridge'
import type { connectLanguageServer } from './lsp-transport'

type Page = {
  editor: monacoEditor.IStandaloneCodeEditor
  monacoEditor: Pick<typeof monacoEditor, 'createModel' | 'getModelMarkers' | 'setModelMarkers'>
  MarkerSeverity: typeof MarkerSeverity
  Uri: typeof Uri
  createModelReference: typeof createModelReference
  call: typeof call
  fire: typeof fire
  connectLanguageServer: typeof connectLanguageServer
}

/** A file Swift opened: its model, the hash of the disk bytes the buffer started from, and whether it may be edited. */
type OpenFile = {
  ref: Awaited<ReturnType<typeof createModelReference>>
  hash: string
  savedVersion: number
  readOnly: boolean
  reportedDirty: boolean
}

/** A savedVersion no model version equals: the buffer counts as edited whatever its text. */
const notSaved = -1

export function fileCommands({ editor, monacoEditor, MarkerSeverity, Uri, createModelReference, call, fire, connectLanguageServer }: Page) {
  const files = new Map<string, OpenFile>()
  /** Files Swift read itself (a task board link's), by path: read-only models of their own, apart from the buffers
   * of the same paths, so a buffer's reload, lock or save never reaches them (R34a L3). */
  const links = new Map<string, monacoEditor.ITextModel>()
  let shown: string | undefined
  const model = (f: OpenFile) => f.ref.object.textEditorModel!
  const isDirty = (f: OpenFile) => model(f).getAlternativeVersionId() !== f.savedVersion
  const showReadOnly = (f: OpenFile) =>
    editor.updateOptions({ readOnly: f.readOnly, readOnlyMessage: { value: '읽기 전용입니다. 잠금을 풀어야 편집할 수 있습니다.' } })
  const show = (path: string, f: OpenFile, line?: number) => {
    editor.setModel(model(f))
    shown = path
    showReadOnly(f)
    if (line) {
      editor.revealLineInCenter(line)
      editor.setPosition({ lineNumber: line, column: 1 })
    }
  }
  const reportDirty = (path: string, f: OpenFile) => {
    const dirty = isDirty(f)
    if (dirty !== f.reportedDirty) {
      f.reportedDirty = dirty
      fire('dirtyChanged', { path, dirty })
    }
  }
  /** Takes the disk's text into a clean buffer; a dirty one is kept, and Swift shows its banner (EditorBuffers.swift). */
  const reload = (path: string, f: OpenFile, text: string, hash: string) => {
    if (isDirty(f)) return false
    if (model(f).getValue() !== text) model(f).setValue(text)
    f.hash = hash
    f.savedVersion = model(f).getAlternativeVersionId()
    reportDirty(path, f)
    return true
  }

  /** Lets go of a file's model. monaco-vscode-api keeps a model it holds dirty, and gives it again for its path: the
   *  soft revert clears that flag and leaves the text. */
  const release = async (f?: OpenFile) => {
    await f?.ref.object.revert({ soft: true })
    f?.ref.dispose()
  }

  async function save(path = shown): Promise<Reply> {
    const f = path === undefined ? undefined : files.get(path)
    if (path === undefined || !f) return { result: 'refused', reason: 'notOpen' }
    if (f.readOnly) return { result: 'refused', reason: 'readOnly' }
    const saved = model(f)
    const version = saved.getAlternativeVersionId()
    const r = await call('writeFile', { path, text: saved.getValue(), baseHash: f.hash })
    if (r.result === 'ok') {
      f.hash = r.hash as string
      // renamed meanwhile, the file has a new model, whose versions are its own
      f.savedVersion = model(f) === saved ? version : notSaved
      // Swift took the buffer for saved as it answered: what was typed since is news to it
      f.reportedDirty = false
      reportDirty(path, f)
    }
    return r
  }

  editor.onDidChangeModelContent(() => {
    const f = shown === undefined ? undefined : files.get(shown)
    if (shown !== undefined && f) reportDirty(shown, f)
  })
  editor.onDidChangeCursorPosition((e) => {
    if (shown !== undefined) fire('cursor', { path: shown, line: e.position.lineNumber, col: e.position.column })
  })

  const commands: Record<string, (m: any) => Promise<Reply> | Reply> = {
    async openFile(m) {
      let f = files.get(m.path)
      if (!f) {
        const ref = await createModelReference(Uri.file(m.path) as any, m.text)
        f = { ref, hash: m.hash, savedVersion: ref.object.textEditorModel!.getAlternativeVersionId(), readOnly: m.readOnly, reportedDirty: false }
        files.set(m.path, f)
      } else {
        reload(m.path, f, m.text, m.hash)
        f.readOnly = m.readOnly
      }
      show(m.path, f, m.line)
      // completion, definitions and diagnostics, if the app has a server for this language (not awaited: the file shows now)
      void connectLanguageServer(model(f).getLanguageId(), m.path)
      return { result: 'ok', language: model(f).getLanguageId() }
    },
    showBuffer(m) {
      const f = files.get(m.path)
      if (!f) return { result: 'refused', reason: 'notOpen' }
      show(m.path, f)
      return { result: 'ok' }
    },
    showFile(m) {
      let text = links.get(m.path)
      if (!text) {
        // its own scheme: the buffer of this path, if open, keeps its model (a file URI names one model only)
        text = monacoEditor.createModel(m.text, undefined, Uri.from({ scheme: 'ctlink', path: m.path }))
        links.set(m.path, text)
      } else if (text.getValue() !== m.text) {
        text.setValue(m.text)
      }
      editor.setModel(text)
      // no buffer shows: a save, a lock or a buffer's state change has nothing on screen to act on
      shown = undefined
      editor.updateOptions({ readOnly: true, readOnlyMessage: { value: '작업판 링크로 연 파일은 읽기 전용입니다.' } })
      if (m.line) {
        editor.revealLineInCenter(m.line)
        editor.setPosition({ lineNumber: m.line, column: 1 })
      }
      return { result: 'ok', language: text.getLanguageId() }
    },
    fileChangedOnDisk(m) {
      const f = files.get(m.path)
      if (!f || m.text === undefined) return { result: 'ok', applied: false }
      return { result: 'ok', applied: reload(m.path, f, m.text, m.hash) }
    },
    /** The banner's 디스크로 다시 읽기: the disk's text over the buffer, as one edit that undo takes back. */
    reloadFile(m) {
      const f = files.get(m.path)
      if (!f) return { result: 'refused', reason: 'notOpen' }
      if (model(f).getValue() !== m.text) {
        model(f).pushStackElement()
        model(f).pushEditOperations(null, [{ range: model(f).getFullModelRange(), text: m.text }], () => null)
        model(f).pushStackElement()
      }
      f.hash = m.hash
      f.savedVersion = model(f).getAlternativeVersionId()
      reportDirty(m.path, f)
      return { result: 'ok', applied: true }
    },
    /** The banner's 덮어쓰기: a save from the disk bytes the banner was for. */
    overwrite(m) {
      const f = files.get(m.path)
      if (!f) return { result: 'refused', reason: 'notOpen' }
      f.hash = m.diskHash
      return save(m.path)
    },
    /** The buffer moves to a model of the new name: one left under the old name would be given to a new file of that
     *  name, and the two would share one text. */
    async renameFile(m) {
      const f = files.get(m.from)
      if (!f) return { result: 'refused', reason: 'notOpen' }
      await release(files.get(m.to))
      files.delete(m.from)
      files.set(m.to, f)
      if (shown === m.from) shown = m.to
      const ref = await createModelReference(Uri.file(m.to) as any, model(f).getValue())
      const old = { ...f }
      const text = model(old).getValue()
      const dirty = isDirty(old)
      f.ref = ref
      if (model(f).getValue() !== text) model(f).setValue(text)
      f.savedVersion = dirty ? notSaved : model(f).getAlternativeVersionId()
      monacoEditor.setModelMarkers(model(f), 'findings', monacoEditor.getModelMarkers({ owner: 'findings', resource: model(old).uri }))
      if (shown === m.to) {
        const view = editor.saveViewState()
        editor.setModel(model(f))
        editor.restoreViewState(view)
        showReadOnly(f)
      }
      // Swift drops a report under the old name that reaches it after it renamed the file: report again
      f.reportedDirty = !isDirty(f)
      reportDirty(m.to, f)
      await release(old)
      return { result: 'ok' }
    },
    getText(m) {
      const f = files.get(m.path)
      return f ? { result: 'ok', text: model(f).getValue() } : { result: 'refused', reason: 'notOpen' }
    },
    fileDeleted(m) {
      // nothing to save to: Swift refuses a save of a missing file anyway; the buffer stays for the user to copy
      const f = files.get(m.path)
      if (f) {
        f.readOnly = true
        if (shown === m.path) showReadOnly(f)
      }
      return { result: 'ok' }
    },
    setReadOnly(m) {
      const f = files.get(m.path)
      if (!f) return { result: 'refused', reason: 'notOpen' }
      f.readOnly = m.readOnly
      if (shown === m.path) showReadOnly(f)
      return { result: 'ok' }
    },
    save: () => save(),
    /** Shown again after waiting with its servers stopped (T41): each open file's language connects to its server
     *  again, one at a time so one channel gets one client. */
    async reconnectLanguageServers() {
      for (const [path, f] of files) await connectLanguageServer(model(f).getLanguageId(), path)
      return { result: 'ok' }
    },
    /** The open findings beside their lines (G4 W5), on the file's model: they stay while it is open. */
    /** On the path's buffer and its link document alike. */
    setMarkers(m) {
      const f = files.get(m.path)
      const models = [f && model(f), links.get(m.path)].filter((t): t is monacoEditor.ITextModel => t !== undefined)
      if (models.length === 0) return { result: 'refused', reason: 'notOpen' }
      const severity: Record<string, MarkerSeverity> = {
        error: MarkerSeverity.Error, warning: MarkerSeverity.Warning, info: MarkerSeverity.Info, hint: MarkerSeverity.Hint,
      }
      for (const text of models) {
        monacoEditor.setModelMarkers(text, 'findings', m.markers.map((k: { line: number; severity: string; message: string }) => {
          const line = Math.max(1, Math.min(k.line, text.getLineCount()))
          return { startLineNumber: line, endLineNumber: line, startColumn: 1, endColumn: text.getLineMaxColumn(line),
                   severity: severity[k.severity] ?? MarkerSeverity.Info, message: k.message }
        }))
      }
      return { result: 'ok' }
    },
  }
  return commands
}
