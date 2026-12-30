/*
 * SPDX-FileCopyrightText: 2021 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef FOREGROUNDBACKGROUND_INTERFACE_H
#define FOREGROUNDBACKGROUND_INTERFACE_H

#include <QEvent>
#include <QObject>

class ForegroundBackground : public QObject
{
    Q_OBJECT

public:
    explicit ForegroundBackground(QObject *parent = nullptr)
        : QObject(parent)
    {
    }
    ~ForegroundBackground() override = default;

    bool eventFilter(QObject *watched, QEvent *event) override;

private:
    bool _foreground = false;
};

#endif
