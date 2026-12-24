import assert from 'node:assert/strict'
import { test } from 'node:test'
import { fileCommands } from '../src/files.ts'

/** `version` is Monaco's alternative version id: an edit makes a new one, undo goes back to the one before it. */
class Model {
  version = 1
  private next = 2
  private undone: [string, number][] = []
  /** monaco-vscode-api's own dirty flag: it does not dispose of a model that has it set. */
  dirty = false
  readonly uri: string
  private text: string
  private readonly changed: () => void
  constructor(uri: string, text: string, changed: () => void) {
    this.uri = uri
    this.text = text
    this.changed = changed
  }
  private set(text: string, version: number) {
    this.text = text
    this.version = version
    this.dirty = true
    this.changed()
  }
  type(s: string) {
    this.undone.push([this.text, this.version])
    this.set(this.text + s, this.next++)
  }
  undo() {
    this.set(...this.undone.pop()!)
  }
  setValue(text: string) {
    this.undone = []
    this.set(text, this.next++)
  }
  pushEditOperations(_: unknown, [e]: { text: string }[]) {
    this.undone.push([this.text, this.version])
    this.set(e.text, this.next++)
  }
  pushStackElement() {}
  getFullModelRange() {}
  getValue() { return this.text }
  getAlternativeVersionId() { return this.version }
  getLanguageId() { return this.uri.split('.').pop()! }
  getLineCount() { return this.text.split('\n').length }
  getLineMaxColumn() { return 1 }
}

function page() {
  /** EditorBuffers.unsaved as Swift keeps it: a save takes the file off before the page has its answer. */
  const unsaved = new Set<string>()
  const markers = new Map<Model, unknown[]>()
  /** One model for a URI while it lives, as in monaco-vscode-api. */
  const living = new Map<string, { model: Model; references: number }>()
  let changed = () => {}
  let shown: Model | undefined
  let readOnly = true
  const p = {
    unsaved,
    markers,
    write: async (_: { path: string; text: string; baseHash: string }): Promise<any> => ({ result: 'ok', hash: 'saved' }),
    whileOpening: () => {},
    get shown() { return shown! },
    get readOnly() { return readOnly },
    commands: {} as Record<string, (m?: any) => any>,
  }
  const editor = {
    setModel: (m: Model) => { shown = m },
    updateOptions: (o: { readOnly?: boolean }) => { readOnly = o.readOnly ?? readOnly },
    saveViewState: () => null,
    restoreViewState() {},
    revealLineInCenter() {},
    setPosition() {},
    onDidChangeModelContent: (f: () => void) => { changed = f },
    onDidChangeCursorPosition() {},
  }
  p.commands = fileCommands({
    editor,
    monacoEditor: {
      setModelMarkers: (m: Model, _: string, list: unknown[]) => markers.set(m, list),
      getModelMarkers: ({ resource }: { resource: string }) => [...markers].find(([m]) => m.uri === resource)?.[1] ?? [],
    },
    MarkerSeverity: {},
    Uri: { file: (path: string) => path },
    createModelReference: async (uri: string, text: string) => {
      const entry = living.get(uri) ?? { model: new Model(uri, text, () => { if (entry.model === shown) changed() }), references: 0 }
      living.set(uri, entry)
      entry.references++
      await Promise.resolve()
      p.whileOpening()
      return {
        object: { textEditorModel: entry.model, revert: async () => { entry.model.dirty = false } },
        dispose: () => { if (--entry.references === 0 && !entry.model.dirty) living.delete(uri) },
      }
    },
    call: async (_: string, m: any) => {
      const r = await p.write(m)
      if (r.result === 'ok') unsaved.delete(m.path)
      return r
    },
    fire: (kind: string, m: any) => {
      if (kind === 'dirtyChanged') m.dirty ? unsaved.add(m.path) : unsaved.delete(m.path)
    },
    connectLanguageServer: async () => {},
  } as any)
  return p
}

const open = (path: string, text: string) => ({ path, text, hash: `hash of ${text}`, readOnly: false })

test('what is typed while a save is under way is not taken for saved', async () => {
  const p = page()
  await p.commands.openFile(open('/a.txt', 'x'))
  p.shown.type('1')
  let answer = (_: object) => {}
  p.write = () => new Promise((r) => { answer = r })
  const saving = p.commands.save()
  p.shown.type('2')
  answer({ result: 'ok', hash: 'saved' })
  await saving
  assert.ok(p.unsaved.has('/a.txt'))
  p.shown.undo()
  assert.ok(!p.unsaved.has('/a.txt'), 'back at the text saved')
})

test('a save of everything typed leaves nothing to save until the next edit', async () => {
  const p = page()
  await p.commands.openFile(open('/a.txt', 'x'))
  p.shown.type('1')
  assert.ok(p.unsaved.has('/a.txt'))
  await p.commands.save()
  assert.ok(!p.unsaved.has('/a.txt'))
  p.shown.type('2')
  assert.ok(p.unsaved.has('/a.txt'))
})

test('an open file shows again with its edit without the disk', async () => {
  const p = page()
  await p.commands.openFile(open('/a.txt', 'x'))
  p.shown.type('1')
  await p.commands.openFile(open('/b.txt', 'y'))
  await p.commands.fileDeleted({ path: '/a.txt' })
  assert.equal((await p.commands.showBuffer({ path: '/a.txt' })).result, 'ok')
  assert.equal(p.shown.getValue(), 'x1')
  assert.equal(p.readOnly, true, 'the page locked it when it was deleted')
  assert.equal((await p.commands.showBuffer({ path: '/never.txt' })).result, 'refused')
})

test('a new file under a renamed file\'s old name has a buffer of its own', async () => {
  const p = page()
  await p.commands.openFile(open('/old.txt', 'mine'))
  p.shown.type('!')
  await p.commands.renameFile({ from: '/old.txt', to: '/new.txt' })
  await p.commands.openFile(open('/old.txt', 'other'))
  assert.equal(p.shown.getValue(), 'other')
  p.shown.type('?')
  assert.equal((await p.commands.getText({ path: '/new.txt' })).text, 'mine!')

  await p.commands.openFile(open('/new.txt', 'mine'))
  assert.equal(p.shown.getValue(), 'mine!', 'the edit is still not saved: the disk does not replace it')
  const writes: unknown[] = []
  p.write = async (m) => { writes.push([m.path, m.text]); return { result: 'ok', hash: 'saved' } }
  await p.commands.save()
  assert.deepEqual(writes, [['/new.txt', 'mine!']])
})

test('a renamed file keeps what it was: its edit, its lock, its markers, its place in the editor', async () => {
  const p = page()
  await p.commands.openFile(open('/old.txt', 'x'))
  await p.commands.setMarkers({ path: '/old.txt', markers: [{ line: 1, severity: 'error', message: 'm' }] })
  await p.commands.renameFile({ from: '/old.txt', to: '/new.md' })
  assert.equal(p.shown.uri, '/new.md')
  assert.equal(p.readOnly, false)
  assert.equal(p.markers.get(p.shown)?.length, 1)
  assert.ok(!p.unsaved.has('/new.md'))
  p.shown.type('1')
  assert.ok(p.unsaved.has('/new.md'))
})

test('what is typed while a file is renamed is kept', async () => {
  const p = page()
  await p.commands.openFile(open('/old.txt', 'x'))
  const old = p.shown
  p.whileOpening = () => old.type('1')
  await p.commands.renameFile({ from: '/old.txt', to: '/new.txt' })
  assert.equal(p.shown.getValue(), 'x1')
  p.shown.type('2')
  p.shown.undo()
  assert.ok(p.unsaved.has('/new.txt'), 'x1 is not saved')
})

test('a save answered after its file was renamed leaves the edit not saved', async () => {
  const p = page()
  await p.commands.openFile(open('/old.txt', 'x'))
  p.shown.type('1')
  let answer = (_: object) => {}
  p.write = () => new Promise((r) => { answer = r })
  const saving = p.commands.save()
  await p.commands.renameFile({ from: '/old.txt', to: '/new.txt' })
  p.shown.type('2') // the new model's version is now the one that was saved of the old model
  answer({ result: 'ok', hash: 'saved' })
  await saving
  assert.equal((await p.commands.fileChangedOnDisk({ path: '/new.txt', text: 'disk', hash: 'h' })).applied, false)
  assert.equal(p.shown.getValue(), 'x12')
})

test('a file renamed onto one whose buffer is still open keeps its own text', async () => {
  const p = page()
  await p.commands.openFile(open('/gone.txt', 'theirs'))
  p.shown.type('!')
  await p.commands.openFile(open('/a.txt', 'mine'))
  await p.commands.renameFile({ from: '/a.txt', to: '/gone.txt' })
  assert.equal((await p.commands.getText({ path: '/gone.txt' })).text, 'mine')
})

test('a file renamed onto the deleted one that shows takes its place, with its own lock', async () => {
  const p = page()
  await p.commands.openFile(open('/a.txt', 'mine'))
  p.shown.type('!')
  await p.commands.openFile(open('/gone.txt', 'theirs'))
  await p.commands.fileDeleted({ path: '/gone.txt' })
  await p.commands.renameFile({ from: '/a.txt', to: '/gone.txt' })
  assert.equal(p.shown.getValue(), 'mine!')
  assert.equal(p.readOnly, false)
  assert.ok(p.unsaved.has('/gone.txt'))
})

test('an edit made just before the page hears of the rename is reported under the new name', async () => {
  const p = page()
  await p.commands.openFile(open('/old.txt', 'x'))
  p.shown.type('1')
  p.unsaved.delete('/old.txt') // the app renamed first: it has no /old.txt to take the report for
  await p.commands.renameFile({ from: '/old.txt', to: '/new.txt' })
  assert.ok(p.unsaved.has('/new.txt'))
})

test('an edit undone just before the page hears of the rename is reported under the new name', async () => {
  const p = page()
  await p.commands.openFile(open('/old.txt', 'x'))
  p.shown.type('1')
  p.unsaved.add('/new.txt') // the app renamed first, with the edit
  p.shown.undo()
  await p.commands.renameFile({ from: '/old.txt', to: '/new.txt' })
  assert.ok(!p.unsaved.has('/new.txt'))
})
