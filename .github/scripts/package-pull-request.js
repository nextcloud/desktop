// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

module.exports = async function packagePullRequest(github, context) {
    const run = context.payload.workflow_run
    if (!run.head_repository) {
        return
    }

    // Fork runs can omit pull_requests. The branch may also have moved or disappeared since the build.
    const { data } = await github.rest.repos.listPullRequestsAssociatedWithCommit({
        ...context.repo,
        commit_sha: run.head_sha,
    })
    const matches = data.filter(pr =>
        pr.state === 'open'
        && pr.head.repo?.id === run.head_repository.id
        && pr.head.ref === run.head_branch
        && pr.head.sha === run.head_sha
    )
    if (matches.length === 1) {
        return matches[0].number
    }
}
