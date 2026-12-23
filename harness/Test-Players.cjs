'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { spawnSync } = require('node:child_process')
const { validateConfig, activeAt } = require('./BenchPlayers.cjs')

const plan = { host: '127.0.0.1', port: 25597, count: 2, nonce: 'a'.repeat(32), version: '26.3', seconds: 120, fourPhase: false }

for (const [version, protocol] of [['26.3', 777], ['26.4', 778], ['26.4.1', 779]]) {
  test(`${version} is a native protocol target`, () => {
    const child = spawnSync(process.execPath, [require.resolve('./BenchPlayers.cjs'), '--check', version], { encoding: 'utf8' })
    assert.equal(child.status, 0, child.stderr)
    assert.equal(JSON.parse(child.stdout).protocol, protocol)
    assert.doesNotThrow(() => validateConfig({ ...plan, version }))
  })
}

test('refuse unsupported versions, external addresses and malformed workloads', () => {
  for (const change of [{ version: '26.1' }, { version: '1.21.11' }, { host: 'example.com' }, { host: '0.0.0.0' }, { port: 25565 }, { count: 0 }, { count: 9 }, { count: 1.5 }, { nonce: '' }, { seconds: 0 }, { fourPhase: true }]) {
    assert.throws(() => validateConfig({ ...plan, ...change }))
  }
})

test('movement respects fixed and four-phase measurement windows', () => {
  assert.equal(activeAt(0, false), true)
  for (const t of [0, 239.99, 1020, 1199.99]) assert.equal(activeAt(t, true), false)
  for (const t of [240, 660, 1019.99]) assert.equal(activeAt(t, true), true)
})
