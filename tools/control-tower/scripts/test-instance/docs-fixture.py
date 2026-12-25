#!/usr/bin/env python3
"""The test instance's team documents (T185): $T/my-team/docs/example-team/index.md and the files it lists.

Usage: docs-fixture.py <T>. CT_TEST_DOCS=none writes no index (the "no index file" state), CT_TEST_DOCS=empty one
without lines. Every title is made up and every link is example.com.

  index.md                       groups of lines: Markdown files, an .html file, web links, a file that is not
                                 there, and lines that must not open (a path out of the folder, a symbolic link
                                 out of it, a file:// address, a line without a link, a script, a folder)
  design/, reports/              the files the lines open
  ../../outside.md               what the lines that leave the folder point at
  reports/, review/, tickets/    documents the index does not list (T197): 30 reports, reviews, tickets (one
  design/, example-notes.md      without a heading), one or more files of every kind the viewer draws, a picture that
                                 is broken, a file right in the folder, and a hidden file, which is no document
  research/, reports/example-shots/  what the list folds: a copy of a source project, and a folder of pictures

With CT_TEST_DOCS=none or empty the folder holds no document.
"""
import json
import os
import struct
import sys
import zlib

T = sys.argv[1]
TEAM = "example-team"
DOCS = f"{T}/my-team/docs/{TEAM}"
mode = os.environ.get("CT_TEST_DOCS", "")


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(text if isinstance(text, bytes) else text.encode())


def png(width, height):
    rows = b"".join(b"\0" + b"".join(bytes((x * 255 // width, y * 255 // height, 160)) for x in range(width)) for y in range(height))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def pdf(pages):
    objects = ["<< /Type /Catalog /Pages 2 0 R >>",
               f"<< /Type /Pages /Count {len(pages)} /Kids [{' '.join(f'{4 + 2 * i} 0 R' for i in range(len(pages)))}] >>",
               "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    for i, text in enumerate(pages):
        drawn = f"BT /F1 24 Tf 72 700 Td ({text}) Tj ET"
        objects.append(f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents {5 + 2 * i} 0 R /Resources << /Font << /F1 3 0 R >> >> >>")
        objects.append(f"<< /Length {len(drawn)} >>\nstream\n{drawn}\nendstream")
    out, places = "%PDF-1.4\n", []
    for i, body in enumerate(objects):
        places.append(len(out))
        out += f"{i + 1} 0 obj\n{body}\nendobj\n"
    table = "".join(f"{p:010} 00000 n \n" for p in places)
    return out + (f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n{table}"
                  f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{len(out)}\n%%EOF\n")


def drawing():
    def element(i, kind, x, y, w, h, **more):
        return {"id": f"example-{i}", "type": kind, "x": x, "y": y, "width": w, "height": h, "angle": 0, "strokeColor": "#1e1e1e",
                "backgroundColor": "transparent", "fillStyle": "solid", "strokeWidth": 2, "strokeStyle": "solid", "roughness": 1,
                "opacity": 100, "groupIds": [], "frameId": None, "roundness": None, "seed": 100 + i, "version": 1, "versionNonce": i,
                "isDeleted": False, "boundElements": None, "updated": 1, "link": None, "locked": False, **more}

    def words(i, x, y, text):
        return element(i, "text", x, y, 14 * len(text), 25, text=text, originalText=text, fontSize=20, fontFamily=5, textAlign="left",
                       verticalAlign="top", containerId=None, autoResize=True, lineHeight=1.25)

    return json.dumps({"type": "excalidraw", "version": 2, "source": "https://example.com", "elements": [
        element(1, "rectangle", 0, 0, 260, 120, backgroundColor="#a5d8ff"), words(2, 30, 45, "Example box"),
        element(3, "ellipse", 460, 0, 260, 120, backgroundColor="#b2f2bb"), words(4, 520, 45, "예시 그림"),
        element(5, "arrow", 270, 60, 180, 0, points=[[0, 0], [180, 0]], startBinding=None, endBinding=None, startArrowhead=None, endArrowhead="arrow"),
    ], "appState": {"viewBackgroundColor": "#ffffff"}, "files": {}}, ensure_ascii=False)


os.makedirs(DOCS, exist_ok=True)
if mode == "none":
    sys.exit(0)
if mode == "empty":
    write(f"{DOCS}/index.md", "# example-team documents\n\nNothing listed yet.\n")
    sys.exit(0)

reports = "".join(
    f"- [Example report {n}](reports/example-report-{n}.md): what example step {n} checked\n" for n in range(2, 10)
)
write(f"{DOCS}/index.md", f"""# example-team documents

An example note for whoever edits this list. It is not a document and is not shown.

## Example designs

- [Example design](design/example-design.md): shapes, sizes and an **example** table (T5)
- [Example mock](design/example-mock.html): an .html file with a script
- [Example picture](design/example-picture.svg): an .svg file
- [Example canvas](https://example.com/canvas): an example web link
- [Example design with a long title that does not fit on one line of a narrow list](design/example-design.md): and a long example note that is cut at the end of the line

## Example reports

- [Example report](reports/example-report.md): what the example checked
- [Report not written yet](reports/later.md): no file there
{reports}
## Does not open

- [Outside the folder](../../outside.md): a path that leaves the team's documents
- [Link out of the folder](escape.md): a symbolic link to a file outside
- [A file address](file:///etc/hosts): not a web link
- an example line without a link
- [Example script](tools/example.command): a script, never run by a click
- [Example folder](reports): a folder
""")

write(f"{DOCS}/design/example-design.md", """# Example design

An example document with **bold**, `code` and a [link](https://example.com).

## Shapes

- an example circle
- an example square
  - [x] drawn
  - [ ] measured

| shape | size |
| --- | --- |
| circle | 12 |
| square | 16 |

> [!NOTE]
> An example note.

```swift
let example = 1
```
""")
write(f"{DOCS}/design/example-picture.svg", """<svg xmlns="http://www.w3.org/2000/svg" width="600" height="300">
<rect width="600" height="300" fill="#eef"/><circle cx="150" cy="150" r="90" fill="#36c"/><text x="290" y="160" font-size="32">Example picture</text>
</svg>
""")
write(f"{DOCS}/design/example-mock.html", """<!doctype html><title>Example mock</title>
<style>body { font: 16px sans-serif; margin: 24px } #bars div { background: #36c; color: #fff; margin: 4px 0; padding: 4px }</style>
<h1>Example mock</h1><p>The bars are drawn by a script. 예시 막대입니다.</p><div id="bars"></div>
<p><a href="https://example.com/away">A link away</a></p><img alt="a picture from the web is not loaded" src="https://example.com/a.png">
<script>for (const n of [3, 7, 5]) document.getElementById('bars').append(Object.assign(document.createElement('div'), { textContent: n, style: `width: ${n * 60}px` }))</script>
""")
write(f"{DOCS}/reports/example-report.md", "# Example report\n\nWhat the example checked, in one paragraph.\n")
for n in range(2, 10):
    write(f"{DOCS}/reports/example-report-{n}.md", f"# Example report {n}\n\nWhat example step {n} checked.\n")
write(f"{T}/my-team/outside.md", "# Outside\n\nA file outside the team's documents. The app must not open it.\n")
os.symlink(f"{T}/my-team/outside.md", f"{DOCS}/escape.md")
write(f"{DOCS}/tools/example.command", "#!/bin/sh\necho example\n")
os.chmod(f"{DOCS}/tools/example.command", 0o755)

for n in range(10, 31):
    write(f"{DOCS}/reports/example-report-{n}.md", f"# Example report {n}\n\nWhat example step {n} checked.\n")
for n in range(1, 4):
    write(f"{DOCS}/review/example-review-{n}.md", f"# Example review {n}\n\nWhat example reviewer {n} found.\n")
for n in range(1, 5):
    write(f"{DOCS}/tickets/example-ticket-{n}.md", f"# Example ticket {n}\n\nWhat example task {n} asks for.\n")
write(f"{DOCS}/tickets/example-ticket-without-a-heading.md", "An example ticket that starts with a paragraph.\n")
write(f"{DOCS}/design/example-draft.html", "<!doctype html><title>Example draft</title><p>An example draft nobody listed.</p>\n")
write(f"{DOCS}/design/example-paper.pdf", pdf(["Example paper, page 1", "Example paper, page 2"]))
write(f"{DOCS}/design/example-drawing.excalidraw", drawing())
write(f"{DOCS}/design/example-broken.png", "not a picture\n")
write(f"{DOCS}/example-notes.md", "# Example notes\n\nAn example file right in the documents folder.\n")
write(f"{DOCS}/reports/example-output.txt", "example output a report points at\n")
write(f"{DOCS}/reports/example-table.csv", "shape,size\ncircle,12\nsquare,16\n")
write(f"{DOCS}/reports/example-data.json", '{\n  "example": true,\n  "sizes": [12, 16]\n}\n')
write(f"{DOCS}/reports/example-shot.png", png(1200, 700))
write(f"{DOCS}/reports/.example-hidden.md", "# Hidden\n")
write(f"{DOCS}/research/example-source/Package.swift", "// swift-tools-version: 6.0\n")
write(f"{DOCS}/research/example-source/README.md", "# Example source\n\nThe readme of a project somebody else wrote.\n")
write(f"{DOCS}/research/example-source/docs/example-guide.md", "# Example source guide\n")
for n in range(1, 7):
    write(f"{DOCS}/reports/example-shots/example-{n}.png", png(120, 80))

def set_times_an_hour_apart_reports_newest():
    files = sorted(
        (os.path.join(folder, name) for folder, _, names in os.walk(DOCS) for name in names),
        key=lambda p: (not p.startswith(f"{DOCS}/reports/"), p),
    )
    now = int(os.path.getmtime(f"{DOCS}/index.md"))
    for hours, path in enumerate(files):
        os.utime(path, (now - 3600 * hours, now - 3600 * hours), follow_symlinks=False)


set_times_an_hour_apart_reports_newest()
