'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { spawnSync } = require('node:child_process')
const { validateConfig, activeAt, requireForVersion } = require('./BenchPlayers.cjs')

const plan = { host: '127.0.0.1', port: 25597, count: 2, nonce: 'a'.repeat(32), version: '26.3', seconds: 120, fourPhase: false }

for (const [version, protocol] of [['26.3', 777], ['26.4', 778], ['26.4.1', 779]]) {
  test(`${version} is a native protocol target`, () => {
    const child = spawnSync(process.execPath, [require.resolve('./BenchPlayers.cjs'), '--check', version], { encoding: 'utf8', timeout: 15000 })
    assert.equal(child.status, 0, child.stderr)
    assert.equal(JSON.parse(child.stdout).protocol, protocol)
    assert.doesNotThrow(() => validateConfig({ ...plan, version }))
    const load = requireForVersion(version)
    const serializer = load('minecraft-protocol').createSerializer({ state: 'handshaking', version })
    const hello = serializer.createPacketBuffer({
      name: 'set_protocol',
      params: { protocolVersion: load('minecraft-data')(version).version.version, serverHost: plan.host, serverPort: plan.port, nextState: 2 }
    })
    assert.deepEqual([...hello.subarray(0, 3)], [0, (protocol & 127) | 128, protocol >> 7])
  })
}

test('779 encodes a game-rule registry ID while 778 keeps the resource key', () => {
  function encode (version, entry) {
    const client = requireForVersion(version)('minecraft-protocol')
    const serializer = client.createSerializer({ state: 'play', version })
    return serializer.createPacketBuffer({ name: 'set_game_rule', params: { entries: [entry] } }).toString('hex')
  }
  assert.equal(encode('26.4.1', { id: 128, value: 'true' }), '3a0180010474727565')
  assert.equal(encode('26.4', { name: 'abc', value: 'true' }), '3a01036162630474727565')
})

test('refuse unsupported versions, external addresses and malformed workloads', () => {
  for (const version of ['26.4.0', '26.4.1-rc-4', '26.4.2', '779']) assert.throws(() => validateConfig({ ...plan, version }))
  for (const change of [{ version: '26.1' }, { version: '1.21.11' }, { host: 'example.com' }, { host: '0.0.0.0' }, { port: 25565 }, { count: 0 }, { count: 9 }, { count: 1.5 }, { nonce: '' }, { seconds: 0 }, { fourPhase: true }]) {
    assert.throws(() => validateConfig({ ...plan, ...change }))
  }
})

test('movement respects fixed and four-phase measurement windows', () => {
  assert.equal(activeAt(0, false), true)
  for (const t of [0, 239.99, 1020, 1199.99]) assert.equal(activeAt(t, true), false)
  for (const t of [240, 660, 1019.99]) assert.equal(activeAt(t, true), true)
})
