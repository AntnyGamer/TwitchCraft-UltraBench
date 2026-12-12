'use strict'
const { test } = require('node:test')
const assert = require('node:assert/strict')
const { spawnSync, spawn } = require('node:child_process')
const { checkVersion, validateConfig, activeAt, directionAt, run, requireForVersion } = require('./BenchPlayers.cjs')
if (process.argv[2] === '--controller-fixture') {
  const { EventEmitter } = require('node:events')
  class Point {
    constructor (x, y, z) { Object.assign(this, { x, y, z }) }
    offset (x, y, z) { return new Point(this.x + x, this.y + y, this.z + z) }
    scaled (s) { return new Point(this.x * s, this.y * s, this.z * s) }
  }
  run({ host: '127.0.0.1', port: 25597, count: 1, nonce: 'a'.repeat(32), version: '26.3', seconds: 2, fourPhase: false }, options => {
    const bot = new EventEmitter()
    bot.version = '26.3'
    bot.settings = { viewDistance: options.viewDistance }
    bot.health = 20
    bot.registry = { effectsByName: { Resistance: { id: 10 } } }
    bot.entity = { position: new Point(0, 300, 0), velocity: new Point(0, 0, 0), effects: { 10: { amplifier: 4 } } }
    bot.creative = { startFlying () {}, async flyTo (position) { bot.entity.position = position; await new Promise(resolve => setTimeout(resolve, 50)) } }
    bot.end = () => bot.emit('end', 'fixture stopped')
    setImmediate(() => bot.emit('spawn'))
    return bot
  }).catch(error => { console.error(error); process.exitCode = 1 })
} else {
const plan = { host: '127.0.0.1', port: 25597, count: 2, nonce: 'a'.repeat(32), version: '26.3', seconds: 120, fourPhase: false }
test('supported version and exact private plan', () => { assert.equal(checkVersion('26.3').version, '26.3'); assert.equal(validateConfig(plan).count, 2) })
for (const [version, protocol] of [['26.3', 777], ['26.4', 778]]) {
  test(`${version} is a native protocol target`, () => {
    const child = spawnSync(process.execPath, [require.resolve('./BenchPlayers.cjs'), '--check', version], { encoding: 'utf8' })
    assert.equal(child.status, 0, child.stderr)
    const info = JSON.parse(child.stdout)
    assert.equal(info.version, version)
    assert.equal(info.protocol, protocol)
  })
}
test('26.4 uses a separate pinned Mineflayer dependency tree', () => {
  assert.notEqual(requireForVersion('26.3').resolve('mineflayer'), requireForVersion('26.4').resolve('mineflayer'))
  assert.notEqual(requireForVersion('26.3').resolve('minecraft-protocol'), requireForVersion('26.4').resolve('minecraft-protocol'))
  assert.notEqual(requireForVersion('26.3').resolve('minecraft-data'), requireForVersion('26.4').resolve('minecraft-data'))
})
test('Minecraft 26.1 and its .0 alias are rejected before bot creation', async () => {
  for (const version of ['26.1', '26.1.0']) {
    assert.throws(() => checkVersion(version), /no longer supported/)
    assert.throws(() => validateConfig({ ...plan, version }), /no longer supported/)
    await assert.rejects(run({ ...plan, version }, () => assert.fail('bot must not be created')), /no longer supported/)
    const child = spawnSync(process.execPath, [require.resolve('./BenchPlayers.cjs'), '--check', version], { encoding: 'utf8' })
    assert.equal(child.status, 1)
    assert.match(child.stderr, /no longer supported/)
  }
})
test('reject unsupported version instead of protocol substitution', () => {
  assert.throws(() => checkVersion('26.999'), /not supported/)
  const child = spawnSync(process.execPath, [require.resolve('./BenchPlayers.cjs'), '--check', '26.999'], { encoding: 'utf8' })
  assert.equal(child.status, 1); assert.match(child.stderr, /26\.999.*not supported/)
  assert.doesNotMatch(child.stderr, /(?:^|[, ])26\.1(?:,|\s|$)/)
})
test('refuse external addresses and malformed workloads', () => {
  for (const change of [{ host: 'example.com' }, { host: '0.0.0.0' }, { port: 25565 }, { count: 0 }, { count: 9 }, { count: 1.5 }, { nonce: '' }, { seconds: 0 }, { fourPhase: true }]) {
    assert.throws(() => validateConfig({ ...plan, ...change }), /Invalid/)
  }
})
test('movement occupies normal and peak phases only', () => {
  for (const t of [0, 239.99, 1020, 1199.99]) assert.equal(activeAt(t, true), false)
  for (const t of [240, 660, 1019.99]) assert.equal(activeAt(t, true), true)
  assert.equal(activeAt(0, false), true)
})
test('deterministic separated player routes', () => {
  assert.deepEqual(directionAt(0, 0), [1, 0]); assert.deepEqual(directionAt(128, 0), [0, 1])
  assert.deepEqual(directionAt(0, 1), [0, 1]); assert.deepEqual(directionAt(512, 0), [1, 0])
})
test('actual controller honors elapsed monitor time and stops movement at the deadline', async () => {
  const child = spawn(process.execPath, [__filename, '--controller-fixture'], { stdio: ['pipe', 'pipe', 'pipe'] })
  let pending = ''; let stderr = ''; let sample; let stopTimer
  child.stderr.on('data', data => { stderr += data })
  child.stdout.on('data', data => {
    pending += data
    let end
    while ((end = pending.indexOf('\n')) >= 0) {
      const event = JSON.parse(pending.slice(0, end)); pending = pending.slice(end + 1)
      if (event.type === 'ready') { assert.equal(event.viewDistance, 32); child.stdin.write('{"type":"arm"}\n') }
      if (event.type === 'armed') child.stdin.write('{"type":"start","elapsedMs":1500}\n')
      if (event.type === 'sample') sample = event
      if (event.type === 'started') stopTimer = setTimeout(() => child.stdin.end('{"type":"stop"}\n'), 1100)
    }
  })
  const watchdog = setTimeout(() => child.kill(), 5000)
  const code = await new Promise((resolve, reject) => { child.once('error', reject); child.once('exit', resolve) })
  clearTimeout(watchdog); clearTimeout(stopTimer)
  assert.equal(code, 0, stderr)
  assert.ok(sample.elapsedMs >= 2400, 'client restarted measurement clock at zero')
  assert.ok(sample.players[0].moves > 0 && sample.players[0].moves <= 12, 'client kept moving past the measured deadline')
})
for (const version of ['26.3', '26.4']) {
  test(`${version} Mineflayer settings plugin transmits a numeric 32-chunk request`, () => {
    const { EventEmitter } = require('node:events')
    const client = new EventEmitter(); let settings
    client.write = (name, packet) => { if (name === 'settings') settings = packet }
    const bot = { _client: client }
    requireForVersion(version)('mineflayer/lib/plugins/settings')(bot, { viewDistance: 32 })
    client.emit('login')
    assert.equal(settings.viewDistance, 32)
  })
}
}
