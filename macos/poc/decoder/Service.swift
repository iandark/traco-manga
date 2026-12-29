import Foundation
import ImageIO

/// Real memory of the process, which the limit of address space does not tell.
func footprint() -> UInt64 {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return result == 0 ? info.ri_phys_footprint : .max
}

/// Limits the address space to what the process has now and 1 GiB. Returns the limit, or 0.
/// Called before each request: malloc may keep the addresses of what was freed, and with a limit
/// set only once they add up until a normal page is refused.
func limitMemory() -> UInt64 {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / 4)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    let wanted = info.virtual_size + (1 << 30)
    var limit = rlimit(rlim_cur: wanted, rlim_max: rlim_t(Int64.max)), applied = rlimit()
    var core = rlimit(rlim_cur: 0, rlim_max: 0)
    guard result == KERN_SUCCESS, setrlimit(RLIMIT_AS, &limit) == 0, getrlimit(RLIMIT_AS, &applied) == 0,
          applied.rlim_cur == wanted, setrlimit(RLIMIT_CORE, &core) == 0 else { return 0 }
    return wanted
}

final class Service: NSObject, Decoder, NSXPCListenerDelegate {

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: Decoder.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    /// Runs `work` with 1 GiB more than now, and ends the process if it takes longer than
    /// `seconds`: nothing can stop a renderer from outside. Without the limit, it does not run.
    func within(_ seconds: Double, orElse refuse: () -> Void, _ work: () -> Void) {
        guard limitMemory() > 0 else { return refuse() }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { _exit(9) }
        timer.resume()
        defer { timer.cancel() }
        work()
    }

    func limit(reply: @escaping (UInt64) -> Void) { reply(limitMemory()) }

    func pdf(_ file: FileHandle, page: Int, seconds: Double, reply: @escaping (Data?, Int, Int) -> Void) {
        guard let data = try? file.readToEnd() else { return reply(nil, 0, 0) }
        within(seconds, orElse: { reply(nil, 0, 0) }) {
            let pdf = data.withUnsafeBytes { pdf_open($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
            guard let pdf else { return reply(nil, 0, 0) }
            defer { pdf_close(pdf) }
            var result: (data: Data, width: Int, height: Int)?
            let drawn = withUnsafeMutablePointer(to: &result) {
                pdf_render(pdf, page, 1800, 16000, $0) { context, pixels, width, height in
                    context!.assumingMemoryBound(to: (data: Data, width: Int, height: Int)?.self).pointee =
                        (Data(bytes: pixels!, count: width * height * 4), width, height)
                }
            }
            if drawn, let result { reply(result.data, result.width, result.height) } else { reply(nil, 0, 0) }
        }
    }

    func image(_ file: FileHandle, maxPixel: Int, reply: @escaping (Data?, Int, Int) -> Void) {
        guard let data = try? file.readToEnd() else { return reply(nil, 0, 0) }
        within(20, orElse: { reply(nil, 0, 0) }) {
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
                           kCGImageSourceThumbnailMaxPixelSize: maxPixel] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
                  let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return reply(nil, 0, 0) }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            reply(Data(bytes: context.data!, count: image.width * image.height * 4), image.width, image.height)
        }
    }

    func escape(path: String, port: UInt16, reply: @escaping ([String]) -> Void) {
        var allowed: [String] = []
        if FileManager.default.contents(atPath: path) != nil { allowed.append("read") }
        if FileManager.default.createFile(atPath: path + ".poc", contents: Data()) { allowed.append("write") }
        let connection = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(connection, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connected == 0 { allowed.append("connect") }
        close(connection)
        reply(allowed)
    }

    func process(reply: @escaping (Int32) -> Void) { reply(getpid()) }

    func memory(reply: @escaping (UInt64) -> Void) { reply(footprint()) }

    func allocate(reply: @escaping (Int) -> Void) {
        guard limitMemory() > 0 else { return reply(-1) }
        var blocks: [UnsafeMutableRawPointer] = []
        while blocks.count < 3072 / 16, let block = malloc(16 << 20) {
            memset(block, 1, 16 << 20)
            blocks.append(block)
        }
        blocks.forEach { free($0) }
        reply(blocks.count * 16)
    }
}

// Running out of memory aborts: expected with malicious files, so without a crash report.
signal(SIGABRT) { _ in _exit(8) }
let service = Service()
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
