/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "enterkeybuttonactivation.h"

#include <QKeyEvent>
#include <QQmlComponent>
#include <QQmlEngine>
#include <QQuickItem>
#include <QQuickWindow>
#include <QtTest>

#include <memory>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestEnterKeyButtonActivation : public QObject
{
    Q_OBJECT

    QQmlEngine _engine;
    std::unique_ptr<QQuickWindow> _window;

    QQuickItem *item(const QString &objectName) const
    {
        return _window->findChild<QQuickItem *>(objectName);
    }

    QQuickItem *focus(const QString &objectName) const
    {
        const auto target = item(objectName);
        target->forceActiveFocus();
        return target;
    }

    void sendKey(int key, Qt::KeyboardModifiers modifiers = Qt::NoModifier, bool autoRepeat = false) const
    {
        QKeyEvent press(QEvent::KeyPress, key, modifiers, {}, autoRepeat);
        QCoreApplication::sendEvent(_window.get(), &press);
        QKeyEvent release(QEvent::KeyRelease, key, modifiers, {}, autoRepeat);
        QCoreApplication::sendEvent(_window.get(), &release);
    }

private Q_SLOTS:
    void initTestCase()
    {
        qApp->installEventFilter(new EnterKeyButtonActivation(qApp));

        QQmlComponent component(&_engine);
        component.setData(R"(
            import QtQuick
            import QtQuick.Controls
            Window {
                width: 300
                height: 300
                Column {
                    Button { objectName: "button"; property int clicks: 0; text: "Save"; onClicked: clicks++ }
                    CheckBox { objectName: "checkBox"; text: "Option" }
                    TextField { objectName: "textField"; property int accepted: 0; onAccepted: accepted++ }
                }
            }
        )"_ba,
                          QUrl());
        _window.reset(qobject_cast<QQuickWindow *>(component.create()));
        QVERIFY2(_window, qPrintable(component.errorString()));
        _window->show();
        _window->requestActivate();
        QVERIFY(QTest::qWaitForWindowActive(_window.get()));
    }

    void cleanupTestCase()
    {
        _window.reset();
    }

    void init()
    {
        for (const auto &objectName : {u"button"_s, u"checkBox"_s, u"textField"_s}) {
            QVERIFY2(item(objectName), qPrintable(objectName));
        }
        item(u"button"_s)->setProperty("clicks", 0);
    }

    void returnAndEnterClickFocusedButton_data()
    {
        QTest::addColumn<int>("key");
        QTest::addColumn<Qt::KeyboardModifiers>("modifiers");
        QTest::newRow("Return") << int(Qt::Key_Return) << Qt::KeyboardModifiers(Qt::NoModifier);
        QTest::newRow("numpad Enter") << int(Qt::Key_Enter) << Qt::KeyboardModifiers(Qt::KeypadModifier);
    }

    void returnAndEnterClickFocusedButton()
    {
        QFETCH(int, key);
        QFETCH(Qt::KeyboardModifiers, modifiers);

        const auto button = focus(u"button"_s);
        QVERIFY(button->hasActiveFocus());
        sendKey(key, modifiers);
        QCOMPARE(button->property("clicks").toInt(), 1);
    }

    void heldKeyClicksOnlyOnce()
    {
        const auto button = focus(u"button"_s);
        sendKey(Qt::Key_Return);
        sendKey(Qt::Key_Return, Qt::NoModifier, true);
        sendKey(Qt::Key_Return, Qt::NoModifier, true);
        QCOMPARE(button->property("clicks").toInt(), 1);
    }

    void modifiedEnterIsIgnored()
    {
        const auto button = focus(u"button"_s);
        sendKey(Qt::Key_Return, Qt::ControlModifier);
        QCOMPARE(button->property("clicks").toInt(), 0);
    }

    void checkableControlsKeepTheirKeys()
    {
        const auto checkBox = focus(u"checkBox"_s);
        sendKey(Qt::Key_Return);
        QCOMPARE(checkBox->property("checked").toBool(), false);
    }

    void textFieldStillAccepts()
    {
        const auto textField = focus(u"textField"_s);
        sendKey(Qt::Key_Return);
        QCOMPARE(textField->property("accepted").toInt(), 1);
    }
};

QTEST_MAIN(TestEnterKeyButtonActivation)
#include "testenterkeybuttonactivation.moc"
