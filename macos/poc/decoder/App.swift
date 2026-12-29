// Exercises the decoder service from a sandboxed app and prints what happened.
import Foundation

var failures = 0
func check(_ name: String, _ passed: Bool, _ detail: String) {
    print("\(passed ? "ok   " : "FALHA") \(name): \(detail)")
    if !passed { failures += 1 }
}

let connection = NSXPCConnection(serviceName: serviceName)
connection.remoteObjectInterface = NSXPCInterface(with: Decoder.self)
connection.resume()

/// Calls the service and waits; nil when it died before replying.
func call<T>(_ body: (Decoder, @escaping (T) -> Void) -> Void) -> (T?, Double) {
    let done = DispatchSemaphore(value: 0), started = ContinuousClock.now
    var result: T?
    let proxy = connection.remoteObjectProxyWithErrorHandler { _ in done.signal() } as! Decoder
    body(proxy) { result = $0; done.signal() }
    done.wait()
    return (result, (ContinuousClock.now - started) / .milliseconds(1))
}

typealias Page = (data: Data?, width: Int, height: Int)
func open(_ name: String) -> FileHandle {
    FileHandle(forReadingAtPath: Bundle.main.resourcePath! + "/" + name)!
}
func pdf(_ name: String, _ page: Int = 0, seconds: Double = 20) -> (Page?, Double) {
    call { service, done in service.pdf(open(name), page: page, seconds: seconds) { done(($0, $1, $2)) } }
}
func color(_ page: Page?) -> String {
    guard let page, let data = page.data else { return "nenhuma" }
    let at = (page.height / 2 * page.width + page.width / 2) * 4
    return data[at..<at + 3].map { String(format: "%02x", $0) }.joined()
}

let (limit, start) = call { (s: Decoder, d: @escaping (UInt64) -> Void) in s.limit(reply: d) }
check("limite de memória aplicado", (limit ?? 0) > 0, "serviço pronto em \(Int(start)) ms")
let port = UInt16(CommandLine.arguments[1])!, outside = CommandLine.arguments[2]
let (allowed, _) = call { (s: Decoder, d: @escaping ([String]) -> Void) in s.escape(path: outside, port: port, reply: d) }
check("sem arquivos nem rede", allowed == [], "permitido: \(allowed ?? ["?"])")

for (index, wanted) in ["ff00ff", "ed1d24", "0000ff", "00ff00", "00ffff"].enumerated() {
    let (page, took) = pdf("sample.pdf", index)
    check("PDF, página \(index + 1)", color(page) == wanted, "\(color(page)) em \(Int(took)) ms")
}
for name in ["sample.pdf#5", "sample.pdf#6", "bomba-em-smask.pdf#0", "bomba-em-form.pdf#0"] {
    let parts = name.split(separator: "#")
    let (page, took) = pdf(String(parts[0]), Int(parts[1])!)
    let (next, _) = pdf("sample.pdf", 7)
    check("bomba \(name)", page?.data == nil && color(next) == "ffff00", "recusada em \(Int(took)) ms; seguinte \(color(next))")
}
let (damaged, _) = pdf("damaged.pdf")
check("PDF danificado", damaged != nil && damaged!.data == nil, "erro, sem derrubar o serviço")
let (slow, took) = pdf("lento.pdf", seconds: 3)
let (after, _) = pdf("sample.pdf", 7)
check("tempo esgotado", slow == nil && took > 2900 && took < 4500 && color(after) == "ffff00", "encerrado em \(Int(took)) ms; seguinte \(color(after))")

var times: [Double] = []
for _ in 0..<10 {
    let (page, took): (Page?, Double) = call { s, d in s.image(open("big.jpg"), maxPixel: 2700) { d(($0, $1, $2)) } }
    if page?.data != nil { times.append(took) }
}
let (images, _) = call { (s: Decoder, d: @escaping (UInt64) -> Void) in s.memory(reply: d) }
check("memória real depois de 10 JPEG", (images ?? .max) < 384 << 20, "\((images ?? 0) >> 20) MiB")
check("JPEG de 24 Mpx", times.count == 10, "mediana \(Int(times.sorted()[times.count / 2])) ms, da leitura aos pixels no app")
// Many large pages in the same process: what they free must not use up the limit.
let (before, _) = call { (s: Decoder, d: @escaping (Int32) -> Void) in s.process(reply: d) }
let longStart = ContinuousClock.now
let long = (0..<40).filter { _ in pdf("imagem-35mpx-600dpi.pdf").0?.data == nil }.count
let longStop = ContinuousClock.now
let (same, _) = call { (s: Decoder, d: @escaping (Int32) -> Void) in s.process(reply: d) }
let (used, _) = call { (s: Decoder, d: @escaping (UInt64) -> Void) in s.memory(reply: d) }
check("memória real depois delas", (used ?? .max) < 384 << 20, "\((used ?? 0) >> 20) MiB")
check("40 páginas de 35 Mpx", long == 0 && before == same, "\(long) falhas, \(Int((longStop - longStart) / .milliseconds(40))) ms cada, mesmo processo: \(before == same)")

let (memory, _) = call { (s: Decoder, d: @escaping (Int) -> Void) in s.allocate(reply: d) }
check("memória recusada perto de 1 GiB", (memory ?? 9999) <= 1056 && (memory ?? 0) > 512, "\(memory ?? -1) MiB")
let (exhausted, _) = pdf("sample.pdf"), (recovered, _) = pdf("sample.pdf")
check("recuperação após esgotar a memória", color(recovered) == "ff00ff",
      "1º pedido: \(color(exhausted)), 2º: \(color(recovered))")
print(failures == 0 ? "todas as verificações passaram" : "\(failures) falhas")
exit(failures == 0 ? 0 : 1)
