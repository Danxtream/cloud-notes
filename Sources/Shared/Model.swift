// Licensed under GPL-3.0-only with an additional term under section 7(b); see LICENSE and NOTICE.md.

import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import CryptoKit
import Combine
import Network

@MainActor final class NotesModel: ObservableObject {
    @Published var notes: [NoteRecord] = []
    @Published var folders: [FolderRecord] = []
    @Published var selection: String?
    @Published var folder = "all"
    @Published var search = ""
    @Published var title = ""
    @Published var body = ""
    /// The open note's text with its formatting, kept in step with `body` by an editor that shows formatting; nil
    /// when the note's formatting cannot be read. A plain-text editor leaves it behind, and its text is saved plain.
    @Published var styledBody: [RichRun]?
    @Published var status = "Connect your Samsung account to load your notes."
    @Published var busy = false
    @Published var draftConflict = false
    /// Notes with a local draft not yet saved to Samsung Cloud (see `syncPending`).
    @Published var pending: Set<String> = []
    /// Notes changed both here and on another device since the draft was made; the user chooses a version.
    @Published var conflicted: Set<String> = []
    /// Whether this device has a network connection.
    @Published var online = true
    private var pathMonitor: NWPathMonitor?
    private var retryTask: Task<Void, Never>?
    private var syncing = false
    /// When the library was last read from Samsung Cloud; see `becameActive`.
    private var lastRefresh: Date?
    /// Coming to the front refreshes the library at most this often (seconds).
    static let activationRefreshInterval: TimeInterval = 60
    private var outsideChangeTask: Task<Void, Never>?
    @Published var error: String?
    /// Cloud saves under way; autosave uploads in the background, so editing never waits for them.
    @Published var savesInFlight = 0
    /// Why the last save failed, shown next to Retry; nil after a successful save.
    @Published var saveError: String?
    @Published var lastSaved: Date?
    private var autosaveTask: Task<Void, Never>?
    /// An edit goes to Samsung Cloud one second after typing pauses, and at least every ten seconds during continuous
    /// typing. Uploads run in the background and text typed meanwhile is queued, so the editor never waits.
    static let autosaveDelay: UInt64 = 1_000_000_000
    static let autosaveMaxWait: TimeInterval = 10
    /// When the oldest edit not yet sent to Samsung Cloud was made.
    private var unsavedSince: Date?
    @Published var account = ""
    @Published var document: CloudDocument?
    private var client: CloudClient?
    private var cache: NoteCache?
    private(set) var downloadedNotes = 0
    private var loaded: [String: CloudDocument] = [:]
    private var generation = 0
    private var draftTask: Task<Void, Never>?
    /// Opens the newest note after loading. Compact layouts navigate on selection, so they opt out.
    var autoSelectFirst = true
    var dirty: Bool { document.map { $0.title != title || $0.body != body || (styledBody != nil && styledBody != $0.styledBody) } ?? false }
    /// `styledBody` as a draft stores it.
    private var styledDraft: String? { styledBody.map { RichText(runs: $0, defaults: document?.richBody?.commonStyles ?? RichText.defaultStyles).encoded } }
    var visibleNotes: [NoteRecord] {
        sort.sorted(notes.filter { note in
            let inFolder = folder == "all" ? !note.trashed : folder == "trash" ? note.trashed
                : folder == "favorites" ? note.isFavorite && !note.trashed : note.folder == folder && !note.trashed
            return inFolder && (search.isEmpty || (note.title + " " + note.snippet).localizedCaseInsensitiveContains(search))
        })
    }
    /// The note list's order, kept on this device for every folder.
    @Published var sort: NoteSort = UserDefaults.standard.data(forKey: "noteSort").flatMap { try? JSONDecoder().decode(NoteSort.self, from: $0) } ?? NoteSort() {
        didSet { if let data = try? JSONEncoder().encode(sort) { UserDefaults.standard.set(data, forKey: "noteSort") } }
    }
    var editable: Bool {
        guard let doc = document else { return false }
        return doc.resource.attr("isLocked") != "true" && doc.resource.attr("isEncrypted") != "true" && doc.textIssue == nil && folder != "trash" && !draftConflict
    }
    func connect(cacheOnly: Bool = false) async {
        do {
            let session = try transientSession ?? SessionStore.load()
            preserveDraft()
            client = CloudClient(account: session); account = session.account
            loaded = [:]; document = nil; selection = nil; notes = []; folders = []
            cache = try NoteCache(session: session)
            restoreCache()
            if let id = selection { await open(id) }
            watchNetwork()
            if !cacheOnly { await refreshAndSync() }
        } catch { status = error.localizedDescription }
    }
    /// Refreshes the library, then saves notes waiting to sync.
    func refreshAndSync() async { await refresh(); await syncPending() }
    /// Shows a change made outside this window, such as `scnotes` (and so the Claude connector) saving a note: at once
    /// from the shared cache, which scnotes updates after saving a note, then from Samsung Cloud as Refresh does, which
    /// also catches folder changes and takes several seconds. A short pause lets several writes in a row share one
    /// refresh. A note with unsaved typing keeps it (see `refresh`), and its next save meets the usual conflict check.
    func libraryChangedElsewhere() {
        outsideChangeTask?.cancel()
        outsideChangeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            // A refresh, sync or library action under way may have read the library before the change: wait for it.
            for _ in 0..<150 where !Task.isCancelled && (self?.busy == true || self?.syncing == true) {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            guard !Task.isCancelled else { return }
            // Its own task: a newer change cancels this one, and cancelling would abort the refresh's requests.
            Task {
                await self?.refresh(fromCache: true)
                await self?.refreshAndSync()
            }
        }
    }
    /// Refreshes when the app comes to the front, at most once a minute, so changes from the phone show up without
    /// Refresh. Skipped until the first refresh after connecting, and while a refresh or sync is under way.
    func becameActive() {
        guard client != nil, !busy, !syncing, let lastRefresh,
              Date().timeIntervalSince(lastRefresh) >= Self.activationRefreshInterval else { return }
        Task { await refreshAndSync() }
    }
    /// Follows the network: when the connection comes back, the library is refreshed and waiting notes are saved.
    private func watchNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.online != up else { return }
                self.online = up
                if up { await self.refreshAndSync() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "local.samsung-cloud-notes.network"))
        pathMonitor = monitor
    }
    /// Saves every note with an unsaved local draft, oldest first, as Samsung Notes keeps its notes in step: the open
    /// note through its usual save, others from the newest cloud revision when the draft was made from it. A note
    /// another device changed meanwhile is marked conflicted for the user to settle (see `resolveConflict`). Runs at
    /// start, after Refresh, when the network comes back and, while notes are still waiting, every two minutes.
    func syncPending() async {
        guard let client, online, !syncing, !busy else { return }
        syncing = true; defer { syncing = false }
        retryTask?.cancel()
        for (id, values) in LocalStore.unsavedDrafts() {
            guard notes.contains(where: { $0.id == id && !$0.trashed && !$0.locked && !$0.encrypted }), !uploading.contains(id) else { continue }
            if id == selection { if dirty, !draftConflict { await save() }; continue }
            do {
                let current = try await client.download(id)
                loaded[id] = current
                switch DraftSync.decide(values, current: current) {
                case .upToDate:
                    try LocalStore.writeDraft(id: id, title: current.title, body: current.body, commit: current.commit, styled: current.bodyObject?.value("text"), saved: true)
                    conflicted.remove(id)
                case .conflict: conflicted.insert(id)
                case .save:
                    let styled = values["styled"].flatMap { try? RichText(encoded: $0) }.map { RichText.numbered($0.styledRuns) }
                    await upload(current, title: values["title"] ?? current.title, body: values["body"] ?? current.body, styled: styled)
                }
            } catch { break }
        }
        updatePending()
        if online, !pending.subtracting(conflicted).isEmpty {
            retryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                if !Task.isCancelled { await self?.syncPending() }
            }
        }
    }
    /// `pending` from the drafts on disk: notes in the library with unsaved work.
    func updatePending() {
        let ids = Set(LocalStore.unsavedDrafts().map(\.id))
        pending = Set(notes.filter { ids.contains($0.id) && !$0.trashed }.map(\.id))
        conflicted.formIntersection(pending)
    }
    /// One line on notes waiting to sync, or nil when every note is saved.
    var syncSummary: String? {
        let waiting = pending.subtracting(conflicted).count, conflicts = conflicted.count
        var parts: [String] = []
        if waiting > 0 { parts.append(waiting == 1 ? "1 note waiting to sync" : "\(waiting) notes waiting to sync") }
        if conflicts > 0 { parts.append(conflicts == 1 ? "1 note changed on another device" : "\(conflicts) notes changed on another device") }
        return parts.isEmpty ? nil : (online ? "" : "Offline · ") + parts.joined(separator: " · ")
    }
    /// Settles note `id`, changed both here and on another device, as Samsung Notes does (see `ConflictChoice`). "Keep
    /// both" saves this Mac's version as a new note "Title (Mac)" in the same folder, formatting included.
    func resolveConflict(_ id: String, _ choice: ConflictChoice) async {
        guard let client else { return }
        status = "Settling the note…"
        // Wait for a refresh or sync already under way rather than dropping the choice.
        for _ in 0..<150 where busy || syncing { try? await Task.sleep(nanoseconds: 200_000_000) }
        guard !busy else { status = "Still busy; choose the version again in a moment."; return }
        guard let values = LocalStore.draft(id: id), values["saved"] != "true" else {
            status = "This note has no unsaved version on this Mac any more."; conflicted.remove(id); draftConflict = false; return
        }
        busy = true
        do {
            let current = try await client.download(id)
            loaded[id] = current
            let title = values["title"] ?? current.title, body = values["body"] ?? current.body
            let styled = values["styled"].flatMap { try? RichText(encoded: $0) }.map { RichText.numbered($0.styledRuns) }
            switch choice {
            case .keepThisMac:
                busy = false
                if selection == id { document = current; draftConflict = false }
                guard await uploadOnce(current, title: title, body: body, styled: styled) != nil else { return }
                status = "Kept this Mac's version. The other version is in Local copies → Backups."
            case .keepOther:
                try LocalStore.archiveDraft(id: id)
                try LocalStore.writeDraft(id: id, title: current.title, body: current.body, commit: current.commit, styled: current.bodyObject?.value("text"), saved: true)
                busy = false
                status = "Kept the other version. This Mac's version is in Local copies → DraftHistory."
            case .keepBoth:
                let folder = notes.first { $0.id == id }.map { $0.folder.isEmpty || $0.folder.contains(":///") ? "root" : $0.folder } ?? "root"
                let template = try LocalStore.noteTemplate(choosingFrom: notes.compactMap { loaded[$0.id] ?? cache?.document($0) })
                var copy = try await client.createNote(title: (title.isEmpty ? "Untitled" : title) + " (Mac)", body: body, in: folder, template: template)
                if let styled, copy.body == body { copy = try await client.save(copy, title: copy.title, body: body, styled: styled) }
                try LocalStore.archiveDraft(id: id)
                try LocalStore.writeDraft(id: id, title: current.title, body: current.body, commit: current.commit, styled: current.bodyObject?.value("text"), saved: true)
                busy = false
                status = "Kept both: this Mac's version is now \"\(copy.title)\"."
            }
            conflicted.remove(id)
            await refresh()
            updatePending()
            if selection == id { await open(id) }
        } catch { busy = false; self.error = error.localizedDescription; status = "The note was not settled." }
    }
    func signIn(useAnotherAccount: Bool = false) async {
        guard !busy else { return }
        busy = true; preserveDraft()
        do {
            let credentials: NativeCredentials
            if !useAnotherAccount, let saved = try NativeAuthStore.loadIfPresent() { credentials = saved; status = "Connecting your saved Samsung sign-in…" }
            else { credentials = try await SamsungSignIn.shared.signIn(status: { self.status = $0 }) }
            let session: AccountSession
            do { session = try await SamsungSignIn.shared.cloudSession(credentials) }
            catch let error as SamsungHTTPError where error.path.hasPrefix("/auth/oauth2/") && [400, 401, 403].contains(error.status) {
                status = "Samsung needs a new browser sign-in…"
                let fresh = try await SamsungSignIn.shared.signIn(status: { self.status = $0 })
                session = try await SamsungSignIn.shared.cloudSession(fresh)
            }
            status = "Checking Notes access…"
            _ = try await CloudClient(account: session).loadIndex()
            try SessionStore.save(session)
            busy = false
            await connect()
        } catch { busy = false; self.error = error.localizedDescription; status = "Samsung sign-in did not finish. Your existing notes and local drafts are retained." }
    }
    func signOut() {
        guard !busy else { return }
        do {
            if let document, dirty, !draftConflict {
                try LocalStore.writeDraft(id: document.serverID, title: title, body: body, commit: document.commit, styled: styledDraft)
            }
            try SamsungSignIn.shared.signOut()
            generation += 1
            draftTask?.cancel(); draftTask = nil
            transientSession = nil
            client = nil; cache = nil; loaded = [:]
            document = nil; selection = nil; notes = []; folders = []
            title = ""; body = ""; styledBody = nil; account = ""; folder = "all"; search = ""
            draftConflict = false; downloadedNotes = 0
            pending = []; conflicted = []; retryTask?.cancel(); retryTask = nil
            error = nil
            status = "Signed out. Sign in with Samsung to load your notes."
        } catch { self.error = "Could not log out: " + error.localizedDescription }
    }
    func restoreCache() {
        guard let snapshot = cache?.snapshot() else { return }
        notes = snapshot.index.notes; folders = snapshot.index.folders
        for record in notes {
            if let doc = cache?.document(record) { loaded[record.id] = doc }
        }
        if autoSelectFirst { selection = visibleNotes.first?.id }
        updatePending()
        status = "Cached notes · Last synced " + snapshot.updated.formatted(date: .abbreviated, time: .shortened)
    }
    /// Reads the note list from Samsung Cloud and downloads changed notes. With `fromCache` it reads the list scnotes
    /// keeps in the shared cache instead, which takes no network time: scnotes updates that list after it saves a note.
    /// A cache refresh downloads nothing and leaves the cache as it is.
    func refresh(fromCache: Bool = false) async {
        guard let client, !busy else { return }
        preserveDraft()
        busy = true; downloadedNotes = 0
        if !fromCache { lastRefresh = Date(); status = notes.isEmpty ? "Reading Samsung Cloud…" : "Checking Samsung Cloud for changes…" }
        defer { busy = false }
        do {
            let previous = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.commit) })
            let index: CloudIndex
            if fromCache { guard let snapshot = cache?.snapshot() else { return }; index = snapshot.index }
            else { index = try await client.loadIndex() }
            notes = index.notes; folders = index.folders
            let allowed = Set(notes.filter { !$0.locked && !$0.encrypted }.map(\.id))
            loaded = loaded.filter { allowed.contains($0.key) }
            var failures = 0
            for record in notes {
                if record.locked || record.encrypted { continue }
                var doc: CloudDocument?
                if previous[record.id] == record.commit, let existing = loaded[record.id] { doc = existing }
                else if let cached = cache?.document(record) { doc = cached; loaded[record.id] = cached }
                else if fromCache { continue }
                else {
                    do {
                        let fresh = try await client.download(record.id)
                        downloadedNotes += 1; loaded[record.id] = fresh; doc = fresh
                        try cache?.save(fresh, revision: record.commit)
                    } catch {
                        if error is CancellationError { throw error }
                        // Never label an old document as matching a new revision.
                        loaded.removeValue(forKey: record.id); doc = nil; failures += 1
                    }
                }
                if let doc, let i = notes.firstIndex(where: { $0.id == record.id }) { describe(i, document: doc) }
            }
            if !fromCache {
                try cache?.prune(notes)
                try cache?.saveIndex(CloudIndex(notes: notes, folders: folders))
            }
            if let id = selection, !notes.contains(where: { $0.id == id && !$0.locked && !$0.encrypted }) {
                selection = nil; document = nil
            }
            // A note moved to the Trash elsewhere (another device, scnotes) closes as this app's own Trash closes it;
            // typing since the refresh began is kept as a draft.
            var trashedElsewhere = false
            if let id = selection, folder != "trash", notes.contains(where: { $0.id == id && $0.trashed }) {
                preserveDraft(); hideSelection(in: [id]); trashedElsewhere = true
            }
            if selection == nil, autoSelectFirst { selection = visibleNotes.first?.id }
            // A local draft keeps its original cloud baseline for conflict checks.
            if let id = selection, !dirty { await open(id) }
            status = "\(notes.filter { !$0.trashed }.count) notes · Updated \(Date().formatted(date: .omitted, time: .shortened))"
            if failures > 0 { status += " · \(failures) notes could not be downloaded" }
            if trashedElsewhere { status += " · The open note was moved to the Trash" }
        } catch let error as SamsungHTTPError where error.path.hasPrefix("/auth/oauth2/") && [400, 401, 403].contains(error.status) {
            status = "Samsung sign-in expired · Cached notes and drafts retained. Choose Sign in with Samsung to reconnect."
        } catch {
            status = notes.isEmpty ? "Could not reach Samsung Cloud. Try Refresh." : "Offline · Showing cached notes and local drafts. Try Refresh to reconnect."
            if notes.isEmpty { self.error = error.localizedDescription }
        }
    }
    /// Where a new folder goes: inside the selected folder, or at the top level when All notes, Trash or a built-in folder is selected.
    var newFolderParent: String { folders.contains { $0.id == folder } && !folder.contains(":///") ? folder : "root" }
    /// Creates and selects the local folder before submitting the same ID to Samsung Cloud.
    func createFolder(named name: String, in parent: String? = nil) async {
        guard let client, !busy else { return }
        let created = FolderRecord(id: UUID().uuidString.lowercased(), name: name, parent: parent ?? newFolderParent)
        await applyFolderCreation(created) { folder in
            _ = try await client.createFolder(named: folder.name, in: folder.parent, id: folder.id)
        }
    }
    func renameFolder(_ id: String, to name: String) async {
        guard let client, !busy else { return }
        await applyFolderEdit(id, name: name) { try await client.renameFolder(id, to: name) }
    }
    /// Update the visible tree before the first network suspension; the client verifies the cloud parent.
    func moveFolder(_ id: String, to parent: String) async {
        guard let client, !busy else { return }
        await applyFolderMove(id, to: parent) { try await client.moveFolder(id, to: parent) }
    }
    /// Serializes tree changes while syncing, preserving note selection and rolling back an unconfirmed move.
    /// The sync operation is supplied separately so timing and failure behavior can be checked offline.
    func applyFolderMove(_ id: String, to parent: String, sync: () async throws -> Void) async {
        guard !busy, let source = folders.first(where: { $0.id == id }) else { return }
        guard source.parent != parent else { return }
        do {
            guard !id.contains(":///"), !parent.contains(":///") else { throw NotesError.message("Built-in folders cannot be moved or contain subfolders.") }
            var seen: Set<String> = [id], current = parent
            while current != "root" {
                guard seen.insert(current).inserted, !current.contains(":///"), let next = folders.first(where: { $0.id == current }) else {
                    throw NotesError.message("The destination is missing or would create a circular folder tree.")
                }
                current = next.parent
            }
            guard !folders.contains(where: { $0.id != id && $0.parent == parent && $0.name.compare(source.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) else {
                throw NotesError.message("A folder with this name already exists there.")
            }
        } catch { self.error = error.localizedDescription; return }
        preserveDraft()
        let previous = folders
        var moved = source; moved.parent = parent
        // Append to match the cloud move's ordering after the destination's existing children.
        folders = folders.filter { $0.id != id } + [moved]
        busy = true; status = "Folder moved locally · Syncing…"
        defer { busy = false }
        do { try await sync() }
        catch {
            folders = previous
            self.error = error.localizedDescription
            status = "Folder sync failed · Previous position restored. Refresh before trying again."
            return
        }
        status = "Moved folder to \(parent == "root" ? "the top level" : folders.path(of: parent)) · Synced"
        // Do not reload the full library: the cloud parent has already been read back and confirmed.
        do { try cache?.saveIndex(CloudIndex(notes: notes, folders: folders)) }
        catch { self.error = "The folder synced, but its local cache could not be updated: " + error.localizedDescription }
    }
    /// Synthetic model regression checks; no account, network or cache is opened.
    static func testImmediateFolderMoves() async throws {
        let model = NotesModel()
        let initial = [FolderRecord(id: "a", name: "A", parent: "root"), FolderRecord(id: "b", name: "B", parent: "a", color: 7),
                       FolderRecord(id: "c", name: "C", parent: "root"), FolderRecord(id: "d", name: "D", parent: "b")]
        model.folders = initial; model.folder = "b"
        var submitted = false
        await model.applyFolderMove("b", to: "c") {
            submitted = true
            guard model.folders.first(where: { $0.id == "b" })?.parent == "c", model.busy else {
                throw NotesError.message("The local tree did not move before syncing.")
            }
            await Task.yield()
            guard model.folders.first(where: { $0.id == "b" })?.parent == "c" else { throw NotesError.message("Move disappeared while syncing.") }
        }
        guard submitted, model.error == nil, !model.busy, model.folder == "b",
              model.folders.first(where: { $0.id == "b" })?.parent == "c",
              model.folders.first(where: { $0.id == "b" })?.color == 7,
              model.folders.first(where: { $0.id == "d" })?.parent == "b" else { throw NotesError.message("Immediate folder move failed.") }
        model.folders = initial
        await model.applyFolderMove("b", to: "c") { throw NotesError.message("Synthetic sync failure") }
        guard model.folders.map(\.parent) == initial.map(\.parent), model.folders.map(\.id) == initial.map(\.id),
              model.error == "Synthetic sync failure", !model.busy else { throw NotesError.message("Failed move was not rolled back.") }
        for (source, destination) in [("a", "d"), ("b", "b"), ("b", "missing")] {
            submitted = false; model.error = nil
            await model.applyFolderMove(source, to: destination) { submitted = true }
            guard !submitted, model.error != nil, model.folders.map(\.parent) == initial.map(\.parent) else { throw NotesError.message("Invalid local move was submitted.") }
        }
    }
    /// Removes the branch and trashes its notes locally before syncing; locked contents are refused locally too.
    func trashFolder(_ id: String) async {
        guard let client, !busy else { return }
        let locked = Set(notes.filter { $0.locked || $0.encrypted }.map(\.resourceID))
        await applyFolderTrash(id) { try await client.trashFolder(id, locked: locked) }
    }
    func setFolderColor(_ id: String, _ color: FolderColor) async {
        guard let client, !busy else { return }
        await applyFolderEdit(id, color: color) { try await client.setFolderColor(id, color) }
    }
    /// Creates a text note in the selected folder (none for All notes, Trash or a built-in folder), refreshes the
    /// library and opens the new note. The first time, the simplest cached text note lends its structure.
    func createNote(title: String) async {
        guard let client, !busy else { return }
        busy = true; status = "Creating note…"
        do {
            let template = try LocalStore.noteTemplate(choosingFrom: notes.compactMap { loaded[$0.id] ?? cache?.document($0) })
            let created = try await client.createNote(title: title, body: "", in: newFolderParent, template: template)
            busy = false
            await refresh()
            selection = created.serverID
            status = "Created note \(created.title.isEmpty ? "(untitled)" : created.title)"
        } catch { busy = false; self.error = error.localizedDescription; status = "The note was not created." }
    }
    /// Stars or unstars a note through the usual save path (one upload per note), so it can't collide with an autosave.
    /// An open note keeps its current text; another note is downloaded first so the star goes onto the newest revision.
    func setFavorite(_ id: String, _ on: Bool) async {
        guard let client, !busy, let index = notes.firstIndex(where: { $0.id == id }) else { return }
        let previous = notes[index].favorite
        notes[index].favorite = on
        starChanges[id] = on
        do {
            let isOpen = selection == id && document != nil
            let base = isOpen ? document! : try await client.download(id)
            if !isOpen { loaded[id] = base }
            await upload(base, title: isOpen ? title : base.title, body: isOpen ? body : base.body, styled: isOpen ? styledBody : nil)
            if starChanges[id] == nil { status = on ? "Added to Favorites." : "Removed from Favorites." }
            else if starChanges[id] == on, !uploading.contains(id) {
                starChanges[id] = nil
                if let index = notes.firstIndex(where: { $0.id == id }) { notes[index].favorite = previous }
                error = saveError ?? "The favorite change was not confirmed. Refresh before trying again."
            }
        } catch {
            if starChanges[id] == on {
                starChanges[id] = nil
                if let index = notes.firstIndex(where: { $0.id == id }) { notes[index].favorite = previous }
            }
            self.error = error.localizedDescription
        }
    }
    enum NoteChange { case trash, restore, deleteForever }
    /// Update Trash and the note list immediately, then confirm the change with Samsung Cloud.
    func change(note id: String, _ change: NoteChange) async {
        guard let client, !busy, let note = notes.first(where: { $0.id == id }) else { return }
        let originalFolders = folders
        await applyNoteChange(id, change) {
            switch change {
            case .trash: return try await client.setNoteState(note, to: "trashed", folders: originalFolders)
            case .restore: return try await client.setNoteState(note, to: "normal", folders: originalFolders)
            case .deleteForever: try await client.deleteNote(note, folders: originalFolders); return nil
            }
        }
    }
    /// Moves note `id` into folder `parent` ("root" for no folder): the list changes at once, then Samsung Cloud confirms
    /// it, and a failed move puts the note back.
    func moveNote(_ id: String, to parent: String) async {
        guard let client, !busy, let note = notes.first(where: { $0.id == id }) else { return }
        let originalFolders = folders
        await applyNoteMove(id, to: parent) { try await client.moveNote(note, to: parent, folders: originalFolders) }
    }
    private func describe(_ index: Int, document: CloudDocument) {
        notes[index].describe(document)
        if let desired = starChanges[notes[index].id] { notes[index].favorite = desired }
    }
    func select(_ id: String?) async {
        autosaveTask?.cancel()
        preserveDraft()
        // Save the note being left in the background so the next one opens at once.
        if let document, dirty, !draftConflict {
            let title = self.title, body = self.body, styled = styledBody
            Task { await upload(document, title: title, body: body, styled: styled) }
        }
        if let id { await open(id) } else { document = nil }
    }
    func open(_ id: String, force: Bool = false) async {
        guard let client else { return }
        generation += 1; let taskGeneration = generation
        do {
            let doc: CloudDocument
            if !force, let cached = loaded[id] { doc = cached }
            else {
                doc = try await client.download(id); loaded[id] = doc
                if let record = notes.first(where: { $0.id == id }) { try cache?.save(doc, revision: record.commit) }
            }
            guard generation == taskGeneration, selection == id else { return }
            document = doc; title = doc.title; body = doc.body; styledBody = doc.styledBody; draftConflict = false
            if force {
                try LocalStore.archiveDraft(id: id)
                try LocalStore.writeDraft(id: id, title: doc.title, body: doc.body, commit: doc.commit, styled: doc.bodyObject?.value("text"), saved: true)
            }
            if !force, let draftURL = try? LocalStore.directory("Drafts").appendingPathComponent(id + ".json"),
               let draft = LocalSeal.read(draftURL),
               let values = try? JSONSerialization.jsonObject(with: draft) as? [String: String],
               let draftTitle = values["title"], let draftBody = values["body"],
               draftBody != doc.body || draftTitle != doc.title || (values["styled"] != nil && values["styled"] != doc.bodyObject?.value("text")) {
                if values["saved"] == "true" {
                    // Only a copy of what this Mac saved earlier; the cloud copy is newer (saved on another device), so the
                    // copy goes to the draft history and the cloud copy is shown.
                    try LocalStore.archiveDraft(id: id)
                    try LocalStore.writeDraft(id: id, title: doc.title, body: doc.body, commit: doc.commit, styled: doc.bodyObject?.value("text"), saved: true)
                } else {
                    title = draftTitle; body = draftBody
                    styledBody = values["styled"].flatMap { try? RichText(encoded: $0) }.map { RichText.numbered($0.styledRuns) }
                    draftConflict = values["commit"] != doc.commit
                    if draftConflict { conflicted.insert(id) }
                    status = draftConflict ? "This note changed on another device too. Choose which version to keep." : "Recovered unsaved changes; saving them to Samsung Cloud."
                }
            }
        } catch {
            guard generation == taskGeneration, selection == id else { return }
            self.error = error.localizedDescription
        }
    }
    func preserveDraft() {
        guard let document, dirty, !draftConflict else { return }
        do { try LocalStore.writeDraft(id: document.serverID, title: title, body: body, commit: document.commit, styled: styledDraft); pending.insert(document.serverID) }
        catch { self.error = "Could not save your local draft: " + error.localizedDescription }
    }
    func scheduleDraft() {
        draftTask?.cancel()
        draftTask = Task { try? await Task.sleep(nanoseconds: 600_000_000); if !Task.isCancelled { preserveDraft() } }
    }
    /// Called for every change to the title or text: keeps a local draft at once and saves to Samsung Cloud after a pause.
    func edited() { scheduleDraft(); scheduleAutosave() }
    func scheduleAutosave() {
        autosaveTask?.cancel()
        guard dirty, editable else { unsavedSince = nil; return }
        let since = unsavedSince ?? Date(); unsavedSince = since
        let wait = Date().timeIntervalSince(since) >= Self.autosaveMaxWait ? 0 : Self.autosaveDelay
        autosaveTask = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(nanoseconds: wait) }
            guard !Task.isCancelled else { return }
            // The upload gets its own task: this timer is cancelled by the next keystroke (and by save itself), and
            // cancelling a task aborts its network requests ("cancelled").
            Task { await self?.save() }
        }
    }
    /// One line on where the open note stands: saving, saved, not saved, or changes waiting for the next autosave.
    var saveStatus: String {
        if draftConflict { return "Not saved: changed on another device" }
        if savesInFlight > 0 { return "Saving…" }
        if let saveError { return "Not saved: " + saveError }
        if dirty { return "Unsaved changes" }
        return lastSaved.map { "Saved \($0.formatted(date: .omitted, time: .shortened))" } ?? "Saved"
    }
    /// Saves the open note now (autosave, Retry). While another operation runs it tries again after the usual pause.
    func save() async {
        guard let document, dirty, !draftConflict else { return }
        if busy { scheduleAutosave(); return }
        autosaveTask?.cancel(); unsavedSince = nil
        preserveDraft()
        await upload(document, title: title, body: body, styled: styledBody)
    }
    /// Saves `title` and `body` of `document`, one upload per note at a time: a second upload from the same revision
    /// would be refused as a conflict, so text that arrives during an upload is queued and sent from the fresh revision.
    private func upload(_ document: CloudDocument, title: String, body: String, styled: [RichRun]?) async {
        let id = document.serverID
        guard !uploading.contains(id) else { queued[id] = (title, body, styled); return }
        uploading.insert(id); defer { uploading.remove(id) }
        var base = document, nextTitle = title, nextBody = body, nextStyled = styled
        while let fresh = await uploadOnce(base, title: nextTitle, body: nextBody, styled: nextStyled), let next = queued.removeValue(forKey: id),
              next.title != fresh.title || next.body != fresh.body || (next.styled != nil && next.styled != fresh.styledBody) || starChanges[id] != nil {
            base = fresh; nextTitle = next.title; nextBody = next.body; nextStyled = next.styled
        }
        queued[id] = nil
    }
    private var uploading: Set<String> = []
    private var queued: [String: (title: String, body: String, styled: [RichRun]?)] = [:]
    /// Star changes waiting to go up with the note's next save.
    private var starChanges: [String: Bool] = [:]
    /// One verified save. Typing that happened meanwhile is kept and saved next; a note changed on another device stops
    /// autosave and keeps the local draft. Returns the saved document, or nil when the save failed.
    private func uploadOnce(_ document: CloudDocument, title savedTitle: String, body savedBody: String, styled: [RichRun]?) async -> CloudDocument? {
        guard let client else { return nil }
        let id = document.serverID
        savesInFlight += 1; saveError = nil
        defer { savesInFlight -= 1 }
        do {
            // Use a fresh object so a failed upload cannot mutate the displayed baseline.
            let copy = try CloudDocument(serverID: id, data: document.original)
            let star = starChanges[id]
            let fresh = try await client.save(copy, title: savedTitle, body: savedBody, styled: styled, favorite: star)
            if star != nil, starChanges[id] == star { starChanges[id] = nil }
            loaded[id] = fresh
            if let i = notes.firstIndex(where: { $0.id == id }) {
                notes[i].commit = fresh.commit
                try cache?.save(fresh, revision: fresh.commit)
            }
            if selection == id, title != savedTitle || body != savedBody || (styled != nil && styledBody != styled) {
                // Typing that happened during the upload stays a draft, now on top of the new revision.
                self.document = fresh; preserveDraft()
            } else {
                // A copy of what was saved, marked so: once another device saves a newer revision it is not unsaved work.
                try LocalStore.writeDraft(id: id, title: savedTitle, body: savedBody, commit: fresh.commit, styled: fresh.bodyObject?.value("text"), saved: true)
                if selection == id { self.document = fresh }
                pending.remove(id); conflicted.remove(id)
            }
            if let i = notes.firstIndex(where: { $0.id == id }) { describe(i, document: fresh) }
            try cache?.saveIndex(CloudIndex(notes: notes, folders: folders))
            lastSaved = Date()
            status = "Saved to Samsung Cloud · \(Date().formatted(date: .omitted, time: .shortened))"
            if selection == id { scheduleAutosave() }
            return fresh
        } catch {
            LocalStore.logSaveFailure(id: id, reason: error.localizedDescription)
            if error.localizedDescription == CloudClient.changedElsewhere {
                if selection == id { draftConflict = true }
                conflicted.insert(id)
                status = "Not saved: \(savedTitle.isEmpty ? "this note" : savedTitle) changed on another device. Your text is kept as a local draft."
            } else {
                saveError = error.localizedDescription
                status = "Not saved: " + error.localizedDescription
            }
            return nil
        }
    }
    func attachmentData(_ asset: AssetRecord, document: CloudDocument) async throws -> Data {
        if let data = cache?.asset(id: asset.id, revision: document.commit) { return data }
        guard let client else { throw NotesError.message("Connect to Samsung Cloud to download this attachment.") }
        // Cached XML deliberately omits expiring signed download URLs.
        var current = asset
        if current.url == nil {
            let fresh = try await client.download(document.serverID)
            guard fresh.commit == document.commit, let found = fresh.assets.first(where: { $0.id == asset.id }) else {
                throw NotesError.message("This note changed. Refresh its cloud copy to open the attachment.")
            }
            current = found
        }
        let data = try await client.downloadAsset(current)
        try cache?.saveAsset(data, id: asset.id, revision: document.commit, sealed: BlockedNotes.contains(document.serverID))
        return data
    }
    func safeName(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_."))
        let result = value.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
        return String(result.prefix(100)).isEmpty ? "note" : String(result.prefix(100))
    }
}

extension NoteRecord {
    /// List metadata derived from a downloaded document.
    mutating func describe(_ document: CloudDocument) {
        let heading = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = document.body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        title = heading.isEmpty ? (firstLine.isEmpty ? "Untitled note" : firstLine) : heading
        snippet = String(document.body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        resourceID = document.resource.attr("id")
        favorite = document.isFavorite
        // Samsung Notes shows displayCreatedTime (milliseconds); the resource's createdTime is in microseconds.
        created = Double(document.resource.first("attributes")?.attr("displayCreatedTime") ?? "")
            ?? Double(document.resource.attr("createdTime")).map { $0 / 1000 }
    }
}

extension NotesModel {
    /// Apply before awaiting the network. Tree mutations are serialized; failures restore the cache as well.
    @discardableResult
    func syncLocalAction(_ action: String, apply: () -> Void, rollback: () -> Void, sync: () async throws -> Void) async -> Bool {
        guard !busy else { return false }
        preserveDraft(); busy = true
        defer { busy = false }
        apply()
        status = "\(action) locally · Syncing…"
        do { try await sync() }
        catch {
            rollback()
            try? cache?.saveIndex(CloudIndex(notes: notes, folders: folders))
            self.error = error.localizedDescription
            status = "Sync failed · Previous state restored. Refresh before trying again."
            return false
        }
        status = "\(action) · Synced"
        do { try cache?.saveIndex(CloudIndex(notes: notes, folders: folders)) }
        catch { self.error = "The change synced, but its local cache could not be updated: " + error.localizedDescription }
        return true
    }
    private func checkedFolderName(_ raw: String, parent: String, excluding id: String? = nil) throws -> String {
        let name = try CloudClient.folderName(raw)
        guard !folders.contains(where: { $0.id != id && $0.parent == parent && $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }) else {
            throw NotesError.message("A folder with this name already exists there.")
        }
        return name
    }
    func applyFolderCreation(_ candidate: FolderRecord, sync: (FolderRecord) async throws -> Void) async {
        guard !busy else { return }
        var created = candidate
        do {
            guard !created.parent.contains(":///"), created.parent == "root" || folders.contains(where: { $0.id == created.parent }) else {
                throw NotesError.message("That destination cannot contain a new folder. Refresh and try again.")
            }
            created.name = try checkedFolderName(created.name, parent: created.parent)
        } catch { self.error = error.localizedDescription; return }
        let previousFolder = folder, previousSelection = selection
        await syncLocalAction("Created folder", apply: {
            folders.append(created); folder = created.id
        }, rollback: {
            folders.removeAll { $0.id == created.id }
            if folder == created.id { folder = previousFolder; selection = previousSelection }
        }, sync: { try await sync(created) })
    }
    func applyFolderEdit(_ id: String, name: String? = nil, color: FolderColor? = nil, sync: () async throws -> Void) async {
        guard !busy, let original = folders.first(where: { $0.id == id }) else { return }
        guard !id.contains(":///") else { error = "Built-in folders cannot be edited."; return }
        var edited = original
        do { if let name { edited.name = try checkedFolderName(name, parent: original.parent, excluding: id) } }
        catch { self.error = error.localizedDescription; return }
        if let color { edited.color = color.stored }
        await syncLocalAction("Updated folder", apply: {
            if let i = folders.firstIndex(where: { $0.id == id }) { folders[i] = edited }
        }, rollback: {
            if let i = folders.firstIndex(where: { $0.id == id }) { folders[i] = original }
        }, sync: sync)
    }
    /// Cancel a stale note-open or autosave before hiding the selected note; its draft has already been preserved.
    private func hideSelection(in ids: Set<String>) {
        if let selection, ids.contains(selection) {
            generation += 1
            autosaveTask?.cancel(); draftTask?.cancel()
            document = nil; self.selection = nil
        }
    }
    func applyFolderTrash(_ id: String, sync: () async throws -> Void) async {
        guard !busy, folders.contains(where: { $0.id == id }) else { return }
        guard !id.contains(":///") else { error = "Built-in folders cannot be deleted."; return }
        let removed = Set([id] + folders.descendants(of: id))
        let affected = notes.filter { !$0.trashed && removed.contains($0.folder) }
        guard !affected.contains(where: { $0.locked || $0.encrypted }) else {
            error = "This folder holds a locked note. Unlock or move it in Samsung Notes first."; return
        }
        let ids = Set(affected.map(\.id))
        guard uploading.isDisjoint(with: ids) else { error = "A note in this folder is still saving. Try again when it finishes."; return }
        let previousFolders = folders, previousFolder = folder, previousSelection = selection
        let previousPending = pending.intersection(ids), previousConflicted = conflicted.intersection(ids)
        await syncLocalAction("Moved folder and its notes to Trash", apply: {
            hideSelection(in: ids)
            let now = Date().timeIntervalSince1970 * 1000
            for i in notes.indices where ids.contains(notes[i].id) {
                notes[i].restorePath = CloudClient.restorePath(of: notes[i].folder, folders: previousFolders)
                notes[i].trashed = true; notes[i].trashedTime = now
            }
            folders.removeAll { removed.contains($0.id) }
            if removed.contains(folder) { folder = "all" }
            pending.subtract(ids); conflicted.subtract(ids)
        }, rollback: {
            folders = previousFolders
            for original in affected {
                if let i = notes.firstIndex(where: { $0.id == original.id }) {
                    notes[i].folder = original.folder; notes[i].trashed = original.trashed
                    notes[i].trashedTime = original.trashedTime; notes[i].restorePath = original.restorePath
                }
            }
            if removed.contains(previousFolder), folder == "all", selection == nil { folder = previousFolder; selection = previousSelection }
            else if selection == nil, let previousSelection, ids.contains(previousSelection) { selection = previousSelection }
            pending.formUnion(previousPending); conflicted.formUnion(previousConflicted)
        }, sync: sync)
    }
    @discardableResult
    func applyNoteChange(_ id: String, _ change: NoteChange, sync: () async throws -> String?) async -> Bool {
        guard !busy, let index = notes.firstIndex(where: { $0.id == id }) else { return false }
        let original = notes[index]
        guard !uploading.contains(id) else { error = "This note is still saving. Try again when it finishes."; return false }
        guard change != .deleteForever || original.trashed else { error = "Move the note to Trash before deleting it for good."; return false }
        guard change != .restore || original.trashed, change != .trash || !original.trashed else { return false }
        let previousSelection = selection, wasPending = pending.contains(id), wasConflicted = conflicted.contains(id)
        return await syncLocalAction(change == .trash ? "Moved note to Trash" : change == .restore ? "Restored note" : "Deleted note", apply: {
            hideSelection(in: [id])
            switch change {
            case .trash:
                notes[index].restorePath = CloudClient.restorePath(of: original.folder, folders: folders)
                notes[index].folder = "root"; notes[index].trashed = true; notes[index].trashedTime = Date().timeIntervalSince1970 * 1000
            case .restore:
                notes[index].folder = CloudClient.restoreParent(original.restorePath ?? "", folders: folders)
                notes[index].trashed = false; notes[index].trashedTime = nil
            case .deleteForever: notes.remove(at: index)
            }
            pending.remove(id); conflicted.remove(id)
        }, rollback: {
            if let i = notes.firstIndex(where: { $0.id == id }) {
                notes[i].folder = original.folder; notes[i].trashed = original.trashed
                notes[i].trashedTime = original.trashedTime; notes[i].restorePath = original.restorePath
            } else { notes.insert(original, at: min(index, notes.count)) }
            if selection == nil, previousSelection == id { selection = id }
            if wasPending { pending.insert(id) }; if wasConflicted { conflicted.insert(id) }
        }, sync: {
            if let confirmedParent = try await sync(), let i = notes.firstIndex(where: { $0.id == id }) {
                notes[i].folder = confirmedParent
            }
        })
    }
    /// The local half of `moveNote`; the cloud step is supplied separately so it can be checked offline.
    @discardableResult
    func applyNoteMove(_ id: String, to parent: String, sync: () async throws -> Void) async -> Bool {
        guard !busy, let index = notes.firstIndex(where: { $0.id == id }), notes[index].folder != parent else { return false }
        let original = notes[index]
        do {
            guard !original.trashed else { throw NotesError.message("Restore the note from the Trash before moving it.") }
            guard !original.locked, !original.encrypted else { throw NotesError.message("Locked notes can only be moved in Samsung Notes.") }
            guard !parent.contains(":///"), !original.folder.contains(":///") else {
                throw NotesError.message("Notes can't be moved into or out of built-in folders such as Screen off memos.")
            }
            guard parent == "root" || folders.contains(where: { $0.id == parent }) else { throw NotesError.message("That folder no longer exists. Refresh and try again.") }
            guard !uploading.contains(id) else { throw NotesError.message("This note is still saving. Try again when it finishes.") }
        } catch { self.error = error.localizedDescription; return false }
        let previousSelection = selection
        return await syncLocalAction(parent == "root" ? "Moved note out of its folder" : "Moved note to \(folders.path(of: parent))", apply: {
            notes[index].folder = parent
            // A folder view no longer lists the note, so it closes there, as after Move to Trash.
            if folder != "all", folder != "favorites", folder != parent { hideSelection(in: [id]) }
        }, rollback: {
            if let i = notes.firstIndex(where: { $0.id == id }) { notes[i].folder = original.folder }
            if selection == nil, previousSelection == id { selection = id }
        }, sync: sync)
    }
}

extension NotesModel {
    /// Deferred synthetic syncs check the visible state before yielding, after yielding, and after success/failure.
    static func testImmediateLibraryActions() async throws {
        func check(_ condition: Bool, _ message: String) throws { if !condition { throw NotesError.message(message) } }
        func fixture() -> NotesModel {
            let m = NotesModel()
            m.folders = [FolderRecord(id: "a", name: "A", parent: "root"), FolderRecord(id: "b", name: "B", parent: "a"),
                         FolderRecord(id: "c", name: "C", parent: "root")]
            m.notes = [NoteRecord(id: "n", resourceID: "rn", commit: "old", modified: 1, locked: false, encrypted: false, folder: "b"),
                       NoteRecord(id: "other", resourceID: "ro", commit: "old", modified: 1, locked: false, encrypted: false, folder: "c")]
            m.folder = "b"; m.selection = "n"; m.pending = ["n"]
            return m
        }
        for fail in [false, true] {
            let m = fixture()
            await m.applyFolderTrash("a") {
                try check(m.folders.map(\.id) == ["c"] && m.notes[0].trashed && !m.notes[1].trashed, "Folder trash waited for sync or changed unrelated notes.")
                try check(m.folder == "all" && m.selection == nil && m.busy && !m.pending.contains("n"), "Folder trash selection or pending state mismatch.")
                await Task.yield()
                try check(m.notes[0].trashed && m.folders.count == 1, "Folder trash disappeared while syncing.")
                // An unrelated autosave completes while metadata sync is in flight; rollback must retain it.
                m.notes[1].commit = "new"
                if fail { throw NotesError.message("Synthetic sync failure") }
            }
            try check(!m.busy && m.notes[1].commit == "new", "Folder trash overwrote an unrelated save.")
            if fail {
                try check(m.error == "Synthetic sync failure" && m.folders.map(\.id) == ["a", "b", "c"] && !m.notes[0].trashed && m.folder == "b" && m.selection == "n" && m.pending.contains("n"), "Folder trash rollback mismatch.")
            } else { try check(m.error == nil && m.folders.count == 1 && m.notes[0].trashed, "Folder trash did not stay applied.") }
            for colorOnly in [false, true] {
                let edit = fixture()
                await edit.applyFolderEdit("b", name: colorOnly ? nil : "Renamed", color: colorOnly ? .blue : nil) {
                    try check(colorOnly ? edit.folders[1].folderColor == .blue : edit.folders[1].name == "Renamed", "Folder edit waited for cloud.")
                    await Task.yield()
                    if fail { throw NotesError.message("Synthetic sync failure") }
                }
                try check(!edit.busy, "Folder edit left busy set.")
                if fail { try check(edit.error == "Synthetic sync failure" && edit.folders[1].name == "B" && edit.folders[1].folderColor == .grey, "Folder edit rollback failed.") }
                else { try check(edit.error == nil && (colorOnly ? edit.folders[1].folderColor == .blue : edit.folders[1].name == "Renamed"), "Folder edit confirmation failed.") }
            }
            let create = fixture()
            await create.applyFolderCreation(FolderRecord(id: "new", name: " New ", parent: "c")) { added in
                try check(create.folders.last?.id == "new" && create.folder == "new" && added.name == "New", "Folder creation waited for cloud or changed its ID.")
                await Task.yield()
                if fail { throw NotesError.message("Synthetic sync failure") }
            }
            try check(!create.busy && (fail ? create.folders.count == 3 && create.folder == "b" : create.folders.count == 4 && create.folder == "new"), "Folder creation completion mismatch.")
            try check(fail ? create.error == "Synthetic sync failure" : create.error == nil, "Folder creation sync error mismatch.")
            let move = fixture()
            let moved = await move.applyNoteMove("n", to: "c") {
                try check(move.notes[0].folder == "c" && move.selection == nil && move.busy, "Note move waited for sync or kept the moved note open.")
                await Task.yield()
                if fail { throw NotesError.message("Synthetic sync failure") }
            }
            try check(moved != fail && !move.busy, "Note move completion mismatch.")
            if fail { try check(move.error == "Synthetic sync failure" && move.notes[0].folder == "b" && move.selection == "n", "Note move rollback failed.") }
            else { try check(move.error == nil && move.notes[0].folder == "c", "Note move did not stay applied.") }
            for change in [NoteChange.trash, .restore, .deleteForever] {
                let note = fixture()
                if change != .trash {
                    note.notes[0].trashed = true; note.notes[0].folder = "root"
                    note.notes[0].restorePath = "uncategorized:///A/B"
                    note.folder = "trash"
                }
                let initial = note.notes[0]
                let applied = await note.applyNoteChange("n", change) {
                    switch change {
                    case .trash: try check(note.notes[0].trashed && note.notes[0].folder == "root", "Note trash waited for sync.")
                    case .restore: try check(!note.notes[0].trashed && note.notes[0].folder == "b", "Note restore waited for sync or lost its folder.")
                    case .deleteForever: try check(!note.notes.contains(where: { $0.id == "n" }), "Permanent deletion waited for sync.")
                    }
                    await Task.yield()
                    if let i = note.notes.firstIndex(where: { $0.id == "other" }) { note.notes[i].commit = "new" }
                    if fail { throw NotesError.message("Synthetic sync failure") }
                    return change == .restore ? "b" : change == .trash ? "root" : nil
                }
                try check(applied != fail && !note.busy && note.notes.last?.commit == "new", "Note mutation completion or unrelated save mismatch.")
                if fail { try check(note.error == "Synthetic sync failure" && note.notes[0].id == "n" && note.notes[0].folder == initial.folder && note.notes[0].trashed == initial.trashed && note.selection == "n", "Note mutation rollback failed.") }
                else { try check(note.error == nil, "Note mutation did not confirm.") }
            }
        }
        let invalid = fixture(); var sent = false
        invalid.notes[0].locked = true
        await invalid.applyFolderTrash("a") { sent = true }
        try check(!sent && invalid.folders.count == 3 && !invalid.notes[0].trashed, "Locked contents were trashed locally.")
        invalid.notes[0].locked = false; invalid.error = nil
        await invalid.applyFolderEdit("b", name: " ") { sent = true }
        try check(!sent && invalid.error != nil && invalid.folders[1].name == "B", "Invalid folder name was submitted.")
        invalid.error = nil
        await invalid.applyFolderCreation(FolderRecord(id: "duplicate", name: "a", parent: "root")) { _ in sent = true }
        try check(!sent && invalid.error != nil && invalid.folders.count == 3, "Duplicate local folder was submitted.")
        invalid.error = nil
        let deleted = await invalid.applyNoteChange("n", .deleteForever) { sent = true; return nil }
        try check(!deleted && !sent && invalid.notes.count == 2, "A normal note was permanently deleted.")
        let builtIn = await invalid.applyNoteMove("n", to: "math:///") { sent = true }
        try check(!builtIn && !sent && invalid.error != nil && invalid.notes[0].folder == "b", "A note was moved into a built-in folder.")
        let star = fixture()
        let unstarred = try CloudDocument(serverID: "n", data: Data("<CompareNoteView><noteResource id=\"rn\"><attributes isFavorite=\"false\"/></noteResource><commitId>new</commitId></CompareNoteView>".utf8))
        star.starChanges["n"] = true; star.notes[0].favorite = true
        star.describe(0, document: unstarred)
        try check(star.notes[0].isFavorite, "An older document overwrote a pending local star.")
        star.starChanges["n"] = nil; star.describe(0, document: unstarred)
        try check(!star.notes[0].isFavorite, "A confirmed star state was not reflected.")
        // Optional restore paths retain compatibility with pre-2.0.2 cached records.
        let encoded = try JSONEncoder().encode(invalid.notes[0])
        var json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        json.removeValue(forKey: "restorePath")
        let old = try JSONDecoder().decode(NoteRecord.self, from: JSONSerialization.data(withJSONObject: json))
        try check(old.restorePath == nil, "Older cache no longer decodes.")
    }
}
