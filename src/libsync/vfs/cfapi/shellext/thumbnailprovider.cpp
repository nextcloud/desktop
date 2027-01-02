/*
 * SPDX-FileCopyrightText: 2022 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

//  global compilation flag configuring windows sdk headers
//  preventing inclusion of min and max macros clashing with <limits>
#define NOMINMAX 1

//  override byte to prevent clashes with <cstddef>
#define byte win_byte_override

#include <Windows.h> // gdi plus requires Windows.h
// ...includes for other windows header that may use byte...

//  Define min max macros required by GDI+ headers.
#ifndef max
#define max(a, b) (((a) > (b)) ? (a) : (b))
#else
#error max macro is already defined
#endif
#ifndef min
#define min(a, b) (((a) < (b)) ? (a) : (b))
#else
#error min macro is already defined
#endif

#include <gdiplus.h>

//  Undefine min max macros so they won't collide with <limits> header content.
#undef min
#undef max

//  Undefine byte macros so it won't collide with <cstddef> header content.
#undef byte

#include "thumbnailprovider.h"
#include <QSize>
#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <shlwapi.h>

extern long dllObjectsCount;

namespace
{
class GdiplusSessionGuard
{
public:
    GdiplusSessionGuard()
    {
        auto lock = std::lock_guard<std::mutex>{_mutex};
        if (_refCount == 0) {
            auto startupInput = Gdiplus::GdiplusStartupInput{};
            if (Gdiplus::GdiplusStartup(&_token, &startupInput, nullptr) != Gdiplus::Status::Ok) {
                return;
            }
        }
        ++_refCount;
        _valid = true;
    }

    ~GdiplusSessionGuard()
    {
        if (!_valid) {
            return;
        }
        auto lock = std::lock_guard<std::mutex>{_mutex};
        if (_refCount > 0 && --_refCount == 0) {
            Gdiplus::GdiplusShutdown(_token);
            _token = 0;
        }
    }

    GdiplusSessionGuard(const GdiplusSessionGuard &) = delete;
    GdiplusSessionGuard &operator=(const GdiplusSessionGuard &) = delete;

    [[nodiscard]] bool isValid() const
    {
        return _valid;
    }

private:
    static std::mutex _mutex;
    static std::size_t _refCount;
    static ULONG_PTR _token;
    bool _valid = false;
};

std::mutex GdiplusSessionGuard::_mutex;
std::size_t GdiplusSessionGuard::_refCount = 0;
ULONG_PTR GdiplusSessionGuard::_token = 0;

struct ComReleaseDeleter {
    void operator()(IUnknown *ptr) const
    {
        if (ptr) {
            ptr->Release();
        }
    }
};

struct CoTaskMemDeleter {
    void operator()(void *ptr) const
    {
        if (ptr) {
            ::CoTaskMemFree(ptr);
        }
    }
};
}

namespace VfsShellExtensions
{

std::pair<HBITMAP, WTS_ALPHATYPE> hBitmapAndAlphaTypeFromData(const QByteArray &thumbnailData, UINT maxDimension)
{
    constexpr auto maxSourceDimension = UINT{8192};
    constexpr auto maxSourcePixels = std::uint64_t{32} * 1024 * 1024;
    constexpr auto hardMaxDibDimension = UINT{2048};

    if (thumbnailData.isEmpty()) {
        return {nullptr, WTSAT_UNKNOWN};
    }

    const auto gdiplusSession = GdiplusSessionGuard{};
    if (!gdiplusSession.isValid()) {
        return {nullptr, WTSAT_UNKNOWN};
    }

    const auto stream = std::unique_ptr<IStream, ComReleaseDeleter>{
        ::SHCreateMemStream(reinterpret_cast<const BYTE *>(thumbnailData.constData()), static_cast<UINT>(thumbnailData.size()))};
    if (!stream) {
        return {nullptr, WTSAT_UNKNOWN};
    }

    const auto gdiPlusBitmap = std::unique_ptr<Gdiplus::Bitmap>{Gdiplus::Bitmap::FromStream(stream.get())};
    if (!gdiPlusBitmap || gdiPlusBitmap->GetLastStatus() != Gdiplus::Status::Ok) {
        return {nullptr, WTSAT_UNKNOWN};
    }

    const auto srcWidth = gdiPlusBitmap->GetWidth();
    const auto srcHeight = gdiPlusBitmap->GetHeight();
    if (srcWidth == 0 || srcHeight == 0 || srcWidth > maxSourceDimension || srcHeight > maxSourceDimension
        || (static_cast<std::uint64_t>(srcWidth) * static_cast<std::uint64_t>(srcHeight)) > maxSourcePixels) {
        return {nullptr, WTSAT_UNKNOWN};
    }

    const auto effectiveMaxDim = (maxDimension > 0) ? std::min(maxDimension, hardMaxDibDimension) : hardMaxDibDimension;
    auto destWidth = srcWidth;
    auto destHeight = srcHeight;
    if (srcWidth > effectiveMaxDim || srcHeight > effectiveMaxDim) {
        if (srcWidth >= srcHeight) {
            destWidth = effectiveMaxDim;
            destHeight = std::max<UINT>(1, static_cast<UINT>((static_cast<std::uint64_t>(srcHeight) * effectiveMaxDim + (srcWidth / 2)) / srcWidth));
        } else {
            destHeight = effectiveMaxDim;
            destWidth = std::max<UINT>(1, static_cast<UINT>((static_cast<std::uint64_t>(srcWidth) * effectiveMaxDim + (srcHeight / 2)) / srcHeight));
        }
    }

    const auto hasAlpha = Gdiplus::IsAlphaPixelFormat(gdiPlusBitmap->GetPixelFormat());

    auto scaledBitmap = std::unique_ptr<Gdiplus::Bitmap>{};
    auto *sourceForCopy = gdiPlusBitmap.get();
    if (destWidth != srcWidth || destHeight != srcHeight) {
        scaledBitmap = std::make_unique<Gdiplus::Bitmap>(static_cast<INT>(destWidth), static_cast<INT>(destHeight), PixelFormat32bppPARGB);
        if (!scaledBitmap || scaledBitmap->GetLastStatus() != Gdiplus::Status::Ok) {
            return {nullptr, WTSAT_UNKNOWN};
        }
        auto graphics = Gdiplus::Graphics{scaledBitmap.get()};
        graphics.SetCompositingMode(Gdiplus::CompositingModeSourceCopy);
        graphics.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic);
        graphics.SetPixelOffsetMode(Gdiplus::PixelOffsetModeHighQuality);
        graphics.Clear(Gdiplus::Color(0, 0, 0, 0));
        if (graphics.DrawImage(gdiPlusBitmap.get(), 0, 0, static_cast<INT>(destWidth), static_cast<INT>(destHeight)) != Gdiplus::Status::Ok) {
            return {nullptr, WTSAT_UNKNOWN};
        }
        sourceForCopy = scaledBitmap.get();
    }

    auto bmi = BITMAPINFO{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = static_cast<LONG>(destWidth);
    bmi.bmiHeader.biHeight = -static_cast<LONG>(destHeight); // Top-down 32-bit DIB
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    void *dibBits = nullptr;
    auto *const hBitmap = ::CreateDIBSection(nullptr, &bmi, DIB_RGB_COLORS, &dibBits, nullptr, 0);
    if (!hBitmap || !dibBits) {
        if (hBitmap) {
            ::DeleteObject(hBitmap);
        }
        return {nullptr, WTSAT_UNKNOWN};
    }

    // Export premultiplied 32-bit BGRA for Windows GDI/Shell per-pixel alpha blending.
    const auto rect = Gdiplus::Rect{0, 0, static_cast<INT>(destWidth), static_cast<INT>(destHeight)};
    auto bitmapData = Gdiplus::BitmapData{};
    if (sourceForCopy->LockBits(&rect, Gdiplus::ImageLockModeRead, PixelFormat32bppPARGB, &bitmapData) != Gdiplus::Status::Ok) {
        ::DeleteObject(hBitmap);
        return {nullptr, WTSAT_UNKNOWN};
    }

    const auto rowBytes = static_cast<std::size_t>(destWidth) * 4;
    auto *dest = static_cast<BYTE *>(dibBits);
    const auto *src = static_cast<const BYTE *>(bitmapData.Scan0);
    for (auto y = UINT{0}; y < destHeight; ++y) {
        std::memcpy(dest + static_cast<std::size_t>(y) * rowBytes, src + static_cast<std::ptrdiff_t>(y) * bitmapData.Stride, rowBytes);
    }
    sourceForCopy->UnlockBits(&bitmapData);

    return {hBitmap, hasAlpha ? WTSAT_ARGB : WTSAT_RGB};
}

ThumbnailProvider::ThumbnailProvider()
    : _referenceCount(1)
{
    InterlockedIncrement(&dllObjectsCount);
}

ThumbnailProvider::~ThumbnailProvider()
{
    InterlockedDecrement(&dllObjectsCount);
}
IFACEMETHODIMP ThumbnailProvider::QueryInterface(REFIID riid, void **ppv)
{
    static const QITAB qit[] = {
        QITABENT(ThumbnailProvider, IInitializeWithItem),
        QITABENT(ThumbnailProvider, IThumbnailProvider),
        {0},
    };
    return QISearch(this, qit, riid, ppv);
}

IFACEMETHODIMP_(ULONG) ThumbnailProvider::AddRef()
{
    return InterlockedIncrement(&_referenceCount);
}

IFACEMETHODIMP_(ULONG) ThumbnailProvider::Release()
{
    const auto refCount = InterlockedDecrement(&_referenceCount);
    if (refCount == 0) {
        delete this;
    }
    return refCount;
}

IFACEMETHODIMP ThumbnailProvider::Initialize(_In_ IShellItem *item, _In_ DWORD mode)
{
    Q_UNUSED(mode);

    if (!item) {
        return E_INVALIDARG;
    }

    auto lock = std::lock_guard<std::mutex>{_initMutex};
    if (_initialized) {
        return HRESULT_FROM_WIN32(ERROR_ALREADY_INITIALIZED);
    }

    SFGAOF attributes = 0;
    const auto attrHr = item->GetAttributes(SFGAO_FOLDER | SFGAO_STREAM, &attributes);
    // Real directories have SFGAO_FOLDER without SFGAO_STREAM (unlike .zip archives).
    if (SUCCEEDED(attrHr) && ((attributes & (SFGAO_FOLDER | SFGAO_STREAM)) == SFGAO_FOLDER)) {
        _isFolder = true;
        _shellItemPath.clear();
        _initialized = true;
        return S_OK;
    }

    LPWSTR rawName = nullptr;
    const auto hresult = item->GetDisplayName(SIGDN_FILESYSPATH, &rawName);
    const auto pszName = std::unique_ptr<wchar_t, CoTaskMemDeleter>{rawName};
    if (FAILED(hresult)) {
        return hresult;
    }

    _shellItemPath = QString::fromWCharArray(pszName.get());
    _isFolder = false;
    _initialized = true;

    return S_OK;
}

IFACEMETHODIMP ThumbnailProvider::GetThumbnail(_In_ UINT cx, _Out_ HBITMAP *bitmap, _Out_ WTS_ALPHATYPE *alphaType)
{
    if (!bitmap || !alphaType) {
        return E_POINTER;
    }

    *bitmap = nullptr;
    *alphaType = WTSAT_UNKNOWN;

    auto shellItemPath = QString{};
    auto isFolder = false;
    auto initialized = false;
    {
        auto lock = std::lock_guard<std::mutex>{_initMutex};
        initialized = _initialized;
        isFolder = _isFolder;
        shellItemPath = _shellItemPath;
    }

    if (!initialized || isFolder || shellItemPath.isEmpty()) {
        return WTS_E_FAILEDEXTRACTION;
    }

    auto thumbnailProviderIpc = ThumbnailProviderIpc{};
    const auto thumbnailDataReceived = thumbnailProviderIpc.fetchThumbnailForFile(shellItemPath, QSize(cx, cx));

    if (thumbnailDataReceived.isEmpty()) {
        return E_FAIL;
    }

    const auto bitmapAndAlphaType = hBitmapAndAlphaTypeFromData(thumbnailDataReceived, cx);
    if (!bitmapAndAlphaType.first) {
        return E_FAIL;
    }
    *bitmap = bitmapAndAlphaType.first;
    *alphaType = bitmapAndAlphaType.second;

    return S_OK;
}
}
