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

function lookup(pulls, { origins = [], nextPage = [] } = {}) {
    const github = {
        async paginate(method, params) {
            const { data } = await method(params)
            return data.concat(nextPage)
        },
        rest: {
            pulls: {
                async get(params) {
                    assert.deepEqual(params, { ...repo, pull_number: pull.number })
                    return { data: pulls.find(pr => pr.number === params.pull_number) }
                },
            },
            repos: {
                async listPullRequestsAssociatedWithCommit(params) {
                    assert.deepEqual(params, { ...repo, commit_sha: run.head_sha })
                    return { data: pulls }
                },
            },
        },
    }
    const workflow_run = { ...run, pull_requests: origins }
    return packagePullRequest(github, { repo, payload: { workflow_run } })
}

test('uses the originating PR when two PRs share a head', async () => {
    const other = { ...pull, number: 11 }
    const origins = [{ number: pull.number }]
    assert.equal(await lookup([other, pull], { origins }), pull.number)
})

test('does not redirect a closed PR’s build to another PR with the same head', async () => {
    const other = { ...pull, number: 11 }
    const origins = [{ number: pull.number }]
    assert.equal(await lookup([{ ...pull, state: 'closed' }, other], { origins }), undefined)
})

test('skips an ambiguous run even if only one of its PRs remains open', async () => {
    const origins = [{ number: pull.number }, { number: 11 }]
    assert.equal(await lookup([pull], { origins }), undefined)
})

test('finds a fork PR on a later page', async () => {
    const other = { ...pull, number: 11, head: { ...head, ref: 'other' } }
    assert.equal(await lookup([other], { nextPage: [pull] }), pull.number)
})

test('skips fork matches split across pages', async () => {
    const other = { ...pull, number: 11 }
    assert.equal(await lookup([pull], { nextPage: [other] }), undefined)
})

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
