import AppKit
import SwiftUI
import TowerCore

struct NewSession: Equatable {
    var folder = ""
    var purpose = ""

    /// Puts back what a start that failed was asked for, unless another purpose has been written meanwhile.
    mutating func takeBack(_ asked: NewSession) -> Bool {
        guard purpose.isBlank else { return false }
        self = asked
        return true
    }
}

extension String {
    fileprivate var isBlank: Bool { allSatisfy(\.isWhitespace) }
}

/// The name of a new session's team: the one `my-team solo` gives a team in `folder`, numbered while `taken`. A folder
/// my-team finds no name in (작업) gets `solo`.
func soloTeamName(folder: String, taken: (String) -> Bool) -> String {
    let limit = 50  // my-team refuses a longer name
    let words = basename(folder).lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
    func cut(_ name: String, to length: Int) -> String {
        let head = name.prefix(length)
        return String(head.last == "-" ? head.dropLast() : head)
    }
    let name = cut((["solo"] + words).joined(separator: "-"), to: limit)
    guard taken(name) else { return name }
    var n = 2
    func numbered() -> String { cut(name, to: limit - "-\(n)".count) + "-\(n)" }
    while taken(numbered()) { n += 1 }
    return numbered()
}

/// The session's claude asks for no permission, as the user's own sessions do not.
func soloArgv(team: String, purpose: String, myTeam: String) -> [String] {
    [myTeam, "solo", "--name", team] + (purpose.isBlank ? [] : ["--purpose", purpose])
        + ["--detached", "--", "--dangerously-skip-permissions"]
}

/// Git worktrees are left out: each is made for one task.
func recentFolders(_ history: [HistorySession], limit: Int = 10, isGone: (String) -> Bool = { folderIsGone($0) }) -> [String] {
    var folders: [String] = []
    for folder in history.map(\.workspace) where folders.count < limit {
        if folder.isEmpty || folder.contains("worktrees/") || folders.contains(folder) || isGone(folder) { continue }
        folders.append(folder)
    }
    return folders
}

func sessionFailure(_ asked: NewSession, kept: Bool, error: any Error) -> Failure {
    let purpose = asked.purpose.isBlank ? ""
        : kept ? "\n적은 목적은 실행 메뉴의 ‘새 세션…’에 그대로 있습니다." : "\n적은 목적: \(asked.purpose)"
    return Failure(title: "“\(basename(asked.folder))” 폴더에서 세션을 열지 못함", reason: myTeamSaid(error) + purpose)
}

/// 취소 keeps what was written for the next time.
struct NewSessionSheet: View {
    @Binding var session: NewSession
    let recent: [String]
    let open: () -> Void
    @Environment(\.dismiss) private var dismiss
    private static let other = "\u{1}other"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("새 세션").scaledFont(.headline, weight: .semibold)
            Form {
                Picker("폴더", selection: Binding(get: { session.folder }, set: { choose($0) })) {
                    if session.folder.isEmpty { Text("폴더를 고르세요").tag("") }
                    ForEach(folders, id: \.self) { Text(abbreviate($0, home: homeDirectory())).tag($0) }
                    Divider()
                    Text("폴더 고르기…").tag(Self.other)
                }
                TextField("목적", text: $session.purpose, prompt: Text("무엇을 하려는지 짧게 씁니다 (비워도 됩니다)"), axis: .vertical)
                    .lineLimit(3...8)
            }
            Text("줄은 ⌥Return으로 바꿉니다. 세션은 권한을 묻지 않고 실행됩니다.")
                .scaledFont(.caption1).foregroundStyle(.secondaryText)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("열기") {
                    commitComposing()
                    open()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(session.folder.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { if session.folder.isEmpty { session.folder = recent.first ?? "" } }
    }

    /// A syllable the input method still composes is not in the binding yet: it gets there once the field ends editing.
    private func commitComposing() {
        NSApp.windows.first { ($0.firstResponder as? NSTextView)?.hasMarkedText() == true }?.makeFirstResponder(nil)
    }

    private var folders: [String] {
        session.folder.isEmpty || recent.contains(session.folder) ? recent : [session.folder] + recent
    }

    private func choose(_ folder: String) {
        guard folder == Self.other else { session.folder = folder; return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "선택"
        if panel.runModal() == .OK, let url = panel.url { session.folder = url.path }
    }
}
