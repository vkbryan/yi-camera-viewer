// Browses and plays the motion clips the camera records to its SD card.

import AVKit
import Cocoa

// MARK: - Clip model

struct Clip: Equatable {
    let hour: String // folder on the card, e.g. 2026Y12M31D15H
    let file: String // e.g. 08M00S.mp4
    let date: Date

    var path: String { "record/\(hour)/\(file)" }

    init?(hour: String, file: String) {
        guard let start = Clip.date(ofHour: hour),
              file.range(of: #"^\d\dM\d\dS\.mp4$"#, options: .regularExpression) != nil,
              let minute = Int(file.prefix(2)), let second = Int(file.dropFirst(3).prefix(2)) else { return nil }
        self.hour = hour
        self.file = file
        date = start.addingTimeInterval(Double(minute * 60 + second))
    }

    /// Folder names are in the camera's clock, which is UTC. Also rejects anything that isn't a clip folder.
    static func date(ofHour hour: String) -> Date? {
        guard hour.range(of: #"^\d{4}Y\d\dM\d\dD\d\dH$"#, options: .regularExpression) != nil else { return nil }
        let n = hour.split { !$0.isNumber }.compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: n[0], month: n[1], day: n[2], hour: n[3]))
    }
}

// MARK: - Camera access

final class ClipLibrary {
    private struct Listing: Decodable {
        struct Record: Decodable { var dirname: String?; var filename: String? }
        var records: [Record]
    }

    private let settings: CameraSettings
    private let session: URLSession
    private let cache: URL

    init(settings: CameraSettings, cache: URL) {
        self.settings = settings
        self.cache = cache
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1 // the camera is slow; don't pile on
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
    }

    func cancel() { session.invalidateAndCancel() }

    /// Hour folders on the card, newest first.
    func hours() async throws -> [String] {
        try await list("cgi-bin/eventsdir.sh").compactMap(\.dirname).filter { Clip.date(ofHour: $0) != nil }.sorted(by: >)
    }

    func clips(in hour: String) async throws -> [Clip] {
        try await list("cgi-bin/eventsfile.sh?dirname=\(hour)")
            .compactMap(\.filename).compactMap { Clip(hour: hour, file: $0) }.sorted { $0.date > $1.date }
    }

    private func list(_ path: String) async throws -> [Listing.Record] {
        let (data, response) = try await session.data(for: request(path))
        try check(response)
        guard let listing = try? JSONDecoder().decode(Listing.self, from: data) else {
            throw StreamError("The camera sent a clip list the app couldn't read.")
        }
        return listing.records
    }

    /// Downloads a clip, or returns the copy already downloaded.
    func download(_ clip: Clip, progress: @escaping (Double) -> Void) async throws -> URL {
        let target = cache.appendingPathComponent("\(clip.hour)-\(clip.file)")
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let watcher = ProgressWatcher(progress)
        let (temp, response) = try await session.download(for: request(clip.path), delegate: watcher)
        defer { try? FileManager.default.removeItem(at: temp) }
        try check(response)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.moveItem(at: temp, to: target) }
        return target
    }

    private func request(_ path: String) throws -> URLRequest {
        guard let request = settings.request(path) else { throw StreamError("The camera's address isn't valid.") }
        return request
    }

    private func check(_ response: URLResponse) throws {
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return
        case 401: throw StreamError("The camera rejected the username or password.")
        case 404: throw StreamError("That clip is no longer on the camera.")
        default: throw StreamError("The camera couldn't provide its clips.")
        }
    }
}

private final class ProgressWatcher: NSObject, URLSessionTaskDelegate {
    private let progress: (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ progress: @escaping (Double) -> Void) { self.progress = progress }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [progress] p, _ in
            let value = p.fractionCompleted
            DispatchQueue.main.async { progress(value) }
        }
    }
}

// MARK: - Window

@MainActor
final class ClipsController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    let window: NSWindow
    private let library: ClipLibrary
    private let cache: URL
    private var days = [(day: Date, hours: [String])]()
    private var clips = [Clip]()
    private var current: (clip: Clip, url: URL)?
    private var listTask: Task<Void, Never>?
    private var playTask: Task<Void, Never>?

    private let dayPicker = NSPopUpButton()
    private let refreshButton = NSButton()
    private let saveButton = NSButton()
    private let table = NSTableView()
    private let listStatus = NSTextField(labelWithString: "")
    private let player = AVPlayerView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()

    init(settings: CameraSettings) {
        cache = FileManager.default.temporaryDirectory.appendingPathComponent("DoggieCamClips-\(UUID().uuidString)")
        library = ClipLibrary(settings: settings, cache: cache)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 480),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = "Recorded Clips"
        window.minSize = NSSize(width: 640, height: 320)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("ClipsWindow")
        buildUI()
        loadDays()
    }

    private func buildUI() {
        dayPicker.target = self
        dayPicker.action = #selector(dayChanged)
        configure(refreshButton, "arrow.clockwise", "Refresh the clip list", #selector(refresh))
        configure(saveButton, "square.and.arrow.down", "Save this clip to Movies › Doggie Cam", #selector(save))
        saveButton.isEnabled = false

        let column = NSTableColumn(identifier: .init("clip"))
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 26
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("Clips")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true

        listStatus.font = .systemFont(ofSize: 11)
        listStatus.textColor = .secondaryLabelColor
        listStatus.lineBreakMode = .byTruncatingTail
        listStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        player.controlsStyle = .inline
        player.showsFullScreenToggleButton = true
        message.alignment = .center
        message.textColor = NSColor(white: 1, alpha: 0.75)
        message.font = .systemFont(ofSize: 14)
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.isHidden = true

        let content = window.contentView!
        for v in [dayPicker, refreshButton, saveButton, scroll, listStatus, player, message, progress] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            dayPicker.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            dayPicker.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            dayPicker.widthAnchor.constraint(equalToConstant: 150),
            refreshButton.leadingAnchor.constraint(equalTo: dayPicker.trailingAnchor, constant: 6),
            refreshButton.centerYAnchor.constraint(equalTo: dayPicker.centerYAnchor),
            saveButton.leadingAnchor.constraint(equalTo: refreshButton.trailingAnchor, constant: 4),
            saveButton.centerYAnchor.constraint(equalTo: dayPicker.centerYAnchor),

            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.widthAnchor.constraint(equalToConstant: 260),
            scroll.topAnchor.constraint(equalTo: dayPicker.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: listStatus.topAnchor, constant: -6),
            listStatus.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            listStatus.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -8),
            listStatus.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),

            player.leadingAnchor.constraint(equalTo: scroll.trailingAnchor),
            player.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            player.topAnchor.constraint(equalTo: content.topAnchor),
            player.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: player.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: player.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: player.widthAnchor, constant: -40),
            progress.centerXAnchor.constraint(equalTo: player.centerXAnchor),
            progress.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 10),
            progress.widthAnchor.constraint(equalToConstant: 220),
        ])
        show("Choose a clip to watch.")
    }

    private func configure(_ b: NSButton, _ symbol: String, _ tip: String, _ action: Selector) {
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.bezelStyle = .rounded
        b.toolTip = tip
        b.target = self
        b.action = action
    }

    private func show(_ text: String?, downloading: Bool = false) {
        message.stringValue = text ?? ""
        message.isHidden = text == nil
        progress.isHidden = !downloading
        // Hide the transport controls while there is nothing to play.
        player.controlsStyle = text == nil ? .inline : .none
    }

    // MARK: Listing

    @objc private func refresh() { loadDays() }

    private func loadDays() {
        let selected = dayPicker.selectedItem?.representedObject as? Date
        listTask?.cancel()
        listStatus.stringValue = "Loading clips…"
        listTask = Task { [library] in
            do {
                let hours = try await library.hours()
                try Task.checkCancellation()
                let groups = Dictionary(grouping: hours) { Calendar.current.startOfDay(for: Clip.date(ofHour: $0)!) }
                days = groups.map { (day: $0.key, hours: $0.value.sorted(by: >)) }.sorted { $0.day > $1.day }
                dayPicker.removeAllItems()
                let format = DateFormatter()
                format.dateStyle = .medium
                format.doesRelativeDateFormatting = true
                for d in days {
                    dayPicker.addItem(withTitle: format.string(from: d.day))
                    dayPicker.lastItem?.representedObject = d.day
                }
                dayPicker.isEnabled = !days.isEmpty
                if let i = days.firstIndex(where: { $0.day == selected }) { dayPicker.selectItem(at: i) }
                await loadClips()
            } catch {
                if !Task.isCancelled { listStatus.stringValue = error.localizedDescription; listStatus.toolTip = error.localizedDescription }
            }
        }
    }

    @objc private func dayChanged() {
        listTask?.cancel()
        listTask = Task { await loadClips() }
    }

    /// Fills the list an hour at a time, because each hour is a separate slow request.
    private func loadClips() async {
        clips = []
        table.reloadData()
        guard days.indices.contains(dayPicker.indexOfSelectedItem) else {
            listStatus.stringValue = "No clips on the camera"
            return
        }
        var failed = 0
        for hour in days[dayPicker.indexOfSelectedItem].hours {
            listStatus.stringValue = "Loading clips… \(clips.count) so far"
            do {
                let more = try await library.clips(in: hour)
                if Task.isCancelled { return }
                let first = clips.count
                clips += more
                table.insertRows(at: IndexSet(first..<clips.count))
            } catch {
                if Task.isCancelled { return }
                failed += 1
            }
        }
        listStatus.stringValue = "\(clips.count) clip\(clips.count == 1 ? "" : "s")"
            + (failed == 0 ? "" : " · some couldn't be loaded, try Refresh")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { clips.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
            let c = NSTableCellView()
            let label = NSTextField(labelWithString: "")
            label.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(label)
            c.textField = label
            c.identifier = id
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                label.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            ])
            return c
        }()
        cell.textField?.stringValue = clips[row].date.formatted(date: .omitted, time: .standard)
        return cell
    }

    // MARK: Playback

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard clips.indices.contains(table.selectedRow) else { return }
        let clip = clips[table.selectedRow]
        if current?.clip == clip { return }
        playTask?.cancel()
        player.player?.pause()
        player.player = nil
        current = nil
        saveButton.isEnabled = false
        progress.doubleValue = 0
        show("Getting clip from the camera…", downloading: true)
        playTask = Task { [library, progress] in
            do {
                // Lets arrow keys skim the list without starting a download for every row.
                try await Task.sleep(nanoseconds: 250_000_000)
                let url = try await library.download(clip) { value in
                    MainActor.assumeIsolated { progress.doubleValue = value }
                }
                guard try await AVURLAsset(url: url).load(.isPlayable) else { throw StreamError("This clip is damaged and can't be played.") }
                try Task.checkCancellation()
                current = (clip, url)
                saveButton.isEnabled = true
                show(nil)
                player.player = AVPlayer(url: url)
                player.player?.play()
            } catch {
                if !Task.isCancelled { show(error.localizedDescription) }
            }
        }
    }

    @objc private func save() {
        guard let (clip, url) = current else { return }
        let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("Doggie Cam")
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let file = folder.appendingPathComponent("Clip \(f.string(from: clip.date)).mp4")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: file.path) { try FileManager.default.copyItem(at: url, to: file) }
            listStatus.stringValue = "Saved to Movies › Doggie Cam"
        } catch {
            listStatus.stringValue = "Couldn't save the clip"
        }
    }

    func windowWillClose(_ notification: Notification) { shutDown() }

    /// Stops playback and downloads, and removes the temporary copies.
    func shutDown() {
        listTask?.cancel()
        playTask?.cancel()
        library.cancel()
        player.player?.pause()
        player.player = nil
        try? FileManager.default.removeItem(at: cache)
    }
}
