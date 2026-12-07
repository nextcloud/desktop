//  SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
//  SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
import NextcloudCapabilitiesKit
import NextcloudFileProviderKit
import NextcloudKit

let mockCapabilities = ##"""
{
  "ocs": {
    "meta": {
      "status": "ok",
      "statuscode": 100,
      "message": "OK",
      "totalitems": "",
      "itemsperpage": ""
    },
    "data": {
      "version": {
        "major": 28,
        "minor": 0,
        "micro": 4,
        "string": "28.0.4",
        "edition": "",
        "extendedSupport": false
      },
      "capabilities": {
        "core": {
          "pollinterval": 60,
          "webdav-root": "remote.php/webdav",
          "reference-api": true,
          "reference-regex": "(\\s|\\n|^)(https?:\\/\\/)((?:[-A-Z0-9+_]+\\.)+[-A-Z]+(?:\\/[-A-Z0-9+&@#%?=~_|!:,.;()]*)*)(\\s|\\n|$)"
        },
        "bruteforce": {
          "delay": 0,
          "allow-listed": false
        },
        "files": {
          "bigfilechunking": true,
          "blacklisted_files": [
            ".htaccess"
          ],
          "chunked_upload": {
            "max_size": 367001600,
            "max_parallel_count": 5
          },
          "directEditing": {
            "url": "https://mock.nc.com/ocs/v2.php/apps/files/api/v1/directEditing",
            "etag": "c748e8fc588b54fc5af38c4481a19d20",
            "supportsFileId": true
          },
          "locking": "1.0",
          "comments": true,
          "undelete": true,
          "versioning": true,
          "version_labeling": true,
          "version_deletion": true
        },
        "activity": {
          "apiv2": [
            "filters",
            "filters-api",
            "previews",
            "rich-strings"
          ]
        },
        "circles": {
          "version": "28.0.0",
          "status": {
            "globalScale": false
          },
          "settings": {
            "frontendEnabled": true,
            "allowedCircles": 262143,
            "allowedUserTypes": 31,
            "membersLimit": -1
          },
          "circle": {
            "constants": {
              "flags": {
                "1": "Single",
                "2": "Personal",
                "4": "System",
                "8": "Visible",
                "16": "Open",
                "32": "Invite",
                "64": "Join Request",
                "128": "Friends",
                "256": "Password Protected",
                "512": "No Owner",
                "1024": "Hidden",
                "2048": "Backend",
                "4096": "Local",
                "8192": "Root",
                "16384": "Circle Invite",
                "32768": "Federated",
                "65536": "Mount point"
              },
              "source": {
                "core": {
                  "1": "Nextcloud Account",
                  "2": "Nextcloud Group",
                  "4": "Email Address",
                  "8": "Contact",
                  "16": "Circle",
                  "10000": "Nextcloud App"
                },
                "extra": {
                  "10001": "Circles App",
                  "10002": "Admin Command Line"
                }
              }
            },
            "config": {
              "coreFlags": [
                1,
                2,
                4
              ],
              "systemFlags": [
                512,
                1024,
                2048
              ]
            }
          },
          "member": {
            "constants": {
              "level": {
                "1": "Member",
                "4": "Moderator",
                "8": "Admin",
                "9": "Owner"
              }
            },
            "type": {
              "0": "single",
              "1": "user",
              "2": "group",
              "4": "mail",
              "8": "contact",
              "16": "circle",
              "10000": "app"
            }
          }
        },
        "ocm": {
          "enabled": true,
          "apiVersion": "1.0-proposal1",
          "endPoint": "https://mock.nc.com/ocm",
          "resourceTypes": [
            {
              "name": "file",
              "shareTypes": [
                "user",
                "group"
              ],
              "protocols": {
                "webdav": "/public.php/webdav/"
              }
            }
          ]
        },
        "dav": {
          "chunking": "1.0",
          "bulkupload": "1.0"
        },
        "deck": {
          "version": "1.12.2",
          "canCreateBoards": true,
          "apiVersions": [
            "1.0",
            "1.1"
          ]
        },
        "files_sharing": {
          "api_enabled": true,
          "public": {
            "enabled": true,
            "password": {
              "enforced": false,
              "askForOptionalPassword": false
            },
            "expire_date": {
              "enabled": true,
              "days": 7,
              "enforced": true
            },
            "multiple_links": true,
            "expire_date_internal": {
              "enabled": false
            },
            "expire_date_remote": {
              "enabled": false
            },
            "send_mail": false,
            "upload": true,
            "upload_files_drop": true
          },
          "resharing": true,
          "user": {
            "send_mail": false,
            "expire_date": {
              "enabled": true
            }
          },
          "group_sharing": true,
          "group": {
            "enabled": true,
            "expire_date": {
              "enabled": true
            }
          },
          "default_permissions": 31,
          "federation": {
            "outgoing": true,
            "incoming": true,
            "expire_date": {
              "enabled": true
            },
            "expire_date_supported": {
              "enabled": true
            }
          },
          "sharee": {
            "query_lookup_default": false,
            "always_show_unique": true
          },
          "sharebymail": {
            "enabled": true,
            "send_password_by_mail": true,
            "upload_files_drop": {
              "enabled": true
            },
            "password": {
              "enabled": true,
              "enforced": false
            },
            "expire_date": {
              "enabled": true,
              "enforced": true
            }
          }
        },
        "fulltextsearch": {
          "remote": true,
          "providers": [
            {
              "id": "deck",
              "name": "Deck"
            },
            {
              "id": "files",
              "name": "Files"
            }
          ]
        },
        "notes": {
          "api_version": [
            "0.2",
            "1.3"
          ],
          "version": "4.9.4"
        },
        "notifications": {
          "ocs-endpoints": [
            "list",
            "get",
            "delete",
            "delete-all",
            "icons",
            "rich-strings",
            "action-web",
            "user-status",
            "exists"
          ],
          "push": [
            "devices",
            "object-data",
            "delete"
          ],
          "admin-notifications": [
            "ocs",
            "cli"
          ]
        },
        "notify_push": {
          "type": [
            "files",
            "activities",
            "notifications"
          ],
          "endpoints": {
            "websocket": "wss://mock.nc.com/push/ws",
            "pre_auth": "https://mock.nc.com/apps/notify_push/pre_auth"
          }
        },
        "password_policy": {
          "minLength": 10,
          "enforceNonCommonPassword": true,
          "enforceNumericCharacters": false,
          "enforceSpecialCharacters": false,
          "enforceUpperLowerCase": false,
          "api": {
            "generate": "https://mock.nc.com/ocs/v2.php/apps/password_policy/api/v1/generate",
            "validate": "https://mock.nc.com/ocs/v2.php/apps/password_policy/api/v1/validate"
          }
        },
        "provisioning_api": {
          "version": "1.18.0",
          "AccountPropertyScopesVersion": 2,
          "AccountPropertyScopesFederatedEnabled": true,
          "AccountPropertyScopesPublishedEnabled": true
        },
        "richdocuments": {
          "version": "8.3.4",
          "mimetypes": [
            "application/vnd.oasis.opendocument.text",
            "application/vnd.oasis.opendocument.spreadsheet",
            "application/vnd.oasis.opendocument.graphics",
            "application/vnd.oasis.opendocument.presentation",
            "application/vnd.oasis.opendocument.text-flat-xml",
            "application/vnd.oasis.opendocument.spreadsheet-flat-xml",
            "application/vnd.oasis.opendocument.graphics-flat-xml",
            "application/vnd.oasis.opendocument.presentation-flat-xml",
            "application/vnd.lotus-wordpro",
            "application/vnd.visio",
            "application/vnd.ms-visio.drawing",
            "application/vnd.wordperfect",
            "application/rtf",
            "text/rtf",
            "application/msonenote",
            "application/msword",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.template",
            "application/vnd.ms-word.document.macroEnabled.12",
            "application/vnd.ms-word.template.macroEnabled.12",
            "application/vnd.ms-excel",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.template",
            "application/vnd.ms-excel.sheet.macroEnabled.12",
            "application/vnd.ms-excel.template.macroEnabled.12",
            "application/vnd.ms-excel.addin.macroEnabled.12",
            "application/vnd.ms-excel.sheet.binary.macroEnabled.12",
            "application/vnd.ms-powerpoint",
            "application/vnd.openxmlformats-officedocument.presentationml.presentation",
            "application/vnd.openxmlformats-officedocument.presentationml.template",
            "application/vnd.openxmlformats-officedocument.presentationml.slideshow",
            "application/vnd.ms-powerpoint.addin.macroEnabled.12",
            "application/vnd.ms-powerpoint.presentation.macroEnabled.12",
            "application/vnd.ms-powerpoint.template.macroEnabled.12",
            "application/vnd.ms-powerpoint.slideshow.macroEnabled.12",
            "text/csv"
          ],
          "mimetypesNoDefaultOpen": [
            "image/svg+xml",
            "application/pdf",
            "text/plain",
            "text/spreadsheet"
          ],
          "mimetypesSecureView": [],
          "collabora": {
            "convert-to": {
              "available": true,
              "endpoint": "/cool/convert-to"
            },
            "hasMobileSupport": true,
            "hasProxyPrefix": false,
            "hasTemplateSaveAs": false,
            "hasTemplateSource": true,
            "hasWASMSupport": false,
            "hasZoteroSupport": true,
            "productName": "Collabora Online Development Edition",
            "productVersion": "23.05.10.1",
            "productVersionHash": "baa6eef",
            "serverId": "8bee4df3"
          },
          "direct_editing": true,
          "templates": true,
          "productName": "Nextcloud Office",
          "editonline_endpoint": "https://mock.nc.com/apps/richdocuments/editonline",
          "config": {
            "wopi_url": "https://mock.nc.com/",
            "public_wopi_url": "https://mock.nc.com",
            "wopi_callback_url": "",
            "disable_certificate_verification": null,
            "edit_groups": null,
            "use_groups": null,
            "doc_format": null,
            "timeout": 15
          }
        },
        "spreed": {
          "features": [
            "audio",
            "video",
            "chat-v2",
            "conversation-v4",
            "guest-signaling",
            "empty-group-room",
            "guest-display-names",
            "multi-room-users",
            "favorites",
            "last-room-activity",
            "no-ping",
            "system-messages",
            "delete-messages",
            "mention-flag",
            "in-call-flags",
            "conversation-call-flags",
            "notification-levels",
            "invite-groups-and-mails",
            "locked-one-to-one-rooms",
            "read-only-rooms",
            "listable-rooms",
            "chat-read-marker",
            "chat-unread",
            "webinary-lobby",
            "start-call-flag",
            "chat-replies",
            "circles-support",
            "force-mute",
            "sip-support",
            "sip-support-nopin",
            "chat-read-status",
            "phonebook-search",
            "raise-hand",
            "room-description",
            "rich-object-sharing",
            "temp-user-avatar-api",
            "geo-location-sharing",
            "voice-message-sharing",
            "signaling-v3",
            "publishing-permissions",
            "clear-history",
            "direct-mention-flag",
            "notification-calls",
            "conversation-permissions",
            "rich-object-list-media",
            "rich-object-delete",
            "unified-search",
            "chat-permission",
            "silent-send",
            "silent-call",
            "send-call-notification",
            "talk-polls",
            "breakout-rooms-v1",
            "recording-v1",
            "avatar",
            "chat-get-context",
            "single-conversation-status",
            "chat-keep-notifications",
            "typing-privacy",
            "remind-me-later",
            "bots-v1",
            "markdown-messages",
            "media-caption",
            "session-state",
            "note-to-self",
            "recording-consent",
            "sip-support-dialout",
            "message-expiration",
            "reactions",
            "chat-reference-id"
          ],
          "config": {
            "attachments": {
              "allowed": true,
              "folder": "/Talk"
            },
            "call": {
              "enabled": true,
              "breakout-rooms": true,
              "recording": false,
              "recording-consent": 0,
              "supported-reactions": [
                "❤️",
                "🎉",
                "👏",
                "👍",
                "👎",
                "😂",
                "🤩",
                "🤔",
                "😲",
                "😥"
              ],
              "sip-enabled": false,
              "sip-dialout-enabled": false,
              "predefined-backgrounds": [
                "1_office.jpg",
                "2_home.jpg",
                "3_abstract.jpg",
                "4_beach.jpg",
                "5_park.jpg",
                "6_theater.jpg",
                "7_library.jpg",
                "8_space_station.jpg"
              ],
              "can-upload-background": true,
              "can-enable-sip": true
            },
            "chat": {
              "max-length": 32000,
              "read-privacy": 0,
              "has-translation-providers": false,
              "typing-privacy": 0
            },
            "conversations": {
              "can-create": true
            },
            "previews": {
              "max-gif-size": 3145728
            },
            "signaling": {
              "session-ping-limit": 200,
              "hello-v2-token-key": "-----BEGIN PUBLIC KEY-----\nMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAECOu2NBMo4juGx6hHNIGa550gGaxN\nzqe/TPxsX3QRjCrkyvdQaltjuRt/9PddhpbMxcJSzwVLqZRVHylfllD8pg==\n-----END PUBLIC KEY-----\n"
            }
          },
          "version": "18.0.7"
        },
        "systemtags": {
          "enabled": true
        },
        "theming": {
          "name": "Nextcloud",
          "url": "https://nextcloud.com",
          "slogan": "a safe home for all your data",
          "color": "#6ea68f",
          "color-text": "#000000",
          "color-element": "#6ea68f",
          "color-element-bright": "#6ea68f",
          "color-element-dark": "#6ea68f",
          "logo": "https://mock.nc.com/core/img/logo/logo.svg?v=1",
          "background": "#6ea68f",
          "background-plain": true,
          "background-default": true,
          "logoheader": "https://mock.nc.com/core/img/logo/logo.svg?v=1",
          "favicon": "https://mock.nc.com/core/img/logo/logo.svg?v=1"
        },
        "user_status": {
          "enabled": true,
          "restore": true,
          "supports_emoji": true
        },
        "weather_status": {
          "enabled": true
        }
      }
    }
  }
}
"""##

public class MockRemoteInterface: RemoteInterface, @unchecked Sendable {
    ///
    /// `RemoteInterface` makes it necessary to bypass its API to fully register a mocked account object.
    ///
    /// Use ``injectMock(_:)`` to add a new one.
    ///
    public var mockedAccounts = [String: Account]()

    public var capabilities = mockCapabilities
    public var rootItem: MockRemoteItem?
    public var delegate: (any NextcloudKitDelegate)?
    public var rootTrashItem: MockRemoteItem?
    public var currentChunks: [String: [RemoteFileChunk]] = [:]
    public var completedChunkTransferSize: [String: Int64] = [:]

    /// Limits completion callbacks to simulate an interrupted chunk upload.
    public var chunkUploadCompletedChunkCount: Int?

    public var chunkPreparationHandler: (@Sendable () async -> Void)?
    public var chunkPreparationError: NKError?
    public var chunkTransferError: NKError?
    public var chunkAssemblyHandler: (@Sendable () async -> Void)?
    public var uploadHandler: (@Sendable () async -> Void)?
    public var uploadCompletionHandler: (@Sendable () async -> Void)?
    public var uploadRequest: UploadRequest?
    public var uploadTask: URLSessionTask?
    public private(set) var uploadOperationCount = 0

    public var downloadHandler: (@Sendable () async -> Void)?
    public var downloadCompletionHandler: (@Sendable () async -> Void)?
    public var downloadRequest: DownloadRequest?
    public var downloadTask: URLSessionTask?
    public var downloadError: NKError?
    public var conditionalDownloadStatusCode = 200
    public private(set) var downloadOperationCount = 0
    public private(set) var downloadDestinationURL: URL?
    public private(set) var lastDownloadIfMatchHeader: String?
    public var thumbnailHandler: (@Sendable (URL, @Sendable @escaping (URLSessionTask) -> Void) async -> Void)?
    public var thumbnailCompletionHandler: (@Sendable () -> Void)?
    public var thumbnailData: Data?
    public var thumbnailError: NKError?
    public var capabilitiesHandler: (@Sendable (Account, @Sendable @escaping (URLSessionTask) -> Void) async -> Void)?

    /// Overrides the directory where chunked uploads create their local chunk files.
    public var chunkUploadDirectory: URL?

    /// Parent of the default local chunk directories, unique per instance so parallel tests never share chunk files.
    public let chunkUploadBaseDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    /// Maps chunk upload identifiers to the directories used for their local chunk files.
    public var chunkUploadDirectories: [String: URL] = [:]

    /// When `false`, chunked uploads return no directory so cleanup uses `removeLocalChunks`.
    public var returnsChunkUploadDirectory = true

    /// When set, local chunk removal fails with this error.
    public var removeLocalChunksError: (any Error)?
    public var pagination: Bool
    public var expectedEnumerationPaginationTokens: [String: String] = [:]
    public var forceNextPageOnLastContentPage: Bool = false
    /// When `true`, the default, pages requested with a token answer without `X-NC-Paginate-Token` and keep accepting that token, like servers that serve follow-up pages from their cache. The pages are still cut from the live tree, not from a snapshot taken with the first page.
    /// When `false`, every follow-up page, the last included, comes with a new token and the total, like a server whose cache misses and which lists the directory again for every page.
    public var omitsTokenOnFollowUpPages = true
    /// When `true`, pages requested with a token are cut from the listing which issued the token, like the result set the server caches for it, instead of from the live tree. A server which lists the directory again for a follow-up page (`omitsTokenOnFollowUpPages` set to `false`) caches that listing instead.
    public var servesFollowUpPagesFromTheFirstListing = false
    /// The number of reads carrying a pagination token still to be answered with status 500, like a server whose pagination cache lost rows of a listing.
    public var failingTokenReads = 0
    private var firstPageListings: [String: [NKFile]] = [:]

    /// When set, stop sending pagination headers once this many pages have been served, although children the
    /// server counted in its own total remain unsent. Models a listing which ends early: the client sees a response
    /// with no next page, indistinguishable from a complete one unless it checks what it was given. `PaginatePlugin`
    /// itself always sends `X-NC-Paginate` on a follow-up page.
    public var paginationPageLimit: Int?

    /// When set, pages from this index on answer with success but carry no entry and no pagination headers, as NextcloudKit
    /// reads a response which is no WebDAV listing, such as a proxy's login page served with status 200.
    public var answersWithoutEntriesFromPage: Int?

    private let readOperationCountLock = NSLock()
    private var lockedReadOperationCount = 0
    private var lockedPaginatedReadTokens: [String?] = []

    /// The number of read operations performed, safe to read while reads run concurrently.
    public var readOperationCount: Int {
        readOperationCountLock.withLock { lockedReadOperationCount }
    }

    /// The pagination token of every paginated read in the order of the reads, `nil` for a read without one.
    public var paginatedReadTokens: [String?] {
        readOperationCountLock.withLock { lockedPaginatedReadTokens }
    }

    private let inFlightEnumerationsLock = NSLock()
    private var lockedInFlightEnumerations = 0
    private var lockedPeakInFlightEnumerations = 0

    /// The most enumerations this interface ever had in flight at once, for a caller which reads several at a time.
    public var peakInFlightEnumerations: Int {
        inFlightEnumerationsLock.withLock { lockedPeakInFlightEnumerations }
    }

    /// When non-nil, the upload mock truncates the modification date returned to
    /// the caller to this precision (in seconds) — simulating Nextcloud's
    /// `Last-Modified` IMF-fixdate, which is second-precision even when we sent
    /// `X-OC-Mtime` with sub-second precision. The stored server-side mtime
    /// stays precise; only the response value is degraded. `nil` keeps the
    /// echo-back behaviour every existing test relies on.
    public var uploadResponseMtimeTruncation: TimeInterval?

    /// When `true`, the upload mock returns `nil` for the response date,
    /// exercising the locally-known-mtime fallback in the production code.
    public var uploadReturnsNilDate: Bool = false

    public var uploadResponseOcId: String?
    public var enforceUploadIfMatch = true

    /// When set, every upload call returns this error immediately without touching the mock tree.
    /// Use this to simulate server-side upload rejections (e.g. 404 path gone, 507 quota).
    public var uploadError: NKError?
    public var omitUploadETag = false
    /// Server ETag assigned to the saved file after the write preconditions pass.
    public var uploadCommittedETag: String?
    public var uploadResponseETag: String?

    /// Simulates a failure receiving the reply after the server saved the upload.
    public var uploadReplyError: NKError?

    public var uploadIdentifierOverride: String?

    /// When set, every upload and assembly stores its contents in the mock tree and then returns this error, as when the response to a successful upload is lost.
    public var uploadResponseError: NKError?

    /// Files staged in the upload area and not yet assembled, by staging folder, with the destination they were staged for. Clearing an entry acts like the server removing an expired upload folder.
    public var stagedUploads: [String: (data: Data, remotePath: String)] = [:]

    /// Staging and assembly requests in their order, as `stage <remote path>` and `assemble <remote path>`.
    public private(set) var stagingLog: [String] = []

    /// When set, every assembly returns this error without placing the staged file.
    public var assemblyError: NKError?

    /// When set, every delete call returns this error immediately without touching the mock tree.
    /// Use this to simulate an already-missing remote item.
    public var deleteError: NKError?

    /// The remote path supplied to the most recent delete call.
    public private(set) var lastDeleteRemotePath: String?
    public private(set) var lastDeleteIfMatchHeader: String?

    /// The source path of the most recent move request.
    public private(set) var lastMoveRemotePathSource: String?
    public private(set) var lastMoveIfMatchHeader: String?

    /// When set, trash listings return this error without reading the mock trash tree.
    public var trashListingError: NKError?

    /// Optional hook invoked after a delete path is captured and before the mock applies it.
    public var deleteCallHandler: (() -> Void)?

    public private(set) var lastCapabilitiesRequestOptions: NKRequestOptions?

    /// Records the `If-Match` header the most recent upload call carried (nil if none).
    /// Lets tests assert the optimistic-concurrency precondition was sent, and with
    /// which etag. Captured before any injected `uploadError` short-circuit.
    public var lastUploadIfMatchHeader: String?

    /// Records the create-only precondition on the most recent upload.
    public var lastUploadIfNoneMatchHeader: String?

    public private(set) var lastUploadChecksumHeader: String?

    /// Records the WebDAV `If` header the most recent upload call carried (nil if none).
    public var lastUploadIfHeader: String?

    /// The destination policy supplied to the most recent chunked upload.
    public private(set) var lastChunkedUploadOverwrite: Bool?
    public private(set) var lastChunkedUploadDestinationEtag: String?
    public private(set) var chunkUploadOperationCount = 0
    public private(set) var lastChunkUploadChecksumHeader: String?
    public private(set) var lastChunkAssemblyChecksum: String?

    /// Lock information returned by lock and unlock requests.
    public var lockUnlockResult: NKLock?

    /// When set, every lock or unlock call throws this error without changing the mock item.
    public var lockUnlockError: NKError?

    public var enumerateHandler: (@Sendable () async -> Void)?

    /// Handler to track enumerate calls
    public var enumerateCallHandler: ((String, EnumerateDepth, Bool, [String], Data?, Account, NKRequestOptions, @escaping (URLSessionTask) -> Void) -> Void)?

    /// Test hook: force `enumerate` to fail for remote paths ending with a given suffix, returning the
    /// associated error instead of reading the mock tree. Lets tests reproduce a working-set scan in
    /// which one folder's PROPFIND fails (e.g. a large container timing out) while the rest succeed.
    /// `.success` answers with a successful response which lists nothing.
    public var enumerateErrorBySuffix: [String: NKError] = [:]
    public var targetChecksumsByPath: [String: String] = [:]
    public var targetPathsWithoutModificationDate: Set<String> = []
    public var enumerateResponseStatusCode = 200

    /// Test hook: how long a directory read of a path with the given suffix takes before it answers, as a slow server would.
    public var enumerateLatencyBySuffix: [String: Duration] = [:]

    private static let davDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()

    public init(
        account: Account,
        rootItem: MockRemoteItem? = nil,
        rootTrashItem: MockRemoteItem? = nil,
        pagination: Bool = false
    ) {
        mockedAccounts[account.ncKitAccount] = account
        self.rootItem = rootItem
        self.rootTrashItem = rootTrashItem
        self.pagination = pagination
    }

    ///
    /// Use this to register a mocked account object in ``mockedAccounts`` which otherwise cannot be passed through fully with `RemoteInterface`.
    ///
    public func injectMock(_ account: Account) {
        mockedAccounts[account.ncKitAccount] = account
    }

    func sanitisedPath(_ path: String, account: Account) -> String? {
        var sanitisedPath = path
        var filesPath: String
        if sanitisedPath.hasPrefix(account.davFilesUrl) {
            filesPath = account.davFilesUrl
        } else if sanitisedPath.hasPrefix(account.trashUrl) {
            filesPath = account.trashUrl
        } else if let rootItem,
                  rootItem.account == account.ncKitAccount,
                  (sanitisedPath + "/").hasPrefix(rootItem.remotePath + "/")
        {
            filesPath = rootItem.remotePath
        } else {
            print("Invalid files path! Cannot create sanitised path for \(path)")
            return nil
        }

        if sanitisedPath.hasPrefix(filesPath) {
            // Keep the leading slash for root path
            let trimCount = filesPath.last == "/" ? filesPath.count - 1 : filesPath.count
            sanitisedPath = String(sanitisedPath.dropFirst(trimCount))
        } else {
            print("WARNING: Unexpected files path! \(filesPath)")
        }

        if sanitisedPath != "/", sanitisedPath.last == "/" {
            sanitisedPath = String(sanitisedPath.dropLast())
        }
        if sanitisedPath.isEmpty {
            sanitisedPath = "/"
        }
        return sanitisedPath
    }

    func item(remotePath: String, account: String) -> MockRemoteItem? {
        guard let rootItem, !remotePath.isEmpty else {
            print("Invalid root item or remote path, cannot get item in item tree.")
            return nil
        }

        guard let account = mockedAccounts[account] else {
            return nil
        }

        let sanitisedPath = sanitisedPath(remotePath, account: account)

        guard sanitisedPath != "/" else {
            return remotePath.hasPrefix(account.trashUrl) ? rootTrashItem : rootItem
        }

        var pathComponents = sanitisedPath?.components(separatedBy: "/")
        if pathComponents?.first?.isEmpty == true {
            pathComponents?.removeFirst()
        }
        var currentNode = remotePath.hasPrefix(account.trashUrl) ? rootTrashItem : rootItem

        while pathComponents?.isEmpty == false {
            let component = pathComponents?.removeFirst()

            guard component?.isEmpty == false, let nextNode = currentNode?.children.first(where: { $0.name == component }) else {
                return nil
            }

            guard pathComponents?.isEmpty == false else {
                return nextNode // This is the target
            }

            currentNode = nextNode
        }

        return nil
    }

    func parentPath(path: String, account: Account) -> String {
        let sanitisedPath = sanitisedPath(path, account: account)
        var pathComponents = sanitisedPath?.components(separatedBy: "/")
        if pathComponents?.first?.isEmpty == true {
            pathComponents?.removeFirst()
        }
        guard pathComponents?.isEmpty == false else { return "/" }
        pathComponents?.removeLast()
        let rootPath = path.hasPrefix(account.trashUrl) ? account.trashUrl : account.davFilesUrl
        return rootPath + "/" + (pathComponents?.joined(separator: "/") ?? "")
    }

    func parentItem(path: String, account: Account) -> MockRemoteItem? {
        let parentRemotePath = parentPath(path: path, account: account)
        return item(remotePath: parentRemotePath, account: account.ncKitAccount)
    }

    func randomIdentifier() -> String {
        UUID().uuidString
    }

    func name(from path: String) throws -> String {
        guard !path.isEmpty else { throw URLError(.badURL) }

        let sanitisedPath = path.last == "/" ? String(path.dropLast()) : path
        let splitPath = sanitisedPath.split(separator: "/")
        let name = String(splitPath.last!)
        guard !name.isEmpty else { throw URLError(.badURL) }

        return name
    }

    /// The `412` a server answers when a request's `If-Match` or `If-None-Match: *` precondition does not hold for the item at its path. Like the Nextcloud server, it checks no etag for folders, so `If-Match` on a folder always fails.
    static func preconditionFailure(_ options: NKRequestOptions, existingItem: MockRemoteItem?, enforcingIfMatch: Bool = true) -> NKError? {
        let headers = options.customHeader ?? [:]
        let currentETag = existingItem.map { "\"\($0.versionIdentifier)\"" }
        let ifMatchHolds = !enforcingIfMatch || headers["If-Match"].map { currentETag?.utf8.elementsEqual($0.utf8) == true && existingItem?.directory == false } ?? true
        let ifNoneMatchHolds = headers["If-None-Match"] != "*" || existingItem == nil

        guard ifMatchHolds, ifNoneMatchHolds else {
            return NKError(statusCode: 412, fallbackDescription: "Precondition failed.")
        }

        return nil
    }

    /// Like ``preconditionFailure(_:existingItem:)``, for an `If-Match` sent as the tagged `If` header of a chunked upload: the server answers `404` when the named file is gone.
    static func taggedPreconditionFailure(_ options: NKRequestOptions, existingItem: MockRemoteItem?) -> NKError? {
        if options.customHeader?["If-Match"] != nil, existingItem == nil {
            return NKError(statusCode: 404, fallbackDescription: "The file named by the precondition does not exist.")
        }

        return preconditionFailure(options, existingItem: existingItem)
    }

    public func setDelegate(_ delegate: any NextcloudKitDelegate) {
        self.delegate = delegate
    }

    public func createFolder(
        remotePath: String,
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, ocId: String?, date: NSDate?, error: NKError) {
        var itemName: String
        do {
            itemName = try name(from: remotePath)
        } catch {
            return (account.ncKitAccount, nil, nil, .urlError)
        }

        let item = MockRemoteItem(
            identifier: randomIdentifier(),
            name: itemName,
            remotePath: remotePath,
            directory: true,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )
        guard let parent = parentItem(path: remotePath, account: account) else {
            return (account.ncKitAccount, nil, nil, .urlError)
        }

        guard self.item(remotePath: remotePath, account: account.ncKitAccount) == nil else {
            return (account.ncKitAccount, nil, nil, NKError(statusCode: 405, fallbackDescription: "The resource you tried to create already exists"))
        }

        parent.children.append(item)
        item.parent = parent
        return (account.ncKitAccount, item.identifier, item.creationDate as NSDate, .success)
    }

    public func upload(
        remotePath: String,
        localPath: String,
        creationDate: Date? = .init(),
        modificationDate: Date? = .init(),
        account: Account,
        options: NKRequestOptions = .init(),
        requestHandler: @escaping (Alamofire.UploadRequest) -> Void = { _ in },
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in },
        progressHandler _: @escaping (Progress) -> Void = { _ in }
    ) async -> (
        account: String,
        ocId: String?,
        etag: String?,
        date: NSDate?,
        size: Int64,
        response: HTTPURLResponse?,
        remoteError: NKError
    ) {
        uploadOperationCount += 1
        lastUploadIfMatchHeader = options.customHeader?["If-Match"]
        lastUploadIfNoneMatchHeader = options.customHeader?["If-None-Match"]
        lastUploadChecksumHeader = options.customHeader?["OC-Checksum"]
        lastUploadIfHeader = options.customHeader?["If"]

        if let uploadRequest {
            requestHandler(uploadRequest)
        }
        if let uploadTask {
            taskHandler(uploadTask)
        }
        if let uploadHandler {
            await uploadHandler()
            if Task.isCancelled {
                return (account.ncKitAccount, nil, nil, nil, 0, nil, NKError(error: URLError(.cancelled)))
            }
        }

        if let uploadError {
            return (account.ncKitAccount, nil, nil, nil, 0, nil, uploadError)
        }

        var itemName: String
        do {
            itemName = try name(from: remotePath)
            debugPrint("Handling item upload:", itemName)
        } catch {
            return (account.ncKitAccount, nil, nil, nil, 0, nil, .urlError)
        }

        let itemLocalUrl = URL(fileURLWithPath: localPath)
        var itemData: Data
        do {
            itemData = try Data(contentsOf: itemLocalUrl)
            debugPrint("Acquired data:", itemData)
        } catch {
            return (account.ncKitAccount, nil, nil, nil, 0, nil, .urlError)
        }

        guard let parent = parentItem(path: remotePath, account: account) else {
            return (account.ncKitAccount, nil, nil, nil, 0, nil, .urlError)
        }
        debugPrint("Parent is:", parent.remotePath)

        let existingItem = parent.children.first(where: { $0.remotePath == remotePath })
        if let failure = Self.preconditionFailure(options, existingItem: existingItem, enforcingIfMatch: enforceUploadIfMatch) {
            return (account.ncKitAccount, nil, nil, nil, 0, nil, failure)
        }

        let item = store(itemData, named: itemName, at: remotePath, in: parent, replacing: existingItem, newVersion: false, creationDate: creationDate, modificationDate: modificationDate, account: account)

        if let uploadResponseError {
            return (account.ncKitAccount, nil, nil, nil, 0, nil, uploadResponseError)
        }

        if let uploadCommittedETag {
            item.versionIdentifier = uploadCommittedETag
        }
        if let uploadReplyError {
            return (account.ncKitAccount, nil, nil, nil, 0, nil, uploadReplyError)
        }

        let responseDate: NSDate? = {
            if uploadReturnsNilDate {
                return nil
            }
            if let truncation = uploadResponseMtimeTruncation, truncation > 0 {
                let raw = item.modificationDate.timeIntervalSince1970
                let truncated = (raw / truncation).rounded(.down) * truncation
                return Date(timeIntervalSince1970: truncated) as NSDate
            }
            return item.modificationDate as NSDate
        }()

        let identifier = uploadResponseOcId ?? item.identifier
        let etag = omitUploadETag ? nil : uploadResponseETag ?? item.versionIdentifier
        let size = item.size
        await uploadCompletionHandler?()
        return (account.ncKitAccount, identifier, etag, responseDate, size, nil, .success)
    }

    /// Writes `data` over `existingItem`, which keeps its identifier and gets a new version if `newVersion` is set, or into a new item in `parent`.
    private func store(_ data: Data, named name: String, at remotePath: String, in parent: MockRemoteItem, replacing existingItem: MockRemoteItem?, newVersion: Bool, creationDate: Date?, modificationDate: Date?, account: Account) -> MockRemoteItem {
        if let existingItem {
            existingItem.data = data
            existingItem.modificationDate = modificationDate ?? .init()
            if newVersion {
                existingItem.versionIdentifier = UUID().uuidString
            }
            print("Updated item \(existingItem.name)")
            return existingItem
        }

        let item = MockRemoteItem(
            identifier: uploadIdentifierOverride ?? randomIdentifier(),
            name: name,
            remotePath: remotePath,
            creationDate: creationDate ?? .init(),
            modificationDate: modificationDate ?? .init(),
            data: data,
            account: account.ncKitAccount,
            username: account.username,
            userId: account.id,
            serverUrl: account.serverUrl
        )

        parent.children.append(item)
        item.parent = parent
        print("Created item \(item.name)")
        return item
    }

    public func stageChunkedUpload(
        localPath: String,
        remotePath: String,
        remoteChunkStoreFolderName: String,
        chunkSize _: Int,
        remainingChunks _: [RemoteFileChunk],
        account: Account,
        options: NKRequestOptions,
        log _: any FileProviderLogging,
        chunkUploadStartHandler: @escaping ([RemoteFileChunk]) -> Void,
        taskHandler: @escaping (URLSessionTask) -> Void,
        progressHandler _: @escaping (Progress) -> Void,
        chunkUploadCompleteHandler: @escaping (RemoteFileChunk) -> Void
    ) async -> (chunksDirectory: URL?, error: NKError) {
        uploadOperationCount += 1
        stagingLog.append("stage " + remotePath)

        if let uploadTask {
            taskHandler(uploadTask)
        }

        if let uploadHandler {
            await uploadHandler()

            if Task.isCancelled {
                return (nil, NKError(error: URLError(.cancelled)))
            }
        }

        if let uploadError {
            return (nil, uploadError)
        }

        let ifMatch = NKRequestOptions(customHeader: options.customHeader?.filter { $0.key == "If-Match" })

        if let failure = Self.taggedPreconditionFailure(ifMatch, existingItem: item(remotePath: remotePath, account: account.ncKitAccount)) {
            return (nil, failure)
        }

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: localPath)) else {
            return (nil, .urlError)
        }

        let chunk = RemoteFileChunk(fileName: "1", size: Int64(data.count), remoteChunkStoreFolderName: remoteChunkStoreFolderName)
        chunkUploadStartHandler([chunk])
        stagedUploads[remoteChunkStoreFolderName] = (data, remotePath)
        chunkUploadCompleteHandler(chunk)
        return (nil, .success)
    }

    public func assembleChunkedUpload(
        remoteChunkStoreFolderName: String,
        remotePath: String,
        size _: Int64,
        creationDate: Date?,
        modificationDate: Date?,
        account: Account,
        options: NKRequestOptions,
        taskHandler _: @escaping (URLSessionTask) -> Void
    ) async -> (ocId: String?, etag: String?, error: NKError) {
        stagingLog.append("assemble " + remotePath)

        if let assemblyError {
            return (nil, nil, assemblyError)
        }

        guard let staged = stagedUploads[remoteChunkStoreFolderName] else {
            return (nil, nil, NKError(statusCode: 404, fallbackDescription: "No staged upload."))
        }

        guard let itemName = try? name(from: remotePath), let parent = parentItem(path: remotePath, account: account) else {
            return (nil, nil, NKError(statusCode: 409, fallbackDescription: "The parent folder does not exist."))
        }

        let existingItem = parent.children.first { $0.remotePath == remotePath }

        if let failure = Self.taggedPreconditionFailure(options, existingItem: existingItem) {
            return (nil, nil, failure)
        }

        stagedUploads[remoteChunkStoreFolderName] = nil
        let item = store(staged.data, named: itemName, at: remotePath, in: parent, replacing: existingItem, newVersion: true, creationDate: creationDate, modificationDate: modificationDate, account: account)

        if let uploadResponseError {
            return (nil, nil, uploadResponseError)
        }

        return (item.identifier, item.versionIdentifier, .success)
    }

    public func chunkedUpload(
        localPath: String,
        remotePath: String,
        remoteChunkStoreFolderName: String,
        chunkSize: Int,
        remainingChunks: [RemoteFileChunk],
        creationDate: Date?,
        modificationDate: Date?,
        overwrite: Bool = true,
        destinationEtag: String? = nil,
        account: Account,
        options: NKRequestOptions,
        currentNumChunksUpdateHandler _: @escaping (Int) -> Void = { _ in },
        chunkCounter _: @escaping (Int) -> Void = { _ in },
        log _: any FileProviderLogging,
        chunkUploadStartHandler: @escaping ([RemoteFileChunk]) -> Void = { _ in },
        requestHandler _: @escaping (UploadRequest) -> Void = { _ in },
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in },
        progressHandler: @escaping (Progress) -> Void = { _ in },
        assemblyChecksum: @escaping () throws -> String? = { nil },
        chunkUploadCompleteHandler: @escaping (RemoteFileChunk) -> Void = { _ in }
    ) async -> (
        account: String,
        file: NKFile?,
        chunksDirectory: URL?,
        failure: UploadFailure?
    ) {
        chunkUploadOperationCount += 1
        lastChunkedUploadOverwrite = overwrite
        lastChunkedUploadDestinationEtag = destinationEtag
        lastChunkUploadChecksumHeader = options.customHeader?["OC-Checksum"]
        lastChunkAssemblyChecksum = nil
        guard let remoteUrl = URL(string: remotePath) else {
            print("Invalid remote path!")
            return ("", nil, nil, .other(.urlError))
        }

        if let chunkPreparationHandler {
            await chunkPreparationHandler()
            if Task.isCancelled, chunkPreparationError == nil {
                // Match NKCommon.chunkedFile's cancellation error.
                return (account.ncKitAccount, nil, nil, .other(NKError(errorCode: -5, errorDescription: "Chunking was cancelled.")))
            }
        }
        if let chunkPreparationError {
            return (account.ncKitAccount, nil, nil, .other(chunkPreparationError))
        }

        // Create the local chunk directory used by the production adapter and populate it below.
        let fm = FileManager.default
        let tempDirectoryUrl = chunkUploadDirectory ?? chunkUploadBaseDirectory
            .appendingPathComponent(remoteChunkStoreFolderName, isDirectory: true)
        chunkUploadDirectories[remoteChunkStoreFolderName] = tempDirectoryUrl
        try! fm.createDirectory(atPath: tempDirectoryUrl.path, withIntermediateDirectories: true)

        // Access local file and gather metadata
        let localFileData = try! Data(contentsOf: URL(fileURLWithPath: localPath))
        let fileSize = localFileData.count

        var remainingFileSize = fileSize
        let numChunks = Int(ceil(Double(fileSize) / Double(chunkSize)))
        let newChunks = !remainingChunks.isEmpty
            ? remainingChunks
            : (0 ..< numChunks).map { chunkIndex in
                defer { remainingFileSize -= chunkSize }
                return RemoteFileChunk(
                    fileName: String(chunkIndex + 1),
                    size: Int64(min(chunkSize, remainingFileSize)),
                    remoteChunkStoreFolderName: remoteChunkStoreFolderName
                )
            }
        let preexistingChunks = currentChunks[remoteChunkStoreFolderName] ?? []
        let totalChunks = preexistingChunks + newChunks
        currentChunks[remoteChunkStoreFolderName] = totalChunks

        for chunk in newChunks {
            guard let chunkNumber = Int(chunk.fileName), chunkNumber > 0 else { continue }

            let startIndex = (chunkNumber - 1) * chunkSize
            let endIndex = min(startIndex + Int(chunk.size), localFileData.count)
            guard startIndex < endIndex else { continue }

            let chunkData = localFileData.subdata(in: startIndex ..< endIndex)
            try! chunkData.write(to: tempDirectoryUrl.appendingPathComponent(chunk.fileName))
        }

        chunkUploadStartHandler(newChunks)

        if let chunkTransferError {
            return (
                account.ncKitAccount,
                nil,
                returnsChunkUploadDirectory ? tempDirectoryUrl : nil,
                .other(chunkTransferError)
            )
        }

        let completedChunks = chunkUploadCompletedChunkCount.map {
            newChunks.prefix($0)
        } ?? newChunks[...]
        if completedChunks.count == newChunks.count {
            do {
                lastChunkAssemblyChecksum = try assemblyChecksum()
            } catch {
                completedChunks.forEach { chunkUploadCompleteHandler($0) }
                return (
                    account.ncKitAccount,
                    nil,
                    returnsChunkUploadDirectory ? tempDirectoryUrl : nil,
                    .other(error as? NKError ?? NKError(error: error))
                )
            }
        }

        if !overwrite, item(remotePath: remotePath, account: account.ncKitAccount) != nil {
            newChunks.forEach { chunkUploadCompleteHandler($0) }
            return (
                account.ncKitAccount,
                nil,
                returnsChunkUploadDirectory ? tempDirectoryUrl : nil,
                .destinationCollision(NKError(statusCode: 412, fallbackDescription: "Precondition Failed"))
            )
        }

        let assemblyOptions: NKRequestOptions
        if let destinationEtag {
            var headers = options.customHeader ?? [:]
            headers["If-Match"] = "\"\(destinationEtag)\""
            assemblyOptions = NKRequestOptions(customHeader: headers, queue: options.queue)
        } else {
            assemblyOptions = options
        }
        let (_, ocId, etag, date, size, _, remoteError) = await upload(
            remotePath: remotePath,
            localPath: localPath,
            creationDate: creationDate,
            modificationDate: modificationDate,
            account: account,
            options: assemblyOptions,
            taskHandler: taskHandler,
            progressHandler: progressHandler
        )
        completedChunks.forEach { chunkUploadCompleteHandler($0) }
        if let chunkAssemblyHandler {
            await chunkAssemblyHandler()
        }
        print(remainingChunks)
        completedChunkTransferSize[remoteChunkStoreFolderName] =
            remainingChunks.reduce(0) { $0 + $1.size }

        var file = NKFile()
        file.fileName = remoteUrl.lastPathComponent
        file.etag = etag ?? ""
        file.size = size
        file.path = remotePath
        file.ocId = ocId ?? ""
        file.serverUrl = remoteUrl.deletingLastPathComponent().absoluteString
        file.urlBase = account.serverUrl
        file.user = account.username
        file.userId = account.id
        file.account = account.ncKitAccount
        file.creationDate = creationDate ?? Date()
        file.date = date as? Date ?? Date()

        let failure: UploadFailure? = if remoteError == .success {
            nil
        } else if destinationEtag != nil, remoteError.errorCode == 412 {
            .destinationCollision(remoteError)
        } else {
            .other(remoteError)
        }
        return (
            account.ncKitAccount,
            file,
            returnsChunkUploadDirectory ? tempDirectoryUrl : nil,
            failure
        )
    }

    public func removeLocalChunks(remoteChunkStoreFolderName: String) throws {
        if let removeLocalChunksError {
            throw removeLocalChunksError
        }

        let chunksDirectory = chunkUploadDirectories.removeValue(
            forKey: remoteChunkStoreFolderName
        ) ?? chunkUploadBaseDirectory.appendingPathComponent(
            remoteChunkStoreFolderName,
            isDirectory: true
        )

        do {
            try FileManager.default.removeItem(at: chunksDirectory)
        } catch CocoaError.fileNoSuchFile {
            // Nothing remains to clean up.
        }
    }

    public func move(
        remotePathSource: String,
        remotePathDestination: String,
        overwrite: Bool = false,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler _: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, data: Data?, error: NKError) {
        print("Moving \(remotePathSource) to \(remotePathDestination)")
        lastMoveRemotePathSource = remotePathSource
        lastMoveIfMatchHeader = options.customHeader?["If-Match"]

        let isTrashed = remotePathSource.hasPrefix(account.trashUrl)
        let isTrashing = remotePathDestination.hasPrefix(account.trashUrl)
        let isRestoreFromTrash = remotePathDestination.hasPrefix(account.trashRestoreUrl)

        guard !isTrashed || isRestoreFromTrash || isTrashing else {
            print("Illegal moving of trash item into non-restore path \(remotePathDestination)")
            return (account.ncKitAccount, nil, .urlError)
        }

        guard !isRestoreFromTrash || overwrite else {
            print("Cannot restore from trash without overwriting!")
            return (account.ncKitAccount, nil, .urlError)
        }

        guard let sourceItem = item(remotePath: remotePathSource, account: account.ncKitAccount) else {
            print("Could not get item for remote path source\(remotePathSource)")
            return (account.ncKitAccount, nil, NKError(statusCode: 404, fallbackDescription: "Not found"))
        }
        if let ifMatch = lastMoveIfMatchHeader, ifMatch != "\"\(sourceItem.versionIdentifier)\"" {
            return (account.ncKitAccount, nil, NKError(statusCode: 412, fallbackDescription: "Precondition failed"))
        }

        guard !isRestoreFromTrash || sourceItem.trashbinOriginalLocation != nil else {
            print("Cannot restore item from trash, sourceItem has no trashbin original location")
            return (account.ncKitAccount, nil, .urlError)
        }

        if isTrashing {
            sourceItem.identifier = sourceItem.identifier + trashedItemIdSuffix
        }

        sourceItem.name = try! name(from: remotePathDestination)
        sourceItem.parent?.children.removeAll(where: { $0.identifier == sourceItem.identifier })

        // Shadow remotePathDestination and set it to the item's original destination if it is a
        // restore from trash operation
        let remotePathDestination = isRestoreFromTrash && sourceItem.trashbinOriginalLocation != nil
            ? account.davFilesUrl + "/" + sourceItem.trashbinOriginalLocation!
            : remotePathDestination

        guard let destinationParent = parentItem(path: remotePathDestination, account: account) else {
            print("Failed to find destination parent item!")
            return (account.ncKitAccount, nil, .urlError)
        }

        if isRestoreFromTrash {
            sourceItem.identifier =
                sourceItem.identifier.replacingOccurrences(of: trashedItemIdSuffix, with: "")
            sourceItem.name = try! name(from: sourceItem.trashbinOriginalLocation!)
            sourceItem.trashbinOriginalLocation = nil
        }

        let matchingNameChildCount =
            destinationParent.children.count(where: { $0.name == sourceItem.name })

        if !overwrite, matchingNameChildCount > 0 {
            sourceItem.name += " (\(matchingNameChildCount))"
            print("Found conflicting children, renaming file to \(sourceItem.name)")
        } else if overwrite, matchingNameChildCount > 0 {
            print("Found conflicting children, removing all due to overwrite.")
            destinationParent.children.removeAll(where: { $0.name == sourceItem.name })
        }

        sourceItem.parent = destinationParent
        destinationParent.children.append(sourceItem)

        let oldPath = sourceItem.remotePath
        sourceItem.remotePath = destinationParent.remotePath + "/" + sourceItem.name

        print("Moved \(sourceItem.name) to \(remotePathDestination) (isTrashed: \(isTrashing))")

        var children = sourceItem.children

        while !children.isEmpty {
            var nextChildren = [MockRemoteItem]()
            for child in children {
                if isTrashing {
                    if child.remotePath.hasPrefix(account.davFilesUrl) {
                        child.trashbinOriginalLocation = child.remotePath.replacingOccurrences(
                            of: account.davFilesUrl + "/", with: ""
                        )
                        child.identifier = child.identifier + trashedItemIdSuffix
                    }
                } else {
                    child.identifier =
                        child.identifier.replacingOccurrences(of: trashedItemIdSuffix, with: "")
                    child.trashbinOriginalLocation = nil
                }

                let childNewPath =
                    child.remotePath.replacingOccurrences(of: oldPath, with: remotePathDestination)
                print("Updating child path \(child.remotePath) to \(childNewPath)")
                child.remotePath = childNewPath
                nextChildren.append(contentsOf: child.children)
            }
            children = nextChildren
        }

        return (account.ncKitAccount, nil, .success)
    }

    public func downloadAsync(
        serverUrlFileName: Any,
        fileNameLocalPath: String,
        account: String,
        options: NKRequestOptions,
        requestHandler: @escaping (_ request: DownloadRequest) -> Void = { _ in },
        taskHandler: @Sendable @escaping (_ task: URLSessionTask) -> Void = { _ in },
        progressHandler _: @escaping (_ progress: Progress) -> Void = { _ in }
    ) async -> (
        account: String,
        response: AFDownloadResponse<URL?>?,
        nkError: NKError
    ) {
        downloadOperationCount += 1
        downloadDestinationURL = URL(fileURLWithPath: fileNameLocalPath)
        let ifMatch = options.customHeader?["If-Match"]
        lastDownloadIfMatchHeader = ifMatch
        if let downloadRequest {
            requestHandler(downloadRequest)
        }
        if let downloadTask {
            taskHandler(downloadTask)
        }
        if let downloadHandler {
            await downloadHandler()
        }
        if Task.isCancelled {
            return (account, nil, NKError(errorCode: NSURLErrorCancelled, errorDescription: "Download cancelled"))
        }
        if let downloadError {
            return (account, nil, downloadError)
        }

        guard let serverUrlFileName = serverUrlFileName as? String ?? (serverUrlFileName as? URL)?.absoluteString else {
            return (account, nil, .urlError)
        }

        guard let account = mockedAccounts[account] else {
            return (account, nil, .urlError)
        }

        guard let item = item(remotePath: serverUrlFileName, account: account.ncKitAccount) else {
            return (account.ncKitAccount, nil, .urlError)
        }
        if let ifMatch, ifMatch != "\"\(item.versionIdentifier)\"" {
            return (account.ncKitAccount, nil, NKError(statusCode: 412, fallbackDescription: "Precondition failed"))
        }

        let localUrl = URL(fileURLWithPath: fileNameLocalPath)

        do {
            if item.directory {
                print("Creating directory at \(localUrl) for item \(item.name)")
                let fm = FileManager.default
                try fm.createDirectory(at: localUrl, withIntermediateDirectories: true)
            } else {
                print("Writing data to \(localUrl) for item \(item.name)")
                try item.data?.write(to: localUrl)
            }
        } catch {
            print("Could not write item data: \(error)")
            return (account.ncKitAccount, nil, .urlError)
        }

        await downloadCompletionHandler?()
        if let ifMatch, let requestURL = URL(string: serverUrlFileName) {
            let response = HTTPURLResponse(
                url: requestURL,
                statusCode: conditionalDownloadStatusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": ifMatch]
            )
            let download = AFDownloadResponse<URL?>(
                request: nil,
                response: response,
                fileURL: localUrl,
                resumeData: nil,
                metrics: nil,
                serializationDuration: 0,
                result: .success(localUrl)
            )
            return (account.ncKitAccount, download, .success)
        }
        return (account.ncKitAccount, nil, .success)
    }

    public func enumerate(
        remotePath: String,
        depth: EnumerateDepth,
        showHiddenFiles: Bool = true,
        includeHiddenFiles: [String] = [],
        requestBody: Data? = nil,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError) {
        // Increment read operation counter
        readOperationCountLock.withLock {
            lockedReadOperationCount += 1
            if options.paginate {
                lockedPaginatedReadTokens.append(options.paginateToken)
            }
        }
        inFlightEnumerationsLock.withLock {
            lockedInFlightEnumerations += 1
            lockedPeakInFlightEnumerations = max(lockedPeakInFlightEnumerations, lockedInFlightEnumerations)
        }
        defer { inFlightEnumerationsLock.withLock { lockedInFlightEnumerations -= 1 } }

        var remotePath = remotePath

        if remotePath.last == "." {
            remotePath.removeLast()
        }

        if remotePath.last == "/" {
            remotePath.removeLast()
        }

        print("Enumerating \(remotePath)")

        if let latency = enumerateLatencyBySuffix.first(where: { remotePath.hasSuffix($0.key) })?.value {
            try? await Task.sleep(for: latency)
        }

        // Call the enumerate call handler if it exists
        enumerateCallHandler?(remotePath, depth, showHiddenFiles, includeHiddenFiles, requestBody, account, options, taskHandler)
        if let enumerateHandler {
            await enumerateHandler()
        }

        // Test hook: inject a read failure for a targeted path (see `enumerateErrorBySuffix`).
        if let injected = enumerateErrorBySuffix.first(where: { remotePath.hasSuffix($0.key) })?.value {
            return (account.ncKitAccount, [], nil, injected)
        }

        if pagination, options.paginate, options.paginateToken != nil, failingTokenReads > 0 {
            failingTokenReads -= 1
            return (account.ncKitAccount, [], nil, NKError(statusCode: 500, fallbackDescription: "Internal Server Error"))
        }

        guard let item = item(remotePath: remotePath, account: account.ncKitAccount) else {
            print("Item at \(remotePath) not found.")
            return (
                account.ncKitAccount,
                [],
                nil,
                NKError(statusCode: 404, fallbackDescription: "File not found")
            )
        }

        func generateResponse(
            itemCount: Int,
            finalPage: Bool,
            paginationHeaders: Bool = true,
            body: Data = Data()
        ) -> AFDataResponse<Data>? {
            var responseHeaders: [String: String] = [:]
            if pagination, options.paginate, paginationHeaders {
                responseHeaders["X-NC-PAGINATE"] = "true"
                let listedAgain = !omitsTokenOnFollowUpPages && options.paginateToken != nil
                if options.paginateToken == nil || listedAgain {
                    responseHeaders["X-NC-PAGINATE-TOTAL"] = String(itemCount)
                }
                if finalPage, !listedAgain {
                    expectedEnumerationPaginationTokens.removeValue(forKey: account.ncKitAccount)
                } else if omitsTokenOnFollowUpPages, options.paginateToken != nil {
                    // The token of the first page stays valid.
                } else {
                    let token = UUID().uuidString
                    responseHeaders["X-NC-PAGINATE-TOKEN"] = token
                    expectedEnumerationPaginationTokens[account.ncKitAccount] = token
                }
            }

            return AFDataResponse<Data>(
                request: nil,
                response: HTTPURLResponse(
                    url: URL(string: account.davFilesUrl + remotePath)!,
                    statusCode: enumerateResponseStatusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: responseHeaders
                ),
                data: body,
                metrics: nil,
                serializationDuration: 0,
                result: .success(body)
            )
        }

        let itemCount = options.paginateCount ?? .max
        let firstItem = options.paginateOffset ?? 0

        func generateReturn(files: [NKFile]) -> (
            account: String, files: [NKFile], data: AFDataResponse<Data>?, error: NKError
        ) {
            // A page requested without a token is listed afresh, as the server does.
            if pagination,
               options.paginate,
               let token = options.paginateToken,
               token != expectedEnumerationPaginationTokens[account.ncKitAccount]
            {
                return (account.ncKitAccount, [], nil, .invalidData)
            }
            let pageIndex = itemCount > 0 && itemCount != .max ? firstItem / itemCount : 0
            if let answersWithoutEntriesFromPage, pageIndex >= answersWithoutEntriesFromPage {
                return (account.ncKitAccount, [], generateResponse(itemCount: 0, finalPage: true, paginationHeaders: false), .success)
            }
            var files = files
            if servesFollowUpPagesFromTheFirstListing, pagination, options.paginate {
                if options.paginateToken == nil || !omitsTokenOnFollowUpPages {
                    firstPageListings[account.ncKitAccount] = files
                } else if let firstListing = firstPageListings[account.ncKitAccount] {
                    files = firstListing
                }
            }
            guard !forceNextPageOnLastContentPage || firstItem < files.count else {
                let responseData = generateResponse(itemCount: files.count, finalPage: true)
                return (account.ncKitAccount, [], responseData, .success)
            }
            let reachedEnd = firstItem + itemCount >= files.count
            let lastItem = min(firstItem + itemCount, files.count) - 1
            assert(firstItem <= lastItem)
            let itemsPage = Array(files[firstItem ... lastItem])
            let truncated = paginationPageLimit.map { pageIndex + 1 >= $0 } ?? false
            let responseData = generateResponse(itemCount: files.count, finalPage: reachedEnd || truncated, paginationHeaders: !truncated)
            return (account.ncKitAccount, itemsPage, responseData, .success)
        }

        switch depth {
            case .target:
                let checksum = targetChecksumsByPath[remotePath].map { "<oc:checksum>\($0)</oc:checksum>" } ?? ""
                let modificationDateProperty = if targetPathsWithoutModificationDate.contains(remotePath) {
                    ""
                } else {
                    "<d:getlastmodified>\(Self.davDateFormatter.string(from: item.modificationDate))</d:getlastmodified>"
                }
                let body = Data("""
                <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
                    <d:response><d:propstat><d:prop>
                        <oc:id>\(item.identifier)</oc:id>
                        <d:resourcetype>\(item.directory ? "<d:collection/>" : "")</d:resourcetype>
                        <oc:checksums>\(checksum)</oc:checksums>
                        <d:getcontentlength>\(item.size)</d:getcontentlength>
                        \(modificationDateProperty)
                    </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                </d:multistatus>
                """.utf8)
                let responseData = generateResponse(itemCount: 1, finalPage: true, body: body)
                return (account.ncKitAccount, [item.toNKFile()], responseData, .success)
            case .targetAndDirectChildren:
                let files = [item.toNKFile()] + item.children.map { $0.toNKFile(asListedByParent: true) }
                return generateReturn(files: files)
            case .targetAndAllChildren:
                var files = [NKFile]()
                var queue = [item]
                while !queue.isEmpty {
                    var nextQueue = [MockRemoteItem]()
                    for queued in queue {
                        files.append(queued.toNKFile(asListedByParent: queued !== item))
                        nextQueue.append(contentsOf: queued.children)
                    }
                    queue = nextQueue
                }
                return generateReturn(files: files)
        }
    }

    public func delete(
        remotePath: String,
        account: Account,
        options: NKRequestOptions = .init(),
        taskHandler _: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, response: HTTPURLResponse?, error: NKError) {
        lastDeleteRemotePath = remotePath
        lastDeleteIfMatchHeader = options.customHeader?["If-Match"]
        deleteCallHandler?()
        deleteCallHandler?()

        if let deleteError {
            return (account.ncKitAccount, nil, deleteError)
        }

        guard let item = item(remotePath: remotePath, account: account.ncKitAccount) else {
            return (account.ncKitAccount, nil, .urlError)
        }
        if let ifMatch = lastDeleteIfMatchHeader, !ifMatch.utf8.elementsEqual("\"\(item.versionIdentifier)\"".utf8) {
            return (account.ncKitAccount, nil, NKError(statusCode: 412, fallbackDescription: "Precondition failed"))
        }

        if let failure = Self.preconditionFailure(options, existingItem: item) {
            return (account.ncKitAccount, nil, failure)
        }

        let relativePath =
            item.remotePath.replacingOccurrences(of: account.davFilesUrl + "/", with: "")
        item.trashbinOriginalLocation = relativePath

        let (_, _, error) = await move(
            remotePathSource: item.remotePath,
            remotePathDestination: account.trashUrl + "/" + item.name + " (trashed)",
            account: account
        )
        guard error == .success else { return (account.ncKitAccount, nil, error) }

        return (account.ncKitAccount, nil, .success)
    }

    public func lockUnlockFile(serverUrlFileName: String, type _: NKLockType?, shouldLock: Bool, account: Account, options _: NKRequestOptions, taskHandler _: @escaping (URLSessionTask) -> Void) async throws -> NKLock? {
        guard let item = item(remotePath: serverUrlFileName, account: account.ncKitAccount) else {
            throw NKError.urlError
        }

        if let lockUnlockError {
            throw lockUnlockError
        }

        item.locked = shouldLock
        if shouldLock, let etag = lockUnlockResult?.etag {
            item.versionIdentifier = etag
        }

        return lockUnlockResult
    }

    public func listingTrashAsync(
        filename _: String?,
        showHiddenFiles _: Bool,
        account: String,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (
        account: String,
        items: [NKTrash]?,
        responseData: AFDataResponse<Data>?,
        error: NKError
    ) {
        if let trashListingError {
            return (account, nil, nil, trashListingError)
        }

        guard let rootTrashItem else {
            return (account, [], nil, .invalidData)
        }

        return (account, rootTrashItem.children.map { $0.toNKTrash() }, nil, .success)
    }

    public func restoreFromTrash(
        filename: String,
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> (account: String, data: Data?, error: NKError) {
        let fileTrashUrl = account.trashUrl + "/" + filename
        let fileTrashRestoreUrl = account.trashRestoreUrl + "/" + filename
        let (_, data, error) = await move(
            remotePathSource: fileTrashUrl,
            remotePathDestination: fileTrashRestoreUrl,
            overwrite: true,
            account: account
        )
        guard error == .success else {
            return (account.ncKitAccount, data, error)
        }
        return (account.ncKitAccount, data, .success)
    }

    public func downloadThumbnail(
        url: URL,
        account: Account,
        options _: NKRequestOptions,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, data: Data?, error: NKError) {
        if let thumbnailHandler {
            await thumbnailHandler(url, taskHandler)
        }
        if Task.isCancelled {
            return (account.ncKitAccount, nil, NKError(errorCode: NSURLErrorCancelled, errorDescription: "Thumbnail cancelled"))
        }
        thumbnailCompletionHandler?()
        return (account.ncKitAccount, thumbnailData, thumbnailError ?? .success)
    }

    public func fetchCapabilities(
        account: Account,
        options: NKRequestOptions,
        taskHandler: @Sendable @escaping (URLSessionTask) -> Void
    ) async -> (account: String, capabilities: Capabilities?, data: Data?, error: NKError) {
        lastCapabilitiesRequestOptions = options
        if let capabilitiesHandler {
            await capabilitiesHandler(account, taskHandler)
        }
        if Task.isCancelled {
            return (account.ncKitAccount, nil, nil, NKError(error: URLError(.cancelled)))
        }
        let capsData = capabilities.data(using: .utf8)
        return (account.ncKitAccount, directMockCapabilities(), capsData, .success)
    }

    public func directMockCapabilities() -> Capabilities? {
        let capsData = capabilities.data(using: .utf8)
        return Capabilities(data: capsData ?? Data())
    }

    public func getUserProfileAsync(
        account: String,
        options _: NKRequestOptions,
        taskHandler _: @Sendable @escaping (_ task: URLSessionTask) -> Void
    ) async -> (
        account: String,
        userProfile: NKUserProfile?,
        responseData: AFDataResponse<Data>?,
        error: NKError
    ) {
        guard let account = mockedAccounts[account] else {
            return (account, nil, nil, .urlError)
        }

        let profile = NKUserProfile()
        profile.address = account.serverUrl
        profile.backend = "mock"
        profile.displayName = account.ncKitAccount
        profile.userId = account.id

        return (account.ncKitAccount, profile, nil, .success)
    }

    public func tryAuthenticationAttempt(
        account: Account,
        options _: NKRequestOptions = .init(),
        taskHandler _: @escaping (URLSessionTask) -> Void = { _ in }
    ) async -> AuthenticationAttemptResultState {
        account.password.isEmpty ? .authenticationError : .success
    }
}
