// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

module.exports = async function packagePullRequest(github, context) {
    const run = context.payload.workflow_run
    const origins = run.pull_requests ?? []
    if (!run.head_repository || origins.length > 1) {
        return
    }

    const matchesBuild = pr => pr.state === 'open'
        && pr.head.repo?.id === run.head_repository.id
        && pr.head.ref === run.head_branch
        && pr.head.sha === run.head_sha

    if (origins.length === 1) {
        const { data: pr } = await github.rest.pulls.get({
            ...context.repo,
            pull_number: origins[0].number,
        })
        return matchesBuild(pr) ? pr.number : undefined
    }

    // Fork runs can omit pull_requests. Check every page before treating a match as unique.
    const pulls = await github.paginate(
        github.rest.repos.listPullRequestsAssociatedWithCommit,
        { ...context.repo, commit_sha: run.head_sha }
    )
    const matches = pulls.filter(matchesBuild)
    if (matches.length === 1) {
        return matches[0].number
    }
}
