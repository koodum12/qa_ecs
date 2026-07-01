import Foundation

// MARK: - Public data types

/// 한 EC 행과 이미지의 매칭.
struct ImageMatch: Identifiable {
    let id = UUID()
    let ec: String          // 키 열 셀 값
    let row: Int            // 1-based 시트 행 번호
    let imageURL: URL
    var hasExisting: Bool   // 대상 열에 이미 이미지가 있는지
    var include: Bool = true // 실행에 포함할지 (정책/사용자 선택 반영)
}

struct InsertPlan {
    var matches: [ImageMatch] = []
    var unmatchedImages: [URL] = []   // 폴더엔 있으나 엑셀 키 열에 없음
    var ecsWithoutImage: [String] = [] // 엑셀엔 있으나 이미지 없음
    var sheetName: String = ""
}

enum SaveMode {
    case overwrite          // 원본 덮어쓰기
    case saveAs(URL)        // 다른 이름으로 저장
    case backup             // .bak 생성 후 원본 덮어쓰기
}

struct InsertResult {
    var success: Int = 0
    var failed: Int = 0
    var failures: [(ec: String, reason: String)] = []
    var outputURL: URL?
}

enum XLSXError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

// MARK: - Engine

enum XLSXImageInserter {

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "gif", "bmp", "tif", "tiff"]

    // ---- shell helper ----
    @discardableResult
    private static func sh(_ launch: String, _ args: [String], cwd: URL? = nil) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launch)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        p.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let out = String(data: data, encoding: .utf8) ?? ""
        if p.terminationStatus != 0 {
            throw XLSXError.message("\(launch) 실패(코드 \(p.terminationStatus)): \(out)")
        }
        return out
    }

    // ---- column letter <-> index (0-based) ----
    static func colToIndex(_ letters: String) -> Int {
        var n = 0
        for c in letters.uppercased().unicodeScalars where c.value >= 65 && c.value <= 90 {
            n = n * 26 + Int(c.value - 64)
        }
        return n - 1
    }
    static func indexToCol(_ idx: Int) -> String {
        var n = idx + 1, s = ""
        while n > 0 { let r = (n - 1) % 26; s = String(UnicodeScalar(65 + r)!) + s; n = (n - 1) / 26 }
        return s
    }

    // ---- xml helpers ----
    private static func unescapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
         .replacingOccurrences(of: "&lt;", with: "<")
         .replacingOccurrences(of: "&gt;", with: ">")
         .replacingOccurrences(of: "&quot;", with: "\"")
         .replacingOccurrences(of: "&apos;", with: "'")
    }
    private static func escapeXMLAttr(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }
    private static func matches(_ pattern: String, _ text: String, options: NSRegularExpression.Options = [.dotMatchesLineSeparators]) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { i in
                let r = m.range(at: i)
                return r.location == NSNotFound ? "" : ns.substring(with: r)
            }
        }
    }
    private static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // ---- workbook structure ----
    /// 한 <sheet> 요소에서 속성을 뽑아 (이름, r:id) 반환.
    private static func attr(_ name: String, _ tag: String) -> String? {
        matches("\\b\(name)=\"([^\"]*)\"", tag).first?[1]
    }

    /// 워크북의 모든 시트를 문서(표시) 순서대로 반환. path는 xl/ 기준 루트 상대경로.
    static func listSheets(in dir: URL) throws -> [(path: String, name: String)] {
        let wbURL = dir.appendingPathComponent("xl/workbook.xml")
        let wb = (try? String(contentsOf: wbURL, encoding: .utf8)) ?? ""
        let relsURL = dir.appendingPathComponent("xl/_rels/workbook.xml.rels")
        let rels = (try? String(contentsOf: relsURL, encoding: .utf8)) ?? ""

        var result: [(String, String)] = []
        for s in matches("<sheet\\b[^>]*/>", wb) {
            let tag = s[0]
            guard let name = attr("name", tag), let rid = attr("r:id", tag) else { continue }
            guard let rm = matches("<Relationship[^>]*Id=\"\(NSRegularExpression.escapedPattern(for: rid))\"[^>]*Target=\"([^\"]+)\"", rels).first
                ?? matches("<Relationship[^>]*Target=\"([^\"]+)\"[^>]*Id=\"\(NSRegularExpression.escapedPattern(for: rid))\"", rels).first else { continue }
            var target = rm[1]
            if target.hasPrefix("/") { target = String(target.dropFirst()) }
            else { target = "xl/" + target }
            result.append((target, name))
        }
        if result.isEmpty { throw XLSXError.message("workbook.xml에서 시트를 찾지 못했습니다.") }
        return result
    }

    private static func sheet(in dir: URL, index: Int) throws -> (path: String, name: String) {
        let sheets = try listSheets(in: dir)
        guard index >= 0 && index < sheets.count else { throw XLSXError.message("시트 인덱스(\(index)) 범위 초과 (시트 \(sheets.count)개).") }
        return sheets[index]
    }

    /// GUI용: 시트 이름 목록만 빠르게 조회.
    static func sheetNames(of xlsx: URL) throws -> [String] {
        let tmp = try unzipToTemp(xlsx)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try listSheets(in: tmp).map { $0.name }
    }

    private static func loadSharedStrings(in dir: URL) -> [String] {
        let url = dir.appendingPathComponent("xl/sharedStrings.xml")
        guard let xml = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return matches("<si\\b[^>]*>(.*?)</si>", xml).map { si in
            let inner = si[1]
            let parts = matches("<t\\b[^>]*>(.*?)</t>", inner).map { unescapeXML($0[1]) }
            return parts.joined()
        }
    }

    /// 키 열의 (정규화값 -> 첫 행번호) 와 (원본값 목록).
    private static func keyColumnValues(sheetXML: String, keyCol: String, shared: [String]) -> (map: [String: Int], all: [(value: String, row: Int)]) {
        let keyIdx = colToIndex(keyCol)
        var map: [String: Int] = [:]
        var all: [(String, Int)] = []
        for c in matches("<c\\s+r=\"([A-Z]+)(\\d+)\"([^>]*)(?:/>|>(.*?)</c>)", sheetXML) {
            let colLetters = c[1]
            guard colToIndex(colLetters) == keyIdx else { continue }
            guard let row = Int(c[2]) else { continue }
            let attrs = c[3]
            let inner = c.count > 4 ? c[4] : ""
            var value = ""
            let t = matches("\\bt=\"([^\"]+)\"", attrs).first?[1] ?? ""
            switch t {
            case "s":
                if let v = matches("<v>(.*?)</v>", inner).first?[1], let i = Int(v), i < shared.count { value = shared[i] }
            case "inlineStr":
                value = matches("<t\\b[^>]*>(.*?)</t>", inner).map { unescapeXML($0[1]) }.joined()
            default:
                if let v = matches("<v>(.*?)</v>", inner).first?[1] { value = unescapeXML(v) }
            }
            value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            all.append((value, row))
            let key = normalize(value)
            if map[key] == nil { map[key] = row }
        }
        return (map, all)
    }

    /// 기존 drawing에서 대상 열에 이미지가 있는 행(1-based) 집합.
    private static func existingImageRows(sheetDir: URL, sheetXML: String, sheetPath: String, targetCol: String) -> Set<Int> {
        let targetIdx = colToIndex(targetCol)
        guard let rid = matches("<drawing\\s+r:id=\"([^\"]+)\"", sheetXML).first?[1] else { return [] }
        let sheetName = (sheetPath as NSString).lastPathComponent
        let relsURL = sheetDir.appendingPathComponent("xl/worksheets/_rels/\(sheetName).rels")
        guard let rels = try? String(contentsOf: relsURL, encoding: .utf8),
              let tgt = matches("<Relationship[^>]*Id=\"\(NSRegularExpression.escapedPattern(for: rid))\"[^>]*Target=\"([^\"]+)\"", rels).first?[1]
        else { return [] }
        var drawingPath = tgt
        if drawingPath.hasPrefix("/") { drawingPath = String(drawingPath.dropFirst()) }
        else { drawingPath = "xl/worksheets/" + drawingPath } // ../drawings/..
        // normalize ../ 처리
        drawingPath = (URL(fileURLWithPath: "/" + drawingPath).standardizedFileURL.path as String)
        drawingPath = String(drawingPath.dropFirst()) // remove leading /
        let drawURL = sheetDir.appendingPathComponent(drawingPath)
        guard let draw = try? String(contentsOf: drawURL, encoding: .utf8) else { return [] }
        var rows = Set<Int>()
        for anchor in allAnchors(draw) {
            guard let col = matches("<xdr:from>.*?<xdr:col>(\\d+)</xdr:col>", anchor).first?[1].toInt,
                  let r = matches("<xdr:from>.*?<xdr:row>(\\d+)</xdr:row>", anchor).first?[1].toInt else { continue }
            if col == targetIdx { rows.insert(r + 1) }
        }
        return rows
    }

    /// one/two CellAnchor 블록 전체를 추출.
    private static func allAnchors(_ draw: String) -> [String] {
        matches("<xdr:twoCellAnchor\\b.*?</xdr:twoCellAnchor>", draw).map { $0[0] }
        + matches("<xdr:oneCellAnchor\\b.*?</xdr:oneCellAnchor>", draw).map { $0[0] }
    }

    // ---- public: build plan ----
    static func buildPlan(xlsx: URL, keyCol: String, targetCol: String, imageFolder: URL, sheetIndex: Int = 0) throws -> InsertPlan {
        let tmp = try unzipToTemp(xlsx)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let (sheetPath, sheetName) = try sheet(in: tmp, index: sheetIndex)
        let sheetXML = (try? String(contentsOf: tmp.appendingPathComponent(sheetPath), encoding: .utf8)) ?? ""
        let shared = loadSharedStrings(in: tmp)
        let (keyMap, _) = keyColumnValues(sheetXML: sheetXML, keyCol: keyCol, shared: shared)
        let existingRows = existingImageRows(sheetDir: tmp, sheetXML: sheetXML, sheetPath: sheetPath, targetCol: targetCol)

        // 폴더 이미지 스캔
        let files = (try? FileManager.default.contentsOfDirectory(at: imageFolder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let images = files.filter { imageExtensions.contains($0.pathExtension.lowercased()) }

        var plan = InsertPlan()
        plan.sheetName = sheetName
        var matchedKeys = Set<String>()
        for img in images.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let stem = normalize(img.deletingPathExtension().lastPathComponent)
            if let row = keyMap[stem] {
                plan.matches.append(ImageMatch(ec: img.deletingPathExtension().lastPathComponent,
                                               row: row, imageURL: img,
                                               hasExisting: existingRows.contains(row)))
                matchedKeys.insert(stem)
            } else {
                plan.unmatchedImages.append(img)
            }
        }
        plan.ecsWithoutImage = keyMap.keys.filter { !matchedKeys.contains($0) }
            .map { k in keyMap.first(where: { normalize($0.key) == k })?.key ?? k }
            .sorted()
        plan.matches.sort { $0.row < $1.row }
        return plan
    }

    // ---- unzip / rezip ----
    private static func unzipToTemp(_ xlsx: URL) throws -> URL {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ecx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        try sh("/usr/bin/unzip", ["-o", "-q", xlsx.path, "-d", tmp.path])
        return tmp
    }

    private static func rezip(from dir: URL, to out: URL) throws {
        if FileManager.default.fileExists(atPath: out.path) {
            try FileManager.default.removeItem(at: out)
        }
        // [Content_Types].xml 을 먼저 넣고 나머지를 추가 (호환성)
        try sh("/usr/bin/zip", ["-X", "-q", out.path, "[Content_Types].xml"], cwd: dir)
        try sh("/usr/bin/zip", ["-rX", "-q", out.path, ".", "-x", "[Content_Types].xml"], cwd: dir)
    }

    // ---- image normalization (HEIC 등 → png) ----
    private static func prepareImage(_ src: URL, into mediaDir: URL, index: Int) throws -> (filename: String, ext: String) {
        let ext = src.pathExtension.lowercased()
        if ext == "heic" || ext == "tif" || ext == "tiff" || ext == "bmp" {
            let name = "image\(index).png"
            let dst = mediaDir.appendingPathComponent(name)
            try sh("/usr/bin/sips", ["-s", "format", "png", src.path, "--out", dst.path])
            return (name, "png")
        } else {
            let normExt = (ext == "jpeg") ? "jpeg" : ext
            let name = "image\(index).\(normExt)"
            try FileManager.default.copyItem(at: src, to: mediaDir.appendingPathComponent(name))
            return (name, normExt)
        }
    }

    // ---- public: apply ----
    static func apply(xlsx: URL, keyCol: String, targetCol: String,
                      matches matchList: [ImageMatch], saveMode: SaveMode, sheetIndex: Int = 0,
                      fitToImage: Bool = false, maxDim: Int = 0) throws -> InsertResult {
        var result = InsertResult()
        let active = matchList.filter { $0.include }
        guard !active.isEmpty else { throw XLSXError.message("삽입할 이미지가 없습니다.") }

        let tmp = try unzipToTemp(xlsx)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let (sheetPath, _) = try sheet(in: tmp, index: sheetIndex)
        let sheetURL = tmp.appendingPathComponent(sheetPath)
        var sheetXML = try String(contentsOf: sheetURL, encoding: .utf8)
        let sheetFileName = (sheetPath as NSString).lastPathComponent
        let targetIdx = colToIndex(targetCol)

        // media 디렉터리
        let mediaDir = tmp.appendingPathComponent("xl/media")
        try? FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        var mediaIndex = (existingMaxIndex(in: mediaDir, prefix: "image")) + 1

        // 기존 drawing 탐색 (없으면 새로 생성)
        let drawingInfo = try ensureDrawing(tmp: tmp, sheetURL: sheetURL, sheetXML: &sheetXML, sheetFileName: sheetFileName)
        let drawURL = tmp.appendingPathComponent(drawingInfo.path)
        var drawXML = try String(contentsOf: drawURL, encoding: .utf8)
        let drawRelsURL = tmp.appendingPathComponent(drawingInfo.relsPath)
        var drawRels = (try? String(contentsOf: drawRelsURL, encoding: .utf8)) ?? emptyRels()

        var nextRId = (existingMaxRId(drawRels)) + 1
        var nextShapeId = (existingMaxShapeId(drawXML)) + 1

        // 덮어쓸 대상 행의 기존 앵커 제거
        let overwriteRows = Set(active.filter { $0.hasExisting }.map { $0.row })
        if !overwriteRows.isEmpty {
            drawXML = removeAnchors(drawXML, targetCol: targetIdx, rows: overwriteRows)
        }

        var newAnchors = ""
        var newRels = ""
        var usedExts = Set<String>()
        var rowHeights: [Int: Double] = [:]   // 1-based 행 -> 포인트
        var maxColPx = 0                       // 열 너비용 최대 이미지 폭

        for m in active {
            do {
                let (fname, ext) = try prepareImage(m.imageURL, into: mediaDir, index: mediaIndex)
                usedExts.insert(ext)
                let rId = "rId\(nextRId)"
                newRels += "<Relationship Id=\"\(rId)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/image\" Target=\"../media/\(fname)\"/>"

                if fitToImage, let px = imagePixelSize(m.imageURL) {
                    let (w, h) = scaledSize(px.w, px.h, maxDim: maxDim)
                    newAnchors += oneCellAnchorXML(col: targetIdx, row: m.row - 1,
                                                   cx: w * emuPerPixel, cy: h * emuPerPixel,
                                                   rId: rId, shapeId: nextShapeId, name: m.ec)
                    rowHeights[m.row] = pxToRowHeight(h)
                    maxColPx = max(maxColPx, w)
                } else {
                    newAnchors += anchorXML(col: targetIdx, row: m.row - 1, rId: rId, shapeId: nextShapeId, name: m.ec)
                }
                nextRId += 1; nextShapeId += 1; mediaIndex += 1
                result.success += 1
            } catch {
                result.failed += 1
                result.failures.append((m.ec, error.localizedDescription))
            }
        }

        // 셀 맞춤: 행 높이/열 너비 조정
        if fitToImage {
            for (row, pts) in rowHeights { sheetXML = setRowHeight(sheetXML, row: row, points: pts) }
            if maxColPx > 0 { sheetXML = setColWidth(sheetXML, colNum: targetIdx + 1, width: pxToColWidth(maxColPx)) }
        }

        // drawing xml 에 앵커 추가
        drawXML = drawXML.replacingOccurrences(of: "</xdr:wsDr>", with: newAnchors + "</xdr:wsDr>")
        try drawXML.write(to: drawURL, atomically: true, encoding: .utf8)
        // drawing rels 추가
        drawRels = drawRels.replacingOccurrences(of: "</Relationships>", with: newRels + "</Relationships>")
        try FileManager.default.createDirectory(at: drawRelsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try drawRels.write(to: drawRelsURL, atomically: true, encoding: .utf8)
        // sheet xml 저장 (drawing 참조가 추가됐을 수 있음)
        try sheetXML.write(to: sheetURL, atomically: true, encoding: .utf8)
        // content types 갱신
        try updateContentTypes(tmp: tmp, drawingPartName: "/" + drawingInfo.path, imageExts: usedExts)

        // 저장
        let outURL = try resolveOutput(xlsx: xlsx, saveMode: saveMode)
        try rezip(from: tmp, to: outURL)
        result.outputURL = outURL
        return result
    }

    // ---- drawing 생성/연결 ----
    private struct DrawingInfo { let path: String; let relsPath: String }

    private static func ensureDrawing(tmp: URL, sheetURL: URL, sheetXML: inout String, sheetFileName: String) throws -> DrawingInfo {
        // 이미 연결돼 있으면 그 경로 사용
        if let rid = matches("<drawing\\s+r:id=\"([^\"]+)\"", sheetXML).first?[1] {
            let relsURL = tmp.appendingPathComponent("xl/worksheets/_rels/\(sheetFileName).rels")
            if let rels = try? String(contentsOf: relsURL, encoding: .utf8),
               let tgt = matches("<Relationship[^>]*Id=\"\(NSRegularExpression.escapedPattern(for: rid))\"[^>]*Target=\"([^\"]+)\"", rels).first?[1] {
                var dp = tgt.hasPrefix("/") ? String(tgt.dropFirst()) : "xl/worksheets/" + tgt
                dp = String((URL(fileURLWithPath: "/" + dp).standardizedFileURL.path).dropFirst())
                let dname = (dp as NSString).lastPathComponent
                return DrawingInfo(path: dp, relsPath: "xl/drawings/_rels/\(dname).rels")
            }
        }
        // 새 drawing 생성
        let drawingsDir = tmp.appendingPathComponent("xl/drawings")
        try? FileManager.default.createDirectory(at: drawingsDir, withIntermediateDirectories: true)
        let dIndex = existingMaxIndex(in: drawingsDir, prefix: "drawing", ext: "xml") + 1
        let dName = "drawing\(dIndex).xml"
        let dPath = "xl/drawings/\(dName)"
        // 빈 drawing
        let empty = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n" +
            "<xdr:wsDr xmlns:xdr=\"http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing\" " +
            "xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" " +
            "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"></xdr:wsDr>"
        try empty.write(to: drawingsDir.appendingPathComponent(dName), atomically: true, encoding: .utf8)

        // sheet rels 에 drawing 관계 추가
        let sheetRelsDir = tmp.appendingPathComponent("xl/worksheets/_rels")
        try? FileManager.default.createDirectory(at: sheetRelsDir, withIntermediateDirectories: true)
        let sheetRelsURL = sheetRelsDir.appendingPathComponent("\(sheetFileName).rels")
        var sheetRels = (try? String(contentsOf: sheetRelsURL, encoding: .utf8)) ?? emptyRels()
        let newRId = "rId\(existingMaxRId(sheetRels) + 1)"
        let rel = "<Relationship Id=\"\(newRId)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/drawing\" Target=\"../drawings/\(dName)\"/>"
        sheetRels = sheetRels.replacingOccurrences(of: "</Relationships>", with: rel + "</Relationships>")
        try sheetRels.write(to: sheetRelsURL, atomically: true, encoding: .utf8)

        // worksheet 루트에 xmlns:r 선언이 없으면 추가 (openpyxl 등은 미선언)
        if !sheetXML.contains("xmlns:r=") {
            let nsR = "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" "
            if sheetXML.contains("<worksheet ") {
                if let range = sheetXML.range(of: "<worksheet ") {
                    sheetXML.replaceSubrange(range, with: "<worksheet " + nsR)
                }
            } else if let range = sheetXML.range(of: "<worksheet>") {
                sheetXML.replaceSubrange(range, with: "<worksheet " + nsR + ">")
            }
        }
        // sheet xml 에 <drawing/> 추가 (</worksheet> 직전)
        sheetXML = sheetXML.replacingOccurrences(of: "</worksheet>", with: "<drawing r:id=\"\(newRId)\"/></worksheet>")

        return DrawingInfo(path: dPath, relsPath: "xl/drawings/_rels/\(dName).rels")
    }

    // ---- helpers ----
    private static func emptyRels() -> String {
        "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"></Relationships>"
    }

    private static func existingMaxIndex(in dir: URL, prefix: String, ext: String? = nil) -> Int {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var maxN = 0
        for f in items {
            var name = f
            if let ext { guard name.hasSuffix("." + ext) else { continue }; name = String(name.dropLast(ext.count + 1)) }
            else { name = (f as NSString).deletingPathExtension }
            if name.hasPrefix(prefix), let n = Int(name.dropFirst(prefix.count)) { maxN = max(maxN, n) }
        }
        return maxN
    }
    private static func existingMaxRId(_ rels: String) -> Int {
        matches("Id=\"rId(\\d+)\"", rels).compactMap { Int($0[1]) }.max() ?? 0
    }
    private static func existingMaxShapeId(_ draw: String) -> Int {
        matches("<xdr:cNvPr\\s+id=\"(\\d+)\"", draw).compactMap { Int($0[1]) }.max() ?? 0
    }

    private static func removeAnchors(_ draw: String, targetCol: Int, rows: Set<Int>) -> String {
        var result = draw
        for anchor in allAnchors(draw) {
            guard let col = matches("<xdr:from>.*?<xdr:col>(\\d+)</xdr:col>", anchor).first?[1].toInt,
                  let r = matches("<xdr:from>.*?<xdr:row>(\\d+)</xdr:row>", anchor).first?[1].toInt else { continue }
            if col == targetCol && rows.contains(r + 1) {
                result = result.replacingOccurrences(of: anchor, with: "")
            }
        }
        return result
    }

    // ---- 셀을 이미지에 맞추기 ----
    private static let emuPerPixel = 9525

    static func imagePixelSize(_ url: URL) -> (w: Int, h: Int)? {
        guard let out = try? sh("/usr/bin/sips", ["-g", "pixelWidth", "-g", "pixelHeight", url.path]) else { return nil }
        guard let w = matches("pixelWidth:\\s*(\\d+)", out).first?[1].toInt,
              let h = matches("pixelHeight:\\s*(\\d+)", out).first?[1].toInt else { return nil }
        return (w, h)
    }

    /// maxDim>0 이면 긴 변을 maxDim 픽셀로 축소(비율 유지).
    private static func scaledSize(_ w: Int, _ h: Int, maxDim: Int) -> (w: Int, h: Int) {
        guard maxDim > 0 else { return (w, h) }
        let m = max(w, h)
        guard m > maxDim else { return (w, h) }
        let f = Double(maxDim) / Double(m)
        return (max(1, Int((Double(w) * f).rounded())), max(1, Int((Double(h) * f).rounded())))
    }

    /// 픽셀 → Excel 열 너비(문자 단위, Calibri 11 기준 근사).
    private static func pxToColWidth(_ px: Int) -> Double { max(1.0, (Double(px) - 5.0) / 7.0) }
    /// 픽셀 → 행 높이(포인트, 96dpi 기준).
    private static func pxToRowHeight(_ px: Int) -> Double { Double(px) * 0.75 }

    private static func num(_ d: Double) -> String { String(format: "%.4f", d) }

    private static func oneCellAnchorXML(col: Int, row: Int, cx: Int, cy: Int, rId: String, shapeId: Int, name: String) -> String {
        let safeName = escapeXMLAttr("EC \(name)")
        return """
        <xdr:oneCellAnchor>\
        <xdr:from><xdr:col>\(col)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(row)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>\
        <xdr:ext cx="\(cx)" cy="\(cy)"/>\
        <xdr:pic>\
        <xdr:nvPicPr><xdr:cNvPr id="\(shapeId)" name="\(safeName)"/><xdr:cNvPicPr><a:picLocks noChangeAspect="1"/></xdr:cNvPicPr></xdr:nvPicPr>\
        <xdr:blipFill><a:blip r:embed="\(rId)"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>\
        <xdr:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr>\
        </xdr:pic><xdr:clientData/></xdr:oneCellAnchor>
        """
    }

    /// 특정 행에 ht/customHeight 설정(있으면 교체).
    /// 주의: customHeight 를 먼저 제거하고, ht 제거는 앞에 공백을 요구해
    /// "customHeight" 내부의 'ht' 를 잘못 매칭하지 않도록 한다.
    private static func setRowHeight(_ xml: String, row: Int, points: Double) -> String {
        func rebuild(_ attrs: String) -> String {
            var a = attrs
            a = matchReplace(a, "\\s+customHeight=\"[^\"]*\"", "")
            a = matchReplace(a, "\\s+ht=\"[^\"]*\"", "")
            return "<row r=\"\(row)\"\(a) ht=\"\(num(points))\" customHeight=\"1\">"
        }
        // 자기닫힘 행: <row r="R" .../>
        if let m = matches("<row r=\"\(row)\"([^>]*)/>", xml).first {
            let clean = String(m[1])
            let replacement = rebuild(clean).replacingOccurrences(of: ">", with: "/>")
            return xml.replacingOccurrences(of: m[0], with: replacement)
        }
        // 일반 행: <row r="R" ...>
        if let m = matches("<row r=\"\(row)\"([^>]*[^/])>", xml).first ?? matches("<row r=\"\(row)\"()>", xml).first {
            return xml.replacingOccurrences(of: m[0], with: rebuild(m[1]))
        }
        return xml
    }

    private static func attrInt(_ name: String, _ attrs: String) -> Int? {
        matches("\\b\(name)=\"(\\d+)\"", attrs).first?[1].toInt
    }

    /// 대상 열(1-based colNum)에 너비 설정.
    /// 기존 <col> 항목을 파싱해 colNum 을 덮는 범위는 분할하고, 새 항목을 추가한 뒤
    /// min 오름차순·비중첩으로 재배열한다(Excel 스키마 요구사항).
    private static func setColWidth(_ xml: String, colNum: Int, width: Double) -> String {
        struct ColEntry { var min: Int; var max: Int; var rest: String }
        var entries: [ColEntry] = []
        var existingBlock: String?

        if let block = matches("<cols>(.*?)</cols>", xml).first {
            existingBlock = block[0]
            for c in matches("<col\\b([^>]*)/>", block[1]) {
                let a = c[1]
                guard let mn = attrInt("min", a), let mx = attrInt("max", a) else { continue }
                var rest = a
                rest = matchReplace(rest, "\\s*\\bmin=\"[^\"]*\"", "")
                rest = matchReplace(rest, "\\s*\\bmax=\"[^\"]*\"", "")
                rest = rest.trimmingCharacters(in: .whitespaces)
                entries.append(ColEntry(min: mn, max: mx, rest: rest))
            }
        }

        // colNum 을 덮는 기존 범위 분할 (colNum 자체는 새 항목으로 대체)
        var rebuilt: [ColEntry] = []
        for e in entries {
            if e.min <= colNum && colNum <= e.max {
                if e.min <= colNum - 1 { rebuilt.append(ColEntry(min: e.min, max: colNum - 1, rest: e.rest)) }
                if colNum + 1 <= e.max { rebuilt.append(ColEntry(min: colNum + 1, max: e.max, rest: e.rest)) }
            } else {
                rebuilt.append(e)
            }
        }
        rebuilt.append(ColEntry(min: colNum, max: colNum, rest: "width=\"\(num(width))\" customWidth=\"1\""))
        rebuilt.sort { $0.min < $1.min }

        let inner = rebuilt.map { e -> String in
            let extra = e.rest.isEmpty ? "" : " " + e.rest
            return "<col min=\"\(e.min)\" max=\"\(e.max)\"\(extra)/>"
        }.joined()
        let colsBlock = "<cols>\(inner)</cols>"

        if let existingBlock {
            return xml.replacingOccurrences(of: existingBlock, with: colsBlock)
        } else if let r = xml.range(of: "<sheetData") {
            var result = xml
            result.replaceSubrange(r, with: colsBlock + "<sheetData")
            return result
        }
        return xml
    }

    private static func matchReplace(_ s: String, _ pattern: String, _ repl: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: repl)
    }

    private static func anchorXML(col: Int, row: Int, rId: String, shapeId: Int, name: String) -> String {
        let safeName = escapeXMLAttr("EC \(name)")
        return """
        <xdr:twoCellAnchor editAs="twoCell">\
        <xdr:from><xdr:col>\(col)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(row)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from>\
        <xdr:to><xdr:col>\(col + 1)</xdr:col><xdr:colOff>0</xdr:colOff><xdr:row>\(row + 1)</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to>\
        <xdr:pic>\
        <xdr:nvPicPr><xdr:cNvPr id="\(shapeId)" name="\(safeName)"/><xdr:cNvPicPr><a:picLocks noChangeAspect="0"/></xdr:cNvPicPr></xdr:nvPicPr>\
        <xdr:blipFill><a:blip r:embed="\(rId)"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill>\
        <xdr:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="0" cy="0"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr>\
        </xdr:pic><xdr:clientData/></xdr:twoCellAnchor>
        """
    }

    private static func updateContentTypes(tmp: URL, drawingPartName: String, imageExts: Set<String>) throws {
        let url = tmp.appendingPathComponent("[Content_Types].xml")
        var ct = try String(contentsOf: url, encoding: .utf8)
        let extType: [String: String] = ["png": "image/png", "jpeg": "image/jpeg", "jpg": "image/jpeg", "gif": "image/gif"]
        for ext in imageExts {
            if ct.range(of: "Extension=\"\(ext)\"") == nil {
                let type = extType[ext] ?? "application/octet-stream"
                ct = ct.replacingOccurrences(of: "</Types>", with: "<Default Extension=\"\(ext)\" ContentType=\"\(type)\"/></Types>")
            }
        }
        if ct.range(of: "PartName=\"\(drawingPartName)\"") == nil {
            ct = ct.replacingOccurrences(of: "</Types>", with: "<Override PartName=\"\(drawingPartName)\" ContentType=\"application/vnd.openxmlformats-officedocument.drawing+xml\"/></Types>")
        }
        try ct.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func resolveOutput(xlsx: URL, saveMode: SaveMode) throws -> URL {
        switch saveMode {
        case .overwrite:
            return xlsx
        case .saveAs(let url):
            return url
        case .backup:
            let bak = xlsx.deletingPathExtension().appendingPathExtension("bak.xlsx")
            if FileManager.default.fileExists(atPath: bak.path) { try? FileManager.default.removeItem(at: bak) }
            try FileManager.default.copyItem(at: xlsx, to: bak)
            return xlsx
        }
    }
}

private extension String {
    var toInt: Int? { Int(self) }
}
