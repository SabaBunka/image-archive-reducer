import AppKit
import CoreFoundation
import Darwin
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct ReductionSettings: Sendable {
  let longEdge: Int
  let jpegQuality: Int
  var forceJPEG = true
  var ignoreUndecodableNames = true
  var isValid: Bool { (1...100_000).contains(longEdge) && (1...100).contains(jpegQuality) }
}

struct ReductionProgress: Sendable {
  let message: String
  var fraction: Double? = nil
}

struct FileSnapshot: Equatable, Sendable {
  let size: UInt64
  let modified: Date
  let number: UInt64?

  init(_ url: URL, attributes: [FileAttributeKey: Any]? = nil, sizeOverride: UInt64? = nil) throws {
    let values = try attributes ?? FileManager.default.attributesOfItem(atPath: url.path)
    guard (values[.type] as? FileAttributeType == .typeRegular || sizeOverride != nil),
      let size = (values[.size] as? NSNumber)?.uint64Value,
      let modified = values[.modificationDate] as? Date
    else { throw ReductionError.message("通常のファイルを確認できません：\(url.lastPathComponent)") }
    self.size = sizeOverride ?? size
    self.modified = modified
    let persistent = (try? url.resourceValues(forKeys: [.volumeSupportsPersistentIDsKey])
      .volumeSupportsPersistentIDs) == true
    number = persistent ? (values[.systemFileNumber] as? NSNumber)?.uint64Value : nil
  }
}

struct ReductionResult: Sendable {
  let original: URL
  let output: URL
  var originalIsDirectory = false
  var originalIsLZH = false
  let originalSnapshot: FileSnapshot
  let outputSnapshot: FileSnapshot
  let originalBytes: Int64
  let outputBytes: Int64
  let resized: Int
  let jpegSaved: Int
  let unchanged: Int
  let unsupported: Int
  let ignoredNames: Int
  var skippedPaths: [String] = []

  func deletionTarget(minimumReduction: Int?, preferOriginalLZH: Bool = false) -> DeletionTarget? {
    if originalIsDirectory || (originalIsLZH && preferOriginalLZH) { return .original }
    guard let minimumReduction else { return nil }
    guard originalBytes > 0 else { return .output }
    // 必要な削減量をバイト単位で切り上げ、整数の桁あふれと表示の丸めを避ける。
    let percent = Int64(minimumReduction)
    let requiredSavings = originalBytes / 100 * percent + (originalBytes % 100 * percent + 99) / 100
    return originalBytes - outputBytes >= requiredSavings ? .original : .output
  }
}

enum DeletionTarget {
  case original, output

  var fileLabel: String { self == .original ? "元ファイル・フォルダ" : "変換後ZIP" }
}

enum ReductionError: LocalizedError {
  case message(String)
  var errorDescription: String? {
    switch self {
    case .message(let message): return message
    }
  }
}

func withArchivePath<T>(_ path: String, _ body: () throws -> T) throws -> T {
  do { return try body() }
  catch is CancellationError { throw CancellationError() }
  catch {
    throw ReductionError.message("\(error.localizedDescription)\nアーカイブ内のパス：\(path)")
  }
}

struct ImageProcessingError: LocalizedError {
  let path: String
  let reason: String
  let originalSnapshot: FileSnapshot
  var errorDescription: String? { "\(reason)\nアーカイブ内のパス：\(path)" }
}

enum NameEncoding: String, CaseIterable, Sendable, Identifiable {
  case utf8, cp932, shiftJIS, eucJP, macJapanese, latin1
  var id: String { rawValue }
  var label: String {
    switch self {
    case .utf8: return "UTF-8"
    case .cp932: return "日本語（Windows、CP932）"
    case .shiftJIS: return "日本語（Shift JIS）"
    case .eucJP: return "日本語（EUC-JP）"
    case .macJapanese: return "日本語（Mac OS）"
    case .latin1: return "欧米（ISO Latin 1）"
    }
  }
  var encoding: String.Encoding {
    switch self {
    case .utf8: return .utf8
    case .cp932: return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.dosJapanese.rawValue)))
    case .shiftJIS: return .shiftJIS
    case .eucJP: return .japaneseEUC
    case .macJapanese: return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.macJapanese.rawValue)))
    case .latin1: return .isoLatin1
    }
  }
}

struct NameEncodingError: LocalizedError, Sendable {
  let names: [Data]
  var errorDescription: String? { "アーカイブ内のファイル名の文字コードを判別できません。" }
  func preview(_ encoding: NameEncoding) -> String? {
    let decoded = names.compactMap { String(data: $0, encoding: encoding.encoding) }
    guard decoded.count == names.count else { return nil }
    let examples = decoded.filter { !$0.unicodeScalars.allSatisfy { $0.isASCII } }
    return (examples.isEmpty ? decoded : examples).prefix(3).joined(separator: " ／ ")
  }
}

// レベル0のLZH名を、7-Zipが区切りを正規化する前のバイト列で取得する。
struct LZHNames {
  struct Item { let name: Data; let size: UInt32 }
  static func read(_ url: URL) throws -> [Item]? {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let fileSize = try handle.seekToEnd()
    var offset: UInt64 = 0
    var names: [Item] = []
    var nameBytes = 0
    while offset < fileSize {
      try Task.checkCancellation()
      try handle.seek(toOffset: offset)
      guard let head = try handle.read(upToCount: 22), !head.isEmpty else { break }
      if head[0] == 0 {
        if head.count == 22, head[2] == 0x2D, head[20] > 0 { return nil }
        break
      }
      guard head.count == 22 else { throw ReductionError.message("LZHのヘッダーが途中で終わっています。") }
      guard head[20] == 0 else { return nil }
      let headerSize = Int(head[0]) + 2
      let nameLength = Int(head[21])
      guard headerSize >= 24 + nameLength, offset + UInt64(headerSize) <= fileSize else {
        throw ReductionError.message("LZHのヘッダーを読み取れません。")
      }
      guard let name = try handle.read(upToCount: nameLength), name.count == nameLength else {
        throw ReductionError.message("LZHのファイル名を読み取れません。")
      }
      let packed = UInt32(head[7]) | UInt32(head[8]) << 8 | UInt32(head[9]) << 16 | UInt32(head[10]) << 24
      let size = UInt32(head[11]) | UInt32(head[12]) << 8 | UInt32(head[13]) << 16 | UInt32(head[14]) << 24
      let next = offset + UInt64(headerSize) + UInt64(packed)
      guard next <= fileSize else { throw ReductionError.message("LZHのデータが途中で終わっています。") }
      nameBytes += name.count
      guard nameBytes <= 32 * 1024 * 1024 else {
        throw ReductionError.message("LZHのファイル名一覧が大きすぎます。")
      }
      names.append(Item(name: name, size: size))
      guard names.count <= 1_000_000 else { throw ReductionError.message("LZHの項目数が上限を超えました。") }
      offset = next
    }
    return names
  }
}

// アーカイブ処理は画面から独立させ、子プロセスと一時領域を処理単位で所有する。
struct ArchiveTool: Sendable {
  let executable: URL

  static var bundled: ArchiveTool {
    let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/7zz")
    let development = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent(".build/sevenzip/7zz")
    return ArchiveTool(
      executable: FileManager.default.isExecutableFile(atPath: bundled.path) ? bundled : development
    )
  }

  static func supports(_ url: URL) -> Bool {
    ["zip", "7z", "rar", "tar", "lzh", "lha"].contains(url.pathExtension.lowercased())
  }

  func run(
    _ arguments: [String], in directory: URL? = nil, logDirectory: URL,
    maximumBytes: Int64 = 1_048_576, output: URL? = nil, expectedBytes: Int64? = nil
  ) throws -> String {
    try Task.checkCancellation()
    guard FileManager.default.isExecutableFile(atPath: executable.path) else {
      throw ReductionError.message("7-Zipを利用できません。アプリを再ビルドしてください。")
    }
    let log = logDirectory.appendingPathComponent(UUID().uuidString)
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let handle = try FileHandle(forWritingTo: log)
    let outputHandle: FileHandle?
    if let output {
      FileManager.default.createFile(atPath: output.path, contents: nil)
      outputHandle = try FileHandle(forWritingTo: output)
    } else {
      outputHandle = nil
    }
    defer {
      try? outputHandle?.close()
      try? handle.close()
      try? FileManager.default.removeItem(at: log)
    }
    let process = Process()
    process.executableURL = executable
    process.currentDirectoryURL = directory
    // パスワード入力・上書き確認を待たず、空のパスワードで失敗させる。
    let passwordArguments = arguments.first == "a" ? [] : ["-p"]
    process.arguments =
      Array(arguments.prefix(1)) + ["-bd", "-y", "-bsp0", "-sccUTF-8"] + passwordArguments
      + arguments.dropFirst()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = outputHandle ?? handle
    process.standardError = handle
    var environment = ProcessInfo.processInfo.environment
    environment["LC_ALL"] = "en_US.UTF-8"
    process.environment = environment
    try process.run()
    do {
      while process.isRunning {
        try Task.checkCancellation()
        let bytes = try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? NSNumber
        guard (bytes?.int64Value ?? 0) <= maximumBytes else {
          throw ReductionError.message("アーカイブの一覧または処理ログが大きすぎます。")
        }
        if let output, let expectedBytes {
          let written =
            try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber
          guard (written?.int64Value ?? 0) <= expectedBytes else {
            throw ReductionError.message("展開データが一覧のサイズを超えました。")
          }
        }
        Thread.sleep(forTimeInterval: 0.02)
      }
      process.waitUntilExit()
      try Task.checkCancellation()
      let bytes = try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? NSNumber
      guard (bytes?.int64Value ?? 0) <= maximumBytes else {
        throw ReductionError.message("アーカイブの一覧または処理ログが大きすぎます。")
      }
      let text = String(decoding: try Data(contentsOf: log), as: UTF8.self)
      guard process.terminationStatus == 0 else {
        let lower = text.lowercased()
        if lower.contains("password") || lower.contains("encrypted") {
          throw ReductionError.message("暗号化アーカイブには対応していません。")
        }
        if lower.contains("volume") {
          throw ReductionError.message("分割アーカイブには対応していません。")
        }
        throw ReductionError.message(
          "7-Zipの処理に失敗しました。破損・空き容量・アクセス権を確認してください。\n" + String(text.suffix(1200)))
      }
      if let output, let expectedBytes {
        let written =
          try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber
        guard written?.int64Value == expectedBytes else {
          throw ReductionError.message("展開データのサイズが一致しません。")
        }
      }
      return text
    } catch {
      if process.isRunning {
        process.terminate()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
        while process.isRunning && ContinuousClock.now < deadline {
          Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
      }
      process.waitUntilExit()
      throw error
    }
  }

  func catalog(_ archive: URL, logs: URL, ignoreUndecodableNames: Bool = false,
    nameEncoding: NameEncoding? = nil) throws -> ArchiveCatalog {
    let text = try run(
      ["l", "-slt", "--", archive.path], logDirectory: logs, maximumBytes: 32 * 1024 * 1024)
    let rawNames = text.contains("\nType = Lzh\n") ? try LZHNames.read(archive) : nil
    return try ArchiveCatalog(text: text, ignoreUndecodableNames: ignoreUndecodableNames,
      rawNames: rawNames, nameEncoding: nameEncoding)
  }

  func extract(_ entry: ArchiveCatalog.Entry, from archive: URL, to output: URL, logs: URL) throws {
    let selection = logs.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: selection) }
    // 引数のUnicode正規化を避け、7-Zipが列挙した元の名前を直接指定する。
    try Data(("\"" + entry.archivePath + "\"\n").utf8).write(to: selection)
    _ = try run(
      [
        "x", "-so", "-spd", "-ssc", "-bso0", "-bse2", "-scsUTF-8", "-i@" + selection.path, "--",
        archive.path,
      ], logDirectory: logs, output: output, expectedBytes: entry.size)
  }
}

struct ArchiveCatalog {
  struct Entry {
    let path: String
    let archivePath: String
    let size: Int64
    let isDirectory: Bool
  }
  let entries: [Entry]
  let usesJapaneseEncoding: Bool
  let isLZH: Bool
  let ignoredNames: Int
  var files: [Entry] { entries.filter { !$0.isDirectory } }

  // 暗黙の親フォルダも含め、展開時に増減した項目を検出する。
  var paths: [String: Bool] {
    var result: [String: Bool] = [:]
    for entry in entries {
      result[entry.path] = entry.isDirectory
      var parts = entry.path.split(separator: "/").map(String.init)
      while parts.count > 1 {
        parts.removeLast()
        result[parts.joined(separator: "/")] = true
      }
    }
    return result
  }

  init(text: String, ignoreUndecodableNames: Bool = false,
    rawNames: [LZHNames.Item]? = nil, nameEncoding: NameEncoding? = nil) throws {
    guard let separator = text.range(of: "----------\n") else {
      throw ReductionError.message("アーカイブの一覧を読み取れません。")
    }
    let header = String(text[..<separator.lowerBound])
    guard
      header.split(separator: "\n").contains(where: {
        ["Type = zip", "Type = 7z", "Type = Rar", "Type = Rar5", "Type = tar", "Type = Lzh"].contains(String($0))
      })
    else { throw ReductionError.message("ZIP・7z・RAR・TAR・LZH以外のアーカイブには対応していません。") }
    if header.contains("Multivolume = +") || header.contains("Volume = +")
      || header.range(of: #"Volumes = (?:[2-9]|[1-9][0-9]+)(?:\n|$)"#, options: .regularExpression)
        != nil
    {
      throw ReductionError.message("分割アーカイブには対応していません。")
    }
    let isZIP = header.split(separator: "\n").contains("Type = zip")
    let isLZH = header.split(separator: "\n").contains("Type = Lzh")
    var entries: [Entry] = []
    var japanese = false
    var ignored = 0
    var rawIndex = 0
    var selectionPaths = Set<String>()
    var explicitPaths = Set<String>()
    var allPaths: [String: (path: String, directory: Bool)] = [:]
    for record in text[separator.upperBound...].components(separatedBy: "\n\n") {
      try Task.checkCancellation()
      if record.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
      var fields: [String: String] = [:]
      for line in record.split(separator: "\n") {
        guard let split = line.range(of: " = ") else {
          throw ReductionError.message("改行を含む名前など、一覧を正確に読み取れない項目があります。")
        }
        let key = String(line[..<split.lowerBound])
        guard fields[key] == nil else { throw ReductionError.message("一覧の項目が重複しています。") }
        fields[key] = String(line[split.upperBound...])
      }
      guard let archivePath = fields["Path"] else {
        throw ReductionError.message("一覧のファイル名が見つかりません。")
      }
      if fields["Encrypted"] == "+" {
        throw ReductionError.message("暗号化アーカイブには対応していません。\nアーカイブ内のパス：\(archivePath)")
      }
      if fields["Split Before"] == "+" || fields["Split After"] == "+" {
        throw ReductionError.message("分割アーカイブには対応していません。\nアーカイブ内のパス：\(archivePath)")
      }
      var path = archivePath
      if let rawNames {
        guard rawIndex < rawNames.count else { throw ReductionError.message("LZHの項目数が一致しません。") }
        let raw = rawNames[rawIndex]
        rawIndex += 1
        guard fields["Size"].flatMap(UInt32.init) == raw.size,
          selectionPaths.insert(archivePath).inserted else {
          throw ReductionError.message("LZHの項目を安全に区別できません。")
        }
        let encodings: [NameEncoding] = nameEncoding.map { [$0] } ?? [.utf8, .cp932]
        guard let decoded = encodings.lazy.compactMap({ String(data: raw.name, encoding: $0.encoding) }).first else {
          throw NameEncodingError(names: rawNames.map(\.name))
        }
        path = decoded.replacingOccurrences(of: "\\", with: "/")
        japanese = true
      }
      let attributes = fields["Attributes"] ?? ""
      let directory = fields["Folder"] == "+" || attributes.hasPrefix("D") || path.hasSuffix("/")
      if !(fields["Symbolic Link"] ?? "").isEmpty || !(fields["Hard Link"] ?? "").isEmpty
        || attributes.split(separator: " ").last?.hasPrefix("l") == true
      {
        throw ReductionError.message("リンクを含むアーカイブは、構造を維持できないため処理しません。\nアーカイブ内のパス：\(path)")
      }
      if let mode = attributes.split(separator: " ").last, mode.count >= 10,
        let kind = mode.first, "bcps".contains(kind)
      {
        throw ReductionError.message("特殊なファイルを含むアーカイブには対応していません。\nアーカイブ内のパス：\(path)")
      }
      if isZIP || (isLZH && rawNames == nil) {
        let flags = (fields["Characteristics"] ?? "").split(separator: " ")
        if (isLZH || (!flags.contains("UTF8") && !flags.contains("up")))
          && path.unicodeScalars.contains(where: { (0xEF80...0xEFFF).contains($0.value) })
        {
          let bytes = Self.originalNameBytes(path)
          let decoded = nameEncoding.flatMap { String(data: bytes, encoding: $0.encoding) }
            ?? (nameEncoding == nil ? Self.decodeJapanesePath(path) : nil)
          guard let decoded else {
            if isZIP && ignoreUndecodableNames && nameEncoding == nil {
              ignored += 1
              continue
            }
            throw NameEncodingError(names: [bytes])
          }
          path = decoded
          japanese = true
        }
      }
      while path.hasPrefix("./") { path.removeFirst(2) }
      if directory && path.hasSuffix("/") { path.removeLast() }
      if directory && (path == "." || path.isEmpty) { continue }
      guard Self.isSafe(path), explicitPaths.insert(path).inserted else {
        throw ReductionError.message("安全に保持できない名前、または重複した名前があります：\(path)")
      }
      guard let size = fields["Size"].flatMap(Int64.init), size >= 0 else {
        throw ReductionError.message("ファイルの展開サイズを読み取れません：\(path)")
      }
      let parts = path.split(separator: "/").map(String.init)
      for count in 1...parts.count {
        let prefix = parts.prefix(count).joined(separator: "/")
        let isDirectory = count < parts.count || directory
        let key = prefix.folding(
          options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        if let previous = allPaths[key],
          previous.path != prefix || previous.directory != isDirectory
        {
          throw ReductionError.message("大文字小文字などの名前の衝突があり、構造を保持できません：\(path)")
        }
        allPaths[key] = (prefix, isDirectory)
      }
      entries.append(
        Entry(path: path, archivePath: archivePath, size: size, isDirectory: directory))
    }
    if let rawNames, rawIndex != rawNames.count {
      throw ReductionError.message("LZHの項目数が一致しません。")
    }
    self.entries = entries
    self.usesJapaneseEncoding = japanese
    self.isLZH = isLZH
    self.ignoredNames = ignored
  }

  static func isSafe(_ path: String) -> Bool {
    !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\")
      && !path.contains(where: { $0.isNewline || $0 == "\0" || $0 == ":" })
      && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
        !$0.isEmpty && $0 != "." && $0 != ".."
      }
  }

  private static func originalNameBytes(_ path: String) -> Data {
    var bytes = Data()
    for scalar in path.unicodeScalars {
      if (0xEF80...0xEFFF).contains(scalar.value) {
        bytes.append(UInt8(scalar.value - 0xEF00))
      } else {
        bytes.append(contentsOf: String(scalar).utf8)
      }
    }
    return bytes
  }

  private static func decodeJapanesePath(_ path: String) -> String? {
    let bytes = originalNameBytes(path)
    let encoding = String.Encoding(
      rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.dosJapanese.rawValue)))
    return String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: encoding)
  }

  func verifyExtraction(at root: URL) throws {
    var actual: [String: Bool] = [:]
    let expectedFiles = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0.size) })
    func visit(_ directory: URL, prefix: String) throws {
      for name in try Self.childNames(directory) {
        try Task.checkCancellation()
        let url = directory.appendingPathComponent(name)
        let relative = prefix + name
        let values = try withArchivePath(relative) { try url.resourceValues(forKeys: [
          .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ]) }
        guard values.isSymbolicLink != true,
          values.isDirectory == true || values.isRegularFile == true
        else {
          throw ReductionError.message("展開結果にリンクまたは特殊なファイルが含まれています：\(relative)")
        }
        guard actual[relative] == nil else { throw ReductionError.message("展開後に名前が衝突しました：\(relative)") }
        actual[relative] = values.isDirectory == true
        if values.isRegularFile == true, expectedFiles[relative] != values.fileSize.map(Int64.init)
        {
          throw ReductionError.message("展開後のファイル名またはサイズが一致しません：\(relative)")
        }
        if values.isDirectory == true { try visit(url, prefix: relative + "/") }
      }
    }
    try visit(root, prefix: "")
    guard actual == paths else {
      let missing = paths.keys.filter { actual[$0] != paths[$0] }.sorted().prefix(5)
      let extra = actual.keys.filter { paths[$0] != actual[$0] }.sorted().prefix(5)
      throw ReductionError.message(
        "展開後のファイル名・フォルダ構造が一致しません。\n不足：\(Array(missing))\n追加：\(Array(extra))")
    }
  }

  static func childNames(_ directory: URL) throws -> [String] {
    // Foundationの列挙は._ファイルを隠すため、全項目をPOSIXで列挙する。
    guard let stream = opendir(directory.path) else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { closedir(stream) }
    var names: [String] = []
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        if errno != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return names
      }
      let name = withUnsafePointer(to: &entry.pointee.d_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
          String(validatingCString: $0)
        }
      }
      guard let name else { throw ReductionError.message("展開後のファイル名の文字コードを読み取れません。") }
      if name != "." && name != ".." { names.append(name) }
    }
  }
}

enum ImageReducer {
  enum Outcome: Equatable {
    case processed(resized: Bool, jpegSaved: Bool, output: URL)
    case unchanged, unsupported, notImage
  }

  static func isImage(_ url: URL) -> Bool {
    let knownExtensions: Set<String> = [
      "jpg", "jpeg", "png", "gif", "heic", "heif", "tif", "tiff", "bmp", "webp", "avif", "ico", "icns",
    ]
    return knownExtensions.contains(url.pathExtension.lowercased())
      || UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
  }

  static func reduce(
    _ url: URL, settings: ReductionSettings, temporaryDirectory: URL,
    occupiedPaths: Set<String> = []
  ) throws
    -> Outcome
  {
    try Task.checkCancellation()
    guard isImage(url) else { return .notImage }
    guard
      let source = CGImageSourceCreateWithURL(
        url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
      let type = CGImageSourceGetType(source)
    else {
      if let inferredType = UTType(filenameExtension: url.pathExtension),
        !(CGImageSourceCopyTypeIdentifiers() as! [String]).contains(inferredType.identifier)
      {
        return .unsupported
      }
      throw ReductionError.message("画像を読み取れません。")
    }
    let imageCount = CGImageSourceGetCount(source)
    guard imageCount > 0 else {
      throw ReductionError.message("画像を読み取れません。")
    }
    guard imageCount == 1 else { return .unsupported }
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
    else {
      throw ReductionError.message("画像の寸法を読み取れません。")
    }
    let needsResize = max(width, height) > settings.longEdge
    guard needsResize || settings.forceJPEG else { return .unchanged }
    let outputType = settings.forceJPEG ? UTType.jpeg.identifier as CFString : type
    let outputURL =
      settings.forceJPEG ? try jpegOutputURL(for: url, occupiedPaths: occupiedPaths) : url
    let writableTypes = CGImageDestinationCopyTypeIdentifiers() as! [String]
    guard writableTypes.contains(outputType as String) else { return .unsupported }
    guard
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: min(settings.longEdge, max(width, height)),
          kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary), max(image.width, image.height) <= settings.longEdge
    else {
      throw ReductionError.message("画像を縮小できません。")
    }
    let outputImage = settings.forceJPEG ? try jpegPixels(image) : image
    try Task.checkCancellation()
    let temporary = temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, outputType, 1, nil)
    else {
      throw ReductionError.message("指定した画像形式で保存できません。")
    }
    // 色情報などを引き継ぎ、向きと寸法は実際に保存する画素に合わせる。
    var outputProperties = properties
    outputProperties[kCGImagePropertyOrientation] = 1
    outputProperties[kCGImagePropertyPixelWidth] = image.width
    outputProperties[kCGImagePropertyPixelHeight] = image.height
    outputProperties[kCGImageDestinationEmbedThumbnail] = false
    var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
    exif[kCGImagePropertyExifPixelXDimension] = image.width
    exif[kCGImagePropertyExifPixelYDimension] = image.height
    outputProperties[kCGImagePropertyExifDictionary] = exif
    var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
    tiff[kCGImagePropertyTIFFOrientation] = 1
    outputProperties[kCGImagePropertyTIFFDictionary] = tiff
    if outputType as String == UTType.jpeg.identifier {
      outputProperties[kCGImageDestinationLossyCompressionQuality] =
        Double(settings.jpegQuality) / 100
    }
    if settings.forceJPEG {
      outputProperties[kCGImagePropertyColorModel] = kCGImagePropertyColorModelRGB
      outputProperties[kCGImagePropertyHasAlpha] = false
      outputProperties[kCGImagePropertyDepth] = 8
      outputProperties.removeValue(forKey: kCGImagePropertyProfileName)
    }
    CGImageDestinationAddImage(destination, outputImage, outputProperties as CFDictionary)
    guard CGImageDestinationFinalize(destination),
      let saved = CGImageSourceCreateWithURL(temporary as CFURL, nil),
      CGImageSourceGetType(saved) == outputType,
      let savedProperties = CGImageSourceCopyPropertiesAtIndex(saved, 0, nil) as? [CFString: Any],
      savedProperties[kCGImagePropertyPixelWidth] as? Int == image.width,
      savedProperties[kCGImagePropertyPixelHeight] as? Int == image.height
    else {
      throw ReductionError.message("縮小画像の保存に失敗しました。")
    }
    try Task.checkCancellation()
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    // 一時展開した画像だけを置き換え、入力アーカイブは変更しない。
    if outputURL == url {
      guard Darwin.rename(temporary.path, url.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
      }
    } else {
      try FileManager.default.moveItem(at: temporary, to: outputURL)
      try FileManager.default.removeItem(at: url)
    }
    if let date = attributes[.modificationDate] {
      try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: outputURL.path)
    }
    return .processed(
      resized: needsResize, jpegSaved: outputType as String == UTType.jpeg.identifier,
      output: outputURL)
  }

  static func collisionKey(_ url: URL) -> String {
    url.path.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
  }

  private static func jpegOutputURL(for source: URL, occupiedPaths: Set<String>) throws -> URL {
    if ["jpg", "jpeg"].contains(source.pathExtension.lowercased()) { return source }
    let base = ((try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
      ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent)
    let parent = source.deletingLastPathComponent()
    for number in 0...100_000 {
      try Task.checkCancellation()
      let suffix = number == 0 ? "" : " (\(number))"
      let candidate = parent.appendingPathComponent(base + suffix + ".jpg")
      if !occupiedPaths.contains(collisionKey(candidate)),
        !FileManager.default.fileExists(atPath: candidate.path)
      {
        return candidate
      }
    }
    throw ReductionError.message("JPEG保存名の連番が上限に達しました。")
  }

  private static func jpegPixels(_ image: CGImage) throws -> CGImage {
    let colorSpace =
      image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
      ?? CGColorSpace(name: CGColorSpace.sRGB)!
    guard
      let context = CGContext(
        data: nil, width: image.width, height: image.height,
        bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw ReductionError.message("JPEG用の画像を準備できません。") }
    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(bounds)
    context.draw(image, in: bounds)
    guard let output = context.makeImage() else {
      throw ReductionError.message("JPEG用の画像を準備できません。")
    }
    return output
  }
}

struct ArchiveReducer: Sendable {
  var tool = ArchiveTool.bundled

  func reduce(
    _ input: URL, settings: ReductionSettings, skippedPaths: Set<String> = [],
    expectedSnapshot: FileSnapshot? = nil, nameEncoding: NameEncoding? = nil, progress: @Sendable (ReductionProgress) -> Void
  ) throws -> ReductionResult {
    guard settings.isValid else {
      throw ReductionError.message("長辺は1〜100000px、JPEG品質は1〜100で指定してください。")
    }
    let manager = FileManager.default
    let source = input.standardizedFileURL.resolvingSymlinksInPath()
    let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
    let isDirectory = values.isDirectory == true
    guard isDirectory || (values.isRegularFile == true && ArchiveTool.supports(source)) else {
      throw ReductionError.message("対応するアーカイブまたはフォルダを指定してください。")
    }
    let original = try manager.attributesOfItem(atPath: source.path)
    let workspace = manager.temporaryDirectory.appendingPathComponent(
      "ImageArchiveReducer-" + UUID().uuidString)
    try manager.createDirectory(
      at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: workspace) }
    let staging = workspace.appendingPathComponent("files", isDirectory: true)
    try manager.createDirectory(at: staging, withIntermediateDirectories: false)
    // 保存先と同じボリュームでZIPを作り、完成後だけ既存項目を上書きせず移動する。
    let outputDirectory = source.deletingLastPathComponent().appendingPathComponent(
      ".ImageArchiveReducer-" + UUID().uuidString, isDirectory: true)
    try manager.createDirectory(
      at: outputDirectory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: outputDirectory) }
    let archive = outputDirectory.appendingPathComponent("result.zip")
    let catalog: ArchiveCatalog
    if isDirectory {
      progress(ReductionProgress(message: "フォルダを確認・コピー中"))
      var records = "Type = zip\n----------\n"
      var hasImage = false
      func copyContents(_ directory: URL, prefix: String) throws {
        for name in try ArchiveCatalog.childNames(directory).sorted() {
          try Task.checkCancellation()
          let path = prefix + name
          guard ArchiveCatalog.isSafe(path) else {
            throw ReductionError.message("安全に保持できない名前があります：\(path)")
          }
          let item = directory.appendingPathComponent(name)
          let attributes = try manager.attributesOfItem(atPath: item.path)
          let type = attributes[.type] as? FileAttributeType
          let destination = staging.appendingPathComponent(path)
          if type == .typeDirectory {
            records += "Path = \(path)\nFolder = +\nSize = 0\n\n"
            try manager.createDirectory(at: destination, withIntermediateDirectories: false)
            try copyContents(item, prefix: path + "/")
          } else if type == .typeRegular {
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            records += "Path = \(path)\nSize = \(size)\n\n"
            if ImageReducer.isImage(item) { hasImage = true }
            try manager.copyItem(at: item, to: destination)
          } else {
            throw ReductionError.message("リンクまたは特殊なファイルには対応していません：\(path)")
          }
        }
      }
      try copyContents(source, prefix: "")
      guard hasImage else { throw ReductionError.message("フォルダ内に画像ファイルがありません。") }
      catalog = try ArchiveCatalog(text: records)
    } else {
      progress(ReductionProgress(message: "アーカイブを確認中"))
      catalog = try tool.catalog(
        source, logs: workspace, ignoreUndecodableNames: settings.ignoreUndecodableNames,
        nameEncoding: nameEncoding)
      progress(ReductionProgress(message: "アーカイブを展開中"))
      if catalog.usesJapaneseEncoding || catalog.ignoredNames > 0 {
        for (path, directory) in catalog.paths where directory {
          try withArchivePath(path) {
            try manager.createDirectory(at: staging.appendingPathComponent(path), withIntermediateDirectories: true)
          }
        }
        for entry in catalog.files {
          try withArchivePath(entry.path) {
            try tool.extract(entry, from: source, to: staging.appendingPathComponent(entry.path), logs: workspace)
          }
        }
      } else {
        _ = try tool.run(
          ["x", "-bso0", "-bse2", "-o" + staging.path, "--", source.path], logDirectory: workspace)
        for entry in catalog.files
        where !manager.fileExists(atPath: staging.appendingPathComponent(entry.path).path) {
          let output = staging.appendingPathComponent(entry.path)
          try withArchivePath(entry.path) {
            try manager.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try tool.extract(entry, from: source, to: output, logs: workspace)
          }
        }
      }
    }
    try catalog.verifyExtraction(at: staging)
    let originalBytes = isDirectory ? catalog.files.reduce(Int64(0)) { $0 + $1.size }
      : (original[.size] as? NSNumber)?.int64Value ?? 0
    let originalSnapshot = try FileSnapshot(source, sizeOverride: UInt64(originalBytes))
    var resized = 0
    var jpegSaved = 0
    var unchanged = 0
    var unsupported = 0
    let files = catalog.files
    var expectedPaths = catalog.paths
    var occupiedPaths = Set(
      expectedPaths.keys.map { ImageReducer.collisionKey(staging.appendingPathComponent($0)) })
    for (index, entry) in files.enumerated() {
      try Task.checkCancellation()
      progress(
        ReductionProgress(
          message: "画像を確認・縮小中 \(index + 1)/\(files.count)：\(entry.path)",
          fraction: Double(index) / Double(max(files.count, 1))))
      if skippedPaths.contains(entry.path) { continue }
      let outcome: ImageReducer.Outcome
      do {
        outcome = try autoreleasepool {
          try ImageReducer.reduce(
            staging.appendingPathComponent(entry.path), settings: settings,
            temporaryDirectory: workspace, occupiedPaths: occupiedPaths)
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw ImageProcessingError(
          path: entry.path, reason: error.localizedDescription, originalSnapshot: originalSnapshot)
      }
      switch outcome {
      case .processed(let didResize, let didSaveJPEG, let output):
        if didResize { resized += 1 }
        if didSaveJPEG { jpegSaved += 1 }
        let outputPath = (entry.path as NSString).deletingLastPathComponent
        let relative =
          outputPath.isEmpty
          ? output.lastPathComponent : outputPath + "/" + output.lastPathComponent
        if relative != entry.path {
          expectedPaths.removeValue(forKey: entry.path)
          expectedPaths[relative] = false
          occupiedPaths.remove(
            ImageReducer.collisionKey(staging.appendingPathComponent(entry.path)))
          occupiedPaths.insert(ImageReducer.collisionKey(output))
        }
      case .unchanged: unchanged += 1
      case .unsupported: unsupported += 1
      case .notImage: break
      }
    }
    progress(ReductionProgress(message: "ZIPを作成中"))
    _ = try tool.run(
      ["a", "-tzip", "-mx=5", "-mcu=on", "-sse", "-bso0", "-bse2", "--", archive.path, "."],
      in: staging, logDirectory: workspace)
    progress(ReductionProgress(message: "ZIPの内容を検証中"))
    let outputCatalog = try tool.catalog(archive, logs: workspace)
    guard outputCatalog.paths == expectedPaths else {
      throw ReductionError.message("ZIP作成後のファイル名・フォルダ構造が一致しません。保存を中止しました。")
    }
    for entry in outputCatalog.files {
      try withArchivePath(entry.path) {
        let bytes =
          try manager.attributesOfItem(atPath: staging.appendingPathComponent(entry.path).path)[.size]
          as? NSNumber
        guard bytes?.int64Value == entry.size else {
          throw ReductionError.message("ZIP内のファイルサイズが一致しません。")
        }
      }
    }
    _ = try tool.run(["t", "-bso0", "-bse2", "--", archive.path], logDirectory: workspace)
    try Task.checkCancellation()
    do {
      // 古い変更日を設定すると作成日も変わることがあるため、作成日は最後に設定する。
      try manager.setAttributes([.modificationDate: originalSnapshot.modified], ofItemAtPath: archive.path)
      if let creationDate = original[.creationDate] as? Date {
        try manager.setAttributes([.creationDate: creationDate], ofItemAtPath: archive.path)
      }
    } catch {
      throw ReductionError.message("出力ZIPに元ファイルの日時を引き継げませんでした：\(error.localizedDescription)")
    }
    let outputSnapshot = try FileSnapshot(archive)
    try Task.checkCancellation()
    let output = try Self.publish(archive, source: source, settings: settings)
    return ReductionResult(
      original: source, output: output, originalIsDirectory: isDirectory, originalIsLZH: catalog.isLZH, originalSnapshot: originalSnapshot,
      outputSnapshot: outputSnapshot, originalBytes: originalBytes,
      outputBytes: Int64(outputSnapshot.size), resized: resized, jpegSaved: jpegSaved, unchanged: unchanged,
      unsupported: unsupported, ignoredNames: catalog.ignoredNames,
      skippedPaths: skippedPaths.sorted())
  }

  static func publish(_ archive: URL, source: URL, settings: ReductionSettings) throws -> URL {
    let manager = FileManager.default
    let directory = source.deletingLastPathComponent()
    let mode = settings.forceJPEG ? "jpeg" : "元形式"
    let base = ((try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
      ? source.lastPathComponent : source.deletingPathExtension().lastPathComponent)
      + " (\(settings.longEdge)px_q\(settings.jpegQuality)_\(mode))"
    for index in 1...100_000 {
      try Task.checkCancellation()
      let suffix = index == 1 ? "" : "_\(index)"
      let output = directory.appendingPathComponent(base + suffix + ".zip")
      do {
        // 既存項目を上書きしないAPIで、保存直前の衝突も回避する。
        try manager.moveItem(at: archive, to: output)
        return output
      } catch {
        let error = error as NSError
        guard (error.domain == NSCocoaErrorDomain
          && error.code == CocoaError.fileWriteFileExists.rawValue)
          || (error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST))
        else { throw error }
      }
    }
    throw ReductionError.message("保存名の連番が上限に達しました。")
  }

}

enum JobState {
  case queued, running, cancelling, completed, failed, cancelled
  var isActive: Bool { self == .queued || self == .running || self == .cancelling }
}

struct ReductionJob: Identifiable {
  let id = UUID()
  let input: URL
  let settings: ReductionSettings
  var skippedPaths: Set<String> = []
  var expectedSnapshot: FileSnapshot?
  var nameEncoding: NameEncoding?
  var state = JobState.queued
  var progress = ReductionProgress(message: "待機中")
  var result: ReductionResult?
  var originalDeleted = false
  var error: String?
  var imageError: ImageProcessingError?
  var nameEncodingError: NameEncodingError?
}

@MainActor
final class ReducerModel: ObservableObject {
  @Published var longEdgeText: String {
    didSet {
      if let value = Int(longEdgeText), (1...100_000).contains(value) {
        defaults.set(value, forKey: "longEdge")
      }
    }
  }
  @Published var qualityText: String {
    didSet {
      if let value = Int(qualityText), (1...100).contains(value) {
        defaults.set(value, forKey: "jpegQuality")
      }
    }
  }
  @Published var minimumReductionText: String {
    didSet {
      if let minimumReduction { defaults.set(minimumReduction, forKey: "minimumReduction") }
    }
  }
  @Published var preferOriginalLZH: Bool {
    didSet { defaults.set(preferOriginalLZH, forKey: "preferOriginalLZH") }
  }
  @Published var forceJPEG: Bool {
    didSet { defaults.set(forceJPEG, forKey: "forceJPEG") }
  }
  @Published var ignoreUndecodableNames: Bool {
    didSet { defaults.set(ignoreUndecodableNames, forKey: "ignoreUndecodableNames") }
  }
  @Published var jobs: [ReductionJob] = []
  @Published var notice: String?
  private let defaults: UserDefaults
  private var runner: Task<Void, Never>?
  private var worker: Task<ReductionResult, Error>?

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    let edge = defaults.integer(forKey: "longEdge")
    let quality = defaults.integer(forKey: "jpegQuality")
    let minimumReduction = defaults.integer(forKey: "minimumReduction")
    longEdgeText = String((1...100_000).contains(edge) ? edge : 2000)
    qualityText = String((1...100).contains(quality) ? quality : 85)
    minimumReductionText = String((1...100).contains(minimumReduction) ? minimumReduction : 10)
    preferOriginalLZH = defaults.object(forKey: "preferOriginalLZH") == nil
      ? true : defaults.bool(forKey: "preferOriginalLZH")
    forceJPEG =
      defaults.object(forKey: "forceJPEG") == nil ? true : defaults.bool(forKey: "forceJPEG")
    ignoreUndecodableNames = defaults.object(forKey: "ignoreUndecodableNames") == nil
      ? true : defaults.bool(forKey: "ignoreUndecodableNames")
  }

  var settings: ReductionSettings? {
    guard let edge = Int(longEdgeText), let quality = Int(qualityText) else { return nil }
    let settings = ReductionSettings(
      longEdge: edge, jpegQuality: quality, forceJPEG: forceJPEG,
      ignoreUndecodableNames: ignoreUndecodableNames)
    return settings.isValid ? settings : nil
  }
  var hasActiveJobs: Bool { jobs.contains { $0.state.isActive } }
  var minimumReduction: Int? {
    guard let value = Int(minimumReductionText), (1...100).contains(value) else { return nil }
    return value
  }
  var qualitySlider: Double {
    get { Double(min(100, max(1, Int(qualityText) ?? 85))) }
    set { qualityText = String(Int(newValue.rounded())) }
  }

  func enqueue(_ urls: [URL], using requestedSettings: ReductionSettings? = nil) {
    guard let settings = requestedSettings ?? settings else {
      notice = "長辺は1〜100000px、JPEG品質は1〜100の整数で指定してください。"
      return
    }
    var rejected: [String] = []
    for url in urls {
      let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
      guard url.isFileURL,
        ((try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
          || (ArchiveTool.supports(resolved) && (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true))
      else {
        rejected.append(url.lastPathComponent)
        continue
      }
      guard !jobs.contains(where: { $0.input == resolved && $0.state.isActive }) else { continue }
      jobs.append(ReductionJob(input: resolved, settings: settings))
    }
    notice =
      rejected.isEmpty
      ? nil : "追加できません（ZIP・7z・RAR・TAR・LZHまたはフォルダが対象）：" + rejected.joined(separator: "、")
    if runner == nil { runner = Task { await runQueue() } }
  }

  func retry(_ job: ReductionJob) {
    guard let result = job.result, !job.originalDeleted else { return }
    enqueue([result.original])
  }

  func retrySkippingImage(_ job: ReductionJob) {
    guard job.state == .failed, let failure = job.imageError, !job.originalDeleted,
      !jobs.contains(where: { $0.input == job.input && $0.state.isActive })
    else { return }
    var paths = job.skippedPaths
    paths.insert(failure.path)
    jobs.append(ReductionJob(input: job.input, settings: job.settings,
      skippedPaths: paths, expectedSnapshot: failure.originalSnapshot, nameEncoding: job.nameEncoding))
    if runner == nil { runner = Task { await runQueue() } }
  }

  func retryWithEncoding(_ job: ReductionJob, encoding: NameEncoding) {
    guard job.state == .failed, job.nameEncodingError != nil, !job.originalDeleted,
      !jobs.contains(where: { $0.input == job.input && $0.state.isActive }) else { return }
    jobs.append(ReductionJob(input: job.input, settings: job.settings,
      skippedPaths: job.skippedPaths, nameEncoding: encoding))
    if runner == nil { runner = Task { await runQueue() } }
  }

  func canDelete(_ job: ReductionJob, target: DeletionTarget) -> Bool {
    guard job.state == .completed, let result = job.result else { return false }
    if target == .original && job.originalDeleted { return false }
    let file = target == .original ? result.original : result.output
    return !jobs.contains { job in
      job.state.isActive && (job.input.path == file.path
        || job.input.path.hasPrefix(file.path + "/") || file.path.hasPrefix(job.input.path + "/"))
    }
  }

  func deletionTargets(for jobs: [ReductionJob]) -> [UUID: DeletionTarget] {
    var targets: [UUID: DeletionTarget] = [:]
    for job in jobs {
      guard let result = job.result else { continue }
      guard let target = result.deletionTarget(
        minimumReduction: minimumReduction, preferOriginalLZH: preferOriginalLZH) else { continue }
      if canDelete(job, target: target) { targets[job.id] = target }
    }
    return targets
  }

  func deleteItems(
    _ targets: [UUID: DeletionTarget],
    remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
  ) {
    var errors: [String] = []
    var deletedFiles = Set<String>()
    var removedIDs = Set<UUID>()
    for job in jobs {
      guard let target = targets[job.id], let result = job.result else { continue }
      let file = target == .original ? result.original : result.output
      guard canDelete(job, target: target) else {
        errors.append("\(file.lastPathComponent)：処理中または削除済みです。")
        continue
      }
      do {
        if !deletedFiles.contains(file.path) {
          try remove(file)
          deletedFiles.insert(file.path)
        }
        removedIDs.insert(job.id)
      } catch {
        errors.append("\(file.lastPathComponent)：\(error.localizedDescription)")
      }
    }
    for index in jobs.indices where deletedFiles.contains(jobs[index].input.path) {
      jobs[index].originalDeleted = true
    }
    jobs.removeAll { removedIDs.contains($0.id) }
    notice = errors.isEmpty ? nil : "ファイルを削除できませんでした：\n" + errors.joined(separator: "\n")
  }

  func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
    guard let dropSettings = settings else {
      notice = "長辺とJPEG品質に有効な整数を入力してください。"
      return false
    }
    let providers = providers.filter {
      $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }
    guard !providers.isEmpty else { return false }
    Task {
      var urls: [URL] = []
      for provider in providers {
        let data: Data? = await withCheckedContinuation { continuation in
          provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
            continuation.resume(returning: data)
          }
        }
        if let data, let url = URL(dataRepresentation: data, relativeTo: nil) { urls.append(url) }
      }
      if urls.isEmpty {
        notice = "ドロップされたファイルの場所を取得できませんでした。"
      } else {
        enqueue(urls, using: dropSettings)
      }
    }
    return true
  }

  func chooseArchives() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = true
    panel.allowedContentTypes = ["zip", "7z", "rar", "tar", "lzh", "lha"].compactMap {
      UTType(filenameExtension: $0)
    }
    panel.message = "縮小するアーカイブまたはフォルダを選択してください。"
    if panel.runModal() == .OK { enqueue(panel.urls) }
  }

  func cancel(_ id: UUID) {
    guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
    switch jobs[index].state {
    case .queued:
      jobs[index].state = .cancelled
      jobs[index].progress = ReductionProgress(message: "キャンセル済み")
    case .running:
      jobs[index].state = .cancelling
      jobs[index].progress = ReductionProgress(message: "キャンセル中")
      worker?.cancel()
    default: break
    }
  }

  func cancelAll() {
    for id in jobs.filter({ $0.state.isActive }).map(\.id) { cancel(id) }
  }

  func stop() async {
    cancelAll()
    await runner?.value
  }

  private func runQueue() async {
    while let index = jobs.firstIndex(where: { $0.state == .queued }) {
      let job = jobs[index]
      jobs[index].state = .running
      let task = Task.detached(priority: .userInitiated) {
        try ArchiveReducer().reduce(job.input, settings: job.settings,
          skippedPaths: job.skippedPaths, expectedSnapshot: job.expectedSnapshot,
          nameEncoding: job.nameEncoding) { progress in
          Task { @MainActor in
            guard let index = self.jobs.firstIndex(where: { $0.id == job.id }),
              self.jobs[index].state == .running
            else { return }
            self.jobs[index].progress = progress
          }
        }
      }
      worker = task
      do {
        let result = try await task.value
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
          jobs[index].state = .completed
          jobs[index].result = result
          jobs[index].progress = ReductionProgress(message: "完了", fraction: 1)
        }
      } catch {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
          let cancelled = error is CancellationError
          jobs[index].state = cancelled ? .cancelled : .failed
          jobs[index].error = cancelled ? nil : error.localizedDescription
          jobs[index].imageError = error as? ImageProcessingError
          jobs[index].nameEncodingError = error as? NameEncodingError
          jobs[index].progress = ReductionProgress(message: cancelled ? "キャンセル済み" : "失敗")
        }
      }
      worker = nil
    }
    runner = nil
  }
}

struct DeletionRequest: Identifiable {
  let id = UUID()
  let targets: [UUID: DeletionTarget]

  var message: String {
    let originals = targets.values.filter { $0 == .original }.count
    let outputs = targets.count - originals
    return """
      元ファイル・フォルダを削除する行：\(originals)件
      変換後ZIPを削除する行：\(outputs)件

      対象のファイルと一覧の行を削除します。ファイルはゴミ箱に移動せず、元に戻せません。
      """
  }
}

struct ContentView: View {
  @ObservedObject var model: ReducerModel
  @State private var dropTargeted = false
  @State private var deletionRequest: DeletionRequest?
  @State private var deleteWithoutConfirmation = false
  @State private var showJPEGHelp = false

  var body: some View {
    let minimumReduction = model.minimumReduction
    let deletionTargets = model.deletionTargets(for: model.jobs)
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Image(systemName: "archivebox").font(.largeTitle).foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 4) {
          Text("画像アーカイブ容量削減").font(.title2.bold())
          Text("元ファイル・フォルダを残して、同じ場所に縮小版のZIPを保存します。")
            .foregroundStyle(.secondary)
        }
      }
      GroupBox {
        VStack(alignment: .leading, spacing: 12) {
          HStack {
            Text("長辺の上限")
            TextField("2000", text: $model.longEdgeText)
              .textFieldStyle(.roundedBorder).frame(width: 90)
              .accessibilityLabel("長辺の上限ピクセル")
            Text("px")
            Spacer()
            Text("出力：ZIP").foregroundStyle(.secondary)
          }
          HStack {
            Text("JPEG品質")
            Slider(value: $model.qualitySlider, in: 1...100, step: 1).accessibilityLabel("JPEG品質")
            TextField("85", text: $model.qualityText)
              .textFieldStyle(.roundedBorder).frame(width: 48)
              .accessibilityLabel("JPEG品質の数値")
            Text("/ 100").foregroundStyle(.secondary)
          }
          HStack(spacing: 6) {
            Toggle("画像を強制的にJPEGで保存する", isOn: $model.forceJPEG)
              .fixedSize()
            Button {
              showJPEGHelp.toggle()
            } label: {
              Image(systemName: "questionmark.circle")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.leading, 14)
                .onHover { hovering in
                  NSCursor.pointingHand.set()
                  if !hovering { NSCursor.arrow.set() }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("JPEG保存の対象外について")
            .popover(isPresented: $showJPEGHelp) {
              VStack(alignment: .leading, spacing: 8) {
                Text("JPEG保存の対象外").font(.headline)
                Text("アニメーション画像（GIF・PNG・WebPなど）や複数ページ画像は、JPEGに変換せず、そのまま収録します。長辺の上限を超えていても縮小しません。")
                Text("macOSの画像処理機能が読み込みに対応していない画像や、指定した形式で書き出せない画像も、そのまま収録します。対応形式はmacOSに依存します。")
              }
              .frame(width: 320, alignment: .leading)
              .padding()
            }
          }
          Toggle("ファイル名の文字コードを判別できないアイテムを無視する", isOn: $model.ignoreUndecodableNames)
          Text("無視したアイテムは出力ZIPに含まれません。")
            .font(.caption).foregroundStyle(.secondary)
          HStack {
            Text("プリセット")
            Button("容量優先 70") { model.qualityText = "70" }
            Button("標準 85") { model.qualityText = "85" }
            Button("画質優先 95") { model.qualityText = "95" }
          }
          Text(
            model.forceJPEG
              ? "上限以下の画像も設定品質でJPEG保存します。透過は白背景、JPEG以外の拡張子は.jpgになります。"
              : "元の画像形式を維持します。品質は縮小するJPEGにのみ適用し、上限以下は再保存しません。"
          )
          .font(.caption).foregroundStyle(.secondary)
          if model.settings == nil {
            Text("長辺：1〜100000px ／ JPEG品質：1〜100（整数）")
              .font(.caption).foregroundStyle(.red)
          }
        }.padding(8)
      }
      VStack(spacing: 8) {
        Image(systemName: "square.and.arrow.down").font(.title)
        Text("アーカイブまたはフォルダをここにドロップ").font(.headline)
        Text("ZIP・7z・RAR・TAR・LZH ／ 複数選択対応").font(.caption).foregroundStyle(.secondary)
        Button("ファイル・フォルダを選択…") { model.chooseArchives() }.disabled(model.settings == nil)
      }
      .frame(maxWidth: .infinity).padding(18)
      .background(dropTargeted ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.05))
      .overlay(
        RoundedRectangle(cornerRadius: 10).strokeBorder(
          dropTargeted ? Color.accentColor : Color.secondary.opacity(0.4),
          style: StrokeStyle(lineWidth: 2, dash: [6])))
      Text("フォルダ構造を維持します。JPEG保存時は画像の拡張子を変更します。アニメーション・複数ページ・処理非対応の画像は、そのまま収録します。")
        .font(.caption).foregroundStyle(.secondary)
      if let notice = model.notice {
        Text(notice).font(.callout).foregroundStyle(.red).textSelection(.enabled)
      }
      HStack {
        Text("処理一覧（\(model.jobs.count)件）").font(.headline)
        Spacer()
        if model.hasActiveJobs {
          ProgressView().controlSize(.small)
          Text("残り \(model.jobs.filter { $0.state.isActive }.count) / 全 \(model.jobs.count) 件").font(.caption)
        }
        if model.hasActiveJobs { Button("すべてキャンセル") { model.cancelAll() } }
        Button("完了分をクリア") { model.jobs.removeAll { !$0.state.isActive } }
          .disabled(!model.jobs.contains { !$0.state.isActive })
      }
      HStack {
        Button {
          requestDeletion(deletionTargets)
        } label: {
          DeletionLabel(title: "不要なファイルを一括削除", immediate: deleteWithoutConfirmation)
        }
        .buttonStyle(.plain).disabled(deletionTargets.isEmpty)
        Spacer()
        Text("元データ削除の最低削減率")
        TextField("10", text: $model.minimumReductionText)
          .textFieldStyle(.roundedBorder).frame(width: 42)
          .accessibilityLabel("元データ削除の最低削減率（パーセント）")
        Text("%").foregroundStyle(.secondary)
        Toggle(isOn: $deleteWithoutConfirmation) {
          Label("確認せずに削除", systemImage: "exclamationmark.triangle.fill")
        }.toggleStyle(.checkbox)
      }
      Toggle("LZHは削減率にかかわらず元ファイルを削除対象にする", isOn: $model.preferOriginalLZH)
        .toggleStyle(.checkbox)
      if minimumReduction == nil {
        Text("最低削減率は1〜100%の整数で指定してください。")
          .font(.caption).foregroundStyle(.red)
      }
      ScrollView {
        LazyVStack(spacing: 10) {
          ForEach(model.jobs) { job in
            JobView(
              job: job, canRetry: model.settings != nil && !job.originalDeleted,
              minimumReduction: minimumReduction, preferOriginalLZH: model.preferOriginalLZH, canDelete: deletionTargets[job.id] != nil,
              deleteWithoutConfirmation: deleteWithoutConfirmation,
              cancel: { model.cancel(job.id) }, retry: { model.retry(job) },
              canRetrySkippingImage: !model.jobs.contains { $0.input == job.input && $0.state.isActive },
              retrySkippingImage: { model.retrySkippingImage(job) },
              retryWithEncoding: { model.retryWithEncoding(job, encoding: $0) },
              deleteItem: {
                if let target = deletionTargets[job.id] {
                  requestDeletion([job.id: target])
                }
              })
          }
          if model.jobs.isEmpty {
            Text("追加すると自動で開始します。設定は追加した時点の値を使用します。")
              .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(24)
          }
        }
      }
    }
    .padding(24).frame(minWidth: 660, minHeight: 650)
    .alert(item: $deletionRequest) { request in
      Alert(
        title: Text("ファイルとリストアイテムを削除しますか？"), message: Text(request.message),
        primaryButton: .destructive(Text("完全に削除")) { model.deleteItems(request.targets) },
        secondaryButton: .cancel(Text("キャンセル")))
    }
    .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTargeted, perform: model.acceptDrop)
  }

  private func requestDeletion(_ targets: [UUID: DeletionTarget]) {
    if deleteWithoutConfirmation {
      model.deleteItems(targets)
    } else {
      deletionRequest = DeletionRequest(targets: targets)
    }
  }
}

struct DeletionLabel: View {
  let title: String
  let immediate: Bool
  var target: DeletionTarget? = nil

  var body: some View {
    let color: Color = immediate ? .red : .orange
    let shape = RoundedRectangle(cornerRadius: 5)
    HStack(spacing: 4) {
      if immediate { Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true) }
      if let target {
        Image(systemName: target == .original ? "doc.fill" : "doc.zipper")
          .accessibilityHidden(true)
      }
      Text(title + (immediate ? "" : "…"))
    }
    .font(.caption)
    .padding(.horizontal, 7).padding(.vertical, 4)
    .foregroundColor(color)
    .background(color.opacity(target == .output ? 0.06 : 0.13), in: shape)
    .overlay {
      if target == .original { shape.strokeBorder(color.opacity(0.65)) }
    }
  }
}

struct JobView: View {
  let job: ReductionJob
  let canRetry: Bool
  let minimumReduction: Int?
  let preferOriginalLZH: Bool
  let canDelete: Bool
  let deleteWithoutConfirmation: Bool
  let cancel: () -> Void
  let retry: () -> Void
  let canRetrySkippingImage: Bool
  let retrySkippingImage: () -> Void
  let retryWithEncoding: (NameEncoding) -> Void
  let deleteItem: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(job.input.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
        Spacer()
        if job.state == .queued || job.state == .running { Button("キャンセル", action: cancel) }
      }
      Text(
        "長辺 \(job.settings.longEdge)px ／ JPEG品質 \(job.settings.jpegQuality) ／ \(job.settings.forceJPEG ? "JPEGで保存" : "元の形式を維持")"
      )
      .font(.caption).foregroundStyle(.secondary)
      Text(job.progress.message).font(.callout).lineLimit(2)
      if job.state == .running {
        if let fraction = job.progress.fraction {
          ProgressView(value: fraction)
        } else {
          ProgressView().controlSize(.small)
        }
      }
      if let error = job.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
      if let failure = job.nameEncodingError, !job.originalDeleted {
        Menu("文字コードを選んで再処理") {
          ForEach(NameEncoding.allCases) { encoding in
            if let preview = failure.preview(encoding) {
              Button("\(encoding.label)：\(preview)") { retryWithEncoding(encoding) }
            }
          }
        }.disabled(!canRetrySkippingImage)
        Text("表示された名前を確認して選択してください。変換できない候補は表示しません。")
          .font(.caption).foregroundStyle(.secondary)
      }
      if job.imageError != nil && !job.originalDeleted {
        Button("この画像を変換せず再処理", action: retrySkippingImage)
          .disabled(!canRetrySkippingImage)
        Text("失敗した画像を元のまま収録し、同じ設定で再処理します。")
          .font(.caption).foregroundStyle(.secondary)
      }
      if let result = job.result {
        let target = result.deletionTarget(
          minimumReduction: minimumReduction, preferOriginalLZH: preferOriginalLZH)
        if job.originalDeleted { Text("元データを削除済み").font(.caption).foregroundStyle(.secondary) }
        Text(sizeDescription(result, target: target)).font(.callout)
        Text(
          "縮小 \(result.resized)枚 ／ JPEG保存 \(result.jpegSaved)枚 ／ 上限以下で維持 \(result.unchanged)枚 ／ 対象外のため維持 \(result.unsupported)枚"
        )
        .font(.caption).foregroundStyle(.secondary)
        if result.ignoredNames > 0 {
          Text("文字コードを判別できず除外したアイテム：\(result.ignoredNames)件")
            .font(.caption).foregroundStyle(.orange)
        }
        if !result.skippedPaths.isEmpty {
          Text("変換せず収録した画像：\(result.skippedPaths.count)件\n" + result.skippedPaths.joined(separator: "\n"))
            .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
        }
        HStack {
          Text(result.output.lastPathComponent).lineLimit(1).truncationMode(.middle).textSelection(
            .enabled)
          Spacer()
          if let target {
            Button(action: deleteItem) {
              DeletionLabel(title: "\(target.fileLabel)を削除",
                immediate: deleteWithoutConfirmation, target: target)
            }.buttonStyle(.plain).disabled(!canDelete)
          }
          Button("現在の設定で再削減", action: retry).disabled(!canRetry)
          Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([result.output]) }
        }
      }
    }
    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
  }

  private func sizeDescription(_ result: ReductionResult, target: DeletionTarget?) -> String {
    let before = ByteCountFormatter.string(fromByteCount: result.originalBytes, countStyle: .file)
    let after = ByteCountFormatter.string(fromByteCount: result.outputBytes, countStyle: .file)
    guard result.originalBytes > 0 else { return "\(before) → \(after)" }
    let change = Double(result.originalBytes - result.outputBytes) / Double(result.originalBytes) * 100
    let label = change >= 0 ? "削減" : "増加"
    let percent = String(format: "%.1f", abs(change))
    if let minimumReduction, target == .output, change > 0, Double(percent) == Double(minimumReduction) {
      return "\(before) → \(after)（削減率 \(minimumReduction)%未満）"
    }
    return "\(before) → \(after)（\(percent)%\(label)）"
  }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  weak var model: ReducerModel?
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let model, model.hasActiveJobs else { return .terminateNow }
    Task {
      await model.stop()
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }
}

#if !REDUCER_TESTING
  @main
  struct ImageArchiveReducerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = ReducerModel()
    var body: some Scene {
      WindowGroup("画像アーカイブ容量削減") {
        ContentView(model: model).onAppear { appDelegate.model = model }
      }
      .defaultSize(width: 760, height: 780)
      .commands { CommandGroup(replacing: .newItem) {} }
    }
  }
#endif
