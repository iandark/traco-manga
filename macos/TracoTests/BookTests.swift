import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import Testing
@testable import Traco

private final class BundleToken {}
/// The tests also have their own copy, from testing DecoderCore without the service.
private typealias AppError = Traco.DecoderError

extension ServiceTests {
    /// Real files, through the real service, in the sandbox. One at a time, because they share the service.
    /// After a page that stops a service younger than 10 s, macOS takes the rest of them to start another.
    struct BookTests {
        private func file(_ name: String) throws -> URL {
            try #require(Bundle(for: BundleToken.self).url(forResource: "corpus/" + name, withExtension: nil), "run prepare.sh")
        }

        /// Color in the middle of the page.
        private func color(_ page: IOSurface) -> String {
            page.lock(options: .readOnly, seed: nil)
            defer { page.unlock(options: .readOnly, seed: nil) }
            let pixel = page.baseAddress + page.height / 2 * page.bytesPerRow + page.width / 2 * 4
            return [2, 1, 0].map { String(format: "%02x", pixel.load(fromByteOffset: $0, as: UInt8.self)) }.joined()
        }

        private func colors(_ book: Book) async throws -> [String] {
            var colors: [String] = []
            for index in 0..<book.pageCount { colors.append(color(try await book.page(index))) }
            return colors
        }

        @Test(arguments: ["order.cbz", "really-a-zip.cbr", "order.cbt"]) func pagesInNaturalOrder(name: String) async throws {
            let book = try await Book.open(file(name))
            defer { book.close() }
            #expect(try await colors(book) == ["ffff00", "ff0000", "00ff00", "0000ff"])
        }

        @Test func sevenZip() async throws {
            let book = try await Book.open(file("order.cb7"))
            defer { book.close() }
            #expect(try await colors(book) == ["ff0000", "00ff00", "0000ff"])
        }

        @Test func comicsOfTheLinuxTests() async throws {
            let zip = try await Book.open(file("sample.cbz")), rar = try await Book.open(file("sample.cbr"))
            #expect(try await colors(zip) == ["ff00ff", "ff8000"])   // PNG and TIFF
            #expect(try await colors(rar) == ["0080ff"])
            zip.close()
            rar.close()
        }

        /// The document of the Linux tests: each page is a different kind of content, and two are bombs.
        @Test func pdfOfTheLinuxTests() async throws {
            let book = try await Book.open(file("sample.pdf"))
            defer { book.close() }
            #expect(book.pageCount == 8)
            for (index, expected) in ["ff00ff", "ed1d24", "0000ff", "00ff00", "00ffff", nil, nil, "ffff00"].enumerated() {
                if let expected {
                    #expect(color(try await book.page(index)) == expected, "page \(index)")
                } else {
                    // Refused at once by the limit of memory, not after the limit of time.
                    await #expect(throws: AppError.stopped, "page \(index)") { try await book.page(index) }
                }
            }
        }

        @Test(arguments: ["bomb-lying-size.pdf", "bomb-in-mask.pdf"]) func pdfBombs(name: String) async throws {
            let book = try await Book.open(file(name))
            defer { book.close() }
            await #expect(throws: AppError.stopped) { try await book.page(0) }
        }

        @Test(arguments: [("damaged.pdf", AppError.damaged), ("truncated.cbz", .damaged), ("empty.cbz", .empty),
                          ("password.cbz", .password)])
        fileprivate func filesThatDoNotOpen(name: String, error: AppError) async throws {
            await #expect(throws: error) { try await Book.open(file(name)) }
        }

        @Test func pdfWithPassword() async throws {
            let url = FileManager.default.temporaryDirectory.appending(component: "\(UUID()).pdf")
            defer { try? FileManager.default.removeItem(at: url) }
            let options = [kCGPDFContextUserPassword: "secret", kCGPDFContextOwnerPassword: "secret"] as CFDictionary
            let context = try #require(CGContext(url as CFURL, mediaBox: nil, options))
            context.beginPDFPage(nil)
            context.endPDFPage()
            context.closePDF()
            await #expect(throws: AppError.password) { try await Book.open(url) }
        }

        /// A page that takes the service down, or fails, does not take the others with it.
        @Test func aBadPageFailsAlone() async throws {
            let book = try await Book.open(file("bad-page.cbz"))
            defer { book.close() }
            #expect(color(try await book.page(0)) == "ff0000")
            await #expect(throws: AppError.self) { try await book.page(1) }
            #expect(color(try await book.page(2)) == "00ff00")
            await #expect(throws: AppError.noPage) { try await book.page(3) }
        }

        /// When the service stops, the books open in it go on in the next one, without extracting again.
        @Test func openBooksSurviveTheService() async throws {
            let comic = try await Book.open(file("order.cbz")), pdf = try await Book.open(file("sample.pdf"))
            let bomb = try await Book.open(file("bomb-lying-size.pdf"))
            await #expect(throws: AppError.stopped) { try await bomb.page(0) }
            #expect(color(try await comic.page(1)) == "ff0000")
            #expect(color(try await pdf.page(0)) == "ff00ff")
            for book in [comic, pdf, bomb] { book.close() }
        }

        @Test func aSlowPageIsStopped() async throws {
            let book = try await Book.open(file("slow.pdf"))
            defer { book.close() }
            let started = ContinuousClock.now
            await #expect(throws: AppError.tooSlow) { try await book.page(0) }
            #expect(ContinuousClock.now - started < .seconds(pageTimeout + 12))
        }

        /// Without the changes described in README.md, one in eight failed, or took 5 GiB.
        @Test func manyLargePages() async throws {
            let book = try await Book.open(file("large-image.pdf"))
            defer { book.close() }
            for _ in 0..<40 { #expect(color(try await book.page(0)) == "00ff00") }
        }

        @Test func aClosedBookIsCancelled() async throws {
            let book = try await Book.open(file("order.cbz"))
            book.close()
            await #expect(throws: AppError.cancelled) { try await book.page(0) }
        }

        @Test func folderOfImages() async throws {
            let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            for (name, gray) in [("10.png", 0.0), ("2.png", 1.0), (".hidden.png", 0.5)] {
                try png(gray: gray).write(to: folder.appending(component: name))
            }
            try Data().write(to: folder.appending(component: "notes.txt"))
            let book = try await Book.open(folder), single = try await Book.open(folder.appending(component: "10.png"))
            #expect(try await colors(book) == ["ffffff", "000000"])
            #expect(single.start == 1 && single.pageCount == 2)
            book.close()
            single.close()
            try FileManager.default.removeItem(at: folder.appending(component: "2.png"))
            try FileManager.default.removeItem(at: folder.appending(component: "10.png"))
            await #expect(throws: AppError.empty) { try await Book.open(folder) }
        }

        /// 1800 pixels of width at most, with the same proportions.
        @Test func largeImagesAreScaledDown() async throws {
            let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: url) }
            try png(gray: 1, width: 3600, height: 5000).write(to: url.appending(component: "1.png"))
            let book = try await Book.open(url)
            defer { book.close() }
            let page = try await book.page(0)
            #expect(page.width == 1800 && page.height == 2500)
        }

        private func png(gray: Double, width: Int = 20, height: Int = 30) throws -> Data {
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let data = NSMutableData()
            let image = try #require(context.makeImage())
            let output = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(output, image, nil)
            #expect(CGImageDestinationFinalize(output))
            return data as Data
        }
    }
}
