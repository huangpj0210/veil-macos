import Foundation
import VeilClientRuntime
import VeilProtocol

extension HostStore {
    func browserSpace(for threadID: String) async -> VPBrowserSpace? {
        guard let client = surfaceClient,
              let response = try? await client.call(.surfaceList, VPSurfaceListRequest.with { $0.threadID = threadID }, as: VPSurfaceListResponse.self) else {
            return nil
        }
        return response.spaces.first
    }

    func browserPages(for threadID: String) async -> [VPBrowserPage] {
        await browserSpace(for: threadID)?.pages ?? []
    }
}
