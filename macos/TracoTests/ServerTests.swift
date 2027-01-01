import AppKit
import CryptoKit
import SwiftUI
import Testing
@testable import Traco

private final class BundleToken {}

extension ServiceTests {
    /// The included server: with stand-ins for what can go wrong, and with the real one and its Java.
    @MainActor struct ServerTests {
        private let folder = FileManager.default.temporaryDirectory.appending(component: "server-\(UUID().uuidString)")
        private var log: String { (try? String(contentsOf: ServerFiles(folder: folder).log, encoding: .utf8)) ?? "" }

        private func wait(_ limit: Duration = .seconds(20), until isDone: () -> Bool) async throws {
            let end = ContinuousClock.now + limit
            while !isDone(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
            try #require(isDone())
        }

        /// A server whose program is this shell script, with an empty file in place of the jar.
        private func files() throws -> ServerFiles {
            let files = ServerFiles(folder: folder, release: .init(url: URL(string: "http://127.0.0.1:1/server.jar")!, size: 0, sha256: ""))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: files.jar)
            return files
        }

        private func script(_ text: String) -> ServerProcess.Program {
            .init(java: URL(filePath: "/bin/sh"), arguments: { ["-c", text, "sh", $0] })
        }

        private func isRunning(_ process: pid_t) -> Bool { kill(process, 0) == 0 }

        // MARK: Supervisor

        /// What the supervisor sees when the app ends, however it does, is its input closing.
        @Test func theServerEndsWithTheApp() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let process = try ServerProcess(files(), script("echo $$; exec sleep 600"))
            try await wait { log.contains("\n") }
            let child = try #require(pid_t(log.trimmingCharacters(in: .newlines)))
            #expect(isRunning(child))
            process.requestStop()
            #expect(await process.ended.value == 128 + SIGTERM)
            #expect(!isRunning(child))
        }

        /// Java closes its data when asked to end, and the supervisor waits for it.
        @Test func theServerHasTimeToClose() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let process = try ServerProcess(files(), script("trap 'sleep 1; echo closed; exit 0' TERM; echo ready; while :; do sleep 0.1; done"))
            try await wait { log.contains("ready") }
            await process.stop()
            #expect(process.status == 0 && log.contains("closed"))
        }

        /// What the app starts has no more access than the app: here, to write in the folder of the person.
        @Test func theServerIsInTheSandbox() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let home = String(cString: getpwuid(getuid()).pointee.pw_dir)
            // Never over a file that is there (-C), and it deletes only what it made.
            let file = "\(home)/.traco-test-\(UUID().uuidString)"
            let process = try ServerProcess(files(), script("set -C; (: > '\(file)') && rm '\(file)' && echo open; echo done"))
            #expect(await process.ended.value == 0)
            #expect(log.contains("done") && !log.contains("open"))
        }

        // MARK: Starting

        @Test func aServerThatEndsIsReportedAndCanStartAgain() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let server = Server(files: try files(), program: script("echo x >> ../starts; exit 3"))
            for starts in 1...2 {
                server.start()
                server.start()
                try await wait { if case .failed = server.state { true } else { false } }
                guard case .failed(_, let reason) = server.state else { return }
                #expect(reason.contains("3") && reason.contains("server.log"))
                #expect(try String(contentsOf: folder.appending(component: "starts"), encoding: .utf8).count == 2 * starts)
            }
        }

        /// See `ServerProcess.hasStartupRace`: started again, but not forever.
        @Test func theStartupRaceIsNoticed() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let race = "java.lang.NoClassDefFoundError: Could not initialize class suwayomi.tachidesk.manga.model.table.ChapterTable"
            let server = Server(files: try files(), program: script("echo x >> ../starts; echo '\(race)'; exec sleep 600"))
            server.start()
            try await wait { if case .failed = server.state { true } else { false } }
            #expect(try String(contentsOf: folder.appending(component: "starts"), encoding: .utf8).count == 6)
        }

        @Test func thePasswordIsOnlyInAFileOfTheUser() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let process = try ServerProcess(files(), script("cat \"$1\"; echo \"$*\"; exec sleep 600"))
            try await wait { log.contains("\(folder.path)/arguments\n") }
            let arguments = folder.appending(component: "arguments")
            #expect(try FileManager.default.attributesOfItem(atPath: arguments.path)[.posixPermissions] as? Int == 0o600)
            #expect(log.contains("server.ip=127.0.0.1") && log.contains("server.authMode=BASIC_AUTH") && log.contains("server.authPassword="))
            await #expect(throws: (any Error).self) { try await process.ready(within: .milliseconds(100)) }
            #expect(!FileManager.default.fileExists(atPath: arguments.path))
        }

        // MARK: Download

        @Test func theDownloadMustBeTheRelease() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let remote = try await FakeServer()
            remote.file = Data("the server".utf8)
            let digest = SHA256.hash(data: remote.file!).map { String(format: "%02x", $0) }.joined()
            func files(size: Int64, _ sha256: String) -> ServerFiles {
                ServerFiles(folder: folder, release: .init(url: URL(string: remote.base + "/new.jar")!, size: size, sha256: sha256))
            }
            let good = files(size: 10, digest)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let old = folder.appending(component: "old.jar")
            try Data("old".utf8).write(to: old)
            for bad in [files(size: 10, String(digest.reversed())), files(size: 4, digest)] {
                await #expect(throws: APIError.self) { try await bad.download { _ in } }
                #expect(!good.hasJar && FileManager.default.fileExists(atPath: old.path))
            }
            try await good.download { _ in }
            #expect(good.hasJar && !FileManager.default.fileExists(atPath: old.path))
            // Cut short by the disk.
            try Data("the".utf8).write(to: good.jar)
            #expect(!good.hasJar)
        }

        // MARK: The app

        private func window(_ model: AppModel) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MainView(model: model))
            window.orderFrontRegardless()
            return window
        }

        private func preferences(_ section: AppSection) -> Preferences {
            let defaults = UserDefaults(suiteName: "server-tests")!
            defaults.removePersistentDomain(forName: "server-tests")
            let preferences = Preferences(defaults: defaults)
            preferences.section = section
            return preferences
        }

        /// PERF-001: a local file starts no Java, downloads nothing and asks nothing of a server, even
        /// when the window was last in the library.
        @Test func aLocalFileNeedsNoServer() async throws {
            let server = Server(files: ServerFiles(folder: folder), program: script("exit 1"))
            let model = AppModel(preferences: preferences(.library), server: server)
            model.open(try #require(Bundle(for: BundleToken.self).url(forResource: "corpus/order", withExtension: "cbz")))
            let window = window(model)
            defer { window.close() }
            try await wait { model.reader?.isLoading == false }
            model.reader?.next()
            model.refresh()
            try await Task.sleep(for: .milliseconds(500))
            guard case .stopped = server.state else { return #expect(Bool(false), "the server started") }
            #expect(!server.hasWork && !FileManager.default.fileExists(atPath: folder.path))

            // Nor does what comes before the library is opened.
            model.section = .files
            model.close()
            try await Task.sleep(for: .milliseconds(500))
            #expect(!server.hasWork && !FileManager.default.fileExists(atPath: folder.path))
        }

        /// Another server takes the place of the included one, in the screen that is open, with its own data.
        @Test func anotherServerTakesOver() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let included = try await FakeServer(), other = try await FakeServer()
            for server in [included, other] { server.answers = [#"{"data":{"aboutServer":{"version":"v2"},"categories":{"nodes":[]},"mangas":{"nodes":[]}}}"#] }
            let server = Server(address: try ServerAddress(typed: included.base, user: ""), files: try files(), program: script("exit 1"))
            let preferences = preferences(.library), model = AppModel(preferences: preferences, server: server)
            let window = window(model)
            defer { window.close() }
            try await wait { if case .loaded = model.library.loading { true } else { false } }
            let progress = server.progress
            await model.use(try ServerAddress(typed: other.base, user: ""))
            try await wait { server.api?.base == other.base }
            #expect(server.progress !== progress && preferences.server?.url == other.base)
            #expect(other.authorizations == [nil])

            // One that does not answer is reported, and nothing takes its place.
            await model.use(try ServerAddress(typed: "http://127.0.0.1:1", user: ""))
            try await wait { if case .failed = server.state { true } else { false } }
            #expect(!FileManager.default.fileExists(atPath: ServerFiles(folder: folder).log.path))
        }

        private func image(_ width: Int, _ height: Int) throws -> Data {
            let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3,
                                         hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            return try #require(image?.representation(using: .png, properties: [:]))
        }

        /// The files, and the settings of the app, need no server.
        @Test func nothingStartsWithoutTheLibrary() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let server = Server(files: try files(), program: script("sleep 600"))
            let model = AppModel(preferences: preferences(.files), server: server)
            let main = window(model)
            defer { main.close() }
            let settings = NSWindow(contentRect: main.frame, styleMask: [.titled], backing: .buffered, defer: false)
            settings.isReleasedWhenClosed = false
            settings.contentView = NSHostingView(rootView: SettingsView(model: model))
            settings.orderFrontRegardless()
            defer { settings.close() }
            try await Task.sleep(for: .seconds(1))
            if case .stopped = server.state {} else { Issue.record("the server started") }
        }

        /// Repositories, updates, downloads, settings, trackers and backup, with the real server.
        private func manages(_ model: AppModel, _ api: API, manga: Int) async throws {
            // A repository in this computer.
            let repository = try await FakeServer()
            repository.respond = { request in
                request.contains("index.min.json") ? """
                    [{"name":"Tachiyomi: Sample","pkg":"eu.kanade.tachiyomi.extension.en.sample","apk":"sample.apk","lang":"en","code":1,"version":"1.4.1",
                      "nsfw":0,"sources":[{"name":"Sample","lang":"en","id":"1234567","baseUrl":"https://sample.test"}]}]
                    """ : #"{"meta":{"name":"Sample repository","shortName":"Sample","website":"https://sample.test","signingKeyFingerprint":"00"}}"#
            }
            let extensions = model.sources.extensions
            await extensions.load()
            #expect(extensions.stores.isEmpty && extensions.extensions.isEmpty)
            try await extensions.changeStore(repository.base + "/index.min.json", adding: true)
            #expect(extensions.stores.count == 1)
            #expect(extensions.groups { _ in true }.map { $0.extensions.map(\.name) } == [["Sample"]])
            // Its file is not an extension: said, and nothing changes.
            if let sample = extensions.extensions.first {
                #expect(await !extensions.change(sample, .install) && model.notices.text?.hasPrefix("Sample: ") == true)
            }
            #expect(extensions.busy.isEmpty)
            try await extensions.changeStore(try #require(extensions.stores.first).indexUrl, adding: false)
            #expect(extensions.stores.isEmpty)

            // The chapters came with the manga: no news.
            await model.updates.update()
            try await wait { !model.updates.isUpdating && model.notices.text != nil }
            #expect(try await api.updates().isEmpty)

            let queue = try await api.downloads()
            #expect(queue.queue.isEmpty)
            try await api.clearDownloads()
            try await api.enqueueDownloads([])

            let settings = model.serverSettings
            await settings.load()
            #expect(settings.version.hasPrefix("v2") && settings.values?.downloadAsCbz == false)
            settings.set(\.downloadAsCbz, "downloadAsCbz", true)
            settings.set(\.globalUpdateInterval, "globalUpdateInterval", 24)
            try await Task.sleep(for: .milliseconds(500))
            let saved = try await api.settings().0
            #expect(settings.failure == nil && saved.downloadAsCbz && saved.globalUpdateInterval == 24)

            let trackers = try await api.trackers()
            #expect(trackers.contains { $0.name == "AniList" && $0.authUrl != nil } && trackers.contains { $0.authUrl == nil })
            #expect(trackers.allSatisfy { !$0.isLoggedIn && !$0.statuses.isEmpty })
            #expect(try await api.trackRecords(ofManga: manga).isEmpty)
            try await api.trackProgress(manga)

            // What the backup has comes back.
            let file = folder.appending(component: "test.tachibk")
            await model.backup.create(at: file)
            #expect(try Data(contentsOf: file).starts(with: [0x1f, 0x8b]))
            try await api.setInLibrary(manga, false)
            await model.library.load()
            #expect(model.library.content.mangas.isEmpty)
            model.backup.choose = { file }
            await model.backup.start()
            guard case .ready(let backup) = model.backup.state else { throw APIError(message: "not ready: \(model.notices.text ?? "")") }
            await model.backup.restore(backup)
            #expect(model.backup.unconfirmed == nil && !model.backup.isBusy)
            #expect(model.library.content.mangas.map(\.title) == ["Test manga"], "\(model.notices.text ?? "")")
            let refused = await #expect(throws: (any Error).self) { try await api.validateBackup("bad.tachibk", Data("bad".utf8)) }
            #expect(refused?.localizedDescription.contains("\n") == false)
        }

        /// The library, the details, the reading and the history with the real server, in the window.
        @Test func readingFromTheRealServer() async throws {
            defer { try? FileManager.default.removeItem(at: folder) }
            let files = ServerFiles(folder: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let jar = "corpus/server/" + files.jar.deletingPathExtension().lastPathComponent
            try FileManager.default.copyItem(at: try #require(Bundle(for: BundleToken.self).url(forResource: jar, withExtension: "jar")), to: files.jar)
            #expect(files.hasJar)
            for (chapter, pages) in [("Chapter 1", 3), ("Chapter 2", 6)] {
                let pagesFolder = files.data.appending(path: "local/Test manga/\(chapter)")
                try FileManager.default.createDirectory(at: pagesFolder, withIntermediateDirectories: true)
                for page in 0..<pages { try image(40, 60).write(to: pagesFolder.appending(component: "\(page).png")) }
            }
            try image(600, 900).write(to: files.data.appending(path: "local/Test manga/cover.png"))

            let server = Server(files: files), model = AppModel(preferences: preferences(.library), server: server)
            // Being on the screen is what starts it.
            let window = window(model)
            defer { window.close() }
            try await wait(.seconds(60)) { server.api != nil }
            let api = try #require(server.api)
            #expect(await !API(base: api.base, user: "", password: "").ping())
            #expect(await !API(base: api.base, user: "traco", password: "wrong").ping())

            // The local source of the server.
            model.section = .browse
            try await wait { !model.sources.sources.isEmpty }
            let local = try #require(model.sources.groups.first?.sources.first)
            #expect(local.isLocal && model.sources.searched.isEmpty)
            let list = model.list(of: local, search: "")
            model.open(.source(local, search: ""))
            try await wait { !list.mangas.isEmpty }
            #expect(list.mangas.map(\.title) == ["Test manga"])
            let id = list.mangas[0].id
            let info = try await api.info(ofManga: id)
            #expect(info.chapterCount == 2 && !info.isAdult)
            await list.show(.search("nothing like this"))
            #expect(list.mangas.isEmpty)
            model.setPath([], of: .browse)
            model.section = .library

            let details = model.details(of: MangaLink(id: id, title: "Test manga"))
            model.setPath([.manga(details.link)], of: .library)
            try await wait { details.manga != nil }
            #expect(details.chapters.map(\.name) == ["Chapter 1", "Chapter 2"])
            #expect(await !details.toggleLibrary())
            #expect(model.library.content.mangas.map(\.title) == ["Test manga"] && model.library.content.mangas[0].unreadCount == 2)
            let cover = try await Covers.load(model.library.content.mangas[0].cover, api)
            // Those of a card on a Retina screen, and what rounding adds.
            #expect((336...337).contains(cover.width) && (504...505).contains(cover.height), "\(cover.width)×\(cover.height)")

            // Categories.
            try await api.createCategory("One")
            try await api.createCategory("Two")
            var categories = try await api.categories()
            try await api.moveCategory(categories[1].id, to: 1)
            try await api.renameCategory(categories[0].id, "Three")
            categories = try await api.categories()
            #expect(categories.map(\.name) == ["Two", "Three"])
            try await api.setCategories(ofManga: id, adding: [categories[0].id], removing: [])
            #expect(try await api.categories(ofManga: id) == [categories[0].id])
            try await api.deleteCategory(categories[1].id)
            await model.library.load()
            #expect(model.library.filters.map(\.count) == [1, 1])

            // Reads the first chapter to its end, and goes on to the next.
            model.read(try #require(details.manga), details.chapters, at: 0)
            try await wait { model.reader?.isLoading == false }
            var reader = try #require(model.reader)
            #expect(reader.direction == .rightToLeft && reader.book.pageCount == 3 && reader.failures.isEmpty)
            reader.previous()
            #expect(reader.notices.text != nil)
            reader.next()
            reader.next()
            try await wait { !reader.isLoading }
            // The server counts in seconds, and the history is in this order.
            try await Task.sleep(for: .seconds(1.9))
            reader.next()
            try await wait { model.reader.map { $0 !== reader && !$0.isLoading } == true }
            reader = try #require(model.reader)
            #expect(reader.chapter?.index == 1 && reader.current == 0)
            reader.go(to: 3)
            reader.mode = .double
            model.close()
            try await wait { details.chapters[0].isRead && details.chapters[1].lastPageRead == 3 }
            #expect(!details.chapters[1].isRead && details.next == 1)
            #expect(await server.progress?.outcome(within: .seconds(5)) == .saved)

            // Where it stopped, from the history, and with the mode chosen for this manga.
            await model.history.load()
            #expect(model.history.entries.map(\.chapter.name) == ["Chapter 2"])
            model.read(model.history.entries[0].chapter, of: model.history.entries[0].manga)
            try await wait { model.reader?.isLoading == false }
            #expect(model.reader?.current == 3 && model.reader?.mode == .double)
            // Back from the second chapter: the last page of the first, which stays as it was.
            model.reader?.go(to: 0)
            model.reader?.previous()
            try await wait { model.reader?.chapter?.index == 0 }
            #expect(model.reader?.current == 2)
            model.close()

            await details.setRead(details.chapters.map(\.id), false)
            #expect(details.chapters.allSatisfy { !$0.isRead && $0.lastPageRead == 0 })
            await model.history.load()
            model.history.remove(model.history.entries[0])
            await model.history.load()
            #expect(model.history.entries.isEmpty)

            try await manages(model, api, manga: id)

            // Another server closes the chapter of this one, and what was read still gets saved here.
            model.read(try #require(details.manga), details.chapters, at: 1)
            try await wait { model.reader?.isLoading == false }
            model.reader?.go(to: 4)
            let first = log
            await model.use(nil)
            #expect(model.isBrowsing && first.contains("Listening on"))
            try await wait(.seconds(60)) { server.api != nil }
            #expect(try await server.api?.manga(id).1[1].lastPageRead == 4)

            // The library is on the screen, and still does not start it again.
            await server.stop()
            try await wait { log.contains("Javalin has stopped") }
            try await Task.sleep(for: .milliseconds(300))
            guard case .stopping = server.state else { return #expect(Bool(false), "it started again") }
            #expect(!log.contains("UnsatisfiedLinkError"))
        }
    }
}
