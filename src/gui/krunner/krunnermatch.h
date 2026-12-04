/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>
#include <QVariantMap>

namespace OCC
{

/**
 * @brief One search result returned by the org.kde.krunner1 Match method.
 *
 * The member order matches the D-Bus structure "(sssida{sv})".
 */
struct KRunnerMatch {
    /** @brief Opaque identifier that KRunner passes back to Run. */
    QString id;
    QString text;
    /** @brief Freedesktop icon name. */
    QString iconName;
    /** @brief KRunner category relevance (KF6) or match type (KF5). */
    int categoryRelevance = 0;
    /** @brief Ranking within the category, from 0 to 1. */
    double relevance = 0;
    /** @brief Optional "subtext", "category" and "urls" entries. */
    QVariantMap properties;
};

}
