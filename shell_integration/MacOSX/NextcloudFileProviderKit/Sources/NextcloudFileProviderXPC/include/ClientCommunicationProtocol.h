/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef ClientCommunicationProtocol_h
#define ClientCommunicationProtocol_h

#import <Foundation/Foundation.h>

static NSString *const FileProviderAccountSetupErrorDomain = @"com.nextcloud.desktopclient.FileProvider.AccountSetup";

typedef NS_ENUM(NSInteger, FileProviderAccountSetupErrorCode) {
    FileProviderAccountSetupErrorStopRequired = 1,
    FileProviderAccountSetupErrorTimedOut = 2,
    FileProviderAccountSetupErrorInvalidStopIdentifier = 3,
};

@protocol ClientCommunicationProtocol

/**
 * @brief Get the raw file provider domain identifier value.
 */
- (void)getFileProviderDomainIdentifierWithCompletionHandler:(void(^)(NSString *extensionAccountId, NSError *error))completionHandler;

/**
 * @brief Ask the file provider extension whether it has dirty user data.
 */
- (void)hasDirtyUserDataWithCompletionHandler:(void(^)(BOOL hasDirtyUserData))completionHandler;

/**
 * @brief Take the account offline and return a restart identifier once its previous operations have stopped.
 */
- (void)stopAccountSessionForgettingPassword:(BOOL)forgetPassword completionHandler:(void (^)(NSString *_Nullable stopIdentifier))completionHandler;

/**
 * @brief Validate and publish an account, replying with nil on success.
 * A missing restart identifier allows setup with the current DAV binding.
 * FileProviderAccountSetupErrorStopRequired means that the app must stop the domain before configuring it.
 */
- (void)configureAccountWithUser:(NSString *)user
                          userId:(NSString *)userId
                       serverUrl:(NSString *)serverUrl
                        password:(NSString *)password
                       userAgent:(NSString *)userAgent
                       afterStop:(NSString *_Nullable)stopIdentifier
               completionHandler:(void (^)(NSError *_Nullable error))completionHandler;

- (void)configureAccountWithUser:(NSString *)user
                          userId:(NSString *)userId
                       serverUrl:(NSString *)serverUrl
                        password:(NSString *)password
                       userAgent:(NSString *)userAgent;

/**
 * @brief Clear the in-memory account and delete the stored password.
 *
 * Retained for compatibility with versions of the main app which do not acknowledge account stops.
 */
- (void)removeAccountConfig;

/**
 * @brief Forget the account and delete the password the extension stored for this domain, then call the completion handler.
 *
 * The main app calls this before it removes the domain.
 * deleted is YES when no item of this domain is left, including when there was none.
 */
- (void)deletePasswordWithCompletionHandler:(void (^)(BOOL deleted))completionHandler;

- (void)setIgnoreList:(NSArray<NSString *> *)ignoreList;

/**
 * @brief Process numeric WebDAV file IDs received from notify-push.
 *
 * An empty array represents a legacy notification without file IDs and must trigger a refresh.
 * Otherwise, the extension refreshes only if at least one file ID belongs to locally known metadata.
 */
- (void)processFileIdsChanged:(NSArray<NSNumber *> *)fileIds
             completionHandler:(void(^)(BOOL processed))completionHandler;

@end

#endif /* ClientCommunicationProtocol_h */
