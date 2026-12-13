import Foundation
import Testing
@testable import POTagsCore

@Suite("Binding an existing potagsd without replacing the current library on failure")
struct DaemonLibraryBindingTests {
    private let db = "/tmp/Album A/potags.sqlite"
    private let ping = SystemPingResult(engineVersion: "1", contractVersion: "1", uptimeSec: 1, dbPath: "/tmp/Album A/potags.sqlite")
    private let merged = RemoteLibrarySummary(libraryId: "merged", name: "Attached", mergeState: "merged_attached")
    private let first = RemoteLibrarySummary(libraryId: "other", name: "Other")
    private let primary = RemoteLibrarySummary(libraryId: "remote-17", name: "Default")

    @Test("Use the advertised active library, not the first row or a local prototype ID")
    func defaultLibrary() throws {
        let listing = LibraryListResult(dbPath: db, defaultLibraryId: primary.libraryId, libraries: [merged, first, primary])
        let binding = try DaemonLibraryBinding(ping: ping, listing: listing)
        #expect(binding.library == primary)
        #expect(binding.directory == "/tmp/Album A")

        let legacy = LibraryListResult(dbPath: db, defaultLibraryId: nil, libraries: [merged, first])
        #expect(try DaemonLibraryBinding(ping: ping, listing: legacy).library == first)
    }

    @Test("Reject empty, attached, dangling and switched targets before binding")
    func invalidLibrary() {
        for listing in [
            LibraryListResult(dbPath: db, defaultLibraryId: nil, libraries: []),
            LibraryListResult(dbPath: db, defaultLibraryId: merged.libraryId, libraries: [first, merged]),
            LibraryListResult(dbPath: db, defaultLibraryId: "absent", libraries: [first]),
            LibraryListResult(dbPath: "/tmp/B/potags.sqlite", defaultLibraryId: nil, libraries: [first]),
            LibraryListResult(dbPath: "relative.db", defaultLibraryId: nil, libraries: [first])
        ] {
            #expect(throws: POTagsBackendError.self) {
                _ = try DaemonLibraryBinding(ping: ping, listing: listing)
            }
        }
    }

    @Test("Only daemon-generated cache paths may be used as grid previews")
    func previewPaths() {
        let name = "0123456789abcdef01234567.jpg"
        let folder = "/tmp/Album A"
        #expect(DaemonLibraryBinding.thumbnailPath(relativePath: "thumbs/\(name)", directory: folder) == "\(folder)/thumbs/\(name)")
        for path in [nil, "", "/thumbs/\(name)", "thumbs/../\(name)", "thumbs/0123.jpg", "thumbs/\(name).jpg", "original.jpg"] {
            #expect(DaemonLibraryBinding.thumbnailPath(relativePath: path, directory: folder) == nil)
        }
    }
}
