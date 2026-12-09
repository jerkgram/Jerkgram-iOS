import Foundation
import Postbox
import SwiftSignalKit

public extension Account {
    func exportJerkgramLocalSavedTags(admission: JerkgramArchiveFolderAdmission) -> Signal<Result<Data, LocalSavedTagsError>, NoError> {
        return self.postbox.transaction { transaction -> Result<LocalSavedTagsPortableSnapshot, LocalSavedTagsError> in
            return admission.execute { () -> Result<LocalSavedTagsPortableSnapshot, LocalSavedTagsError> in
                guard !self.supplementary, self.jerkgramArchiveAccessAllowed(),
                      let state = transaction.getState() as? AuthorizedAccountState,
                      state.peerId == self.peerId, state.isTestingEnvironment == self.testingEnvironment else { return .failure(.wrongAccount) }
                return transaction.exportLocalSavedTags(selfPeerId: self.peerId, testing: self.testingEnvironment)
            } ?? .failure(.unavailable)
        }
        |> deliverOn(Queue.concurrentDefaultQueue())
        |> map { result -> Result<Data, LocalSavedTagsError> in
            guard self.jerkgramArchiveAccessAllowed() else { return .failure(.unavailable) }
            return result.flatMap { snapshot in
                do {
                    let bytes = try snapshot.encode()
                    return self.jerkgramArchiveAccessAllowed() ? .success(bytes) : .failure(.unavailable)
                }
                catch let error as LocalSavedTagsError { return .failure(error) }
                catch { return .failure(.corruptStore) }
            }
        }
    }

    func importJerkgramLocalSavedTags(_ bytes: Data, admission: JerkgramArchiveFolderAdmission) -> Signal<Result<LocalSavedTagsPortableImportResult, LocalSavedTagsError>, NoError> {
        return deferred {
            do {
                let input = try LocalSavedTagsPortableSnapshot.decode(bytes, peer: self.peerId.toInt64(), testing: self.testingEnvironment)
                return self.postbox.transaction { transaction -> Result<LocalSavedTagsPortableImportResult, LocalSavedTagsError> in
                    return admission.execute { () -> Result<LocalSavedTagsPortableImportResult, LocalSavedTagsError> in
                        guard !self.supplementary, self.jerkgramArchiveAccessAllowed(),
                              let state = transaction.getState() as? AuthorizedAccountState,
                              state.peerId == self.peerId, state.isTestingEnvironment == self.testingEnvironment else { return .failure(.wrongAccount) }
                        return transaction.importLocalSavedTags(selfPeerId: self.peerId, testing: self.testingEnvironment,
                            snapshot: input, stillAuthorized: { self.jerkgramArchiveAccessAllowed() })
                    } ?? .failure(.unavailable)
                }
            } catch let error as LocalSavedTagsError { return .single(.failure(error)) }
            catch { return .single(.failure(.corruptStore)) }
        }
        |> runOn(Queue.concurrentDefaultQueue())
    }
}
