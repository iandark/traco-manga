import Foundation

/// The decoder service: the only process that opens files from outside. It has no network and
/// no files besides the ones that the app hands over.
final class Service: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let session = DecoderSession()
        connection.exportedInterface = NSXPCInterface(with: (any DecoderProtocol).self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.end() }
        connection.resume()
        return true
    }
}

Protection.endQuietlyOnAbort()
// Names of entries in UTF-8, whatever the language of the system.
setlocale(LC_CTYPE, "en_US.UTF-8")

let service = Service()
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
