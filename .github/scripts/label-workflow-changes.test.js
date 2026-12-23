// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: GPL-2.0-or-later

const assert = require('node:assert/strict')
const test = require('node:test')
const labelWorkflowChanges = require('./label-workflow-changes')

const repo = { owner: 'nextcloud', repo: 'desktop' }
const fork = { owner: { login: 'contributor' }, id: 42 }
const head = { repo: fork, ref: 'topic', sha: 'built-commit' }
const pull = { number: 12, head, labels: [] }

async function labelsFor(pulls, files, repository = fork) {
    const run = { head_repository: repository, head_branch: head.ref, head_sha: head.sha }
    const context = { repo, payload: { workflow_run: run } }
    const labels = []
    const github = {
        rest: {
            pulls: {
                list: async options => {
                    assert.deepEqual(options, { ...repo, state: 'open', head: 'contributor:topic' })
                    return { data: pulls }
                },
                listFiles: () => {}
            },
            issues: { addLabels: options => labels.push(options) }
        },
        paginate: async (method, options) => {
            assert.equal(method, github.rest.pulls.listFiles)
            assert.deepEqual(options, { ...repo, pull_number: pull.number, per_page: 100 })
            return files
        }
    }
    await labelWorkflowChanges(github, context)
    return labels
}

test('labels workflow, action and script changes from a fork without a PR number in the run', async () => {
    const expected = [{ ...repo, issue_number: pull.number, labels: ['github_actions'] }]
    for (const filename of ['.github/workflows/test.yml', '.github/actions/test/action.yml', '.github/scripts/test.js']) {
        assert.deepEqual(await labelsFor([pull], [{ filename }]), expected)
    }
    const renamed = { filename: 'tools/build.js', previous_filename: '.github/scripts/build.js' }
    assert.deepEqual(await labelsFor([pull], [renamed]), expected)
})

test('skips unrelated files and existing labels', async () => {
    assert.deepEqual(await labelsFor([pull], [{ filename: '.github/workflows-extra/test.yml' }]), [])
    const labelled = { ...pull, labels: [{ name: 'github_actions' }] }
    assert.deepEqual(await labelsFor([labelled], [{ filename: '.github/scripts/test.js' }]), [])
})

test('skips deleted, ambiguous and stale PR heads', async () => {
    const files = [{ filename: '.github/workflows/test.yml' }]
    assert.deepEqual(await labelsFor([pull], files, null), [])
    assert.deepEqual(await labelsFor([], files), [])
    assert.deepEqual(await labelsFor([pull, { ...pull, number: 13 }], files), [])
    for (const change of [{ sha: 'new-commit' }, { ref: 'other' }, { repo: { id: 43 } }, { repo: null }]) {
        assert.deepEqual(await labelsFor([{ ...pull, head: { ...head, ...change } }], files), [])
    }
})
