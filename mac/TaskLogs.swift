import AppKit
import Foundation

// MARK: - Models & Constants

private let appDisplayName = "TaskLogs"
private let compactSize = NSSize(width: 184, height: 44)
private let expandedWidth: CGFloat = 364
private let taskButtonHeight: CGFloat = 46
private let taskButtonSpacing: CGFloat = 10
private let stopButtonHeight: CGFloat = 44

private struct TaskPalette {
    let base: NSColor
    let hover: NSColor
    let border: NSColor
}

private let taskPalettes: [TaskPalette] = [
    // 統一された自然なホワイト基調
    TaskPalette(
        base: NSColor(calibratedRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.94),
        hover: NSColor(calibratedRed: 0.945, green: 0.96, blue: 0.98, alpha: 1.0),
        border: NSColor(calibratedRed: 0.80, green: 0.84, blue: 0.89, alpha: 0.88)
    ),
]
private let csvHeaders = [
    "client_id", "date", "user", "task", "memo",
    "start_time", "end_time", "duration_seconds", "duration_minutes", "saved_at",
]

struct TaskConfig: Codable {
    var gasUrl: String
    var sheetUrl: String?
    var userName: String
    var tasks: [String]
    var tasksUpdatedAt: Double?
    var collapseDelayMs: Int
    var posX: Double?
    var posY: Double?
    var minLogSeconds: Int
    var showMenuBarTimer: Bool
    var showFloatingWidget: Bool

    enum CodingKeys: String, CodingKey {
        case gasUrl = "gas_url"
        case sheetUrl = "sheet_url"
        case userName = "user_name"
        case tasks
        case tasksUpdatedAt = "tasks_updated_at"
        case collapseDelayMs = "collapse_delay_ms"
        case posX = "pos_x"
        case posY = "pos_y"
        case minLogSeconds = "min_log_seconds"
        case showMenuBarTimer = "show_menu_bar_timer"
        case showFloatingWidget = "show_floating_widget"
    }

    static let defaultValue = TaskConfig(
        gasUrl: "",
        sheetUrl: nil,
        userName: "担当者名",
        tasks: [
            "よろず朝会",
            "デスクワーク",
            "電話対応",
            "メール対応",
            "相談対応",
            "ミーティング",
            "その他",
        ],
        tasksUpdatedAt: nil,
        collapseDelayMs: 500,
        posX: nil,
        posY: nil,
        minLogSeconds: 1,
        showMenuBarTimer: true,
        showFloatingWidget: true
    )
}

struct TaskRecord: Codable, Sendable {
    let clientId: String
    let date: String
    let user: String
    let task: String
    let memo: String
    let startTime: String
    let endTime: String
    let durationSeconds: Int
    let durationMinutes: Double
    let savedAt: String

    enum CodingKeys: String, CodingKey {
        case clientId = "client_id"
        case date
        case user
        case task
        case memo
        case startTime = "start_time"
        case endTime = "end_time"
        case durationSeconds = "duration_seconds"
        case durationMinutes = "duration_minutes"
        case savedAt = "saved_at"
    }
}

struct GasPostPayload: Codable, Sendable {
    let records: [TaskRecord]
}

struct GasTasksPayload: Codable, Sendable {
    let action: String
    let tasks: [String]
    let tasksUpdatedAt: Double

    enum CodingKeys: String, CodingKey {
        case action
        case tasks
        case tasksUpdatedAt = "tasks_updated_at"
    }
}

struct GasResponse: Decodable {
    let status: String?
    let message: String?
    let savedCount: Int?
    let acceptedIds: [String]?
    let spreadsheetUrl: String?
    let tasks: [String]?
    let tasksUpdatedAt: Double?

    enum CodingKeys: String, CodingKey {
        case status
        case message
        case savedCount = "saved_count"
        case acceptedIds = "accepted_ids"
        case spreadsheetUrl = "spreadsheet_url"
        case tasks
        case tasksUpdatedAt = "tasks_updated_at"
    }
}

// MARK: - Helpers

private func formatElapsed(_ seconds: Int, alwaysHMS: Bool = false) -> String {
    let sec = max(0, seconds)
    let h = sec / 3600
    let m = (sec % 3600) / 60
    let s = sec % 60
    if alwaysHMS || h > 0 {
        return String(format: "%02d:%02d:%02d", h, m, s)
    }
    return String(format: "%02d:%02d", m, s)
}

private func elideText(_ text: String, maxChars: Int) -> String {
    if text.count <= maxChars { return text }
    return String(text.prefix(maxChars - 1)) + "…"
}

private func csvEscape(_ value: String) -> String {
    if value.contains(",") || value.contains("\"") || value.contains("\n") {
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return value
}

private func parseCSVLine(_ line: String) -> [String] {
    var fields: [String] = []
    var current = ""
    var inQuotes = false
    var iterator = line.makeIterator()
    while let ch = iterator.next() {
        if inQuotes {
            if ch == "\"" {
                // Simple quote handling sufficient for our generated CSV
                if let next = iterator.next() {
                    if next == "\"" {
                        current.append("\"")
                    } else if next == "," {
                        inQuotes = false
                        fields.append(current)
                        current = ""
                    } else {
                        inQuotes = false
                        current.append(next)
                    }
                } else {
                    inQuotes = false
                }
            } else {
                current.append(ch)
            }
        } else {
            if ch == "," {
                fields.append(current)
                current = ""
            } else if ch == "\"" {
                inQuotes = true
            } else {
                current.append(ch)
            }
        }
    }
    fields.append(current)
    return fields
}

private func makeDateFormatter(_ format: String) -> DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone.current
    f.dateFormat = format
    return f
}

private func normalizeHttpURL(_ raw: String) -> URL? {
    var s = raw
    // Remove zero-width / BOM characters
    for ch in ["\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}"] {
        s = s.replacingOccurrences(of: ch, with: "")
    }
    // Trim whitespace/newlines and surrounding quotes
    let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”「」"))
    s = s.trimmingCharacters(in: trimSet)
    // Normalize common full-width URL punctuation
    s = s.replacingOccurrences(of: "：", with: ":")
        .replacingOccurrences(of: "／", with: "/")
        .replacingOccurrences(of: "．", with: ".")
        .replacingOccurrences(of: "　", with: "")
    // Remove accidental embedded whitespace/newlines from copy-paste
    s = s.components(separatedBy: .whitespacesAndNewlines).joined()
    guard !s.isEmpty else { return nil }

    let lower = s.lowercased()
    if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
        if s.contains(".") && !s.contains("://") {
            s = "https://" + s
        } else {
            return nil
        }
    }

    guard let url = URL(string: s),
          let scheme = url.scheme?.lowercased(),
          (scheme == "http" || scheme == "https"),
          let host = url.host,
          !host.isEmpty
    else {
        return nil
    }
    return url
}

private let dateFmt = makeDateFormatter("yyyy/MM/dd")
private let timeFmt = makeDateFormatter("HH:mm:ss")
private let dateTimeFmt = makeDateFormatter("yyyy/MM/dd HH:mm:ss")

// MARK: - Storage & Session Manager

@MainActor
final class TaskStore {
    let dataDir: URL
    let configURL: URL
    let queueURL: URL
    let historyURL: URL

    var config: TaskConfig
    var currentTask: String?
    var currentStart: Date?
    var currentMemo: String = ""

    private var todayStr: String
    private var todayCompletedSeconds: Int = 0
    private var isSyncing = false
    private var lastTasksPullDate: Date = .distantPast

    var onStateChanged: (() -> Void)?
    var onSyncStatusChanged: ((Bool, String, Int) -> Void)?
    var onTasksUpdated: (() -> Void)?

    var isRunning: Bool {
        currentTask != nil && currentStart != nil
    }

    init() {
        self.dataDir = TaskStore.resolveDataDirectory()
        self.configURL = dataDir.appendingPathComponent("config.json")
        self.queueURL = dataDir.appendingPathComponent("pending_queue.json")
        self.historyURL = dataDir.appendingPathComponent("logs_history.csv")

        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        self.config = TaskStore.loadConfig(from: configURL)
        self.todayStr = dateFmt.string(from: Date())
        self.todayCompletedSeconds = loadTodaySecondsFromCSV(today: todayStr)
    }

    private static func resolveDataDirectory() -> URL {
        let fm = FileManager.default
        // .../TaskLogs/mac/TaskLogs.app -> 2階層上の開発フォルダを優先使用
        let macDir = Bundle.main.bundleURL.deletingLastPathComponent()
        let projectDir = macDir.deletingLastPathComponent()
        let swiftSource = macDir.appendingPathComponent("TaskLogs.swift")
        let pythonSource = projectDir.appendingPathComponent("tasklogs.py")
        if (fm.fileExists(atPath: swiftSource.path) || fm.fileExists(atPath: pythonSource.path)),
           fm.isWritableFile(atPath: projectDir.path) {
            return projectDir
        }
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("TaskLogs", isDirectory: true)
    }

    private static func loadConfig(from url: URL) -> TaskConfig {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(TaskConfig.self, from: data)
        else {
            let def = TaskConfig.defaultValue
            if let encoded = try? JSONEncoder.pretty.encode(def) {
                try? encoded.write(to: url, options: .atomic)
            }
            return def
        }
        var cfg = decoded
        cfg.tasks = cfg.tasks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if cfg.tasks.isEmpty {
            cfg.tasks = TaskConfig.defaultValue.tasks
        }
        cfg.collapseDelayMs = max(100, min(5000, cfg.collapseDelayMs))
        cfg.minLogSeconds = max(0, cfg.minLogSeconds)
        return cfg
    }

    func saveConfig() {
        if let data = try? JSONEncoder.pretty.encode(config) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    private func refreshDayIfNeeded(now: Date) {
        let str = dateFmt.string(from: now)
        if str != todayStr {
            todayStr = str
            todayCompletedSeconds = loadTodaySecondsFromCSV(today: str)
        }
    }

    func currentElapsedSeconds(now: Date = Date()) -> Int {
        guard let start = currentStart else { return 0 }
        return max(0, Int(now.timeIntervalSince(start)))
    }

    func todayTotalSeconds(now: Date = Date()) -> Int {
        refreshDayIfNeeded(now: now)
        return todayCompletedSeconds + currentElapsedSeconds(now: now)
    }

    func startOrSwitch(taskName: String, memo: String) {
        let trimmedTask = taskName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTask.isEmpty else { return }

        let now = Date()
        refreshDayIfNeeded(now: now)

        if currentTask == trimmedTask && currentStart != nil {
            currentMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
            onStateChanged?()
            return
        }

        let finished = isRunning ? finalizeCurrent(endDate: now, memoOverride: memo) : nil
        currentTask = trimmedTask
        currentStart = now
        currentMemo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        onStateChanged?()

        if finished != nil {
            syncAsync()
        }
    }

    func stop(memo: String? = nil, syncAfter: Bool = true) {
        guard isRunning else { return }
        let now = Date()
        refreshDayIfNeeded(now: now)
        let finished = finalizeCurrent(endDate: now, memoOverride: memo)
        onStateChanged?()

        if syncAfter && finished != nil {
            syncAsync()
        }
    }

    private func finalizeCurrent(endDate: Date, memoOverride: String?) -> TaskRecord? {
        guard let task = currentTask, let start = currentStart else { return nil }
        let finalMemo = (memoOverride ?? currentMemo).trimmingCharacters(in: .whitespacesAndNewlines)

        currentTask = nil
        currentStart = nil
        currentMemo = ""

        let durationSecDouble = max(0, endDate.timeIntervalSince(start))
        if durationSecDouble < Double(config.minLogSeconds) {
            return nil
        }

        let durationSec = Int(durationSecDouble.rounded())
        let durationMin = (durationSecDouble / 60.0 * 100.0).rounded() / 100.0

        let record = TaskRecord(
            clientId: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            date: dateFmt.string(from: start),
            user: config.userName.trimmingCharacters(in: .whitespacesAndNewlines),
            task: task,
            memo: finalMemo,
            startTime: timeFmt.string(from: start),
            endTime: timeFmt.string(from: endDate),
            durationSeconds: durationSec,
            durationMinutes: durationMin,
            savedAt: dateTimeFmt.string(from: endDate)
        )

        if record.date == todayStr {
            todayCompletedSeconds += durationSec
        }

        appendHistoryCSV(record)
        enqueuePending(record)
        return record
    }

    private func appendHistoryCSV(_ record: TaskRecord) {
        let needsHeader = !FileManager.default.fileExists(atPath: historyURL.path)
            || ((try? FileManager.default.attributesOfItem(atPath: historyURL.path)[.size] as? Int) ?? 0) == 0

        var chunk = ""
        if needsHeader {
            chunk += "\u{FEFF}" + csvHeaders.joined(separator: ",") + "\n"
        }
        let row = [
            record.clientId,
            record.date,
            record.user,
            record.task,
            record.memo,
            record.startTime,
            record.endTime,
            String(record.durationSeconds),
            String(format: "%.2f", record.durationMinutes),
            record.savedAt,
        ].map(csvEscape).joined(separator: ",")
        chunk += row + "\n"

        guard let data = chunk.data(using: .utf8) else { return }
        if needsHeader {
            try? data.write(to: historyURL, options: .atomic)
        } else if let handle = try? FileHandle(forWritingTo: historyURL) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        }
    }

    private func loadTodaySecondsFromCSV(today: String) -> Int {
        guard let content = try? String(contentsOf: historyURL, encoding: .utf8) else { return 0 }
        let clean = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content
        let lines = clean.split(whereSeparator: \.isNewline)
        guard lines.count > 1 else { return 0 }

        var total = 0
        for line in lines.dropFirst() {
            let cols = parseCSVLine(String(line))
            if cols.count >= 8 && cols[1] == today {
                total += Int(Double(cols[7]) ?? 0)
            }
        }
        return total
    }

    func pendingRecords() -> [TaskRecord] {
        guard let data = try? Data(contentsOf: queueURL),
              let records = try? JSONDecoder().decode([TaskRecord].self, from: data)
        else { return [] }
        return records
    }

    func pendingCount() -> Int {
        pendingRecords().count
    }

    private func enqueuePending(_ record: TaskRecord) {
        var queue = pendingRecords()
        queue.append(record)
        if let data = try? JSONEncoder.pretty.encode(queue) {
            try? data.write(to: queueURL, options: .atomic)
        }
    }

    private func removeAcceptedIds(_ ids: Set<String>) -> Int {
        let remaining = pendingRecords().filter { !ids.contains($0.clientId) }
        if let data = try? JSONEncoder.pretty.encode(remaining) {
            try? data.write(to: queueURL, options: .atomic)
        }
        return remaining.count
    }

    func syncAsync(timeout: TimeInterval = 12) {
        guard !isSyncing else { return }
        let pending = pendingRecords()
        guard !pending.isEmpty else {
            onSyncStatusChanged?(true, "未送信データなし", 0)
            return
        }
        guard let url = normalizeHttpURL(config.gasUrl) else {
            onSyncStatusChanged?(false, "GAS URL未設定（ローカル保存済み）", pending.count)
            return
        }

        isSyncing = true
        let payload = GasPostPayload(records: pending)
        let sentIds = Set(pending.map(\.clientId))

        guard let body = try? JSONEncoder().encode(payload) else {
            isSyncing = false
            return
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSyncing = false

                if let error {
                    self.onSyncStatusChanged?(false, "通信エラー: \(error.localizedDescription)", self.pendingCount())
                    return
                }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data,
                      let decoded = try? JSONDecoder().decode(GasResponse.self, from: data)
                else {
                    self.onSyncStatusChanged?(false, "GAS応答エラー（デプロイ設定を確認）", self.pendingCount())
                    return
                }

                if decoded.status != "ok" {
                    let msg = decoded.message ?? "GAS側エラー"
                    self.onSyncStatusChanged?(false, "送信失敗: \(msg)", self.pendingCount())
                    return
                }

                self.captureSheetUrl(decoded.spreadsheetUrl)
                _ = self.applyRemoteTasks(decoded.tasks, updatedAt: decoded.tasksUpdatedAt)

                let accepted = Set(decoded.acceptedIds ?? Array(sentIds))
                let remaining = self.removeAcceptedIds(accepted.isEmpty ? sentIds : accepted)
                let savedCount = decoded.savedCount ?? pending.count
                self.onSyncStatusChanged?(true, "送信完了 (\(savedCount)件)", remaining)
            }
        }.resume()
    }

    func captureSheetUrl(_ rawUrl: String?) {
        guard let rawUrl else { return }
        let cleaned = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return }
        if config.sheetUrl != cleaned {
            config.sheetUrl = cleaned
            saveConfig()
        }
    }

    @discardableResult
    func applyRemoteTasks(_ remoteTasks: [String]?, updatedAt: Double?) -> Bool {
        guard let remoteTasks, let ts = updatedAt, ts > 0 else { return false }
        let cleaned = remoteTasks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return false }
        let localTs = config.tasksUpdatedAt ?? 0
        guard ts > localTs else { return false }

        config.tasks = cleaned
        config.tasksUpdatedAt = ts
        saveConfig()
        onTasksUpdated?()
        return true
    }

    func pushTasksAsync(tasks: [String], updatedAt: Double, timeout: TimeInterval = 10) {
        guard let url = normalizeHttpURL(config.gasUrl) else { return }

        let payload = GasTasksPayload(action: "update_tasks", tasks: tasks, tasksUpdatedAt: updatedAt)
        guard let body = try? JSONEncoder().encode(payload) else { return }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            Task { @MainActor [weak self] in
                guard let self, error == nil,
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data,
                      let decoded = try? JSONDecoder().decode(GasResponse.self, from: data),
                      decoded.status == "ok"
                else { return }
                self.captureSheetUrl(decoded.spreadsheetUrl)
                _ = self.applyRemoteTasks(decoded.tasks, updatedAt: decoded.tasksUpdatedAt)
            }
        }.resume()
    }

    func pullTasksAsync(force: Bool = false, timeout: TimeInterval = 8) {
        guard let url = normalizeHttpURL(config.gasUrl) else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastTasksPullDate) < 15.0 { return }
        lastTasksPullDate = now

        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: timeout)) { [weak self] data, response, error in
            Task { @MainActor [weak self] in
                guard let self, error == nil,
                      let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let data,
                      let decoded = try? JSONDecoder().decode(GasResponse.self, from: data),
                      decoded.status == "ok"
                else { return }
                self.captureSheetUrl(decoded.spreadsheetUrl)
                _ = self.applyRemoteTasks(decoded.tasks, updatedAt: decoded.tasksUpdatedAt)
            }
        }.resume()
    }

    func syncBlockingOnQuit(timeout: TimeInterval = 4.0) {
        let pending = pendingRecords()
        guard !pending.isEmpty, let url = normalizeHttpURL(config.gasUrl) else { return }

        let payload = GasPostPayload(records: pending)
        let sentIds = Set(pending.map(\.clientId))
        guard let body = try? JSONEncoder().encode(payload) else { return }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var accepted: Set<String>?
        }
        let box = Box()

        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { sem.signal() }
            guard error == nil,
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let data,
                  let decoded = try? JSONDecoder().decode(GasResponse.self, from: data),
                  decoded.status == "ok"
            else { return }
            let ids = Set(decoded.acceptedIds ?? Array(sentIds))
            box.accepted = ids.isEmpty ? sentIds : ids
        }.resume()

        _ = sem.wait(timeout: .now() + timeout)
        if let accepted = box.accepted {
            _ = removeAcceptedIds(accepted)
        }
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }
}

// MARK: - Non-activating Floating Panel

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
    }
}

// MARK: - Custom Styled Button

final class PillButton: NSButton {
    var baseColor: NSColor = NSColor(white: 1.0, alpha: 0.08)
    var hoverColor: NSColor = NSColor(white: 1.0, alpha: 0.16)
    var textColor: NSColor = .white
    var cornerRadius: CGFloat = 8
    var borderColor: NSColor = NSColor(white: 1.0, alpha: 0.12)
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .rounded
        wantsLayer = true
        font = .systemFont(ofSize: 12, weight: .medium)
        updateAppearance()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateAppearance()
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateAppearance()
        super.mouseExited(with: event)
    }

    func updateAppearance() {
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.backgroundColor = (isEnabled ? (isHovered ? hoverColor : baseColor) : NSColor(calibratedRed: 0.94, green: 0.96, blue: 0.98, alpha: 0.65)).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = (isEnabled ? borderColor : NSColor(calibratedRed: 0.85, green: 0.89, blue: 0.93, alpha: 0.8)).cgColor

        let effectiveText = isEnabled ? textColor : NSColor(calibratedRed: 0.58, green: 0.64, blue: 0.72, alpha: 0.85)
        if image != nil {
            contentTintColor = effectiveText
            attributedTitle = NSAttributedString(string: "")
            return
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .foregroundColor: effectiveText,
                .font: font ?? NSFont.systemFont(ofSize: 12, weight: .medium),
                .paragraphStyle: style,
            ]
        )
    }
}

// MARK: - Root Container View (Glass Effect + Hover + Drag)

@MainActor
final class WidgetContainerView: NSVisualEffectView {
    var onHoverEntered: (() -> Void)?
    var onHoverExited: (() -> Void)?
    var onDragBegan: (() -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private var dragStartScreenPoint: NSPoint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .popover
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .aqua)
        wantsLayer = true
        layer?.cornerRadius = 22
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.985, green: 0.99, blue: 0.996, alpha: 0.92).cgColor
        layer?.borderWidth = 1.2
        layer?.borderColor = NSColor(calibratedRed: 0.80, green: 0.84, blue: 0.89, alpha: 0.88).cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingAreaRef { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverEntered?()
        super.mouseEntered(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverExited?()
        super.mouseExited(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        dragStartScreenPoint = NSEvent.mouseLocation
        onDragBegan?()
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartScreenPoint else { return }
        let current = NSEvent.mouseLocation
        let delta = NSPoint(x: current.x - start.x, y: current.y - start.y)
        dragStartScreenPoint = current
        onDragMoved?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartScreenPoint = nil
        onDragEnded?()
        super.mouseUp(with: event)
    }

    func setActiveBorder(_ active: Bool, expanded: Bool) {
        layer?.cornerRadius = expanded ? 20 : 22
        layer?.backgroundColor = active
            ? NSColor(calibratedRed: 0.955, green: 0.995, blue: 0.98, alpha: 0.94).cgColor
            : NSColor(calibratedRed: 0.985, green: 0.99, blue: 0.996, alpha: 0.92).cgColor
        layer?.borderColor = active
            ? NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 0.72).cgColor
            : NSColor(calibratedRed: 0.80, green: 0.84, blue: 0.89, alpha: 0.88).cgColor
    }
}

// MARK: - Task Editor Window Controller

@MainActor
final class TaskEditorWindowController: NSWindowController, NSWindowDelegate {
    private let store: TaskStore
    private let onSaved: () -> Void
    var onCloseCallback: (() -> Void)?

    private let tasksTextView = NSTextView()
    private let newItemField = NSTextField()
    private let statusLabel = NSTextField(labelWithString: "")

    init(store: TaskStore, onSaved: @escaping () -> Void) {
        self.store = store
        self.onSaved = onSaved

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 390),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "TaskLogs 項目を編集"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
        buildUI()
        populate()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])

        let headerLabel = NSTextField(labelWithString: "タスク項目一覧（1行に1項目）")
        headerLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        root.addArrangedSubview(headerLabel)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 210).isActive = true
        tasksTextView.isRichText = false
        tasksTextView.allowsUndo = true
        tasksTextView.font = .systemFont(ofSize: 13.5)
        tasksTextView.textContainerInset = NSSize(width: 6, height: 6)
        tasksTextView.autoresizingMask = [.width]
        scroll.documentView = tasksTextView
        root.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let addRow = NSStackView()
        addRow.orientation = .horizontal
        addRow.spacing = 8
        newItemField.placeholderString = "新しい項目名を追加..."
        newItemField.font = .systemFont(ofSize: 13)
        newItemField.translatesAutoresizingMaskIntoConstraints = false
        newItemField.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let addBtn = NSButton(title: "＋ 追加", target: self, action: #selector(addItem))
        addBtn.bezelStyle = .rounded
        addBtn.controlSize = .large
        addRow.addArrangedSubview(newItemField)
        addRow.addArrangedSubview(addBtn)
        root.addArrangedSubview(addRow)
        addRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        root.addArrangedSubview(statusLabel)
        statusLabel.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 10
        let spacer = NSView()
        let cancelBtn = NSButton(title: "キャンセル", target: self, action: #selector(cancel))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = .large
        cancelBtn.keyEquivalent = "\u{1b}"
        let saveBtn = NSButton(title: "保存", target: self, action: #selector(save))
        saveBtn.bezelStyle = .rounded
        saveBtn.controlSize = .large
        saveBtn.keyEquivalent = "\r"
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(cancelBtn)
        footer.addArrangedSubview(saveBtn)
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    func populate() {
        tasksTextView.string = store.config.tasks.joined(separator: "\n")
        newItemField.stringValue = ""
        statusLabel.stringValue = "並び順・名前・追加・削除をそのまま反映できます（Escで閉じる）。"
        statusLabel.textColor = .secondaryLabelColor
    }

    @objc private func addItem() {
        let trimmed = newItemField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let current = tasksTextView.string.trimmingCharacters(in: .newlines)
        tasksTextView.string = current.isEmpty ? trimmed : (current + "\n" + trimmed)
        newItemField.stringValue = ""
    }

    @objc private func save() {
        let tasks = tasksTextView.string
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tasks.isEmpty else {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = "タスク区分を1つ以上入力してください。"
            return
        }
        let nowTs = Date().timeIntervalSince1970 * 1000.0
        store.config.tasks = tasks
        store.config.tasksUpdatedAt = nowTs
        store.saveConfig()
        store.pushTasksAsync(tasks: tasks, updatedAt: nowTs)
        onSaved()
        close()
    }

    @objc private func cancel() {
        close()
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    func windowWillClose(_ notification: Notification) {
        onCloseCallback?()
    }
}

// MARK: - Settings Window Controller

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let store: TaskStore
    private let onSaved: () -> Void
    var onCloseCallback: (() -> Void)?

    private let urlField = NSTextField()
    private let sheetUrlField = NSTextField()
    private let userField = NSTextField()
    private let delayField = NSTextField()
    private let tasksTextView = NSTextView()
    private let menuTimerCheckbox = NSButton(checkboxWithTitle: "メニューバーに経過時間を表示", target: nil, action: nil)
    private let showWidgetCheckbox = NSButton(checkboxWithTitle: "フローティングウィジェットを表示", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")

    init(store: TaskStore, onSaved: @escaping () -> Void) {
        self.store = store
        self.onSaved = onSaved

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 590),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "TaskLogs 設定"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
        buildUI()
        populate()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func configureField(_ field: NSTextField, placeholder: String? = nil) {
        if let placeholder { field.placeholderString = placeholder }
        field.font = .systemFont(ofSize: 13)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.heightAnchor.constraint(equalToConstant: 32).isActive = true
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])

        // GAS URL
        let urlLabel = NSTextField(labelWithString: "GAS WebアプリURL")
        urlLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let urlRow = NSStackView()
        urlRow.orientation = .horizontal
        urlRow.spacing = 10
        configureField(urlField, placeholder: "https://script.google.com/macros/s/.../exec")
        let testBtn = NSButton(title: "接続テスト", target: self, action: #selector(testConnection))
        testBtn.bezelStyle = .rounded
        testBtn.controlSize = .large
        urlRow.addArrangedSubview(urlField)
        urlRow.addArrangedSubview(testBtn)
        urlRow.translatesAutoresizingMaskIntoConstraints = false

        root.addArrangedSubview(urlLabel)
        root.addArrangedSubview(urlRow)
        urlRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Spreadsheet URL
        let sheetLabel = NSTextField(labelWithString: "スプレッドシートURL（自動取得／手動設定可）")
        sheetLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let sheetRow = NSStackView()
        sheetRow.orientation = .horizontal
        sheetRow.spacing = 10
        configureField(sheetUrlField, placeholder: "https://docs.google.com/spreadsheets/d/...")
        let openSheetBtn = NSButton(title: "シートを開く", target: self, action: #selector(openSheet))
        openSheetBtn.bezelStyle = .rounded
        openSheetBtn.controlSize = .large
        sheetRow.addArrangedSubview(sheetUrlField)
        sheetRow.addArrangedSubview(openSheetBtn)
        sheetRow.translatesAutoresizingMaskIntoConstraints = false

        root.addArrangedSubview(sheetLabel)
        root.addArrangedSubview(sheetRow)
        sheetRow.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // User & Delay row
        let row2 = NSStackView()
        row2.orientation = .horizontal
        row2.spacing = 16
        row2.distribution = .fillEqually

        let userStack = NSStackView()
        userStack.orientation = .vertical
        userStack.alignment = .leading
        userStack.spacing = 6
        let uLabel = NSTextField(labelWithString: "担当者名")
        uLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        configureField(userField)
        userStack.addArrangedSubview(uLabel)
        userStack.addArrangedSubview(userField)
        userField.widthAnchor.constraint(equalTo: userStack.widthAnchor).isActive = true

        let delayStack = NSStackView()
        delayStack.orientation = .vertical
        delayStack.alignment = .leading
        delayStack.spacing = 6
        let dLabel = NSTextField(labelWithString: "自動格納までの時間 (ms)")
        dLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        configureField(delayField)
        delayStack.addArrangedSubview(dLabel)
        delayStack.addArrangedSubview(delayField)
        delayField.widthAnchor.constraint(equalTo: delayStack.widthAnchor).isActive = true

        row2.addArrangedSubview(userStack)
        row2.addArrangedSubview(delayStack)
        root.addArrangedSubview(row2)
        row2.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Checkboxes
        menuTimerCheckbox.font = .systemFont(ofSize: 13)
        showWidgetCheckbox.font = .systemFont(ofSize: 13)
        root.addArrangedSubview(menuTimerCheckbox)
        root.addArrangedSubview(showWidgetCheckbox)

        // Tasks list
        let tLabel = NSTextField(labelWithString: "タスク区分一覧（1行に1項目）")
        tLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        root.addArrangedSubview(tLabel)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 170).isActive = true
        tasksTextView.isRichText = false
        tasksTextView.allowsUndo = true
        tasksTextView.font = .systemFont(ofSize: 13.5)
        tasksTextView.textContainerInset = NSSize(width: 6, height: 6)
        tasksTextView.autoresizingMask = [.width]
        scroll.documentView = tasksTextView
        root.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Status label
        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 3
        root.addArrangedSubview(statusLabel)
        statusLabel.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // Footer buttons
        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.spacing = 10

        let openFolderBtn = NSButton(title: "データフォルダを開く", target: self, action: #selector(openDataFolder))
        openFolderBtn.bezelStyle = .rounded
        openFolderBtn.controlSize = .large
        let spacer = NSView()
        let cancelBtn = NSButton(title: "キャンセル", target: self, action: #selector(cancel))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = .large
        cancelBtn.keyEquivalent = "\u{1b}"
        let saveBtn = NSButton(title: "保存", target: self, action: #selector(save))
        saveBtn.bezelStyle = .rounded
        saveBtn.controlSize = .large
        saveBtn.keyEquivalent = "\r"

        footer.addArrangedSubview(openFolderBtn)
        footer.addArrangedSubview(spacer)
        footer.addArrangedSubview(cancelBtn)
        footer.addArrangedSubview(saveBtn)
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
    }

    func populate() {
        urlField.stringValue = store.config.gasUrl
        sheetUrlField.stringValue = store.config.sheetUrl ?? ""
        userField.stringValue = store.config.userName
        delayField.stringValue = String(store.config.collapseDelayMs)
        tasksTextView.string = store.config.tasks.joined(separator: "\n")
        menuTimerCheckbox.state = store.config.showMenuBarTimer ? .on : .off
        showWidgetCheckbox.state = store.config.showFloatingWidget ? .on : .off
        statusLabel.stringValue = "設定・CSV保存先: \(store.dataDir.path)（Escで閉じる）"
        statusLabel.textColor = .secondaryLabelColor
    }

    func showSheetUrlHint() {
        statusLabel.textColor = .systemOrange
        statusLabel.stringValue = "「接続テスト」を実行するか、スプレッドシートURLを入力して保存してください。"
        window?.makeFirstResponder(sheetUrlField)
    }

    @objc private func openSheet() {
        let raw = sheetUrlField.stringValue
        guard let url = normalizeHttpURL(raw) else {
            showSheetUrlHint()
            return
        }
        sheetUrlField.stringValue = url.absoluteString
        store.captureSheetUrl(url.absoluteString)
        NSWorkspace.shared.open(url)
    }

    @objc private func openDataFolder() {
        NSWorkspace.shared.open(store.dataDir)
    }

    @objc private func testConnection() {
        let raw = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = "URLを入力してからテストしてください。"
            return
        }
        guard let url = normalizeHttpURL(raw) else {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = "URL形式が正しくありません。https://script.google.com/macros/s/.../exec を入力してください。"
            return
        }
        if urlField.stringValue != url.absoluteString {
            urlField.stringValue = url.absoluteString
        }
        statusLabel.textColor = .systemBlue
        statusLabel.stringValue = "接続確認中..."

        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 10)) { [weak self] data, response, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.statusLabel.textColor = .systemRed
                    if let urlErr = error as? URLError, urlErr.code == .unsupportedURL {
                        self.statusLabel.stringValue = "未対応のURLです。https:// で始まり /exec で終わる GAS ウェブアプリ URL か確認してください。"
                    } else {
                        self.statusLabel.stringValue = "接続エラー: \(error.localizedDescription)"
                    }
                    return
                }
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
                guard (200..<300).contains(statusCode), let data else {
                    self.statusLabel.textColor = .systemOrange
                    if url.path.hasSuffix("/dev") {
                        self.statusLabel.stringValue = "HTTP \(statusCode): 末尾が /dev です。本番デプロイの /exec URL を使用してください。"
                    } else {
                        self.statusLabel.stringValue = "HTTP \(statusCode): デプロイ設定（アクセスできるユーザー: 全員）とURLを確認してください。"
                    }
                    return
                }
                guard let decoded = try? JSONDecoder().decode(GasResponse.self, from: data) else {
                    let text = String(data: data, encoding: .utf8)?.lowercased() ?? ""
                    self.statusLabel.textColor = .systemOrange
                    if text.contains("accounts.google.com") || text.contains("<!doctype html") || text.contains("<html") {
                        self.statusLabel.stringValue = "認証画面(HTML)が返されました。GASデプロイの「アクセスできるユーザー」を「全員」にして新バージョンで再デプロイしてください。"
                    } else {
                        self.statusLabel.stringValue = "JSON形式ではない応答です（HTTP \(statusCode)）。GASデプロイ設定を確認してください。"
                    }
                    return
                }
                guard decoded.status == "ok" else {
                    self.statusLabel.textColor = .systemOrange
                    let msg = decoded.message ?? "不明な応答"
                    self.statusLabel.stringValue = "GASエラー応答: \(msg)"
                    return
                }
                let tasksUpdated = self.store.applyRemoteTasks(decoded.tasks, updatedAt: decoded.tasksUpdatedAt)
                if tasksUpdated {
                    self.tasksTextView.string = self.store.config.tasks.joined(separator: "\n")
                }
                if let sheetUrl = decoded.spreadsheetUrl, !sheetUrl.isEmpty {
                    self.store.captureSheetUrl(sheetUrl)
                    self.sheetUrlField.stringValue = sheetUrl
                    self.statusLabel.textColor = .systemGreen
                    self.statusLabel.stringValue = tasksUpdated
                        ? "接続成功: シートURLと最新の項目一覧を同期しました。"
                        : "接続成功: GAS Webアプリは正常です（シートURLも自動取得しました）。"
                } else {
                    self.statusLabel.textColor = .systemGreen
                    self.statusLabel.stringValue = tasksUpdated
                        ? "接続成功: 最新の項目一覧を同期しました。"
                        : "接続成功: GAS Webアプリは正常に応答しています。"
                }
            }
        }.resume()
    }

    @objc private func save() {
        let tasks = tasksTextView.string
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tasks.isEmpty else {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = "タスク区分を1つ以上入力してください。"
            return
        }

        let tasksChanged = (tasks != store.config.tasks)
        let nowTs = Date().timeIntervalSince1970 * 1000.0
        let rawGas = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        store.config.gasUrl = normalizeHttpURL(rawGas)?.absoluteString ?? rawGas
        let rawSheet = sheetUrlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        store.config.sheetUrl = rawSheet.isEmpty ? nil : (normalizeHttpURL(rawSheet)?.absoluteString ?? rawSheet)
        store.config.userName = userField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        store.config.tasks = tasks
        if tasksChanged {
            store.config.tasksUpdatedAt = nowTs
        }
        store.config.collapseDelayMs = max(100, min(5000, Int(delayField.stringValue) ?? 500))
        store.config.showMenuBarTimer = (menuTimerCheckbox.state == .on)
        store.config.showFloatingWidget = (showWidgetCheckbox.state == .on)
        store.saveConfig()

        onSaved()
        if tasksChanged && !store.config.gasUrl.isEmpty {
            store.pushTasksAsync(tasks: tasks, updatedAt: nowTs)
        }
        if store.pendingCount() > 0 && !store.config.gasUrl.isEmpty {
            store.syncAsync()
        }
        close()
    }

    @objc private func cancel() {
        close()
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    func windowWillClose(_ notification: Notification) {
        onCloseCallback?()
    }
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private let store = TaskStore()
    private var panel: FloatingPanel!
    private var container: WidgetContainerView!
    private var statusItem: NSStatusItem!
    private var statusMenu = NSMenu()
    private var settingsController: SettingsWindowController?
    private var taskEditorController: TaskEditorWindowController?

    // Compact views
    private let compactView = NSView()
    private let compactDot = NSView()
    private let compactTaskLabel = NSTextField(labelWithString: "計測停止中")
    private let compactTimeLabel = NSTextField(labelWithString: "")

    // Expanded views
    private let expandedView = NSView()
    private let expDot = NSView()
    private let expTimerLabel = NSTextField(labelWithString: "待機中")
    private let taskGridContainer = NSView()
    private var taskButtons: [String: PillButton] = [:]
    private let memoField = NSTextField()
    private let stopButton = PillButton(frame: .zero)
    private let editTasksButton = PillButton(frame: .zero)
    private let openSheetButton = PillButton(frame: .zero)
    private let todayLabel = NSTextField(labelWithString: "本日合計: 00:00:00")
    private let syncBadge = PillButton(frame: .zero)

    private var isExpanded = false
    private var isDragging = false
    private var isDialogOpen = false
    private var compactAnchorFrame: NSRect = .zero
    private var collapseTimer: Timer?
    private var tickTimer: Timer?
    private var lastSyncMessage = ""

    private static let reopenNotificationName = Notification.Name("local.tasklogs.mac.reopen")

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 既に起動中の場合は既存インスタンスへ前面表示を依頼して終了（二重起動防止）
        if let bundleId = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                DistributedNotificationCenter.default().postNotificationName(
                    Self.reopenNotificationName,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                NSApp.terminate(nil)
                return
            }
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.revealAndExpand()
            }
        }

        NSApp.setActivationPolicy(.accessory)
        setupMainMenu()

        setupPanel()
        setupMenuBar()
        bindStore()
        restorePosition()
        refreshUI()

        store.config.showFloatingWidget = true
        panel.orderFrontRegardless()

        // 初回起動（GAS URL未設定）のときは見つけやすいように展開して表示
        if store.config.gasUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            expandPanel()
        }

        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateTimeLabels()
            }
        }

        if !store.config.gasUrl.isEmpty {
            store.pullTasksAsync(force: true)
        }
        if store.pendingCount() > 0 && !store.config.gasUrl.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.store.syncAsync()
            }
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "TaskLogs を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu (enables Cmd+Z/X/C/V/A in NSTextField & NSTextView)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "編集")
        editMenu.addItem(withTitle: "取り消す", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "やり直す", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "カット", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func revealAndExpand() {
        store.config.showFloatingWidget = true
        store.saveConfig()
        restorePosition()
        panel.orderFrontRegardless()
        expandPanel()
        rebuildMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        savePosition()
        if store.isRunning {
            store.stop(memo: memoField.stringValue, syncAfter: false)
        }
        store.syncBlockingOnQuit(timeout: 4.0)
    }

    // MARK: Setup Panel

    private func setupPanel() {
        panel = FloatingPanel(contentRect: NSRect(origin: .zero, size: compactSize))
        container = WidgetContainerView(frame: NSRect(origin: .zero, size: compactSize))
        container.autoresizingMask = [.width, .height]
        panel.contentView = container

        container.onHoverEntered = { [weak self] in
            self?.collapseTimer?.invalidate()
            self?.expandPanel()
        }
        container.onHoverExited = { [weak self] in
            self?.scheduleCollapse()
        }
        container.onDragBegan = { [weak self] in
            self?.isDragging = true
            self?.collapseTimer?.invalidate()
        }
        container.onDragMoved = { [weak self] delta in
            guard let self else { return }
            var frame = self.panel.frame
            frame.origin.x += delta.x
            frame.origin.y += delta.y
            let clamped = self.clampFrame(frame)
            self.panel.setFrame(clamped, display: true)
        }
        container.onDragEnded = { [weak self] in
            guard let self else { return }
            self.isDragging = false
            self.updateCompactAnchorFromCurrentFrame()
            self.savePosition()
            if !self.isMouseInsidePanel() {
                self.scheduleCollapse()
            }
        }

        buildCompactView()
        buildExpandedView()

        compactView.frame = container.bounds
        compactView.autoresizingMask = [.width, .height]
        container.addSubview(compactView)

        expandedView.frame = container.bounds
        expandedView.autoresizingMask = [.width, .height]
        expandedView.isHidden = true
        container.addSubview(expandedView)
    }

    private func buildCompactView() {
        compactDot.wantsLayer = true
        compactDot.layer?.cornerRadius = 4.5
        compactDot.layer?.backgroundColor = NSColor(white: 0.55, alpha: 1.0).cgColor
        compactDot.translatesAutoresizingMaskIntoConstraints = false

        compactTaskLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        compactTaskLabel.textColor = NSColor(calibratedRed: 0.28, green: 0.34, blue: 0.42, alpha: 1.0)
        compactTaskLabel.lineBreakMode = .byTruncatingTail
        compactTaskLabel.translatesAutoresizingMaskIntoConstraints = false

        compactTimeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .bold)
        compactTimeLabel.textColor = NSColor(calibratedRed: 0.02, green: 0.59, blue: 0.41, alpha: 1.0)
        compactTimeLabel.alignment = .right
        compactTimeLabel.translatesAutoresizingMaskIntoConstraints = false

        compactView.addSubview(compactDot)
        compactView.addSubview(compactTaskLabel)
        compactView.addSubview(compactTimeLabel)

        NSLayoutConstraint.activate([
            compactDot.leadingAnchor.constraint(equalTo: compactView.leadingAnchor, constant: 13),
            compactDot.centerYAnchor.constraint(equalTo: compactView.centerYAnchor),
            compactDot.widthAnchor.constraint(equalToConstant: 9),
            compactDot.heightAnchor.constraint(equalToConstant: 9),

            compactTaskLabel.leadingAnchor.constraint(equalTo: compactDot.trailingAnchor, constant: 8),
            compactTaskLabel.centerYAnchor.constraint(equalTo: compactView.centerYAnchor),

            compactTimeLabel.trailingAnchor.constraint(equalTo: compactView.trailingAnchor, constant: -13),
            compactTimeLabel.centerYAnchor.constraint(equalTo: compactView.centerYAnchor),
            compactTimeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: compactTaskLabel.trailingAnchor, constant: 6),
        ])
    }

    private func buildExpandedView() {
        // Header
        expDot.wantsLayer = true
        expDot.layer?.cornerRadius = 4
        expDot.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "TaskLogs")
        titleLabel.font = .systemFont(ofSize: 12, weight: .bold)
        titleLabel.textColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        expTimerLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        expTimerLabel.textColor = NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0)
        expTimerLabel.translatesAutoresizingMaskIntoConstraints = false

        let settingsBtn = PillButton(frame: .zero)
        if let img = NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "設定") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            settingsBtn.image = img.withSymbolConfiguration(cfg)
            settingsBtn.imagePosition = .imageOnly
        } else {
            settingsBtn.title = "⚙"
            settingsBtn.font = .systemFont(ofSize: 20)
        }
        settingsBtn.toolTip = "設定"
        settingsBtn.baseColor = NSColor(white: 1.0, alpha: 0.90)
        settingsBtn.hoverColor = NSColor(calibratedRed: 0.945, green: 0.96, blue: 0.98, alpha: 1.0)
        settingsBtn.borderColor = NSColor(calibratedRed: 0.80, green: 0.84, blue: 0.89, alpha: 0.88)
        settingsBtn.textColor = NSColor(calibratedRed: 0.20, green: 0.25, blue: 0.33, alpha: 1.0)
        settingsBtn.cornerRadius = 10
        settingsBtn.updateAppearance()
        settingsBtn.target = self
        settingsBtn.action = #selector(openSettings)
        settingsBtn.translatesAutoresizingMaskIntoConstraints = false

        let closeBtn = PillButton(frame: .zero)
        if let img = NSImage(systemSymbolName: "xmark", accessibilityDescription: "閉じる") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .bold)
            closeBtn.image = img.withSymbolConfiguration(cfg)
            closeBtn.imagePosition = .imageOnly
        } else {
            closeBtn.title = "×"
            closeBtn.font = .systemFont(ofSize: 22, weight: .medium)
        }
        closeBtn.toolTip = "ウィジェットを非表示（メニューバーに常駐）"
        closeBtn.baseColor = NSColor(white: 1.0, alpha: 0.90)
        closeBtn.hoverColor = NSColor(calibratedRed: 0.96, green: 0.25, blue: 0.37, alpha: 0.14)
        closeBtn.borderColor = NSColor(calibratedRed: 0.80, green: 0.84, blue: 0.89, alpha: 0.88)
        closeBtn.textColor = NSColor(calibratedRed: 0.28, green: 0.34, blue: 0.42, alpha: 1.0)
        closeBtn.cornerRadius = 10
        closeBtn.updateAppearance()
        closeBtn.target = self
        closeBtn.action = #selector(hideWidgetToMenuBar)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.08).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false

        taskGridContainer.translatesAutoresizingMaskIntoConstraints = false

        memoField.placeholderString = "案件名／メモ（任意）"
        memoField.font = .systemFont(ofSize: 13)
        memoField.focusRingType = .none
        memoField.delegate = self
        memoField.translatesAutoresizingMaskIntoConstraints = false

        stopButton.title = "■  停止（休憩）"
        stopButton.font = .systemFont(ofSize: 13.5, weight: .bold)
        stopButton.cornerRadius = 12
        stopButton.baseColor = NSColor(calibratedRed: 0.88, green: 0.11, blue: 0.28, alpha: 0.92)
        stopButton.hoverColor = NSColor(calibratedRed: 0.96, green: 0.25, blue: 0.37, alpha: 0.98)
        stopButton.borderColor = NSColor(white: 1.0, alpha: 0.55)
        stopButton.textColor = .white
        stopButton.target = self
        stopButton.action = #selector(stopClicked)
        stopButton.translatesAutoresizingMaskIntoConstraints = false

        editTasksButton.title = "項目を編集"
        editTasksButton.font = .systemFont(ofSize: 12, weight: .semibold)
        editTasksButton.cornerRadius = 10
        editTasksButton.baseColor = NSColor(white: 1.0, alpha: 0.90)
        editTasksButton.hoverColor = NSColor(calibratedRed: 0.945, green: 0.96, blue: 0.98, alpha: 1.0)
        editTasksButton.borderColor = NSColor(calibratedRed: 0.80, green: 0.84, blue: 0.89, alpha: 0.88)
        editTasksButton.textColor = NSColor(calibratedRed: 0.20, green: 0.25, blue: 0.33, alpha: 1.0)
        editTasksButton.target = self
        editTasksButton.action = #selector(openTaskEditor)
        editTasksButton.translatesAutoresizingMaskIntoConstraints = false

        openSheetButton.title = "シートを開く"
        openSheetButton.font = .systemFont(ofSize: 12, weight: .semibold)
        openSheetButton.cornerRadius = 10
        openSheetButton.baseColor = NSColor(calibratedRed: 0.925, green: 0.99, blue: 0.96, alpha: 0.94)
        openSheetButton.hoverColor = NSColor(calibratedRed: 0.82, green: 0.98, blue: 0.90, alpha: 1.0)
        openSheetButton.borderColor = NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 0.42)
        openSheetButton.textColor = NSColor(calibratedRed: 0.02, green: 0.47, blue: 0.34, alpha: 1.0)
        openSheetButton.target = self
        openSheetButton.action = #selector(openSpreadsheet)
        openSheetButton.translatesAutoresizingMaskIntoConstraints = false

        todayLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        todayLabel.textColor = NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0)
        todayLabel.translatesAutoresizingMaskIntoConstraints = false

        syncBadge.title = ""
        syncBadge.baseColor = NSColor(calibratedRed: 0.996, green: 0.95, blue: 0.78, alpha: 0.95)
        syncBadge.hoverColor = NSColor(calibratedRed: 0.99, green: 0.90, blue: 0.54, alpha: 1.0)
        syncBadge.borderColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.55)
        syncBadge.textColor = NSColor(calibratedRed: 0.57, green: 0.25, blue: 0.05, alpha: 1.0)
        syncBadge.font = .systemFont(ofSize: 10.5, weight: .bold)
        syncBadge.cornerRadius = 9
        syncBadge.isHidden = true
        syncBadge.target = self
        syncBadge.action = #selector(manualSyncClicked)
        syncBadge.translatesAutoresizingMaskIntoConstraints = false

        [expDot, titleLabel, expTimerLabel, settingsBtn, closeBtn, divider,
         taskGridContainer, memoField, stopButton, editTasksButton, openSheetButton, todayLabel, syncBadge].forEach {
            expandedView.addSubview($0)
        }

        NSLayoutConstraint.activate([
            expDot.leadingAnchor.constraint(equalTo: expandedView.leadingAnchor, constant: 15),
            expDot.topAnchor.constraint(equalTo: expandedView.topAnchor, constant: 22),
            expDot.widthAnchor.constraint(equalToConstant: 8),
            expDot.heightAnchor.constraint(equalToConstant: 8),

            titleLabel.leadingAnchor.constraint(equalTo: expDot.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: expDot.centerYAnchor),

            expTimerLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8),
            expTimerLabel.centerYAnchor.constraint(equalTo: expDot.centerYAnchor),
            expTimerLabel.trailingAnchor.constraint(lessThanOrEqualTo: settingsBtn.leadingAnchor, constant: -6),

            closeBtn.trailingAnchor.constraint(equalTo: expandedView.trailingAnchor, constant: -12),
            closeBtn.centerYAnchor.constraint(equalTo: expDot.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 36),
            closeBtn.heightAnchor.constraint(equalToConstant: 36),

            settingsBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -8),
            settingsBtn.centerYAnchor.constraint(equalTo: expDot.centerYAnchor),
            settingsBtn.widthAnchor.constraint(equalToConstant: 36),
            settingsBtn.heightAnchor.constraint(equalToConstant: 36),

            divider.topAnchor.constraint(equalTo: expandedView.topAnchor, constant: 52),
            divider.leadingAnchor.constraint(equalTo: expandedView.leadingAnchor, constant: 14),
            divider.trailingAnchor.constraint(equalTo: expandedView.trailingAnchor, constant: -14),
            divider.heightAnchor.constraint(equalToConstant: 1),

            taskGridContainer.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 12),
            taskGridContainer.leadingAnchor.constraint(equalTo: expandedView.leadingAnchor, constant: 14),
            taskGridContainer.trailingAnchor.constraint(equalTo: expandedView.trailingAnchor, constant: -14),

            memoField.topAnchor.constraint(equalTo: taskGridContainer.bottomAnchor, constant: 12),
            memoField.leadingAnchor.constraint(equalTo: expandedView.leadingAnchor, constant: 14),
            memoField.trailingAnchor.constraint(equalTo: expandedView.trailingAnchor, constant: -14),
            memoField.heightAnchor.constraint(equalToConstant: 34),

            stopButton.topAnchor.constraint(equalTo: memoField.bottomAnchor, constant: 12),
            stopButton.leadingAnchor.constraint(equalTo: expandedView.leadingAnchor, constant: 14),
            stopButton.trailingAnchor.constraint(equalTo: expandedView.trailingAnchor, constant: -14),
            stopButton.heightAnchor.constraint(equalToConstant: stopButtonHeight),

            editTasksButton.topAnchor.constraint(equalTo: stopButton.bottomAnchor, constant: 10),
            editTasksButton.leadingAnchor.constraint(equalTo: expandedView.leadingAnchor, constant: 14),
            editTasksButton.trailingAnchor.constraint(equalTo: expandedView.centerXAnchor, constant: -5),
            editTasksButton.heightAnchor.constraint(equalToConstant: 34),

            openSheetButton.topAnchor.constraint(equalTo: stopButton.bottomAnchor, constant: 10),
            openSheetButton.leadingAnchor.constraint(equalTo: expandedView.centerXAnchor, constant: 5),
            openSheetButton.trailingAnchor.constraint(equalTo: expandedView.trailingAnchor, constant: -14),
            openSheetButton.heightAnchor.constraint(equalToConstant: 34),

            todayLabel.topAnchor.constraint(equalTo: editTasksButton.bottomAnchor, constant: 12),
            todayLabel.leadingAnchor.constraint(equalTo: expandedView.leadingAnchor, constant: 15),
            todayLabel.bottomAnchor.constraint(equalTo: expandedView.bottomAnchor, constant: -12),

            syncBadge.centerYAnchor.constraint(equalTo: todayLabel.centerYAnchor),
            syncBadge.trailingAnchor.constraint(equalTo: expandedView.trailingAnchor, constant: -14),
            syncBadge.heightAnchor.constraint(equalToConstant: 22),
        ])

        rebuildTaskButtons()
    }

    private func rebuildTaskButtons() {
        taskGridContainer.subviews.forEach { $0.removeFromSuperview() }
        taskButtons.removeAll()

        let tasks = store.config.tasks
        let rows = (tasks.count + 1) / 2
        let rowHeight: CGFloat = taskButtonHeight
        let spacing: CGFloat = taskButtonSpacing

        var prevConstraints: [NSLayoutConstraint] = []
        let totalHeight = CGFloat(rows) * rowHeight + CGFloat(max(0, rows - 1)) * spacing

        for constraint in taskGridContainer.constraints where constraint.firstAttribute == .height {
            taskGridContainer.removeConstraint(constraint)
        }
        prevConstraints.append(taskGridContainer.heightAnchor.constraint(equalToConstant: totalHeight))

        for (idx, task) in tasks.enumerated() {
            let btn = PillButton(frame: .zero)
            btn.title = task
            btn.font = .systemFont(ofSize: 13.5, weight: .semibold)
            btn.cornerRadius = 12
            btn.target = self
            btn.action = #selector(taskButtonClicked(_:))
            btn.translatesAutoresizingMaskIntoConstraints = false
            taskGridContainer.addSubview(btn)
            taskButtons[task] = btn

            let row = idx / 2
            let col = idx % 2
            let topOffset = CGFloat(row) * (rowHeight + spacing)

            let isLastOdd = (idx == tasks.count - 1) && (tasks.count % 2 == 1)
            prevConstraints.append(btn.topAnchor.constraint(equalTo: taskGridContainer.topAnchor, constant: topOffset))
            prevConstraints.append(btn.heightAnchor.constraint(equalToConstant: rowHeight))

            if isLastOdd {
                prevConstraints.append(btn.leadingAnchor.constraint(equalTo: taskGridContainer.leadingAnchor))
                prevConstraints.append(btn.trailingAnchor.constraint(equalTo: taskGridContainer.trailingAnchor))
            } else if col == 0 {
                prevConstraints.append(btn.leadingAnchor.constraint(equalTo: taskGridContainer.leadingAnchor))
                prevConstraints.append(btn.trailingAnchor.constraint(equalTo: taskGridContainer.centerXAnchor, constant: -(spacing / 2)))
            } else {
                prevConstraints.append(btn.leadingAnchor.constraint(equalTo: taskGridContainer.centerXAnchor, constant: (spacing / 2)))
                prevConstraints.append(btn.trailingAnchor.constraint(equalTo: taskGridContainer.trailingAnchor))
            }
        }

        NSLayoutConstraint.activate(prevConstraints)
    }

    private func expandedSize() -> NSSize {
        let rows = max(1, (store.config.tasks.count + 1) / 2)
        let gridHeight = CGFloat(rows) * taskButtonHeight + CGFloat(max(0, rows - 1)) * taskButtonSpacing
        // header(52) + gap(12) + grid + gap(12) + memo(34) + gap(12) + stop(44) + gap(10) + quickActions(34) + gap(12) + footer(30)
        let height = 52 + 12 + gridHeight + 12 + 34 + 12 + stopButtonHeight + 10 + 34 + 12 + 30
        return NSSize(width: expandedWidth, height: height)
    }

    // MARK: Menu Bar

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "○ TaskLogs"
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        }
        statusItem.menu = statusMenu
        rebuildMenu()
    }

    private func rebuildMenu() {
        statusMenu.removeAllItems()

        // Status header
        let statusTitle: String
        if let task = store.currentTask {
            statusTitle = "計測中: \(task) (\(formatElapsed(store.currentElapsedSeconds())))"
        } else {
            statusTitle = "計測停止中"
        }
        let headerItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        statusMenu.addItem(headerItem)

        let totalItem = NSMenuItem(
            title: "本日合計: \(formatElapsed(store.todayTotalSeconds(), alwaysHMS: true))",
            action: nil,
            keyEquivalent: ""
        )
        totalItem.isEnabled = false
        statusMenu.addItem(totalItem)
        statusMenu.addItem(.separator())

        // Tasks
        for task in store.config.tasks {
            let item = NSMenuItem(title: task, action: #selector(menuTaskClicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = task
            item.state = (store.currentTask == task) ? .on : .off
            statusMenu.addItem(item)
        }

        statusMenu.addItem(.separator())

        let stopItem = NSMenuItem(title: "■ 停止（休憩）", action: #selector(stopClicked), keyEquivalent: "s")
        stopItem.target = self
        stopItem.isEnabled = store.isRunning
        statusMenu.addItem(stopItem)

        let pending = store.pendingCount()
        if pending > 0 {
            let syncItem = NSMenuItem(title: "未送信データを再送（\(pending)件）", action: #selector(manualSyncClicked), keyEquivalent: "")
            syncItem.target = self
            statusMenu.addItem(syncItem)
        }

        statusMenu.addItem(.separator())

        let toggleTitle = panel.isVisible ? "フローティング表示を隠す" : "フローティング表示を出す"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleWidgetVisibility), keyEquivalent: "")
        toggleItem.target = self
        statusMenu.addItem(toggleItem)

        let editTasksItem = NSMenuItem(title: "項目を編集…", action: #selector(openTaskEditor), keyEquivalent: "")
        editTasksItem.target = self
        statusMenu.addItem(editTasksItem)

        let openSheetItem = NSMenuItem(title: "スプレッドシートを開く", action: #selector(openSpreadsheet), keyEquivalent: "")
        openSheetItem.target = self
        statusMenu.addItem(openSheetItem)

        let openDataItem = NSMenuItem(title: "バックアップCSVフォルダを開く", action: #selector(openDataFolder), keyEquivalent: "")
        openDataItem.target = self
        statusMenu.addItem(openDataItem)

        let settingsItem = NSMenuItem(title: "設定…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        statusMenu.addItem(settingsItem)

        statusMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "TaskLogs を終了", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        statusMenu.addItem(quitItem)
    }

    // MARK: Store Binding

    private func bindStore() {
        store.onStateChanged = { [weak self] in
            self?.refreshUI()
        }
        store.onSyncStatusChanged = { [weak self] ok, msg, _ in
            guard let self else { return }
            self.lastSyncMessage = msg
            self.updateSyncBadge()
            self.rebuildMenu()
            if !ok {
                self.syncBadge.toolTip = "\(msg)\nクリックで再送"
            }
        }
        store.onTasksUpdated = { [weak self] in
            guard let self else { return }
            self.rebuildTaskButtons()
            if self.isExpanded {
                let expSize = self.expandedSize()
                let clamped = self.clampFrame(NSRect(origin: self.panel.frame.origin, size: expSize))
                self.panel.setFrame(clamped, display: true)
            }
            self.refreshUI()
        }
    }

    // MARK: Position & Animation

    private func currentVisibleFrame(around point: NSPoint? = nil) -> NSRect {
        if let p = point, let screen = NSScreen.screens.first(where: { $0.frame.contains(p) }) {
            return screen.visibleFrame
        }
        return panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func clampFrame(_ frame: NSRect) -> NSRect {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        let vis = currentVisibleFrame(around: center)
        let x = max(vis.minX + 8, min(frame.origin.x, vis.maxX - frame.width - 8))
        let y = max(vis.minY + 8, min(frame.origin.y, vis.maxY - frame.height - 8))
        return NSRect(x: x, y: y, width: frame.width, height: frame.height)
    }

    private func restorePosition() {
        let origin: NSPoint
        if let x = store.config.posX, let y = store.config.posY {
            origin = NSPoint(x: x, y: y)
        } else {
            let vis = currentVisibleFrame()
            origin = NSPoint(x: vis.maxX - compactSize.width - 24, y: vis.minY + 28)
        }
        let rect = clampFrame(NSRect(origin: origin, size: compactSize))
        compactAnchorFrame = rect
        panel.setFrame(rect, display: true)
    }

    private func savePosition() {
        store.config.posX = Double(compactAnchorFrame.origin.x)
        store.config.posY = Double(compactAnchorFrame.origin.y)
        store.saveConfig()
    }

    private func updateCompactAnchorFromCurrentFrame() {
        let cur = panel.frame
        if !isExpanded {
            compactAnchorFrame = cur
            return
        }
        let vis = currentVisibleFrame(around: NSPoint(x: cur.midX, y: cur.midY))
        let ax = cur.midX > vis.midX ? (cur.maxX - compactSize.width) : cur.minX
        let ay = cur.midY > vis.midY ? (cur.maxY - compactSize.height) : cur.minY
        compactAnchorFrame = clampFrame(NSRect(origin: NSPoint(x: ax, y: ay), size: compactSize))
    }

    private func isMouseInsidePanel() -> Bool {
        panel.frame.contains(NSEvent.mouseLocation)
    }

    private func expandPanel() {
        collapseTimer?.invalidate()
        guard !isExpanded else { return }
        isExpanded = true
        compactAnchorFrame = panel.frame
        store.pullTasksAsync(force: false)

        let expSize = expandedSize()
        let vis = currentVisibleFrame(around: NSPoint(x: compactAnchorFrame.midX, y: compactAnchorFrame.midY))

        let targetX = compactAnchorFrame.midX > vis.midX
            ? (compactAnchorFrame.maxX - expSize.width)
            : compactAnchorFrame.minX
        let targetY = compactAnchorFrame.midY > vis.midY
            ? (compactAnchorFrame.maxY - expSize.height)
            : compactAnchorFrame.minY

        let targetFrame = clampFrame(NSRect(origin: NSPoint(x: targetX, y: targetY), size: expSize))

        compactView.isHidden = true
        expandedView.isHidden = false
        container.setActiveBorder(store.isRunning, expanded: true)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
        }
    }

    private func scheduleCollapse() {
        collapseTimer?.invalidate()
        let delay = TimeInterval(store.config.collapseDelayMs) / 1000.0
        collapseTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.collapseIfNeeded()
            }
        }
    }

    private func collapseIfNeeded() {
        guard isExpanded, !isDragging, !isDialogOpen else { return }
        if memoField.currentEditor() != nil { return }
        if isMouseInsidePanel() { return }

        isExpanded = false
        let target = clampFrame(NSRect(origin: compactAnchorFrame.origin, size: compactSize))
        container.setActiveBorder(store.isRunning, expanded: false)

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isExpanded else { return }
                self.expandedView.isHidden = true
                self.compactView.isHidden = false
            }
        })
    }

    // MARK: UI Refresh

    private func refreshUI() {
        let running = store.isRunning
        let activeTask = store.currentTask ?? ""

        let dotColor = running
            ? NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 1.0)
            : NSColor(calibratedRed: 0.58, green: 0.64, blue: 0.72, alpha: 1.0)
        compactDot.layer?.backgroundColor = dotColor.cgColor
        expDot.layer?.backgroundColor = dotColor.cgColor
        container.setActiveBorder(running, expanded: isExpanded)

        if running {
            compactTaskLabel.stringValue = elideText(activeTask, maxChars: 6)
            compactTaskLabel.textColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
            compactTaskLabel.font = .systemFont(ofSize: 12, weight: .bold)
            expTimerLabel.textColor = NSColor(calibratedRed: 0.02, green: 0.59, blue: 0.41, alpha: 1.0)
        } else {
            compactTaskLabel.stringValue = "計測停止中"
            compactTaskLabel.textColor = NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0)
            compactTaskLabel.font = .systemFont(ofSize: 12, weight: .semibold)
            compactTimeLabel.stringValue = ""
            expTimerLabel.stringValue = "待機中"
            expTimerLabel.textColor = NSColor(calibratedRed: 0.39, green: 0.45, blue: 0.55, alpha: 1.0)
        }

        for (idx, name) in store.config.tasks.enumerated() {
            guard let btn = taskButtons[name] else { continue }
            if running && name == activeTask {
                btn.baseColor = NSColor(calibratedRed: 0.06, green: 0.73, blue: 0.51, alpha: 1.0)
                btn.hoverColor = NSColor(calibratedRed: 0.02, green: 0.59, blue: 0.41, alpha: 1.0)
                btn.borderColor = NSColor(white: 1.0, alpha: 0.92)
                btn.textColor = .white
                btn.layer?.borderWidth = 2.0
                btn.font = .systemFont(ofSize: 13.5, weight: .bold)
            } else {
                let palette = taskPalettes[idx % taskPalettes.count]
                btn.baseColor = palette.base
                btn.hoverColor = palette.hover
                btn.borderColor = palette.border
                btn.textColor = NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.23, alpha: 1.0)
                btn.layer?.borderWidth = 1.0
                btn.font = .systemFont(ofSize: 13.5, weight: .semibold)
            }
            btn.updateAppearance()
        }

        stopButton.isEnabled = running
        stopButton.baseColor = running
            ? NSColor(calibratedRed: 0.88, green: 0.11, blue: 0.28, alpha: 0.92)
            : NSColor(white: 1.0, alpha: 0.55)
        stopButton.hoverColor = NSColor(calibratedRed: 0.96, green: 0.25, blue: 0.37, alpha: 0.98)
        stopButton.borderColor = running
            ? NSColor(white: 1.0, alpha: 0.55)
            : NSColor(calibratedRed: 0.85, green: 0.89, blue: 0.93, alpha: 0.8)
        stopButton.textColor = .white
        stopButton.updateAppearance()

        updateTimeLabels()
        updateSyncBadge()
        rebuildMenu()
    }

    private func updateTimeLabels() {
        let now = Date()
        if let task = store.currentTask {
            let elapsed = formatElapsed(store.currentElapsedSeconds(now: now))
            compactTimeLabel.stringValue = elapsed
            expTimerLabel.stringValue = "\(elideText(task, maxChars: 7)) \(elapsed)"
            if store.config.showMenuBarTimer {
                statusItem.button?.title = "● \(elideText(task, maxChars: 5)) \(elapsed)"
            } else {
                statusItem.button?.title = "●"
            }
        } else {
            statusItem.button?.title = store.config.showMenuBarTimer ? "○ TaskLogs" : "○"
        }

        todayLabel.stringValue = "本日合計: \(formatElapsed(store.todayTotalSeconds(now: now), alwaysHMS: true))"
        if let first = statusMenu.items.first {
            if let task = store.currentTask {
                first.title = "計測中: \(task) (\(formatElapsed(store.currentElapsedSeconds(now: now))))"
            } else {
                first.title = "計測停止中"
            }
        }
        if statusMenu.items.count > 1 {
            statusMenu.items[1].title = "本日合計: \(formatElapsed(store.todayTotalSeconds(now: now), alwaysHMS: true))"
        }
    }

    private func updateSyncBadge() {
        let count = store.pendingCount()
        if count > 0 {
            syncBadge.title = " 未送信 \(count)件 "
            syncBadge.isHidden = false
            syncBadge.toolTip = lastSyncMessage.isEmpty ? "クリックで未送信データを再送" : "\(lastSyncMessage)\nクリックで再送"
            syncBadge.updateAppearance()
        } else {
            syncBadge.isHidden = true
        }
    }

    // MARK: Actions

    @objc private func taskButtonClicked(_ sender: NSButton) {
        store.startOrSwitch(taskName: sender.title, memo: memoField.stringValue)
    }

    @objc private func menuTaskClicked(_ sender: NSMenuItem) {
        guard let task = sender.representedObject as? String else { return }
        store.startOrSwitch(taskName: task, memo: memoField.stringValue)
    }

    @objc private func stopClicked() {
        store.stop(memo: memoField.stringValue)
    }

    @objc private func manualSyncClicked() {
        syncBadge.title = " 送信中… "
        syncBadge.updateAppearance()
        store.syncAsync()
    }

    @objc private func hideWidgetToMenuBar() {
        store.config.showFloatingWidget = false
        store.saveConfig()
        panel.orderOut(nil)
        rebuildMenu()
    }

    @objc private func toggleWidgetVisibility() {
        let show = !panel.isVisible
        store.config.showFloatingWidget = show
        store.saveConfig()
        if show {
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
        rebuildMenu()
    }

    @objc private func openDataFolder() {
        NSWorkspace.shared.open(store.dataDir)
    }

    @objc private func openSpreadsheet() {
        if let raw = store.config.sheetUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw) {
            NSWorkspace.shared.open(url)
            return
        }
        openSettings()
        settingsController?.showSheetUrlHint()
    }

    @objc private func openTaskEditor() {
        if let existing = taskEditorController {
            existing.populate()
            existing.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        isDialogOpen = true
        collapseTimer?.invalidate()

        let ctrl = TaskEditorWindowController(store: store) { [weak self] in
            guard let self else { return }
            self.rebuildTaskButtons()
            if self.isExpanded {
                let expSize = self.expandedSize()
                let clamped = self.clampFrame(NSRect(origin: self.panel.frame.origin, size: expSize))
                self.panel.setFrame(clamped, display: true)
            }
            self.refreshUI()
        }
        ctrl.onCloseCallback = { [weak self] in
            guard let self else { return }
            self.taskEditorController = nil
            if self.settingsController == nil {
                self.isDialogOpen = false
                if !self.isMouseInsidePanel() {
                    self.scheduleCollapse()
                }
            }
        }
        taskEditorController = ctrl
        ctrl.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openSettings() {
        if let existing = settingsController {
            existing.populate()
            existing.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        isDialogOpen = true
        collapseTimer?.invalidate()

        let ctrl = SettingsWindowController(store: store) { [weak self] in
            guard let self else { return }
            self.rebuildTaskButtons()
            if self.store.config.showFloatingWidget {
                self.panel.orderFrontRegardless()
            } else {
                self.panel.orderOut(nil)
            }
            if self.isExpanded {
                let expSize = self.expandedSize()
                let clamped = self.clampFrame(NSRect(origin: self.panel.frame.origin, size: expSize))
                self.panel.setFrame(clamped, display: true)
            }
            self.refreshUI()
        }
        ctrl.onCloseCallback = { [weak self] in
            guard let self else { return }
            self.settingsController = nil
            if self.taskEditorController == nil {
                self.isDialogOpen = false
                if !self.isMouseInsidePanel() {
                    self.scheduleCollapse()
                }
            }
        }
        settingsController = ctrl
        ctrl.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: NSTextFieldDelegate (Enterでメモフォーカス解除)

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:))
            || commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            panel.makeFirstResponder(nil)
            if !isMouseInsidePanel() {
                scheduleCollapse()
            }
            return true
        }
        return false
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
