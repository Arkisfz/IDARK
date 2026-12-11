import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import Compression

// MARK: - Errors

enum EditorError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

private func fail<T>(_ text: String) throws -> T { throw EditorError.message(text) }

// MARK: - CRC32

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

// MARK: - Little-endian helpers

extension Data {
    func u16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }
    func u32(at offset: Int) -> UInt32 {
        UInt32(self[offset]) | (UInt32(self[offset + 1]) << 8) |
        (UInt32(self[offset + 2]) << 16) | (UInt32(self[offset + 3]) << 24)
    }
    func u64(at offset: Int) -> UInt64 {
        UInt64(u32(at: offset)) | (UInt64(u32(at: offset + 4)) << 32)
    }
    mutating func appendU16(_ value: UInt16) {
        append(UInt8(value & 0xFF)); append(UInt8((value >> 8) & 0xFF))
    }
    mutating func appendU32(_ value: UInt32) {
        appendU16(UInt16(value & 0xFFFF)); appendU16(UInt16((value >> 16) & 0xFFFF))
    }
    mutating func appendU64(_ value: UInt64) {
        appendU32(UInt32(value & 0xFFFF_FFFF)); appendU32(UInt32((value >> 32) & 0xFFFF_FFFF))
    }
}

// MARK: - ZIP reading

struct ZipEntry {
    let name: String
    let method: UInt16
    let flags: UInt16
    let crc: UInt32
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let localHeaderOffset: UInt64
    let modTime: UInt16
    let modDate: UInt16
    let externalAttributes: UInt32
    var isDirectory: Bool { name.hasSuffix("/") }
}

final class ZipArchive {
    let url: URL
    let entries: [ZipEntry]
    private let handle: FileHandle
    private let fileSize: UInt64

    init(url: URL) throws {
        self.url = url
        self.handle = try FileHandle(forReadingFrom: url)
        let end = try handle.seekToEnd()
        self.fileSize = end
        guard end >= 22 else { throw EditorError.message("文件太小，不是有效的 IPA/ZIP。") }

        let tailCount = Int(min(end, 65_557))
        try handle.seek(toOffset: end - UInt64(tailCount))
        let tail = handle.readData(ofLength: tailCount)
        var eocdIndex: Int? = nil
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.u32(at: i) == 0x0605_4B50 {
                    let commentLength = Int(tail.u16(at: i + 20))
                    if i + 22 + commentLength == tail.count { eocdIndex = i; break }
                }
            }
        }
        guard let eocd = eocdIndex else { throw EditorError.message("找不到 ZIP 目录，文件可能已损坏。") }

        var entryCount = UInt64(tail.u16(at: eocd + 10))
        var centralSize = UInt64(tail.u32(at: eocd + 12))
        var centralOffset = UInt64(tail.u32(at: eocd + 16))

        // ZIP64 end-of-central-directory, when present.
        let eocdAbsolute = end - UInt64(tailCount) + UInt64(eocd)
        if eocdAbsolute >= 20 {
            try handle.seek(toOffset: eocdAbsolute - 20)
            let locator = handle.readData(ofLength: 20)
            if locator.count == 20 && locator.u32(at: 0) == 0x0706_4B50 {
                let zip64Offset = locator.u64(at: 8)
                try handle.seek(toOffset: zip64Offset)
                let record = handle.readData(ofLength: 56)
                guard record.count == 56, record.u32(at: 0) == 0x0606_4B50 else {
                    throw EditorError.message("ZIP64 目录损坏。")
                }
                entryCount = record.u64(at: 32)
                centralSize = record.u64(at: 40)
                centralOffset = record.u64(at: 48)
            }
        }

        guard entryCount <= 200_000 else { throw EditorError.message("ZIP 条目过多，已停止处理。") }
        guard centralOffset <= end, centralSize <= end - centralOffset else {
            throw EditorError.message("ZIP 中央目录超出文件范围。")
        }
        try handle.seek(toOffset: centralOffset)
        var remaining = centralSize
        var central = Data()
        while remaining > 0 {
            let chunk = handle.readData(ofLength: Int(min(remaining, 1_048_576)))
            if chunk.isEmpty { throw EditorError.message("读取 ZIP 中央目录失败。") }
            central.append(chunk)
            remaining -= UInt64(chunk.count)
        }

        var parsed: [ZipEntry] = []
        var pos = 0
        for _ in 0..<entryCount {
            guard pos + 46 <= central.count, central.u32(at: pos) == 0x0201_4B50 else {
                throw EditorError.message("ZIP 中央目录条目损坏。")
            }
            let flags = central.u16(at: pos + 8)
            let method = central.u16(at: pos + 10)
            let modTime = central.u16(at: pos + 12)
            let modDate = central.u16(at: pos + 14)
            let crc = central.u32(at: pos + 16)
            var compressed = UInt64(central.u32(at: pos + 20))
            var uncompressed = UInt64(central.u32(at: pos + 24))
            let nameLength = Int(central.u16(at: pos + 28))
            let extraLength = Int(central.u16(at: pos + 30))
            let commentLength = Int(central.u16(at: pos + 32))
            let external = central.u32(at: pos + 38)
            var localOffset = UInt64(central.u32(at: pos + 42))
            let nameStart = pos + 46
            let extraStart = nameStart + nameLength
            let next = extraStart + extraLength + commentLength
            guard next <= central.count else { throw EditorError.message("ZIP 条目长度损坏。") }
            let nameData = central.subdata(in: nameStart..<extraStart)
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw EditorError.message("ZIP 中有非 UTF-8 文件名，无法安全处理。")
            }
            try Self.validateName(name)

            // ZIP64 extra field (0x0001), values appear only for maxed fields.
            var extraPos = extraStart
            let extraEnd = extraStart + extraLength
            while extraPos + 4 <= extraEnd {
                let tag = central.u16(at: extraPos)
                let size = Int(central.u16(at: extraPos + 2))
                let valueStart = extraPos + 4
                guard valueStart + size <= extraEnd else { break }
                if tag == 0x0001 {
                    var p = valueStart
                    if uncompressed == 0xFFFF_FFFF {
                        guard p + 8 <= valueStart + size else { throw EditorError.message("ZIP64 条目损坏。") }
                        uncompressed = central.u64(at: p); p += 8
                    }
                    if compressed == 0xFFFF_FFFF {
                        guard p + 8 <= valueStart + size else { throw EditorError.message("ZIP64 条目损坏。") }
                        compressed = central.u64(at: p); p += 8
                    }
                    if localOffset == 0xFFFF_FFFF {
                        guard p + 8 <= valueStart + size else { throw EditorError.message("ZIP64 条目损坏。") }
                        localOffset = central.u64(at: p)
                    }
                }
                extraPos = valueStart + size
            }

            guard method == 0 || method == 8 else {
                throw EditorError.message("不支持的 ZIP 压缩方式（\(method)）：\(name)")
            }
            guard flags & 0x0001 == 0 else { throw EditorError.message("IPA 已加密，无法处理：\(name)") }
            parsed.append(ZipEntry(name: name, method: method, flags: flags, crc: crc,
                                   compressedSize: compressed, uncompressedSize: uncompressed,
                                   localHeaderOffset: localOffset, modTime: modTime, modDate: modDate,
                                   externalAttributes: external))
            pos = next
        }
        self.entries = parsed
    }

    deinit { try? handle.close() }

    static func validateName(_ name: String) throws {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\") else {
            throw EditorError.message("ZIP 中有不安全路径：\(name)")
        }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains("..") else { throw EditorError.message("ZIP 中有路径穿越条目：\(name)") }
    }

    func dataOffset(for entry: ZipEntry) throws -> UInt64 {
        guard entry.localHeaderOffset + 30 <= fileSize else { throw EditorError.message("ZIP 本地文件头超出范围。") }
        try handle.seek(toOffset: entry.localHeaderOffset)
        let header = handle.readData(ofLength: 30)
        guard header.count == 30, header.u32(at: 0) == 0x0403_4B50 else {
            throw EditorError.message("ZIP 本地文件头损坏：\(entry.name)")
        }
        let nameLength = UInt64(header.u16(at: 26))
        let extraLength = UInt64(header.u16(at: 28))
        let offset = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard offset <= fileSize, entry.compressedSize <= fileSize - offset else {
            throw EditorError.message("ZIP 条目数据超出文件范围：\(entry.name)")
        }
        return offset
    }

    func readSmall(_ entry: ZipEntry, limit: Int = 32 * 1024 * 1024) throws -> Data {
        guard entry.uncompressedSize <= UInt64(limit) else {
            throw EditorError.message("文件过大，无法在内存中修改：\(entry.name)")
        }
        guard entry.compressedSize <= UInt64(64 * 1024 * 1024) else {
            throw EditorError.message("压缩数据过大：\(entry.name)")
        }
        let offset = try dataOffset(for: entry)
        try handle.seek(toOffset: offset)
        var compressed = Data()
        var remaining = entry.compressedSize
        while remaining > 0 {
            let chunk = handle.readData(ofLength: Int(min(remaining, 1_048_576)))
            if chunk.isEmpty { throw EditorError.message("读取失败：\(entry.name)") }
            compressed.append(chunk)
            remaining -= UInt64(chunk.count)
        }
        if entry.method == 0 { return compressed }
        if entry.uncompressedSize == 0 { return Data() }
        guard !compressed.isEmpty else { throw EditorError.message("解压失败：\(entry.name)") }
        var output = Data(count: Int(entry.uncompressedSize))
        let decoded: Int = output.withUnsafeMutableBytes { dst in
            compressed.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self), dst.count,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self), src.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded == Int(entry.uncompressedSize) else {
            throw EditorError.message("解压失败：\(entry.name)")
        }
        return output
    }

    func copyCompressed(_ entry: ZipEntry, to writer: ZipWriter) throws {
        try writer.beginEntry(name: entry.name, method: entry.method, crc: entry.crc,
                              compressedSize: entry.compressedSize,
                              uncompressedSize: entry.uncompressedSize,
                              modTime: entry.modTime, modDate: entry.modDate,
                              externalAttributes: entry.externalAttributes)
        let offset = try dataOffset(for: entry)
        try handle.seek(toOffset: offset)
        var remaining = entry.compressedSize
        while remaining > 0 {
            let chunk = handle.readData(ofLength: Int(min(remaining, 262_144)))
            if chunk.isEmpty { throw EditorError.message("读取失败：\(entry.name)") }
            try writer.write(chunk)
            remaining -= UInt64(chunk.count)
        }
        writer.endEntry()
    }
}

// MARK: - ZIP writing

final class ZipWriter {
    private struct Central {
        let name: String; let method: UInt16; let crc: UInt32
        let compressedSize: UInt64; let uncompressedSize: UInt64
        let localOffset: UInt64; let modTime: UInt16; let modDate: UInt16
        let externalAttributes: UInt32; let versionNeeded: UInt16
    }
    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var centrals: [Central] = []

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 0)
    }

    private func dosDateTime() -> (UInt16, UInt16) {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = max(1980, min(2107, c.year ?? 1980))
        let date = UInt16(((year - 1980) << 9) | ((c.month ?? 1) << 5) | (c.day ?? 1))
        let time = UInt16(((c.hour ?? 0) << 11) | ((c.minute ?? 0) << 5) | ((c.second ?? 0) / 2))
        return (time, date)
    }

    func beginEntry(name: String, method: UInt16, crc: UInt32, compressedSize: UInt64,
                    uncompressedSize: UInt64, modTime: UInt16, modDate: UInt16,
                    externalAttributes: UInt32) throws {
        try ZipArchive.validateName(name)
        let nameData = Data(name.utf8)
        let needsZip64 = compressedSize >= 0xFFFF_FFFF || uncompressedSize >= 0xFFFF_FFFF || offset >= 0xFFFF_FFFF
        let version: UInt16 = needsZip64 ? 45 : 20
        var extra = Data()
        if uncompressedSize >= 0xFFFF_FFFF || compressedSize >= 0xFFFF_FFFF {
            var values = Data()
            if uncompressedSize >= 0xFFFF_FFFF { values.appendU64(uncompressedSize) }
            if compressedSize >= 0xFFFF_FFFF { values.appendU64(compressedSize) }
            extra.appendU16(0x0001); extra.appendU16(UInt16(values.count)); extra.append(values)
        }
        var header = Data()
        header.appendU32(0x0403_4B50)
        header.appendU16(version)
        header.appendU16(0x0800) // UTF-8 names
        header.appendU16(method)
        header.appendU16(modTime); header.appendU16(modDate)
        header.appendU32(crc)
        header.appendU32(compressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(compressedSize))
        header.appendU32(uncompressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(uncompressedSize))
        header.appendU16(UInt16(nameData.count))
        header.appendU16(UInt16(extra.count))
        header.append(nameData); header.append(extra)
        centrals.append(Central(name: name, method: method, crc: crc,
                                compressedSize: compressedSize, uncompressedSize: uncompressedSize,
                                localOffset: offset, modTime: modTime, modDate: modDate,
                                externalAttributes: externalAttributes, versionNeeded: version))
        try write(header)
    }

    func write(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
    }

    func endEntry() {}

    func writeDataEntry(name: String, data: Data, externalAttributes: UInt32 = 0o100644 << 16) throws {
        let (time, date) = dosDateTime()
        try beginEntry(name: name, method: 0, crc: CRC32.checksum(data),
                       compressedSize: UInt64(data.count), uncompressedSize: UInt64(data.count),
                       modTime: time, modDate: date, externalAttributes: externalAttributes)
        try write(data)
        endEntry()
    }

    func finish() throws {
        let centralOffset = offset
        for central in centrals {
            let nameData = Data(central.name.utf8)
            var extra = Data()
            var values = Data()
            if central.uncompressedSize >= 0xFFFF_FFFF { values.appendU64(central.uncompressedSize) }
            if central.compressedSize >= 0xFFFF_FFFF { values.appendU64(central.compressedSize) }
            if central.localOffset >= 0xFFFF_FFFF { values.appendU64(central.localOffset) }
            if !values.isEmpty {
                extra.appendU16(0x0001); extra.appendU16(UInt16(values.count)); extra.append(values)
            }
            var record = Data()
            record.appendU32(0x0201_4B50)
            record.appendU16(0x0314) // Unix creator, version 20
            record.appendU16(central.versionNeeded)
            record.appendU16(0x0800)
            record.appendU16(central.method)
            record.appendU16(central.modTime); record.appendU16(central.modDate)
            record.appendU32(central.crc)
            record.appendU32(central.compressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(central.compressedSize))
            record.appendU32(central.uncompressedSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(central.uncompressedSize))
            record.appendU16(UInt16(nameData.count))
            record.appendU16(UInt16(extra.count))
            record.appendU16(0) // comment
            record.appendU16(0) // disk start
            record.appendU16(0) // internal attributes
            record.appendU32(central.externalAttributes)
            record.appendU32(central.localOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(central.localOffset))
            record.append(nameData); record.append(extra)
            try write(record)
        }
        let centralSize = offset - centralOffset
        let count = UInt64(centrals.count)
        let needsZip64 = count >= 0xFFFF || centralSize >= 0xFFFF_FFFF || centralOffset >= 0xFFFF_FFFF
        if needsZip64 {
            let zip64Offset = offset
            var record = Data()
            record.appendU32(0x0606_4B50)
            record.appendU64(44)
            record.appendU16(0x032D); record.appendU16(45)
            record.appendU32(0); record.appendU32(0)
            record.appendU64(count); record.appendU64(count)
            record.appendU64(centralSize); record.appendU64(centralOffset)
            try write(record)
            var locator = Data()
            locator.appendU32(0x0706_4B50); locator.appendU32(0)
            locator.appendU64(zip64Offset); locator.appendU32(1)
            try write(locator)
        }
        var eocd = Data()
        eocd.appendU32(0x0605_4B50)
        eocd.appendU16(0); eocd.appendU16(0)
        eocd.appendU16(count >= 0xFFFF ? 0xFFFF : UInt16(count))
        eocd.appendU16(count >= 0xFFFF ? 0xFFFF : UInt16(count))
        eocd.appendU32(centralSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(centralSize))
        eocd.appendU32(centralOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(centralOffset))
        eocd.appendU16(0)
        try write(eocd)
        try handle.synchronize()
        try handle.close()
    }
}

// MARK: - IPA editing

struct IPAMetadata {
    let appPath: String
    let displayName: String
    let bundleID: String
    let hasAssetsCar: Bool
    let hasAlternateIcons: Bool
    let iconData: Data?
}

struct EditReport {
    let warnings: [String]
}

enum IPAEditor {
    private static func swiftValue(_ value: Any) -> Any {
        if let dict = value as? NSDictionary {
            var result: [String: Any] = [:]
            for (key, item) in dict {
                if let key = key as? String { result[key] = swiftValue(item) }
            }
            return result
        }
        if let array = value as? NSArray { return array.map { swiftValue($0) } }
        return value
    }

    private static func parsePlist(_ data: Data) throws -> [String: Any] {
        var format = PropertyListSerialization.PropertyListFormat.xml
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        guard let dict = swiftValue(object) as? [String: Any] else {
            throw EditorError.message("Info.plist 不是字典格式。")
        }
        return dict
    }

    private static func locateApp(in archive: ZipArchive) throws -> (appPath: String, info: ZipEntry, plist: [String: Any]) {
        let candidates = archive.entries.filter { entry in
            let parts = entry.name.split(separator: "/").map(String.init)
            return parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }
        guard let info = candidates.first else {
            throw EditorError.message("找不到 Payload/*.app/Info.plist，这可能不是标准 IPA。")
        }
        guard candidates.count == 1 else { throw EditorError.message("IPA 中有多个主应用，无法确定要修改哪一个。") }
        let appPath = String(info.name.dropLast("Info.plist".count))
        return (appPath, info, try parsePlist(archive.readSmall(info)))
    }

    private static func localizedEntries(in archive: ZipArchive, appPath: String) -> [ZipEntry] {
        archive.entries.filter { entry in
            guard entry.name.hasPrefix(appPath), entry.name.hasSuffix(".lproj/InfoPlist.strings") else { return false }
            let rest = String(entry.name.dropFirst(appPath.count))
            return rest.split(separator: "/").count == 2
        }
    }

    private static func stringsDictionary(_ data: Data) -> [String: Any]? {
        if let dict = try? parsePlist(data) { return dict }
        // Old-style .strings is also accepted by NSDictionary's plist parser on Apple platforms.
        if let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? NSDictionary {
            return swiftValue(dict) as? [String: Any]
        }
        return nil
    }


    private static func originalIconData(in archive: ZipArchive, appPath: String,
                                         plist: [String: Any]) -> Data? {
        var bases: [String] = []
        func addBases(from value: Any?) {
            if let files = value as? [String] { bases.append(contentsOf: files) }
            if let name = value as? String { bases.append(name) }
        }
        for key in ["CFBundleIcons", "CFBundleIcons~ipad"] {
            let icons = plist[key] as? [String: Any]
            let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
            addBases(from: primary?["CFBundleIconFiles"])
            addBases(from: primary?["CFBundleIconName"])
        }
        addBases(from: plist["CFBundleIconFiles"])
        addBases(from: plist["CFBundleIconName"])

        let candidates = archive.entries.filter { entry in
            guard entry.name.hasPrefix(appPath) else { return false }
            let filename = String(entry.name.dropFirst(appPath.count))
            guard !filename.contains("/"), filename.lowercased().hasSuffix(".png") else { return false }
            let lower = filename.lowercased()
            return bases.contains { !$0.isEmpty && lower.hasPrefix($0.lowercased()) }
                || lower.contains("appicon") || lower.contains("icon")
        }.sorted { $0.uncompressedSize > $1.uncompressedSize }

        var best: (score: CGFloat, data: Data)?
        for entry in candidates.prefix(12) {
            guard let data = try? archive.readSmall(entry, limit: 16 * 1024 * 1024),
                  let image = UIImage(data: data) else { continue }
            let score = min(image.size.width * image.scale, image.size.height * image.scale)
            if best == nil || score > best!.score {
                best = (score, data)
            }
        }
        return best?.data
    }

    static func inspect(url: URL) throws -> IPAMetadata {
        let archive = try ZipArchive(url: url)
        let located = try locateApp(in: archive)
        var name = (located.plist["CFBundleDisplayName"] as? String)
            ?? (located.plist["CFBundleName"] as? String) ?? "未命名应用"
        for entry in localizedEntries(in: archive, appPath: located.appPath).sorted(by: { $0.name < $1.name }) {
            if let data = try? archive.readSmall(entry, limit: 4 * 1024 * 1024),
               let dict = stringsDictionary(data),
               let localized = dict["CFBundleDisplayName"] as? String, !localized.isEmpty {
                name = localized
                break
            }
        }
        let icons = located.plist["CFBundleIcons"] as? [String: Any]
        return IPAMetadata(
            appPath: located.appPath,
            displayName: name,
            bundleID: located.plist["CFBundleIdentifier"] as? String ?? "未知 Bundle ID",
            hasAssetsCar: archive.entries.contains { $0.name == located.appPath + "Assets.car" },
            hasAlternateIcons: icons?["CFBundleAlternateIcons"] != nil,
            iconData: originalIconData(in: archive, appPath: located.appPath, plist: located.plist))
    }

    private static func modifiedStrings(_ data: Data, newName: String) throws -> Data? {
        if var dict = stringsDictionary(data) {
            var changed = false
            for key in ["CFBundleDisplayName", "CFBundleName"] where dict[key] != nil {
                dict[key] = newName; changed = true
            }
            guard changed else { return nil }
            return try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        }
        // Text fallback for old-style strings files.
        let encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .utf16BigEndian, .utf16]
        for encoding in encodings {
            guard let text = String(data: data, encoding: encoding),
                  text.contains("CFBundleDisplayName") || text.contains("CFBundleName") else { continue }
            let escaped = newName
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            var result = text
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                let pattern = "(\"\(key)\"|\(key))\\s*=\\s*\"(?:\\\\.|[^\"\\\\])*\"\\s*;"
                let regex = try NSRegularExpression(pattern: pattern)
                result = regex.stringByReplacingMatches(
                    in: result, range: NSRange(result.startIndex..., in: result),
                    withTemplate: NSRegularExpression.escapedTemplate(for: "\"\(key)\" = \"\(escaped)\";"))
            }
            if result != text { return result.data(using: encoding) }
            throw EditorError.message("本地化名称文件无法可靠修改，已停止导出，避免假装成功。")
        }
        return nil
    }

    private static func pngData(from image: UIImage, pixels: Int) throws -> Data {
        let size = CGSize(width: pixels, height: pixels)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let source = image.size
            guard source.width > 0, source.height > 0 else { return }
            let scale = max(size.width / source.width, size.height / source.height)
            let drawn = CGSize(width: source.width * scale, height: source.height * scale)
            image.draw(in: CGRect(x: (size.width - drawn.width) / 2,
                                  y: (size.height - drawn.height) / 2,
                                  width: drawn.width, height: drawn.height))
        }
        guard let data = rendered.pngData() else { throw EditorError.message("生成图标 PNG 失败。") }
        return data
    }

    private static func pngDimensions(_ data: Data) -> (Int, Int)? {
        guard data.count >= 24,
              data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 else { return nil }
        let width = Int(data.u32(at: 16).bigEndian)
        let height = Int(data.u32(at: 20).bigEndian)
        guard width > 0, height > 0, width <= 4096, height <= 4096 else { return nil }
        return (width, height)
    }

    static func modify(input: URL, output: URL, newName: String, icon: UIImage?) throws -> EditReport {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EditorError.message("应用名称不能为空。") }
        guard trimmed.count <= 100 else { throw EditorError.message("应用名称太长。") }

        let archive = try ZipArchive(url: input)
        let located = try locateApp(in: archive)
        var plist = located.plist
        var warnings: [String] = []
        var replacements: [String: Data] = [:]
        var additions: [(String, Data)] = []

        plist["CFBundleDisplayName"] = trimmed
        // CFBundleName is an internal short name; only mirror it when it was absent,
        // while localized overrides below are synchronized so they cannot win.
        if plist["CFBundleName"] == nil { plist["CFBundleName"] = trimmed }

        for entry in localizedEntries(in: archive, appPath: located.appPath) {
            let data = try archive.readSmall(entry, limit: 4 * 1024 * 1024)
            if let changed = try modifiedStrings(data, newName: trimmed) {
                replacements[entry.name] = changed
            }
        }

        if let icon {
            let iconFiles: [(String, Int)] = [
                ("ZoeCustomIcon20x20@2x.png", 40), ("ZoeCustomIcon20x20@3x.png", 60),
                ("ZoeCustomIcon29x29@2x.png", 58), ("ZoeCustomIcon29x29@3x.png", 87),
                ("ZoeCustomIcon40x40@2x.png", 80), ("ZoeCustomIcon40x40@3x.png", 120),
                ("ZoeCustomIcon60x60@2x.png", 120), ("ZoeCustomIcon60x60@3x.png", 180),
                ("ZoeCustomIcon76x76@2x~ipad.png", 152),
                ("ZoeCustomIcon83.5x83.5@2x~ipad.png", 167),
                ("ZoeCustomIcon1024x1024@1x.png", 1024)
            ]
            for (filename, pixels) in iconFiles {
                additions.append((located.appPath + filename, try pngData(from: icon, pixels: pixels)))
            }

            let phoneBases = ["ZoeCustomIcon20x20", "ZoeCustomIcon29x29", "ZoeCustomIcon40x40", "ZoeCustomIcon60x60"]
            let padBases = ["ZoeCustomIcon76x76", "ZoeCustomIcon83.5x83.5"]
            let oldIcons = plist["CFBundleIcons"] as? [String: Any]
            if oldIcons?["CFBundleAlternateIcons"] != nil {
                warnings.append("原包带备用图标定义，已移除备用图标定义以便新图标生效；应用内切换图标功能可能受影响。")
            }
            plist["CFBundleIcons"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": phoneBases]]
            plist["CFBundleIcons~ipad"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": padBases]]
            plist["CFBundleIconFiles"] = phoneBases
            plist.removeValue(forKey: "CFBundleIconName")

            if archive.entries.contains(where: { $0.name == located.appPath + "Assets.car" }) {
                warnings.append("原图标在 Assets.car 中；已取消 CFBundleIconName 并改用独立 PNG 覆盖。若应用运行时主动切换备用图标，仍可能恢复旧图标。")
            }

            // Also overwrite existing loose icon PNGs at the app root, preserving their pixel size.
            for entry in archive.entries {
                guard entry.name.hasPrefix(located.appPath), !entry.isDirectory else { continue }
                let rest = String(entry.name.dropFirst(located.appPath.count))
                guard !rest.contains("/"), rest.lowercased().hasSuffix(".png"),
                      rest.lowercased().contains("icon"),
                      !rest.hasPrefix("ZoeCustomIcon") else { continue }
                if let data = try? archive.readSmall(entry, limit: 16 * 1024 * 1024),
                   let (width, height) = pngDimensions(data), width == height {
                    replacements[entry.name] = try pngData(from: icon, pixels: width)
                }
            }
        }

        replacements[located.info.name] = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .binary, options: 0)

        let additionNames = Set(additions.map { $0.0 })
        let writer = try ZipWriter(url: output)
        var removedSignature = false
        for entry in archive.entries {
            if additionNames.contains(entry.name) { continue }
            // The old signature/provisioning profile no longer matches the modified bundle.
            if entry.name.hasPrefix(located.appPath + "_CodeSignature/") ||
               entry.name == located.appPath + "embedded.mobileprovision" {
                removedSignature = true
                continue
            }
            if let data = replacements[entry.name] {
                try writer.writeDataEntry(name: entry.name, data: data,
                                          externalAttributes: entry.externalAttributes)
            } else {
                try archive.copyCompressed(entry, to: writer)
            }
        }
        for (name, data) in additions {
            try writer.writeDataEntry(name: name, data: data)
        }
        try writer.finish()
        if removedSignature {
            warnings.append("已移除失效的旧签名和描述文件；导出包需要重新签名后才能安装。")
        }
        return EditReport(warnings: warnings)
    }
}

// MARK: - UI

@main
struct IPAIconNameEditorApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct PhotoPicker: UIViewControllerRepresentable {
    let onPick: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (UIImage?) -> Void

        init(onPick: @escaping (UIImage?) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else {
                onPick(nil)
                return
            }
            provider.loadObject(ofClass: UIImage.self) { [onPick] object, _ in
                DispatchQueue.main.async {
                    onPick(object as? UIImage)
                }
            }
        }
    }
}




struct ExportDocumentPicker: UIViewControllerRepresentable {
    let url: URL
    let onFinish: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: (Bool) -> Void

        init(onFinish: @escaping (Bool) -> Void) {
            self.onFinish = onFinish
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish(!urls.isEmpty)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish(false)
        }
    }
}

struct IconDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.png, .jpeg, .heic, .heif, .gif, .bmp, .tiff, .webP],
            asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void

        init(onPick: @escaping (URL?) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onPick(nil)
        }
    }
}

struct CropImageItem: Identifiable {
    let id = UUID()
    let image: UIImage
}

extension UIImage {
    func normalizedOrientation() -> UIImage {
        guard imageOrientation != .up else { return self }
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

struct IconCropView: View {
    let image: UIImage
    let onCancel: () -> Void
    let onConfirm: (UIImage) -> Void

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var lastOffset = CGSize.zero

    init(image: UIImage, onCancel: @escaping () -> Void, onConfirm: @escaping (UIImage) -> Void) {
        self.image = image.normalizedOrientation()
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    private func baseScale(side: CGFloat) -> CGFloat {
        max(side / image.size.width, side / image.size.height)
    }

    private func clampedOffset(_ value: CGSize, side: CGFloat) -> CGSize {
        let displayedWidth = image.size.width * baseScale(side: side) * scale
        let displayedHeight = image.size.height * baseScale(side: side) * scale
        let maxX = max(0, (displayedWidth - side) / 2)
        let maxY = max(0, (displayedHeight - side) / 2)
        return CGSize(width: min(max(value.width, -maxX), maxX),
                      height: min(max(value.height, -maxY), maxY))
    }

    private func croppedImage(side: CGFloat) -> UIImage {
        let outputSide: CGFloat = 1024
        let factor = outputSide / side
        let totalScale = baseScale(side: side) * scale * factor
        let drawSize = CGSize(width: image.size.width * totalScale,
                              height: image.size.height * totalScale)
        let origin = CGPoint(x: (outputSide - drawSize.width) / 2 + offset.width * factor,
                             y: (outputSide - drawSize.height) / 2 + offset.height * factor)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: outputSide, height: outputSide))
        return renderer.image { _ in
            image.draw(in: CGRect(origin: origin, size: drawSize))
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let side = max(240, min(geometry.size.width - 24, geometry.size.height - 210))
            let cropRect = CGRect(x: (geometry.size.width - side) / 2,
                                  y: (geometry.size.height - side) / 2,
                                  width: side, height: side)
            let displayedWidth = image.size.width * baseScale(side: side) * scale
            let displayedHeight = image.size.height * baseScale(side: side) * scale

            ZStack {
                Color.black.ignoresSafeArea()

                Image(uiImage: image)
                    .resizable()
                    .frame(width: displayedWidth, height: displayedHeight)
                    .position(x: geometry.size.width / 2 + offset.width,
                              y: geometry.size.height / 2 + offset.height)

                Path { path in
                    path.addRect(CGRect(origin: .zero, size: geometry.size))
                    path.addRect(cropRect)
                }
                .fill(Color.black.opacity(0.58), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)

                Rectangle()
                    .stroke(Color.white, lineWidth: 1)
                    .frame(width: side, height: side)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    .allowsHitTesting(false)

                VStack {
                    Text("调整图标")
                        .font(.headline)
                        .foregroundColor(.white)
                        .padding(.top, 18)
                    Text("双指缩放，拖动选择区域")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.75))
                        .padding(.top, 4)
                    Spacer()
                    HStack {
                        Button("取消") { onCancel() }
                            .foregroundColor(.white)
                        Spacer()
                        Button("选取") { onConfirm(croppedImage(side: side)) }
                            .foregroundColor(.white)
                            .font(.headline)
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 24)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                SimultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            offset = clampedOffset(
                                CGSize(width: lastOffset.width + value.translation.width,
                                       height: lastOffset.height + value.translation.height),
                                side: side)
                        }
                        .onEnded { _ in lastOffset = offset },
                    MagnificationGesture()
                        .onChanged { value in
                            scale = min(max(lastScale * value, 1), 5)
                            offset = clampedOffset(offset, side: side)
                        }
                        .onEnded { _ in
                            lastScale = scale
                            lastOffset = offset
                        }
                )
            )
        }
        .background(Color.black.ignoresSafeArea())
    }
}

@MainActor
final class EditorViewModel: ObservableObject {
    @Published var importedURL: URL?
    @Published var importedName = ""
    @Published var metadata: IPAMetadata?
    @Published var newName = ""
    @Published var icon: UIImage?
    @Published var originalIcon: UIImage?
    @Published var packageIcon: UIImage?
    @Published var exportedURL: URL?
    @Published var warnings: [String] = []
    @Published var status = "先导入一个 IPA。"
    @Published var isWorking = false
    @Published var errorMessage: String?

    private func documentsDirectory() throws -> URL {
        try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
    }

    func importIPA(_ source: URL) {
        isWorking = true; errorMessage = nil; exportedURL = nil; warnings = []; packageIcon = nil
        status = "正在导入并读取 IPA…"
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { () throws -> (URL, IPAMetadata) in
                    let scoped = source.startAccessingSecurityScopedResource()
                    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                    let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true)
                    let folder = docs.appendingPathComponent("Imported", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let destination = folder.appendingPathComponent("source.ipa")
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.copyItem(at: source, to: destination)
                    return (destination, try IPAEditor.inspect(url: destination))
                }.value
                importedURL = result.0
                importedName = source.lastPathComponent
                metadata = result.1
                packageIcon = result.1.iconData.flatMap { UIImage(data: $0) }
                newName = result.1.displayName
                status = "已读取：\(result.1.displayName)"
            } catch {
                errorMessage = error.localizedDescription
                status = "导入失败。"
            }
            isWorking = false
        }
    }

    func loadIcon(_ source: URL) -> UIImage? {
        do {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let data = try Data(contentsOf: source)
            guard let image = UIImage(data: data) else {
                errorMessage = "这张图片无法读取，请换 PNG 或 JPG。"
                return nil
            }
            return image
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func setIcon(_ image: UIImage, original: UIImage) {
        icon = image
        originalIcon = original
        exportedURL = nil
        errorMessage = nil
        status = "已选择新图标。"
    }

    func clearIcon() {
        icon = nil
        originalIcon = nil
        exportedURL = nil
        status = "已还原原图标。"
    }

    func exportIPA(completion: @escaping (URL) -> Void) {
        guard let input = importedURL else { return }
        let name = newName
        let selectedIcon = icon
        isWorking = true; errorMessage = nil; warnings = []
        status = "正在生成修改后的 IPA…"
        Task {
            do {
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("IPAIconNameEditorExports", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let safeName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
                    .joined(separator: "-")
                let output = folder.appendingPathComponent("\(safeName.isEmpty ? "Modified" : safeName)-modified.ipa")
                let report = try await Task.detached(priority: .userInitiated) {
                    try IPAEditor.modify(input: input, output: output, newName: name, icon: selectedIcon)
                }.value
                exportedURL = output
                warnings = report.warnings
                completion(output)
                status = "已生成，请选择保存到文件的位置。"
            } catch {
                errorMessage = error.localizedDescription
                status = "导出失败。"
            }
            isWorking = false
        }
    }

    func finishExport(saved: Bool) {
        status = saved ? "已保存到你选择的位置。" : "已取消保存，生成的文件还在，可重新导出或分享。"
    }
}


enum ActiveSheet: Identifiable {
    case photo
    case iconFile
    case crop(CropImageItem)
    case export(ShareItem)
    case share(ShareItem)

    var id: String {
        switch self {
        case .photo: return "photo"
        case .iconFile: return "iconFile"
        case .crop(let item): return "crop-\(item.id.uuidString)"
        case .export(let item): return "export-\(item.id.uuidString)"
        case .share(let item): return "share-\(item.id.uuidString)"
        }
    }
}

struct ContentView: View {
    @StateObject private var model = EditorViewModel()
    @State private var showingIPAImporter = false
    @State private var activeSheet: ActiveSheet?

    private var ipaTypes: [UTType] {
        var types: [UTType] = [.zip, .data]
        if let ipa = UTType(filenameExtension: "ipa") { types.insert(ipa, at: 0) }
        return types
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("1. 导入 IPA")) {
                    Button(model.importedURL == nil ? "选择 IPA 文件" : "重新选择 IPA") {
                        showingIPAImporter = true
                    }
                    if !model.importedName.isEmpty {
                        Text(model.importedName).font(.footnote).foregroundColor(.secondary)
                    }
                    if let metadata = model.metadata {
                        LabeledRow(title: "当前名称", value: metadata.displayName)
                        LabeledRow(title: "Bundle ID", value: metadata.bundleID)
                        if metadata.hasAssetsCar {
                            Text("原图标可能在 Assets.car 中，导出时会改用独立 PNG 覆盖。")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }

                Section(header: Text("2. 修改名称和图标")) {
                    TextField("新的应用显示名称", text: $model.newName)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    HStack(spacing: 12) {
                        if let icon = model.icon ?? model.packageIcon {
                            Image(uiImage: icon)
                                .resizable().scaledToFill()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        } else {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(Color.secondary.opacity(0.15))
                                .frame(width: 56, height: 56)
                                .overlay(Text(model.metadata == nil ? "图标" : "无预览").font(.caption).foregroundColor(.secondary))
                        }
                        Text("选图后可双指缩放、拖动裁剪。")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button {
                            activeSheet = .photo
                        } label: {
                            Text(model.icon == nil ? "从相册选择" : "从相册更换")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                        Button {
                            activeSheet = .iconFile
                        } label: {
                            Text("从文件选择")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                    }
                    if model.originalIcon != nil || model.icon != nil {
                        HStack(spacing: 12) {
                            if let originalIcon = model.originalIcon {
                                Button {
                                    activeSheet = .crop(CropImageItem(image: originalIcon))
                                } label: {
                                    Text("调整裁剪")
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.bordered)
                            }
                            if model.icon != nil {
                                Button(role: .destructive) {
                                    model.clearIcon()
                                } label: {
                                    Text("还原图标")
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }

                Section(header: Text("3. 导出")) {
                    Button("导出并选择保存位置") {
                        model.exportIPA { url in activeSheet = .export(ShareItem(url: url)) }
                    }
                        .disabled(model.importedURL == nil || model.isWorking ||
                                  model.newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if model.isWorking { ProgressView() }
                    Text(model.status).font(.footnote).foregroundColor(.secondary)
                    if let exported = model.exportedURL {
                        Text(exported.lastPathComponent).font(.footnote)
                        Button("重新选择保存位置") { activeSheet = .export(ShareItem(url: exported)) }
                        Button("分享导出文件") { activeSheet = .share(ShareItem(url: exported)) }
                    }
                    ForEach(model.warnings, id: \.self) { warning in
                        Text(warning).font(.footnote).foregroundColor(.orange)
                    }
                    Text("导出的是待重新签名的 IPA，不会改 Bundle ID。请用 Gnoix 等工具重新签名后再安装。")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
            .navigationTitle("IPA 图标名称")
            .fileImporter(isPresented: $showingIPAImporter, allowedContentTypes: ipaTypes,
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { model.importIPA(url) }
                case .failure(let error):
                    model.errorMessage = error.localizedDescription
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .photo:
                    PhotoPicker { image in
                        activeSheet = nil
                        if let image {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                activeSheet = .crop(CropImageItem(image: image))
                            }
                        }
                    }
                case .iconFile:
                    IconDocumentPicker { url in
                        activeSheet = nil
                        if let url, let image = model.loadIcon(url) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                activeSheet = .crop(CropImageItem(image: image))
                            }
                        }
                    }
                case .crop(let item):
                    IconCropView(image: item.image, onCancel: {
                        activeSheet = nil
                    }, onConfirm: { cropped in
                        model.setIcon(cropped, original: item.image)
                        activeSheet = nil
                    })
                case .export(let item):
                    ExportDocumentPicker(url: item.url) { saved in
                        activeSheet = nil
                        model.finishExport(saved: saved)
                    }
                case .share(let item):
                    ShareSheet(url: item.url)
                }
            }
            .alert("出错了", isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } })) {
                Button("好", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
        .navigationViewStyle(.stack)
    }
}

struct LabeledRow: View {
    let title: String
    let value: String
    var body: some View {
        HStack(alignment: .top) {
            Text(title).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.footnote)
    }
}
