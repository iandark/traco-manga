import SwiftUI

@main
struct TracoApp: App {
    init() {
        // The connection goes away with the client, after the request.
        DecoderClient().deleteLeftovers()
    }

    var body: some Scene {
        // The reader comes in the next stage.
        WindowGroup("Traçô") { Text(verbatim: "Traçô").frame(minWidth: 480, minHeight: 320) }
    }
}
