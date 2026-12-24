import SwiftUI
import TowerCore

extension DocumentKind {
    var label: String {
        switch self {
        case .markdown: "Markdown"
        case .html: "HTML"
        case .pdf: "PDF"
        case .image: "이미지"
        case .text: "글"
        case .excalidraw: "Excalidraw"
        }
    }

    var symbol: String {
        switch self {
        case .markdown: "doc.text"
        case .html: "chevron.left.forwardslash.chevron.right"
        case .pdf: "doc.richtext"
        case .image: "photo"
        case .text: "doc.plaintext"
        case .excalidraw: "scribble"
        }
    }
}

extension DocumentPlace {
    var label: String {
        switch self {
        case .folder: "팀 폴더"
        case .repo: "작업 레포"
        case .artifact: "artifact"
        }
    }
}

func documentDetails(_ r: DocumentRow) -> [String] {
    let facts = r.facts.map { f in [f.kind.label] + f.places.map(\.label) + [f.worker].compactMap(\.self) + f.tasks } ?? []
    return facts + (r.line.note.isEmpty ? [] : [r.line.note])
}

func documentMarks(_ r: DocumentRow, state: String?, shown: DocumentPage?) -> [String] {
    var marks: [String] = []
    if let a = r.facts?.artifact {
        if a.source == nil { marks.append("원본 없음") } else if a.source?.matchesPublished == false { marks.append("게시한 내용과 다를 수 있음") }
    }
    if let state {
        marks.append(state)
    } else if let shown, r.target == shown.path.map(DocumentTarget.file) || r.facts?.artifact != nil && shown.webAddress?.absoluteString == r.facts?.artifact?.address {
        marks.append("보는 중")
    }
    return marks
}

struct DocumentList: View {
    @Bindable var model: DocumentListModel
    let team: String
    let board: TaskBoardStatus?
    let storedEditor: String
    let notice: String?
    let shown: DocumentPage?
    let open: (DocumentRow) -> Void
    @AppStorage("taskBoardDocumentsByFolder") private var byFolder = false
    @FocusState private var focused: Bool
    @Environment(\.controlActiveState) private var active
    @Environment(\.boardFontScale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
            ForEach((notice.map { [$0] } ?? []) + model.gaps, id: \.self) { text in
                Text(text).scaledFont(.callout).foregroundStyle(.secondaryText).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.bottom, 4)
            }
            Divider()
            lines
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: board, initial: true) { model.board = board }
        .task(id: [team, storedEditor]) { await model.follow(team: team, storedEditor: storedEditor) }
        .task(id: model.arrangement(byFolder: byFolder)) { await model.arrange(byFolder: byFolder) }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Picker("출처", selection: $model.query.place) {
                Text("모든 출처").tag(DocumentPlace?.none)
                ForEach(DocumentPlace.allCases, id: \.self) { Text($0.label).tag(DocumentPlace?.some($0)) }
            }
            .help("팀 문서 폴더, 작업 레포, 게시한 artifact 가운데 고르기")
            Picker("종류", selection: $model.query.kind) {
                Text("모든 종류").tag(DocumentKind?.none)
                ForEach(DocumentKind.allCases, id: \.self) { Text($0.label).tag(DocumentKind?.some($0)) }
            }
            .help("문서의 종류 고르기")
            Spacer(minLength: 0)
            Picker("순서", selection: $byFolder) {
                Text("최근순").tag(false)
                Text("폴더별").tag(true)
            }
            .pickerStyle(.segmented)
            .help("최근에 고친 순, 또는 폴더별로 묶어 보기")
        }
        .labelsHidden().controlSize(.small).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    @ViewBuilder
    private var lines: some View {
        if model.folder == nil {
            ProgressView("문서 폴더를 읽는 중…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.entries.isEmpty {
            Text("팀이 만든 문서가 없습니다").foregroundStyle(.secondaryText).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        // one container for each line: a bare `switch` makes SwiftUI count the views of every line above the
                        // visible ones at each change, a second far down a list of thousands
                        ForEach(model.entries) { e in VStack(alignment: .leading, spacing: 0) { entry(e) } }
                    }
                    .padding(.horizontal, 4).padding(.vertical, 4)
                }
                .focusable()
                .focused($focused)
                .focusEffectDisabled()
                .onKeyPress(.upArrow) { move(-1, proxy) }
                .onKeyPress(.downArrow) { move(1, proxy) }
                .onKeyPress(.return) {
                    guard let e = model.entries.first(where: { $0.id == model.selectedID }) else { return .ignored }
                    activate(e)
                    return .handled
                }
                .onAppear { if let at = model.selectedID { proxy.scrollTo(at, anchor: .center) } }
                .id(model.shownQuery)
            }
        }
    }

    private func move(_ by: Int, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        guard let to = model.moveSelection(by) else { return .ignored }
        proxy.scrollTo(to)
        return .handled
    }

    private func activate(_ e: DocumentEntry) {
        model.selectedID = e.id
        focused = true
        switch e {
        case .head(let id, let head): model.folds.set(id, open: !head.open)
        case .row(let r, _): if style(r).state == nil { open(r) }
        case .title, .note: break
        }
    }

    @ViewBuilder
    private func entry(_ e: DocumentEntry) -> some View {
        switch e {
        case .head(_, let h): head(h, e)
        case .title(let text, _):
            Text(text).scaledFont(.callout, weight: .semibold).foregroundStyle(.secondaryText)
                .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 2).accessibilityAddTraits(.isHeader)
        case .row(let r, let level): line(r, e).padding(.leading, 16 * CGFloat(level))
        case .note(let text): Text(text).scaledFont(.callout).foregroundStyle(.secondaryText).padding(12)
        }
    }

    private func isEmphasized(_ e: DocumentEntry) -> Bool { model.selectedID == e.id && focused && active == .key }

    @ViewBuilder
    private func selection(_ e: DocumentEntry) -> some View {
        if model.selectedID == e.id {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color(nsColor: isEmphasized(e) ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor))
        }
    }

    private func head(_ h: DocumentEntry.Head, _ e: DocumentEntry) -> some View {
        Button { activate(e) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: h.open ? "chevron.down" : "chevron.right")
                    .scaledFont(.caption2, weight: .semibold).foregroundStyle(.secondaryText).frame(width: 10 * scale)
                if h.level > 0 { Image(systemName: "folder").foregroundStyle(.secondaryText) }
                Text(h.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Text(h.detail).monospacedDigit().foregroundStyle(.secondaryText).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
            }
            .scaledFont(h.level > 0 ? .callout : .subheadline)
            .padding(.leading, 8 + 16 * CGFloat(h.level)).padding(.trailing, 8).padding(.top, h.level > 0 ? 3 : 8).padding(.bottom, 3)
            .environment(\.backgroundProminence, isEmphasized(e) ? .increased : .standard)
            .background { selection(e) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(h.open ? "\(h.title) 접기" : "\(h.title) 펴기")
        .accessibilityLabel("\(h.title) \(h.detail)")
        .accessibilityValue(h.open ? "펼침" : "접힘")
        .accessibilityAddTraits(.isHeader)
    }

    private func style(_ r: DocumentRow) -> DocumentRowStyle { DocumentRowStyle.of(r, fileOpen: model.fileOpens[r.id]) }

    private func line(_ r: DocumentRow, _ e: DocumentEntry) -> some View {
        let st = style(r), items = documentMenuItems(r)
        let details = documentDetails(r), when = r.facts.map { boardClock($0.modified, withDay: true) }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: st.symbol).foregroundStyle(.secondaryText).frame(width: 20 * scale)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(r.line.title).foregroundStyle(st.state == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondaryText)).lineLimit(1)
                    Spacer(minLength: 0)
                    if let when { Text(when).scaledFont(.caption1).monospacedDigit().foregroundStyle(.secondaryText).fixedSize() }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(details.joined(separator: " · ")).lineLimit(1).truncationMode(r.isPicked ? .tail : .middle)
                    Spacer(minLength: 0)
                    Text(documentMarks(r, state: st.stateText, shown: shown).joined(separator: " · ")).fontWeight(.semibold).lineLimit(1).layoutPriority(1)
                }
                .scaledFont(.caption1).foregroundStyle(.secondaryText)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .environment(\.backgroundProminence, isEmphasized(e) ? .increased : .standard)
        .background { selection(e) }
        .contentShape(Rectangle())
        .onTapGesture { activate(e) }
        .help(st.help)
        .contextMenu {
            ForEach(items, id: \.self) { item in Button(item.title) { run(item) } }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([r.line.title, st.kind.rawValue] + details).joined(separator: ", "))
        .accessibilityValue(((when.map { [$0] } ?? []) + documentMarks(r, state: st.state, shown: shown)).joined(separator: ", "))
        .accessibilityHint(st.help)
        .accessibilityAddTraits(model.selectedID == e.id ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { activate(e) }
        .accessibilityActions {
            ForEach(items, id: \.self) { item in Button(item.title) { run(item) } }
        }
    }
}
