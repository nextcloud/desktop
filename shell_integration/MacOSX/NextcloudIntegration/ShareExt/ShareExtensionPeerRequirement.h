/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

static inline NSString *NCShareExtensionPeerRequirement(NSString *identifier, NSString *team, BOOL allowDevelopment)
{
    // The App Store re-signs submitted apps, so use their signed team entitlement.
    NSString *profiles = [NSString stringWithFormat:
                                       @"(certificate leaf[field.1.2.840.113635.100.6.1.9] "
                                       @"and entitlement[\"com.apple.developer.team-identifier\"] = \"%@\") "
                                       @"or (certificate 1[field.1.2.840.113635.100.6.2.6] "
                                       @"and certificate leaf[field.1.2.840.113635.100.6.1.13] "
                                       @"and certificate leaf[subject.OU] = \"%@\")",
                                       team,
                                       team];
    if (allowDevelopment) {
        profiles = [profiles stringByAppendingFormat:
                                 @" or (certificate 1[field.1.2.840.113635.100.6.2.1] "
                                 @"and certificate leaf[field.1.2.840.113635.100.6.1.12] "
                                 @"and certificate leaf[subject.OU] = \"%@\")",
                                 team];
    }
    return [NSString stringWithFormat:@"anchor apple generic and identifier \"%@\" and (%@)", identifier, profiles];
}

NS_ASSUME_NONNULL_END
