import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct TestFailure: Error, CustomStringConvertible {
  let description: String
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
  if try !condition() { throw TestFailure(description: message) }
}

// テストでは実際の環境設定ファイルへ書き込まない。
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
  private var values: [String: Any] = [:]
  override func integer(forKey defaultName: String) -> Int { values[defaultName] as? Int ?? 0 }
  override func bool(forKey defaultName: String) -> Bool { values[defaultName] as? Bool ?? false }
  override func object(forKey defaultName: String) -> Any? { values[defaultName] }
  override func set(_ value: Int, forKey defaultName: String) { values[defaultName] = value }
  override func set(_ value: Bool, forKey defaultName: String) { values[defaultName] = value }
}

@main
struct ReducerTests {
  static let manager = FileManager.default
  static let tool = ArchiveTool.bundled
  static let settings = ReductionSettings(longEdge: 200, jpegQuality: 85, forceJPEG: false)

  static func root() throws -> URL {
    let url = manager.temporaryDirectory.appendingPathComponent("ReducerTests-" + UUID().uuidString)
    try manager.createDirectory(at: url, withIntermediateDirectories: false)
    return url
  }

  static func image(
    _ url: URL, width: Int, height: Int, type: UTType, count: Int = 1, orientation: Int = 1
  ) throws {
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // 細かな色の変化を入れて、品質設定による再エンコードの差を検出する。
    for y in 0..<height {
      for x in stride(from: 0, to: width, by: 5) {
        context.setFillColor(
          CGColor(
            red: CGFloat((x * 37 + y * 7) % 255) / 255,
            green: CGFloat((x * 11 + y * 23) % 255) / 255,
            blue: CGFloat((x * 19 + y * 3) % 255) / 255, alpha: 0.75))
        context.fill(CGRect(x: x, y: y, width: 5, height: 1))
      }
    }
    let pixels = context.makeImage()!
    let destination = CGImageDestinationCreateWithURL(
      url as CFURL, type.identifier as CFString, count, nil)!
    for _ in 0..<count {
      CGImageDestinationAddImage(
        destination, pixels,
        [
          kCGImagePropertyOrientation: orientation,
          kCGImageDestinationLossyCompressionQuality: 1.0,
        ] as CFDictionary)
    }
    try expect(CGImageDestinationFinalize(destination), "画像フィクスチャの作成に失敗")
  }

  static func properties(_ url: URL) throws -> (String, Int, Int, Int) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let type = CGImageSourceGetType(source),
      let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = p[kCGImagePropertyPixelWidth] as? Int,
      let height = p[kCGImagePropertyPixelHeight] as? Int
    else {
      throw TestFailure(description: "画像の検証に失敗：\(url.path)")
    }
    return (type as String, width, height, p[kCGImagePropertyOrientation] as? Int ?? 1)
  }

  static func archive(_ folder: URL, at output: URL, type: String, logs: URL, extra: [String] = [])
    throws
  {
    _ = try tool.run(
      ["a", "-t" + type] + extra + ["--", output.path, "."], in: folder, logDirectory: logs)
  }

  // 生の名前・文字コード・Unicode拡張名を指定して、実アーカイブを検証する。
  static func rawZIP(_ url: URL, entries: [(name: Data, flags: UInt16, unicode: String?)]) throws {
    func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
      var little = value.littleEndian
      withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
    func crc(_ data: Data) -> UInt32 {
      var value: UInt32 = 0xFFFF_FFFF
      for byte in data {
        value ^= UInt32(byte)
        for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 0 ? 0 : 0xEDB8_8320) }
      }
      return value ^ 0xFFFF_FFFF
    }
    var body = Data()
    var central = Data()
    for entry in entries {
      let directory = entry.name.last == 47
      let payload = directory ? Data() : Data("保持するデータ".utf8)
      var extra = Data()
      if let unicode = entry.unicode {
        append(UInt16(0x7075), to: &extra)
        append(UInt16(5 + unicode.utf8.count), to: &extra)
        extra.append(1)
        append(crc(entry.name), to: &extra)
        extra.append(contentsOf: unicode.utf8)
      }
      let offset = UInt32(body.count)
      append(UInt32(0x0403_4B50), to: &body)
      append(UInt16(20), to: &body)
      append(entry.flags, to: &body)
      body.append(Data(repeating: 0, count: 6))
      append(crc(payload), to: &body)
      append(UInt32(payload.count), to: &body)
      append(UInt32(payload.count), to: &body)
      append(UInt16(entry.name.count), to: &body)
      append(UInt16(extra.count), to: &body)
      body.append(entry.name)
      body.append(extra)
      body.append(payload)
      append(UInt32(0x0201_4B50), to: &central)
      append(UInt16(20), to: &central)
      append(UInt16(20), to: &central)
      append(entry.flags, to: &central)
      central.append(Data(repeating: 0, count: 6))
      append(crc(payload), to: &central)
      append(UInt32(payload.count), to: &central)
      append(UInt32(payload.count), to: &central)
      append(UInt16(entry.name.count), to: &central)
      append(UInt16(extra.count), to: &central)
      central.append(Data(repeating: 0, count: 6))
      append(UInt32(directory ? 0x10 : 0), to: &central)
      append(offset, to: &central)
      central.append(entry.name)
      central.append(extra)
    }
    var end = Data()
    append(UInt32(0x0605_4B50), to: &end)
    end.append(Data(repeating: 0, count: 4))
    append(UInt16(entries.count), to: &end)
    append(UInt16(entries.count), to: &end)
    append(UInt32(central.count), to: &end)
    append(UInt32(body.count), to: &end)
    append(UInt16(0), to: &end)
    try (body + central + end).write(to: url)
  }

  static func testLegacyNames() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let encoding = String.Encoding(
      rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.dosJapanese.rawValue)))
    let names = [
      "不安の種/表紙①.txt", "フラグなし.txt", "UTF8画像.txt", "外字\u{EF95}s.txt", "引用符\" [1].txt",
      "\u{FEFF}先頭BOM.txt", " 空白 .txt ",
    ]
    let input = root.appendingPathComponent("文字コード.zip")
    try rawZIP(
      input,
      entries: [
        ("不安の種/表紙①.txt".data(using: encoding)!, 0, nil),
        (Data("フラグなし.txt".utf8), 0, nil),
        (Data("UTF8画像.txt".utf8), 0x800, nil),
        (Data("original.txt".utf8), 0, "外字\u{EF95}s.txt"),
        (Data(names[4].utf8), 0x800, nil),
        (Data(names[5].utf8), 0x800, nil),
        (Data(names[6].utf8), 0x800, nil),
      ])
    let result = try ArchiveReducer().reduce(input, settings: settings) { _ in }
    let catalog = try tool.catalog(result.output, logs: root)
    try expect(Set(catalog.files.map(\.path)) == Set(names), "混在する文字コードの名前が変化した")
    let output = root.appendingPathComponent("output")
    _ = try tool.run(["x", "-o" + output.path, "--", result.output.path], logDirectory: root)
    for name in names {
      try expect(
        try Data(contentsOf: output.appendingPathComponent(name)) == Data("保持するデータ".utf8),
        "名前を保持した展開に失敗：\(name)")
    }
  }

  static func testUndecodableNames() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let input = root.appendingPathComponent("判別不能.zip")
    try rawZIP(input, entries: [(Data([0x81]), 0, nil), (Data("keep.txt".utf8), 0, nil)])
    let result = try ArchiveReducer().reduce(input, settings: settings) { _ in }
    let catalog = try tool.catalog(result.output, logs: root)
    try expect(result.ignoredNames == 1 && catalog.files.map(\.path) == ["keep.txt"], "判別不能な項目の除外が不正")
    var strict = settings
    strict.ignoreUndecodableNames = false
    do {
      _ = try ArchiveReducer().reduce(input, settings: strict) { _ in }
      throw ReductionError.message("判別不能な項目を拒否しなかった")
    } catch let error as NameEncodingError {
      try expect(error.localizedDescription.contains("文字コードを判別できません"), "想定外のエラー")
    }
  }

  static func testRoundTrip() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("input")
    let nested = folder.appendingPathComponent("作品/ページ")
    try manager.createDirectory(at: nested, withIntermediateDirectories: true)
    try manager.createDirectory(
      at: folder.appendingPathComponent("空フォルダ"), withIntermediateDirectories: false)
    try image(nested.appendingPathComponent("縦.jpg"), width: 300, height: 450, type: .jpeg)
    try image(nested.appendingPathComponent("透過.png"), width: 400, height: 200, type: .png)
    try image(
      nested.appendingPathComponent("向き.JPG"), width: 400, height: 200, type: .jpeg, orientation: 6)
    try image(nested.appendingPathComponent("小さい.jpg"), width: 100, height: 80, type: .jpeg)
    try image(
      nested.appendingPathComponent("アニメ.gif"), width: 300, height: 200, type: .gif, count: 2)
    try image(
      nested.appendingPathComponent("複数.tiff"), width: 300, height: 200, type: .tiff, count: 2)
    let preserved = [
      "作品/ページ/小さい.jpg", "作品/ページ/アニメ.gif", "作品/ページ/複数.tiff", "説明.txt", ".隠しファイル",
      "作品/ページ/記号 [1] # @.txt", "作品/ページ/前後空白 .txt ", "__MACOSX/._表紙", "入れ子.zip",
    ]
    try manager.createDirectory(
      at: folder.appendingPathComponent("__MACOSX"), withIntermediateDirectories: false)
    for path in preserved.dropFirst(3) {
      try Data(path.utf8).write(to: folder.appendingPathComponent(path))
    }
    for type in ["zip", "7z", "tar"] {
      let input = root.appendingPathComponent("元のアーカイブ-\(type).\(type)")
      try archive(folder, at: input, type: type, logs: root)
      let original = try Data(contentsOf: input)
      let result = try ArchiveReducer().reduce(input, settings: settings) { _ in }
      try expect(
        result.resized == 3 && result.unchanged == 1 && result.unsupported == 2, "処理件数が不正：\(type)")
      try expect(result.output.lastPathComponent == "元のアーカイブ-\(type) (200px_q85_元形式).zip", "保存名が不正")
      try expect(try Data(contentsOf: result.original) == original, "原本の内容が変化した")
      let output = root.appendingPathComponent("output-" + type)
      try manager.createDirectory(at: output, withIntermediateDirectories: false)
      _ = try tool.run(["x", "-o" + output.path, "--", result.output.path], logDirectory: root)
      for path in preserved {
        try expect(
          try Data(contentsOf: folder.appendingPathComponent(path))
            == Data(contentsOf: output.appendingPathComponent(path)), "維持対象のデータが変化：\(path)")
      }
      let jpg = try properties(output.appendingPathComponent("作品/ページ/縦.jpg"))
      try expect(
        jpg.0 == UTType.jpeg.identifier && jpg.1 == 133 && jpg.2 == 200, "JPEGの比率・長辺・形式が不正")
      let png = try properties(output.appendingPathComponent("作品/ページ/透過.png"))
      try expect(png.0 == UTType.png.identifier && png.1 == 200 && png.2 == 100, "PNGの寸法・形式が不正")
      let pngImage = CGImageSourceCreateImageAtIndex(
        CGImageSourceCreateWithURL(output.appendingPathComponent("作品/ページ/透過.png") as CFURL, nil)!,
        0, nil)!
      try expect(
        [CGImageAlphaInfo.premultipliedLast, .premultipliedFirst, .first, .last].contains(
          pngImage.alphaInfo), "PNGの透過情報が失われた")
      let oriented = try properties(output.appendingPathComponent("作品/ページ/向き.JPG"))
      try expect(oriented.1 == 100 && oriented.2 == 200 && oriented.3 == 1, "EXIFの向きが不正")
      try expect(
        manager.fileExists(atPath: output.appendingPathComponent("空フォルダ").path), "空フォルダが失われた")
      try expect(
        !manager.contentsOfDirectory(atPath: root.path).contains {
          $0.hasPrefix(".ImageArchiveReducer-")
        }, "保存先に作業領域が残った")
    }
  }

  static func testQuality() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let original = root.appendingPathComponent("original.jpg")
    try image(original, width: 600, height: 400, type: .jpeg)
    let low = root.appendingPathComponent("low.jpg")
    let high = root.appendingPathComponent("high.jpg")
    try manager.copyItem(at: original, to: low)
    try manager.copyItem(at: original, to: high)
    _ = try ImageReducer.reduce(
      low, settings: ReductionSettings(longEdge: 300, jpegQuality: 10, forceJPEG: false),
      temporaryDirectory: root)
    _ = try ImageReducer.reduce(
      high, settings: ReductionSettings(longEdge: 300, jpegQuality: 95, forceJPEG: false),
      temporaryDirectory: root)
    let lowData = try Data(contentsOf: low)
    let highData = try Data(contentsOf: high)
    try expect(lowData != highData && lowData.count < highData.count, "JPEG品質が反映されない")
    let pngLow = root.appendingPathComponent("low.png")
    let pngHigh = root.appendingPathComponent("high.png")
    try image(pngLow, width: 400, height: 200, type: .png)
    try manager.copyItem(at: pngLow, to: pngHigh)
    _ = try ImageReducer.reduce(
      pngLow, settings: ReductionSettings(longEdge: 200, jpegQuality: 10, forceJPEG: false),
      temporaryDirectory: root)
    _ = try ImageReducer.reduce(
      pngHigh, settings: ReductionSettings(longEdge: 200, jpegQuality: 95, forceJPEG: false),
      temporaryDirectory: root
    )
    try expect(try Data(contentsOf: pngLow) == Data(contentsOf: pngHigh), "JPEG品質がPNGへ影響した")
  }

  static func testForcedJPEG(in parent: URL? = nil) throws {
    let root: URL
    if let parent {
      root = parent.appendingPathComponent("ImageArchiveReducer-JPEGTests-" + UUID().uuidString)
      try manager.createDirectory(at: root, withIntermediateDirectories: false)
    } else {
      root = try Self.root()
    }
    defer { try? manager.removeItem(at: root) }
    let local = try Self.root()
    defer { try? manager.removeItem(at: local) }
    let files = local.appendingPathComponent("input")
    try manager.createDirectory(
      at: files.appendingPathComponent("日本語/空フォルダ"), withIntermediateDirectories: true)
    try image(files.appendingPathComponent("日本語/file.jpg"), width: 120, height: 80, type: .jpeg)
    try image(files.appendingPathComponent("日本語/file.png"), width: 600, height: 400, type: .png)
    try image(files.appendingPathComponent("日本語/file.bmp"), width: 90, height: 50, type: .bmp)
    try image(files.appendingPathComponent("日本語/file.tiff"), width: 30, height: 60, type: .tiff)
    try image(files.appendingPathComponent("日本語/既存.JPEG"), width: 80, height: 60, type: .jpeg)
    try image(
      files.appendingPathComponent("アニメ.gif"), width: 300, height: 200, type: .gif, count: 2)
    try image(
      files.appendingPathComponent("複数.tiff"), width: 300, height: 200, type: .tiff, count: 2)
    let context = CGContext(
      data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.clear(CGRect(x: 0, y: 0, width: 64, height: 32))
    let transparent = CGImageDestinationCreateWithURL(
      files.appendingPathComponent("透明.png") as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(transparent, context.makeImage()!, nil)
    try expect(CGImageDestinationFinalize(transparent), "透過画像を作成できない")
    try Data("同梱データ".utf8).write(to: files.appendingPathComponent("説明.txt"))
    let input = root.appendingPathComponent("JPEG変換.zip")
    try archive(files, at: input, type: "zip", logs: local)
    let original = try Data(contentsOf: input)
    let result = try ArchiveReducer().reduce(
      input, settings: ReductionSettings(longEdge: 200, jpegQuality: 85)
    ) { _ in }
    try expect(
      result.resized == 1 && result.jpegSaved == 6 && result.unchanged == 0
        && result.unsupported == 2, "JPEG保存時の処理件数が不正")
    try expect(try Data(contentsOf: result.original) == original, "JPEG保存で元アーカイブが変化した")
    let output = local.appendingPathComponent("output")
    _ = try tool.run(["x", "-o" + output.path, "--", result.output.path], logDirectory: local)
    let jpegPaths = [
      "日本語/file.jpg", "日本語/file (1).jpg", "日本語/file (2).jpg", "日本語/file (3).jpg", "日本語/既存.JPEG",
      "透明.jpg",
    ]
    let manifest = try tool.catalog(result.output, logs: local)
    try expect(
      Set(manifest.files.map(\.path)) == Set(jpegPaths + ["アニメ.gif", "複数.tiff", "説明.txt"]),
      "JPEG変換後の名前・連番が不正")
    for path in jpegPaths {
      let p = try properties(output.appendingPathComponent(path))
      try expect(p.0 == UTType.jpeg.identifier && max(p.1, p.2) <= 200, "JPEG形式または長辺が不正：\(path)")
    }
    let small = try properties(output.appendingPathComponent("日本語/file.jpg"))
    try expect(small.1 == 120 && small.2 == 80, "上限以下のJPEGを拡大した")
    try expect(
      try Data(contentsOf: output.appendingPathComponent("日本語/file.jpg"))
        != Data(contentsOf: files.appendingPathComponent("日本語/file.jpg")), "上限以下のJPEGを再エンコードしていない")
    var numberedSizes = Set<String>()
    for number in 1...3 {
      let p = try properties(output.appendingPathComponent("日本語/file (\(number)).jpg"))
      numberedSizes.insert("\(p.1)x\(p.2)")
    }
    try expect(numberedSizes == ["200x133", "90x50", "30x60"], "連番JPEGの欠落、上書き、拡大がある")
    for path in ["アニメ.gif", "複数.tiff", "説明.txt"] {
      try expect(
        try Data(contentsOf: output.appendingPathComponent(path))
          == Data(contentsOf: files.appendingPathComponent(path)), "維持対象が変化した：\(path)")
    }
    let white = try properties(output.appendingPathComponent("透明.jpg"))
    try expect(white.1 == 64 && white.2 == 32, "透過画像の寸法が変化した")
    let decoded = CGImageSourceCreateImageAtIndex(
      CGImageSourceCreateWithURL(output.appendingPathComponent("透明.jpg") as CFURL, nil)!, 0, nil)!
    var pixels = [UInt8](repeating: 0, count: 64 * 32 * 4)
    pixels.withUnsafeMutableBytes { bytes in
      let rgb = CGContext(
        data: bytes.baseAddress, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 64 * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
      rgb.draw(decoded, in: CGRect(x: 0, y: 0, width: 64, height: 32))
    }
    try expect(pixels[0] >= 250 && pixels[1] >= 250 && pixels[2] >= 250, "透過部分が白背景にならない")
    try expect(
      manager.fileExists(atPath: output.appendingPathComponent("日本語/空フォルダ").path),
      "JPEG保存で空フォルダが失われた")
  }

  static func testForcedJPEGQualityAndNames() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let low = root.appendingPathComponent("low.png")
    let high = root.appendingPathComponent("high.png")
    try image(low, width: 400, height: 200, type: .png)
    try manager.copyItem(at: low, to: high)
    _ = try ImageReducer.reduce(
      low, settings: ReductionSettings(longEdge: 1000, jpegQuality: 10), temporaryDirectory: root)
    _ = try ImageReducer.reduce(
      high, settings: ReductionSettings(longEdge: 1000, jpegQuality: 95), temporaryDirectory: root)
    let lowData = try Data(contentsOf: root.appendingPathComponent("low.jpg"))
    let highData = try Data(contentsOf: root.appendingPathComponent("high.jpg"))
    try expect(lowData.count < highData.count, "上限以下のPNGのJPEG品質が反映されない")
    let source = root.appendingPathComponent("case.png")
    let existing = root.appendingPathComponent("Case.JPG")
    let existingNumber = root.appendingPathComponent("case (1).JPG")
    let existingDirectory = root.appendingPathComponent("case (2).jpg")
    try image(source, width: 100, height: 50, type: .png)
    try image(existing, width: 80, height: 40, type: .jpeg)
    try manager.copyItem(at: existing, to: existingNumber)
    try manager.createDirectory(at: existingDirectory, withIntermediateDirectories: false)
    let original = try Data(contentsOf: existing)
    let occupied = Set(
      [source, existing, existingNumber, existingDirectory].map(ImageReducer.collisionKey))
    let result = try ImageReducer.reduce(
      source, settings: ReductionSettings(longEdge: 200, jpegQuality: 85), temporaryDirectory: root,
      occupiedPaths: occupied)
    try expect(
      result
        == .processed(
          resized: false, jpegSaved: true, output: root.appendingPathComponent("case (3).jpg")),
      "大小文字・既存連番・フォルダを避けられない")
    try expect(
      try Data(contentsOf: existing) == original && Data(contentsOf: existingNumber) == original,
      "名前衝突で既存JPEGを上書きした")
    try expect(
      try existingDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
      "名前衝突で既存フォルダを上書きした")
  }

  static func testOtherImagesAndSourceChange() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    for type in [UTType.gif, .tiff, .bmp] {
      let url = root.appendingPathComponent("single." + type.preferredFilenameExtension!)
      try image(url, width: 400, height: 200, type: type)
      _ = try ImageReducer.reduce(url, settings: settings, temporaryDirectory: root)
      let saved = try properties(url)
      try expect(
        saved.0 == type.identifier && saved.1 == 200 && saved.2 == 100, "単一画像の形式・寸法が不正：\(type)")
    }
    let vector = root.appendingPathComponent("vector.svg")
    let vectorData = Data(
      "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"400\" height=\"200\"/>".utf8)
    try vectorData.write(to: vector)
    let outcome = try ImageReducer.reduce(vector, settings: settings, temporaryDirectory: root)
    try expect(
      try outcome == .unsupported && Data(contentsOf: vector) == vectorData, "読み込み非対応の画像を維持できない")

    let empty = root.appendingPathComponent("empty")
    try manager.createDirectory(at: empty, withIntermediateDirectories: false)
    let input = root.appendingPathComponent("empty.zip")
    try archive(empty, at: input, type: "zip", logs: root)
    let creation = Date(timeIntervalSince1970: 1_600_000_000)
    let modification = Date(timeIntervalSince1970: 1_500_000_000.123456)
    try manager.setAttributes([.modificationDate: modification], ofItemAtPath: input.path)
    try manager.setAttributes([.creationDate: creation], ofItemAtPath: input.path)
    let inputAttributes = try manager.attributesOfItem(atPath: input.path)
    let result = try ArchiveReducer().reduce(input, settings: settings) { _ in }
    try expect(try tool.catalog(result.output, logs: root).entries.isEmpty, "空アーカイブを維持できない")
    let outputAttributes = try manager.attributesOfItem(atPath: result.output.path)
    for key in [FileAttributeKey.creationDate, .modificationDate] {
      try expect(inputAttributes[key] as? Date == outputAttributes[key] as? Date,
        "元アーカイブの日時を出力ZIPに引き継げない：\(key.rawValue)")
    }
    try expect(try FileSnapshot(result.output) == result.outputSnapshot, "出力ZIPの日時設定後の情報を記録できない")

  }

  static func testPublicationProtectsExistingItems() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let input = root.appendingPathComponent("入力.zip")
    let base = "入力 (200px_q85_元形式)"
    let occupied = root.appendingPathComponent(base + ".zip")
    let occupiedDirectory = root.appendingPathComponent(base + "_2.zip")
    let occupiedLink = root.appendingPathComponent(base + "_3.zip")
    let target = root.appendingPathComponent("リンク先")
    let archive = root.appendingPathComponent("完成前.tmp")
    let existing = Data("上書き禁止".utf8)
    let payload = Data("完成品".utf8)
    try existing.write(to: input)
    try existing.write(to: occupied)
    try manager.createDirectory(at: occupiedDirectory, withIntermediateDirectories: false)
    try manager.createSymbolicLink(at: occupiedLink, withDestinationURL: target)
    try payload.write(to: archive)
    let output = try ArchiveReducer.publish(archive, source: input, settings: settings)
    try expect(output.lastPathComponent == base + "_4.zip", "既存項目を避けた連番が不正")
    try expect(try Data(contentsOf: input) == existing && Data(contentsOf: occupied) == existing,
      "原本または既存ファイルが変化した")
    try expect(try Data(contentsOf: output) == payload, "完成品の内容が変化した")
    try expect(try manager.destinationOfSymbolicLink(atPath: occupiedLink.path) == target.path,
      "既存リンクが変化した")
    try expect(!manager.fileExists(atPath: target.path), "リンク先が作成された")
  }

  static func testRetryFromOriginal() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("files")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    try image(folder.appendingPathComponent("photo.jpg"), width: 600, height: 400, type: .jpeg)
    let input = root.appendingPathComponent("作品_原本.ZIP")
    try archive(folder, at: input, type: "zip", logs: root)
    let originalData = try Data(contentsOf: input)
    let first = try ArchiveReducer().reduce(input, settings: settings) { _ in }
    try expect(first.output.lastPathComponent == "作品_原本 (200px_q85_元形式).zip", "原本の名前を維持できない")
    let firstData = try Data(contentsOf: first.output)
    let next = try ArchiveReducer().reduce(
      first.original, settings: ReductionSettings(longEdge: 400, jpegQuality: 70, forceJPEG: true)
    ) { _ in }
    try expect(next.output.lastPathComponent == "作品_原本 (400px_q70_jpeg).zip", "設定を反映した保存名が不正")
    try expect(try Data(contentsOf: next.original) == originalData, "再削減で原本が変化した")
    try expect(try Data(contentsOf: first.output) == firstData, "再削減で前回の結果が変化した")
    let repeated = try ArchiveReducer().reduce(first.original, settings: settings) { _ in }
    try expect(repeated.output.lastPathComponent == "作品_原本 (200px_q85_元形式)_2.zip", "同設定の再削減に連番が付かない")
    let extracted = root.appendingPathComponent("extracted")
    _ = try tool.run(["x", "-o" + extracted.path, "--", next.output.path], logDirectory: root)
    let image = try properties(extracted.appendingPathComponent("photo.jpg"))
    try expect(image.1 == 400 && image.2 == 267, "再削減が原本から行われていない")
  }

  static func testExternalDirectory(_ parent: URL) throws {
    guard try parent.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
      throw TestFailure(description: "REDUCER_TEST_DIRECTORYには既存のフォルダを指定してください。")
    }
    let root = parent.appendingPathComponent("ImageArchiveReducer-Tests-" + UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let workspace = try Self.root()
    defer { try? manager.removeItem(at: workspace) }
    let files = workspace.appendingPathComponent("input")
    try manager.createDirectory(
      at: files.appendingPathComponent("日本語フォルダ/空フォルダ"), withIntermediateDirectories: true)
    try image(
      files.appendingPathComponent("日本語フォルダ/表紙 01.jpg"), width: 600, height: 400, type: .jpeg)
    try image(files.appendingPathComponent("小さい.png"), width: 100, height: 50, type: .png)
    let text = Data("NAS上でも同梱ファイルを維持します。".utf8)
    try text.write(to: files.appendingPathComponent("説明.txt"))
    for type in ["zip", "7z", "tar"] {
      let input = root.appendingPathComponent("NAS検証-" + type + "." + type)
      try archive(files, at: input, type: type, logs: workspace)
      let originalData = try Data(contentsOf: input)
      let result = try ArchiveReducer().reduce(input, settings: settings) { _ in }
      try expect(result.output.lastPathComponent == "NAS検証-" + type + " (200px_q85_元形式).zip", "NAS上の保存名が不正")
      try expect(try Data(contentsOf: result.original) == originalData, "NAS上の原本が変化した")
      let next = try ArchiveReducer().reduce(result.original, settings: settings) { _ in }
      try expect(next.original == result.original && next.output != result.output, "NAS上で再削減できない")
      let verified = workspace.appendingPathComponent("verified-" + type)
      _ = try tool.run(["x", "-o" + verified.path, "--", next.output.path], logDirectory: workspace)
      try expect(try Data(contentsOf: verified.appendingPathComponent("説明.txt")) == text, "NAS上の同梱データが変化した")
    }
    try expect(try manager.contentsOfDirectory(atPath: root.path).allSatisfy {
      !$0.hasPrefix(".ImageArchiveReducer-")
    }, "NAS上に作業領域が残った")
  }

  static func testRAR() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("Fixtures")
    for name in ["sample-rar4", "sample-rar5"] {
      let input = root.appendingPathComponent(name + ".rar")
      try manager.copyItem(at: fixtures.appendingPathComponent(name + ".rar"), to: input)
      if name == "sample-rar4" {
        try mustFail(input, containing: "リンク")
        // 元のRAR4フィクスチャからリンクのブロックだけを除いた通常例も作る。
        let bytes = try Data(contentsOf: input)
        var filtered = Data(bytes.prefix(7))
        var offset = 7
        while offset < bytes.count {
          let headerSize = Int(bytes[offset + 5]) | Int(bytes[offset + 6]) << 8
          let flags = Int(bytes[offset + 3]) | Int(bytes[offset + 4]) << 8
          let packed =
            flags & 0x8000 == 0
            ? 0 : (0..<4).reduce(0) { $0 | Int(bytes[offset + 7 + $1]) << ($1 * 8) }
          let isFile = bytes[offset + 2] == 0x74
          let nameLength = isFile ? Int(bytes[offset + 26]) | Int(bytes[offset + 27]) << 8 : 0
          let fileName =
            isFile
            ? String(decoding: bytes[(offset + 32)..<(offset + 32 + nameLength)], as: UTF8.self)
            : ""
          let end = offset + headerSize + packed
          if fileName != "testlink" { filtered.append(bytes[offset..<end]) }
          offset = end
        }
        try filtered.write(to: input)
      }
      let result = try ArchiveReducer().reduce(input, settings: settings) { _ in }
      let before = try tool.catalog(result.original, logs: root)
      let after = try tool.catalog(result.output, logs: root)
      try expect(
        before.paths == after.paths && before.files.map(\.size) == after.files.map(\.size),
        "RARの変換に失敗")
    }
  }

  @MainActor
  static func testSkipRetry() async throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("input/階層")
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    let bad = Data("壊れた画像".utf8)
    for name in ["a.jpg", "b.png"] { try bad.write(to: folder.appendingPathComponent(name)) }
    try image(folder.appendingPathComponent("正常.png"), width: 400, height: 200, type: .png)
    let input = root.appendingPathComponent("input.zip")
    try archive(folder.deletingLastPathComponent(), at: input, type: "zip", logs: root)
    let model = ReducerModel(defaults: MemoryDefaults())
    model.longEdgeText = "200"
    model.enqueue([input])
    func waitForQueue() async throws {
      for _ in 0..<1000 {
        if !model.hasActiveJobs { return }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw TestFailure(description: "再処理が終了しない")
    }
    try await waitForQueue()
    try expect(model.jobs[0].state == .failed && model.jobs[0].imageError != nil, "初回に停止しない")
    model.longEdgeText = "300"
    model.retrySkippingImage(model.jobs[0])
    try await waitForQueue()
    try expect(model.jobs[1].state == .failed && model.jobs[1].imageError != nil, "別の破損画像で停止しない")
    model.retrySkippingImage(model.jobs[1])
    try await waitForQueue()
    guard let result = model.jobs[2].result else { throw TestFailure(description: "再処理が完了しない") }
    try expect(model.jobs[2].settings.longEdge == 200, "再処理に元の設定が使われない")
    try expect(Set(result.skippedPaths) == ["階層/a.jpg", "階層/b.png"], "スキップしたパスが不正")
    let output = root.appendingPathComponent("output")
    _ = try tool.run(["x", "-o" + output.path, "--", result.output.path], logDirectory: root)
    for name in ["a.jpg", "b.png"] {
      try expect(try Data(contentsOf: output.appendingPathComponent("階層/" + name)) == bad, "元画像が保持されない")
    }
    let converted = try properties(output.appendingPathComponent("階層/正常.jpg"))
    try expect(max(converted.1, converted.2) == 200, "正常な画像が変換されない")

  }

  static func testFailures() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("input")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    let nested = folder.appendingPathComponent("日本語/内側", isDirectory: true)
    try manager.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data("破損した画像".utf8).write(to: nested.appendingPathComponent("broken.jpg"))
    let broken = root.appendingPathComponent("broken.zip")
    try archive(folder, at: broken, type: "zip", logs: root)
    try mustFail(broken, containing: "画像を読み取れません")
    try mustFail(broken, containing: "アーカイブ内のパス：日本語/内側/broken.jpg")
    do {
      try withArchivePath("階層/画像.png") {
        throw ReductionError.message("JPEG用の画像を準備できません。")
      }
      throw TestFailure(description: "エラーが伝播しない")
    } catch let error as ReductionError {
      try expect(error.localizedDescription.contains("JPEG用の画像を準備できません。"), "原因が失われた")
      try expect(error.localizedDescription.contains("階層/画像.png"), "画像のパスが失われた")
    }
    do {
      try withArchivePath("画像.png") { throw CancellationError() }
      throw TestFailure(description: "キャンセルが伝播しない")
    } catch is CancellationError {}
    let encrypted = root.appendingPathComponent("encrypted.zip")
    try archive(folder, at: encrypted, type: "zip", logs: root, extra: ["-psecret"])
    try mustFail(encrypted, containing: "暗号化")
    let brokenArchive = root.appendingPathComponent("invalid.zip")
    try Data("broken".utf8).write(to: brokenArchive)
    try mustFail(brokenArchive, containing: "7-Zip")
    try expect(
      try manager.contentsOfDirectory(atPath: root.path).allSatisfy {
        !$0.contains("px.zip") && !$0.hasPrefix(".ImageArchiveReducer-")
      }, "失敗時にZIPまたは作業領域が残った")
  }

  static func mustFail(_ input: URL, containing message: String) throws {
    do {
      _ = try ArchiveReducer().reduce(input, settings: settings) { _ in }
    } catch {
      try expect(error.localizedDescription.contains(message), "エラー内容が不正：\(error)")
      return
    }
    throw TestFailure(description: "失敗すべき処理が成功した")
  }

  static func testUnsafeCatalogs() throws {
    let records = [
      "Path = ../outside\nSize = 1\nFolder = -\n",
      "Path = /absolute\nSize = 1\nFolder = -\n",
      "Path = link\nSize = 1\nFolder = -\nSymbolic Link = /tmp\n",
      "Path = fifo\nSize = 0\nFolder = -\nAttributes =  prw-r--r--\n",
      "Path = a\nSize = 1\nFolder = -\n\nPath = a\nSize = 1\nFolder = -\n",
      "Path = A/x\nSize = 1\nFolder = -\n\nPath = a/y\nSize = 1\nFolder = -\n",
      "Path = x\nSize = 1\nFolder = -\n\nPath = x/y\nSize = 1\nFolder = -\n",
      "Path = secret\nSize = 1\nEncrypted = +\n",
      "Path = multi\nSize = 1\nSplit After = +\n",
      "Path = 改行\nを含む名前\nSize = 1\n",
    ]
    for record in records {
      do { _ = try ArchiveCatalog(text: "Type = zip\n----------\n" + record) } catch { continue }
      throw TestFailure(description: "危険な一覧を受け入れた：\(record)")
    }
  }

  static func testCancellation() async throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("input")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    try image(folder.appendingPathComponent("image.png"), width: 400, height: 200, type: .png)
    let input = root.appendingPathComponent("cancel.zip")
    try archive(folder, at: input, type: "zip", logs: root)
    let task = Task.detached {
      try ArchiveReducer().reduce(input, settings: settings) { progress in
        if progress.message == "ZIPを作成中" { withUnsafeCurrentTask { $0?.cancel() } }
      }
    }
    do {
      _ = try await task.value
      throw TestFailure(description: "キャンセルが反映されない")
    } catch is CancellationError {}
    try expect(
      !manager.fileExists(atPath: root.appendingPathComponent("cancel (200px_q85_元形式).zip").path),
      "キャンセルしたZIPが残った")
    try expect(
      try manager.contentsOfDirectory(atPath: root.path).allSatisfy {
        !$0.hasPrefix(".ImageArchiveReducer-")
      }, "キャンセル後に作業領域が残った")

    let script = root.appendingPathComponent("slow-tool")
    try Data("#!/bin/sh\ntrap '' TERM\necho $$ > \"$0.pid\"\nwhile :; do :; done\n".utf8).write(
      to: script)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    let slow = Task.detached {
      try ArchiveTool(executable: script).run(["l"], logDirectory: root)
    }
    for _ in 0..<300 {
      if manager.fileExists(atPath: script.path + ".pid") { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let pid = try String(contentsOfFile: script.path + ".pid", encoding: .utf8).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let start = ContinuousClock.now
    slow.cancel()
    do {
      _ = try await slow.value
      throw TestFailure(description: "子プロセスのキャンセルに失敗")
    } catch is CancellationError {}
    try expect(start.duration(to: .now) < .seconds(2), "子プロセスの停止が遅い")
    try expect(kill(Int32(pid)!, 0) == -1 && errno == ESRCH, "子プロセスが残った")
  }

  @MainActor
  static func testModel() async throws {
    let defaults = MemoryDefaults()
    let model = ReducerModel(defaults: defaults)
    try expect(model.settings?.longEdge == 2000 && model.settings?.jpegQuality == 85, "設定の初期値が不正")
    try expect(model.forceJPEG && model.settings?.forceJPEG == true, "JPEG保存の初期値がオンにならない")
    try expect(model.ignoreUndecodableNames && model.settings?.ignoreUndecodableNames == true, "無視設定の初期値が不正")
    model.ignoreUndecodableNames = false
    model.longEdgeText = "1500"
    model.qualitySlider = 70
    model.forceJPEG = false
    let restored = ReducerModel(defaults: defaults)
    try expect(
      restored.settings?.longEdge == 1500 && restored.settings?.jpegQuality == 70, "設定を復元できない")
    try expect(!restored.forceJPEG && restored.settings?.forceJPEG == false, "JPEG保存のオフを復元できない")
    try expect(!restored.ignoreUndecodableNames && restored.settings?.ignoreUndecodableNames == false, "無視設定を復元できない")
    model.ignoreUndecodableNames = true
    try expect(ReducerModel(defaults: defaults).ignoreUndecodableNames, "無視設定のオンを復元できない")
    model.forceJPEG = true
    try expect(ReducerModel(defaults: defaults).forceJPEG, "JPEG保存のオンを復元できない")
    model.qualityText = "101"
    try expect(model.settings == nil, "無効な品質を受け入れた")
    model.qualityText = "85"
    model.longEdgeText = "0"
    try expect(model.settings == nil, "無効な長辺を受け入れた")
    model.longEdgeText = "200"
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("input")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    try image(folder.appendingPathComponent("image.png"), width: 400, height: 200, type: .png)
    let input = root.appendingPathComponent("queue.zip")
    try archive(folder, at: input, type: "zip", logs: root)
    let second = root.appendingPathComponent("second.zip")
    try manager.copyItem(at: input, to: second)
    model.enqueue([input, second, input])
    try expect(model.jobs.count == 2, "処理中の同一ファイルを重複追加した")
    model.qualityText = "95"
    model.forceJPEG = false
    try expect(model.jobs.allSatisfy { $0.settings.jpegQuality == 85 }, "追加後に設定が変化した")
    try expect(model.jobs.allSatisfy { $0.settings.forceJPEG }, "追加後にJPEG保存の設定が変化した")
    model.cancel(model.jobs[1].id)
    for _ in 0..<1000 {
      if !model.hasActiveJobs { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try expect(
      model.jobs[0].state == .completed && model.jobs[1].state == .cancelled, "キューの完了・キャンセルが不正")
    try expect(
      !manager.fileExists(atPath: root.appendingPathComponent("second (200px_q85_jpeg).zip").path),
      "待機中キャンセルが反映されない")
    model.qualityText = "85"
    let provider = NSItemProvider(item: second as NSURL, typeIdentifier: UTType.fileURL.identifier)
    try expect(model.acceptDrop([provider]), "ファイルURLのドロップを受け付けない")
    model.longEdgeText = "300"
    model.forceJPEG = true
    for _ in 0..<1000 {
      if model.jobs.count == 3 && !model.hasActiveJobs { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try expect(model.jobs.count == 3 && model.jobs[2].state == .completed, "ドロップからの処理が完了しない")
    try expect(model.jobs[2].settings.longEdge == 200, "ドロップ後の設定変更が処理へ影響した")
    try expect(!model.jobs[2].settings.forceJPEG, "ドロップ後にJPEG保存の設定が変化した")
    model.longEdgeText = "250"
    model.qualityText = "75"
    model.forceJPEG = false
    model.retry(model.jobs[0])
    try expect(model.jobs.count == 4 && model.jobs[3].settings.longEdge == 250
      && model.jobs[3].settings.jpegQuality == 75 && !model.jobs[3].settings.forceJPEG,
      "再削減に現在の設定が使われない")
    model.longEdgeText = "300"
    for _ in 0..<1000 {
      if !model.hasActiveJobs { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try expect(model.jobs[3].state == .completed && model.jobs[3].settings.longEdge == 250,
      "再削減の完了または設定の固定が不正")
    try expect(model.jobs[3].result?.output.lastPathComponent == "queue (250px_q75_元形式).zip",
      "再削減の保存名が不正")
    try expect(manager.fileExists(atPath: model.jobs[0].result!.output.path), "前回の結果が失われた")
    model.enqueue([input])
    try expect(!model.canDelete(model.jobs[0], target: .original), "処理待ちの元ファイルを削除可能にした")
    model.cancel(model.jobs.last!.id)
    await model.stop()
    let first = model.jobs[0]
    let secondJob = model.jobs[2]
    func result(_ job: ReductionJob, before: Int64 = 1000, after: Int64) -> ReductionResult {
      let r = job.result!
      return ReductionResult(original: r.original, output: r.output,
        originalSnapshot: r.originalSnapshot, outputSnapshot: r.outputSnapshot,
        originalBytes: before, outputBytes: after,
        resized: r.resized, jpegSaved: r.jpegSaved, unchanged: r.unchanged,
        unsupported: r.unsupported, ignoredNames: r.ignoredNames)
    }
    try expect(model.minimumReduction == 10, "最低削減率の初期値が不正")
    for (before, after, target) in [
      (Int64(1000), Int64(899), DeletionTarget.original), (1000, 900, .original),
      (1000, 901, .output), (1000, 1000, .output), (1000, 1001, .output),
      (Int64.max, Int64.max / 10 * 9 + 6, .original),
      (Int64.max, Int64.max / 10 * 9 + 7, .output), (0, 0, .output),
    ] {
      try expect(result(first, before: before, after: after).deletionTarget(minimumReduction: 10) == target,
        "最低削減率の境界判定が不正：\(before) → \(after)")
    }
    model.jobs[0].result = result(first, after: 900)
    model.jobs[2].result = result(secondJob, after: 901)
    let completed = [model.jobs[0], model.jobs[2]]
    model.minimumReductionText = "9"
    try expect(model.deletionTargets(for: completed)[secondJob.id] == .original,
      "最低削減率を変更しても処理済みの行に反映されない")
    model.minimumReductionText = "0"
    try expect(model.deletionTargets(for: completed).isEmpty && model.settings != nil
      && ReducerModel(defaults: defaults).minimumReduction == 9,
      "無効な最低削減率で削除できる、または最後の有効な値を復元できない")
    model.minimumReductionText = "10"
    let mixedTargets = model.deletionTargets(for: completed)
    try expect(mixedTargets == [first.id: .original, secondJob.id: .output], "一括削除の対象が不正")
    let firstOutput = first.result!.output
    let secondOutput = secondJob.result!.output
    try Data("変更済み".utf8).write(to: secondOutput)
    model.deleteItems(mixedTargets)
    try expect(!manager.fileExists(atPath: input.path) && manager.fileExists(atPath: firstOutput.path),
      "削減した元ファイルだけを削除できない")
    try expect(!model.jobs.contains { $0.id == first.id }, "削除した行が残った")
    try expect(model.jobs.first { $0.input == input && $0.state == .completed }?.originalDeleted == true,
      "同じ元ファイルの残る行に削除状態を反映できない")
    try expect(!manager.fileExists(atPath: secondOutput.path) && !model.jobs.contains { $0.id == secondJob.id },
      "変更後の出力を削除できない")
    model.enqueue([second])
    for _ in 0..<1000 {
      if !model.hasActiveJobs { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let latest = model.jobs.last!
    model.jobs[model.jobs.count - 1].result = result(latest, after: 901)
    let latestOutput = latest.result!.output
    model.deleteItems(model.deletionTargets(for: [model.jobs.last!]))
    try expect(manager.fileExists(atPath: second.path) && !manager.fileExists(atPath: latestOutput.path),
      "最低削減率未満の変換後ZIPだけを削除できない")
    try expect(!model.jobs.contains { $0.id == latest.id }, "変換後ZIPを削除した行が残った")
    await model.stop()
    try expect(!model.hasActiveJobs, "終了時にキューが残った")
  }

  static func rawLZH(_ url: URL, names: [Data]) throws {
    func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
      var little = value.littleEndian
      withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
    let payload = Data("hello".utf8)
    var crc: UInt16 = 0
    for byte in payload {
      crc ^= UInt16(byte)
      for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xA001) }
    }
    var archive = Data()
    for name in names {
      var header = Data("-lh0-".utf8)
      append(UInt32(payload.count), to: &header)
      append(UInt32(payload.count), to: &header)
      append(UInt32(0), to: &header)
      header.append(contentsOf: [0x20, 0, UInt8(name.count)])
      header.append(name)
      append(crc, to: &header)
      archive.append(UInt8(header.count))
      archive.append(UInt8(truncatingIfNeeded: header.reduce(0) { $0 + Int($1) }))
      archive.append(header)
      archive.append(payload)
    }
    archive.append(0)
    try archive.write(to: url)
  }

  @MainActor
  static func testEncodingRetry() async throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let input = root.appendingPathComponent("文字コード.lzh")
    try rawLZH(input, names: [Data([0xE9, 0x2E, 0x74, 0x78, 0x74])])
    let later = root.appendingPathComponent("後続.lzh")
    try rawLZH(later, names: [Data("later.txt".utf8)])
    let model = ReducerModel(defaults: MemoryDefaults())
    model.enqueue([input, later])
    func wait() async throws {
      for _ in 0..<1000 {
        if !model.hasActiveJobs { return }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw TestFailure(description: "文字コード再処理が終了しない")
    }
    try await wait()
    guard let failed = model.jobs.first, let error = failed.nameEncodingError else {
      throw TestFailure(description: "文字コードエラーが表示されない")
    }
    try expect(model.jobs.count == 2 && model.jobs[1].state == .completed, "文字コードエラー後の処理が続かない")
    try expect(error.preview(.cp932) == nil && error.preview(.latin1)?.contains("é.txt") == true,
      "文字コードの候補表示が不正")
    model.retryWithEncoding(failed, encoding: .latin1)
    try await wait()
    guard let result = model.jobs.last?.result else {
      throw TestFailure(description: "文字コードを選んだ再処理が失敗した")
    }
    try expect(try tool.catalog(result.output, logs: root).files.map(\.path) == ["é.txt"],
      "選択した文字コードが出力に反映されない")
  }

  static func testLZH() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let cp932 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.dosJapanese.rawValue)))
    let escaped = root.appendingPathComponent("区切り.lzh")
    let names = ["十/表.txt", "十/別.txt"]
    try rawLZH(escaped, names: names.map { $0.data(using: cp932)! })
    let escapedResult = try ArchiveReducer().reduce(escaped, settings: settings) { _ in }
    try expect(Set(try tool.catalog(escapedResult.output, logs: root).files.map(\.path)) == Set(names),
      "CP932の区切りと重なる文字を保持できない")
    let input = root.appendingPathComponent("日本語.lzh")
    try manager.copyItem(at: URL(fileURLWithPath: "Tests/Fixtures/sample-lzh.lzh"), to: input)
    let result = try ArchiveReducer().reduce(input, settings: settings) { _ in }
    let catalog = try tool.catalog(result.output, logs: root)
    try expect(catalog.paths == ["日本語.txt": false], "LZHの日本語名を保持できない")
    let extracted = root.appendingPathComponent("展開")
    _ = try tool.run(["x", "-o" + extracted.path, "--", result.output.path], logDirectory: root)
    try expect(try Data(contentsOf: extracted.appendingPathComponent("日本語.txt")) == Data("hello".utf8),
      "LZHの内容を保持できない")
  }

  static func testFolder() throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("作品.v1")
    let nested = folder.appendingPathComponent("本文")
    try manager.createDirectory(at: nested, withIntermediateDirectories: true)
    try manager.createDirectory(at: folder.appendingPathComponent("空"), withIntermediateDirectories: false)
    try image(nested.appendingPathComponent("画像.png"), width: 20, height: 20, type: .png)
    try Data("メモ".utf8).write(to: folder.appendingPathComponent("メモ.txt"))
    let result = try ArchiveReducer().reduce(folder, settings: settings) { _ in }
    try expect(result.output.lastPathComponent.hasPrefix("作品.v1 ("), "フォルダ名の拡張子を維持できない")
    for (before, after) in [(Int64(100), Int64(1)), (100, 100), (100, 101), (0, 100)] {
      var candidate = ReductionResult(
        original: result.original, output: result.output, originalIsDirectory: true,
        originalSnapshot: result.originalSnapshot, outputSnapshot: result.outputSnapshot,
        originalBytes: before, outputBytes: after, resized: 0, jpegSaved: 0,
        unchanged: 0, unsupported: 0, ignoredNames: 0)
      try expect(candidate.deletionTarget(minimumReduction: 100) == .original,
        "フォルダの削除対象が元フォルダではない：\(before) → \(after)")
      candidate.originalIsDirectory = false
      if before == 0 || after >= before {
        try expect(candidate.deletionTarget(minimumReduction: 10) == .output,
          "アーカイブの削除対象が変わった")
      }
    }
    let catalog = try tool.catalog(result.output, logs: root)
    try expect(catalog.paths == ["本文": true, "本文/画像.png": false, "空": true, "メモ.txt": false],
      "フォルダ全体を収録できない")
    try expect(result.originalBytes == catalog.files.reduce(0) { $0 + $1.size }, "元フォルダの容量が不正")
    let noImages = root.appendingPathComponent("画像なし")
    try manager.createDirectory(at: noImages, withIntermediateDirectories: false)
    do {
      _ = try ArchiveReducer().reduce(noImages, settings: settings) { _ in }
      throw TestFailure(description: "画像のないフォルダを処理した")
    } catch let error as ReductionError {
      try expect(error.localizedDescription.contains("画像ファイルがありません"), "画像なしのエラーが不正")
    }
    try manager.createSymbolicLink(at: folder.appendingPathComponent("リンク"), withDestinationURL: nested)
    do {
      _ = try ArchiveReducer().reduce(folder, settings: settings) { _ in }
      throw TestFailure(description: "リンクを含むフォルダを処理した")
    } catch let error as ReductionError {
      try expect(error.localizedDescription.contains("リンク"), "リンクのエラーが不正")
    }
  }

  @MainActor
  static func testLZHDeletionSetting() async throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let input = root.appendingPathComponent("日本語.LHA")
    try manager.copyItem(at: URL(fileURLWithPath: "Tests/Fixtures/sample-lzh.lzh"), to: input)
    let defaults = MemoryDefaults()
    let model = ReducerModel(defaults: defaults)
    try expect(model.preferOriginalLZH, "LZH削除設定の初期値がオンではない")
    model.enqueue([input])
    for _ in 0..<1000 {
      if !model.hasActiveJobs { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    guard let job = model.jobs.first, let result = job.result else {
      throw TestFailure(description: "LZHの処理が完了しない")
    }
    try expect(result.originalIsLZH, "LZHの形式が記録されない")
    try expect(result.outputBytes > result.originalBytes, "容量が増えるLZHを検証できない")
    try expect(model.deletionTargets(for: [job])[job.id] == .original,
      "LZHの削除対象が元ファイルではない")
    model.preferOriginalLZH = false
    try expect(!ReducerModel(defaults: defaults).preferOriginalLZH, "LZH削除設定のオフを復元できない")
    try expect(model.deletionTargets(for: [job])[job.id] == .output,
      "設定オフ時に削減率が反映されない")
    model.minimumReductionText = "0"
    try expect(model.deletionTargets(for: [job]).isEmpty, "設定オフで不正な削減率を受け入れた")
    model.preferOriginalLZH = true
    try expect(ReducerModel(defaults: defaults).preferOriginalLZH, "LZH削除設定のオンを復元できない")
    let targets = model.deletionTargets(for: [job])
    try expect(targets[job.id] == .original, "不正な削減率でもLZHを選択できない")
    model.deleteItems(targets)
    try expect(!manager.fileExists(atPath: input.path) && manager.fileExists(atPath: result.output.path),
      "LZHだけを削除できない")
  }

  @MainActor
  static func testFolderDeletion() async throws {
    let root = try root()
    defer { try? manager.removeItem(at: root) }
    let folder = root.appendingPathComponent("削除対象")
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    try image(folder.appendingPathComponent("画像.png"), width: 1, height: 1, type: .png)
    let model = ReducerModel(defaults: MemoryDefaults())
    model.enqueue([folder])
    for _ in 0..<1000 {
      if !model.hasActiveJobs { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    guard let job = model.jobs.first, let result = job.result else {
      throw TestFailure(description: "フォルダ処理が完了しない")
    }
    model.minimumReductionText = "0"
    let targets = model.deletionTargets(for: [job])
    try expect(targets[job.id] == .original, "不正な最低削減率で元フォルダを選択できない")
    model.deleteItems(targets)
    try expect(!manager.fileExists(atPath: folder.path) && manager.fileExists(atPath: result.output.path),
      "元フォルダだけを削除できない")
  }

  static func main() async {
    do {
      try await testEncodingRetry()
      try testLZH()
      try await testLZHDeletionSetting()
      print("成功：LZHの日本語名と内容の維持")
      try testFolder()
      try await testFolderDeletion()
      print("成功：フォルダの再帰処理と構造の維持")
      try testRoundTrip()
      print("成功：ZIP・7z・TARの縮小、内部名・構造・データ維持、保存名")
      try testQuality()
      print("成功：JPEG品質の適用、PNGへの非適用")
      try testForcedJPEG()
      try testForcedJPEGQualityAndNames()
      print("成功：強制JPEG保存、上限以下の再保存、透過の白背景、品質、名前衝突時の連番")
      try testOtherImagesAndSourceChange()
      print("成功：GIF・TIFF・BMPの縮小、非対応画像と空ZIPの維持、日時の引き継ぎ")
      try testRetryFromOriginal()
      print("成功：原本からの再削減、設定を含む保存名、前回結果の保持")
      try testPublicationProtectsExistingItems()
      print("成功：保存先の既存ファイル・フォルダ・リンクの保護")
      try testLegacyNames()
      print("成功：CP932・UTF-8・Unicode拡張の混在、記号と空白の保持")
      try testUndecodableNames()
      print("成功：文字コードを判別できない項目の除外と拒否")
      try testRAR()
      print("成功：RAR4・RAR5のZIP変換")
      try testFailures()
      try await testSkipRetry()
      print("成功：破損画像・暗号化・破損アーカイブの失敗と後始末")
      try testUnsafeCatalogs()
      print("成功：パス逸脱・リンク・衝突・分割の拒否")
      try await testCancellation()
      print("成功：処理キャンセルと子プロセスの強制停止")
      try await testModel()
      print("成功：設定保存・復元、キュー、再削減、元ファイルの削除対象")
      if let directory = ProcessInfo.processInfo.environment["REDUCER_TEST_DIRECTORY"] {
        try testExternalDirectory(URL(fileURLWithPath: directory, isDirectory: true))
        try testForcedJPEG(in: URL(fileURLWithPath: directory, isDirectory: true))
        print("成功：指定フォルダでZIP・7z・TARを各2回変換、元ファイルと既存項目の保護、内部構造・縮小画像の検証")
      }
    } catch {
      fputs("失敗：\(error)\n", stderr)
      exit(1)
    }
  }
}
