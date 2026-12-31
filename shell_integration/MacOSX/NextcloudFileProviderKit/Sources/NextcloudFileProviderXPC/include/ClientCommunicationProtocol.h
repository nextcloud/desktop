/*
 * SPDX-FileCopyrightText: 2023 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef ClientCommunicationProtocol_h
#define ClientCommunicationProtocol_h

#import <Foundation/Foundation.h>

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
 * @brief Hand over the account of the domain.
 * @param clientCertificate The PEM encoded TLS client certificate of the account, empty if it has none.
 * @param clientKey The PEM encoded private key of the client certificate, empty if the account has none.
 */
- (void)configureAccountWithUser:(NSString *)user
                          userId:(NSString *)userId
                       serverUrl:(NSString *)serverUrl
                        password:(NSString *)password
               clientCertificate:(NSString *)clientCertificate
                       clientKey:(NSString *)clientKey
                       userAgent:(NSString *)userAgent;

/**
 * @brief Clear the in-memory account and delete the stored password.
 *
 * The main app sends this when the account is signed out, needs credentials again, is redirected or must accept the terms of service.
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
