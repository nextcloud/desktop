// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

const assert = require('node:assert/strict')
const test = require('node:test')
const packagePullRequest = require('./package-pull-request')

const repo = { owner: 'nextcloud', repo: 'desktop' }
const run = {
    head_sha: 'built-commit',
    head_branch: 'feature',
    head_repository: { id: 42 },
}
const head = { ref: run.head_branch, sha: run.head_sha, repo: run.head_repository }
const pull = { number: 10, state: 'open', head }

function lookup(pulls) {
    const github = {
        rest: {
            repos: {
                async listPullRequestsAssociatedWithCommit(params) {
                    assert.deepEqual(params, { ...repo, commit_sha: run.head_sha })
                    return { data: pulls }
                },
            },
        },
    }
    return packagePullRequest(github, { repo, payload: { workflow_run: run } })
}

test('finds a fork PR in the base repository even when other PRs share the commit', async () => {
    const differentFork = { ...pull, number: 11, head: { ...head, repo: { id: 43 } } }
    const differentBranch = { ...pull, number: 12, head: { ...head, ref: 'other' } }
    assert.equal(await lookup([differentFork, differentBranch, pull]), pull.number)
})

test('skips closed PRs, deleted forks and superseded builds', async () => {
    assert.equal(await lookup([]), undefined)
    assert.equal(await lookup([{ ...pull, state: 'closed' }]), undefined)
    assert.equal(await lookup([{ ...pull, head: { ...head, repo: null } }]), undefined)
    assert.equal(await lookup([{ ...pull, head: { ...head, sha: 'newer' } }]), undefined)
})

test('skips ambiguous matches', async () => {
    assert.equal(await lookup([pull, { ...pull, number: 11 }]), undefined)
})
