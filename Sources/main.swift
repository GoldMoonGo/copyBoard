import Cocoa
import Carbon
import Vision
import Dispatch

// MARK: - 数据模型

struct ClipItem: Codable, Identifiable {
    let id: UUID
    var kind: String          // "text" | "image"
    var text: String?
    var imageFile: String?    // 图片文件名（位于 images 目录）
    var width: Int
    var height: Int
    var appName: String
    var timestamp: Date
    var space: String         // 所属空间
    var pinned: Bool          // 是否置顶
    var ocrText: String?      // 图片识别出的文字（Pasty 式 OCR）

    var isImage: Bool { kind == "image" }

    var preview: String {
        if let o = ocrText, !o.isEmpty, text == nil {
            let trimmed = o.replacingOccurrences(of: "\n", with: " ")
            return "[图片文字] " + (trimmed.count > 50 ? String(trimmed.prefix(50)) + "…" : trimmed)
        }
        if let t = text {
            let trimmed = t.replacingOccurrences(of: "\n", with: " ")
            if trimmed.count > 60 { return String(trimmed.prefix(60)) + "…" }
            return trimmed
        }
        return "[图片]"
    }

    var searchable: String {
        if isImage { return (ocrText ?? "") + " " + appName }
        return (text ?? "") + " " + appName
    }

    var metaText: String {
        if isImage {
            return "图片 \(width)×\(height) · \(appName) · \(timeLabel)" + (pinned ? " · 置顶" : "")
        }
        return (pinned ? "★ " : "") + "\(appName) · \(timeLabel)"
    }

    var timeLabel: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: timestamp)
    }

    init(id: UUID = UUID(), kind: String, text: String?, imageFile: String?,
         width: Int, height: Int, appName: String, timestamp: Date = Date(),
         space: String = "默认", pinned: Bool = false, ocrText: String? = nil) {
        self.id = id; self.kind = kind; self.text = text
        self.imageFile = imageFile; self.width = width; self.height = height
        self.appName = appName; self.timestamp = timestamp
        self.space = space; self.pinned = pinned; self.ocrText = ocrText
    }

    // 兼容旧版（仅含基础字段）的历史记录
    private enum CodingKeys: String, CodingKey {
        case id, kind, text, imageFile, width, height, appName, timestamp, space, pinned, ocrText
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        appName = try c.decode(String.self, forKey: .appName)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "text"
        text = try? c.decode(String.self, forKey: .text)
        imageFile = try? c.decode(String.self, forKey: .imageFile)
        width = (try? c.decode(Int.self, forKey: .width)) ?? 0
        height = (try? c.decode(Int.self, forKey: .height)) ?? 0
        space = (try? c.decode(String.self, forKey: .space)) ?? "默认"
        pinned = (try? c.decode(Bool.self, forKey: .pinned)) ?? false
        ocrText = try? c.decode(String.self, forKey: .ocrText)
    }
}

fileprivate func pngData(from img: NSImage) -> Data? {
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { return nil }
    return png
}

// 图片 OCR：识别出其中的文字（Pasty 式“从图片取文字”）
fileprivate func ocrText(from image: NSImage) -> String? {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLanguages = ["zh-Hans", "en"]
    request.usesLanguageCorrection = true
    let handler = VNImageRequestHandler(cgImage: cg, options: [:])
    try? handler.perform([request])
    guard let obs = request.results else { return nil }
    let text = obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    return text.isEmpty ? nil : text
}

extension Notification.Name {
    static let clipAdded = Notification.Name("CopyBoard.clipAdded")
    static let spaceChanged = Notification.Name("CopyBoard.spaceChanged")
    static let bgColorChanged = Notification.Name("CopyBoard.bgColorChanged")
}

// MARK: - NSColor hex 互转

extension NSColor {
    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt64(s, radix: 16) else { return nil }
        self.init(
            red:   CGFloat((v >> 16) & 0xFF) / 255.0,
            green: CGFloat((v >>  8) & 0xFF) / 255.0,
            blue:  CGFloat( v        & 0xFF) / 255.0,
            alpha: 1.0
        )
    }

    var hexString: String {
        guard let rgb = usingColorSpace(.sRGB) else { return "#000000" }
        let r = Int(round(rgb.redComponent   * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent  * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

// MARK: - 设置（含快捷键、黑名单、空间）

struct HotkeyConfig: Codable {
    var keyCode: Int      // Carbon 虚拟键码
    var modifiers: Int    // Carbon 修饰键掩码
}

struct Settings: Codable {
    var hotkey: HotkeyConfig
    var screenshotHotkey: HotkeyConfig
    var blacklistApps: [String]
    var spaces: [String]
    var currentSpace: String
    var bgColorHex: String  // 背景色，hex 格式如 "#FFFFFF"
}

final class SettingsStore {
    static let shared = SettingsStore()
    static let allSpaces = "全部"
    static let defaultBgHex = "#F9F6F1"

    private let fileURL: URL
    var hotkey: HotkeyConfig
    var screenshotHotkey: HotkeyConfig
    var blacklistApps: [String]
    var spaces: [String]
    var currentSpace: String
    var bgColorHex: String

    var bgColor: NSColor {
        NSColor(hex: bgColorHex) ?? NSColor.windowBackgroundColor
    }

    static let `default` = HotkeyConfig(
        keyCode: Int(kVK_ANSI_V),
        modifiers: Int(controlKey | cmdKey)   // Ctrl + Cmd + V
    )

    static let screenshotDefault = HotkeyConfig(
        keyCode: Int(kVK_ANSI_S),
        modifiers: Int(controlKey | shiftKey)  // Ctrl + Shift + S
    )

    init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CopyBoard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("settings.json")

        if let data = try? Data(contentsOf: fileURL),
           let s = try? JSONDecoder().decode(Settings.self, from: data) {
            hotkey = s.hotkey
            screenshotHotkey = s.screenshotHotkey
            blacklistApps = s.blacklistApps
            spaces = s.spaces.isEmpty ? ["默认"] : s.spaces
            currentSpace = s.currentSpace.isEmpty ? SettingsStore.allSpaces : s.currentSpace
            bgColorHex = s.bgColorHex.isEmpty ? SettingsStore.defaultBgHex : s.bgColorHex
            if !spaces.contains(currentSpace) && currentSpace != SettingsStore.allSpaces {
                currentSpace = SettingsStore.allSpaces
            }
        } else {
            hotkey = SettingsStore.default
            screenshotHotkey = SettingsStore.screenshotDefault
            blacklistApps = []
            spaces = ["默认"]
            currentSpace = SettingsStore.allSpaces
            bgColorHex = SettingsStore.defaultBgHex
        }
    }

    func save() {
        let s = Settings(hotkey: hotkey, screenshotHotkey: screenshotHotkey,
                         blacklistApps: blacklistApps,
                         spaces: spaces, currentSpace: currentSpace,
                         bgColorHex: bgColorHex)
        if let data = try? JSONEncoder().encode(s) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func addSpace(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !spaces.contains(trimmed) else { return }
        spaces.append(trimmed)
        currentSpace = trimmed
        save()
        NotificationCenter.default.post(name: .spaceChanged, object: nil)
    }

    func removeSpace(_ name: String) {
        guard spaces.count > 1, let idx = spaces.firstIndex(of: name) else { return }
        spaces.remove(at: idx)
        if currentSpace == name { currentSpace = spaces[0] }
        save()
        NotificationCenter.default.post(name: .spaceChanged, object: nil)
    }

    func setCurrentSpace(_ name: String) {
        guard spaces.contains(name) || name == SettingsStore.allSpaces else { return }
        currentSpace = name
        save()
        NotificationCenter.default.post(name: .spaceChanged, object: nil)
    }

    func isBlacklisted(_ bundleID: String?) -> Bool {
        guard let bid = bundleID?.lowercased() else { return false }
        return blacklistApps.contains { $0.lowercased() == bid }
    }
}

// MARK: - 快捷键工具

fileprivate func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
    var m: UInt32 = 0
    if flags.contains(.command)  { m |= UInt32(cmdKey) }
    if flags.contains(.control)  { m |= UInt32(controlKey) }
    if flags.contains(.option)   { m |= UInt32(optionKey) }
    if flags.contains(.shift)    { m |= UInt32(shiftKey) }
    return m
}

fileprivate let keyNames: [Int: String] = [
    // 字母
    0x00:"A",0x01:"S",0x02:"D",0x03:"F",0x04:"H",0x05:"G",0x06:"Z",0x07:"X",0x08:"C",0x09:"V",
    0x0A:"B",0x0B:"Q",0x0C:"W",0x0D:"E",0x0E:"R",0x0F:"Y",0x10:"T",
    // 数字行
    0x12:"1",0x13:"2",0x14:"3",0x15:"4",0x16:"5",0x17:"6",0x18:"7",0x19:"8",0x1A:"9",0x1B:"0",
    // 符号
    0x1C:"-",0x1D:"=",0x1E:"[",0x1F:"]",0x2A:"\\",0x27:"'",0x29:";",
    0x2B:",",0x2E:".",0x2C:"/",0x32:"`",
    // 小键盘
    0x41:".",0x43:"*",0x45:"+",0x4B:"/",0x4C:"⌅",0x4E:"-",0x51:"=",
    0x52:"0",0x53:"1",0x54:"2",0x55:"3",0x56:"4",0x57:"5",0x58:"6",0x59:"7",0x5A:"8",0x5B:"9",
    // 功能/导航
    0x24:"↩",0x30:"Tab",0x31:"Space",0x33:"⌫",0x35:"Esc",
    0x7E:"↑",0x7D:"↓",0x7B:"←",0x7C:"→",
    0x73:"Home",0x77:"End",0x74:"PageUp",0x79:"PageDown",
    0x7A:"F1",0x78:"F2",0x63:"F3",0x76:"F4",0x60:"F5",0x61:"F6",
    0x62:"F7",0x64:"F8",0x6D:"F9",0x67:"F10",0x6F:"F11",0x69:"F12"
]

// 修饰键本身的 keyCode，录制时应忽略（用户按 ⌘ 时它本身也会触发一次 keyDown）
fileprivate let modifierKeyCodes: Set<Int> = [0x37, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x36]

fileprivate func describe(_ cfg: HotkeyConfig, label: String? = nil) -> String {
    var s = ""
    if cfg.modifiers & Int(controlKey) != 0 { s += "⌃" }
    if cfg.modifiers & Int(optionKey)  != 0 { s += "⌥" }
    if cfg.modifiers & Int(shiftKey)   != 0 { s += "⇧" }
    if cfg.modifiers & Int(cmdKey)     != 0 { s += "⌘" }
    s += label ?? keyNames[cfg.keyCode] ?? "?"
    return s
}

// MARK: - 存储

final class Store {
    static let shared = Store()
    private let fileURL: URL
    private let maxItems = 200

    private(set) var items: [ClipItem] = []

    var imagesDirectory: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CopyBoard/images")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    init() {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CopyBoard")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("history.json")
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        items = (try? JSONDecoder().decode([ClipItem].self, from: data)) ?? []
    }

    func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: fileURL)
    }

    /// 当前空间内可见、搜索过滤后、置顶优先排序的列表
    func visible(search: String) -> [ClipItem] {
        let space = SettingsStore.shared.currentSpace
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let filtered = (space == SettingsStore.allSpaces ? items : items.filter { $0.space == space })
            .filter { q.isEmpty || $0.searchable.lowercased().contains(q) }
        return filtered.sorted {
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.timestamp > $1.timestamp
        }
    }

    func add(_ item: ClipItem) {
        let space = SettingsStore.shared.currentSpace
        // 去重：同类且内容相同则更新到顶部，否则置顶
        var duplicate: ClipItem?
        for it in items where it.space == space {
            if it.isImage && item.isImage {
                if let a = it.imageFile, let b = item.imageFile, a == b { duplicate = it; break }
            } else if !it.isImage && !item.isImage {
                if it.text == item.text { duplicate = it; break }
            }
        }

        if let dup = duplicate {
            var updated = dup
            updated.timestamp = Date()
            updated.space = space
            updated.appName = item.appName
            updated.width = item.width; updated.height = item.height
            updated.ocrText = item.ocrText ?? dup.ocrText
            if !item.isImage { updated.text = item.text }
            if let idx = items.firstIndex(where: { $0.id == dup.id }) { items[idx] = updated }
        } else {
            items.insert(item, at: 0)
        }
        if items.count > maxItems {
            // 移除最旧的未置顶项
            if let idx = items.indices.lastIndex(where: { !items[$0].pinned }) {
                items.remove(at: idx)
            }
        }
        save()
    }

    func setPinned(_ item: ClipItem, pinned: Bool) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].pinned = pinned
        save()
    }

    func delete(_ item: ClipItem) {
        items.removeAll { $0.id == item.id }
        if item.isImage, let f = item.imageFile {
            try? FileManager.default.removeItem(at: imagesDirectory.appendingPathComponent(f))
        }
        save()
    }

    func clearCurrentSpace() {
        let space = SettingsStore.shared.currentSpace
        for it in items where it.space == space {
            if it.isImage, let f = it.imageFile {
                try? FileManager.default.removeItem(at: imagesDirectory.appendingPathComponent(f))
            }
        }
        items.removeAll { $0.space == space }
        save()
    }
}

// MARK: - 剪贴板监听

final class ClipboardManager: NSObject {
    static let shared = ClipboardManager()

    private var lastChangeCount: Int = NSPasteboard.general.changeCount
    private var lastWrittenImageData: Data?

    func start() {
        lastChangeCount = NSPasteboard.general.changeCount
        Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.check()
        }
    }

    /// 启动时补录“当前已在剪贴板上的内容”，避免用户先复制、后开 App 导致内容看不到。
    /// 会与最新一条去重，避免重复入库。
    func captureCurrentIfNeeded() {
        let pb = NSPasteboard.general
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "未知"
        if let app = NSWorkspace.shared.frontmostApplication,
           SettingsStore.shared.isBlacklisted(app.bundleIdentifier) { return }

        if let imgs = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let img = imgs.first {
            // 与前一条重复则跳过
            if Store.shared.items.first?.isImage == true { return }
            importImage(img, appName: appName, fromClipboard: true)
            return
        }

        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        if text == lastWrittenText { return }
        if let latest = Store.shared.items.first, !latest.isImage, latest.text == text { return }
        let item = ClipItem(id: UUID(), kind: "text", text: text, imageFile: nil,
                            width: 0, height: 0, appName: appName, timestamp: Date(),
                            space: SettingsStore.shared.currentSpace)
        Store.shared.add(item)
        NotificationCenter.default.post(name: .clipAdded, object: nil)
    }

    private func check() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChangeCount else { return }
        lastChangeCount = pb.changeCount

        // 黑名单应用不记录
        if let app = NSWorkspace.shared.frontmostApplication,
           SettingsStore.shared.isBlacklisted(app.bundleIdentifier) {
            return
        }

        let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "未知"

        // 优先处理图片（含截图复制到剪贴板）
        if let imgs = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let img = imgs.first {
            importImage(img, appName: appName, fromClipboard: true)
            return
        }

        // 文本
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        if text == lastWrittenText { lastWrittenText = nil; return }
        let item = ClipItem(id: UUID(), kind: "text", text: text, imageFile: nil,
                            width: 0, height: 0, appName: appName, timestamp: Date(),
                            space: SettingsStore.shared.currentSpace)
        Store.shared.add(item)
        NotificationCenter.default.post(name: .clipAdded, object: nil)
    }

    private var lastWrittenText: String?

    /// 入口：把一张 NSImage 作为剪贴板记录入库（OCR 在后台执行，避免卡顿）
    func importImage(_ img: NSImage, appName: String, fromClipboard: Bool) {
        let png = pngData(from: img) ?? (img.tiffRepresentation ?? Data())
        if fromClipboard, let last = lastWrittenImageData, last == png { return }

        let (w, h) = imageSize(img)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ocr = ocrText(from: img)
            DispatchQueue.main.async {
                self?.commitImage(png: png, w: w, h: h, ocr: ocr, appName: appName)
            }
        }
    }

    private func imageSize(_ img: NSImage) -> (Int, Int) {
        if let rep = img.representations.first {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        return (Int(img.size.width), Int(img.size.height))
    }

    private func existingImageFile(matching png: Data) -> String? {
        for it in Store.shared.items where it.isImage {
            if let f = it.imageFile,
               let d = try? Data(contentsOf: Store.shared.imagesDirectory.appendingPathComponent(f)),
               d == png { return f }
        }
        return nil
    }

    private func commitImage(png: Data, w: Int, h: Int, ocr: String?, appName: String) {
        if let existing = existingImageFile(matching: png),
           let idx = Store.shared.items.firstIndex(where: { $0.imageFile == existing }) {
            var updated = Store.shared.items[idx]
            updated.timestamp = Date()
            updated.space = SettingsStore.shared.currentSpace
            updated.appName = appName
            updated.ocrText = ocr ?? updated.ocrText
            Store.shared.add(updated)
            NotificationCenter.default.post(name: .clipAdded, object: nil)
            return
        }

        let filename = UUID().uuidString + ".png"
        let url = Store.shared.imagesDirectory.appendingPathComponent(filename)
        try? png.write(to: url)

        let item = ClipItem(id: UUID(), kind: "image", text: nil, imageFile: filename,
                            width: w, height: h, appName: appName, timestamp: Date(),
                            space: SettingsStore.shared.currentSpace, pinned: false, ocrText: ocr)
        Store.shared.add(item)
        NotificationCenter.default.post(name: .clipAdded, object: nil)
    }

    /// 将单条记录写入系统剪贴板（文本或图片）
    func writeToPasteboard(_ item: ClipItem) {
        let pb = NSPasteboard.general
        pb.clearContents()

        if item.isImage, let file = item.imageFile {
            let url = Store.shared.imagesDirectory.appendingPathComponent(file)
            if let data = try? Data(contentsOf: url) {
                lastWrittenImageData = data
                pb.setData(data, forType: .png)
                if let tiff = NSImage(data: data)?.tiffRepresentation {
                    pb.setData(tiff, forType: .tiff)
                }
                lastChangeCount = pb.changeCount
                return
            }
        }

        // 文本
        pb.setString(item.text ?? "", forType: .string)
        lastWrittenText = item.text
        lastChangeCount = pb.changeCount
    }

    /// 批量粘贴：将多条记录作为多个 pasteboard 条目写入（Pasty 式多选批量粘贴）
    func writeItemsToPasteboard(_ items: [ClipItem]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        var objects: [NSPasteboardItem] = []
        var lastImage: Data?
        for it in items {
            if it.isImage, let file = it.imageFile {
                let url = Store.shared.imagesDirectory.appendingPathComponent(file)
                if let data = try? Data(contentsOf: url) {
                    let pi = NSPasteboardItem()
                    pi.setData(data, forType: .png)
                    if let tiff = NSImage(data: data)?.tiffRepresentation { pi.setData(tiff, forType: .tiff) }
                    objects.append(pi)
                    lastImage = data
                }
            } else if let t = it.text {
                let pi = NSPasteboardItem()
                pi.setString(t, forType: .string)
                objects.append(pi)
            }
        }
        if !objects.isEmpty { pb.writeObjects(objects) }
        lastWrittenImageData = lastImage
        lastChangeCount = pb.changeCount
    }
}

// MARK: - 截图文件夹监听（支持 ⌘⇧4 存到本地的截图）

final class ScreenshotMonitor {
    static let shared = ScreenshotMonitor()
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var dir: URL?
    private var cutoff = Date()
    private var processed = Set<String>()
    private var firstSeen: [String: Date] = [:]
    private var timer: Timer?
    private let queue = DispatchQueue(label: "com.copyboard.screenshot")

    func start() {
        let d = screenshotDir()
        dir = d
        cutoff = Date()
        fd = open(d.path, O_EVTONLY)
        if fd >= 0 {
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename],
                queue: DispatchQueue.global(qos: .utility))
            src.setEventHandler { [weak self] in self?.queue.async { self?.scan() } }
            src.resume()
            source = src
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.queue.async { self?.scan() }
        }
        queue.async { self.scan() }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        source?.cancel(); source = nil
        if fd >= 0 { close(fd); fd = -1 }
    }

    private func screenshotDir() -> URL {
        let plist = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Preferences/com.apple.screencapture.plist")
        if let dict = NSDictionary(contentsOfFile: plist),
           let loc = dict["location"] as? String, !loc.isEmpty {
            return URL(fileURLWithPath: loc)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
    }

    private func scan() {
        guard let dir = dir else { return }
        let exts = Set(["png", "jpg", "jpeg", "tiff", "tif", "pdf", "heic", "heif"])
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        for f in files {
            guard exts.contains(f.pathExtension.lowercased()) else { continue }
            let path = f.path
            guard !processed.contains(path) else { continue }
            if let mod = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               mod >= cutoff.addingTimeInterval(-3) {
                importFile(f)
            } else {
                processed.insert(path) // 旧文件，忽略
            }
        }
    }

    private func importFile(_ url: URL) {
        let path = url.path
        if let data = try? Data(contentsOf: url), let img = NSImage(data: data) {
            ClipboardManager.shared.importImage(img, appName: "截图", fromClipboard: false)
            processed.insert(path)
        } else {
            // 文件可能尚未写完，稍后重试；超过 30 秒仍失败则放弃
            let now = Date()
            if let seen = firstSeen[path], now.timeIntervalSince(seen) > 30 {
                processed.insert(path)
                firstSeen.removeValue(forKey: path)
            } else if firstSeen[path] == nil {
                firstSeen[path] = now
            }
        }
    }
}

// MARK: - 全局快捷键管理

final class HotkeyManager {
    static let shared = HotkeyManager()
    private struct Entry { var ref: EventHotKeyRef? }
    private var entries: [UInt32: Entry] = [:]
    private var handlers: [UInt32: () -> Void] = [:]
    private var sharedHandlerInstalled = false

    /// 记录每个 id 对应的触发动作（只需在启动时设置一次）
    func setHandler(id: UInt32, _ handler: @escaping () -> Void) {
        handlers[id] = handler
    }

    /// 按指定配置注册快捷键（同名 id 会覆盖旧注册）；成功返回 true
    @discardableResult
    func register(id: UInt32, config: HotkeyConfig, handler: @escaping () -> Void) -> Bool {
        handlers[id] = handler
        return register(id: id, config: config)
    }

    @discardableResult
    func register(id: UInt32, config: HotkeyConfig) -> Bool {
        guard handlers[id] != nil else { return false }
        unregister(id: id)
        guard config.modifiers != 0 else { return false }
        var ref: EventHotKeyRef?
        let hotID = EventHotKeyID(signature: OSType(0x43424431), id: id) // "CBD1"
        let status = RegisterEventHotKey(
            UInt32(config.keyCode), UInt32(config.modifiers), hotID,
            GetApplicationEventTarget(), 0, &ref
        )
        guard status == noErr, let ref else { return false }
        entries[id] = Entry(ref: ref)

        // 只在应用事件目标上安装【一次】共享处理器。它会从事件里读出被按下的
        // 热键 id，再分派到对应的 closure，避免多个热键互相“污染”。
        if !sharedHandlerInstalled {
            installSharedHandler()
            sharedHandlerInstalled = true
        }
        return true
    }

    private func installSharedHandler() {
        let eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handlerRef: EventHandlerRef?
        InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, inEvent, _) -> OSStatus in
                guard let inEvent else { return noErr }
                var hid = EventHotKeyID()
                _ = GetEventParameter(
                    inEvent,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hid
                )
                // 按事件里的热键 id 精准分派，互不干扰
                HotkeyManager.shared.handlers[hid.id]?()
                return noErr
            },
            1, [eventType], nil, &handlerRef
        )
    }

    func unregister(id: UInt32) {
        if let entry = entries[id], let ref = entry.ref {
            UnregisterEventHotKey(ref)
        }
        entries[id] = nil
    }
}

// MARK: - 偏好设置窗口

/// 背景跟随系统外观动态刷新的视图（layer 背景在 updateLayer 中按当前 appearance 解析，
/// 避免一次性取 cgColor 导致深色模式下“白底白字 / 浅底黑字”错配）。
/// 自定义行视图：白色圆角卡片，选中时变香槟金
final class ClipRowView: NSTableRowView {
    /// 卡片内边距
    private let cardInset = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
    var pinned: Bool = false

    override func drawBackground(in dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: cardInset.left, dy: cardInset.top)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)

        // 卡片背景色
        if isSelected {
            NSColor(hex: "#F2EAD8")!.setFill()
        } else if pinned {
            NSColor(hex: "#FFF8EE")!.setFill()  // 暖香槟金底
        } else {
            NSColor.white.setFill()
        }
        path.fill()

        // 置顶左侧金色强调条
        if pinned {
            let bar = NSRect(x: rect.minX + 4, y: rect.minY + 8,
                             width: 3, height: rect.height - 16)
            let barPath = NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5)
            NSColor(hex: "#D4A854")!.setFill()
            barPath.fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        // 由 drawBackground 接管
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let tv = superview as? NSTableView else {
            super.rightMouseDown(with: event)
            return
        }
        let r = tv.row(for: self)
        guard r >= 0,
              let menu = (tv.delegate as? ClipListViewController)?.contextMenu(for: r) else {
            super.rightMouseDown(with: event)
            return
        }
        // 右键触发前先选中该行
        tv.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override var isEmphasized: Bool {
        get { true }
        set { _ = newValue }
    }
}

/// 香槟金渐变背景视图
final class GradientBackgroundView: NSView {
    private var gradientLayer: CAGradientLayer!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let g = CAGradientLayer()
        g.frame = bounds
        g.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer = g
        gradientLayer = g
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let top = SettingsStore.shared.bgColor
        let bot = top.blended(withFraction: 0.08, of: .black) ?? top
        gradientLayer.colors = [top.cgColor, bot.cgColor]
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
}

final class SettingsViewController: NSViewController {
    private var currentLabel: NSTextField!
    private var recordButton: NSButton!
    private var statusLabel: NSTextField!
    private var monitor: Any?
    private var recording = false
    private var recordingTarget: UInt32 = 1   // 1=面板快捷键 2=截图快捷键

    private var shotLabel: NSTextField!
    private var shotRecordButton: NSButton!

    private var blacklistField: NSTextField!
    private var blacklistLabel: NSTextField!
    private var blacklistHint: NSTextField!

    override func loadView() {
        self.view = GradientBackgroundView(frame: NSRect(x: 0, y: 0, width: 420, height: 560))
        view.wantsLayer = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // 快捷键区
        let title = NSTextField(labelWithString: "唤起剪贴板面板的快捷键")
        title.font = NSFont.boldSystemFont(ofSize: 13)
        title.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(title)

        currentLabel = NSTextField(labelWithString: "")
        currentLabel.font = NSFont.monospacedSystemFont(ofSize: 22, weight: .medium)
        currentLabel.alignment = .center
        currentLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(currentLabel)

        recordButton = NSButton(title: "重新录制", target: self, action: #selector(toggleRecord(_:)))
        recordButton.bezelStyle = NSButton.BezelStyle.rounded
        recordButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(recordButton)

        let reset = NSButton(title: "恢复默认 (⌃⌘V)", target: self, action: #selector(resetDefault(_:)))
        reset.bezelStyle = NSButton.BezelStyle.rounded
        reset.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(reset)

        statusLabel = NSTextField(labelWithString: "修改后即时生效，并保存到本地。")
        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = NSColor(hex: "#A8967E") ?? .darkGray
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusLabel)

        // 截图快捷键区
        let shotTitle = NSTextField(labelWithString: "一键截图并入库的快捷键")
        shotTitle.font = NSFont.boldSystemFont(ofSize: 13)
        shotTitle.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shotTitle)

        shotLabel = NSTextField(labelWithString: "")
        shotLabel.font = NSFont.monospacedSystemFont(ofSize: 22, weight: .medium)
        shotLabel.alignment = .center
        shotLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shotLabel)

        shotRecordButton = NSButton(title: "重新录制", target: self, action: #selector(toggleRecordShot(_:)))
        shotRecordButton.bezelStyle = NSButton.BezelStyle.rounded
        shotRecordButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shotRecordButton)

        let shotReset = NSButton(title: "恢复默认", target: self, action: #selector(resetShotDefault(_:)))
        shotReset.bezelStyle = NSButton.BezelStyle.rounded
        shotReset.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shotReset)

        // 黑名单区
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sep)

        blacklistLabel = NSTextField(labelWithString: "不记录剪贴板的应用（黑名单）")
        blacklistLabel.font = NSFont.boldSystemFont(ofSize: 13)
        blacklistLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(blacklistLabel)

        blacklistField = NSTextField(string: SettingsStore.shared.blacklistApps.joined(separator: ", "))
        blacklistField.placeholderString = "例如：1Password, KeePassXC"
        blacklistField.bezelStyle = .roundedBezel
        blacklistField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(blacklistField)

        let addBtn = NSButton(title: "保存黑名单", target: self, action: #selector(saveBlacklist(_:)))
        addBtn.bezelStyle = NSButton.BezelStyle.rounded
        addBtn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(addBtn)

        let curBtn = NSButton(title: "加入当前应用", target: self, action: #selector(addCurrentApp(_:)))
        curBtn.bezelStyle = NSButton.BezelStyle.rounded
        curBtn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(curBtn)

        blacklistHint = NSTextField(labelWithString: "多个应用用逗号分隔，按程序名称（如 1Password）。")
        blacklistHint.font = NSFont.systemFont(ofSize: 11)
        blacklistHint.textColor = NSColor(hex: "#A8967E") ?? .darkGray
        blacklistHint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(blacklistHint)

        // 底板背景色区
        let bgSep = NSBox()
        bgSep.boxType = .separator
        bgSep.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bgSep)

        let bgTitle = NSTextField(labelWithString: "底板背景色")
        bgTitle.font = NSFont.boldSystemFont(ofSize: 13)
        bgTitle.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bgTitle)

        let colorWell = NSColorWell(frame: .zero)
        colorWell.color = SettingsStore.shared.bgColor
        colorWell.target = self
        colorWell.action = #selector(bgColorChanged(_:))
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(colorWell)

        let bgResetBtn = NSButton(title: "恢复默认", target: self, action: #selector(resetBgColor(_:)))
        bgResetBtn.bezelStyle = .rounded
        bgResetBtn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bgResetBtn)

        let bgHint = NSTextField(labelWithString: "修改后即时生效。")
        bgHint.font = NSFont.systemFont(ofSize: 11)
        bgHint.textColor = NSColor(hex: "#A8967E") ?? .darkGray
        bgHint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bgHint)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            title.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),

            currentLabel.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 16),
            currentLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            recordButton.topAnchor.constraint(equalTo: currentLabel.bottomAnchor, constant: 16),
            recordButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            reset.leadingAnchor.constraint(equalTo: recordButton.trailingAnchor, constant: 12),
            reset.centerYAnchor.constraint(equalTo: recordButton.centerYAnchor),

            statusLabel.topAnchor.constraint(equalTo: recordButton.bottomAnchor, constant: 16),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            shotTitle.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 20),
            shotTitle.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),

            shotLabel.topAnchor.constraint(equalTo: shotTitle.bottomAnchor, constant: 16),
            shotLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            shotRecordButton.topAnchor.constraint(equalTo: shotLabel.bottomAnchor, constant: 16),
            shotRecordButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            shotReset.leadingAnchor.constraint(equalTo: shotRecordButton.trailingAnchor, constant: 12),
            shotReset.centerYAnchor.constraint(equalTo: shotRecordButton.centerYAnchor),

            sep.topAnchor.constraint(equalTo: shotRecordButton.bottomAnchor, constant: 20),
            sep.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            sep.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            blacklistLabel.topAnchor.constraint(equalTo: sep.bottomAnchor, constant: 14),
            blacklistLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),

            blacklistField.topAnchor.constraint(equalTo: blacklistLabel.bottomAnchor, constant: 8),
            blacklistField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            blacklistField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            addBtn.topAnchor.constraint(equalTo: blacklistField.bottomAnchor, constant: 10),
            addBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            curBtn.leadingAnchor.constraint(equalTo: addBtn.trailingAnchor, constant: 12),
            curBtn.centerYAnchor.constraint(equalTo: addBtn.centerYAnchor),

            blacklistHint.topAnchor.constraint(equalTo: addBtn.bottomAnchor, constant: 8),
            blacklistHint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            blacklistHint.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            bgSep.topAnchor.constraint(equalTo: blacklistHint.bottomAnchor, constant: 16),
            bgSep.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            bgSep.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),

            bgTitle.topAnchor.constraint(equalTo: bgSep.bottomAnchor, constant: 14),
            bgTitle.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),

            colorWell.topAnchor.constraint(equalTo: bgTitle.bottomAnchor, constant: 8),
            colorWell.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            colorWell.widthAnchor.constraint(equalToConstant: 44),
            colorWell.heightAnchor.constraint(equalToConstant: 28),

            bgResetBtn.centerYAnchor.constraint(equalTo: colorWell.centerYAnchor),
            bgResetBtn.leadingAnchor.constraint(equalTo: colorWell.trailingAnchor, constant: 8),

            bgHint.topAnchor.constraint(equalTo: colorWell.bottomAnchor, constant: 8),
            bgHint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            bgHint.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20)
        ])

        updateCurrent()
    }

    private func updateCurrent() {
        currentLabel.stringValue = describe(SettingsStore.shared.hotkey)
        shotLabel.stringValue = describe(SettingsStore.shared.screenshotHotkey)
    }

    @objc func resetDefault(_ sender: Any?) {
        let cfg = SettingsStore.default
        SettingsStore.shared.hotkey = cfg
        if HotkeyManager.shared.register(id: 1, config: cfg) {
            SettingsStore.shared.save()
            updateCurrent()
            statusLabel.stringValue = "已恢复默认：\(describe(cfg))"
        } else {
            statusLabel.stringValue = "⚠️ 默认快捷键被占用，无法恢复。"
        }
    }

    @objc func resetShotDefault(_ sender: Any?) {
        let cfg = SettingsStore.screenshotDefault
        SettingsStore.shared.screenshotHotkey = cfg
        if HotkeyManager.shared.register(id: 2, config: cfg) {
            SettingsStore.shared.save()
            updateCurrent()
            statusLabel.stringValue = "截图快捷键已恢复默认：\(describe(cfg))"
        } else {
            statusLabel.stringValue = "⚠️ 默认截图快捷键被占用，无法恢复。"
        }
    }

    @objc func bgColorChanged(_ sender: NSColorWell) {
        SettingsStore.shared.bgColorHex = sender.color.hexString
        SettingsStore.shared.save()
        NotificationCenter.default.post(name: .bgColorChanged, object: nil)
        statusLabel.stringValue = "背景色已更新。"
    }

    @objc func resetBgColor(_ sender: Any?) {
        SettingsStore.shared.bgColorHex = SettingsStore.defaultBgHex
        SettingsStore.shared.save()
        NotificationCenter.default.post(name: .bgColorChanged, object: nil)
        // 同步颜色控件
        for v in view.subviews {
            if let cw = v as? NSColorWell { cw.color = SettingsStore.shared.bgColor }
        }
        statusLabel.stringValue = "背景色已恢复默认。"
    }

    @objc func toggleRecord(_ sender: NSButton) {
        if recording { stopRecording(cancelled: true) }
        else { startRecording(target: 1, button: recordButton) }
    }

    @objc func toggleRecordShot(_ sender: NSButton) {
        if recording { stopRecording(cancelled: true) }
        else { startRecording(target: 2, button: shotRecordButton) }
    }

    private func startRecording(target: UInt32, button: NSButton) {
        recording = true
        recordingTarget = target
        button.title = "停止 (Esc 取消)"
        statusLabel.stringValue = "请按下新的快捷键组合（需至少包含一个修饰键 ⌃⌥⇧⌘）…"
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyEvent(event)
            return nil
        }
    }

    private func stopRecording(cancelled: Bool) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        recording = false
        recordButton.title = "重新录制"
        shotRecordButton.title = "重新录制"
        if cancelled { statusLabel.stringValue = "已取消，当前快捷键未改变。" }
    }

    private func handleKeyEvent(_ event: NSEvent) {
        if event.keyCode == 0x35 { stopRecording(cancelled: true); return }
        // 忽略单独按下的修饰键本身（⌘/⇧/⌥/⌃），否则会把它误录成热键
        guard !modifierKeyCodes.contains(Int(event.keyCode)) else { return }

        let carbon = carbonModifiers(from: event.modifierFlags)
        guard carbon != 0 else {
            statusLabel.stringValue = "⚠️ 未包含修饰键，请配合 ⌃ / ⌥ / ⇧ / ⌘ 使用。"
            return
        }

        // 显示名与注册共用同一个 keyCode 查表，保证“看到什么就录到什么”
        let label = keyNames[Int(event.keyCode)] ?? "?"

        let cfg = HotkeyConfig(keyCode: Int(event.keyCode), modifiers: Int(carbon))
        let isShot = recordingTarget == 2
        let previous = isShot ? SettingsStore.shared.screenshotHotkey : SettingsStore.shared.hotkey

        if isShot {
            SettingsStore.shared.screenshotHotkey = cfg
        } else {
            SettingsStore.shared.hotkey = cfg
        }

        if HotkeyManager.shared.register(id: recordingTarget, config: cfg) {
            SettingsStore.shared.save()
            stopRecording(cancelled: false)
            updateCurrent()
            statusLabel.stringValue = "已保存：\(describe(cfg, label: label))"
        } else {
            if isShot { SettingsStore.shared.screenshotHotkey = previous }
            else { SettingsStore.shared.hotkey = previous }
            HotkeyManager.shared.register(id: recordingTarget, config: previous)
            stopRecording(cancelled: false)
            statusLabel.stringValue = "⚠️ 该快捷键可能已被系统占用，已恢复原设置。"
        }
    }

    @objc func saveBlacklist(_ sender: Any?) {
        let raw = blacklistField.stringValue
        let list = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        SettingsStore.shared.blacklistApps = list
        SettingsStore.shared.save()
        blacklistHint.stringValue = "已保存 \(list.count) 个应用。"
    }

    @objc func addCurrentApp(_ sender: Any?) {
        if let name = NSWorkspace.shared.frontmostApplication?.localizedName {
            var list = SettingsStore.shared.blacklistApps
            if !list.contains(name) { list.append(name) }
            SettingsStore.shared.blacklistApps = list
            SettingsStore.shared.save()
            blacklistField.stringValue = list.joined(separator: ", ")
            blacklistHint.stringValue = "已加入：\(name)"
        } else {
            blacklistHint.stringValue = "未检测到当前应用。"
        }
    }
}

final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()
    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        window.contentViewController = SettingsViewController()
        window.title = "CopyBoard 偏好设置"
        window.appearance = NSAppearance(named: .aqua)
        window.center()
        super.init(window: window)
    }
    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - 菜单栏 App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var monitor: Any?
    private var keyMonitor: Any?
    private var settingsQuitObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if #available(macOS 11.0, *) {
                button.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "CopyBoard")
            } else {
                button.title = "CB"
            }
            button.action = #selector(statusClicked(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let vc = ClipListViewController()
        popover = NSPopover()
        popover.contentViewController = vc
        popover.contentSize = NSSize(width: 460, height: 540)
        popover.behavior = .transient
        popover.animates = true
        popover.appearance = NSAppearance(named: .aqua)

        ClipboardManager.shared.start()
        ClipboardManager.shared.captureCurrentIfNeeded()
        ScreenshotMonitor.shared.start()

        HotkeyManager.shared.setHandler(id: 1) { [weak self] in self?.showPopover(nil) }
        HotkeyManager.shared.setHandler(id: 2) { [weak self] in self?.captureScreenshot() }
        let panelOK = HotkeyManager.shared.register(id: 1, config: SettingsStore.shared.hotkey)
        let shotOK = HotkeyManager.shared.register(id: 2, config: SettingsStore.shared.screenshotHotkey)
        if !panelOK { print("提示：全局快捷键未能注册，可点击菜单栏图标使用，或在偏好设置中重新设置。") }
        if !shotOK { print("提示：截图快捷键未能注册，可在偏好设置中重新设置。") }

        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if let self, self.popover.isShown { self.closePopover(nil) }
        }

        // 当面板打开时，拦截数字键快贴 / ⌘C 复制 / ⌘A 全选 / Delete 删除 / Esc 关闭
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            // 正在搜索框内输入时，放行所有按键
            if let resp = NSApp.keyWindow?.firstResponder, resp is NSText { return event }
            self.handlePopoverKey(event)
            return nil
        }
    }

    private func handlePopoverKey(_ event: NSEvent) {
        let vc = popover.contentViewController as? ClipListViewController
        // 数字 1-9 快贴
        if event.modifierFlags.isDisjoint(with: .command), (0x12...0x1A).contains(event.keyCode) {
            let idx = Int(event.keyCode) - 0x12
            vc?.quickPaste(at: idx)
            return
        }
        if event.modifierFlags.contains(.command) {
            if event.keyCode == 0x08 { vc?.copySelected(); return }   // ⌘C
            if event.keyCode == 0x00 { vc?.selectAll(); return }       // ⌘A
        }
        if event.keyCode == 0x33 { vc?.deleteSelected(); return }      // Delete
        if event.keyCode == 0x35 { closePopover(nil); return }         // Esc
    }

    @objc func statusClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover(sender)
        }
    }

    private func showContextMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        let shot = NSMenuItem(title: "截图并入库", action: #selector(captureScreenshot(_:)), keyEquivalent: "")
        shot.target = self
        let settings = NSMenuItem(title: "偏好设置…", action: #selector(openSettings(_:)), keyEquivalent: "")
        let quit = NSMenuItem(title: "退出 CopyBoard", action: #selector(quitApp(_:)), keyEquivalent: "q")
        settings.target = self
        quit.target = self
        menu.addItem(shot)
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(quit)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
    }

    @objc func openSettings(_ sender: Any?) {
        SettingsWindowController.shared.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 调起系统截图（交互框选），结果自动落到剪贴板，由 ClipboardManager 轮询入库
    @objc func captureScreenshot(_ sender: Any? = nil) {
        // 截图前先收起面板，避免选框被遮挡
        if popover.isShown { closePopover(nil) }

        // 先预检「屏幕录制」权限：未授予时只给出明确指引，
        // 绝不反复调用 screencapture 去触发系统“打开系统设置 → 无效 → 再弹窗”的死循环。
        // 注：屏幕录制权限在授予后需【完全退出并重新打开本 App】才会生效。
        if #available(macOS 10.15, *), !CGPreflightScreenCaptureAccess() {
            showScreenRecordingAlert()
            return
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-i", "-c"]   // -i 交互框选，-c 复制到剪贴板
        do {
            try task.run()
        } catch {
            showScreenRecordingAlert()
        }
    }

    /// 权限引导弹窗：一键直达「屏幕录制」授权页；关闭系统设置后提示重启以让权限生效。
    private func showScreenRecordingAlert() {
        let alert = NSAlert()
        alert.messageText = "需要「屏幕录制」权限"
        alert.informativeText = "截图功能需要「屏幕录制」权限。请在「系统设置 → 隐私与安全性 → 屏幕录制」中勾选 CopyBoard。注意：授权后需重启 CopyBoard 才会生效，关闭系统设置时将自动提示你重启。"
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
            // 监听系统设置关闭，届时提示重启以应用新权限
            settingsQuitObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil, queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.apple.systempreferences" else { return }
                if let token = self?.settingsQuitObserver {
                    NSWorkspace.shared.notificationCenter.removeObserver(token)
                }
                self?.settingsQuitObserver = nil
                self?.promptRelaunchForPermission()
            }
        }
    }

    /// 系统设置关闭后，提示并支持一键重启本 App，使屏幕录制权限生效。
    private func promptRelaunchForPermission() {
        let alert = NSAlert()
        alert.messageText = "需重启以应用权限"
        alert.informativeText = "「屏幕录制」权限已更新，需重启 CopyBoard 后才会生效。是否立即重启？"
        alert.addButton(withTitle: "立即重启")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            relaunchApp()
        }
    }

    /// 启动新实例并退出当前实例，使新授予的权限生效。
    private func relaunchApp() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", path]   // -n 强制启动新实例
        try? task.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApplication.shared.terminate(nil)
        }
    }

    @objc func quitApp(_ sender: Any?) {
        NSApplication.shared.terminate(nil)
    }

    @objc func togglePopover(_ sender: Any?) {
        if popover.isShown { closePopover(sender) } else { showPopover(sender) }
    }

    func showPopover(_ sender: Any?) {
        (popover.contentViewController as? ClipListViewController)?.reload()
        if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            if let tv = (popover.contentViewController as? ClipListViewController)?.listView {
                popover.contentViewController?.view.window?.makeFirstResponder(tv)
            }
        }
    }

    func closePopover(_ sender: Any?) {
        popover.performClose(sender)
    }
}

// MARK: - 图片预览浮层

final class PreviewOverlayView: NSView {
    var onDismiss: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // ESC
            onDismiss?()
        } else {
            super.keyDown(with: event)
        }
    }

    override var acceptsFirstResponder: Bool { true }
}

// MARK: - 列表界面

final class ClipListViewController: NSViewController, NSTableViewDelegate, NSTableViewDataSource {
    var listView: NSTableView!
    private var scrollView: NSScrollView!
    private var searchField: NSSearchField!
    private var gearButton: NSButton!
    private var spacePopup: NSPopUpButton!
    private var addSpaceButton: NSButton!
    private var clearButton: NSButton!
    private var shotButton: NSButton!
    private var imageOverlay: NSView?
    private var filtered: [ClipItem] = []

    override func loadView() {
        self.view = GradientBackgroundView(frame: NSRect(x: 0, y: 0, width: 460, height: 540))
        view.wantsLayer = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
        reload()
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .clipAdded, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .spaceChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshBg), name: .bgColorChanged, object: nil)
    }

    private func setupUI() {
        // 空间选择
        spacePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        spacePopup.target = self
        spacePopup.action = #selector(spaceChanged(_:))
        spacePopup.translatesAutoresizingMaskIntoConstraints = false
        refreshSpaces()
        view.addSubview(spacePopup)

        addSpaceButton = NSButton(title: "+", target: self, action: #selector(addSpace(_:)))
        addSpaceButton.bezelStyle = .rounded
        addSpaceButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(addSpaceButton)

        searchField = NSSearchField(frame: .zero)
        searchField.placeholderString = "搜索（含图片文字）…"
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(searchField)

        gearButton = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")!, target: self, action: #selector(openSettings(_:)))
        gearButton.bezelStyle = .regularSquare
        gearButton.isBordered = false
        gearButton.contentTintColor = NSColor(hex: "#A8967E")
        gearButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(gearButton)

        clearButton = NSButton(image: NSImage(systemSymbolName: "trash", accessibilityDescription: "清空")!, target: self, action: #selector(clearSpace(_:)))
        clearButton.bezelStyle = .regularSquare
        clearButton.isBordered = false
        clearButton.contentTintColor = NSColor(hex: "#A8967E")
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(clearButton)

        shotButton = NSButton(image: NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "截图")!, target: self, action: #selector(captureScreenshot(_:)))
        shotButton.bezelStyle = .regularSquare
        shotButton.isBordered = false
        shotButton.contentTintColor = NSColor(hex: "#A8967E")
        shotButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shotButton)

        listView = NSTableView()
        listView.headerView = nil
        listView.backgroundColor = .clear
        listView.intercellSpacing = NSSize(width: 0, height: 8)
        listView.delegate = self
        listView.dataSource = self
        listView.target = self
        listView.doubleAction = #selector(rowDoubleClicked(_:))
        listView.allowsMultipleSelection = true
        listView.selectionHighlightStyle = .regular
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("mainColumn"))
        col.width = 460
        col.minWidth = 460
        col.maxWidth = 460
        listView.addTableColumn(col)

        scrollView = NSScrollView(frame: .zero)
        scrollView.hasVerticalScroller = true
        scrollView.documentView = listView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.backgroundColor = .clear
        view.addSubview(scrollView)

        NSLayoutConstraint.activate([
            spacePopup.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            spacePopup.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            spacePopup.widthAnchor.constraint(equalToConstant: 150),

            addSpaceButton.centerYAnchor.constraint(equalTo: spacePopup.centerYAnchor),
            addSpaceButton.leadingAnchor.constraint(equalTo: spacePopup.trailingAnchor, constant: 6),

            gearButton.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            gearButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),

            clearButton.centerYAnchor.constraint(equalTo: gearButton.centerYAnchor),
            clearButton.trailingAnchor.constraint(equalTo: gearButton.leadingAnchor, constant: -6),

            shotButton.centerYAnchor.constraint(equalTo: gearButton.centerYAnchor),
            shotButton.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -6),

            searchField.topAnchor.constraint(equalTo: spacePopup.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: shotButton.leadingAnchor, constant: -8),
            searchField.heightAnchor.constraint(equalToConstant: 24),

            scrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func refreshSpaces() {
        spacePopup?.removeAllItems()
        spacePopup?.addItem(withTitle: SettingsStore.allSpaces)
        for s in SettingsStore.shared.spaces {
            spacePopup?.addItem(withTitle: s)
        }
        spacePopup?.selectItem(withTitle: SettingsStore.shared.currentSpace)
    }

    @objc func openSettings(_ sender: Any?) {
        SettingsWindowController.shared.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func captureScreenshot(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.captureScreenshot(sender)
    }

    @objc func spaceChanged(_ sender: Any?) {
        if let title = spacePopup?.titleOfSelectedItem {
            SettingsStore.shared.setCurrentSpace(title)
        }
        reload()
    }

    @objc func addSpace(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "新建空间"
        alert.informativeText = "为这个空间取个名字："
        alert.alertStyle = .informational
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "例如：代码 / 链接 / 工作"
        alert.accessoryView = field
        if alert.runModal() == .alertFirstButtonReturn {
            let name = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { SettingsStore.shared.addSpace(name); refreshSpaces(); reload() }
        }
    }

    @objc func clearSpace(_ sender: Any?) {
        let name = SettingsStore.shared.currentSpace
        let alert = NSAlert()
        alert.messageText = "清空空间「\(name)」"
        alert.informativeText = "将删除该空间内的所有记录，确定？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            Store.shared.clearCurrentSpace()
            reload()
        }
    }

    @objc func reload() {
        let q = searchField?.stringValue ?? ""
        filtered = Store.shared.visible(search: q)
        listView?.reloadData()
    }

    @objc func refreshBg() {
        (view as? GradientBackgroundView)?.refresh()
    }

    @objc func searchChanged(_ sender: Any?) { reload() }

    // MARK: 图片预览

    private func showImagePreview(_ image: NSImage) {
        dismissImagePreview()

        let overlay = PreviewOverlayView(frame: view.bounds)
        overlay.wantsLayer = true
        overlay.autoresizingMask = [.width, .height]
        overlay.onDismiss = { [weak self] in self?.dismissImagePreview() }

        // 深色毛玻璃背景
        let blur = NSVisualEffectView(frame: overlay.bounds)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.autoresizingMask = [.width, .height]
        overlay.addSubview(blur)

        // 居中大图
        let iv = NSImageView(image: image)
        iv.imageScaling = .scaleProportionallyDown
        iv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        iv.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        iv.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(iv)

        NSLayoutConstraint.activate([
            iv.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            iv.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            iv.widthAnchor.constraint(lessThanOrEqualTo: overlay.widthAnchor, multiplier: 0.9),
            iv.heightAnchor.constraint(lessThanOrEqualTo: overlay.heightAnchor, multiplier: 0.9)
        ])

        // 点任意处关闭
        let dismiss = NSClickGestureRecognizer(target: self, action: #selector(dismissImagePreview))
        overlay.addGestureRecognizer(dismiss)

        view.addSubview(overlay)
        imageOverlay = overlay
        view.window?.makeFirstResponder(overlay)

        // 淡入
        overlay.alphaValue = 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            overlay.animator().alphaValue = 1
        }
    }

    @objc func dismissImagePreview() {
        imageOverlay?.removeFromSuperview()
        imageOverlay = nil
    }

    // MARK: Table DataSource

    func numberOfRows(in tableView: NSTableView) -> Int { filtered.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard row < filtered.count else { return 54 }
        return filtered[row].isImage ? 78 : 54
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("ClipRowView")
        if let rv = tableView.makeView(withIdentifier: identifier, owner: self) as? ClipRowView {
            rv.pinned = (row < filtered.count) ? filtered[row].pinned : false
            return rv
        }
        let rv = ClipRowView()
        rv.identifier = identifier
        rv.pinned = (row < filtered.count) ? filtered[row].pinned : false
        return rv
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < filtered.count else { return nil }
        let item = filtered[row]

        let cell = NSView(frame: NSRect(x: 0, y: 0, width: Int(tableView.bounds.width),
                                        height: item.isImage ? 76 : 54))
        cell.wantsLayer = true
        cell.layer?.backgroundColor = NSColor.clear.cgColor
        cell.appearance = NSAppearance(named: .aqua)

        let del = NSButton(title: "✕", target: self, action: #selector(deleteRow(_:)))
        del.bezelStyle = .inline
        del.contentTintColor = NSColor(hex: "#A8967E") ?? .tertiaryLabelColor
        del.tag = row
        del.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(del)

        // 序号标签（数字键快贴提示）
        let index = NSTextField()
        index.isEditable = false
        index.isBezeled = false
        index.drawsBackground = false
        index.stringValue = "\(row + 1)"
        index.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        index.textColor = NSColor(hex: "#C5A572") ?? .lightGray
        index.alignment = .center
        index.appearance = NSAppearance(named: .aqua)
        index.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(index)

        if item.isImage {
            let iv = NSImageView()
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.wantsLayer = true
            iv.layer?.cornerRadius = 4
            iv.layer?.masksToBounds = true
            if let f = item.imageFile,
               let img = NSImage(contentsOf: Store.shared.imagesDirectory.appendingPathComponent(f)) {
                iv.image = img
            }
            iv.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(iv)

            let meta = NSTextField()
            meta.isEditable = false
            meta.isBezeled = false
            meta.drawsBackground = false
            meta.stringValue = item.metaText
            meta.font = NSFont.systemFont(ofSize: 11)
            meta.textColor = NSColor(hex: "#A8967E") ?? .darkGray
            meta.appearance = NSAppearance(named: .aqua)
            meta.translatesAutoresizingMaskIntoConstraints = false
            meta.lineBreakMode = .byTruncatingTail
            meta.maximumNumberOfLines = 1
            cell.addSubview(meta)

            var constraints: [NSLayoutConstraint] = [
                del.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                del.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                del.widthAnchor.constraint(equalToConstant: 20),

                index.leadingAnchor.constraint(equalTo: del.trailingAnchor, constant: 2),
                index.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                index.widthAnchor.constraint(equalToConstant: 18),

                meta.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 10),
                meta.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                meta.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
            ]
            if item.pinned {
                let pinIcon = NSImageView()
                pinIcon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "置顶")
                pinIcon.contentTintColor = NSColor(hex: "#D4A854")
                pinIcon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(pinIcon)
                constraints.append(contentsOf: [
                    pinIcon.leadingAnchor.constraint(equalTo: index.trailingAnchor, constant: 2),
                    pinIcon.centerYAnchor.constraint(equalTo: iv.centerYAnchor),
                    pinIcon.widthAnchor.constraint(equalToConstant: 12),
                    pinIcon.heightAnchor.constraint(equalToConstant: 12),
                    iv.leadingAnchor.constraint(equalTo: pinIcon.trailingAnchor, constant: 4),
                ])
            } else {
                constraints.append(
                    iv.leadingAnchor.constraint(equalTo: index.trailingAnchor, constant: 6)
                )
            }
            constraints.append(contentsOf: [
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 56),
                iv.heightAnchor.constraint(equalToConstant: 56),
            ])
            NSLayoutConstraint.activate(constraints)
        } else {
            let preview = NSTextField()
            preview.isEditable = false
            preview.isBezeled = false
            preview.drawsBackground = false
            preview.stringValue = item.preview
            preview.font = NSFont.systemFont(ofSize: 13)
            preview.textColor = NSColor(hex: "#2D2A26") ?? .black
            preview.lineBreakMode = .byTruncatingTail
            preview.maximumNumberOfLines = 1
            preview.appearance = NSAppearance(named: .aqua)
            preview.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(preview)

            let meta = NSTextField()
            meta.isEditable = false
            meta.isBezeled = false
            meta.drawsBackground = false
            meta.stringValue = item.metaText
            meta.font = NSFont.systemFont(ofSize: 10)
            meta.textColor = NSColor(hex: "#A8967E") ?? .darkGray
            meta.appearance = NSAppearance(named: .aqua)
            meta.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(meta)

            var constraints: [NSLayoutConstraint] = [
                del.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                del.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                del.widthAnchor.constraint(equalToConstant: 20),

                index.leadingAnchor.constraint(equalTo: del.trailingAnchor, constant: 2),
                index.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                index.widthAnchor.constraint(equalToConstant: 18),

                preview.topAnchor.constraint(equalTo: cell.topAnchor, constant: 8),
                preview.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),

                meta.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 4),
                meta.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
            ]
            if item.pinned {
                let pinIcon = NSImageView()
                pinIcon.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "置顶")
                pinIcon.contentTintColor = NSColor(hex: "#D4A854")
                pinIcon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(pinIcon)
                constraints.append(contentsOf: [
                    pinIcon.leadingAnchor.constraint(equalTo: index.trailingAnchor, constant: 2),
                    pinIcon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    pinIcon.widthAnchor.constraint(equalToConstant: 12),
                    pinIcon.heightAnchor.constraint(equalToConstant: 12),
                    preview.leadingAnchor.constraint(equalTo: pinIcon.trailingAnchor, constant: 4),
                    meta.leadingAnchor.constraint(equalTo: pinIcon.trailingAnchor, constant: 4),
                ])
            } else {
                constraints.append(contentsOf: [
                    preview.leadingAnchor.constraint(equalTo: index.trailingAnchor, constant: 6),
                    meta.leadingAnchor.constraint(equalTo: index.trailingAnchor, constant: 6),
                ])
            }
            NSLayoutConstraint.activate(constraints)
        }
        return cell
    }

    // 右键菜单
    func contextMenu(for row: Int) -> NSMenu? {
        let menu = NSMenu()
        let copy = NSMenuItem(title: "复制", action: #selector(ctxCopy(_:)), keyEquivalent: "")
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        let pin = NSMenuItem(title: "置顶", action: #selector(ctxPin(_:)), keyEquivalent: "")
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: nil)
        let unpin = NSMenuItem(title: "取消置顶", action: #selector(ctxUnpin(_:)), keyEquivalent: "")
        unpin.image = NSImage(systemSymbolName: "pin.slash", accessibilityDescription: nil)
        let del = NSMenuItem(title: "删除", action: #selector(ctxDelete(_:)), keyEquivalent: "")
        del.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
        let clearAll = NSMenuItem(title: "清空当前空间", action: #selector(clearSpace(_:)), keyEquivalent: "")
        clearAll.image = NSImage(systemSymbolName: "xmark.bin", accessibilityDescription: nil)
        for m in [copy, pin, unpin, del, clearAll] { m.target = self; menu.addItem(m) }
        if row >= 0, row < filtered.count {
            let item = filtered[row]
            pin.isHidden = item.pinned
            unpin.isHidden = !item.pinned
        }
        return menu
    }

    @objc func ctxCopy(_ sender: Any?) {
        let row = listView.selectedRow
        guard row >= 0, row < filtered.count else { return }
        ClipboardManager.shared.writeToPasteboard(filtered[row])
        NSApp.activate(ignoringOtherApps: true)
        copiedNotify("已复制，可直接粘贴 (⌘V)")
        closeIfNeeded()
    }

    @objc func ctxPin(_ sender: Any?) {
        let row = listView.selectedRow
        guard row >= 0, row < filtered.count else { return }
        Store.shared.setPinned(filtered[row], pinned: true)
        reload()
    }

    @objc func ctxUnpin(_ sender: Any?) {
        let row = listView.selectedRow
        guard row >= 0, row < filtered.count else { return }
        Store.shared.setPinned(filtered[row], pinned: false)
        reload()
    }

    @objc func ctxDelete(_ sender: Any?) {
        let row = listView.selectedRow
        guard row >= 0, row < filtered.count else { return }
        Store.shared.delete(filtered[row])
        reload()
    }

    @objc func deleteRow(_ sender: NSButton) {
        let row = sender.tag
        guard row < filtered.count else { return }
        Store.shared.delete(filtered[row])
        reload()
    }

    @objc func rowDoubleClicked(_ sender: NSTableView) {
        let row = sender.clickedRow
        guard row >= 0, row < filtered.count else { return }
        let item = filtered[row]
        if item.isImage, let f = item.imageFile,
           let img = NSImage(contentsOf: Store.shared.imagesDirectory.appendingPathComponent(f)) {
            showImagePreview(img)
            return
        }
        ClipboardManager.shared.writeToPasteboard(item)
        NSApp.activate(ignoringOtherApps: true)
        copiedNotify("已复制，可直接粘贴 (⌘V)")
        closeIfNeeded()
    }

    // MARK: 键盘快捷键操作

    func quickPaste(at index: Int) {
        guard index < filtered.count else { return }
        ClipboardManager.shared.writeToPasteboard(filtered[index])
        copiedNotify("已复制 #\(index + 1)，可直接粘贴 (⌘V)")
        closeIfNeeded()
    }

    func copySelected() {
        let rows = listView.selectedRowIndexes.compactMap { $0 < filtered.count ? filtered[$0] : nil }
        guard !rows.isEmpty else { return }
        if rows.count == 1 {
            ClipboardManager.shared.writeToPasteboard(rows[0])
            copiedNotify("已复制，可直接粘贴 (⌘V)")
        } else {
            // 多选批量粘贴
            ClipboardManager.shared.writeItemsToPasteboard(rows)
            copiedNotify("已批量复制 \(rows.count) 项，可直接粘贴 (⌘V)")
        }
        closeIfNeeded()
    }

    func selectAll() {
        listView.selectAll(nil)
    }

    func deleteSelected() {
        let rows = listView.selectedRowIndexes.compactMap { $0 < filtered.count ? filtered[$0] : nil }
        guard !rows.isEmpty else { return }
        for it in rows { Store.shared.delete(it) }
        reload()
    }

    private func closeIfNeeded() {
        if let appDel = NSApp.delegate as? AppDelegate { appDel.closePopover(nil) }
    }

    private func copiedNotify(_ text: String) {
        let n = NSUserNotification()
        n.title = "CopyBoard"
        n.informativeText = text
        NSUserNotificationCenter.default.deliver(n)
    }
}

// MARK: - main

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
