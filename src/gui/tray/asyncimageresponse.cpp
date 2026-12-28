/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "asyncimageresponse.h"
#include "trayimageutils.h"

#include <QCoreApplication>
#include <QFileInfo>
#include <QFutureWatcher>
#include <QIcon>
#include <QMimeDatabase>
#include <QNetworkReply>
#include <QPainter>
#include <QPromise>
#include <QSvgRenderer>
#include <QUrlQuery>
#include <utility>

#include "accountmanager.h"
#include "common/utility.h"

using namespace Qt::StringLiterals;

namespace {

OCC::AccountPtr resolveImageUrl(const QString &imagePath, QUrl &url)
{
    const auto accounts = OCC::AccountManager::instance()->accounts();
    if (!imagePath.startsWith(u"file-preview/"_s)) {
        url = QUrl(imagePath);
        for (const auto &state : accounts) {
            if (state && state->account() && imagePath.startsWith(state->account()->url().toString())) {
                return state->account();
            }
        }
        return {};
    }

    const auto parts = imagePath.split(u'/');
    if (parts.size() != 3 || parts.last().isEmpty()) {
        return {};
    }
    const auto uuid = QUuid::fromString(parts[1]);
    if (uuid.isNull()) {
        return {};
    }
    for (const auto &state : accounts) {
        if (!state || !state->account() || state->account()->uuid() != uuid) {
            continue;
        }
        constexpr auto thumbnailPixelSize = 256;
        const auto size = QString::number(thumbnailPixelSize);
        QUrlQuery query;
        query.addQueryItem(u"fileId"_s, parts[2]);
        query.addQueryItem(u"x"_s, size);
        query.addQueryItem(u"y"_s, size);
        query.addQueryItem(u"a"_s, u"true"_s);
        url = OCC::Utility::concatUrlPath(state->account()->url(), u"index.php/core/preview"_s, query);
        return state->account();
    }
    return {};
}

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

    ++_index;
    // Account lookup and reply access belong on the application thread.
    // A destroyed reply cancels its promise, letting the provider try the next image.
    QPromise<QByteArray> promise;
    promise.start();
    const auto watcher = new QFutureWatcher<QByteArray>(this);
    connect(watcher, &QFutureWatcher<QByteArray>::finished, this, [this, watcher] {
        watcher->deleteLater();
        processImageData(watcher->future().resultCount() ? watcher->result() : QByteArray{});
    });
    watcher->setFuture(promise.future());

    QMetaObject::invokeMethod(
        QCoreApplication::instance(),
        [imagePath, promise = std::move(promise)]() mutable {
            auto url = QUrl{};
            const auto account = resolveImageUrl(imagePath, url);
            if (!account || !account->networkAccessManager() || !url.isValid() || url.scheme().isEmpty()) {
                promise.finish();
                return;
            }
            auto request = QNetworkRequest{};
            request.setTransferTimeout();
            const auto reply = account->sendRawRequest("GET"_ba, url, request);
            connect(OCC::AccountManager::instance(), &OCC::AccountManager::accountRemoved, reply, [reply, uuid = account->uuid()](OCC::AccountState *state) {
                if (state->account()->uuid() == uuid) {
                    reply->abort();
                }
            });
            connect(reply, &QNetworkReply::finished, reply, [reply, promise = std::move(promise)]() mutable {
                if (reply->error() == QNetworkReply::NoError) {
                    promise.addResult(reply->readAll());
                }
                promise.finish();
                reply->deleteLater();
            });
        },
        Qt::QueuedConnection);
}

void AsyncImageResponse::processImageData(const QByteArray &imageData)
{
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
