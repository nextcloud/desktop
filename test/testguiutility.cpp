/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "guiutility.h"

#ifdef Q_OS_MACOS
#include "macOS/nativealert_mac.h"
#endif

#include <QGuiApplication>
#include <QMessageBox>
#include <QPushButton>
#include <QSignalSpy>
#include <QTest>
#include <QTimer>

using namespace OCC;

namespace
{

const auto richText = QStringLiteral(
    "<p>Do you really want to stop syncing the folder <i>Documents</i>?</p>"
    "<p><b>Note:</b> This will <b>not</b> delete any files.</p>");

}

class TestGuiUtility : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        if (QGuiApplication::platformName() == QLatin1String("cocoa")) {
            QSKIP("Expects Qt to show the message boxes itself; MacNativeAlertTest covers native alerts");
        }
    }

    void testAddDestructiveButton()
    {
        QMessageBox messageBox;
        const auto button = Utility::addDestructiveButton(&messageBox, QStringLiteral("Remove connection"), QMessageBox::YesRole);

        QVERIFY(button);
        QCOMPARE(button->text(), QStringLiteral("Remove connection"));
        QVERIFY(messageBox.buttons().contains(button));
#ifdef Q_OS_MACOS
        QCOMPARE(messageBox.buttonRole(button), QMessageBox::DestructiveRole);
#else
        QCOMPARE(messageBox.buttonRole(button), QMessageBox::YesRole);
#endif
    }

    void testOpenMessageBoxWithParent()
    {
        QWidget window;
        window.show();
        QVERIFY(QTest::qWaitForWindowExposed(&window));

        const auto messageBox = new QMessageBox(QMessageBox::Question, QStringLiteral("Confirm"), richText, QMessageBox::NoButton, &window);
        messageBox->setAttribute(Qt::WA_DeleteOnClose);
        const auto removeButton = Utility::addDestructiveButton(messageBox, QStringLiteral("Remove"), QMessageBox::YesRole);
        messageBox->addButton(QStringLiteral("Cancel"), QMessageBox::NoRole);
        QAbstractButton *clickedButton = nullptr;
        connect(messageBox, &QMessageBox::finished, this, [messageBox, &clickedButton] {
            clickedButton = messageBox->clickedButton();
        });
        QSignalSpy destroyedSpy(messageBox, &QObject::destroyed);

        Utility::openMessageBox(messageBox);

        QVERIFY(messageBox->isVisible());
        QCOMPARE(messageBox->windowModality(), Qt::WindowModal);
#ifdef Q_OS_MACOS
        QCOMPARE(messageBox->text(), QStringLiteral("Do you really want to stop syncing the folder Documents?"));
        QCOMPARE(messageBox->informativeText(), QStringLiteral("Note: This will not delete any files."));
#else
        QCOMPARE(messageBox->text(), richText);
        QVERIFY(messageBox->informativeText().isEmpty());
#endif

        removeButton->click();
        QCOMPARE(clickedButton, removeButton);
        QVERIFY(destroyedSpy.wait());
    }

    void testOpenMessageBoxWithoutParent()
    {
        QMessageBox messageBox(QMessageBox::Warning, QStringLiteral("Remove all files?"), QStringLiteral("Many files were deleted."), QMessageBox::Ok);

        Utility::openMessageBox(&messageBox);

        QVERIFY(messageBox.isVisible());
        QCOMPARE(messageBox.windowModality(), Qt::WindowModal);
        QCOMPARE(messageBox.text(), QStringLiteral("Many files were deleted."));
        messageBox.button(QMessageBox::Ok)->click();
        QVERIFY(!messageBox.isVisible());
    }

    void testExecMessageBox()
    {
        QMessageBox messageBox(QMessageBox::Question, QStringLiteral("Confirm Account Removal"), richText, QMessageBox::NoButton);
        const auto removeButton = Utility::addDestructiveButton(&messageBox, QStringLiteral("Remove connection"), QMessageBox::YesRole);
        const auto cancelButton = messageBox.addButton(QStringLiteral("Cancel"), QMessageBox::NoRole);
        auto modalityWhileShown = Qt::NonModal;
        QTimer::singleShot(0, &messageBox, [&messageBox, cancelButton, &modalityWhileShown] {
            modalityWhileShown = messageBox.windowModality();
            cancelButton->click();
        });

        Utility::execMessageBox(&messageBox);

        QCOMPARE(modalityWhileShown, Qt::ApplicationModal);
        QCOMPARE(messageBox.clickedButton(), cancelButton);
        QVERIFY(messageBox.clickedButton() != removeButton);
#ifdef Q_OS_MACOS
        QCOMPARE(messageBox.text(), QStringLiteral("Do you really want to stop syncing the folder Documents?"));
#else
        QCOMPARE(messageBox.text(), richText);
#endif
    }

#ifdef Q_OS_MACOS
    void testUsePlainAlertText_data()
    {
        QTest::addColumn<QString>("text");
        QTest::addColumn<Qt::TextFormat>("format");
        QTest::addColumn<QString>("informativeText");
        QTest::addColumn<QString>("expectedText");
        QTest::addColumn<QString>("expectedInformativeText");

        QTest::newRow("rich paragraphs") << richText << Qt::AutoText << QString() << QStringLiteral("Do you really want to stop syncing the folder Documents?")
                                         << QStringLiteral("Note: This will not delete any files.");
        QTest::newRow("rich line breaks and entities")
            << QStringLiteral("The syncing operation is running.<br/>Do you want to terminate &quot;it&quot;?") << Qt::AutoText << QString()
            << QStringLiteral("The syncing operation is running.") << QStringLiteral("Do you want to terminate \"it\"?");
        QTest::newRow("plain lines") << QStringLiteral("Many files were deleted.\nPlease confirm.\n\nAlternatively, restore them.") << Qt::AutoText << QString()
                                     << QStringLiteral("Many files were deleted.") << QStringLiteral("Please confirm.\n\nAlternatively, restore them.");
        QTest::newRow("single line") << QStringLiteral("Could not create a folder.") << Qt::AutoText << QString()
                                     << QStringLiteral("Could not create a folder.") << QString();
        QTest::newRow("existing informative text") << QStringLiteral("Remove the folder?\nNo files are deleted.") << Qt::AutoText
                                                   << QStringLiteral("It can be added again later.") << QStringLiteral("Remove the folder?")
                                                   << QStringLiteral("No files are deleted.\n\nIt can be added again later.");
        QTest::newRow("markup in plain text format") << QStringLiteral("Keep <b>report.pdf</b>?") << Qt::PlainText << QString()
                                                     << QStringLiteral("Keep <b>report.pdf</b>?") << QString();
        QTest::newRow("empty") << QString() << Qt::AutoText << QString() << QString() << QString();
    }

    void testUsePlainAlertText()
    {
        QFETCH(QString, text);
        QFETCH(Qt::TextFormat, format);
        QFETCH(QString, informativeText);
        QFETCH(QString, expectedText);
        QFETCH(QString, expectedInformativeText);

        QMessageBox messageBox;
        messageBox.setTextFormat(format);
        messageBox.setText(text);
        messageBox.setInformativeText(informativeText);

        Mac::NativeAlert::usePlainAlertText(&messageBox);

        QCOMPARE(messageBox.text(), expectedText);
        QCOMPARE(messageBox.informativeText(), expectedInformativeText);
        QCOMPARE(messageBox.textFormat(), Qt::PlainText);
    }

    void testOpenSheetNeedsNativeParentWindow()
    {
        QWidget window;
        window.show();
        QVERIFY(QTest::qWaitForWindowExposed(&window));
        QMessageBox withParent(QMessageBox::Question, QString(), QStringLiteral("Remove?"), QMessageBox::Yes | QMessageBox::No, &window);
        QMessageBox withoutParent(QMessageBox::Question, QString(), QStringLiteral("Remove?"), QMessageBox::Yes | QMessageBox::No);

        QVERIFY(!Mac::NativeAlert::openSheet(&withParent));
        QVERIFY(!Mac::NativeAlert::openSheet(&withoutParent));
        QVERIFY(!withParent.isVisible());
    }
#endif
};

QTEST_MAIN(TestGuiUtility)
#include "testguiutility.moc"
