/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2016 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef ACTIVITYDATA_H
#define ACTIVITYDATA_H

#include "syncfileitem.h"
#include "syncresult.h"
#include "account.h"

#include <QIcon>
#include <QJsonObject>
#include <QVariantMap>

namespace OCC {
/**
 * @brief The ActivityLink class describes actions of an activity
 *
 * These are part of notifications which are mapped into activities.
 */

class ActivityLink
{
    Q_GADGET

    Q_PROPERTY(QString imageSource MEMBER _imageSource)
    Q_PROPERTY(QString imageSourceHovered MEMBER _imageSourceHovered)
    Q_PROPERTY(QString label MEMBER _label)
    Q_PROPERTY(QString link MEMBER _link)
    Q_PROPERTY(QByteArray verb MEMBER _verb)
    Q_PROPERTY(bool primary MEMBER _primary)

public:
    static ActivityLink createFomJsonObject(const QJsonObject &obj);

    static constexpr auto WhitelistFolderVerb = "WHITELIST_FOLDER";
    static constexpr auto BlacklistFolderVerb = "BLACKLIST_FOLDER";
    /// Verb for the per-folder summary entry the file provider extension surfaces when an
    /// upload is refused for insufficient server-side quota. The link payload is the file
    /// provider domain identifier; `ActivityListModel::slotTriggerAction` dispatches this
    /// verb to `User::slotFileProviderRetryUploads` and clears the quota entries for the
    /// domain. See https://github.com/nextcloud/desktop/issues/9598.
    static constexpr auto FileProviderRetryUploadsVerb = "FILE_PROVIDER_RETRY_UPLOADS";

public:
    QString _imageSource;
    QString _imageSourceHovered;
    QString _label;
    QString _link;
    QByteArray _verb;
    bool _primary = false;
};

/**
 * @brief The PreviewData class describes the data about a file's preview.
 */

class PreviewData
{
    Q_GADGET

    Q_PROPERTY(QString source MEMBER _source)
    Q_PROPERTY(QString link MEMBER _link)
    Q_PROPERTY(QString mimeType MEMBER _mimeType)
    Q_PROPERTY(int fileId MEMBER _fileId)
    Q_PROPERTY(QString view MEMBER _view)
    Q_PROPERTY(bool isMimeTypeIcon MEMBER _isMimeTypeIcon)
    Q_PROPERTY(QString filename MEMBER _filename)

public:
    QString _source;
    QString _link;
    QString _mimeType;
    int _fileId = 0;
    QString _view;
    bool _isMimeTypeIcon = false;
    QString _filename;
};

struct RichSubjectParameter {
    Q_GADGET
    Q_PROPERTY(QString type MEMBER type)
    Q_PROPERTY(QString id MEMBER id)
    Q_PROPERTY(QString name MEMBER name)
    Q_PROPERTY(QString path MEMBER path)
    Q_PROPERTY(QUrl link MEMBER link)
    Q_PROPERTY(QString server MEMBER server)

public:
    QString type;    // Required
    QString id;      // Required
    QString name;    // Required
    QString path;    // Required (for files only)
    QUrl link;    // Optional (files only)
    QString server; // Optional (users only): set for users of another server
};

struct TalkNotificationData {
    Q_GADGET
    Q_PROPERTY(QString conversationToken MEMBER conversationToken)
    Q_PROPERTY(QString messageId MEMBER messageId)
    Q_PROPERTY(QString messageSent MEMBER messageSent)
    Q_PROPERTY(QString userAvatar MEMBER userAvatar)

public:
    QString conversationToken;
    QString messageId;
    QString messageSent;
    QString userAvatar;

    [[nodiscard]] bool operator==(const TalkNotificationData &other) const
    {
        return conversationToken == other.conversationToken &&
            messageId == other.messageId &&
            messageSent == other.messageSent &&
            userAvatar == other.userAvatar;
    }

    [[nodiscard]] bool operator!=(const TalkNotificationData &other) const
    {
        return conversationToken != other.conversationToken ||
            messageId != other.messageId ||
            messageSent != other.messageSent ||
            userAvatar != other.userAvatar;
    }
};

/* ==================================================================== */
/**
 * @brief Activity Structure
 * @ingroup gui
 *
 * contains all the information describing a single activity.
 */
class Activity
{
    Q_GADGET
    Q_PROPERTY(OCC::Activity::Type type MEMBER _type)
    Q_PROPERTY(OCC::TalkNotificationData talkNotificationData MEMBER _talkNotificationData)
    Q_PROPERTY(QVariantMap subjectRichParameters MEMBER _subjectRichParameters)

public:
    struct ActivityActionMetadata {
        int actionIndex = -1;
        ActivityLink link;
    };

    struct RichSubjectPreviewParameter {
        QString key;
        QString type;
        QString label;
    };

    struct RecentActivityPreviewText {
        QString title;
        QString subtitle;
    };

    using Identifier = QPair<qint64, QString>;

    // Note that these are in the order we want to present them in the model!
    enum Type {
        DummyFetchingActivityType,
        OpenSettingsNotificationType,
        NotificationType,
        SyncResultType,
        SyncFileItemType,
        ActivityType,
        DummyMoreActivitiesAvailableType,
    };

    Q_ENUM(Type)

    static Activity fromActivityJson(const QJsonObject &json, const AccountPtr account);

    static QString relativeServerFileTypeIconPath(const QMimeType &mimeType);
    static QString localFilePathForActivity(const Activity &activity, const AccountPtr account);

    using RichSubjectParameter = OCC::RichSubjectParameter;
    using TalkNotificationData = OCC::TalkNotificationData;

    Type _type;
    qint64 _id = 0LL;
    QString _fileAction;
    int _objectId = 0;
    TalkNotificationData _talkNotificationData;
    QString _app;
    QString _objectType;
    QString _objectName;
    QString _subject;
    QString _subjectRich;
    QVariantMap _subjectRichParameters;
    QString _subjectDisplay;
    QString _message;
    QString _folder;
    QString _file;
    QString _renamedFile;
    bool _isMultiObjectActivity = false;
    QUrl _link;
    QDateTime _dateTime;
    qint64 _expireAtMsecs = -1;
    QString _accName;
    QString _icon;
    bool _isCurrentUserFileActivity = false;
    QVector<PreviewData> _previews;

    // Stores information about the error
    SyncFileItem::Status _syncFileItemStatus = SyncFileItem::Status::NoStatus;
    SyncResult::Status _syncResultStatus = SyncResult::Status::Undefined;

    QVector<ActivityLink> _links;
    /**
     * @brief Sort operator to sort the list youngest first.
     * @param val
     * @return
     */

    bool _shouldNotify = true;

    [[nodiscard]] Identifier ident() const;

    [[nodiscard]] bool isSyncIssue() const;

    [[nodiscard]] bool isRecentActivityPreviewCandidate() const;

    [[nodiscard]] bool isNotificationPreviewCandidate() const;

    [[nodiscard]] bool isDismissableActivity() const;

    [[nodiscard]] QVariantList notificationPreviewActions() const;

    [[nodiscard]] QVector<ActivityActionMetadata> activityActionMetadata(const int maximumActionIndex = -1) const;

    [[nodiscard]] QString activitySubjectText() const;

    [[nodiscard]] RichSubjectPreviewParameter firstRichSubjectPreviewObjectParameter() const;

    [[nodiscard]] QString subjectWithoutRichParameter(const QString &parameterKey) const;

    [[nodiscard]] RecentActivityPreviewText recentActivityPreviewText() const;

    [[nodiscard]] QString compactNotificationTitle() const;

    /**
     * User ID, on the account's server, of the person the subject names: the parameter "user",
     * else "actor" or "author", else the first user parameter in subject order.
     * Guests and users of other servers are skipped. Empty if the subject names no such person.
     */
    [[nodiscard]] QString subjectPersonUserId() const;

    [[nodiscard]] QString recentActivitySystemIconName() const;

private:
    /**
     * The rich subject parameter keys in the order their placeholders appear in the rich subject,
     * followed by keys without a placeholder there, sorted.
     */
    [[nodiscard]] QStringList subjectRichParameterKeysInSubjectOrder() const;

    static QVariantMap notificationPreviewAction(const QString &label,
                                                 const QString &actionType,
                                                 const int actionIndex = -1,
                                                 const QByteArray &verb = {});

    static QString richSubjectParameterLabel(const Activity::RichSubjectParameter &parameter);

    static QVector<RichSubjectPreviewParameter> richSubjectPreviewParameters(const QVariantMap &parameters);

    static RichSubjectPreviewParameter firstRichSubjectPreviewParameterByType(const QVector<RichSubjectPreviewParameter> &parameters,
                                                                              const QStringList &types);

    static QString compactPathLabel(const QString &path);

    static QString normalizedPreviewText(QString text);
};

bool operator==(const Activity &rhs, const Activity &lhs);
bool operator!=(const Activity &rhs, const Activity &lhs);
bool operator<(const Activity &rhs, const Activity &lhs);
bool operator>(const Activity &rhs, const Activity &lhs);

/* ==================================================================== */
/**
 * @brief The ActivityList
 * @ingroup gui
 *
 * A QList based list of Activities
 */
using ActivityList = QList<Activity>;
}

Q_DECLARE_METATYPE(OCC::Activity)
Q_DECLARE_METATYPE(OCC::ActivityList)
Q_DECLARE_METATYPE(OCC::Activity::Type)
Q_DECLARE_METATYPE(OCC::Activity::RichSubjectParameter)
Q_DECLARE_METATYPE(OCC::ActivityLink)
Q_DECLARE_METATYPE(OCC::PreviewData)

#endif // ACTIVITYDATA_H
