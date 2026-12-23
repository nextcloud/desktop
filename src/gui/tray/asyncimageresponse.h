/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QFileIconProvider>
#include <QImage>
#include <QQuickImageProvider>

class AsyncImageResponse : public QQuickImageResponse
{
public:
    AsyncImageResponse(const QString &id, const QSize &requestedSize);
    void setImageAndEmitFinished(const QImage &image = {});
    [[nodiscard]] QQuickTextureFactory *textureFactory() const override;

private:
    void processNextImage();
    void requestFilePreview(const QString &imagePath);
    void processImageData(const QByteArray &imageData);

    QImage _image;
    QStringList _imagePaths;
    QSize _requestedImageSize;
    QColor _svgRecolor;
    QFileIconProvider _fileIconProvider;
    int _index = 0;
};
