import Foundation
import Testing
@testable import POTagsCore

@Suite("Export RPC contract")
struct ExportContractTests {
    @Test("ExportCreateResult decodes legacy payload without recovery key")
    func decodeLegacyPayload() throws {
        let json = Data(#"{"job_id":"j1","export_id":"e1"}"#.utf8)
        let decoded = try JSONDecoder().decode(ExportCreateResult.self, from: json)
        #expect(decoded.jobId == "j1")
        #expect(decoded.exportId == "e1")
        #expect(decoded.recoveryKey == nil)
        #expect(decoded.archivePath == nil)
        #expect(decoded == ExportCreateResult(jobId: "j1", exportId: "e1"))
    }

    @Test("ExportCreateResult decodes v4 payload with recovery key and archive path")
    func decodeV4Payload() throws {
        let json = Data(
            #"{"job_id":"j1","export_id":"e1","recovery_key":"POTAGS-REC-TEST","archive_path":"/tmp/a.potagsenc"}"#.utf8
        )
        let decoded = try JSONDecoder().decode(ExportCreateResult.self, from: json)
        #expect(decoded.jobId == "j1")
        #expect(decoded.exportId == "e1")
        #expect(decoded.recoveryKey == "POTAGS-REC-TEST")
        #expect(decoded.archivePath == "/tmp/a.potagsenc")
    }
}
