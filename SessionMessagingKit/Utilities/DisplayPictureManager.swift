// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

import UIKit
import Combine
import GRDB
import SessionUIKit
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - Singleton

public extension Singleton {
    static let displayPictureManager: SingletonConfig<DisplayPictureManager> = Dependencies.create(
        identifier: "displayPictureManager",
        createInstance: { dependencies, _ in DisplayPictureManager(using: dependencies) }
    )
}

// MARK: - Log.Category

public extension Log.Category {
    static let displayPictureManager: Log.Category = .create("DisplayPictureManager", defaultLevel: .info)
}

// MARK: - DisplayPictureManager

public actor DisplayPictureManager {
    public typealias UploadResult = (downloadUrl: String, filePath: String, encryptionKey: Data)
    
    public enum Update {
        case none
        
        case contactRemove
        case contactUpdateTo(url: String, key: Data)
        
        case currentUserRemove
        case currentUserUpdateTo(url: String, key: Data, type: UpdateType)
        
        case groupRemove
        case groupUploadImage(source: ImageDataManager.DataSource, cropRect: CGRect?)
        case groupUpdateTo(url: String, key: Data)
        
        static func contactUpdateTo(_ profile: VisibleMessage.VMProfile, fallback: Update) -> Update {
            return contactUpdateTo(profile.profilePictureUrl, key: profile.profileKey, fallback: fallback)
        }
        
        public static func contactUpdateTo(_ profile: Profile, fallback: Update) -> Update {
            return contactUpdateTo(profile.displayPictureUrl, key: profile.displayPictureEncryptionKey, fallback: fallback)
        }
        
        static func contactUpdateTo(_ url: String?, key: Data?, fallback: Update) -> Update {
            guard
                let url: String = url,
                let key: Data = key
            else { return fallback }
            
            return .contactUpdateTo(url: url, key: key)
        }
    }
    
    public enum UpdateType {
        case staticImage
        case animatedImage
        case reupload
        case config
    }
    
    public static let maxBytes: UInt = (5 * 1000 * 1000)
    public static let maxDimension: CGFloat = 600
    public static var encryptionKeySize: Int { LibSession.attachmentEncryptionKeySize }
    internal static let nonceLength: Int = 12
    internal static let tagLength: Int = 16
    
    nonisolated private let dependencies: Dependencies
    private let cache: StringCache = StringCache(
        totalCostLimit: 5 * 1024 * 1024 /// Max 5MB of url to hash data (approx. 20,000 records)
    )
    private var downloadsToSchedule: Set<DisplayPictureManager.TargetWithTimestamp> = []
    private var scheduleDownloadsTask: Task<Void, Never>?
    
    /// This stores the urls of pictures that profile updates have replaced while the new picture waits to be downloaded,
    /// keyed by profile id.
    ///
    /// The urls are only held in memory. After a restart the profile shows the placeholder until its download completes, and
    /// `GarbageCollectionJob` removes the old file because nothing in the database references it.
    nonisolated private let replacedProfilePictureUrls: ReplacedProfilePictureUrls = ReplacedProfilePictureUrls()
    
    // MARK: - Initalization
    
    init(using dependencies: Dependencies) {
        self.dependencies = dependencies
    }
    
    // MARK: - General
    
    nonisolated public static func isTooLong(profileUrl: String) -> Bool {
        /// String.utf8CString will include the null terminator (Int8)0 as the end of string buffer.
        /// When the string is exactly 100 bytes String.utf8CString.count will be 101.
        /// However in LibSession, the Contact C API supports 101 characters in order to account for
        /// the null terminator - char name[101]. So it is OK to use String.utf8.count
        return (profileUrl.utf8CString.count > LibSession.sizeMaxProfileUrlBytes)
    }
    
    nonisolated public func sharedDataDisplayPictureDirPath() -> String {
        let path: String = URL(fileURLWithPath: dependencies[singleton: .fileManager].appSharedDataDirectoryPath)
            .appendingPathComponent("DisplayPictures")
            .path
        try? dependencies[singleton: .fileManager].ensureDirectoryExists(at: path)
        
        return path
    }
    
    // MARK: - File Paths
    
    /// **Note:** Generally the url we get won't have an extension and we don't want to make assumptions until we have the actual
    /// image data so generate a name for the file and then determine the extension separately
    nonisolated public func path(for urlString: String?) throws -> String {
        guard
            let urlString: String = urlString,
            !urlString.isEmpty
        else { throw AttachmentError.invalidPath }
        
        /// If the provided url is located in the temporary directory then it _is_ a valid path, so we should just return it directly instead
        /// of generating a hash
        guard !dependencies[singleton: .fileManager].isLocatedInTemporaryDirectory(urlString) else {
            return urlString
        }
        
        /// Otherwise we need to generate the deterministic file path based on the url provided
        ///
        /// **Note:** Now that download urls could contain fragments (or query params I guess) that could result in inconsistent paths
        /// with old attachments so just to be safe we should strip them before generating the `urlHash`
        let urlNoQueryOrFragment: String = urlString
            .components(separatedBy: "?")[0]
            .components(separatedBy: "#")[0]
        let urlHash = try {
            guard let cachedHash: String = cache.object(forKey: urlNoQueryOrFragment) else {
                return try dependencies[singleton: .crypto]
                    .tryGenerate(.hash(message: Array(urlNoQueryOrFragment.utf8)))
                    .toHexString()
            }
            
            return cachedHash
        }()
        
        return URL(fileURLWithPath: sharedDataDisplayPictureDirPath())
            .appendingPathComponent(urlHash)
            .path
    }
    
    nonisolated public func resetStorage() {
        try? dependencies[singleton: .fileManager].removeItem(
            atPath: sharedDataDisplayPictureDirPath()
        )
    }
    
    // MARK: - Downloading
    
    /// Profile picture downloads can be triggered very frequently when processing messages so we want to throttle the updates to
    /// 250ms (it's for starting avatar downloads so that should definitely be fast enough)
    private func downloadPendingDisplayPictures() {
        guard scheduleDownloadsTask == nil else { return }
        
        scheduleDownloadsTask = Task(priority: .userInitiated) { [weak self, dependencies] in
            try? await Task.sleep(for: .milliseconds(250))
            
            let pendingInfo: Set<TargetWithTimestamp> = await (self?.popScheduledDownloads() ?? [])
            
            guard !pendingInfo.isEmpty else { return }
            
            try? await dependencies[singleton: .storage].write { db in
                pendingInfo.forEach { info in
                    dependencies[singleton: .jobRunner].add(
                        db,
                        job: Job(
                            variant: .displayPictureDownload,
                            uniqueKey: info.target.jobUniqueKey,
                            details: DisplayPictureDownloadJob.Details(
                                target: info.target,
                                timestamp: info.timestamp
                            )
                        )
                    )
                }
            }
            
            await self?.clearScheduledDownloadTask()
        }
    }
    
    public func scheduleDownload(
        for target: DisplayPictureDownloadJob.Target,
        timestamp: TimeInterval? = nil
    ) async {
        downloadsToSchedule.insert(TargetWithTimestamp(target: target, timestamp: timestamp))
        downloadPendingDisplayPictures()
    }
    
    private func popScheduledDownloads() -> Set<TargetWithTimestamp> {
        let result: Set<TargetWithTimestamp> = downloadsToSchedule
        downloadsToSchedule.removeAll()
        
        return result
    }
    
    private func clearScheduledDownloadTask() {
        scheduleDownloadsTask = nil
    }
    
    // MARK: - Replaced Profile Pictures
    
    /// Returns the path of the picture to show for a profile. This is its current picture once that is on disk, otherwise the
    /// picture it replaced while the new one waits to be downloaded. Downloads can stay queued for a long time, so showing the
    /// placeholder in the meantime would hide a picture we still have.
    nonisolated public func displayPath(profileId: String, url: String?) -> String? {
        let fileManager: FileManagerType = dependencies[singleton: .fileManager]
        
        if let path: String = try? path(for: url), fileManager.fileExists(atPath: path) {
            return path
        }
        
        guard
            let replacedPath: String = try? path(for: replacedProfilePictureUrls.url(for: profileId)),
            fileManager.fileExists(atPath: replacedPath)
        else { return nil }
        
        return replacedPath
    }
    
    /// This is called when a profile update changes the picture from `oldUrl` to `newUrl`. If the new picture still has to be
    /// downloaded then the old one is kept to show until it arrives, otherwise the old one is removed straight away.
    nonisolated public func profilePictureChanged(profileId: String, from oldUrl: String?, to newUrl: String) {
        let fileManager: FileManagerType = dependencies[singleton: .fileManager]
        let fileExists: (String?) -> Bool = { url in
            ((try? self.path(for: url)).map { fileManager.fileExists(atPath: $0) } ?? false)
        }
        
        guard !fileExists(newUrl) else {
            removeReplacedProfilePicture(profileId: profileId, currentUrl: newUrl)
            
            if let oldUrl, oldUrl != newUrl {
                removePictureFile(url: oldUrl)
            }
            return
        }
        
        /// If the old picture was itself still downloading then the picture already kept is still the newest one we can show.
        guard let oldUrl, fileExists(oldUrl) else { return }
        
        if let previousUrl: String = replacedProfilePictureUrls.set(oldUrl, for: profileId), previousUrl != oldUrl {
            removePictureFile(url: previousUrl)
        }
    }
    
    /// Stops keeping the replaced picture for a profile once its new picture has downloaded or it no longer has one. The file
    /// is removed unless the profile has gone back to that picture.
    nonisolated public func removeReplacedProfilePicture(profileId: String, currentUrl: String?) {
        guard
            let replacedUrl: String = replacedProfilePictureUrls.set(nil, for: profileId),
            replacedUrl != currentUrl
        else { return }
        
        removePictureFile(url: replacedUrl)
    }
    
    /// Returns the paths of the replaced pictures which are still being shown, so garbage collection can keep them.
    nonisolated public func replacedProfilePicturePaths() -> Set<String> {
        return Set(replacedProfilePictureUrls.allUrls.compactMap { try? path(for: $0) })
    }
    
    nonisolated private func removePictureFile(url: String) {
        guard let path: String = try? path(for: url) else { return }
        
        try? dependencies[singleton: .fileManager].removeItem(atPath: path)
        Task.detached(priority: .low) { [dependencies] in
            await dependencies[singleton: .imageDataManager].removeImage(
                identifier: ImageDataManager.DataSource.url(URL(fileURLWithPath: path)).identifier
            )
        }
    }
    
    // MARK: - Uploading
    
    private static func standardOperations(cropRect: CGRect?) -> Set<PendingAttachment.Operation> {
        return [
            .convert(to: .webPLossy(
                maxDimension: DisplayPictureManager.maxDimension,
                cropRect: cropRect,
                resizeMode: .fill
            )),
            .stripImageMetadata
        ]
    }
    
    public func reuploadNeedsPreparation(attachment: PendingAttachment) -> Bool {
        /// When re-uploading we only want to check if the file needs to be resized or converted to `WebP`/`GIF` to avoid a situation
        /// where different clients end up "ping-ponging" changes to the display picture
        ///
        /// **Note:** The `UTType` check behaves as an `OR`
        return attachment.needsPreparation(
            operations: [
                .convert(to: .webPLossy(maxDimension: DisplayPictureManager.maxDimension, resizeMode: .fill)),
                .convert(to: .gif(maxDimension: DisplayPictureManager.maxDimension, resizeMode: .fill))
            ]
        )
    }
    
    public func prepareDisplayPicture(
        attachment: PendingAttachment,
        fallbackIfConversionTakesTooLong: Bool = false,
        cropRect: CGRect? = nil
    ) async throws -> PreparedAttachment {
        /// If we don't want the fallbacks then just run the standard operations
        guard fallbackIfConversionTakesTooLong else {
            return try await attachment.prepare(
                .displayPictureManager,
                operations: DisplayPictureManager.standardOperations(cropRect: cropRect),
                using: dependencies
            )
        }
        
        actor TaskRacer<Success> {
            private let allTasks: [Task<Success, Error>]
            private var continuation: CheckedContinuation<Success, Error>?
            private var hasFinished = false
            
            public static func race(_ tasks: Task<Success, Error>...) async throws -> Success {
                guard !tasks.isEmpty else { throw AttachmentError.invalidData }
                
                let racer: TaskRacer = TaskRacer(tasks: tasks)
                
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        Task {
                            await racer.setContinuation(continuation)
                            
                            for task in tasks {
                                Task {
                                    let result = await task.result
                                    await racer.tryToFinish(with: result)
                                }
                            }
                        }
                    }
                } onCancel: {
                    for task in tasks {
                        task.cancel()
                    }
                }
            }
            
            init(tasks: [Task<Success, Error>]) {
                self.allTasks = tasks
            }
            
            func setContinuation(_ continuation: CheckedContinuation<Success, Error>) {
                self.continuation = continuation
            }
            
            func tryToFinish(with result: Result<Success, Error>) {
                guard !hasFinished else { return }
                
                hasFinished = true
                
                continuation?.resume(with: result)
                continuation = nil
                
                for task in allTasks {
                    task.cancel()
                }
            }
        }
        
        /// The desired output for a profile picture is a `WebP` at the specified size (and `cropRect`) that is generated in under `5s`
        do {
            let result: PreparedAttachment = try await TaskRacer<PreparedAttachment>.race(
                Task {
                    return try await attachment.prepare(
                        .displayPictureManager,
                        operations: DisplayPictureManager.standardOperations(cropRect: cropRect),
                        using: dependencies
                    )
                },
                Task {
                    try await Task.sleep(for: .seconds(5))
                    throw AttachmentError.conversionTimeout
                }
            )
            
            let preparedSize: UInt64? = dependencies[singleton: .fileManager].fileSize(of: result.filePath)
            
            guard (preparedSize ?? UInt64.max) < attachment.fileSize else {
                throw AttachmentError.conversionResultedInLargerFile
            }
            
            return result
        }
        catch AttachmentError.conversionTimeout {}              /// Expected case
        catch AttachmentError.conversionResultedInLargerFile {} /// Expected case
        catch { throw error }
        
        /// If the original file was a `GIF` then we should see if we can just resize/crop that instead, but since we've already waited
        /// for `5s` we only want to give `2s` for this conversion
        ///
        /// **Note:** In this case we want to ignore any error and just fallback to the original file (with metadata stripped)
        if attachment.utType == .gif {
            do {
                let result: PreparedAttachment = try await TaskRacer<PreparedAttachment>.race(
                    Task {
                        return try await attachment.prepare(
                            .displayPictureManager,
                            operations: [
                                .convert(to: .gif(
                                    maxDimension: DisplayPictureManager.maxDimension,
                                    cropRect: cropRect,
                                    resizeMode: .fill
                                )),
                                .stripImageMetadata
                            ],
                            using: dependencies
                        )
                    },
                    Task {
                        try await Task.sleep(for: .seconds(2))
                        throw AttachmentError.conversionTimeout
                    }
                )
                
                /// Only return the resized GIF if it's smaller than the original (the current GIF encoding we use is just the built-in iOS
                /// encoding which isn't very advanced, as such some GIFs can end up quite large, even if they are cropped versions
                /// of other GIFs - this is likely due to the lack of "frame differencing" support)
                let preparedSize: UInt64? = dependencies[singleton: .fileManager].fileSize(of: result.filePath)
                
                guard (preparedSize ?? UInt64.max) < attachment.fileSize else {
                    throw AttachmentError.conversionResultedInLargerFile
                }
                
                return result
            }
            catch AttachmentError.conversionTimeout {}              /// Expected case
            catch AttachmentError.conversionResultedInLargerFile {} /// Expected case
            catch { throw error }
        }
        
        /// If we weren't able to generate the `WebP` (or resized `GIF` if the source was a `GIF`) then just use the original source
        /// with metadata stripped
        return try await attachment.prepare(
            .displayPictureManager,
            operations: [.stripImageMetadata],
            using: dependencies
        )
    }
    
    public func uploadDisplayPicture(preparedAttachment: PreparedAttachment) async throws -> UploadResult {
        let uploadResponse: FileMetadata
        let pendingAttachment: PendingAttachment = try PendingAttachment(
            attachment: preparedAttachment.attachment,
            using: dependencies
        )
        let attachment: PreparedAttachment = try await pendingAttachment.prepare(
            .displayPictureManager,
            operations: [
                .encrypt(domain: .profilePicture)
            ],
            using: dependencies
        )
        
        /// Clean up the file after the upload completes
        defer { try? dependencies[singleton: .fileManager].removeItem(atPath: attachment.filePath) }
        
        try Task.checkCancellation()
        
        /// Ensure we have an encryption key for the `PreparedAttachment` we want to use as a display picture
        guard let encryptionKey: Data = attachment.attachment.encryptionKey else {
            throw AttachmentError.notEncrypted
        }
        
        do {
            uploadResponse = try await dependencies[singleton: .network].upload(
                fileURL: URL(fileURLWithPath: attachment.filePath),
                fileName: nil,
                stallTimeout: Network.fileUploadTimeout,
                requestTimeout: Network.fileUploadTimeout,
                overallTimeout: Network.fileUploadTimeout,
                desiredPathIndex: nil
            )
        }
        catch NetworkError.maxFileSizeExceeded { throw AttachmentError.fileSizeTooLarge }
        catch { throw AttachmentError.uploadFailed }
        
        try Task.checkCancellation()
        
        /// Generate the `downloadUrl` and move the temporary file to it's expected destination
        ///
        /// **Note:** Display pictures are currently stored unencrypted so we need to move the original `preparedAttachment`
        /// file to the `finalFilePath` rather than the encrypted one
        // FIXME: Should probably store display pictures encrypted and decrypt on load
        let downloadUrl: String = try await dependencies[singleton: .network].generateDownloadUrl(
            fileId: uploadResponse.id
        )
        let finalFilePath: String = try dependencies[singleton: .displayPictureManager].path(for: downloadUrl)
        try dependencies[singleton: .fileManager].moveItem(
            atPath: preparedAttachment.filePath,
            toPath: finalFilePath
        )
        
        /// Load the data into the `imageDataManager` (assuming we will use it elsewhere in the UI)
        Task.detached(priority: .userInitiated) { [dependencies] in
            await dependencies[singleton: .imageDataManager].load(.url(URL(fileURLWithPath: finalFilePath)))
        }
        
        return (downloadUrl, finalFilePath, encryptionKey)
    }
}

// MARK: - ReplacedProfilePictureUrls

/// This store is read synchronously while the UI renders, so it is guarded by a lock rather than by the
/// `DisplayPictureManager` actor.
private final class ReplacedProfilePictureUrls: @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private var urls: [String: String] = [:]
    
    var allUrls: [String] { lock.withLock { Array(urls.values) } }
    
    func url(for profileId: String) -> String? {
        return lock.withLock { urls[profileId] }
    }
    
    /// Stores `url` for the profile and returns the url which was previously stored for it.
    @discardableResult func set(_ url: String?, for profileId: String) -> String? {
        return lock.withLock {
            let previousUrl: String? = urls[profileId]
            urls[profileId] = url
            
            return previousUrl
        }
    }
}

// MARK: - Convenience

public extension DisplayPictureManager {
    struct TargetWithTimestamp: Hashable {
        let target: DisplayPictureDownloadJob.Target
        let timestamp: TimeInterval?
    }
}
