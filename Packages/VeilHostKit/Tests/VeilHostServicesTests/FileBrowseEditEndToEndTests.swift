import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
@testable import VeilHostServices

@Suite(.serialized) struct FileBrowseEditEndToEndTests {
    @Test func fileListReadWriteAndConflictOverVP() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        defer { Task { await host.shutdown() } }

        let repo = try await fixture.repository()
        try "initial content\n".write(toFile: "\(repo)/README.md", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: "\(repo)/Sources", withIntermediateDirectories: true)
        try "let x = 1\n".write(toFile: "\(repo)/Sources/App.swift", atomically: true, encoding: .utf8)

        let client = try await fixture.client()
        defer { client.close() }

        let added: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repo
        })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" })

        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = added.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = replay.id }
            $0.runtimeMode = .autoAcceptEdits
        })

        let rootList: VPFileListResponse = try await client.call(.fileList, VPFileListRequest.with {
            $0.threadID = created.threadID
            $0.directory = ""
        })
        #expect(rootList.entries.map(\.name) == ["Sources", "README.md"])
        #expect(rootList.entries.first?.isDirectory == true)

        let subList: VPFileListResponse = try await client.call(.fileList, VPFileListRequest.with {
            $0.threadID = created.threadID
            $0.directory = "Sources"
        })
        #expect(subList.entries.map(\.path) == ["Sources/App.swift"])

        let readResp: VPFileReadResponse = try await client.call(.fileRead, VPFileReadRequest.with {
            $0.threadID = created.threadID
            $0.path = "Sources/App.swift"
        })
        #expect(readResp.content == "let x = 1\n")
        #expect(!readResp.sha256.isEmpty)

        // Raster and vector images return preview metadata/bytes over VP.
        let tinyPNG = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        ])
        try tinyPNG.write(to: URL(fileURLWithPath: "\(repo)/Sources/preview.png"))
        let pngResp: VPFileReadResponse = try await client.call(.fileRead, VPFileReadRequest.with {
            $0.threadID = created.threadID
            $0.path = "Sources/preview.png"
        })
        #expect(pngResp.isBinary == true)
        #expect(pngResp.tooLarge == false)
        #expect(pngResp.mediaType == "image/png")
        #expect(pngResp.data == tinyPNG)

        let svgText = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 12 12"><rect width="12" height="12"/></svg>"#
        try svgText.write(toFile: "\(repo)/Sources/badge.svg", atomically: true, encoding: .utf8)
        let svgResp: VPFileReadResponse = try await client.call(.fileRead, VPFileReadRequest.with {
            $0.threadID = created.threadID
            $0.path = "Sources/badge.svg"
        })
        #expect(svgResp.isBinary == false)
        #expect(svgResp.mediaType == "image/svg+xml")
        #expect(svgResp.content == svgText)
        #expect(svgResp.data.isEmpty)

        // Idempotent write with the same command_id returns the cached response cleanly.
        let writeCommandID = TypeID.make("cmd")
        let writeRequest = VPFileWriteRequest.with {
            $0.threadID = created.threadID
            $0.path = "Sources/App.swift"
            $0.content = "let x = 42\n"
            $0.expectedSha256 = readResp.sha256
        }
        let firstWrite: VPFileWriteResponse = try await client.call(.fileWrite, writeRequest, commandID: writeCommandID)
        let retryWrite: VPFileWriteResponse = try await client.call(.fileWrite, writeRequest, commandID: writeCommandID)
        #expect(firstWrite.sha256 == retryWrite.sha256)
        #expect(firstWrite.sha256 != readResp.sha256)

        // Stale SHA-256 fails with workspace.file_conflict.
        do {
            let _: VPFileWriteResponse = try await client.call(.fileWrite, VPFileWriteRequest.with {
                $0.threadID = created.threadID
                $0.path = "Sources/App.swift"
                $0.content = "let x = 99\n"
                $0.expectedSha256 = readResp.sha256
            })
            Issue.record("expected conflict error")
        } catch let error as VPRemoteError {
            #expect(error.code == VPErrorCode.workspaceFileConflict)
        }

        // Escaping workspace fails with workspace.file_outside_root.
        do {
            let _: VPFileReadResponse = try await client.call(.fileRead, VPFileReadRequest.with {
                $0.threadID = created.threadID
                $0.path = "../outside.txt"
            })
            Issue.record("expected outside_root error")
        } catch let error as VPRemoteError {
            #expect(error.code == VPErrorCode.workspaceFileOutsideRoot)
        }
    }
}
