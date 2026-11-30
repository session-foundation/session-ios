import Foundation
import GRDB
import SessionUtilitiesKit

public enum SNMessagingKit {
    public static let migrations: [Migration.Type] = [
        _001_SUK_InitialSetupMigration.self,
        _003_SUK_YDBToGRDBMigration.self,
        _004_SNK_InitialSetupMigration.self,
        _006_SMK_InitialSetupMigration.self,
        _008_SNK_YDBToGRDBMigration.self,
        _009_SMK_YDBToGRDBMigration.self,
        _010_FlagMessageHashAsDeletedOrInvalid.self,
        _011_RemoveLegacyYDB.self,
        _012_AddJobPriority.self,
        _013_FixDeletedMessageReadState.self,
        _014_FixHiddenModAdminSupport.self,
        _015_HomeQueryOptimisationIndexes.self,
        _016_ThemePreferences.self,
        _017_EmojiReacts.self,
        _018_OpenGroupPermission.self,
        _019_AddThreadIdToFTS.self,
        _020_AddJobUniqueHash.self,
        _021_AddSnodeReveivedMessageInfoPrimaryKey.self,
        _022_DropSnodeCache.self,
        _023_SplitSnodeReceivedMessageInfo.self,
        _024_ResetUserConfigLastHashes.self,
        _025_AddPendingReadReceipts.self,
        _026_AddFTSIfNeeded.self,
        _027_SessionUtilChanges.self,
        _028_GenerateInitialUserConfigDumps.self,
        _029_BlockCommunityMessageRequests.self,
        _030_MakeBrokenProfileTimestampsNullable.self,
        _031_RebuildFTSIfNeeded_2_4_5.self,
        _032_DisappearingMessagesConfiguration.self,
        _034_AddMissingWhisperFlag.self,
        _035_ReworkRecipientState.self,
        _036_GroupsRebuildChanges.self,
        _037_GroupsExpiredFlag.self,
        _038_FixBustedInteractionVariant.self,
        _039_DropLegacyClosedGroupKeyPairTable.self,
        _040_MessageDeduplicationTable.self,
        _041_RenameTableSettingToKeyValueStore.self,
        _042_MoveSettingsToLibSession.self,
        _043_RenameAttachments.self,
        _044_AddProMessageFlag.self,
        _045_LastProfileUpdateTimestamp.self,
        _046_RemoveQuoteUnusedColumnsAndForeignKeys.self,
        _047_DropUnneededColumnsAndTables.self,
        _048_SessionProChanges.self,
        _049_JobRunnerRefactorChanges.self,
        _050_AddEmptyPollTrackingForGroups.self,
        _051_AddUniqueJobConstraintBack.self,
        _052_RecoverBrokenCommunityAttachments.self,
        _053_RenameProColumnsForWireFormat.self,
        _054_AddUnsupportedMessageTable.self,
        _055_AddSnodeReceivedMessageInfoLookupIndex.self
    ]
    
    public static func configureJobRunner(using dependencies: Dependencies) async {
        // Configure the job executors
        let executors: [Job.Variant: JobExecutor.Type] = [
            .disappearingMessages: DisappearingMessagesJob.self,
            .failedMessageSends: FailedMessageSendsJob.self,
            .failedAttachmentDownloads: FailedAttachmentDownloadsJob.self,
            .reuploadUserDisplayPicture: ReuploadUserDisplayPictureJob.self,
            .retrieveDefaultOpenGroupRooms: RetrieveDefaultOpenGroupRoomsJob.self,
            .garbageCollection: GarbageCollectionJob.self,
            .reprocessUnsupportedMessages: ReprocessUnsupportedMessagesJob.self,
            .messageSend: MessageSendJob.self,
            .messageReceive: MessageReceiveJob.self,
            .sendReadReceipts: SendReadReceiptsJob.self,
            .attachmentUpload: AttachmentUploadJob.self,
            .groupLeaving: GroupLeavingJob.self,
            .attachmentDownload: AttachmentDownloadJob.self,
            .configurationSync: ConfigurationSyncJob.self,
            .configMessageReceive: ConfigMessageReceiveJob.self,
            .expirationUpdate: ExpirationUpdateJob.self,
            .checkForAppUpdates: CheckForAppUpdatesJob.self,
            .displayPictureDownload: DisplayPictureDownloadJob.self,
            .getExpiration: GetExpirationJob.self,
            .groupInviteMember: GroupInviteMemberJob.self,
            .groupPromoteMember: GroupPromoteMemberJob.self,
            .processPendingGroupMemberRemovals: ProcessPendingGroupMemberRemovalsJob.self,
            .failedGroupInvitesAndPromotions: FailedGroupInvitesAndPromotionsJob.self
        ]
        
        for (variant, executor) in executors {
            await dependencies[singleton: .jobRunner].setExecutor(executor, for: variant)
        }
        
        await dependencies[singleton: .jobRunner].setSortDataRetriever(
            FileJobDataSorter.self,
            for: .file
        )
        await dependencies[singleton: .jobRunner].registerStartupJobs(
            jobInfo: [
                JobRunner.StartupJobInfo(variant: .disappearingMessages, block: true),
                JobRunner.StartupJobInfo(variant: .failedMessageSends, block: true),
                JobRunner.StartupJobInfo(variant: .failedAttachmentDownloads, block: true),
                JobRunner.StartupJobInfo(variant: .reuploadUserDisplayPicture, block: false),
                JobRunner.StartupJobInfo(variant: .retrieveDefaultOpenGroupRooms, block: false),
                JobRunner.StartupJobInfo(variant: .garbageCollection, block: false),
                JobRunner.StartupJobInfo(variant: .reprocessUnsupportedMessages, block: false),
                JobRunner.StartupJobInfo(variant: .failedGroupInvitesAndPromotions, block: true),
                JobRunner.StartupJobInfo(variant: .syncPushTokens, block: false),
                JobRunner.StartupJobInfo(variant: .checkForAppUpdates, block: false)
            ]
        )
    }
}
