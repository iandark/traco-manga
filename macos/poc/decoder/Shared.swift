import Foundation

@objc protocol Decoder {
    /// Address space limit in force, or 0; then the service refuses to decode.
    func limit(reply: @escaping (UInt64) -> Void)
    func pdf(_ file: FileHandle, page: Int, seconds: Double, reply: @escaping (Data?, Int, Int) -> Void)
    func image(_ file: FileHandle, maxPixel: Int, reply: @escaping (Data?, Int, Int) -> Void)
    /// What the sandbox lets the service do: "read", "write" and "connect", when allowed.
    func escape(path: String, port: UInt16, reply: @escaping ([String]) -> Void)
    func memory(reply: @escaping (UInt64) -> Void)
    func process(reply: @escaping (Int32) -> Void)
    /// Asks for memory until it is refused; returns the MiB obtained.
    func allocate(reply: @escaping (Int) -> Void)
}

let serviceName = "io.github.iandark.TracoPoC.Decoder"
