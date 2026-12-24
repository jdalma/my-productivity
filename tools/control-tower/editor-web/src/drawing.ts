// The page the document viewer draws an Excalidraw file with (DocumentWebPage.swift). The app calls `show` with the
// file's text; the drawing is an SVG, so there is nothing to edit. The package carries its fonts: nothing is fetched.
import { exportScene } from '@excalidraw/utils'

type Shown = { width: number; height: number } | { error: string }

async function show(text: string): Promise<Shown> {
  let file
  try {
    file = JSON.parse(text)
  } catch (e) {
    return { error: `Excalidraw 파일의 JSON이 깨졌습니다: ${(e as Error).message}` }
  }
  if (file?.type !== 'excalidraw' || !Array.isArray(file.elements)) return { error: 'Excalidraw 파일의 형식이 아닙니다' }
  const elements = file.elements.filter((e: { isDeleted?: boolean }) => !e.isDeleted)
  if (elements.length === 0) return { error: '아무것도 그리지 않은 Excalidraw 파일입니다' }
  try {
    const svg = await exportScene({ type: 'svg', data: { elements, appState: file.appState ?? {}, files: file.files ?? {} }, config: { padding: 24 } })
    const { width, height } = svg.viewBox.baseVal
    svg.setAttribute('width', `${width}`)
    svg.setAttribute('height', `${height}`)
    document.getElementById('root')!.replaceChildren(svg)
    return { width, height }
  } catch (e) {
    return { error: `Excalidraw 그림을 그리지 못했습니다: ${(e as Error).message}` }
  }
}

Object.assign(window, { ctDrawing: { show } })
