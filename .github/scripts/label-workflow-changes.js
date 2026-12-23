// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

module.exports = async function labelWorkflowChanges(github, context) {
    const run = context.payload.workflow_run
    if (!run.head_repository) {
        return
    }

    // The run can omit pull_requests for forks. Check that the branch still points to this revision.
    const { data } = await github.rest.pulls.list({
        ...context.repo,
        state: 'open',
        head: `${run.head_repository.owner.login}:${run.head_branch}`
    })
    const matches = data.filter(pr =>
        pr.head.repo?.id === run.head_repository.id
        && pr.head.ref === run.head_branch
        && pr.head.sha === run.head_sha
    )
    const label = 'github_actions'
    if (matches.length !== 1 || matches[0].labels.some(item => item.name === label)) {
        return
    }

    const number = matches[0].number
    const files = await github.paginate(github.rest.pulls.listFiles, {
        ...context.repo,
        pull_number: number,
        per_page: 100
    })
    const isWorkflowFile = path => /^\.github\/(workflows|actions|scripts)\//.test(path)
    if (files.some(file => isWorkflowFile(file.filename) || isWorkflowFile(file.previous_filename))) {
        await github.rest.issues.addLabels({
            ...context.repo,
            issue_number: number,
            labels: [label]
        })
    }
}
