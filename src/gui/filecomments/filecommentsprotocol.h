/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include "filecomment.h"

#include <QByteArray>
#include <QList>
#include <QUrl>

#include <optional>

/**
 * Requests and responses of the comments DAV endpoint
 * remote.php/dav/comments/files/<numeric file ID>, available since Nextcloud 9.
 */
namespace OCC::FileCommentsProtocol
{

/// The most comments the server returns for a single REPORT request.
constexpr auto maxCommentsPerReport = 100;

/// The verb of comments written by people, as opposed to other entries such as reactions.
constexpr auto commentVerb = "comment";

[[nodiscard]] QUrl commentsUrl(const QUrl &accountUrl, const QString &numericFileId);

/// Body of the oc:filter-comments REPORT that lists the newest comments.
[[nodiscard]] QByteArray reportRequestBody(int limit);

/// JSON body of the POST that adds a comment written by the current user.
[[nodiscard]] QByteArray postCommentRequestBody(const QString &message);

/// Body of the PROPPATCH that marks all comments up to the given creation time as read.
[[nodiscard]] QByteArray readMarkerRequestBody(const QString &readMarker);

/// Parses the multistatus answer to the REPORT; returns no value if it is not valid XML.
[[nodiscard]] std::optional<QList<FileComment>> parseReportResponse(const QByteArray &response);

}
