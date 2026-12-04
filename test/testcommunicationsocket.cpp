// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

#include "CommunicationSocket.h"

#include <cstdio>
#include <cstdlib>
#include <memory>
#include <string_view>

int main()
{
    const auto pipeName = LR"(\\.\pipe\NextcloudCommunicationSocketTest-)" + std::to_wstring(GetCurrentProcessId());
    constexpr auto pipeBufferSize = DWORD{256};
    using PipeHandle = std::unique_ptr<void, decltype(&CloseHandle)>;
    const auto createPipe = [&pipeName] {
        const auto pipe = CreateNamedPipeW(pipeName.c_str(),
                                           PIPE_ACCESS_DUPLEX,
                                           PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT,
                                           1,
                                           pipeBufferSize,
                                           pipeBufferSize,
                                           0,
                                           nullptr);
        return PipeHandle{pipe == INVALID_HANDLE_VALUE ? nullptr : pipe, CloseHandle};
    };

    CommunicationSocket client;
    auto server = createPipe();
    const auto connectClient = [&] {
        return server && client.Connect(pipeName) && (ConnectNamedPipe(server.get(), nullptr) || GetLastError() == ERROR_PIPE_CONNECTED);
    };
    const auto send = [&server](std::string_view message) {
        const auto size = static_cast<DWORD>(message.size());
        auto written = DWORD{};
        return WriteFile(server.get(), message.data(), size, &written, nullptr) && written == size;
    };

    if (!connectClient() || !send("UNREGISTER_PATH:C:\\old")) {
        std::fputs("Failed to send a partial line from the first pipe session.\n", stderr);
        return EXIT_FAILURE;
    }
    auto response = std::wstring{};
    if (client.ReadLine(&response) || client.Event() == INVALID_HANDLE_VALUE) {
        std::fputs("The client did not keep waiting for the end of the line.\n", stderr);
        return EXIT_FAILURE;
    }

    server.reset();
    if (client.ReadLine(&response) || client.Event() != INVALID_HANDLE_VALUE) {
        std::fputs("The client did not detect the closed pipe.\n", stderr);
        return EXIT_FAILURE;
    }

    server = createPipe();
    if (!connectClient() || !send("REGISTER_PATH:C:\\new\n")) {
        std::fputs("Failed to send a registration from the second pipe session.\n", stderr);
        return EXIT_FAILURE;
    }
    if (!client.ReadLine(&response) || response != L"REGISTER_PATH:C:\\new") {
        std::fputs("The registration on the new pipe did not arrive intact.\n", stderr);
        return EXIT_FAILURE;
    }
    return EXIT_SUCCESS;
}
