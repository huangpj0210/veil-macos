import Foundation

extension HostStore {
    func enqueueDroppedURLs(_ urls: [URL], for threadID: String) {
        let valid = urls.filter { $0.isFileURL && !$0.hasDirectoryPath }
        guard !valid.isEmpty, !threadID.isEmpty else { return }
        droppedURLsByThread[threadID, default: []].append(contentsOf: valid)
    }

    func consumeDroppedURLs(for threadID: String) -> [URL] {
        guard let urls = droppedURLsByThread.removeValue(forKey: threadID), !urls.isEmpty else {
            return []
        }
        return urls
    }
}
