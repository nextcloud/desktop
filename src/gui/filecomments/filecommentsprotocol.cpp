/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "filecommentsprotocol.h"

#include "common/utility.h"

#include <QJsonDocument>
#include <QJsonObject>
#include <QXmlStreamReader>
#include <QXmlStreamWriter>

using namespace Qt::StringLiterals;

namespace
{

constexpr auto davNamespace = "DAV:"_L1;
constexpr auto ownCloudNamespace = "http://owncloud.org/ns"_L1;
constexpr auto commentsPath = "remote.php/dav/comments/files/"_L1;

void startDocument(QXmlStreamWriter &writer, QLatin1StringView rootNamespace, const QString &rootName)
{
    writer.writeStartDocument();
    writer.writeNamespace(davNamespace, u"d"_s);
    writer.writeNamespace(ownCloudNamespace, u"oc"_s);
    writer.writeStartElement(rootNamespace, rootName);
}

void readCommentProperty(QXmlStreamReader &reader, OCC::FileComment &comment)
{
    const auto name = reader.name();
    if (name == "id"_L1) {
        comment.id = reader.readElementText();
    } else if (name == "verb"_L1) {
        comment.verb = reader.readElementText();
    } else if (name == "actorType"_L1) {
        comment.actorType = reader.readElementText();
    } else if (name == "actorId"_L1) {
        comment.actorId = reader.readElementText();
    } else if (name == "actorDisplayName"_L1) {
        comment.actorDisplayName = reader.readElementText();
    } else if (name == "message"_L1) {
        comment.message = reader.readElementText();
    } else if (name == "creationDateTime"_L1) {
        comment.rawCreationDateTime = reader.readElementText();
        auto rfc2822DateTime = comment.rawCreationDateTime;
        rfc2822DateTime.replace("GMT"_L1, "+0000"_L1);
        comment.creationDateTime = QDateTime::fromString(rfc2822DateTime, Qt::RFC2822Date);
    } else if (name == "isUnread"_L1) {
        comment.isUnread = reader.readElementText() == "true"_L1;
    } else if (name == "mention"_L1) {
        comment.mentions.append(OCC::FileComment::Mention{});
    } else if (name == "mentionType"_L1 && !comment.mentions.isEmpty()) {
        comment.mentions.last().type = reader.readElementText();
    } else if (name == "mentionId"_L1 && !comment.mentions.isEmpty()) {
        comment.mentions.last().id = reader.readElementText();
    } else if (name == "mentionDisplayName"_L1 && !comment.mentions.isEmpty()) {
        comment.mentions.last().displayName = reader.readElementText();
    }
}

}

namespace OCC::FileCommentsProtocol
{

QUrl commentsUrl(const QUrl &accountUrl, const QString &numericFileId)
{
    return Utility::concatUrlPath(accountUrl, commentsPath + numericFileId);
}

QByteArray reportRequestBody(const int limit)
{
    QByteArray body;
    QXmlStreamWriter writer(&body);
    startDocument(writer, ownCloudNamespace, u"filter-comments"_s);
    writer.writeTextElement(ownCloudNamespace, u"limit"_s, QString::number(limit));
    writer.writeTextElement(ownCloudNamespace, u"offset"_s, QString::number(0));
    writer.writeEndDocument();
    return body;
}

QByteArray postCommentRequestBody(const QString &message)
{
    const QJsonObject comment{
        {u"actorType"_s, u"users"_s},
        {u"verb"_s, QString::fromLatin1(commentVerb)},
        {u"message"_s, message},
    };
    return QJsonDocument(comment).toJson(QJsonDocument::Compact);
}

QByteArray readMarkerRequestBody(const QString &readMarker)
{
    QByteArray body;
    QXmlStreamWriter writer(&body);
    startDocument(writer, davNamespace, u"propertyupdate"_s);
    writer.writeStartElement(davNamespace, u"set"_s);
    writer.writeStartElement(davNamespace, u"prop"_s);
    writer.writeTextElement(ownCloudNamespace, u"readMarker"_s, readMarker);
    writer.writeEndDocument();
    return body;
}

std::optional<QList<FileComment>> parseReportResponse(const QByteArray &response)
{
    QXmlStreamReader reader(response);
    if (!reader.readNextStartElement() || reader.namespaceUri() != davNamespace || reader.name() != "multistatus"_L1) {
        return std::nullopt;
    }

    QList<FileComment> comments;
    std::optional<FileComment> currentComment;
    while (!reader.atEnd()) {
        reader.readNext();
        if (reader.isStartElement()) {
            if (reader.namespaceUri() == davNamespace && reader.name() == "response"_L1) {
                currentComment = FileComment{};
            } else if (currentComment && reader.namespaceUri() == ownCloudNamespace) {
                readCommentProperty(reader, *currentComment);
            }
        } else if (reader.isEndElement() && reader.namespaceUri() == davNamespace && reader.name() == "response"_L1) {
            if (currentComment && !currentComment->id.isEmpty()) {
                comments.append(*currentComment);
            }
            currentComment.reset();
        }
    }

    if (reader.hasError()) {
        return std::nullopt;
    }
    return comments;
}

}
