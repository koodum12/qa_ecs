import SwiftUI
import AppKit

// MARK: - Model

struct EvidenceFile: Identifiable {
    let id = UUID()
    let url: URL
    let prefix: String
    let number: Int
    let ext: String
    var name: String { url.lastPathComponent }
}

struct Rename: Identifiable {
    let id = UUID()
    let from: URL
    let toName: String
    let newNumber: Int
    var fromName: String { from.lastPathComponent }
}

// MARK: - Core logic

enum Renumberer {
    /// 폴더에서 "<prefix><숫자>.<확장자>" 형식 파일만 골라 번호순 정렬.
    static func scan(folder: URL, prefix: String) -> [EvidenceFile] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }

        let escaped = NSRegularExpression.escapedPattern(for: prefix)
        let pattern = "^\(escaped)(\\d+)\\.(.+)$"
        let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])

        var result: [EvidenceFile] = []
        for url in items {
            let fname = url.lastPathComponent
            let range = NSRange(fname.startIndex..., in: fname)
            guard let m = regex?.firstMatch(in: fname, range: range),
                  let numRange = Range(m.range(at: 1), in: fname),
                  let extRange = Range(m.range(at: 2), in: fname),
                  let num = Int(fname[numRange]) else { continue }
            result.append(EvidenceFile(url: url, prefix: prefix,
                                       number: num, ext: String(fname[extRange])))
        }
        return result.sorted { $0.number < $1.number }
    }

    /// 리넘버 후 일관되게 쓸 0 패딩 폭.
    static func width(files: [EvidenceFile], insertAt: Int) -> Int {
        guard !files.isEmpty else { return 3 }
        let existing = files.map { String($0.number).count }.max() ?? 3
        let needed = files
            .map { ($0.number >= insertAt ? $0.number + 1 : $0.number) }
            .map { String($0).count }.max() ?? existing
        return max(max(existing, max(needed, String(insertAt).count)), 3)
    }

    /// 삽입 위치 번호로 만든 파일명 (예: ec-003.png).
    static func name(prefix: String, number: Int, ext: String, width: Int) -> String {
        let dot = ext.isEmpty ? "" : ".\(ext)"
        return "\(prefix)\(String(format: "%0\(width)d", number))\(dot)"
    }

    /// insertAt 위치를 비우기 위해 number >= insertAt 인 파일을 +1. 패딩 폭도 일관되게 맞춤.
    static func plan(files: [EvidenceFile], insertAt: Int, prefix: String) -> [Rename] {
        guard !files.isEmpty else { return [] }
        let width = width(files: files, insertAt: insertAt)

        var renames: [Rename] = []
        for f in files {
            let newNum = f.number >= insertAt ? f.number + 1 : f.number
            let newName = name(prefix: prefix, number: newNum, ext: f.ext, width: width)
            if newName != f.name {
                renames.append(Rename(from: f.url, toName: newName, newNumber: newNum))
            }
        }
        return renames
    }

    /// 충돌 방지를 위해 번호 큰 것부터(내림차순) 이동.
    static func apply(_ renames: [Rename]) throws {
        let fm = FileManager.default
        for r in renames.sorted(by: { $0.newNumber > $1.newNumber }) {
            let dest = r.from.deletingLastPathComponent().appendingPathComponent(r.toName)
            try fm.moveItem(at: r.from, to: dest)
        }
    }
}

// MARK: - UI

final class AppState: ObservableObject {
    @Published var folder: URL?
    @Published var prefix: String = "ec-"
    @Published var files: [EvidenceFile] = []
    @Published var insertAt: Int = 1
    @Published var preview: [Rename] = []
    @Published var newFile: URL?
    @Published var status: String = "폴더를 선택하세요."

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            folder = url
            rescan()
        }
    }

    func chooseNewFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK { newFile = panel.url }
    }

    func rescan() {
        guard let folder else { return }
        files = Renumberer.scan(folder: folder, prefix: prefix)
        preview = []
        if files.isEmpty {
            status = "'\(prefix)숫자.확장자' 형식 파일이 없습니다."
        } else {
            let nums = files.map { $0.number }
            // 끝에 덧붙이기(append)도 가능하도록 max+1 까지 허용.
            status = "\(files.count)개 발견 (번호 \(nums.min()!)~\(nums.max()!))."
            insertAt = min(max(insertAt, nums.min()!), nums.max()! + 1)
        }
    }

    /// 새 파일이 들어갈 최종 이름 (예: ec-003.png).
    private var newFileTargetName: String? {
        guard let nf = newFile else { return nil }
        let w = Renumberer.width(files: files, insertAt: insertAt)
        return Renumberer.name(prefix: prefix, number: insertAt,
                               ext: nf.pathExtension, width: w)
    }

    func buildPreview() {
        preview = Renumberer.plan(files: files, insertAt: insertAt, prefix: prefix)
        var msg = ""
        if preview.isEmpty {
            msg = "\(insertAt)번 이상 파일이 없어 밀 게 없습니다."
        } else {
            msg = "\(preview.count)개가 밀립니다."
        }
        if let target = newFileTargetName {
            msg += " 새 파일 '\(newFile!.lastPathComponent)' → \(target)."
        } else {
            msg += " \(insertAt)번 자리가 비워집니다."
        }
        msg += " 확인 후 실행하세요."
        status = msg
    }

    func runApply() {
        guard let folder else { return }
        do {
            // 1) 기존 파일들 한 칸씩 밀기 (큰 번호부터)
            try Renumberer.apply(preview)
            // 2) 새 파일이 있으면 비워진 자리에 이름 바꿔 복사
            if let nf = newFile, let target = newFileTargetName {
                let dest = folder.appendingPathComponent(target)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: nf, to: dest)
                status = "완료. 새 파일을 \(target) 로 추가하고 나머지를 밀었습니다."
                newFile = nil
            } else {
                status = "완료. \(insertAt)번 자리가 비었습니다. 새 증거 파일을 넣으세요."
            }
            NSWorkspace.shared.open(folder)
            rescan()
        } catch {
            status = "오류: \(error.localizedDescription)"
        }
    }
}

struct ContentView: View {
    @StateObject private var s = AppState()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("EC 증거파일 리넘버").font(.title2).bold()

            HStack {
                Button("폴더 선택") { s.chooseFolder() }
                Text(s.folder?.path ?? "(미선택)")
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("접두어")
                TextField("예: ec-", text: $s.prefix).frame(width: 160)
                    .onSubmit { s.rescan() }
                    .onChange(of: s.prefix) { _ in s.rescan() }
                Text("→ \(s.prefix)001, \(s.prefix)002 …")
                    .font(.caption).foregroundStyle(.secondary)
                Button("다시 스캔") { s.rescan() }
            }

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading) {
                    Text("현재 파일 (\(s.files.count))").font(.caption).foregroundStyle(.secondary)
                    List(s.files) { f in
                        Text(f.name).font(.system(.body, design: .monospaced))
                    }.frame(width: 220, height: 240)
                }
                VStack(alignment: .leading) {
                    Text("변경 미리보기 (\(s.preview.count))").font(.caption).foregroundStyle(.secondary)
                    List(s.preview) { r in
                        Text("\(r.fromName)  →  \(r.toName)")
                            .font(.system(.caption, design: .monospaced))
                    }.frame(width: 300, height: 240)
                }
            }

            HStack {
                Button("새 파일 선택") { s.chooseNewFile() }
                Text(s.newFile?.lastPathComponent ?? "(선택 안 함 — 자리만 비움)")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if s.newFile != nil { Button("해제") { s.newFile = nil } }
            }

            HStack {
                Text("삽입 위치(번호)")
                TextField("", value: $s.insertAt, format: .number).frame(width: 60)
                Stepper("", value: $s.insertAt, in: 1...99999).labelsHidden()
                Button("미리보기") { s.buildPreview() }
                    .disabled(s.files.isEmpty && s.newFile == nil)
                Button("실행") { s.runApply() }
                    .disabled(s.preview.isEmpty && s.newFile == nil)
                    .keyboardShortcut(.defaultAction)
            }

            Text(s.status).font(.callout).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 580, minHeight: 460)
    }
}

// MARK: - Excel 이미지 삽입 화면

enum ExistingPolicy: String, CaseIterable, Identifiable { case overwrite = "덮어쓰기", skip = "건너뛰기", ask = "직접 선택"; var id: String { rawValue } }
enum SaveModeSel: String, CaseIterable, Identifiable { case backup = "백업(.bak) 후 저장", overwrite = "원본 덮어쓰기", saveAs = "다른 이름으로"; var id: String { rawValue } }

final class ExcelState: ObservableObject {
    @Published var xlsx: URL?
    @Published var folder: URL?
    @Published var sheetNames: [String] = []
    @Published var sheetIndex: Int = 0
    @Published var keyCol: String = "A"
    @Published var targetCol: String = "F"
    @Published var policy: ExistingPolicy = .ask
    @Published var saveMode: SaveModeSel = .backup
    @Published var fitToImage: Bool = false   // 셀을 이미지 크기에 맞춤
    @Published var maxDim: Int = 400          // 최대 px (0=원본)
    @Published var matches: [ImageMatch] = []
    @Published var unmatched: [URL] = []
    @Published var ecsNoImage: [String] = []
    @Published var status: String = "xlsx 파일과 이미지 폴더를 선택하세요."
    @Published var resultText: String = ""

    func chooseXlsx() {
        let p = NSOpenPanel(); p.canChooseFiles = true; p.canChooseDirectories = false
        p.allowedContentTypes = []; p.allowsMultipleSelection = false
        if p.runModal() == .OK {
            xlsx = p.url; matches = []; resultText = ""
            sheetIndex = 0
            if let url = xlsx {
                sheetNames = (try? XLSXImageInserter.sheetNames(of: url)) ?? []
                status = sheetNames.isEmpty ? "시트를 읽지 못했습니다." : "시트 \(sheetNames.count)개. 대상 시트를 선택하세요."
            }
        }
    }
    func chooseFolder() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = false
        if p.runModal() == .OK { folder = p.url; matches = []; resultText = "" }
    }

    func buildPreview() {
        guard let xlsx, let folder else { status = "xlsx와 폴더를 모두 선택하세요."; return }
        do {
            let plan = try XLSXImageInserter.buildPlan(xlsx: xlsx, keyCol: keyCol, targetCol: targetCol, imageFolder: folder, sheetIndex: sheetIndex)
            var ms = plan.matches
            for i in ms.indices {
                switch policy {
                case .overwrite: ms[i].include = true
                case .skip:      ms[i].include = !ms[i].hasExisting
                case .ask:       ms[i].include = true
                }
            }
            matches = ms; unmatched = plan.unmatchedImages; ecsNoImage = plan.ecsWithoutImage
            let existing = ms.filter { $0.hasExisting }.count
            status = "시트 '\(plan.sheetName)' · 매칭 \(ms.count)개" +
                     (existing > 0 ? " (기존 이미지 \(existing)개)" : "") +
                     " · 미매칭 이미지 \(unmatched.count) · 이미지없는 EC \(ecsNoImage.count)"
            resultText = ""
        } catch { status = "오류: \(error.localizedDescription)" }
    }

    func run() {
        guard let xlsx else { return }
        let mode: SaveMode
        switch saveMode {
        case .overwrite: mode = .overwrite
        case .backup:    mode = .backup
        case .saveAs:
            let sp = NSSavePanel(); sp.nameFieldStringValue = xlsx.deletingPathExtension().lastPathComponent + "_img.xlsx"
            guard sp.runModal() == .OK, let url = sp.url else { return }
            mode = .saveAs(url)
        }
        do {
            let res = try XLSXImageInserter.apply(xlsx: xlsx, keyCol: keyCol, targetCol: targetCol, matches: matches, saveMode: mode, sheetIndex: sheetIndex, fitToImage: fitToImage, maxDim: fitToImage ? maxDim : 0)
            var t = "성공 \(res.success) · 실패 \(res.failed)\n저장: \(res.outputURL?.lastPathComponent ?? "?")"
            for f in res.failures { t += "\n실패 \(f.ec): \(f.reason)" }
            resultText = t
            status = "완료."
            if let out = res.outputURL { NSWorkspace.shared.activateFileViewerSelecting([out]) }
        } catch { resultText = "오류: \(error.localizedDescription)" }
    }
}

struct ExcelImageView: View {
    @StateObject private var s = ExcelState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Excel EC 번호 기반 이미지 삽입").font(.title3).bold()

            HStack {
                Button("xlsx 선택") { s.chooseXlsx() }
                Text(s.xlsx?.lastPathComponent ?? "(미선택)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            HStack {
                Button("이미지 폴더") { s.chooseFolder() }
                Text(s.folder?.lastPathComponent ?? "(미선택)").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            HStack {
                Text("시트")
                Picker("", selection: $s.sheetIndex) {
                    ForEach(Array(s.sheetNames.enumerated()), id: \.offset) { i, name in Text(name).tag(i) }
                }.labelsHidden().frame(width: 200).disabled(s.sheetNames.isEmpty)
                Text(s.sheetNames.isEmpty ? "(xlsx 먼저 선택)" : "\(s.sheetNames.count)개").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("기준 열"); TextField("A", text: $s.keyCol).frame(width: 50)
                Text("이미지 열"); TextField("F", text: $s.targetCol).frame(width: 50)
                Text("기존 이미지"); Picker("", selection: $s.policy) { ForEach(ExistingPolicy.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden().frame(width: 110)
            }

            HStack {
                Toggle("셀을 이미지 크기에 맞춤", isOn: $s.fitToImage)
                if s.fitToImage {
                    Text("최대"); TextField("", value: $s.maxDim, format: .number).frame(width: 56); Text("px")
                } else {
                    Text("(끄면 이미지를 셀에 맞춰 채움)").font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("미리보기") { s.buildPreview() }.disabled(s.xlsx == nil || s.folder == nil)
                Picker("저장", selection: $s.saveMode) { ForEach(SaveModeSel.allCases) { Text($0.rawValue).tag($0) } }.frame(width: 220)
                Button("실행") { s.run() }.disabled(s.matches.filter { $0.include }.isEmpty).keyboardShortcut(.defaultAction)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading) {
                    Text("매칭 (체크된 항목만 삽입)").font(.caption).foregroundStyle(.secondary)
                    List {
                        ForEach($s.matches) { $m in
                            HStack {
                                Toggle("", isOn: $m.include).labelsHidden()
                                Text("\(m.ec)  →  \(s.targetCol)\(m.row)")
                                    .font(.system(.caption, design: .monospaced))
                                if m.hasExisting { Text("기존").font(.caption2).foregroundStyle(.orange) }
                            }
                        }
                    }.frame(width: 250, height: 180)
                }
                VStack(alignment: .leading) {
                    Text("미매칭 이미지 / 이미지없는 EC").font(.caption).foregroundStyle(.secondary)
                    List {
                        Section("미매칭 이미지 (\(s.unmatched.count))") {
                            ForEach(s.unmatched, id: \.self) { Text($0.lastPathComponent).font(.caption2) }
                        }
                        Section("이미지없는 EC (\(s.ecsNoImage.count))") {
                            ForEach(s.ecsNoImage, id: \.self) { Text($0).font(.caption2) }
                        }
                    }.frame(width: 250, height: 180)
                }
            }

            Text(s.status).font(.callout).foregroundStyle(.secondary)
            if !s.resultText.isEmpty {
                Text(s.resultText).font(.system(.caption, design: .monospaced))
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.1)).cornerRadius(6)
            }
        }
        .padding(20)
        .frame(minWidth: 580, minHeight: 520)
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            ContentView().tabItem { Text("파일 리넘버") }
            ExcelImageView().tabItem { Text("Excel 이미지 삽입") }
        }
        .frame(minWidth: 600, minHeight: 560)
    }
}

// MARK: - App entry

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// CLI 검증 모드: ECRenumber insert <xlsx> <keyCol> <targetCol> <imgFolder> <saveAsOut|->
if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "insert" {
    let a = CommandLine.arguments
    guard a.count >= 7 else { print("usage: insert <xlsx> <keyCol> <targetCol> <imgFolder> <out|->"); exit(2) }
    let xlsx = URL(fileURLWithPath: a[2]); let keyCol = a[3]; let targetCol = a[4]
    let folder = URL(fileURLWithPath: a[5]); let outArg = a[6]
    let sheetIdx = a.count >= 8 ? (Int(a[7]) ?? 0) : 0
    let fitMax = a.count >= 9 ? (Int(a[8]) ?? 0) : 0  // >0 이면 셀 맞춤 + 최대 px
    do {
        if a.count >= 8 && a[7] == "list" {
            for (i, n) in (try XLSXImageInserter.sheetNames(of: xlsx)).enumerated() { print("[\(i)] \(n)") }
            exit(0)
        }
        let plan = try XLSXImageInserter.buildPlan(xlsx: xlsx, keyCol: keyCol, targetCol: targetCol, imageFolder: folder, sheetIndex: sheetIdx)
        print("sheet=\(plan.sheetName) matched=\(plan.matches.count) unmatchedImg=\(plan.unmatchedImages.count) ecNoImg=\(plan.ecsWithoutImage.count)")
        for m in plan.matches { print("  match ec=\(m.ec) row=\(m.row) existing=\(m.hasExisting)") }
        let save: SaveMode = (outArg == "-") ? .overwrite : .saveAs(URL(fileURLWithPath: outArg))
        let res = try XLSXImageInserter.apply(xlsx: xlsx, keyCol: keyCol, targetCol: targetCol, matches: plan.matches, saveMode: save, sheetIndex: sheetIdx, fitToImage: fitMax > 0, maxDim: fitMax)
        print("success=\(res.success) failed=\(res.failed) out=\(res.outputURL?.path ?? "?")")
        for f in res.failures { print("  FAIL \(f.ec): \(f.reason)") }
        exit(res.failed == 0 ? 0 : 1)
    } catch { print("ERROR: \(error.localizedDescription)"); exit(3) }
}

let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate

let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
    styleMask: [.titled, .closable, .miniaturizable, .resizable],
    backing: .buffered, defer: false
)
window.title = "EC Renumber"
window.setContentSize(NSSize(width: 620, height: 580))
window.center()
window.contentView = NSHostingView(rootView: RootView())
window.makeKeyAndOrderFront(nil)

app.run()
