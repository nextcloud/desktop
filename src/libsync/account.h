/*
 * SPDX-FileCopyrightText: 2017 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2013 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef SERVERCONNECTION_H
#define SERVERCONNECTION_H

#include "accountfwd.h"
#include "capabilities.h"
#include "clientsideencryption.h"
#include "clientstatusreporting.h"
#include "common/utility.h"
#include "common/vfs.h"
#include "settings/managedproxysettings.h"
#include "settings/servermanagedsettings.h"
#include "syncfileitem.h"
#include "updatechannel.h"

#include <QByteArray>
#include <QHttpMultiPart>
#include <QNetworkCookie>
#include <QNetworkProxy>
#include <QNetworkRequest>
#include <QSharedPointer>
#include <QSslCertificate>
#include <QSslCipher>
#include <QSslConfiguration>
#include <QSslError>
#include <QSslSocket>
#include <QTimer>
#include <QUrl>
#include <QUuid>
#include <functional>

#ifndef TOKEN_AUTH_ONLY
#include <QPixmap>
#endif

#include <memory>
#include <optional>

class QSettings;
class QNetworkReply;
class QUrl;
class QNetworkAccessManager;

namespace QKeychain {
class Job;
class WritePasswordJob;
class ReadPasswordJob;
}

namespace OCC {

class AbstractCredentials;
class AccessManager;
class SimpleNetworkJob;
class PushNotifications;
class UserStatusConnector;
class SyncJournalDb;

/**
 * @brief Reimplement this to handle SSL errors from libsync
 * @ingroup libsync
 */
class AbstractSslErrorHandler
{
public:
    virtual ~AbstractSslErrorHandler() = default;
    virtual bool handleErrors(QList<QSslError>, const QSslConfiguration &conf, QList<QSslCertificate> *, AccountPtr) = 0;
};

/**
 * @brief The Account class represents an account on an ownCloud Server
 * @ingroup libsync
 *
 * The Account has a name and url. It also has information about credentials,
 * SSL errors and certificates.
 */
class OWNCLOUDSYNC_EXPORT Account : public QObject
{
    Q_OBJECT
    Q_PROPERTY(QString id MEMBER _id)
    Q_PROPERTY(QUuid uuid MEMBER _uuid)
    Q_PROPERTY(QString davUser MEMBER _davUser)
    Q_PROPERTY(QString davDisplayName MEMBER _davDisplayName)
    Q_PROPERTY(QString prettyName READ prettyName NOTIFY prettyNameChanged)
    Q_PROPERTY(QUrl url MEMBER _url)
    Q_PROPERTY(bool e2eEncryptionKeysGenerationAllowed MEMBER _e2eEncryptionKeysGenerationAllowed)
    Q_PROPERTY(bool askUserForMnemonic READ askUserForMnemonic WRITE setAskUserForMnemonic NOTIFY askUserForMnemonicChanged)
    Q_PROPERTY(QNetworkProxy::ProxyType proxyType READ proxyType WRITE setProxyType NOTIFY proxyTypeChanged)
    Q_PROPERTY(QString proxyHostName READ proxyHostName WRITE setProxyHostName NOTIFY proxyHostNameChanged)
    Q_PROPERTY(int proxyPort READ proxyPort WRITE setProxyPort NOTIFY proxyPortChanged)
    Q_PROPERTY(bool proxyNeedsAuth READ proxyNeedsAuth WRITE setProxyNeedsAuth NOTIFY proxyNeedsAuthChanged)
    Q_PROPERTY(QString proxyUser READ proxyUser WRITE setProxyUser NOTIFY proxyUserChanged)
    Q_PROPERTY(QString proxyPassword READ proxyPassword WRITE setProxyPassword NOTIFY proxyPasswordChanged)
    Q_PROPERTY(AccountNetworkTransferLimitSetting uploadLimitSetting READ uploadLimitSetting WRITE setUploadLimitSetting NOTIFY uploadLimitSettingChanged)
    Q_PROPERTY(AccountNetworkTransferLimitSetting downloadLimitSetting READ downloadLimitSetting WRITE setDownloadLimitSetting NOTIFY downloadLimitSettingChanged)
    Q_PROPERTY(unsigned int uploadLimit READ uploadLimit WRITE setUploadLimit NOTIFY uploadLimitChanged)
    Q_PROPERTY(unsigned int downloadLimit READ downloadLimit WRITE setDownloadLimit NOTIFY downloadLimitChanged)
    Q_PROPERTY(bool enforceUseHardwareTokenEncryption READ enforceUseHardwareTokenEncryption NOTIFY enforceUseHardwareTokenEncryptionChanged)
    Q_PROPERTY(QString encryptionHardwareTokenDriverPath READ encryptionHardwareTokenDriverPath NOTIFY encryptionHardwareTokenDriverPathChanged)
    Q_PROPERTY(QByteArray encryptionCertificateFingerprint READ encryptionCertificateFingerprint WRITE setEncryptionCertificateFingerprint NOTIFY encryptionCertificateFingerprintChanged)
#ifdef BUILD_FILE_PROVIDER_MODULE
    Q_PROPERTY(QString fileProviderDomainIdentifier READ fileProviderDomainIdentifier WRITE setFileProviderDomainIdentifier)
#endif

public:
    enum class AccountNetworkTransferLimitSetting {
        LegacyGlobalLimit = -2, // Until 3.17.0 a value of -2 was interpreted as "Use global network settings", it's now used to fall back to "No limit".  See also GH#8743
        AutoLimit = -1, // Deprecated: auto limit removed, treated as "No limit" for migration
        NoLimit,
        ManualLimit,
    };
    Q_ENUM(AccountNetworkTransferLimitSetting)

    static AccountPtr create();
    ~Account() override;

    AccountPtr sharedFromThis();

    [[nodiscard]] AccountPtr sharedFromThis() const;

    /**
     * The user that can be used in dav url.
     *
     * This can very well be different from the login user that's
     * stored in credentials()->user().
     */
    [[nodiscard]] QString davUser() const;
    void setDavUser(const QString &newDavUser);

    [[nodiscard]] QString userFromCredentials() const;

    [[nodiscard]] QString davDisplayName() const;
    void setDavDisplayName(const QString &newDisplayName);

#ifndef TOKEN_AUTH_ONLY
    [[nodiscard]] QImage avatar() const;
    void setAvatar(const QImage &img);
#endif

    /// The name of the account as shown in the toolbar
    [[nodiscard]] QString displayName() const;

    /// The name of the account as shown in the windows shortcut explorer
    [[nodiscard]] QString shortcutName() const;

    /// User id in a form 'user@example.de, optionally port is added (if it is not 80 or 443)
    [[nodiscard]] QString userIdAtHostWithPort() const;

    /// The name of the account that is displayed as nicely as possible,
    /// e.g. the actual name of the user (John Doe). If this cannot be
    /// provided, defaults to davUser (e.g. johndoe)
    [[nodiscard]] QString prettyName() const;

    [[nodiscard]] QColor accentColor() const;
    [[nodiscard]] QColor headerColor() const;
    [[nodiscard]] QColor headerTextColor() const;

    /// The internal id of the account.
    [[nodiscard]] QString id() const;

    /** Server url of the account */
    void setUrl(const QUrl &url);
    [[nodiscard]] QUrl url() const { return _url; }
    [[nodiscard]] QUrl publicShareLinkUrl() const;

    [[nodiscard]] bool isPublicShareLink() const
    {
        return _isPublicLink;
    }

    /// Adjusts _userVisibleUrl once the host to use is discovered.
    void setUserVisibleHost(const QString &host);

    /**
     * @brief The possibly themed dav path for the account. It has
     *        a trailing slash.
     * @returns the (themeable) dav path for the account.
     */
    [[nodiscard]] QString davPath() const;

    /**
     * @brief The possibly themed dav path root for the account. It has
     *        no trailing slash.
     * @returns the (themeable) dav path for the account.
     */
    [[nodiscard]] QString davPathRoot() const;

    /** Returns webdav entry URL, based on url() */
    [[nodiscard]] QUrl davUrl() const;
    [[nodiscard]] QUrl davUrlForUser(const QString &davUser) const;

    /** @brief Builds an internal link using the Global Scale token when available.
     * @returns An empty URL when the numeric file ID is empty.
     */
    [[nodiscard]] QUrl internalLinkUrl(const QByteArray &numericFileId) const;

    /** Holds the accounts credentials */
    [[nodiscard]] AbstractCredentials *credentials() const;
    void setCredentials(AbstractCredentials *cred);

    /** Create a network request on the account's QNAM.
     *
     * Network requests in AbstractNetworkJobs are created through
     * this function. Other places should prefer to use jobs or
     * sendRequest().
     */
    QNetworkReply *sendRawRequest(const QByteArray &verb,
                                  const QUrl &url,
                                  QNetworkRequest req = QNetworkRequest(),
                                  QIODevice *data = nullptr);

    QNetworkReply *sendRawRequest(const QByteArray &verb,
                                  const QUrl &url,
                                  QNetworkRequest req,
                                  const QByteArray &data);

    QNetworkReply *sendRawRequest(const QByteArray &verb,
                                  const QUrl &url,
                                  QNetworkRequest req,
                                  QHttpMultiPart *data);

    /** Create and start network job for a simple one-off request.
     *
     * More complicated requests typically create their own job types.
     */
    SimpleNetworkJob *sendRequest(const QByteArray &verb,
        const QUrl &url,
        QNetworkRequest req = QNetworkRequest(),
        QIODevice *data = nullptr);

    /** The ssl configuration during the first connection */
    QSslConfiguration getOrCreateSslConfig();
    [[nodiscard]] QSslConfiguration sslConfiguration() const { return _sslConfiguration; }
    void setSslConfiguration(const QSslConfiguration &config);
    // Because of bugs in Qt, we use this to store info needed for the SSL Button
    QSslCipher _sessionCipher;
    QByteArray _sessionTicket;
    QList<QSslCertificate> _peerCertificateChain;


    /** The certificates of the account */
    [[nodiscard]] QList<QSslCertificate> approvedCerts() const { return _approvedCerts; }
    void setApprovedCerts(const QList<QSslCertificate> certs);
    void addApprovedCerts(const QList<QSslCertificate> certs);

    // Usually when a user explicitly rejects a certificate we don't
    // ask again. After this call, a dialog will again be shown when
    // the next unknown certificate is encountered.
    void resetRejectedCertificates();

    // pluggable handler
    void setSslErrorHandler(AbstractSslErrorHandler *handler);

    // To be called by credentials only, for storing username and the like
    [[nodiscard]] QVariant credentialSetting(const QString &key) const;
    void setCredentialSetting(const QString &key, const QVariant &value);

    /** Assign a client certificate */
    void setCertificate(const QByteArray certificate = QByteArray(), const QString privateKey = QString());

    /** Access the server capabilities */
    [[nodiscard]] const Capabilities &capabilities() const;
    void setCapabilities(const QVariantMap &caps);
    [[nodiscard]] QByteArray capabilitiesEtag() const;
    void setCapabilitiesEtag(const QByteArray &etag);

    /** Access the server version
     *
     * For servers >= 10.0.0, this can be the empty string until capabilities
     * have been received.
     */
    [[nodiscard]] QString serverVersion() const;

    // check if the checksum validation of E2EE metadata is allowed to be skipped via config file, this will only work before client 3.9.0
    [[nodiscard]] bool shouldSkipE2eeMetadataChecksumValidation() const;
    void resetShouldSkipE2eeMetadataChecksumValidation();

    /** Server version for easy comparison.
     *
     * Example: serverVersionInt() >= makeServerVersion(11, 2, 3)
     *
     * Will be 0 if the version is not available yet.
     */
    [[nodiscard]] int serverVersionInt() const;

    [[nodiscard]] bool serverHasMountRootProperty() const;

    static constexpr int makeServerVersion(const int majorVersion, const int minorVersion, const int patchVersion) {
        return (majorVersion << 16) + (minorVersion << 8) + patchVersion;
    };

    void setServerVersion(const QString &version);

    /** Whether the server is too old.
     *
     * Not supporting server versions is a gradual process. There's a hard
     * compatibility limit (see ConnectionValidator) that forbids connecting
     * to extremely old servers. And there's a weak "untested, not
     * recommended, potentially dangerous" limit, that users might want
     * to go beyond.
     *
     * This function returns true if the server is beyond the weak limit.
     */
    [[nodiscard]] bool serverVersionUnsupported() const;

    [[nodiscard]] bool secureFileDropSupported() const;

    [[nodiscard]] bool isUsernamePrefillSupported() const;

    [[nodiscard]] bool isChecksumRecalculateRequestSupported() const;

    [[nodiscard]] int checksumRecalculateServerVersionMinSupportedMajor() const;

    [[nodiscard]] bool bulkUploadNeedsLegacyChecksumHeader() const;

    /** Whether the server can be asked for directory listings in pages (X-NC-Paginate headers).
     *
     * The server answers paginated PROPFIND requests since 31.0.0, but pages after the
     * first one lack properties such as the collection resource type before 31.0.11 and 32.0.2.
     */
    [[nodiscard]] bool serverSupportsPropfindPagination() const;

    /** True when the server connection is using HTTP2  */
    bool isHttp2Supported() { return _http2Supported; }
    void setHttp2Supported(bool value) { _http2Supported = value; }

    void clearCookieJar();
    void lendCookieJarTo(QNetworkAccessManager *guest);
    QString cookieJarPath();

    void resetNetworkAccessManager();
    [[nodiscard]] QNetworkAccessManager *networkAccessManager() const;
    [[nodiscard]] QSharedPointer<QNetworkAccessManager> sharedNetworkAccessManager() const;

    /// Called by network jobs on credential errors, emits invalidCredentials()
    void handleInvalidCredentials();

    ClientSideEncryption* e2e();

    /// Used in RemoteWipe
    void retrieveAppPassword();
    void writeAppPasswordOnce(const QString &appPassword);
    void deleteAppPassword(std::function<void(bool)> completion = {});

    void deleteAppToken();
    void markRemoteWipeCleanupComplete()
    {
        _remoteWipeCleanupComplete = true;
    }
    [[nodiscard]] bool remoteWipeCleanupComplete() const
    {
        return _remoteWipeCleanupComplete;
    }

    /// Direct Editing
    // Check for the directEditing capability
    void fetchDirectEditors(const QUrl &directEditingURL, const QString &directEditingETag);

    void setupUserStatusConnector();
    void trySetupPushNotifications();
    [[nodiscard]] PushNotifications *pushNotifications() const;
    void setPushNotificationsReconnectInterval(int interval);

    void trySetupClientStatusReporting();

    void reportClientStatus(const ClientStatusReportingStatus status) const;

    // An empty map means resolved; nullopt means the activity inventory is not ready.
    void setSyncConflictReport(std::optional<QVariantMap> report, std::optional<quint64> resolvedAt = std::nullopt)
    {
        _usesActivityConflictReports = true;
        _syncConflictReport = std::move(report);
        _serverErrorsResolvedAt = resolvedAt.value_or(_serverErrorsResolvedAt);
        if (_syncConflictReport) {
            Q_EMIT syncConflictInventoryReady();
        }
    }
    [[nodiscard]] bool usesActivityConflictReports() const
    {
        return _usesActivityConflictReports;
    }
    [[nodiscard]] const std::optional<QVariantMap> &syncConflictReport() const
    {
        return _syncConflictReport;
    }

    // Only server-error events older than this confirmed recovery may be cleared.
    [[nodiscard]] quint64 serverErrorsResolvedAt() const
    {
        return _serverErrorsResolvedAt;
    }

    [[nodiscard]] std::shared_ptr<UserStatusConnector> userStatusConnector() const;

    void setLockFileState(const QString &serverRelativePath,
                          const QString &remoteSyncPathWithTrailingSlash,
                          const QString &localSyncPath, const QString &etag,
                          SyncJournalDb * const journal,
                          const SyncFileItem::LockStatus lockStatus,
                          const SyncFileItem::LockOwnerType lockOwnerType);

    SyncFileItem::LockStatus fileLockStatus(SyncJournalDb * const journal,
                                            const QString &folderRelativePath) const;

    bool fileCanBeUnlocked(SyncJournalDb * const journal, const QString &folderRelativePath) const;

    void setTrustCertificates(bool trustCertificates);
    [[nodiscard]] bool trustCertificates() const;

    void setE2eEncryptionKeysGenerationAllowed(bool allowed);
    [[nodiscard]] bool e2eEncryptionKeysGenerationAllowed() const;

    [[nodiscard]] bool askUserForMnemonic() const;

    void updateServerSubcription();
    void updateDesktopEnterpriseChannel();
    void updateServerManagedSettings();

    // Network-related settings
    [[nodiscard]] QNetworkProxy::ProxyType proxyType() const;
    void setProxyType(QNetworkProxy::ProxyType proxyType);

    [[nodiscard]] QString proxyHostName() const;
    void setProxyHostName(const QString &host);

    [[nodiscard]] int proxyPort() const;
    void setProxyPort(int port);

    [[nodiscard]] bool proxyNeedsAuth() const;
    void setProxyNeedsAuth(bool needsAuth);

    [[nodiscard]] QString proxyUser() const;
    void setProxyUser(const QString &user);

    [[nodiscard]] QString proxyPassword() const;
    void setProxyPassword(const QString &password);

    void setProxySettings(const QNetworkProxy::ProxyType proxyType,
                          const QString &proxyHostName,
                          const int proxyPort,
                          const bool proxyNeedsAuth,
                          const QString &proxyUser,
                          const QString &proxyPassword);

    [[nodiscard]] bool proxySettingsAreManaged() const;

    void applyManagedProxySettings(const OCC::ManagedProxySettings &managedProxy);
    void applyProxyToNetworkAccessManager();
    [[nodiscard]] const OCC::ManagedProxySettings &managedProxySettings() const;

    [[nodiscard]] QNetworkProxy::ProxyType accountProxyType() const;
    [[nodiscard]] QString accountProxyHostName() const;
    [[nodiscard]] int accountProxyPort() const;

    [[nodiscard]] AccountNetworkTransferLimitSetting uploadLimitSetting() const;
    void setUploadLimitSetting(AccountNetworkTransferLimitSetting setting);

    [[nodiscard]] AccountNetworkTransferLimitSetting downloadLimitSetting() const;
    void setDownloadLimitSetting(AccountNetworkTransferLimitSetting setting);

    /** in kbyte/s */
    [[nodiscard]] unsigned int uploadLimit() const;
    void setUploadLimit(unsigned int kbytes);

    [[nodiscard]] unsigned int downloadLimit() const;
    void setDownloadLimit(unsigned int kbytes);

    [[nodiscard]] bool serverHasValidSubscription() const;
    void setServerHasValidSubscription(bool valid);

    [[nodiscard]] UpdateChannel enterpriseUpdateChannel() const;
    void setEnterpriseUpdateChannel(const UpdateChannel &channel);

    [[nodiscard]] ServerManagedSettings serverManagedSettings() const;

    [[nodiscard]] bool enforceUseHardwareTokenEncryption() const;

    [[nodiscard]] QString encryptionHardwareTokenDriverPath() const;

    [[nodiscard]] QByteArray encryptionCertificateFingerprint() const;
    void setEncryptionCertificateFingerprint(const QByteArray &fingerprint);

#ifdef BUILD_FILE_PROVIDER_MODULE
    [[nodiscard]] QString fileProviderDomainIdentifier() const;
    void setFileProviderDomainIdentifier(const QString &identifier);
    /// Keep the registered spelling for the extension's cached absolute URLs.
    [[nodiscard]] QUrl fileProviderServerUrl() const;
    [[nodiscard]] bool fileProviderDomainNeedsReset() const;

    /**
     * Runtime-only property for tracking the last fetched root folder ETag.
     * Used for detecting remote changes without persisting the value.
     * This is primarily used for File Provider domain signaling on macOS.
     */
    [[nodiscard]] QByteArray lastRootETag() const;
    void setLastRootETag(const QByteArray &etag);
#endif

    [[nodiscard]] bool serverHasIntegration() const;

    [[nodiscard]] QUuid uuid() const;

public Q_SLOTS:
    /// Used when forgetting credentials
    void clearQNAMCache();
    void slotHandleSslErrors(QNetworkReply *, QList<QSslError>);
    void setAskUserForMnemonic(const bool ask);

    void listRemoteFolder(QPromise<OCC::PlaceholderCreateInfo> *promise,
                          const QString &remoteSyncRootPath,
                          const QString &subPath,
                          OCC::SyncJournalDb *journalForFolder);

Q_SIGNALS:
    void syncConflictInventoryReady();

    /// Emitted whenever there's network activity
    void propagatorNetworkActivity();

    /// Triggered by handleInvalidCredentials()
    void invalidCredentials();

    void credentialsFetched(OCC::AbstractCredentials *credentials);
    void credentialsAsked(OCC::AbstractCredentials *credentials);

    /// Forwards from QNetworkAccessManager::proxyAuthenticationRequired().
    void proxyAuthenticationRequired(const QNetworkProxy &, QAuthenticator *);

    // e.g. when the approved SSL certificates changed
    void wantsAccountSaved(const OCC::AccountPtr &acc);

    void wantsFoldersSynced();

    void serverVersionChanged(const OCC::AccountPtr &account, const QString &newVersion, const QString &oldVersion);

    void accountChangedAvatar();
    void accountChangedDisplayName();
    void prettyNameChanged();
    void askUserForMnemonicChanged();
    void enforceUseHardwareTokenEncryptionChanged();
    void encryptionHardwareTokenDriverPathChanged();

    /// Used in RemoteWipe
    void appPasswordRetrieved(QString);

    void pushNotificationsReady(const OCC::AccountPtr &account);
    void pushNotificationsDisabled(const OCC::AccountPtr &account);

    void userStatusChanged();

    void serverUserStatusChanged();

    void capabilitiesChanged();

    void lockFileSuccess();
    void lockFileError(const QString&);

    void networkProxySettingChanged();
    void proxyTypeChanged();
    void proxyHostNameChanged();
    void proxyPortChanged();
    void proxyNeedsAuthChanged();
    void proxyUserChanged();
    void proxyPasswordChanged();
    void uploadLimitSettingChanged();
    void downloadLimitSettingChanged();
    void uploadLimitChanged();
    void downloadLimitChanged();
    void termsOfServiceNeedToBeChecked();

    void encryptionCertificateFingerprintChanged();
    void userCertificateNeedsMigrationChanged();

    void rootFolderQuotaChanged(const int64_t &usedBytes, const int64_t &availableBytes);

protected Q_SLOTS:
    void slotCredentialsFetched();
    void slotCredentialsAsked();
    void slotDirectEditingRecieved(const QJsonDocument &json);

private Q_SLOTS:
    void removeLockStatusChangeInprogress(const QString &serverRelativePath, const OCC::SyncFileItemEnums::LockStatus lockStatus);

private:
    std::optional<QVariantMap> _syncConflictReport;
    bool _usesActivityConflictReports = false;
    quint64 _serverErrorsResolvedAt = 0;
    Account(QObject *parent = nullptr);
    void setSharedThis(AccountPtr sharedThis);
    void updateServerColors();
    void updateProxyInUse();

    [[nodiscard]] static QString davPathBase();
    [[nodiscard]] QString davPathRootForUser(const QString &davUser) const;
    [[nodiscard]] QColor serverColor() const;

    bool _trustCertificates = false;

    bool _e2eEncryptionKeysGenerationAllowed = false;
    bool _e2eAskUserForMnemonic = false;

    QWeakPointer<Account> _sharedThis;
    QString _id;
    QString _davUser;
    QString _davDisplayName;
    QString _displayName;
    QTimer _pushNotificationsReconnectTimer;
#ifndef TOKEN_AUTH_ONLY
    QImage _avatarImg;
#endif
    QMap<QString, QVariant> _settingsMap;
    QUrl _url;
    QUrl _publicShareLinkUrl;
    bool _isPublicLink = false;

    /** If url to use for any user-visible urls.
     *
     * If the server configures overwritehost this can be different from
     * the connection url in _url. We retrieve the visible host through
     * the ocs/v1.php/config endpoint in ConnectionValidator.
     */
    QUrl _userVisibleUrl;

    QList<QSslCertificate> _approvedCerts;
    QSslConfiguration _sslConfiguration;
    Capabilities _capabilities;
    QByteArray _capabilitiesEtag;
    QString _serverVersion;
    QColor _serverColor;
    QColor _serverTextColor = QColorConstants::White;
    bool _skipE2eeMetadataChecksumValidation = false;
    QScopedPointer<AbstractSslErrorHandler> _sslErrorHandler;
    QSharedPointer<QNetworkAccessManager> _networkAccessManager;
    QScopedPointer<AbstractCredentials> _credentials;
    bool _http2Supported = false;

    /// Certificates that were explicitly rejected by the user
    QList<QSslCertificate> _rejectedCertificates;

    static QString _configFileName;

    ClientSideEncryption _e2e;

    /// Used in RemoteWipe
    bool _wroteAppPassword = false;

    friend class AccountManager;

    // Direct Editing
    QString _lastDirectEditingETag;

    PushNotifications *_pushNotifications = nullptr;

    std::unique_ptr<ClientStatusReporting> _clientStatusReporting;

    std::shared_ptr<UserStatusConnector> _userStatusConnector;

    QHash<QString, QVector<SyncFileItem::LockStatus>> _lockStatusChangeInprogress;

    // The proxy used for requests: the account values with managed ones applied.
    QNetworkProxy::ProxyType _proxyType = QNetworkProxy::NoProxy;
    QString _proxyHostName;
    int _proxyPort = 0;
    bool _proxyNeedsAuth = false;
    QString _proxyUser;
    QString _proxyPassword;
    QNetworkProxy::ProxyType _accountProxyType = QNetworkProxy::NoProxy;
    QString _accountProxyHostName;
    int _accountProxyPort = 0;
    OCC::ManagedProxySettings _managedProxy;
    AccountNetworkTransferLimitSetting _uploadLimitSetting = AccountNetworkTransferLimitSetting::NoLimit;
    AccountNetworkTransferLimitSetting _downloadLimitSetting = AccountNetworkTransferLimitSetting::NoLimit;
    unsigned int _uploadLimit = 0;
    unsigned int _downloadLimit = 0;
    bool _serverHasValidSubscription = false;
    UpdateChannel _enterpriseUpdateChannel = UpdateChannel::Invalid;
    ServerManagedSettings _serverManagedSettings;
    QByteArray _encryptionCertificateFingerprint;

#ifdef BUILD_FILE_PROVIDER_MODULE
    QString _fileProviderDomainIdentifier;
    QUrl _fileProviderServerUrl;
    QString _fileProviderDavUser;
    QByteArray _lastRootETag; // Runtime-only, not persisted
#endif

    void updateServerHasIntegration();
    bool _serverHasIntegration;
    QUuid _uuid;

    bool _remoteWipeCleanupComplete = false;
};
}

Q_DECLARE_METATYPE(OCC::AccountPtr)
Q_DECLARE_METATYPE(OCC::Account *)

#endif //SERVERCONNECTION_H
