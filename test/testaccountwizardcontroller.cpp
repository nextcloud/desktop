/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountmanager.h"
#include "config.h"
#include "configfile.h"
#include "folder.h"
#include "gui/localnetworkpermission.h"
#include "gui/selectivesyncdialog.h"
#include "gui/wizard/accountwizardcontroller.h"
#include "managedsettingstestutils.h"
#include "syncenginetestutils.h"
#include "theme.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "gui/macOS/fileprovider.h"
#endif

#include <QApplication>
#include <QDesktopServices>
#include <QDialog>
#include <QDialogButtonBox>
#include <QDir>
#include <QFile>
#include <QJsonDocument>
#include <QNetworkReply>
#include <QPointer>
#include <QPushButton>
#include <QScopeGuard>
#include <QSettings>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QTreeWidget>

#include <openssl/pem.h>
#include <openssl/pkcs12.h>

#include <memory>
#include <utility>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace OCC {

class AccountWizardControllerTestAccess
{
public:
    static void setLocalNetworkPermissionDenied(AccountWizardController &controller, bool denied)
    {
        controller._localNetworkPermissionCheck = [denied](const QUrl &, QObject *, std::function<void(bool)> callback) {
            callback(denied);
        };
    }

    static void setAccountUrl(AccountWizardController &controller, const QUrl &url)
    {
        controller._account = Account::create();
        controller._account->setUrl(url);
    }

    static void setSyncMode(AccountWizardController &controller, AccountWizardController::SyncMode mode)
    {
        controller._syncMode = mode;
    }

    static void chooseSyncModeAfterCapabilities(AccountWizardController &controller)
    {
        controller.chooseSyncModeAfterCapabilities();
    }

    static void startAuthenticatedSetup(AccountWizardController &controller, FakeQNAM *network)
    {
        setAccountUrl(controller, QUrl(u"https://cloud.example/owncloud"_s));
        controller._account->setCredentials(new FakeCredentials(network));
        controller.setCurrentStep(AccountWizardController::BasicAuthStep);
        controller.completeAuthentication();
    }

    static void setLocalSyncFolderPicker(AccountWizardController &controller, AccountWizardController::LocalSyncFolderPicker picker)
    {
        controller._localSyncFolderPicker = std::move(picker);
    }

    static FolderDefinition syncFolderDefinition(const AccountWizardController &controller)
    {
        return controller.syncFolderDefinition();
    }

    static void openInitialLocalSyncFolderDialog(AccountWizardController &controller)
    {
        controller.openLocalSyncFolderDialog(true);
    }

    static void setLocalSyncFolderOverride(AccountWizardController &controller, bool localSyncFolderOverride)
    {
        controller._localSyncFolderOverride = localSyncFolderOverride;
    }

    static bool localSyncFolderOverride(const AccountWizardController &controller)
    {
        return controller._localSyncFolderOverride;
    }

    static void setCurrentStep(AccountWizardController &controller, AccountWizardController::Step step)
    {
        controller.setCurrentStep(step);
    }

    static void initialiseLocalSyncFolder(AccountWizardController &controller)
    {
        controller.initialiseLocalSyncFolder();
    }

    static void loadClientCertificateFile(AccountWizardController &controller, const QString &path)
    {
        controller.loadClientCertificateFile(QUrl::fromLocalFile(path));
    }

    static void setClientCertificatePicker(AccountWizardController &controller, AccountWizardController::ClientCertificatePicker picker)
    {
        controller._clientCertificatePicker = std::move(picker);
    }
};

}

namespace {

// Qt cannot write PKCS#12, so build one from the e2e test certificate and key.
bool writeTestPkcs12(const QString &path, const char *password)
{
    QFile certFile(u"e2etestsfakecert.pem"_s);
    QFile keyFile(u"e2etestsfakecertprivatekey.pem"_s);
    if (!certFile.open(QFile::ReadOnly) || !keyFile.open(QFile::ReadOnly)) {
        return false;
    }
    const auto certPem = certFile.readAll();
    const auto keyPem = keyFile.readAll();
    const std::unique_ptr<BIO, decltype(&BIO_free)> certBio(BIO_new_mem_buf(certPem.constData(), static_cast<int>(certPem.size())), BIO_free);
    const std::unique_ptr<BIO, decltype(&BIO_free)> keyBio(BIO_new_mem_buf(keyPem.constData(), static_cast<int>(keyPem.size())), BIO_free);
    const std::unique_ptr<X509, decltype(&X509_free)> cert(PEM_read_bio_X509(certBio.get(), nullptr, nullptr, nullptr), X509_free);
    const std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> key(PEM_read_bio_PrivateKey(keyBio.get(), nullptr, nullptr, nullptr), EVP_PKEY_free);
    const std::unique_ptr<PKCS12, decltype(&PKCS12_free)> pkcs12(
        PKCS12_create(password, "test", key.get(), cert.get(), nullptr, NID_aes_256_cbc, NID_aes_256_cbc, 0, 0, 0), PKCS12_free);
    unsigned char *der = nullptr;
    const auto length = pkcs12 ? i2d_PKCS12(pkcs12.get(), &der) : 0;
    const QByteArray data(reinterpret_cast<const char *>(der), qMax(length, 0));
    OPENSSL_free(der);

    QFile file(path);
    return !data.isEmpty() && file.open(QFile::WriteOnly) && file.write(data) == data.size();
}

}

class TestAccountWizardController : public QObject
{
    Q_OBJECT

Q_SIGNALS:
    void signupUrlRequested(const QUrl &url);

private:
    [[nodiscard]] static auto restoreOverrideState()
    {
        ConfigFile().clearOverrideServerUrl();
        ConfigFile().clearOverrideLocalDir();
        auto theme = Theme::instance();
        const auto previousOverrideServerUrl = theme->overrideServerUrl();
        const auto previousForceOverrideServerUrl = theme->forceOverrideServerUrl();
        const auto previousStartLoginFlowAutomatically = theme->startLoginFlowAutomatically();
        theme->setOverrideServerUrl({});
        // Builds enable APPLICATION_SERVER_URL_ENFORCE by default.
        theme->setForceOverrideServerUrl(true);
        theme->setStartLoginFlowAutomatically(false);
        return qScopeGuard([theme, previousOverrideServerUrl, previousForceOverrideServerUrl, previousStartLoginFlowAutomatically] {
            ConfigFile().clearOverrideServerUrl();
            ConfigFile().clearOverrideLocalDir();
            theme->setOverrideServerUrl(previousOverrideServerUrl);
            theme->setForceOverrideServerUrl(previousForceOverrideServerUrl);
            theme->setStartLoginFlowAutomatically(previousStartLoginFlowAutomatically);
        });
    }

    enum class SetupPolicy {
        VirtualFiles,
        LockedFolder,
        LockedFolderWithVirtualFiles,
    };

    QTemporaryDir _setupConfig;
    QPointer<FakeJsonReply> _capabilitiesReply;
    QStringList _folderChecks;

    [[nodiscard]] auto configureSetup(const QString &folder, SetupPolicy policy)
    {
        const auto previousConfigPath = ConfigFile().configPath();
        const auto previousVfsEnabled = Theme::instance()->isVfsEnabled();
        const auto previousHome = qgetenv("HOME");
        const auto previousWorkingDirectory = QDir::currentPath();
        auto restoreEnvironment = qScopeGuard([previousConfigPath, previousVfsEnabled, previousHome, previousWorkingDirectory] {
            Theme::instance()->setVfsEnabled(previousVfsEnabled);
            ConfigFile::setConfDir(previousConfigPath);
            QDir::setCurrent(previousWorkingDirectory);
            if (previousHome.isNull()) {
                qunsetenv("HOME");
            } else {
                qputenv("HOME", previousHome);
            }
        });
        // The wizard creates desktop shortcuts in the working directory on Windows and GTK bookmarks under HOME on Linux.
        QDir::setCurrent(_setupConfig.path());
        qputenv("HOME", _setupConfig.path().toLocal8Bit());
        ConfigFile::setConfDir(_setupConfig.path());
        QSettings(ConfigFile().configFile(), QSettings::IniFormat).setValue(u"showExperimentalOptions"_s, true);
        auto restoreConfiguration = restoreOverrideState();
        const auto locked = policy != SetupPolicy::VirtualFiles;
        Theme::instance()->setForceOverrideServerUrl(locked);
        ConfigFile::setDeviceSourcesFactory([folder, policy, locked] {
            auto values = QVariantMap{{u"virtualFilesMode"_s, Vfs::modeToString(policy == SetupPolicy::LockedFolder ? Vfs::Off : bestAvailableVfsMode())}};
            std::vector<std::unique_ptr<SettingSource>> sources;
            if (locked) {
                values.insert(u"overrideServerUrl"_s, u"https://cloud.example/owncloud"_s);
                values.insert(u"overrideLocalDir"_s, folder);
            } else {
                sources.push_back(std::make_unique<MapSource>(SettingSourceType::PlatformDefault,
                                                              EnforcementState::NotEnforced,
                                                              20,
                                                              QVariantMap{{u"overrideLocalDir"_s, folder}}));
            }
            sources.push_back(std::make_unique<MapSource>(SettingSourceType::PlatformPolicy, EnforcementState::Enforced, 200, values));
            return sources;
        });
        return std::pair{std::move(restoreEnvironment), std::move(restoreConfiguration)};
    }

    FakeQNAM *startSetup(AccountWizardController &controller, bool failFolderCheck)
    {
        _capabilitiesReply.clear();
        _folderChecks.clear();
        auto *network = new FakeQNAM({});
        network->setOverride([this, network, failFolderCheck](auto operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (operation == QNetworkAccessManager::GetOperation && request.url().path() == u"/owncloud/ocs/v1.php/cloud/capabilities"_s) {
                const auto json = QJsonDocument::fromJson(R"({"ocs":{"meta":{"statuscode":100},"data":{"capabilities":{}}}})"_ba);
                _capabilitiesReply = new FakeJsonReply(operation, request, network, 200, json);
                return _capabilitiesReply;
            }
            if (operation == QNetworkAccessManager::HeadOperation) {
                _folderChecks.append(request.url().path());
                if (failFolderCheck) {
                    auto *reply = new FakeErrorReply(operation, request, network, 500);
                    reply->setRawHeader("OC-ErrorString"_ba, "Folder check failed"_ba);
                    return reply;
                }
                // FakeHangingReply simulates an immediate timeout when a transfer timeout is set.
                auto pendingRequest = request;
                pendingRequest.setTransferTimeout(0);
                return new FakeHangingReply(operation, pendingRequest, network);
            }
            return nullptr;
        });
        AccountWizardControllerTestAccess::startAuthenticatedSetup(controller, network);
        return network;
    }

    static void setManagedOverrideServerUrl(SettingSourceType type, EnforcementState enforcement, int priority)
    {
        ConfigFile::setDeviceSourcesFactory([type, enforcement, priority] {
            std::vector<std::unique_ptr<SettingSource>> sources;
            sources.push_back(std::make_unique<MapSource>(type, enforcement, priority, QVariantMap{{u"overrideServerUrl"_s, u"https://cloud.example"_s}}));
            return sources;
        });
    }

    static void setSelectiveSyncPolicy(bool defaultNothing)
    {
        ConfigFile::setDeviceSourcesFactory([defaultNothing] {
            std::vector<std::unique_ptr<SettingSource>> sources;
            sources.push_back(
                std::make_unique<MapSource>(SettingSourceType::PlatformPolicy,
                                            EnforcementState::Enforced,
                                            200,
                                            QVariantMap{{u"wizardSelectiveSyncDefaultNothing"_s, defaultNothing}, {u"virtualFilesMode"_s, u"off"_s}}));
            return sources;
        });
    }

    // Logs in to a server with the folders A, B, C and S, and cancels the native folder panel.
    FakeQNAM *startSelectiveSyncSetup(AccountWizardController &controller)
    {
        AccountWizardControllerTestAccess::setLocalSyncFolderPicker(controller, [](const QString &, const QString &, const auto &completion) {
            completion({}, {});
        });
        auto *network = startSetup(controller, false);
        network->currentRemoteState() = FileInfo::A12_B12_C12_S12();
        return network;
    }

    [[nodiscard]] static SelectiveSyncDialog *selectiveSyncDialog()
    {
        return qobject_cast<SelectiveSyncDialog *>(QApplication::activeModalWidget());
    }

    // The server root in "Choose what to sync" once the folders A, B, C and S are listed below it.
    [[nodiscard]] static QTreeWidgetItem *listedServerRoot(const SelectiveSyncDialog *dialog)
    {
        const auto tree = dialog->findChild<QTreeWidget *>();
        const auto isListed = [tree] {
            return tree && tree->topLevelItemCount() == 1 && tree->topLevelItem(0)->childCount() == 4;
        };
        return QTest::qWaitFor(isListed) ? tree->topLevelItem(0) : nullptr;
    }

    // "Choose what to sync" starts from the exclusions that the wizard writes to the new sync folder.
    static void verifyExclusions(AccountWizardController &controller, const QStringList &exclusions)
    {
        controller.openSelectiveSync();
        const QPointer<SelectiveSyncDialog> dialog = selectiveSyncDialog();
        QVERIFY(dialog);
        QCOMPARE(dialog->oldBlackList(), exclusions);
        dialog->reject();
        QTRY_VERIFY(!dialog);
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_setupConfig.isValid());
    }

    // Keeps tests off the device policy of the machine running them.
    void init()
    {
        ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<SettingSource>>{};
        });
    }

    void cleanup()
    {
        ConfigFile::setDeviceSourcesFactory({});
        // Closes a dialog that a failed check left open.
        delete selectiveSyncDialog();
    }

    void selectiveSyncConfirmationWaitsForFolderListing_data()
    {
        QTest::addColumn<bool>("hasFolders");
        QTest::addColumn<bool>("listingFails");

        QTest::newRow("populated") << true << false;
        QTest::newRow("empty") << false << false;
        QTest::newRow("failed") << true << true;
    }

    void selectiveSyncConfirmationWaitsForFolderListing()
    {
        QFETCH(bool, hasFolders);
        QFETCH(bool, listingFails);

        FileInfo root;
        if (hasFolders) {
            root.createDir(u"Excluded"_s);
            root.createDir(u"Included"_s);
        }
        int responseStatus = 0;
        auto *qnam = new FakeQNAM(root);
        if (listingFails) {
            qnam->errorPaths().insert(QString(), 500);
        }
        auto account = Account::create();
        account->setUrl(QUrl(u"http://admin:admin@localhost/owncloud"_s));
        account->setCredentials(new FakeCredentials{qnam});

        const auto oldBlacklist = hasFolders ? QStringList{u"Excluded/"_s} : QStringList{};
        SelectiveSyncDialog dialog(account, QString(), oldBlacklist);
        connect(qnam, &QNetworkAccessManager::finished, &dialog, [&responseStatus](QNetworkReply *reply) {
            responseStatus = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        });
        auto *buttonBox = dialog.findChild<QDialogButtonBox *>();
        QVERIFY(buttonBox);
        auto *okButton = buttonBox->button(QDialogButtonBox::Ok);
        QVERIFY(okButton);
        QVERIFY(!okButton->isEnabled());
        QSignalSpy accepted(&dialog, &QDialog::accepted);
        dialog.accept();
        QCOMPARE(accepted.size(), 0);

        QTRY_COMPARE(responseStatus, listingFails ? 500 : 207);
        if (listingFails) {
            QVERIFY(!okButton->isEnabled());
            dialog.accept();
            QCOMPARE(accepted.size(), 0);
            return;
        }

        QTRY_VERIFY(okButton->isEnabled());
        QCOMPARE(dialog.createBlackList(), oldBlacklist);
        okButton->click();
        QCOMPARE(accepted.size(), 1);
    }

    void choosingLocalSyncFolderKeepsItsBookmarkForTheSyncFolder()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto bookmarkData = "bookmark"_ba;

        AccountWizardController controller;
        AccountWizardControllerTestAccess::setLocalSyncFolderPicker(controller, [&](const QString &, const QString &, const auto &completion) {
            completion(dir.path(), bookmarkData);
        });
        controller.chooseLocalSyncFolder();

        QCOMPARE(controller.localSyncFolder(), QDir::fromNativeSeparators(dir.path()));
        const auto definition = AccountWizardControllerTestAccess::syncFolderDefinition(controller);
        QCOMPARE(definition.localPath, FolderDefinition::prepareLocalPath(dir.path()));
        QCOMPARE(definition.securityScopedBookmarkData, bookmarkData);
    }

    void cancellingLocalSyncFolderPickerKeepsTheChosenFolder()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto bookmarkData = "bookmark"_ba;
        auto cancel = false;

        AccountWizardController controller;
        AccountWizardControllerTestAccess::setLocalSyncFolderPicker(controller, [&](const QString &, const QString &, const auto &completion) {
            completion(cancel ? QString{} : dir.path(), cancel ? QByteArray{} : bookmarkData);
        });
        controller.chooseLocalSyncFolder();
        cancel = true;
        controller.chooseLocalSyncFolder();

        QCOMPARE(controller.localSyncFolder(), QDir::fromNativeSeparators(dir.path()));
        QCOMPARE(AccountWizardControllerTestAccess::syncFolderDefinition(controller).securityScopedBookmarkData, bookmarkData);
    }

    void choosingLocalSyncFolderWithoutBookmarkDropsThePreviousBookmark()
    {
        QTemporaryDir firstDir;
        QTemporaryDir secondDir;
        QVERIFY(firstDir.isValid());
        QVERIFY(secondDir.isValid());
        auto chosenDir = firstDir.path();
        auto chosenBookmarkData = "bookmark"_ba;

        AccountWizardController controller;
        AccountWizardControllerTestAccess::setLocalSyncFolderPicker(controller, [&](const QString &, const QString &, const auto &completion) {
            completion(chosenDir, chosenBookmarkData);
        });
        controller.chooseLocalSyncFolder();
        chosenDir = secondDir.path();
        chosenBookmarkData.clear();
        controller.chooseLocalSyncFolder();

        QCOMPARE(controller.localSyncFolder(), QDir::fromNativeSeparators(secondDir.path()));
        QVERIFY(AccountWizardControllerTestAccess::syncFolderDefinition(controller).securityScopedBookmarkData.isEmpty());
    }

    void closingReportsAcceptedOnlyAfterSetupCompleted()
    {
        AccountWizardController controller;
        QCOMPARE(controller.resultOnClose(), static_cast<int>(QDialog::Rejected));

        AccountWizardControllerTestAccess::setCurrentStep(controller, AccountWizardController::SyncOptionsStep);
        QCOMPARE(controller.resultOnClose(), static_cast<int>(QDialog::Rejected));

        AccountWizardControllerTestAccess::setCurrentStep(controller, AccountWizardController::CompletedStep);
        QCOMPARE(controller.resultOnClose(), static_cast<int>(QDialog::Accepted));
    }

    void localSyncFolderPickerOpensOnceWhilePending()
    {
        auto pickerCalls = 0;
        std::function<void(const QString &, const QByteArray &)> pendingCompletion;

        AccountWizardController controller;
        AccountWizardControllerTestAccess::setLocalSyncFolderPicker(controller, [&](const QString &, const QString &, const auto &completion) {
            ++pickerCalls;
            pendingCompletion = completion;
        });
        controller.chooseLocalSyncFolder();
        controller.chooseLocalSyncFolder();
        QCOMPARE(pickerCalls, 1);

        pendingCompletion({}, {});
        controller.chooseLocalSyncFolder();
        QCOMPARE(pickerCalls, 2);
    }

    void localSyncFolderPickerCompletionAfterControllerIsGoneIsIgnored()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        std::function<void(const QString &, const QByteArray &)> pendingCompletion;

        {
            AccountWizardController controller;
            AccountWizardControllerTestAccess::setLocalSyncFolderPicker(controller, [&](const QString &, const QString &, const auto &completion) {
                pendingCompletion = completion;
            });
            controller.chooseLocalSyncFolder();
        }

        QVERIFY(pendingCompletion);
        pendingCompletion(dir.path(), "bookmark"_ba);
    }

    void initialLocalSyncFolderSelectionKeepsTheOverride()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());

        AccountWizardController controller;
        AccountWizardControllerTestAccess::setLocalSyncFolderPicker(controller, [&](const QString &, const QString &, const auto &completion) {
            completion(dir.path(), {});
        });
        AccountWizardControllerTestAccess::setLocalSyncFolderOverride(controller, true);
        AccountWizardControllerTestAccess::openInitialLocalSyncFolderDialog(controller);
        QVERIFY(AccountWizardControllerTestAccess::localSyncFolderOverride(controller));

        controller.chooseLocalSyncFolder();
        QVERIFY(!AccountWizardControllerTestAccess::localSyncFolderOverride(controller));
    }

    void switchesAwayFromVirtualFilesWhenEnforcedOff()
    {
        ConfigFile::setDeviceSourcesFactory([] {
            std::vector<std::unique_ptr<SettingSource>> sources;
            sources.push_back(std::make_unique<MapSource>(SettingSourceType::PlatformPolicy,
                                                          EnforcementState::Enforced,
                                                          200,
                                                          QVariantMap{{QStringLiteral("virtualFilesMode"), QStringLiteral("off")}}));
            return sources;
        });

        AccountWizardController controller;
        AccountWizardControllerTestAccess::setAccountUrl(controller, QUrl(QStringLiteral("https://cloud.example")));
        AccountWizardControllerTestAccess::setSyncMode(controller, AccountWizardController::VirtualFiles);
        QCOMPARE(controller.syncMode(), AccountWizardController::VirtualFiles);

        AccountWizardControllerTestAccess::chooseSyncModeAfterCapabilities(controller);

        QVERIFY(controller.syncMode() != AccountWizardController::VirtualFiles);
        QVERIFY(controller.needsSyncOptions());
        QVERIFY(controller.localSyncFolderRequired());
    }

    void skipsSyncOptionsWhenVirtualFilesAreEnforced()
    {
#ifdef Q_OS_MACOS
        QSKIP("Finishing a local sync folder would add it to the real Finder sidebar.");
#endif
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto restoreConfiguration = configureSetup(dir.path(), SetupPolicy::VirtualFiles);
        AccountWizardController controller;
        if (!controller.canUseVirtualFiles() || !controller.localSyncFolderRequired()) {
            QSKIP("This build cannot use virtual files in a local sync folder.");
        }
        QVERIFY(!controller.canUseClassicSync());
        QVERIFY(controller.serverUrlEditable());
        QSignalSpy added(AccountManager::instance(), &AccountManager::accountAdded);
        QSignalSpy finished(&controller, &AccountWizardController::finished);
        auto steps = QList<AccountWizardController::Step>{};
        connect(&controller, &AccountWizardController::currentStepChanged, &controller, [&] {
            steps.append(controller.currentStep());
        });

        startSetup(controller, false);
        QTRY_COMPARE(_folderChecks, QStringList{sRootUrl2.path()});
        QCOMPARE(controller.syncMode(), AccountWizardController::VirtualFiles);
        QVERIFY(!steps.contains(AccountWizardController::SyncOptionsStep));
        QVERIFY(controller.busy());
        QVERIFY(finished.isEmpty());
        QVERIFY(added.isEmpty());
    }

    void defaultFolderBecomesInvalid_data()
    {
        QTest::addColumn<bool>("enforceVirtualFiles");
        QTest::newRow("invalid before virtual files selection") << true;
        QTest::newRow("locked folder invalid before queued finish") << false;
    }

    void defaultFolderBecomesInvalid()
    {
        QFETCH(bool, enforceVirtualFiles);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto path = dir.filePath(u"sync"_s);
        QVERIFY(QDir().mkdir(path));
        const auto restoreConfiguration = configureSetup(path, enforceVirtualFiles ? SetupPolicy::LockedFolderWithVirtualFiles : SetupPolicy::LockedFolder);
        AccountWizardController controller;
        if (enforceVirtualFiles && (!controller.canUseVirtualFiles() || !controller.localSyncFolderRequired())) {
            QSKIP("This build cannot use virtual files in a local sync folder.");
        }
        startSetup(controller, false);
        QCOMPARE(controller.localSyncFolder(), path);
        QVERIFY(controller.canFinish());
        QVERIFY(_capabilitiesReply);
        if (!enforceVirtualFiles) {
            _capabilitiesReply->slotSetFinished();
        }
        QVERIFY(QDir().rmdir(path));
        auto file = QFile(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.close();

        if (enforceVirtualFiles) {
            _capabilitiesReply->slotSetFinished();
        }
        QCoreApplication::sendPostedEvents(&controller, QEvent::MetaCall);
        QCOMPARE(controller.currentStep(), enforceVirtualFiles ? AccountWizardController::SyncOptionsStep : AccountWizardController::BasicAuthStep);
        QVERIFY(!controller.localSyncFolderError().isEmpty());
        QVERIFY(!controller.canFinish());
        QVERIFY(!controller.busy());
        QVERIFY(_folderChecks.isEmpty());
    }

    void remoteFolderCheckFails_data()
    {
        QTest::addColumn<bool>("enforceVirtualFiles");
        QTest::newRow("locked folder") << false;
        QTest::newRow("virtual files only") << true;
    }

    void remoteFolderCheckFails()
    {
#ifdef Q_OS_MACOS
        QSKIP("Finishing a local sync folder would add it to the real Finder sidebar.");
#endif
        QFETCH(bool, enforceVirtualFiles);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto restoreConfiguration = configureSetup(dir.path(), enforceVirtualFiles ? SetupPolicy::VirtualFiles : SetupPolicy::LockedFolder);
        AccountWizardController controller;
        if (enforceVirtualFiles && (!controller.canUseVirtualFiles() || !controller.localSyncFolderRequired())) {
            QSKIP("This build cannot use virtual files in a local sync folder.");
        }
        QSignalSpy finished(&controller, &AccountWizardController::finished);
        startSetup(controller, true);

        QTRY_VERIFY(controller.errorText().contains(u"Folder check failed"_s));
        QCOMPARE(_folderChecks, QStringList{sRootUrl2.path()});
        QCOMPARE(controller.currentStep(), enforceVirtualFiles ? AccountWizardController::SyncOptionsStep : AccountWizardController::BasicAuthStep);
        QCOMPARE(controller.localSyncFolder(), dir.path());
        QVERIFY(!controller.busy());
        QVERIFY(finished.isEmpty());
    }

    void interruptsAutomaticSetup_data()
    {
        QTest::addColumn<bool>("cancel");
        QTest::addColumn<bool>("finishQueued");
        QTest::addColumn<bool>("enforceVirtualFiles");
        QTest::newRow("back before capabilities") << false << false << false;
        QTest::newRow("back after capabilities") << false << true << false;
        QTest::newRow("cancel before capabilities") << true << false << false;
        QTest::newRow("cancel after capabilities") << true << true << false;
        QTest::newRow("back before virtual files finish") << false << true << true;
        QTest::newRow("cancel before virtual files finish") << true << true << true;
    }

    void interruptsAutomaticSetup()
    {
        QFETCH(bool, cancel);
        QFETCH(bool, finishQueued);
        QFETCH(bool, enforceVirtualFiles);
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto restoreConfiguration = configureSetup(dir.path(), enforceVirtualFiles ? SetupPolicy::VirtualFiles : SetupPolicy::LockedFolder);
        AccountWizardController controller;
        if (enforceVirtualFiles && (!controller.canUseVirtualFiles() || !controller.localSyncFolderRequired())) {
            QSKIP("This build cannot use virtual files in a local sync folder.");
        }
        QSignalSpy finished(&controller, &AccountWizardController::finished);
        QSignalSpy added(AccountManager::instance(), &AccountManager::accountAdded);
        startSetup(controller, true);
        QVERIFY(_capabilitiesReply);
        QVERIFY(controller.canFinish());
        if (finishQueued) {
            _capabilitiesReply->slotSetFinished();
            QVERIFY(controller.needsSyncOptions());
            QCOMPARE(controller.currentStep(), AccountWizardController::BasicAuthStep);
        }

        if (cancel) {
            controller.cancel();
        } else {
            controller.goBack();
        }
        if (!finishQueued) {
            if (_capabilitiesReply) {
                _capabilitiesReply->slotSetFinished();
            }
            QVERIFY(!controller.needsSyncOptions());
        }
        QCoreApplication::sendPostedEvents(&controller, QEvent::MetaCall);

        QVERIFY(_folderChecks.isEmpty());
        QVERIFY(!controller.busy());
        QVERIFY(added.isEmpty());
        if (cancel) {
            QCOMPARE(finished.size(), 1);
            QCOMPARE(finished.first().first().toInt(), QDialog::Rejected);
        } else {
            QCOMPARE(controller.currentStep(), AccountWizardController::ServerStep);
            QVERIFY(finished.isEmpty());
        }
    }

    void defaultSelectiveSyncSelection_data()
    {
        QTest::addColumn<bool>("defaultNothing");
        QTest::addColumn<bool>("acceptSelection");
        QTest::addColumn<bool>("selectEverything");
        QTest::addColumn<bool>("listingFails");

        QTest::newRow("cancel-default-nothing") << true << false << false << false;
        QTest::newRow("accept-default-nothing") << true << true << false << false;
        QTest::newRow("select-everything") << true << true << true << false;
        QTest::newRow("default-everything") << false << true << false << false;
        QTest::newRow("cancel-after-listing-error") << true << false << false << true;
    }

    void defaultSelectiveSyncSelection()
    {
        QFETCH(bool, defaultNothing);
        QFETCH(bool, acceptSelection);
        QFETCH(bool, selectEverything);
        QFETCH(bool, listingFails);
        const auto restoreConfiguration = restoreOverrideState();
        setSelectiveSyncPolicy(defaultNothing);
        auto listingFailed = false;
        AccountWizardController controller;
        auto *network = startSelectiveSyncSetup(controller);
        if (listingFails) {
            network->errorPaths().insert({}, 503);
            connect(network, &QNetworkAccessManager::finished, &controller, [&listingFailed](QNetworkReply *reply) {
                listingFailed = listingFailed || reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt() == 503;
            });
        }
        QTRY_COMPARE(controller.currentStep(), AccountWizardController::SyncOptionsStep);
        if (!defaultNothing) {
            QVERIFY(!selectiveSyncDialog());
            controller.openSelectiveSync();
        }
        QTRY_VERIFY(selectiveSyncDialog());
        const QPointer<SelectiveSyncDialog> dialog = selectiveSyncDialog();
        QCOMPARE(controller.syncMode(), AccountWizardController::SelectiveSync);

        const auto excludedFolders = QStringList{u"A/"_s, u"B/"_s, u"C/"_s, u"S/"_s};
        if (listingFails) {
            QTRY_VERIFY(listingFailed);
        } else {
            const auto serverRoot = listedServerRoot(dialog);
            QVERIFY(serverRoot);
            QCOMPARE(dialog->createBlackList(), defaultNothing ? excludedFolders : QStringList{});
            if (selectEverything) {
                serverRoot->setCheckState(0, Qt::Checked);
            }
        }
        if (acceptSelection) {
            dialog->accept();
        } else {
            dialog->reject();
        }
        QTRY_VERIFY(!dialog);

        const auto keepsExclusions = defaultNothing && acceptSelection && !selectEverything;
        QCOMPARE(controller.syncMode(), keepsExclusions ? AccountWizardController::SelectiveSync : AccountWizardController::SyncEverything);
        verifyExclusions(controller, keepsExclusions ? excludedFolders : QStringList{});
    }

    void switchingToSyncEverythingDropsExclusions()
    {
        const auto restoreConfiguration = restoreOverrideState();
        setSelectiveSyncPolicy(false);
        AccountWizardController controller;
        startSelectiveSyncSetup(controller);
        QTRY_COMPARE(controller.currentStep(), AccountWizardController::SyncOptionsStep);
        controller.openSelectiveSync();
        const QPointer<SelectiveSyncDialog> dialog = selectiveSyncDialog();
        QVERIFY(dialog);
        const auto serverRoot = listedServerRoot(dialog);
        QVERIFY(serverRoot);
        serverRoot->child(0)->setCheckState(0, Qt::Unchecked);
        dialog->accept();
        QTRY_VERIFY(!dialog);
        QCOMPARE(controller.syncMode(), AccountWizardController::SelectiveSync);

        controller.setSyncMode(AccountWizardController::SyncEverything);

        verifyExclusions(controller, {});
    }

    void cancellingDefaultSelectionAfterLoggingInAgainKeepsTheSelection()
    {
        const auto restoreConfiguration = restoreOverrideState();
        setSelectiveSyncPolicy(true);
        AccountWizardController controller;
        startSelectiveSyncSetup(controller);
        QTRY_VERIFY(selectiveSyncDialog());
        const QPointer<SelectiveSyncDialog> dialog = selectiveSyncDialog();
        const auto serverRoot = listedServerRoot(dialog);
        QVERIFY(serverRoot);
        serverRoot->child(0)->setCheckState(0, Qt::Checked);
        dialog->accept();
        QTRY_VERIFY(!dialog);

        controller.goBack();
        startSelectiveSyncSetup(controller);
        QTRY_VERIFY(selectiveSyncDialog());
        const QPointer<SelectiveSyncDialog> defaultSelection = selectiveSyncDialog();
        defaultSelection->reject();
        QTRY_VERIFY(!defaultSelection);

        QCOMPARE(controller.syncMode(), AccountWizardController::SelectiveSync);
        verifyExclusions(controller, {u"B/"_s, u"C/"_s, u"S/"_s});
    }

    void normalizesCommonServerUrlSuffixes()
    {
        QCOMPARE(AccountWizardController::normalizeServerUrlInput(QStringLiteral(" https://cloud.example/index.php ")),
                 QStringLiteral("https://cloud.example/"));
        QCOMPARE(AccountWizardController::normalizeServerUrlInput(QStringLiteral("https://cloud.example/remote.php/dav/"), QStringLiteral("remote.php/dav/")),
                 QStringLiteral("https://cloud.example/"));
    }

    void defaultsToHttpsWhenSchemeIsMissing()
    {
        QCOMPARE(AccountWizardController::normalizeServerUrlInput(QString()),
                 QString());
        QCOMPARE(AccountWizardController::normalizeServerUrlInput(QStringLiteral("cloud.example")),
                 QStringLiteral("https://cloud.example"));
        QCOMPARE(AccountWizardController::normalizeServerUrlInput(QStringLiteral("cloud.example:8080")),
                 QStringLiteral("https://cloud.example:8080"));
        QCOMPARE(AccountWizardController::normalizeServerUrlInput(QStringLiteral("http://cloud.example")),
                 QStringLiteral("http://cloud.example"));
    }

    void localNetworkPermissionCheckIgnoresInvalidUrls()
    {
        auto callbackCalled = false;
        auto denied = true;

        LocalNetworkPermission::checkDeniedForConnection({}, this, [&callbackCalled, &denied](bool result) {
            callbackCalled = true;
            denied = result;
        });

        QTRY_VERIFY(callbackCalled);
        QVERIFY(!denied);
    }

    void localNetworkPermissionFailureSkipsSecureConnectionRecovery()
    {
        AccountWizardController controller;
        AccountWizardControllerTestAccess::setLocalNetworkPermissionDenied(controller, true);
        QSignalSpy recoverySpy(&controller, &AccountWizardController::secureConnectionFailed);

        QVERIFY(QMetaObject::invokeMethod(&controller,
                                          "slotNoServerFoundTimeout",
                                          Qt::DirectConnection,
                                          Q_ARG(QUrl, QUrl(QStringLiteral("https://cloud.example")))));

        QCOMPARE(recoverySpy.count(), 0);
        QCOMPARE(controller.errorText(), LocalNetworkPermission::deniedError());
    }

    void otherServerFailureOffersSecureConnectionRecovery()
    {
        AccountWizardController controller;
        const auto serverUrl = QUrl(QStringLiteral("https://cloud.example"));
        AccountWizardControllerTestAccess::setLocalNetworkPermissionDenied(controller, false);
        AccountWizardControllerTestAccess::setAccountUrl(controller, serverUrl);
        QSignalSpy recoverySpy(&controller, &AccountWizardController::secureConnectionFailed);

        QVERIFY(QMetaObject::invokeMethod(&controller,
                                          "slotNoServerFoundTimeout",
                                          Qt::DirectConnection,
                                          Q_ARG(QUrl, serverUrl)));

        QCOMPARE(recoverySpy.count(), 1);
        const auto arguments = recoverySpy.takeFirst();
        QCOMPARE(arguments.at(0).toString(), serverUrl.host());
        QCOMPARE(arguments.at(1).toBool(), false);
    }
    void invalidServerUrlStaysOnServerStep()
    {
        QFETCH(QString, serverUrl);

        AccountWizardController controller;
        QSignalSpy errorSpy(&controller, &AccountWizardController::errorTextChanged);

        controller.setServerUrl(serverUrl);
        controller.submitServerUrl();

        QCOMPARE(controller.currentStep(), AccountWizardController::ServerStep);
        QVERIFY(!controller.errorText().isEmpty());
        QCOMPARE(errorSpy.count(), 1);
    }

    void invalidServerUrlStaysOnServerStep_data()
    {
        QTest::addColumn<QString>("serverUrl");

        QTest::newRow("empty") << QString();
        QTest::newRow("plain text with spaces") << QStringLiteral("not a url");
        QTest::newRow("missing host") << QStringLiteral("https://");
        QTest::newRow("missing host with path") << QStringLiteral("https:///remote.php/dav");
        QTest::newRow("invalid scheme marker") << QStringLiteral("://cloud.example");
    }

    void rejectsIncompleteManualProxyBeforeServerCheck()
    {
        AccountWizardController controller;
        QSignalSpy errorSpy(&controller, &AccountWizardController::errorTextChanged);

        controller.setServerUrl(QStringLiteral("https://cloud.example"));
        controller.setProxyMode(2);
        controller.submitServerUrl();

        QCOMPARE(controller.currentStep(), AccountWizardController::ServerStep);
        QCOMPARE(controller.errorText(), QStringLiteral("Proxy settings are incomplete."));
        QCOMPARE(errorSpy.count(), 1);
    }

    void validatesManualProxyConfiguration()
    {
        AccountWizardController controller;
        QSignalSpy proxySpy(&controller, &AccountWizardController::proxySettingsChanged);

        QVERIFY(controller.proxySettingsValid());
        QCOMPARE(controller.proxyMode(), 0);

        controller.setProxyMode(2);
        QCOMPARE(controller.proxyMode(), 2);
        QCOMPARE(controller.manualProxyType(), 0);
        QVERIFY(!controller.proxySettingsValid());

        controller.setProxyHost(QStringLiteral("proxy.example"));
        QVERIFY(controller.proxySettingsValid());

        controller.setProxyAuthenticationRequired(true);
        QVERIFY(!controller.proxySettingsValid());

        controller.setProxyUser(QStringLiteral("alice"));
        QVERIFY(!controller.proxySettingsValid());

        controller.setProxyPassword(QStringLiteral("secret"));
        QVERIFY(controller.proxySettingsValid());

        controller.setManualProxyType(1);
        QCOMPARE(controller.manualProxyType(), 1);
        QCOMPARE(controller.proxyMode(), 2);
        QVERIFY(controller.proxySettingsValid());

        QVERIFY(proxySpy.count() >= 6);
    }

    void boundsManualProxyPort()
    {
        AccountWizardController controller;

        controller.setProxyPort(0);
        QCOMPARE(controller.proxyPort(), 1);

        controller.setProxyPort(70000);
        QCOMPARE(controller.proxyPort(), 65535);

        controller.setProxyPort(3128);
        QCOMPARE(controller.proxyPort(), 3128);
    }

    void seedsProxySettingsFromManagedDefault()
    {
        ConfigFile::setDeviceSourcesFactory([] {
            std::vector<std::unique_ptr<SettingSource>> sources;
            sources.push_back(std::make_unique<MapSource>(
                SettingSourceType::PlatformDefault,
                EnforcementState::NotEnforced,
                20,
                QVariantMap{{u"proxyType"_s, int(QNetworkProxy::HttpProxy)}, {u"proxyHost"_s, u"proxy.example.com"_s}, {u"proxyPort"_s, 8080}}));
            return sources;
        });

        AccountWizardController controller;

        QCOMPARE(controller.proxyMode(), 2);
        QCOMPARE(controller.manualProxyType(), 0);
        QCOMPARE(controller.proxyHost(), u"proxy.example.com"_s);
        QCOMPARE(controller.proxyPort(), 8080);
    }

    void warnsWhenManualProxyTargetsLocalhost_data()
    {
        QTest::addColumn<QString>("serverUrl");
        QTest::addColumn<bool>("warns");

        QTest::newRow("localhost") << QStringLiteral("http://localhost") << true;
        QTest::newRow("localhost without scheme") << QStringLiteral("localhost") << true;
        QTest::newRow("ipv4 loopback") << QStringLiteral("http://127.0.0.1") << true;
        QTest::newRow("ipv4 loopback subnet") << QStringLiteral("http://127.12.34.56") << true;
        QTest::newRow("ipv6 loopback") << QStringLiteral("http://[::1]") << true;
        QTest::newRow("remote host") << QStringLiteral("https://cloud.example") << false;
    }

    void warnsWhenManualProxyTargetsLocalhost()
    {
        QFETCH(QString, serverUrl);
        QFETCH(bool, warns);

        AccountWizardController controller;

        controller.setServerUrl(serverUrl);
        QVERIFY(!controller.showProxyLocalhostWarning());

        controller.setProxyMode(2);
        controller.setProxyHost(QStringLiteral("proxy.example"));

        QCOMPARE(controller.showProxyLocalhostWarning(), warns);
    }

    void systemProxyAndNoProxyDoNotRequireManualSettings()
    {
        AccountWizardController controller;

        controller.setProxyMode(2);
        QVERIFY(!controller.proxySettingsValid());

        controller.setProxyMode(1);
        QCOMPARE(controller.proxyMode(), 1);
        QVERIFY(controller.proxySettingsValid());
        QVERIFY(!controller.showProxyLocalhostWarning());

        controller.setProxyMode(0);
        QCOMPARE(controller.proxyMode(), 0);
        QVERIFY(controller.proxySettingsValid());
    }

    void manualProxyTypeDoesNotSelectManualProxy()
    {
        AccountWizardController controller;

        controller.setProxyMode(0);
        controller.setManualProxyType(0);
        QCOMPARE(controller.proxyMode(), 0);
        QVERIFY(controller.proxySettingsValid());

        controller.setProxyMode(1);
        controller.setManualProxyType(1);
        QCOMPARE(controller.proxyMode(), 1);
        QVERIFY(controller.proxySettingsValid());
    }

    void advancedSafeguardsEmitChanges()
    {
        AccountWizardController controller;
        QSignalSpy askLargeSpy(&controller, &AccountWizardController::askBeforeLargeFoldersChanged);
        QSignalSpy thresholdSpy(&controller, &AccountWizardController::largeFolderThresholdMbChanged);
        QSignalSpy externalSpy(&controller, &AccountWizardController::askBeforeExternalStorageChanged);

        controller.setAskBeforeLargeFolders(!controller.askBeforeLargeFolders());
        controller.setLargeFolderThresholdMb(controller.largeFolderThresholdMb() + 1);
        controller.setAskBeforeExternalStorage(!controller.askBeforeExternalStorage());

        QCOMPARE(askLargeSpy.count(), 1);
        QCOMPARE(thresholdSpy.count(), 1);
        QCOMPARE(externalSpy.count(), 1);
    }

    void opensConfiguredSignupUrlInBrowser()
    {
        QDesktopServices::setUrlHandler(u"http"_s, this, "signupUrlRequested");
        QDesktopServices::setUrlHandler(u"https"_s, this, "signupUrlRequested");
        const auto resetUrlHandlers = qScopeGuard([] {
            QDesktopServices::unsetUrlHandler(u"http"_s);
            QDesktopServices::unsetUrlHandler(u"https"_s);
        });
        QSignalSpy browserSpy(this, &TestAccountWizardController::signupUrlRequested);
        QVERIFY(browserSpy.isValid());

        AccountWizardController controller;
        controller.openSignup();

        QCOMPARE(browserSpy.count(), 1);
        QCOMPARE(browserSpy.constFirst().constFirst().toUrl(), Theme::instance()->wizardSignupUrl());
    }

    void exposesProxySettingsAvailability()
    {
        AccountWizardController controller;

        QCOMPARE(controller.proxySettingsAvailable(), !Theme::instance()->doNotUseProxy());
    }

    void preservesForcedOverrideServerChoices()
    {
        auto theme = Theme::instance();
        const auto previousOverrideServerUrl = theme->overrideServerUrl();
        const auto previousForceOverrideServerUrl = theme->forceOverrideServerUrl();
        const auto restoreTheme = qScopeGuard([theme, previousOverrideServerUrl, previousForceOverrideServerUrl] {
            theme->setOverrideServerUrl(previousOverrideServerUrl);
            theme->setForceOverrideServerUrl(previousForceOverrideServerUrl);
        });

        theme->setOverrideServerUrl(QStringLiteral(
            "["
            R"({"name": "Primary", "url": "https://primary.example"},)"
            R"({"name": "Secondary", "url": "https://secondary.example"})"
            "]"));
        theme->setForceOverrideServerUrl(true);

        AccountWizardController controller;

        QCOMPARE(controller.overrideServerNames(), QStringList({QStringLiteral("Primary"), QStringLiteral("Secondary")}));
        QVERIFY(controller.overrideServerSelectionRequired());
        QCOMPARE(controller.overrideServerIndex(), 0);
        QCOMPARE(controller.serverUrl(), QStringLiteral("https://primary.example"));
        QVERIFY(!controller.serverUrlEditable());

        controller.setOverrideServerIndex(1);

        QCOMPARE(controller.overrideServerIndex(), 1);
        QCOMPARE(controller.serverUrl(), QStringLiteral("https://secondary.example"));
    }

    void startsLoginFlowAutomaticallyForPersistedOverrideServerUrl()
    {
        ConfigFile cfg;
        const auto previousConfiguredOverrideServerUrl = cfg.overrideServerUrl();
        auto theme = Theme::instance();
        const auto previousOverrideServerUrl = theme->overrideServerUrl();
        const auto previousForceOverrideServerUrl = theme->forceOverrideServerUrl();
        const auto previousStartLoginFlowAutomatically = theme->startLoginFlowAutomatically();
        const auto restoreConfiguration = qScopeGuard([
            &cfg,
            theme,
            previousConfiguredOverrideServerUrl,
            previousOverrideServerUrl,
            previousForceOverrideServerUrl,
            previousStartLoginFlowAutomatically
        ] {
            cfg.setOverrideServerUrl(previousConfiguredOverrideServerUrl);
            theme->setOverrideServerUrl(previousOverrideServerUrl);
            theme->setForceOverrideServerUrl(previousForceOverrideServerUrl);
            theme->setStartLoginFlowAutomatically(previousStartLoginFlowAutomatically);
        });

        cfg.setOverrideServerUrl(QStringLiteral("https://cloud.example"));
        theme->setOverrideServerUrl({});
        theme->setForceOverrideServerUrl(false);
        theme->setStartLoginFlowAutomatically(false);

        AccountWizardController controller;

        QCOMPARE(controller.serverUrl(), QStringLiteral("https://cloud.example"));
        QVERIFY(!controller.serverUrlEditable());
        QVERIFY(controller.startLoginFlowAutomatically());
    }

    void prefillsServerUrlFromManagedDefault()
    {
        const auto restoreConfiguration = restoreOverrideState();
        setManagedOverrideServerUrl(SettingSourceType::PlatformDefault, EnforcementState::NotEnforced, 20);

        AccountWizardController controller;

        QCOMPARE(controller.serverUrl(), u"https://cloud.example"_s);
#if defined(APPLICATION_SERVER_URL) && defined(APPLICATION_SERVER_URL_ENFORCE)
        QVERIFY(!controller.serverUrlEditable());
        QVERIFY(Theme::instance()->forceOverrideServerUrl());
#else
        QVERIFY(controller.serverUrlEditable());
        QVERIFY(!Theme::instance()->forceOverrideServerUrl());
#endif
        QVERIFY(!controller.startLoginFlowAutomatically());
    }

    void locksServerUrlFromManagedPolicy()
    {
        const auto restoreConfiguration = restoreOverrideState();
        setManagedOverrideServerUrl(SettingSourceType::PlatformPolicy, EnforcementState::Enforced, 200);

        AccountWizardController controller;

        QCOMPARE(controller.serverUrl(), u"https://cloud.example"_s);
        QVERIFY(!controller.serverUrlEditable());
        QVERIFY(controller.startLoginFlowAutomatically());
    }

    void appliesOverrideLocalDirForNewAccount_data()
    {
        QTest::addColumn<QString>("source");
        QTest::addColumn<bool>("existingAccount");
        QTest::addColumn<bool>("applies");
        QTest::addColumn<bool>("showsSyncOptions");

        QTest::newRow("policy, first account") << u"policy"_s << false << true << false;
        QTest::newRow("policy, additional account") << u"policy"_s << true << false << true;
        QTest::newRow("device default, first account") << u"default"_s << false << true << true;
        QTest::newRow("device default, additional account") << u"default"_s << true << false << true;
        QTest::newRow("command line, additional account") << u"commandLine"_s << true << true << false;
    }

    void appliesOverrideLocalDirForNewAccount()
    {
        QFETCH(QString, source);
        QFETCH(bool, existingAccount);
        QFETCH(bool, applies);
        QFETCH(bool, showsSyncOptions);

        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto restoreConfiguration = restoreOverrideState();
        ConfigFile::setDeviceSourcesFactory([source, localDir = dir.path()] {
            auto policyValues = QVariantMap{{u"overrideServerUrl"_s, u"https://cloud.example"_s}};
            if (source == u"policy"_s) {
                policyValues.insert(u"overrideLocalDir"_s, localDir);
            }
            std::vector<std::unique_ptr<SettingSource>> sources;
            sources.push_back(std::make_unique<MapSource>(SettingSourceType::PlatformPolicy, EnforcementState::Enforced, 200, policyValues));
            if (source == u"default"_s) {
                sources.push_back(std::make_unique<MapSource>(SettingSourceType::PlatformDefault,
                                                              EnforcementState::NotEnforced,
                                                              20,
                                                              QVariantMap{{u"overrideLocalDir"_s, localDir}}));
            }
            return sources;
        });
        if (source == u"commandLine"_s) {
            QVERIFY(ConfigFile().setOverrideLocalDir(dir.path()));
        }

        AccountState *accountState = nullptr;
        const auto removeAccount = qScopeGuard([&accountState] {
            if (accountState) {
                AccountManager::instance()->removeAccountState(accountState);
            }
        });
        if (existingAccount) {
            auto account = Account::create();
            account->setUrl(QUrl(u"https://cloud.example"_s));
            account->setDavUser(u"first"_s);
            account->setCredentials(new FakeCredentials{new FakeQNAM({})});
            accountState = AccountManager::instance()->addAccount(account);
        }

        AccountWizardController controller;
        AccountWizardControllerTestAccess::setAccountUrl(controller, QUrl(u"https://cloud.example"_s));
        AccountWizardControllerTestAccess::initialiseLocalSyncFolder(controller);

        QCOMPARE(AccountWizardControllerTestAccess::localSyncFolderOverride(controller), applies);
        QCOMPARE(controller.localSyncFolder() == QDir::fromNativeSeparators(dir.path()), applies);

        AccountWizardControllerTestAccess::chooseSyncModeAfterCapabilities(controller);
        if (!controller.needsSyncOptions()) {
            QSKIP("This build chooses no sync options, so the wizard always finishes.");
        }
        QCOMPARE(controller.currentStep() == AccountWizardController::SyncOptionsStep, showsSyncOptions);
    }

    void unusableClientCertificateFileIsRejectedWhenChosen()
    {
        QFETCH(bool, createEmptyFile);
        QFETCH(QString, error);
        QTemporaryDir dir;
        const auto path = dir.filePath(u"client.p12"_s);
        if (createEmptyFile) {
            QFile file(path);
            QVERIFY(file.open(QFile::WriteOnly));
        }
        AccountWizardController controller;

        AccountWizardControllerTestAccess::loadClientCertificateFile(controller, path);

        QCOMPARE(controller.clientCertificateError(), error);
        QVERIFY(!controller.clientCertificateValid());
    }

    void unusableClientCertificateFileIsRejectedWhenChosen_data()
    {
        QTest::addColumn<bool>("createEmptyFile");
        QTest::addColumn<QString>("error");
        QTest::newRow("missing") << false << u"Could not access the selected certificate file."_s;
        QTest::newRow("empty") << true << u"The selected certificate file is empty."_s;
    }

    // Regression: the bundle is read when chosen, so submitting must not need the file again.
    void submittingClientCertificateDoesNotReopenTheFile()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath(u"client.p12"_s);
        QVERIFY(writeTestPkcs12(path, "secret"));
        AccountWizardController controller;
        AccountWizardControllerTestAccess::setAccountUrl(controller, QUrl(u"https://cloud.example"_s));
        AccountWizardControllerTestAccess::loadClientCertificateFile(controller, path);
        QVERIFY(QFile::remove(path));

        controller.setClientCertificatePassword(u"secret"_s);

        QVERIFY(controller.submitClientCertificate());
        QVERIFY(controller.clientCertificateError().isEmpty());
    }

    void submittingClientCertificateWithWrongPasswordKeepsTheSelection()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath(u"client.p12"_s);
        QVERIFY(writeTestPkcs12(path, "secret"));
        AccountWizardController controller;
        AccountWizardControllerTestAccess::setAccountUrl(controller, QUrl(u"https://cloud.example"_s));
        AccountWizardControllerTestAccess::loadClientCertificateFile(controller, path);

        controller.setClientCertificatePassword(u"wrong"_s);

        QVERIFY(!controller.submitClientCertificate());
        QCOMPARE(controller.clientCertificateError(), u"Could not load certificate. Maybe wrong password?"_s);
        QVERIFY(controller.clientCertificateValid());
    }

    void chosenClientCertificateIsLoaded()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath(u"client.p12"_s);
        QVERIFY(writeTestPkcs12(path, "secret"));
        AccountWizardController controller;
        AccountWizardControllerTestAccess::setClientCertificatePicker(controller, [&path](const auto &completion) {
            completion(path);
        });

        controller.chooseClientCertificate();

        QCOMPARE(controller.clientCertificatePath(), path);
        QVERIFY(controller.clientCertificateValid());
        QVERIFY(controller.clientCertificateError().isEmpty());
    }

    void cancellingClientCertificatePickerKeepsTheSelection()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath(u"client.p12"_s);
        QVERIFY(writeTestPkcs12(path, "secret"));
        AccountWizardController controller;
        AccountWizardControllerTestAccess::loadClientCertificateFile(controller, path);
        AccountWizardControllerTestAccess::setClientCertificatePicker(controller, [](const auto &completion) {
            completion({});
        });

        controller.chooseClientCertificate();

        QCOMPARE(controller.clientCertificatePath(), path);
        QVERIFY(controller.clientCertificateValid());
    }

    void clientCertificateCompletionAfterControllerIsGoneIsIgnored()
    {
        QTemporaryDir dir;
        const auto path = dir.filePath(u"client.p12"_s);
        QVERIFY(writeTestPkcs12(path, "secret"));
        std::function<void(const QString &)> pendingCompletion;

        {
            AccountWizardController controller;
            AccountWizardControllerTestAccess::setClientCertificatePicker(controller, [&pendingCompletion](auto completion) {
                pendingCompletion = std::move(completion);
            });
            controller.chooseClientCertificate();
        }

        QVERIFY(pendingCompletion);
        pendingCompletion(path);
    }

#ifdef Q_OS_LINUX
    void defaultSyncModeIsNotVirtualFilesOnLinux()
    {
        AccountWizardController controller;

        if (controller.canUseVirtualFiles()) {
            QCOMPARE(controller.syncMode(), AccountWizardController::SyncEverything);
        }
    }
#endif

#ifdef BUILD_FILE_PROVIDER_MODULE
    // Keep this test last: it redirects the configuration directory.
    void followsAppLevelFileProviderMode()
    {
        QTemporaryDir dir;
        ConfigFile::setConfDir(dir.path());
        QVERIFY(dir.isValid());

        ConfigFile cfg;
        cfg.setMacFileProviderModeEnabled(false);

        {
            AccountWizardController controller;
            QVERIFY(!controller.canUseVirtualFiles());
            QVERIFY(!controller.isUsingFileProvider());
            QVERIFY(controller.canUseClassicSync());
            QVERIFY(controller.localSyncFolderRequired());
        }

        cfg.setMacFileProviderModeEnabled(true);

        {
            AccountWizardController controller;
            QCOMPARE(controller.canUseVirtualFiles(), Mac::FileProvider::available());
            QCOMPARE(controller.isUsingFileProvider(), Mac::FileProvider::available());
            QCOMPARE(controller.localSyncFolderRequired(), !Mac::FileProvider::available());
        }
    }
#endif
};

QTEST_MAIN(TestAccountWizardController)
#include "testaccountwizardcontroller.moc"
