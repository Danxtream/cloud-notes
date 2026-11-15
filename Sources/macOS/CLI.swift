// Licensed under GPL-3.0-only with an additional term under section 7(b); see LICENSE and NOTICE.md.

import Foundation
import AppKit
import Security
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Terminal access to the signed app. It runs inside the app executable so the
/// credential helper accepts it exactly like the window app; `scnotes` is a
/// small wrapper installed by `install`.
enum CommandLineTool {
    static let wrapperName = "scnotes"
    static let usage = """
    \(appName) \(appVersion) command line

    Usage: scnotes <command> [options]

    Library
      status                         Account, cache and version information
      sync                           Download changed notes into the local cache
      list [--folder NAME|PATH] [--trash] [--limit N] [--sort modified|created|name] [--reverse]
                                     List notes, newest first, or by date created or name (A to Z);
                                     --reverse turns the order round
      folders [--xml]                List folders with their paths (Parent/Child) and colours, or Samsung's raw folder tree
      search QUERY                   Search titles and full typed text
      show NOTE [--markdown | --xml] Print a note's title and text, with its formatting as
                                     Markdown-style text, or the original XML

    Changes
      edit NOTE [--title TEXT] [--body TEXT | --body-file PATH|-] [--markdown] [--discard-draft]
                                     Replace title and/or typed text, then save to Samsung Cloud;
                                     with --markdown the text is Markdown-style and formatting is kept
      new TITLE [--folder PATH] [--body TEXT | --body-file PATH|-]
                                     Create a text note in Samsung Cloud from the template
      template NOTE                  Copy new notes' structure from NOTE instead of the automatic choice
      favorite NOTE / unfavorite NOTE
                                     Star or unstar a note (Favorites in Samsung Notes)
      trash NOTE                     Move a note to the Trash (Samsung Notes empties it after 30 days)
      restore NOTE                   Bring a note back from the Trash to its folder
      delete NOTE                    Delete a note that is in the Trash for good
      move NOTE FOLDER               Move a note into FOLDER, or out of every folder with /
      mkdir PATH                     Create a folder in Samsung Cloud, e.g. "Dev/New ideas"
      folder-color PATH COLOR        Give a folder one of Samsung Notes' colours: grey, red, orange, yellow,
                                     light-green, green, light-blue, blue, violet, light-purple, pink, light-brown
      rename-folder PATH NAME        Rename a folder
      trash-folder PATH              Move a folder, its subfolders and their notes to the Trash
      export NOTE DIRECTORY          Write NOTE.samsungnote (original XML, text, attachments)
      drawing NOTE OUTPUT.pdf        Write the approximate handwriting preview

    Account
      login                          Open the app to sign in with Samsung
      logout                         Remove the saved connection (cache and drafts remain)
      install [DIRECTORY]            Install the scnotes wrapper (default ~/.local/bin)

    Common options
      --json       Machine-readable output (status, list, folders, search, show)
      --offline    Use only the local cache; never contact Samsung

    NOTE is a note ID, a unique ID prefix, or an exact title.
    """

    struct Failure: LocalizedError {
        var message: String; var code: Int32 = 1
        var errorDescription: String? { message }
    }
    struct Options {
        var positional: [String] = []
        var flags: Set<String> = []
        var values: [String: String] = [:]
        func value(_ name: String) -> String? { values[name] }
        var json: Bool { flags.contains("json") }
        var offline: Bool { flags.contains("offline") }
    }
    static let valueOptions: Set<String> = ["folder", "limit", "title", "body", "body-file", "sort"]
    static let flagOptions: Set<String> = ["json", "offline", "trash", "xml", "markdown", "discard-draft", "help", "reverse"]
    /// Commands that write to Samsung Cloud. After one, a running app window refreshes (see `libraryChanged`).
    static let writeCommands: Set<String> = ["new", "edit", "favorite", "unfavorite", "trash", "restore", "delete", "move",
                                             "mkdir", "folder-color", "rename-folder", "trash-folder"]
    /// Tells a running app window that scnotes changed the library, so it shows the change without Refresh. It carries
    /// no note details: any process on this Mac can observe distributed notifications.
    static let libraryChanged = Notification.Name("local.samsung-cloud-notes.library-changed")
    /// Posts `libraryChanged` after a write command, also after a failed one, which may have reached Samsung Cloud
    /// before failing. AppKit holds distributed notifications for apps in the background unless they are sent at once.
    static func announceChange(after command: String) {
        guard writeCommands.contains(command) else { return }
        DistributedNotificationCenter.default().postNotificationName(libraryChanged, object: nil, userInfo: nil, deliverImmediately: true)
    }

    static func run(_ arguments: [String]) -> Never {
        guard let command = arguments.first, !["help", "-h", "--help"].contains(command) else { print(usage); exit(0) }
        if command == "version" || command == "--version" { print(appVersion); exit(0) }
        let options: Options
        do { options = try parse(Array(arguments.dropFirst())) }
        catch { fail(error) }
        if options.flags.contains("help") { print(usage); exit(0) }
        Task { @MainActor in
            do {
                try await perform(command, options)
                announceChange(after: command)
                exit(0)
            } catch { announceChange(after: command); fail(error) }
        }
        RunLoop.main.run()
        exit(0)
    }
    static func fail(_ error: Error) -> Never {
        fputs("scnotes: \(error.localizedDescription)\n", stderr)
        exit((error as? Failure)?.code ?? 1)
    }
    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options(); var index = 0
        while index < arguments.count {
            let argument = arguments[index]; index += 1
            guard argument.hasPrefix("--"), argument.count > 2 else { options.positional.append(argument); continue }
            var name = String(argument.dropFirst(2)); var inline: String?
            if let equals = name.firstIndex(of: "=") { inline = String(name[name.index(after: equals)...]); name = String(name[..<equals]) }
            if valueOptions.contains(name) {
                if let inline { options.values[name] = inline; continue }
                guard index < arguments.count else { throw Failure(message: "--\(name) needs a value.", code: 2) }
                options.values[name] = arguments[index]; index += 1
            } else if flagOptions.contains(name), inline == nil { options.flags.insert(name) }
            else { throw Failure(message: "Unknown option --\(name). Run scnotes help.", code: 2) }
        }
        return options
    }

    @MainActor static func perform(_ command: String, _ options: Options) async throws {
        func arguments(_ count: Int, _ names: String) throws {
            guard options.positional.count == count else { throw Failure(message: "Usage: scnotes \(command) \(names)", code: 2) }
        }
        switch command {
        case "status": try arguments(0, ""); try await status(options)
        case "sync":
            try arguments(0, "")
            let library = try await Library.load(offline: false, strict: true)
            print("\(library.index.notes.filter { !$0.trashed }.count) notes, \(library.index.folders.count) folders · downloaded \(library.downloaded) changed or missing documents.")
        case "list": try arguments(0, "[--folder NAME] [--trash] [--sort modified|created|name] [--reverse]"); try await list(options)
        case "folders":
            try arguments(0, "[--xml]")
            if options.flags.contains("xml") {
                if options.offline { throw Failure(message: "folders --xml reads Samsung Cloud; run it without --offline.", code: 2) }
                print(String(decoding: try await CloudClient(account: try SessionStore.load()).folderTreeXML(), as: UTF8.self))
                return
            }
            let library = try await Library.load(offline: options.offline)
            let folders = library.index.folders.listed(with: library.index.notes)
            if options.json { try printJSON(folders.map { ["id": $0.id, "name": $0.name, "parent": $0.parent, "path": folders.path(of: $0.id), "color": $0.folderColor.rawValue] }) }
            else {
                for folder in folders.sorted(by: { folders.path(of: $0.id).localizedStandardCompare(folders.path(of: $1.id)) == .orderedAscending }) {
                    print("\(folder.id)\t\(folders.path(of: folder.id))" + (folder.folderColor == .grey ? "" : "\t\(folder.folderColor.name.lowercased())"))
                }
            }
        case "folder-color":
            try arguments(2, "PATH COLOR")
            try await folderColor(options.positional[0], options.positional[1], options)
        case "rename-folder": try arguments(2, "PATH NAME"); try await renameFolder(options.positional[0], to: options.positional[1], options)
        case "trash-folder": try arguments(1, "PATH"); try await trashFolder(options.positional[0], options)
        case "search": try arguments(1, "QUERY"); try await search(options.positional[0], options)
        case "show": try arguments(1, "NOTE [--markdown | --xml]"); try await show(options.positional[0], options)
        case "edit": try arguments(1, "NOTE [--title TEXT] [--body TEXT | --body-file PATH|-] [--markdown]"); try await edit(options.positional[0], options)
        case "mkdir": try arguments(1, "PATH"); try await mkdir(options.positional[0], options)
        case "trash", "restore", "delete": try arguments(1, "NOTE"); try await change(command, options.positional[0], options)
        case "move": try arguments(2, "NOTE FOLDER"); try await move(options.positional[0], to: options.positional[1], options)
        case "favorite", "unfavorite": try arguments(1, "NOTE"); try await star(command == "favorite", options.positional[0], options)
        case "new": try arguments(1, "TITLE [--folder PATH] [--body TEXT | --body-file PATH|-]"); try await new(options.positional[0], options)
        case "template":
            try arguments(1, "NOTE")
            guard !options.offline else { throw Failure(message: "template downloads the note; run it without --offline.", code: 2) }
            let library = try await Library.load(offline: false, strict: true)
            let record = try library.resolve(options.positional[0])
            try LocalStore.saveNoteTemplate(try await library.client.download(record.id))
            print("New notes will be built from note \(record.id).")
        case "export": try arguments(2, "NOTE DIRECTORY"); try await export(options.positional[0], to: options.positional[1], options)
        case "drawing": try arguments(2, "NOTE OUTPUT.pdf"); try await drawing(options.positional[0], to: options.positional[1], options)
        case "login":
            try arguments(0, "")
            guard let app = appBundle else { throw Failure(message: "Run scnotes from an installed \(appName).app.") }
            NSWorkspace.shared.open(app)
            print("Opened \(appName). Choose Sign in with Samsung there, then rerun scnotes.")
        case "logout":
            try arguments(0, "")
            try SamsungSignIn.shared.signOut()
            print("Removed the saved Samsung connection from Keychain. Cache and drafts remain.")
        case "install":
            guard options.positional.count <= 1 else { throw Failure(message: "Usage: scnotes install [DIRECTORY]", code: 2) }
            print(try install(into: options.positional.first))
        default: throw Failure(message: "Unknown command \(command). Run scnotes help.", code: 2)
        }
    }

    // MARK: Library access

    /// The account's index and documents, refreshed from Samsung unless offline.
    /// Unchanged revisions come from the same cache the window app uses.
    @MainActor struct Library {
        var client: CloudClient
        var cache: NoteCache
        var index: CloudIndex
        var documents: [String: CloudDocument] = [:]
        var downloaded = 0
        var offline: Bool
        static func load(offline: Bool, strict: Bool = false) async throws -> Library {
            let session: AccountSession
            do { session = try SessionStore.load() }
            catch CredentialError.status(errSecItemNotFound) { throw Failure(message: "Not signed in. Run scnotes login to sign in with the app.") }
            var library = Library(client: CloudClient(account: session), cache: try NoteCache(session: session), index: CloudIndex(notes: [], folders: []), offline: offline)
            if !offline {
                do { try await library.refresh(); return library }
                catch {
                    if strict || library.cache.snapshot() == nil { throw error }
                    fputs("scnotes: offline, using the cached library (\(error.localizedDescription))\n", stderr)
                    library.offline = true
                }
            }
            guard let snapshot = library.cache.snapshot() else { throw Failure(message: "No cached library yet. Run scnotes sync while online.") }
            library.index = snapshot.index
            let blocked = BlockedNotes.ids()
            for record in library.index.notes where !blocked.contains(record.id) { if let document = library.cache.document(record) { library.documents[record.id] = document } }
            return library
        }
        mutating func refresh() async throws {
            index = try await client.loadIndex()
            var failures = 0
            // Blocked notes are never downloaded, decrypted or read here; they keep what the app last cached about them.
            let blocked = BlockedNotes.ids()
            let previous = Dictionary((cache.snapshot()?.index.notes ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for position in index.notes.indices {
                let record = index.notes[position]
                if blocked.contains(record.id) {
                    if let old = previous[record.id] {
                        index.notes[position].title = old.title; index.notes[position].favorite = old.favorite; index.notes[position].created = old.created
                    }
                    continue
                }
                if record.locked || record.encrypted { continue }
                var document = cache.document(record)
                if document == nil {
                    do {
                        let fresh = try await client.download(record.id)
                        try cache.save(fresh, revision: record.commit)
                        document = fresh; downloaded += 1
                    } catch { failures += 1 }
                }
                if let document { documents[record.id] = document; index.notes[position].describe(document) }
            }
            try cache.prune(index.notes)
            try cache.saveIndex(index)
            if failures > 0 { fputs("scnotes: \(failures) notes could not be downloaded.\n", stderr) }
        }
        /// Puts a note this command just saved into the cached note list, so a running app window shows it at once (see
        /// `NotesModel.libraryChangedElsewhere`); the window's own refresh then confirms it. A new note goes into `folder`.
        func cacheSaved(_ saved: CloudDocument, folder: String = "root") throws {
            var index = self.index
            if !index.notes.contains(where: { $0.id == saved.serverID }) {
                index.notes.insert(NoteRecord(id: saved.serverID, resourceID: "", commit: "", modified: 0, locked: false, encrypted: false, folder: folder), at: 0)
            }
            guard let position = index.notes.firstIndex(where: { $0.id == saved.serverID }) else { return }
            index.notes[position].commit = saved.commit
            index.notes[position].modified = Date().timeIntervalSince1970 * 1000
            index.notes[position].describe(saved)
            try cache.saveIndex(index)
        }
        /// Puts a Trash change this command just made into the cached note list (see `cacheSaved`): the note's new
        /// folder and state, or no note at all after a permanent deletion (`folder` nil).
        func cacheTrashChange(_ note: NoteRecord, trashed: Bool, folder: String?) throws {
            var index = self.index
            guard let position = index.notes.firstIndex(where: { $0.id == note.id }) else { return }
            if let folder {
                if trashed { index.notes[position].restorePath = CloudClient.restorePath(of: note.folder, folders: index.folders) }
                index.notes[position].folder = folder
                index.notes[position].trashed = trashed
                index.notes[position].trashedTime = trashed ? Date().timeIntervalSince1970 * 1000 : nil
            } else { index.notes.remove(at: position) }
            try cache.saveIndex(index)
        }
        /// Puts a note move this command just made into the cached note list (see `cacheSaved`).
        func cacheMove(_ note: NoteRecord, to folder: String) throws {
            var index = self.index
            guard let position = index.notes.firstIndex(where: { $0.id == note.id }) else { return }
            index.notes[position].folder = folder
            try cache.saveIndex(index)
        }
        func folderName(_ id: String) -> String { index.folders.first { $0.id == id }?.name ?? "" }
        func folderPath(_ id: String) -> String { index.folders.path(of: id) }
        /// A folder by ID, path ("Dev/Repos") or name. A name shared by several folders must be given as a path.
        func folder(_ query: String) throws -> FolderRecord {
            let folders = index.folders
            if let exact = folders.first(where: { $0.id == query || folders.path(of: $0.id).compare(query, options: .caseInsensitive) == .orderedSame }) { return exact }
            let named = folders.filter { $0.name.compare(query, options: .caseInsensitive) == .orderedSame }
            if named.count == 1 { return named[0] }
            if named.count > 1 { throw Failure(message: "\"\(query)\" matches \(named.count) folders; use a path:\n" + named.map { "  " + folders.path(of: $0.id) }.joined(separator: "\n")) }
            throw Failure(message: "No folder named \"\(query)\". Run scnotes folders.")
        }
        /// The note `query` names: its ID, a unique ID prefix of at least four characters, or its exact title. Notes
        /// blocked from Claude (see `BlockedNotes`) are refused and never offered as candidates.
        func resolve(_ query: String) throws -> NoteRecord {
            let blocked = BlockedNotes.ids()
            func matches(_ note: NoteRecord) -> Bool {
                note.id == query || (query.count >= 4 && note.id.hasPrefix(query)) || note.title.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
            let notes = index.notes.filter { !blocked.contains($0.id) }
            if !notes.contains(where: matches), index.notes.contains(where: { blocked.contains($0.id) && matches($0) }) {
                throw Failure(message: "That note is blocked from Claude. Open it in the \(appName) app, or unblock it in the app's Settings.")
            }
            if let exact = notes.first(where: { $0.id == query }) { return exact }
            let byPrefix = query.count >= 4 ? notes.filter { $0.id.hasPrefix(query) } : []
            if byPrefix.count == 1 { return byPrefix[0] }
            let byTitle = notes.filter { $0.title.compare(query, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            if byTitle.count == 1 { return byTitle[0] }
            let candidates = byPrefix.count > 1 ? byPrefix : byTitle
            if candidates.count > 1 {
                throw Failure(message: "\"\(query)\" matches \(candidates.count) notes:\n" + candidates.prefix(10).map { "  \($0.id)\t\($0.title)" }.joined(separator: "\n"))
            }
            throw Failure(message: "No note matches \"\(query)\". Use scnotes list or scnotes search.")
        }
        /// A document with current signed attachment URLs where possible.
        func document(_ record: NoteRecord, fresh: Bool) async throws -> CloudDocument {
            if record.locked || record.encrypted { throw Failure(message: "Locked or encrypted notes are not readable by this version.") }
            if fresh && !offline { return try await client.download(record.id) }
            if let document = documents[record.id] { return document }
            if offline { throw Failure(message: "This note is not in the local cache. Run scnotes sync while online.") }
            return try await client.download(record.id)
        }
    }

    // MARK: Commands

    @MainActor static func status(_ options: Options) async throws {
        var info: [String: Any] = ["version": appVersion]
        do {
            let session = try SessionStore.load()
            info["account"] = session.account
            info["connection"] = session.nativeID == nil ? "imported Windows connection" : "native sign-in"
            if let snapshot = try NoteCache(session: session).snapshot() {
                info["cachedNotes"] = snapshot.index.notes.filter { !$0.trashed }.count
                info["lastSync"] = ISO8601DateFormatter().string(from: snapshot.updated)
            }
        } catch CredentialError.status(errSecItemNotFound) { info["account"] = NSNull() }
        info["dataDirectory"] = LocalStore.root.path
        if options.json { try printJSON(info); return }
        print("\(appName) \(appVersion)")
        print("Account:   \((info["account"] as? String) ?? "not signed in (run scnotes login)")")
        if let connection = info["connection"] { print("Connection: \(connection)") }
        if let count = info["cachedNotes"], let sync = info["lastSync"] { print("Cache:     \(count) notes, last synced \(sync)") }
        print("Data:      \(LocalStore.root.path)")
    }

    @MainActor static func list(_ options: Options) async throws {
        let library = try await Library.load(offline: options.offline)
        let blocked = BlockedNotes.ids()
        var notes = library.index.notes.filter { (options.flags.contains("trash") ? $0.trashed : !$0.trashed) && !blocked.contains($0.id) }
        if let folder = options.value("folder") {
            let target = try library.folder(folder)
            notes = notes.filter { $0.folder == target.id }
        }
        if options.value("sort") != nil || options.flags.contains("reverse") {
            guard let key = NoteSort.Key(rawValue: options.value("sort") ?? "modified") else {
                throw Failure(message: "--sort takes modified, created or name.", code: 2)
            }
            notes = NoteSort(key: key, reversed: options.flags.contains("reverse")).sorted(notes)
        }
        if let limit = options.value("limit") {
            guard let count = Int(limit), count > 0 else { throw Failure(message: "--limit needs a positive number.", code: 2) }
            notes = Array(notes.prefix(count))
        }
        try output(notes, library: library, options)
    }

    /// Stars (favorite) or unstars (unfavorite) the note NOTE names, keeping its title and text.
    @MainActor static func star(_ on: Bool, _ query: String, _ options: Options) async throws {
        if options.offline { throw Failure(message: "\(on ? "favorite" : "unfavorite") writes to Samsung Cloud; run it without --offline.", code: 2) }
        let library = try await Library.load(offline: false, strict: true)
        let note = try library.resolve(query)
        guard !note.trashed else { throw Failure(message: "Restore the note from the Trash first.") }
        let document = try await library.client.download(note.id)
        let title = note.title.isEmpty ? note.id : note.title
        guard document.isFavorite != on else { print("\"\(title)\" is \(on ? "already" : "not") in Favorites."); return }
        if let issue = editIssue(document) { throw Failure(message: issue) }
        let fresh = try await library.client.save(document, title: document.title, body: document.body, favorite: on)
        try library.cache.save(fresh, revision: fresh.commit)
        try library.cacheSaved(fresh)
        print(on ? "Added \"\(title)\" to Favorites." : "Removed \"\(title)\" from Favorites.")
    }

    /// trash, restore or delete (for good, Trash only) the note NOTE names.
    @MainActor static func change(_ command: String, _ query: String, _ options: Options) async throws {
        if options.offline { throw Failure(message: "\(command) writes to Samsung Cloud; run it without --offline.", code: 2) }
        let library = try await Library.load(offline: false, strict: true)
        let note = try library.resolve(query)
        let title = note.title.isEmpty ? note.id : note.title
        switch command {
        case "trash":
            guard !note.trashed else { print("\"\(title)\" is already in the Trash."); return }
            let folder = try await library.client.setNoteState(note, to: "trashed", folders: library.index.folders)
            try library.cacheTrashChange(note, trashed: true, folder: folder)
            print("Moved \"\(title)\" to the Trash. Samsung Notes deletes it for good after 30 days; scnotes restore brings it back.")
        case "restore":
            guard note.trashed else { print("\"\(title)\" is not in the Trash."); return }
            let folder = try await library.client.setNoteState(note, to: "normal", folders: library.index.folders)
            try library.cacheTrashChange(note, trashed: false, folder: folder)
            print("Restored \"\(title)\".")
        default:
            try await library.client.deleteNote(note, folders: library.index.folders)
            try library.cacheTrashChange(note, trashed: true, folder: nil)
            print("Deleted \"\(title)\" for good.")
        }
    }

    /// Moves the note NOTE names into the folder FOLDER names, or out of every folder with "/".
    @MainActor static func move(_ query: String, to path: String, _ options: Options) async throws {
        if options.offline { throw Failure(message: "move writes to Samsung Cloud; run it without --offline.", code: 2) }
        let library = try await Library.load(offline: false, strict: true)
        let note = try library.resolve(query)
        let title = note.title.isEmpty ? note.id : note.title
        guard !note.trashed else { throw Failure(message: "Restore the note from the Trash first.") }
        guard !note.locked, !note.encrypted else { throw Failure(message: "Locked notes can only be moved in Samsung Notes.") }
        let parent = path == "/" ? "root" : try library.folder(path).id
        guard note.folder != parent else { print("\"\(title)\" is already there."); return }
        try await library.client.moveNote(note, to: parent, folders: library.index.folders)
        try library.cacheMove(note, to: parent)
        print(parent == "root" ? "Moved \"\(title)\" out of its folder." : "Moved \"\(title)\" to \(library.folderPath(parent)).")
    }

    /// Creates the last folder in PATH inside the folder the rest of PATH names (top level for a bare name).
    @MainActor static func mkdir(_ path: String, _ options: Options) async throws {
        if options.offline { throw Failure(message: "mkdir writes to Samsung Cloud; run it without --offline.", code: 2) }
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        let name = parts.removeLast()
        let library = try await Library.load(offline: false, strict: true)
        let parent = parts.isEmpty ? "root" : try library.folder(parts.joined(separator: "/")).id
        let created = try await library.client.createFolder(named: name, in: parent)
        let folders = library.index.folders + [created]
        if options.json { try printJSON(["id": created.id, "name": created.name, "parent": created.parent, "path": folders.path(of: created.id)]) }
        else { print("Created \(folders.path(of: created.id))\t\(created.id)") }
    }

    /// Gives the folder at PATH one of Samsung Notes' folder colours.
    @MainActor static func folderColor(_ path: String, _ name: String, _ options: Options) async throws {
        if options.offline { throw Failure(message: "folder-color writes to Samsung Cloud; run it without --offline.", code: 2) }
        guard let color = FolderColor(name: name) else {
            throw Failure(message: "Unknown colour \"\(name)\". Use one of: " + FolderColor.allCases.map(\.rawValue).joined(separator: ", ") + ".", code: 2)
        }
        let library = try await Library.load(offline: false, strict: true)
        let folder = try library.folder(path)
        try await library.client.setFolderColor(folder.id, color)
        print("\(library.index.folders.path(of: folder.id)) is now \(color.name.lowercased()).")
    }

    /// Renames the folder at PATH; the new name may not contain "/".
    @MainActor static func renameFolder(_ path: String, to name: String, _ options: Options) async throws {
        if options.offline { throw Failure(message: "rename-folder writes to Samsung Cloud; run it without --offline.", code: 2) }
        let library = try await Library.load(offline: false, strict: true)
        let folder = try library.folder(path)
        try await library.client.renameFolder(folder.id, to: name)
        print("Renamed \(library.index.folders.path(of: folder.id)) to \(try CloudClient.folderName(name)).")
    }

    /// Moves the folder at PATH, its subfolders and their notes to the Trash, as deleting a folder in Samsung Notes does.
    @MainActor static func trashFolder(_ path: String, _ options: Options) async throws {
        if options.offline { throw Failure(message: "trash-folder writes to Samsung Cloud; run it without --offline.", code: 2) }
        let library = try await Library.load(offline: false, strict: true)
        let folder = try library.folder(path)
        let inside = Set([folder.id] + library.index.folders.descendants(of: folder.id))
        let notes = library.index.notes.filter { !$0.trashed && inside.contains($0.folder) }
        if notes.contains(where: { BlockedNotes.contains($0.id) }) {
            throw Failure(message: "This folder holds a note blocked from Claude. Delete the folder in the \(appName) app instead.")
        }
        try await library.client.trashFolder(folder.id, locked: Set(library.index.notes.filter { $0.locked || $0.encrypted }.map(\.resourceID)))
        print("Moved \(library.index.folders.path(of: folder.id)) and \(notes.count == 1 ? "its note" : "\(notes.count) notes") to the Trash. Samsung Notes deletes them for good after 30 days.")
    }

    /// Creates a text note titled TITLE in --folder (no folder by default) from the saved template.
    @MainActor static func new(_ title: String, _ options: Options) async throws {
        guard !options.offline else { throw Failure(message: "new writes to Samsung Cloud; run it without --offline.", code: 2) }
        var body = options.value("body") ?? ""
        if let path = options.value("body-file") {
            guard options.value("body") == nil else { throw Failure(message: "Use either --body or --body-file.", code: 2) }
            let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: URL(fileURLWithPath: path))
            guard let text = String(data: data, encoding: .utf8) else { throw Failure(message: "The body must be UTF-8 text.") }
            body = text
        }
        let library = try await Library.load(offline: false, strict: true)
        let folder = try options.value("folder").map { try library.folder($0).id } ?? "root"
        let template = try LocalStore.noteTemplate(choosingFrom: Array(library.documents.values))
        let created = try await library.client.createNote(title: title, body: body, in: folder, template: template)
        try library.cache.save(created, revision: created.commit)
        try library.cacheSaved(created, folder: folder)
        let path = folder == "root" ? "" : library.folderPath(folder)
        if options.json { try printJSON(["id": created.serverID, "title": created.title, "folderId": folder, "folderPath": path, "revision": created.commit]) }
        else { print("Created \(created.serverID)\t\(created.title)\(path.isEmpty ? "" : "\t[\(path)]")") }
    }

    @MainActor static func search(_ query: String, _ options: Options) async throws {
        let library = try await Library.load(offline: options.offline)
        let blocked = BlockedNotes.ids()
        let notes = library.index.notes.filter { record in
            guard !record.trashed, !blocked.contains(record.id) else { return false }
            let text = record.title + "\n" + (library.documents[record.id].map { $0.title + "\n" + $0.body } ?? record.snippet)
            return text.localizedCaseInsensitiveContains(query)
        }
        try output(notes, library: library, options)
    }

    @MainActor static func output(_ notes: [NoteRecord], library: Library, _ options: Options) throws {
        if options.json { try printJSON(notes.map { describe($0, library: library) }); return }
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm"
        for note in notes {
            let date = formatter.string(from: Date(timeIntervalSince1970: note.modified / 1000))
            let folder = library.folderPath(note.folder)
            print("\(note.id)\t\(date)\t\(note.locked || note.encrypted ? "🔒 " : "")\(note.title)\(folder.isEmpty ? "" : "\t[\(folder)]")")
        }
        if notes.isEmpty && !options.json { fputs("No notes.\n", stderr) }
    }

    @MainActor static func describe(_ note: NoteRecord, library: Library) -> [String: Any] {
        ["id": note.id, "title": note.title, "snippet": note.snippet, "folderId": note.folder, "folder": library.folderName(note.folder), "folderPath": library.folderPath(note.folder),
         "modified": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: note.modified / 1000)),
         "revision": note.commit, "trashed": note.trashed, "locked": note.locked || note.encrypted, "favorite": note.isFavorite,
         "daysLeftInTrash": note.daysLeftInTrash().map { $0 as Any } ?? NSNull()]
    }

    @MainActor static func show(_ query: String, _ options: Options) async throws {
        let library = try await Library.load(offline: options.offline)
        let record = try library.resolve(query)
        let document = try await library.document(record, fresh: false)
        if options.flags.contains("xml") { FileHandle.standardOutput.write(document.original); return }
        if options.json {
            var value = describe(record, library: library)
            value["title"] = document.title; value["body"] = document.body
            if options.flags.contains("markdown") { value["markdown"] = document.markdownBody }
            value["attachments"] = document.assets.filter { !$0.isInternal }.map { ["id": $0.id, "name": $0.fileName] }
            value["drawingPages"] = document.drawingPages.count
            value["editable"] = editIssue(document) == nil
            if let issue = document.textIssue { value["textIssue"] = issue }
            try printJSON(value); return
        }
        print(document.title.isEmpty ? record.title : document.title)
        print(String(repeating: "─", count: 40))
        print(options.flags.contains("markdown") ? document.markdownBody : document.body)
        let attachments = document.assets.filter { !$0.isInternal }
        if !attachments.isEmpty || !document.drawingPages.isEmpty {
            print(String(repeating: "─", count: 40))
            if !attachments.isEmpty { print("Attachments: " + attachments.map(\.fileName).joined(separator: ", ")) }
            if !document.drawingPages.isEmpty { print("Drawing pages: \(document.drawingPages.count) (scnotes drawing \(record.id) out.pdf)") }
        }
        if let issue = document.textIssue { fputs("scnotes: \(issue)\n", stderr) }
    }

    static func editIssue(_ document: CloudDocument) -> String? {
        if let issue = document.textIssue { return issue }
        if document.resource.attr("isLocked") == "true" || document.resource.attr("isEncrypted") == "true" { return "Locked or encrypted notes cannot be edited by this version." }
        return nil
    }

    @MainActor static func edit(_ query: String, _ options: Options) async throws {
        guard !options.offline else { throw Failure(message: "Saving needs Samsung Cloud; remove --offline.", code: 2) }
        var newBody: String?
        if let text = options.value("body") { newBody = text }
        if let path = options.value("body-file") {
            guard newBody == nil else { throw Failure(message: "Use either --body or --body-file.", code: 2) }
            let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: URL(fileURLWithPath: path))
            guard let text = String(data: data, encoding: .utf8) else { throw Failure(message: "The body must be UTF-8 text.") }
            newBody = text
        }
        let newTitle = options.value("title")
        guard newBody != nil || newTitle != nil else { throw Failure(message: "Nothing to change: pass --title and/or --body/--body-file.", code: 2) }
        let library = try await Library.load(offline: false, strict: true)
        let record = try library.resolve(query)
        guard !record.trashed else { throw Failure(message: "Restore this note from the trash on a Samsung device before editing it.") }
        let document = try await library.client.download(record.id)
        if let issue = editIssue(document) { throw Failure(message: issue) }
        var styled: [RichRun]?
        if options.flags.contains("markdown"), let markdown = newBody {
            guard let rich = document.richBody else { throw Failure(message: "This note's formatting cannot be read, so it cannot be edited as Markdown-style text.") }
            styled = rich.runs(fromMarkdown: markdown)
            newBody = styled?.map(\.text).joined()
        }
        let title = newTitle ?? document.title, body = newBody ?? document.body
        if body != document.body && document.bodyObject == nil { throw Failure(message: "This note has no supported typed-text body.") }
        guard title != document.title || body != document.body || (styled != nil && styled != document.styledBody) else { print("No changes; the cloud copy already matches."); return }
        // Never overwrite an unsaved draft from the window app without consent.
        let draftURL = try LocalStore.directory("Drafts").appendingPathComponent(record.id + ".json")
        if let data = LocalSeal.read(draftURL), let draft = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           draft["title"] != document.title || draft["body"] != document.body {
            guard options.flags.contains("discard-draft") else { throw Failure(message: "This note has an unsaved draft in the app. Save or reload it there, or pass --discard-draft to archive it and continue.") }
        }
        try LocalStore.archiveDraft(id: record.id)
        let fresh = try await library.client.save(document, title: title, body: body, styled: styled)
        try library.cache.save(fresh, revision: fresh.commit)
        try library.cacheSaved(fresh)
        try LocalStore.writeDraft(id: record.id, title: fresh.title, body: fresh.body, commit: fresh.commit, styled: fresh.bodyObject?.value("text"), saved: true)
        print("Saved \"\(fresh.title.isEmpty ? record.title : fresh.title)\" to Samsung Cloud and verified the readback. A pre-save backup is in \(LocalStore.root.appendingPathComponent("Backups").path).")
    }

    @MainActor static func export(_ query: String, to directory: String, _ options: Options) async throws {
        let library = try await Library.load(offline: options.offline)
        let record = try library.resolve(query)
        let document = try await library.document(record, fresh: true)
        let destination = URL(fileURLWithPath: directory).appendingPathComponent(safeName(record.title) + ".samsungnote")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try document.original.write(to: destination.appendingPathComponent("document.xml"), options: [.atomic])
        try Data(document.body.utf8).write(to: destination.appendingPathComponent("text.txt"), options: [.atomic])
        for asset in document.assets {
            let data: Data
            if let cached = library.cache.asset(id: asset.id, revision: document.commit) { data = cached }
            else {
                guard !library.offline else { throw Failure(message: "Attachment \(asset.fileName) is not cached. Export while online.") }
                data = try await library.client.downloadAsset(asset)
                try library.cache.saveAsset(data, id: asset.id, revision: document.commit, sealed: BlockedNotes.contains(document.serverID))
            }
            try data.write(to: destination.appendingPathComponent(safeName(asset.id)), options: [.atomic])
        }
        print(destination.path)
    }

    @MainActor static func drawing(_ query: String, to path: String, _ options: Options) async throws {
        let library = try await Library.load(offline: options.offline)
        let document = try await library.document(try library.resolve(query), fresh: false)
        guard !document.drawingPages.isEmpty else { throw Failure(message: "This note has no previewable drawing.") }
        try DrawingPage.pdf(document.drawingPages).write(to: URL(fileURLWithPath: path), options: [.atomic])
        print(URL(fileURLWithPath: path).path)
    }

    // MARK: Installation

    static var appBundle: URL? {
        let bundle = Bundle.main.bundleURL
        return bundle.pathExtension == "app" ? bundle : nil
    }
    static func install(into directory: String?) throws -> String {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath(), appBundle != nil else {
            throw Failure(message: "Run install from the app executable inside \(appName).app.")
        }
        let folder = directory.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(wrapperName)
        let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = "#!/bin/sh\n# \(appName) command line wrapper. Reinstall it if the app moves.\nexec \(quoted) --cli \"$@\"\n"
        try Data(script.utf8).write(to: target, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        let path = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        let onPath = path.contains(folder.path) || path.contains(folder.path + "/")
        return "Installed \(target.path)." + (onPath ? " Run scnotes help." : "\n\(folder.path) is not on your PATH. Add this line to ~/.zshrc:\n  export PATH=\"\(folder.path):$PATH\"")
    }
    @MainActor static func installFromApp() {
        let alert = NSAlert()
        do {
            alert.messageText = "Command line tool installed"
            alert.informativeText = try install(into: nil)
        } catch {
            alert.messageText = "Could not install the command line tool"
            alert.informativeText = error.localizedDescription
        }
        alert.runModal()
    }

    // MARK: Helpers

    static func printJSON(_ value: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        FileHandle.standardOutput.write(data); print()
    }
    static func safeName(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_."))
        let result = String(value.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined().prefix(100))
        return result.trimmingCharacters(in: .whitespaces).isEmpty ? "note" : result
    }
}
