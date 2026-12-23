'use strict'
// Real protocol clients. Only the private loopback server is reachable here.
const fs = require('node:fs')
const readline = require('node:readline')
const path = require('node:path')
const { createRequire } = require('node:module')
const modernRoot = path.join(__dirname, 'node_modules', 'ultrabench-26.4')
const modernRequire = createRequire(path.join(modernRoot, 'package.json'))
const protocols = new Map([['26.3', 777], ['26.4', 778], ['26.4.1', 779]])

function requireForVersion (version) {
  if (!protocols.has(version)) throw new Error(`Minecraft ${version} is not supported by UltraBench. Supported versions: ${[...protocols.keys()].join(', ')}.`)
  if (version === '26.3') return require
  // Do not fall back to the incompatible legacy modules if this stack is missing.
  for (const name of ['mineflayer', 'minecraft-data', 'minecraft-protocol']) {
    const resolved = modernRequire.resolve(`${name}/package.json`)
    if (!resolved.startsWith(modernRoot + path.sep)) throw new Error(`The bundled Minecraft ${version} runtime is incomplete. Rebuild or extract the complete package.`)
  }
  return modernRequire
}
const directionX = [1, 0, -1, 0]
const directionZ = [0, 1, 0, -1]

function checkVersion (version) {
  const load = requireForVersion(version)
  const { testedVersions } = load('mineflayer/lib/version')
  const minecraftData = load('minecraft-data')
  // Exact tested versions avoid silently substituting a different protocol.
  if (!testedVersions.includes(version)) throw new Error(`The pinned Mineflayer runtime does not support Minecraft ${version}.`)
  const data = minecraftData(version)
  if (!data || data.version.minecraftVersion !== version || data.version.version !== protocols.get(version) ||
      !load('minecraft-protocol/src/version').supportedVersions.includes(version) ||
      minecraftData(protocols.get(version))?.version.minecraftVersion !== version) {
    throw new Error(`Native protocol data for Minecraft ${version} is missing from the bundled simulator.`)
  }
  return { version, protocol: data.version.version, mineflayer: load('mineflayer/package.json').version, node: process.version }
}

function validateConfig (c) {
  checkVersion(c.version)
  if (c.host !== '127.0.0.1' || c.port !== 25597 || !Number.isInteger(c.count) || c.count < 1 || c.count > 8 ||
      !/^[a-f0-9]{32}$/.test(c.nonce) || !Number.isInteger(c.seconds) || c.seconds < 1 || c.seconds > 1800 ||
      typeof c.fourPhase !== 'boolean' || (c.fourPhase && c.seconds !== 1200)) throw new Error('Invalid private player plan')
  return c
}

function activeAt (seconds, fourPhase) { return !fourPhase || (seconds >= 240 && seconds < 1020) }
function directionAt (distance, index) {
  const side = (Math.floor(distance / 128) + index) % 4
  return [directionX[side], directionZ[side]]
}

function isProtected (bot) {
  const resistance = bot.registry.effectsByName.Resistance.id
  const effect = bot.entity.effects[resistance]
  return bot.health === 20 && effect?.amplifier >= 4 &&
    bot.entity.position.y >= 299 && bot.entity.position.y <= 301
}

async function run (config, createBot, input = process.stdin, output = process.stdout) {
  const c = validateConfig(config)
  createBot ??= requireForVersion(c.version)('mineflayer').createBot
  const states = []
  let stopping = false; let arming = false; let armed = false; let started = null; let finished = false; let startOffsetMs = 0
  const elapsed = () => started === null ? 0 : Number(process.hrtime.bigint() - started) / 1e9 + startOffsetMs / 1000
  const send = (type, data = {}) => output.write(JSON.stringify({ type, nonce: c.nonce, pid: process.pid, ...data }) + '\n')
  function fail (error) {
    if (stopping) return
    send('error', { message: String(error?.stack || error) })
    stop(1)
  }
  function stop (code = 0) {
    if (stopping) return
    stopping = true
    process.exitCode = code
    clearInterval(timer)
    for (const s of states) s.bot.end('UltraBench finished')
    input.pause()
    setTimeout(() => process.exit(code), 150).unref()
  }
  const timer = setInterval(() => {
    if (started === null || stopping) return
    const t = elapsed()
    if (t >= c.seconds) finished = true
    if (states.some(s => !isProtected(s.bot))) {
      fail(new Error('A simulated player lost its protection, full health, or safe flight altitude.'))
      return
    }
    send('sample', { elapsedMs: t * 1000, finished, players: states.map(s => ({
      name: s.name, x: s.bot.entity.position.x, y: s.bot.entity.position.y, z: s.bot.entity.position.z,
      moves: s.moves, distance: s.distance, chunks: s.chunks, health: s.bot.health, protected: true
    })) })
  }, 1000)
  // A missing controller never leaves a bot or an unbounded benchmark behind.
  input.on('end', () => stop(1))
  input.on('error', fail)
  output.on('error', () => stop(1))
  process.on('uncaughtException', fail)
  process.on('unhandledRejection', fail)
  const watchdog = setTimeout(() => fail(new Error('Player controller watchdog expired')), (c.seconds + 360) * 1000)
  watchdog.unref()
  for (let i = 0; i < c.count; i++) {
    const name = `TCB_Player${String(i + 1).padStart(2, '0')}`
    const bot = createBot({ host: c.host, port: c.port, username: name, auth: 'offline', version: c.version,
      // Mineflayer's string "far" is only 12 chunks. Request the highest
      // benchmark distance; Minecraft then applies each server profile's cap.
      viewDistance: 32, logErrors: false, hideErrors: true, respawn: false, checkTimeoutInterval: 30000 })
    const s = { bot, name, moves: 0, distance: 0, chunks: 0, spawned: false, index: i }
    states.push(s)
    bot.on('error', fail)
    bot.on('kicked', reason => fail(new Error(`${name} kicked: ${JSON.stringify(reason)}`)))
    bot.on('end', reason => fail(new Error(`${name} disconnected: ${reason}`)))
    bot.on('death', () => fail(new Error(`${name} died`)))
    bot.on('health', () => {
      if (armed && bot.health !== 20) fail(new Error(`${name} took damage`))
    })
    bot.on('chunkColumnLoad', () => { s.chunks++ })
    bot.once('spawn', () => {
      if (bot.version !== c.version || bot.protocolVersion !== protocols.get(c.version) || bot.settings.viewDistance !== 32) {
        return fail(new Error(`${name} spawned with an unexpected Minecraft version, protocol or view distance.`))
      }
      bot.creative.startFlying()
      bot.entity.velocity = bot.entity.velocity.scaled(0)
      s.spawned = true
      if (states.length === c.count && states.every(p => p.spawned)) send('ready', { version: bot.version, protocol: bot.protocolVersion, count: c.count, viewDistance: bot.settings.viewDistance })
    })
    // Each small flight step is transmitted by Mineflayer's normal movement
    // plugin. No server teleport or console command generates timed movement.
    async function travel () {
      while (!stopping) {
        const t = elapsed()
        // No movement phase follows recovery; keep the bot connected without idle movement polling.
        if (started !== null && (t >= c.seconds || (c.fourPhase && t >= 1020))) return
        // One phase-boundary timer replaces repeated polling throughout the initial idle period.
        if (started !== null && c.fourPhase && t < 240) {
          await new Promise(resolve => setTimeout(resolve, Math.max(1, (240 - t) * 1000)))
          continue
        }
        if (!armed || started === null || !activeAt(t, c.fourPhase)) {
          await new Promise(resolve => setTimeout(resolve, 25)); continue
        }
        const [dx, dz] = directionAt(s.distance, s.index)
        const destination = bot.entity.position.offset(dx * 0.2, 0, dz * 0.2)
        await bot.creative.flyTo(destination)
        s.moves++; s.distance += 0.2
      }
    }
    bot.once('spawn', () => { travel().catch(fail) })
  }
  async function arm () {
    // Server command acknowledgments can precede client effect/position packets.
    // Only poll during setup, within the controller's five-second deadline.
    const deadline = process.hrtime.bigint() + 4000000000n
    while (!stopping && !states.every(s => s.spawned && isProtected(s.bot))) {
      if (process.hrtime.bigint() >= deadline) throw new Error('Players did not confirm full health, Resistance V and safe altitude.')
      await new Promise(resolve => setTimeout(resolve, 25))
    }
    if (stopping) return
    for (const s of states) s.bot.creative.startFlying()
    armed = true
    send('armed', { count: c.count, protectedCount: c.count })
  }
  const lines = readline.createInterface({ input })
  lines.on('line', line => {
    try {
      const command = JSON.parse(line)
      if (command.type === 'stop') { stop(); lines.close(); return }
      if (command.type === 'arm' && !arming && states.every(s => s.spawned)) {
        arming = true
        arm().catch(fail)
      } else if (command.type === 'start' && armed && started === null && Number.isFinite(command.elapsedMs) && command.elapsedMs >= 0 && command.elapsedMs < c.seconds * 1000) {
        startOffsetMs = command.elapsedMs
        started = process.hrtime.bigint()
        send('started')
      } else throw new Error('Unexpected player controller command or unverified teleport')
    } catch (error) { fail(error) }
  })
}

if (require.main === module) {
  try {
    if (process.argv[2] === '--check' && process.argv.length === 4) console.log(JSON.stringify(checkVersion(process.argv[3])))
    else if (process.argv[2] === '--run' && process.argv.length === 4) run(JSON.parse(fs.readFileSync(process.argv[3], 'utf8'))).catch(error => { console.error(error); process.exit(1) })
    else throw new Error('Usage: node BenchPlayers.cjs --check VERSION | --run PRIVATE_PLAN.json')
  } catch (error) { console.error(error.message); process.exitCode = 1 }
}
module.exports = { checkVersion, validateConfig, activeAt, directionAt, run, requireForVersion }
