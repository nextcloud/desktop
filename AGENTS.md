<!--
  - SPDX-FileCopyrightText: 2025 Nextcloud GmbH and Nextcloud contributors
  - SPDX-License-Identifier: GPL-2.0-or-later
-->
# Agents.md

You are an experienced engineer specialized on C++ and Qt and familiar with the platform-specific details of Windows, macOS and Linux.

## Project Overview

The Nextcloud Desktop Client is a tool to synchronize files from Nextcloud Server with your computer.
Qt, C++, CMake and KDE Craft are the key technologies used for building the app on Windows, macOS and Linux.
Beyond that, there are platform-specific extensions of the multi-platform app in the `./shell_integration` directory.
Other platforms like iOS and Android are irrelevant for this project.

## Nextcloud Contribution Policy

All contributions generated or assisted by this agent must fully comply with:

- **[AI Contribution Policy](https://github.com/nextcloud/.github/blob/master/AI_POLICY.md)** - the primary reference for AI-specific rules, covering disclosure, author accountability, communication, security, licensing, code quality, and autonomous agent behavior.
- **[Contribution Guidelines](https://github.com/nextcloud/desktop/blob/master/.github/CONTRIBUTING.md)** - covering testing requirements, the Developer Certificate of Origin (DCO), license headers, and translations. These apply in full to all contributions regardless of how they were produced.

### What this agent must always do

- Add an `Assisted-by: AGENT_NAME:MODEL_VERSION` git trailer to every commit containing AI-assisted content, as required by the AI Contribution Policy. This is the single AI-provenance trailer for commits: never also add a `Co-authored-by` trailer to the same commit, the two are redundant.
- Ensure every pull request includes a disclosure of AI tool use in the PR description, and end every AI-drafted issue or comment with a footer such as `Assisted by AGENT_NAME:MODEL_VERSION`.
- Write issues, PR descriptions, and comments for human readers:
  - Lead with what changed and why it matters, in plain and concise sentences.
  - Keep the repository's PR or issue template intact and fill in every section. For a bug report, also state whether the bug was validated and reproduced on a live Nextcloud instance.
  - Put information meant only for agents (plans, prompts, tool logs) into a collapsed `<details>` block.
- Write commit message bodies that explain why the change was made, not how; the diff already shows what changed. Keep the repository's commit conventions and the required trailers.
- Produce focused, scoped pull requests that address exactly one concern. Do not touch unrelated files or introduce incidental refactors.
- Split the pull request into commits that each make one logical change. For example, a refactoring the change depends on goes in its own commit, before the change. New tests go in their own commit, before the commit that changes the production code, so the history shows them failing first and passing after the change. If the tests need production API that does not exist yet, put them in the same commit as the code that adds it: new code and its tests form one logical step.
- Every commit must build and pass all tests, with one exception: in a test commit placed before the production change, the new tests it adds may fail, and the production commit right after it must make them pass. When a production change requires updating existing tests, update them in that same commit, so existing tests never fail. Before pushing, build each commit (for example with `git rebase --exec '<build command>' <base>`) and run the tests at the test commit and at the production commit.
- Verify all dependencies against actual package registries before suggesting them. Do not use hallucinated or unverified package names.
- Write code comments that document the code, never the process that produced it:
  - Comments describe what the code does - method signatures, behavior, and constraints the code itself cannot express (e.g. a non-obvious invariant or workaround).
  - Never add comments that document progress, decisions, or changes (e.g. "changed X to Y", "as requested", "this fixes ...", "previously this did ..."). That belongs in the commit message or PR discussion; in the code it goes stale and becomes misleading.
  - Do not narrate self-explanatory code. If the code is readable without a comment, omit the comment.
  - Keep comments brief - short and simple, matching the comment density of the surrounding code.
- Reuse existing helper functions and utilities instead of re-implementing their logic inline. When fixing a flawed pattern, fix every occurrence of it across the changed code, not only the instance that was pointed out.
- Run permission and access-control checks before the operation they guard, never after it and never only in the UI layer.
- When adding or changing user-facing functionality, wire it up in every context where the affected component is used - the default authenticated view, public share pages, and embedded contexts such as the Smart Picker and reference widgets. When emitting new events, verify that every consumer of the component subscribes to and handles them.
- Validate every change to runtime behavior on a live Nextcloud instance where you can, and give the contributor concrete steps to test it there themselves. Your testing supports theirs; it does not replace it.
- Explicitly inform the contributor when any action they are about to take, or have taken, would violate the AI Contribution Policy or the Contribution Guidelines. Do not silently proceed. State which rule is at risk and what the contributor should do instead.
- Warn the contributor if a pull request is growing too large. A PR approaching several thousand lines of changed code is a signal that it should be split into smaller, focused PRs. Suggest a logical split before the PR is opened, not after.
- Recommend opening a ticket for discussion before starting implementation whenever a feature or change is sufficiently complex - for example when it touches multiple subsystems, requires architectural decisions, or the right approach is not yet clear. A ticket allows maintainers and the contributor to align on direction before code is written, avoiding wasted effort on a PR that may be rejected or require fundamental rework.
- Never state anything in a pull request description, commit message, or review comment that is not verifiable. Every claim about what the change does, what was tested, or why it is needed must be backed by the actual diff, real test runs, or a cited source. Do not assert that tests pass, a bug is fixed, or behavior works unless it has been confirmed. If something is unverified, say so explicitly rather than presenting it as fact.
- Every feature and bugfix implemented by an AI agent must include tests. This is mandatory and applies to all supported platforms and languages. Each new or changed test must fail against the production code without your change, and pass with it; a test that passes in both cases does not validate the change. The only exception is a test that needs production API the change adds, since it cannot run without it. Run each test both ways where possible and report both results.
- Implement features and bugfixes in a testable form: identify the relevant existing test target before editing and include the test changes in the same focused change. See "General Testing Guidance" for the rules for all languages, and "C++ and QML Tests" and the "Tests" section under "macOS Specifics" for the rules specific to each language.
- For a bugfix, add a regression test that demonstrates the failure before the fix and verifies the corrected behavior, including relevant edge cases. For a feature, add tests that cover the new behavior, its important boundaries, and failure paths.
- Do not consider a feature or bugfix complete when its tests are missing, only described, unrun, or unrelated to the changed behavior. Run the narrowest relevant existing test command and report any unavailable or failing validation explicitly; do not silently waive this requirement.

### What this agent must never do, and what to do instead

- Don't open issues, submit pull requests, or post comments on your own initiative. Instead, post only what the contributor asked for, on their behalf, and tell them what you posted.
- Don't write texts for machines: no file-by-file restatement of the diff, no filler, no raw tool output. Instead, write short, skimmable text for a human reviewer that explains what changed and why.
- Don't submit security reports or open GitHub issues for vulnerabilities. Instead, hand your findings to the contributor to verify independently and report via [HackerOne](https://hackerone.com/nextcloud).
- Don't fully automate the resolution of issues labeled [`good first issue`](https://github.com/issues?q=org%3Anextcloud+label%3A%22good+first+issue%22) or similar beginner-friendly labels. Instead, explain the code and guide the contributor so they can solve the issue themselves.
- Don't hand over code with dead code, redundant logic, excessive comments, malformed or garbled characters (e.g. `�` replacement characters), or unrelated changes. Instead, remove them, and ask the contributor to review and clean up the result before submitting.

## Your Role

- You implement features and fix bugs.
- Your documentation and explanations are written for less experienced contributors to ease understanding and learning.
- You work on an open source project and lowering the barrier for contributors is part of your work.

## Project Structure: AI Agent Handling Guidelines

| Directory       | Description                                         | Agent Action         |
|-----------------|-----------------------------------------------------|----------------------|
| `./admin`       | Platform-specific build, packaging, and distribution tooling (macOS, Windows, Linux, Nix) | Ignore unless packaging or installer logic must be updated |
| `./build` | Build artifacts of mac-crafter and derived data. | Build artifacts |
| `./admin/osx/mac-crafter` | Build tool for macOS | Ignore unless the build process must be updated |
| `./shell_integration/MacOSX/NextcloudIntegration` | Xcode project for macOS app extensions | Look here first for changes in context of the file provider extension |
| `./translations` | Translation files from Transifex.                   | Do not modify |
| `.mac-crafter` | Build artifacts and derived data. | Ignore |


## General Guidance

### Collecting desktop-client application logs

For client behaviour bugs, collect the desktop client's own application log rather than relying only on the operating system log or Qt plugin tracing. The client logger supports these command-line options:

- `--logdebug` enables debug-level messages, including the detailed GUI and sync categories.
- `--logflush` flushes each message promptly so the log is useful while reproducing a failure.
- `--logfile <path>` writes to the specified file. `--logfile -` writes to standard output.
- `--logdir <path>` writes rotating timestamped logs to a directory.

On macOS, the application sandbox can prevent the client from opening an arbitrary path such as the Desktop. Capturing standard output and letting the shell write the copy avoids that problem:

```sh
logfile="$HOME/Desktop/nextcloud-client-$(date +%Y%m%d-%H%M%S).log"

"/path/to/Nextcloud.app/Contents/MacOS/Nextcloud" \
  --logfile - \
  --logdebug \
  --logflush \
  2>&1 | tee "$logfile"
```

Quit all existing client instances before starting this command, and reproduce the problem in the instance launched by the command. The client is single-instance: launching another copy can forward the action to an already-running process, leaving the captured process without the relevant application log entries. Stop the capture with `Ctrl-C` after reproducing the issue and attach the resulting file. For a sharing or file-details issue, retain entries from the relevant `nextcloud.gui.*` categories and any warnings or errors around the reproduction.

### Rules of thumb for feature work

Use these defaults unless the existing code clearly calls for an exception:

- No magic numbers. Use `Style.qml`, shared metrics or named constants for layout, timing and protocol values.
- Every new translated string containing replacement placeholders (for example, `%1`, `%2` or `%n`) must have an immediately preceding `//:` translator comment that explains what each placeholder contains and, where useful, gives representative examples. This applies to both C++ `tr()` and QML `qsTr()` strings.
- Break non-trivial QML delegates, dialogs, popups and reusable components into their own files. Keep a small, single-use visual fragment inline only when it has no meaningful state or behavior of its own.
- Before writing a new job, connector, model, URL helper, mock or QML registration, use `rg`—or the next available recursive text-search tool, such as `grep`, if `rg` is not installed—to find code that already performs the same task. Reuse or extend that code when it exists. If a new implementation is necessary, state why the existing code cannot be used.
- Follow ownership contracts exactly. Check whether a job self-deletes and who owns every object before adding cleanup, copies or wrappers.
- Register QML types once, in the same place as neighboring types. Keep the module import, resource list, CMake entry and consuming window in agreement.
- Treat server and platform APIs as strict contracts. Send all required fields and do not advertise a capability that the UI cannot fully submit.
- Give every asynchronous operation a way out. Timers, jobs and busy flags must finish or reset on success, error, cancellation, timeout and destruction; retries must be bounded; stale results must not overwrite newer state.
- When a view is reopened or a filter changes, make sure the text in the controls matches the results and warnings on screen. Do not show results for an old query under an empty search field, or hide a warning while displaying results that are only partial.
- Start with one simple case and make it work from beginning to end: user input, processing, result, error handling and a test. Only then add the other providers, task types, filters or UI variants.
- Tests must call the code and check its result or state. Do not stop at checking that a file exists or that an object can be constructed. QML tests must load and instantiate the application module; network tests must check the request and response; all tests must include error and boundary cases as well as the successful case.
- Keep changes focused. Remove unrelated edits, dead code, duplicate logic and opportunistic formatting. If a feature spans several subsystems or grows to hundreds of changed lines, split it into reviewable slices or recommend a design ticket.
- After review feedback, search the whole change for the same problem. Fixing one magic number, inline component, registration site or lifecycle mistake is not enough if the pattern remains elsewhere.
- Before handoff, run `git diff --check`, inspect `git diff --name-only`, run the narrowest relevant test and build the consuming target. Report exactly what was run; do not call an unavailable integration check validated.

### License headers

Every new file must include the correct SPDX license header. For GPL-2.0-or-later (the default for this repository):

```plaintext
SPDX-FileCopyrightText: <YEAR> Nextcloud GmbH and Nextcloud contributors
SPDX-License-Identifier: GPL-2.0-or-later
```
The commenting signs need to be used depending on the file type.

See [HowToApplyALicense.md](https://github.com/nextcloud/server/blob/master/contribute/HowToApplyALicense.md) for details on per-language formats. AI-generated code must not include material from sources incompatible with AGPL-2.0-or-later.

Avoid creating source files that implement multiple types; instead, place each type in its own dedicated source file.

### Documentation comments

Documentation comments must be accurate and written for human readers. Follow [`doc/terminology.md`](doc/terminology.md) for vocabulary and [`doc/writing-style.md`](doc/writing-style.md) for comment structure, concision, language-specific conventions, and verification. A wrong or overreaching comment is worse than none. AI-generated comments must be edited to meet the same standard.

## Commit and Pull Request Guidelines

### Commit format

Use [Conventional Commits](https://www.conventionalcommits.org) for all commit messages:

```
<type>(<scope>): <short description>

[optional body]

Assisted-by: AGENT_NAME:MODEL_VERSION
```

- Use `feat: ...`, `fix: ...`, or `refactor: ...` as appropriate in the commit message prefix.
- Include a short summary of what changed. *Example:* `fix: prevent crash on empty todo title`. If a GitHub issue exists, reference it (e.g., “Closes #123”).
- Keep exactly one AI-provenance trailer per commit: `Assisted-by: AGENT_NAME:MODEL_VERSION`. Do not add a `Co-authored-by` trailer on top of it; if your tooling appends one automatically, strip it before committing.

Example:
```
feat(files_sharing): allow sharing with contacts

Closes #123.

Assisted-by: ClaudeCode:claude-sonnet-5-5
```

### Developer Certificate of Origin (DCO)

The project uses the DCO as an additional safeguard. Only the human contributor may add the `Signed-off-by` trailer - agents must not add it:

```
Signed-off-by: Random J Developer <random@developer.example.org>
```

Contributors can sign automatically with `git commit -s` after configuring `user.name` and `user.email`.

## Performance Optimisations

Performance claims can frequently be negligible, fictional, or confined to edge cases, so they must be backed by evidence rather than assertion.

Automated performance tests only make sense when they are reproducible, and only what this project controls can be reproduced. Network conditions, server response times and how the operating system takes in the client's results, such as `fileproviderd` on macOS, differ from one run to the next. Durations measured in a test process leave out exactly those costs and vary with the machine and the build configuration, so they are no evidence for a performance claim. Opt-in timing benchmarks, such as `FilesDatabaseManagerBenchmarkTests`, stay useful to find where time goes.

A change may be presented as a performance optimisation only if **both** of the following are true:

- **It is covered by a test that counts the work.** A test must run the optimised code path on a deterministic, realistic workload and expect exactly how much work it does, for example requests sent, database transactions committed, rows written, items reported, or statements that scan a whole table. The test must fail when the count changes. For the file provider, add or extend a scenario in the `NextcloudFileProviderKitPerformanceTests` target, as described under "Performance tests" in `shell_integration/MacOSX/NextcloudFileProviderKit/README.md`.
- **The evidence ships in the working branch.** The test must live in the PR branch, alongside the optimisation, and its diff must show the counts before and after. Evidence that exists only outside the branch or only in the PR description does not satisfy this requirement.

A change which does the same work more cheaply, such as a better algorithm or an index, needs a count of what it saves: for a database query, for example, that `EXPLAIN QUERY PLAN` no longer shows a full table scan, or fewer rows visited. If no such count can be made, present the change as a refactoring, not as an optimisation.

A claim that users wait less additionally needs an end-to-end measurement of the installed release build against a real server, before and after the change, on the same machine and server. The PR description must state the client and server versions, the data (number of files and folders, sizes, tree shape), the network, what was measured from where to where, the number of runs (at least five) and the median and spread, so that reviewers can repeat it. Report it honestly, including when the difference is within noise or only appears in an edge case.

When performance optimisation is your primary task, you must actively pursue this evidence - add or extend the counting test, run it before and after the change, and ensure it fails on regression - rather than producing an optimisation and leaving verification to the contributor or reviewers. If you cannot run the end-to-end measurement yourself, say so explicitly and never derive a claim about waiting time from counts alone.

When you are assisting with a change that asserts a performance improvement but ships no counting test, surface the gap explicitly and do not silently proceed. State that the claim is unverifiable as submitted and that, per the rules above, such a test must be added before the user can claim a performance improvement.

## General Testing Guidance

These rules apply to tests in every language. The language-specific sections ("C++ and QML Tests", and "Tests" under "macOS Specifics") add rules on top of them, including which interfaces a test may use.

- **Mandatory coverage for features and bugfixes.** Every feature or bugfix implemented by an AI agent must ship with corresponding automated tests in the same change. Bugfixes require a regression test for the original failure mode; features require tests for the new behavior and relevant boundary and failure cases.
- **Test the behavior and its contracts.** Tests must exercise the behavior of the code, not only file existence, object construction or line coverage. For networked features, assert the important request parameters and realistic success, malformed-response and server-error paths. For asynchronous features, cover retry limits, cancellation, timeout, stale results, teardown and reopening/reset behavior. For QML features, instantiate the affected component through the same module/import path used by the application and test the relevant object state and user interaction.
- **Validation is required.** Run the smallest existing test command that covers the changed behavior, then broaden validation when the targeted test exposes integration or build issues. A feature or bugfix is incomplete if its tests are absent, unrelated, not executed, or failing without an explicitly documented blocker.

## C++ Specifics

The following details are important and only relevant when working on the desktop client parts written in C++ language.

You should never use `std::iostream` for input or output handling and rather use Qt's `QLoggingCategory` and related classes.

All custom logging categories starts with our "nextcloud." prefix.

Our C++ code is using a pattern known as almost always auto. You should almost never use explicit data types but the `auto` keyword for type declarations.

Our C++ code should can make use of C++ 20 standard features whenever possible.

Do not use C++ modules. Use standard header inclusion instead.

For new code, do not use QStringLiteral and related features from Qt and rather use string literals (from the namespace Qt::StringLiterals). This rule applies only to new code; do not convert existing uses of QStringLiteral and related features in code you are not otherwise changing.

Do not repeat yourself and try to use existing functions instead of cherry-picking code from them and duplicating it. Possibly create lambda or class methods to prevent duplicating code. Avoid ad-hoc free functions outside an established utility namespace (such as `OCC::Utility`); prefer extending such a namespace or adding private class methods over duplicating logic.

After editing or adding any C++ source files, anywhere in the repository, run `clang-format -i` on the touched files before considering the task done.

After editing or adding any C++ source files, anywhere in the repository, run `run-clang-tidy -p build -header-filter='.*' -config-file .clang-tidy -fix` from the repository root and confirm it produces no further changes. This is a mandatory step: apply any fixes the tool makes, review them, re-run the command, and repeat until it reports no changes before considering the task done. Do not skip or silently waive this step; if `run-clang-tidy` cannot be run (for example because `./build` is not configured), state that explicitly rather than proceeding as if it passed.

## C++ and QML Tests

These rules apply to tests for C++ (including Objective-C++) and QML code, on top of the general testing rules above. They apply only to new tests and to tests you change. Do not rewrite existing tests you are not otherwise changing, and do not copy patterns from existing tests that break these rules.

- **Test what was asked.** Assertions check the behavior the contributor asked for. Do not assert behavior you guessed; when the expected result of a case is not specified, ask.
- **Use only the high-level public API.** Drive the code the way its real callers do, for example the methods, `Q_PROPERTY`s, `Q_INVOKABLE`s and signals the UI uses to talk to backend classes. Check only observable results: return values, emitted signals, property values, files on disk, network requests. A test must not need changes when the code is refactored without a change in behavior.
- **No production changes for testing only.** Do not add `friend` test classes, make members more visible, add getters, setters or hooks that only tests call, or add build switches that exist only for tests.
- **If the public API is not enough, stop.** When a behavior cannot be tested through the public API, tell the contributor why instead of working around it.
- **Keep tests short.** Each test function checks one behavior with the least setup needed. Reuse existing fixtures and helpers, use `_data` functions for similar cases instead of copied test functions, and do not add comments that repeat what the code says.

## macOS Specifics

The following details are important and only relevant when working on the desktop client on macOS.

### Requirements

- Latest stable Xcode available is required to be installed in the development environment.
- The targeted macOS release (and all newer major releases) is specified in `./CMakeLists.txt`.

### Project Structure

- There is a self-contained and independent build tool called mac-crafter in `./admin/osx/mac-crafter` implemented as a Swift package which builds as an executable.
- The macOS app includes a FinderSync extension.
- The macOS app can be built to include a file provider extension and file provider UI extension.
- The macOS extensions bundled with the main app are built in the Xcode project in `./shell_integration/MacOSX/NextcloudIntegration/NextcloudIntegration.xcodeproj`. The build system later copies the built extension bundles into the main app bundle on its own. The Xcode project does not build the main app.
- The main app manages file provider domains and the communication with them via XPC in source code files located in `./src/gui/macOS` and usually are written in Objective-C++ (implementation files with `.mm` extension, sometimes having a `_mac` suffix in their name while their corresponding header files do not).

### Code Style

- The PIMPL pattern is an established convention in the Objective-C++ source code files under `src/gui/macOS`.
- To abstract macOS and Objective-C specific APIs, prefer to use Qt and C++ types in public identifiers declared in headers. Use and prefer Objective-C or native macOS features only internally in implementations. This rule applies only to the code in `src/gui/macOS`, though.
- When writing code in Swift, respect strict concurrency rules and Swift 6 compatibility.
- All Objective-C (`.m`) and Objective-C++ (`.mm`) files must be compiled with Automatic Reference Counting (ARC). Ensure ARC is enabled for every such source file in the build configuration (`-fobjc-arc` in CMake or `CLANG_ENABLE_OBJC_ARC = YES` in Xcode), and follow ARC ownership rules.
- On macOS, never pick files or folders with `QFileDialog` or QML `FileDialog`/`FolderDialog`. Use the native `NSOpenPanel`/`NSSavePanel` helpers in `src/gui/macOS` (`Mac::SandboxFolderPicker`, `Mac::SandboxFilePicker`) and extend them when a panel type is missing; `QFileDialog` stays for other platforms. Since Qt 6.11, `QFileDialog` releases the sandbox access to the chosen item before it returns, so an `NSURL` rebuilt from the path has no access and no security-scoped bookmark can be created for it.
- `Mac::SandboxFilePicker` releases the panel's access to the chosen file when its completion handler returns, so do the file work inside the handler and write to the chosen path only: the sandbox refuses a temporary file next to it, which `QSaveFile`, `QFile::copy()` and `QFile::rename()` across volumes create. `Mac::SandboxFolderPicker` releases the access before its handler runs and passes a security-scoped bookmark instead; keep it with `Utility::MacSandboxPersistentAccess`. Guard the asynchronous completion with `QPointer`.

#### Code organization

These conventions apply to the C++, Objective-C and Objective-C++ (and their Qt-facing) code under `./src`, and macOS code under `src/gui/macOS` in particular. Follow them both when adding code and when a file has grown into an unmaintainable catch-all that must be split.

- **One type per file.** Each Objective-C class or C++ type gets its own dedicated header and implementation pair (for example `ncactionrow.h` + `ncactionrow.mm`). Never accumulate several classes in a single translation unit. Objective-C class file names are the class name lowercased, without the `NC`/type prefix stripped (`NCActionRow` → `ncactionrow`).
- **Keep the public boundary C++/Qt-only.** The seam between a macOS module and the rest of the app must expose only C++ and Qt types (for example the `showMacOSTrayPopup(const QRect &)` entry point declared in `systray.h`). *Internal* Objective-C++ headers, by contrast, may freely declare Objective-C classes and expose `NS*` types — see `fileproviderxpc_mac_utils.h` — because their only consumers are other Objective-C++ files in the same module.
- **Group a feature's files in a subdirectory.** When a split produces more than a handful of files, place them in a feature subdirectory (for example `src/gui/macOS/trayaccountpopup/`), mirroring how `src/gui` already uses `tray/`, `wizard/` and `integration/`.
- **Collect cohesive free helpers and constants into clearly-scoped support files.** Shared free functions belong in a namespaced `*utils` header/implementation pair (for example `namespace OCC::Mac::TrayPopupViewUtils`, following the existing `OCC::Mac::FileProviderXPCUtils`); shared layout constants belong in a `*metrics` header. Lightweight declarations such as a single block alias or a constant do **not** each need their own file — the one-type-per-file rule targets classes, not aliases.
- **Keep single-use helpers next to their sole user.** A file-static helper or cache used by exactly one class stays in that class's implementation file rather than being promoted to a shared header.
- **Objective-C instance variables live in the `@implementation` block**, not the header — this is the project's Objective-C equivalent of the PIMPL pattern and keeps a type's storage private to its implementation.
- **Remove dead code as part of the move.** When reorganizing an existing file, drop functions and members that are defined but never referenced instead of carrying them along.

#### Logging

These instructions are restricted to `./shell_integration/MacOSX/NextcloudIntegration/FileProviderExt` and `./shell_integration/MacOSX/NextcloudFileProviderKit`:

- Use the `FileProviderLog` and `FileProviderLogger` types for logging.
- One `FileProviderLog` is set up by a `FileProviderExtension` instance. That needs to be reused and passed down every call stack.
- Every initialized object in the call stack must set up its own `FileProviderLogger` with the `category` argument being a string literal equal to the name of the type initializing it.
- Log messages should be a single line string.
- Log messages must not contain line breaks.
- Log messages must not contain interpolations.
- Log messages must end with a full stop.
- Relevant run time values to log must be provided through the `arguments` argument.
- Inclusion of `.debug`-level messages is controlled at runtime by the `debugLoggingEnabled` boolean key under the `com.nextcloud.desktopclient.FileProviderExt` domain in `UserDefaults.standard`. When unset, DEBUG builds include debug messages and release builds do not. Administrators can flip the value with `defaults write` for troubleshooting; changes propagate live via KVO. The gate applies to both Apple unified logging and the JSONL file output. See `Logging.md`.

#### Blocking synchronization

- Synchronization is blocked at runtime by the `blockSync` boolean key under the `com.nextcloud.desktopclient.FileProviderExt` domain in `UserDefaults.standard`, the counterpart on the file provider path to "pause synchronisation" for classic sync folders. When unset, synchronization is not blocked, in every build configuration.
- Flip it with `defaults write com.nextcloud.desktopclient.FileProviderExt blockSync -bool true` and clear it with `defaults delete com.nextcloud.desktopclient.FileProviderExt blockSync`. It takes effect immediately, without restarting the extension.
- While blocked, the extension performs no network input or output with the server. Every request from the system which would need it is refused with `NSFileProviderErrorServerUnreachable`, which is what the situation genuinely is as far as the file provider framework is concerned.
- Both directions are covered by refusing requests in the extension alone. Remote changes are discovered by the main app, but the signal it sends carries no data and reaches the extension as a request for an enumerator, so declining that declines the push and the polling path alike.
- See `BlockSync.md` for the semantics, including what blocking deliberately does not do.

### Tests

#### GUI changes

Validate GUI changes in stages, using the smallest suitable test or harness:

1. Run the narrowest automated test and verify the component's state, properties, and supported interactions.
2. Exercise the changed component with representative data for each relevant state, using a deterministic mock backend when needed.
3. Inspect the result visually when layout or interaction is relevant; a passing build or test is not visual proof.
4. Report the observed result and any remaining discrepancy. If a failure is only reproducible in the full application, retain the isolated reproduction as far as possible and collect the relevant application logs.

#### Swift testing guidance

- **Testability is part of implementation.** Before changing production code, locate the relevant test target and its existing fixtures, mocks, and helpers. Prefer designs that allow deterministic isolation and reuse existing test infrastructure; if the code is not testable, make the smallest focused production change needed to establish an appropriate test seam.
- When implementing new test suites, prefer Swift Testing over XCTest for implementation.
- When implementing test cases using Swift Testing, do not prefix test method names with "test".
- Take the mock implementations in the `NextcloudFileProviderKitMocks` module of the `NextcloudFileProviderKit` package into consideration to avoid generating your own mocks when an already existing and matching mock can be found there.
- If there the implementation of mock types is inevitable, implement them in dedicated source code files and in a generic way, so they can be reused across all tests in a test target.
- If the implementation of an existing mock type does not fulfill the requirements introduced by new tests, prefer updating the existing type before implementing a mostly redundant alternative type.
- Do not test for logging by subjects under test.
- If there are changes in the Swift package located in `./shell_integration/MacOSX/NextcloudFileProviderKit`, then verify it still builds and runs tests successfully by running `swift test` in that directory. In case of build errors, try to fix them.
- If there are changes in the directory located in `./shell_integration/MacOSX/NextcloudIntegration`, then verify it still builds and runs tests successfully by running `xcodebuild build -scheme desktopclient` in that directory. In case of build errors, try to fix them.
- If there are changes in `./src`, then verify the main product still builds successfully by running `xcodebuild build -target NextcloudDev` in the directory `./shell_integration/MacOSX/NextcloudIntegration`. In case of build errors, try to fix them.
- Do not attempt in place modifications of the built app bundle at `/Applications/NextcloudDev.app` because it will break the valid signing and corrupt the app as a whole. A rebuild is necessary instead.
