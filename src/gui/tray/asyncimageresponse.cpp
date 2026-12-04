/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "asyncimageresponse.h"
#include "trayimageutils.h"

#include <QFileInfo>
#include <QIcon>
#include <QMimeDatabase>
#include <QPainter>
#include <QSvgRenderer>
#include <QUrlQuery>

#include "accountmanager.h"
#include "common/utility.h"

using namespace Qt::StringLiterals;

namespace {

QImage aspectFitImage(const QImage &sourceImage, const QSize &requestedSize)
{
    if (sourceImage.isNull() || !requestedSize.isValid()) {
        return sourceImage;
    }

    return sourceImage.scaled(requestedSize, Qt::KeepAspectRatio, Qt::SmoothTransformation);
}

}

AsyncImageResponse::AsyncImageResponse(const QString &id, const QSize &requestedSize)
{
    if (id.isEmpty()) {
        setImageAndEmitFinished();
        return;
    }

    auto actualId = id;
    const auto idSplit = id.split('/'_L1, Qt::SkipEmptyParts);
    const auto color = QColor(idSplit.last());

    if(color.isValid()) {
        _svgRecolor = color;
        actualId.remove("/" % idSplit.last());
    }

    _imagePaths = actualId.split(';'_L1, Qt::SkipEmptyParts);
    _requestedImageSize = requestedSize;

    if (_imagePaths.isEmpty()) {
        setImageAndEmitFinished();
    } else {
        processNextImage();
    }
}

void AsyncImageResponse::setImageAndEmitFinished(const QImage &image)
{
    _image = image;
    Q_EMIT finished();
}

QQuickTextureFactory* AsyncImageResponse::textureFactory() const
{
    return QQuickTextureFactory::textureFactoryForImage(_image);
}

void AsyncImageResponse::processNextImage()
{
    if (_index < 0 || _index >= _imagePaths.size()) {
        setImageAndEmitFinished();
        return;
    }

    const auto imagePath = _imagePaths.at(_index);
    if (imagePath.startsWith(u":/client"_s)) {
        setImageAndEmitFinished(QIcon(imagePath).pixmap(_requestedImageSize).toImage());
        return;
    } else if (imagePath.startsWith(u":/fileicon"_s)) {
        const auto filePath = imagePath.mid(10);
        const auto fileInfo = QFileInfo(filePath);
        setImageAndEmitFinished(_fileIconProvider.icon(fileInfo).pixmap(_requestedImageSize).toImage());
        return;
    }

    OCC::AccountPtr accountInRequestedServer = nullptr;

    const auto accountsList = OCC::AccountManager::instance()->accounts();
    auto iconUrl = QUrl(imagePath);
    if (imagePath.startsWith(u"file-preview/"_s)) {
        const auto parts = imagePath.split(u'/');
        if (parts.size() == 3 && !parts[1].isEmpty() && !parts[2].isEmpty()) {
            for (const auto &state : accountsList) {
                if (state && state->account() && state->account()->id() == parts[1]) {
                    accountInRequestedServer = state->account();
                    break;
                }
            }
            if (accountInRequestedServer) {
                constexpr auto thumbnailPixelSize = 256;
                const auto size = QString::number(thumbnailPixelSize);
                QUrlQuery query;
                query.addQueryItem(u"fileId"_s, parts[2]);
                query.addQueryItem(u"x"_s, size);
                query.addQueryItem(u"y"_s, size);
                query.addQueryItem(u"a"_s, u"true"_s);
                iconUrl = OCC::Utility::concatUrlPath(accountInRequestedServer->url(), u"index.php/core/preview"_s, query);
            }
        }
    } else {
        for (const auto &account : accountsList) {
            if (account && account->account() && imagePath.startsWith(account->account()->url().toString())) {
                accountInRequestedServer = account->account();
                break;
            }
        }
    }

    if (accountInRequestedServer) {
        if (iconUrl.isValid() && !iconUrl.scheme().isEmpty()) {
            // fetch the remote resource in the thread of the account (or rather its QNAM)
            // for some reason trying to use `accountInRequestedServer` causes clang 21 to crash for me :(
            // Hold the QNAM alive via its QSharedPointer for the whole request: resetNetworkAccessManager()
            // (e.g. on wake from sleep) reassigns the account's QNAM and deleteLater()s the old one, which
            // would otherwise take our in-flight reply with it and crash processNetworkReply() on another
            // thread. reply->deleteLater() below breaks the resulting QNAM<->reply<->lambda ref cycle.
            const auto accountQnam = accountInRequestedServer->sharedNetworkAccessManager();
            QMetaObject::invokeMethod(accountQnam.data(), [this, accountInRequestedServer, accountQnam, iconUrl]() -> void {
                const auto reply = accountInRequestedServer->sendRawRequest("GET"_ba, iconUrl);
                connect(reply, &QNetworkReply::finished, this, [this, reply, accountQnam]() -> void {
                    QMetaObject::invokeMethod(this, [this, reply, accountQnam]() -> void {
                        processNetworkReply(reply);
                        reply->deleteLater();
                    });
                });
            });

            ++_index;
            return;
        }
    }

    setImageAndEmitFinished();
}

void AsyncImageResponse::processNetworkReply(QNetworkReply *reply)
{
    if (!reply) {
        setImageAndEmitFinished();
        return;
    }

    const QByteArray imageData = reply->readAll();
    // server returns "[]" for some some file previews (have no idea why), so, we use another image
    // from the list if available
    if (imageData.isEmpty() || imageData == "[]"_ba) {
        processNextImage();
        return;
    }

    // Some graphics programs export SVGs that begin with `<?xml version="1.0" [...]` and/or include some comments after that (e.g.
    // `<!-- Generator: ...`), so we can't rely on just the response to start with `<svg`.
    if (const auto mimetype = QMimeDatabase().mimeTypeForData(imageData);
        !(mimetype.isValid() && mimetype.inherits("image/svg+xml"_L1))) {
        // Not an SVG: let's let QImage deal with the response.
        setImageAndEmitFinished(aspectFitImage(QImage::fromData(imageData), _requestedImageSize));
        return;
    }

    // SVG image needs proper scaling, let's do it with QPainter and QSvgRenderer
    QSvgRenderer svgRenderer;
    if (!svgRenderer.load(imageData)) {
        processNextImage();
        return;
    }

    QImage scaledSvg(_requestedImageSize, QImage::Format_ARGB32);
    scaledSvg.fill("transparent");
    QPainter painterForSvg(&scaledSvg);
    svgRenderer.render(&painterForSvg, OCC::aspectFitRect(svgRenderer.defaultSize(), _requestedImageSize));

    if (!_svgRecolor.isValid()) {
        setImageAndEmitFinished(scaledSvg);
        return;
    }

    QImage image(_requestedImageSize, QImage::Format_ARGB32);
    image.fill(_svgRecolor);
    QPainter imagePainter(&image);
    imagePainter.setCompositionMode(QPainter::CompositionMode_DestinationIn);
    imagePainter.drawImage(0, 0, scaledSvg);
    setImageAndEmitFinished(image);
}
