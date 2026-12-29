// render-cg FILE PAGE OUT.ppm LIMIT(0|1): renders one page with Core Graphics, after a check of
// what its images need. Exit codes: 3 no limit, 4 damaged, 5 refused by the check.
import CoreGraphics
import Foundation

/// Decoded bytes that the images of one page may ask for.
let imageBudget = 600 << 20

func limitMemory(file: UInt64) {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / 4)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    var limit = rlimit(rlim_cur: info.virtual_size + file + (1 << 30), rlim_max: rlim_t(Int64.max))
    if result != KERN_SUCCESS || setrlimit(RLIMIT_AS, &limit) != 0 { exit(3) }
}

/// Adds up the images reachable from the resources of a page, from their dictionaries alone.
final class Survey {
    var bytes = 0
    var seen = Set<CGPDFStreamRef>()

    func resources(_ dict: CGPDFDictionaryRef, depth: Int = 0) {
        guard depth < 12 else { return }
        for key in ["XObject", "Pattern"] {
            var group: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(dict, key, &group), let group else { continue }
            CGPDFDictionaryApplyBlock(group, { _, object, _ in
                var stream: CGPDFStreamRef?
                if CGPDFObjectGetValue(object, .stream, &stream), let stream { self.stream(stream, depth) }
                return true
            }, nil)
        }
    }

    func stream(_ stream: CGPDFStreamRef, _ depth: Int) {
        guard seen.insert(stream).inserted, let dict = CGPDFStreamGetDictionary(stream) else { return }
        var width = 0, height = 0, bits = 8
        if CGPDFDictionaryGetInteger(dict, "Width", &width), CGPDFDictionaryGetInteger(dict, "Height", &height) {
            CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bits)
            // At most four components: an estimate from above, which overflow cannot fool.
            let (pixels, over) = max(width, 0).multipliedReportingOverflow(by: max(height, 0))
            bytes = over || pixels > 1 << 40 ? 1 << 50 : bytes + pixels * 4 * max(bits, 8) / 8
        }
        for key in ["SMask", "Mask"] {
            var mask: CGPDFStreamRef?
            if CGPDFDictionaryGetStream(dict, key, &mask), let mask { self.stream(mask, depth + 1) }
        }
        var inner: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dict, "Resources", &inner), let inner { resources(inner, depth: depth + 1) }
    }
}

let started = ContinuousClock.now
let args = CommandLine.arguments
let url = URL(fileURLWithPath: args[1])
let size = (try? FileManager.default.attributesOfItem(atPath: args[1])[.size] as? UInt64) ?? 0
if args[4] == "1" { limitMemory(file: size) }
guard let document = CGPDFDocument(url as CFURL), let page = document.page(at: Int(args[2])! + 1) else { exit(4) }
if let dict = page.dictionary {
    var resources: CGPDFDictionaryRef?
    if CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources {
        let survey = Survey()
        survey.resources(resources)
        if survey.bytes > imageBudget { exit(5) }
    }
}
let box = page.getBoxRect(.cropBox)
let scale = min(1800 / box.width, 16000 / box.height)
let (width, height) = (Int(box.width * scale), Int(box.height * scale))
guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { exit(1) }
context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
context.fill(CGRect(x: 0, y: 0, width: width, height: height))
context.interpolationQuality = .high
context.scaleBy(x: scale, y: scale)
context.translateBy(x: -box.minX, y: -box.minY)
context.drawPDFPage(page)
context.flush()
FileHandle.standardError.write(Data("render_ms \((ContinuousClock.now - started) / .milliseconds(1))\n".utf8))
let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
var out = Data("P6 \(width) \(height) 255\n".utf8)
out.reserveCapacity(width * height * 3 + 32)
for i in 0..<(width * height) { out.append(pixels + i * 4, count: 3) }
try! out.write(to: URL(fileURLWithPath: args[3]))
